# 관측 구성

실행 기록은 OpenTelemetry trace 하나로 모으고 Langfuse 화면에서 본다. 사내와 로컬, Helm과 Compose가 같은 Collector 설정과 같은 일일 작업 스크립트를 쓴다.

```text
봇, 에이전트 ─OTLP/HTTP 4318─▶ Collector: memory_limiter → 가림 → 디스크 큐 → failover ─▶ Langfuse web
                                                                                         ├ SeaweedFS(수신 원본)
일일 작업 ─ 가짜 개인정보 trace, 보관 기간, 대시보드, 알림                                   ├ Valkey(작업 큐) → worker
                                                                                         └ ClickHouse(trace)
```

| 파일 | 내용 |
|---|---|
| `charts/bot-platform/values.yaml`의 `otel-collector.alternateConfig` | Collector 설정. `compose/obs/otel-collector.yaml`은 같은 내용의 사본이고 `tests/obs.sh`가 대조 |
| `charts/bot-platform/templates/obs/_daily.mjs.tpl` | 일일 작업 스크립트. Compose도 이 파일을 읽음 |
| `charts/bot-platform/templates/obs/_dashboards.json.tpl` | 대시보드 「봇 실행」의 정의 |
| `compose/obs.yaml`, `compose/obs/` | Compose 서비스와 ClickHouse, Langfuse 시작 설정 |

## 보내는 쪽

- 주소는 쿠버네티스 `http://bot-platform-otel-collector:4318`, Compose `http://otel-collector:4318`(`app` 네트워크). OTLP/HTTP만 받음
- Langfuse에 바로 보내지 않음. 프로젝트 키는 Collector와 일일 작업만 가짐
- 쿠버네티스는 `default-deny`가 걸려 있어, 보내는 봇마다 `_network.tpl`의 `paths`에 Collector 4318을 더해야 닿음([아웃바운드와 네트워크 정책](egress.md)). Collector가 보낼 곳을 클러스터 밖으로 바꿀 때도 경로를 더함
- 503은 큐가 찼거나 메모리 상한에 걸렸다는 뜻. SDK의 재시도에 맡김

## 디스크 큐

- Collector는 `StatefulSet`이고 파드마다 볼륨 `queue`(10Gi)를 가짐. `Deployment`의 파드는 교체될 때 볼륨을 이어받지 못함. `emptyDir`은 파드와 함께 지워짐
- 큐에 쓴 뒤에 받았다고 답함(`fsync`). `batch` 프로세서는 메모리에 쌓은 것을 받았다고 답하므로 쓰지 않음
- 큐는 4GiB까지. 볼륨의 절반 이하로 둠. 넘치면 새 trace를 503으로 거절하고 쌓인 것은 지우지 않음
- 재시도에 기한이 없음. 성공하거나 거부 응답을 받을 때까지 보냄

`otlp_http`는 429, 502, 503, 504만 재시도하고 나머지 오류에서는 trace를 버린다. Langfuse는 web이 떠 있어도 Valkey나 SeaweedFS가 멈추면 500을 낸다. 그래서 큐에서 나온 요청을 같은 프로세스의 `127.0.0.1:4319`로 다시 받아 `failover` 커넥터를 거쳐 보낸다. 갈 곳이 하나뿐인 `failover`는 그곳이 실패하면 일시 오류를 돌려주고, 큐는 이것을 503으로 보고 다시 보낸다.

| Langfuse 응답 | 동작 |
|---|---|
| 연결 실패, 429, 5xx, 401, 403 | 큐에 남기고 다시 보냄 |
| 400, 413 등 나머지 4xx | 버림. Collector 로그에 `Dropping data` |

- ClickHouse만 멈추면 Langfuse web은 200으로 받고 worker가 메모리에 든 채 1초 간격으로 다시 씀. 기본값은 3번 뒤에 버리므로 `LANGFUSE_INGESTION_CLICKHOUSE_MAX_ATTEMPTS`를 600(10분)으로 둠. 그보다 오래 멈추거나 그동안 worker가 다시 뜨면 trace가 화면에 나오지 않음. 수신 원본은 `langfuse-events` 버킷에 남음
- 특정 trace에만 500이 계속 나면 그 trace가 큐에 남아 5초 간격의 재시도를 나눠 씀. 일일 작업의 확인용 trace가 늦어지면 알림이 감

## 개인정보 가림

봇의 SDK가 먼저 가리고 Collector가 한 번 더 가린다. SDK가 가림을 껐거나 다른 언어로 만든 에이전트가 보내도 저장 전에 걸린다.

| 대상 | 예 |
|---|---|
| 휴대전화, 유선전화, 인터넷전화 | `010-1234-5678`, `+82 10-1234-5678`, `02-123-4567` |
| 주민등록번호, 외국인등록번호 | `900101-1234567` |
| 이메일, 카드번호 | `name@example.com`, `4111-1111-1111-1111` |
| API 키와 토큰 | `sk-`, `ghp_`, `github_pat_`, `glpat-`, `xoxb-`, `AKIA`, `AIza`, JWT, `Bearer`, PEM 개인 키 |
| 이름이 `password`, `secret`, `api_key`, `authorization` 등인 속성 | 값 전체 |

Langfuse는 받은 trace를 통째로 버킷 `langfuse-events`에도 올리므로, 화면에 나오지 않는 자리도 가리거나 버린다. `redaction` 프로세서는 속성값만 보아 나머지는 `transform`과 `groupbyattrs`가 맡는다.

| 자리 | 처리 |
|---|---|
| 리소스, scope, span, 이벤트의 속성값. 배열과 맵 속까지 | 걸린 부분만 `****` |
| scope 이름과 버전, span 이름, 상태 메시지, 이벤트 이름 | 속성으로 옮겨 가린 뒤 되돌림 |
| 속성 이름 | 하나라도 걸리면 그 리소스, scope, span, 이벤트에서 영문자, 점, 밑줄로만 된 이름만 남기고 버림 |
| 이름이 `redaction.`으로 시작하는 속성 | 버림. `redaction`이 자기가 쓴 요약으로 보고 검사하지 않음 |
| `traceState`, span의 link | 버림. Langfuse가 쓰지 않음 |
| `schemaUrl`, 리소스의 `entityRefs` | 버림. `groupbyattrs`가 속성만 옮겨 리소스를 새로 만듦 |

- `transform`의 문장은 `context`가 `resource`, `scope`, `span`, `spanevent`인 네 묶음으로 나눔. 묶음 하나는 가장 아래 단위마다 실행돼, 한 묶음에 섞으면 이벤트가 없는 span과 그 리소스, scope에서는 아무 문장도 실행되지 않고 원문이 나감
- trace ID, 토큰 수, 시각은 그대로
- `groupbyattrs`는 한 요청에서 이름과 버전이 같은 scope를 하나로 합침. 두 scope의 속성이 다르면 먼저 온 것만 남음
- Collector의 이미지를 올리면 `tests/obs-collector.sh`가 자리마다 다시 확인. OTLP에 새 자리가 생기면 이 검사에도 더해야 함

놓치거나 지나치게 가리는 경우

- 영문자에 붙은 번호(`tel01012345678`), 구분자 없는 유선전화는 놓침
- 사람 이름, 주소, 계좌번호는 형식으로 가려낼 수 없어 보지 않음
- 맵 속에서는 값의 형식만 봄. `{"password": "..."}`처럼 이름으로 가려야 하는 값은 놓침
- 바이트 배열 속성은 base64로 바뀐 글자만 봄
- `0.01012345678`처럼 휴대전화와 같은 소수는 가림
- 13자리 밀리초 시각은 2027-01-26부터 일부가 주민등록번호 형식과 겹쳐 가려질 수 있음. 시각은 OTLP의 시각 필드에 적음
- JSON 문자열 안의 숫자 값을 가리면 JSON이 깨져 화면에 문자열로 보임

## 일일 작업

`bot-platform-obs-daily`(Compose `obs-daily`)가 시작할 때와 하루 한 번 아래를 한다. 실패하면 한 시간 뒤 다시 한다.

| 순서 | 하는 일 | 실패로 보는 때 |
|---|---|---|
| 보관 기간 | ClickHouse 테이블 다섯 개의 TTL을 보관 일수로 맞춤 | 바꾼 뒤에도 다름 |
| 대시보드 | 정의 파일대로 위젯과 대시보드를 만들거나 고침 | API 오류 |
| LLM 연결 | Langfuse에 저장된 공급사 연결을 셈 | 1개 이상 |
| 개인정보 가림 | 가짜 전화번호, 주민등록번호, 이메일, 카드번호, PEM 개인 키와 이름이 `password`, `secret`, `api_key`, `authorization`인 속성이 든 trace를 SDK 없이 Collector로 보내고 ClickHouse와 버킷 `langfuse-events`의 수신 원본에서 읽음. scope 버전, `traceState`, link, 속성 이름, `schemaUrl`, `entityRefs`에도 번호를 둠. 이벤트가 있는 span과 없는 span을 하나씩 리소스부터 따로 보내고, 둘 다 도착해야 통과 | 원래 값이 남아 있음, 도착하지 않음, 내용이 비어 있음 |

- CronJob 대신 계속 떠 있는 파드 하나. 설치 직후에 바로 돌고, 통과해야 준비 상태가 되고, Compose와 스크립트와 주기가 같음
- 25시간 안에 통과한 적이 없으면 준비 상태에서 빠짐
- 실패하면 `OBS_ALERT_WEBHOOK_URL`로 `{"text": "..."}`를 POST. 알림에는 개인정보나 키의 종류, 속성 이름, trace ID만 적음. 값이 `none`이면 로그에만 남음
- 알림은 프록시 `egress-obs`로만 나감. 웹훅 주소는 `https://`이고 호스트가 `egress-allow.yaml`의 `obs`에 있어야 함. 기본은 `hooks.slack.com`. 다른 호스트면 프록시가 거부하고 로그에 `알림 전송 실패`가 남음. 쿠버네티스는 `values-company.private.yaml`의 `egress.allow.obs`로 바꿈. Compose는 바꾸는 환경 변수가 없음
- 수신 원본을 읽으려고 `langfuse-s3`의 키를 씀. Langfuse와 같은 키라 쓰기도 되지만 스크립트는 읽기만 함
- 확인용 trace는 환경 이름이 `canary`이고 확인 뒤 지움. 버킷의 수신 원본은 가린 채로 보관 기간까지 남음. 대시보드의 집계에서 빠짐
- 손으로 한 번 돌리기: `kubectl exec deploy/bot-platform-obs-daily -- node /opt/obs/daily.mjs once`, Compose는 `docker compose ... run --rm obs-daily once`. 실패하면 종료 코드 1
- 대시보드를 화면에서 고치면 다음 실행 때 파일의 내용으로 돌아감. 바꿀 때는 정의 파일을 고침. 이름이 다른 대시보드는 건드리지 않음

## 보관 기간

| 대상 | company | local | 지우는 쪽 |
|---|---|---|---|
| ClickHouse의 trace, observation, score | 90일 | 7일 | 테이블 TTL |
| 버킷 `langfuse-events`(수신 원본, 내보내기) | 90일 | 7일 | SeaweedFS 버킷 TTL |
| 버킷 `langfuse`(첨부 파일) | 지우지 않음 | 지우지 않음 | 없음 |

- Langfuse의 보관 기간 기능은 유료 라이선스에서만 동작해 저장소의 TTL을 씀
- Helm은 `langfuse.s3.allInOne.s3.createBuckets`의 `langfuse-events` `ttl` 하나, Compose는 `LANGFUSE_RETENTION_DAYS` 하나에서 두 TTL을 정함. 1일에서 255일까지
- 버킷 TTL은 새로 쓰는 객체에만 걸림

## 접근과 비밀값

- 로그인은 SSO만. 비밀번호 로그인은 꺼짐. 처음 로그인한 사용자는 `VIEWER`
- 첫 관리자는 화면에서 지정할 수 없음. 로그인한 뒤 `langfuse-pg`의 `organization_memberships`에서 그 사용자의 `role`을 `OWNER`로 바꿈. 다음 관리자부터는 화면에서 지정
- `langfuse-app`의 `project-public-key`(`pk-lf-`로 시작), `project-secret-key`(`sk-lf-`로 시작)로 첫 시작 때 프로젝트 `bot-platform`을 만듦. [비밀값](secrets.md)
- 모델 호출은 게이트웨이가 맡으므로 Langfuse의 LLM 연결에 공급사 API 키를 넣지 않음
- Langfuse 이미지는 3.167.0 이상. 낮은 태그는 렌더링과 `tests/obs.sh`에서 실패
- 첫 시작에는 web이 Postgres와 ClickHouse 마이그레이션을 함께 돌림. 도중에 파드가 죽으면 ClickHouse 쪽이 `Dirty database version`으로 남아 다시 떠도 시작하지 못하므로 `startupProbe`로 15분까지 기다림
- IdP 주소를 바꾸면 `bot-platform-langfuse-web`을 다시 시작해야 반영됨. ConfigMap이 바뀌어도 하위 차트의 파드는 다시 뜨지 않음

## 검사

```sh
tests/obs.sh        # 렌더링과 설정, 가짜 서버로 일일 작업. 컨테이너를 띄우지 않음
tests/obs-collector.sh   # Collector 컨테이너 하나로 자리마다 가려지는지. Docker가 필요
tests/obs-live.sh   # Compose로 실제 기동. 메모리 6GiB쯤 필요. CI의 obs 작업이 돌림
```

`tests/obs-live.sh`는 bot-record의 예제 실행을 보내 대시보드 질의에 나오는지 보고, Langfuse, Collector, Postgres, Valkey, ClickHouse, SeaweedFS를 하나씩 멈춘 동안 받은 trace가 도착하는지, 가림을 뺀 Collector, link만 버리지 않는 Collector, `transform` 문장을 한 묶음으로 합친 Collector에서 일일 작업이 알림을 보내는지, Langfuse의 응답 코드마다 다시 보내거나 버리는지 본다. 알림은 `hooks.slack.com` 이름의 시험용 서버가 `egress-obs`를 거쳐 받는다.

쿠버네티스는 `tests/obs.sh`가 렌더링한 NetworkPolicy로 Collector와 일일 작업의 경로가 열려 있는지 계산하고, `tests/egress-components.sh`가 kind에 설치해 일일 작업이 통과하는지 본다.

## 확인 못 한 것

- 사내 쿠버네티스 클러스터에서의 기동. kind에서만 확인함
- SSO 로그인과 첫 관리자 지정. 화면으로 들어오는 경로와 `langfuse-web`에서 IdP로 나가는 경로가 둘 다 아직 없음. 바깥 프록시는 웹훅만 받고([웹훅 인바운드](ingress.md)), 나가는 쪽은 쿠버네티스의 `default-deny`와 Compose의 `internal` 네트워크가 막음
- 실제 Slack 웹훅으로 보내는 알림. 시험용 서버까지 확인함
- ClickHouse `system` 로그 테이블이 늘어나는 양
- 사내 트래픽에서 큐 4GiB가 버티는 시간
