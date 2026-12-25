# 아웃바운드와 네트워크 정책

- 이슈: #10. 근거: ADR-0006 「네트워크」
- 에이전트 샌드박스의 도메인 검사와 별개인 두 번째 차단층. 샌드박스 네트워크 차단을 꺼도 목록 밖 접속은 실패해야 함

## 구조

```text
봇 파드(라벨 bot-platform/egress: <구성요소>)
   │ HTTPS_PROXY=http://egress-<구성요소>:3128
   ▼
egress-<구성요소>(Envoy, 허용 목록) ──▶ 외부 호스트:443            로컬
                                   └─▶ 사내 프록시 ──▶ 외부 호스트:443   사내
```

- 구성요소마다 프록시 하나. 목록은 [`egress-allow.yaml`](../../egress-allow.yaml)에 이유와 함께 적고, 같은 값을 `values.yaml`의 `egress.allow`와 `compose/egress.yaml`의 `EGRESS_ALLOW`에 둠. `tests/egress.sh`가 셋을 대조
- 세 대상 모두 프록시를 띄움. 「사내는 프록시, 로컬은 직접」은 이 프록시가 그다음에 어디로 나가는지의 차이(`egress.proxyURL`, `EGRESS_PROXY_URL`)
- NetworkPolicy는 호스트 이름을 모르므로 「프록시로만」까지만 막고, 이름 판정은 프록시가 함

| 구성요소 | 하는 일 | 허용 호스트 |
|---|---|---|
| `gateway` | Slack 이벤트 수신 | `slack.com`과 Socket Mode WebSocket 호스트 |
| `worker` | 모델 호출, 에이전트 실행 | `api.anthropic.com` |
| `outbox` | 결과 게시 | `slack.com`, `api.github.com` |
| `guard` | 변경 토큰을 쥔 bot-guard 실행기 | `api.github.com` |
| `obs` | 관측 일일 작업의 실패 알림([관측 구성](obs.md))과 [Postgres 경보](postgres.md#알림) | `hooks.slack.com` |

- `worker`와 `guard`에 같은 호스트가 있으면 렌더링이 실패함. 워커가 GitHub에 닿으면 읽은 내용을 이슈나 gist로 내보낼 수 있음
- Slack은 WebSocket 호스트를 연결할 때 정해 줌([Socket Mode 문서](https://docs.slack.dev/apis/events-api/using-socket-mode/)). 목록은 그 문서의 예시와 [연결 문제 도움말](https://slack.com/help/articles/360001603387-Manage-Slack-connection-issues)에 나온 이름. 실제 계정으로는 확인하지 못함

## 프록시

- 이미지는 공식 Envoy. 직접 빌드하면 올릴 레지스트리와 갱신 절차가 필요해 고르지 않음
- `<호스트>:443`과 글자가 같은 CONNECT에만 경로가 있음. 다른 포트, IP 주소, 끝에 점을 붙인 이름, 평문 HTTP는 맞는 경로가 없어 404. TLS는 풀지 않음
- 목록이 비었거나 호스트 이름이 아닌 항목이 있으면 시작하지 않음. 빈 목록이 「제한 없음」이 되지 않게 함
- 조용한 터널은 1시간 뒤에 끊음. Envoy 기본값 5분은 응답이 늦은 모델 호출을 끊을 수 있음
- 요청마다 표준 출력에 JSON 한 줄(시각, 보낸 주소, 호스트, 상태). 거부는 `status` 404, `flags` `NR`
- 상위 프록시는 `http://<호스트>:<포트>`만 받음. 프록시까지 TLS로 가는 `https://`와 인증이 필요한 프록시는 지원하지 않음

## 쿠버네티스

- `default-deny`가 네임스페이스의 모든 파드에서 들어오고 나가는 통신을 막음. 라벨이 없는 파드는 DNS 말고 아무 데도 닿지 않음
- 구성요소 사이 경로는 `templates/network/_network.tpl`의 `paths` 한 줄이 보내는 쪽과 받는 쪽 정책을 함께 만듦
- 인터넷으로 나가는 정책은 `egress-proxy-external` 하나이고 프록시 파드만 고름. 직접 나갈 때는 443과 공인 주소만, 사내 프록시가 있으면 그 포트(사설 주소 포함)
- 원격 백업 저장소는 S3 프로토콜이라 프록시를 거치지 않음. `postgres-backup-external`이 Postgres 파드에 `postgres.backup.endpointCIDRs`의 주소와 저장소 포트만 엶
- API 서버는 라벨로 고를 수 없어 운영자와 Postgres 파드에만 사설 대역의 443, 6443을 엶. 웹훅(9443)은 받는 쪽을 제한하지 않음
- 정책을 지원하는 CNI가 필요. 지원하지 않는 CNI에서는 오류 없이 아무것도 막지 않으므로 설치 뒤 확인함. kind 0.33.0의 kindnet은 지원함(`tests/egress.sh`가 정책 전에는 열리고 뒤에는 막히는 것을 확인)
- DNS는 `kube-system`의 `k8s-app: kube-dns` 파드만. NodeLocal DNSCache를 쓰는 클러스터는 `allow-dns`를 고쳐야 함

## Compose

- 바깥 경로가 있는 `egress` 네트워크에는 프록시만 붙음. 봇 서비스는 `app`과 자기 `egress-<구성요소>` 네트워크에만 붙고 둘 다 `internal`이라 나갈 길이 프록시뿐임
- `tests/compose.sh`가 다른 서비스가 `egress`에 붙는 것, 서비스 하나가 `egress-*` 둘에 붙는 것, 프록시가 `app`에 붙는 것을 거부
- 네트워크를 `isolated`로 만들어 컨테이너가 호스트 주소로 호스트의 서비스(ssh 등)에 닿는 길도 없앰. Docker Engine 28 이상이 필요
- 그래서 에이전트형 봇도 Compose 대상에서 실행할 수 있음

## 확인한 것

- `tests/egress.sh`: 구성요소 다섯 × 호스트 전부에서 자기 목록만 열림. 샌드박스 없이 띄운 `worker` 라벨 파드와 라벨 없는 파드의 직접 접속 실패. 상위 프록시 경유. 외부 호스트 자리는 시험용 서버
- `tests/egress-components.sh`: 정책을 적용한 채 `values-local.yaml`로 kind에 설치해 운영자, Postgres 3인스턴스 복제, ClickHouse, Langfuse, Collector, Temporal, OpenSearch가 모두 준비 상태가 되고, 관측 일일 작업이 Collector로 보낸 trace가 ClickHouse에 저장됨

## 봇 서비스를 더하는 PR이 할 일

1. 파드 라벨 `bot-platform/egress: <구성요소>`, Compose는 `networks: [app, egress-<구성요소>]`
2. 환경 변수 `HTTPS_PROXY=http://egress-<구성요소>:3128`. `HTTP_PROXY`는 두지 않음(평문은 거부됨)
3. `NO_PROXY`에 내부 이름: Helm은 `.svc,.cluster.local`과 점 없는 서비스 이름, Compose는 서비스 이름
4. Temporal, PgBouncer, OpenSearch, Collector처럼 내부에서 부르는 곳을 `_network.tpl`의 `paths`에 더함. PgBouncer의 대상 이름은 `runtime-pooler-rw`, `ontology-pooler-rw`, `ontology-pooler-ro`이고 포트는 5432. 마이그레이션 Job(`migrate` 파드)이 `runtime-pg`와 `ontology-pg`에 닿는 경로는 이미 있음
5. 새 외부 호스트는 `egress-allow.yaml`에 이유와 함께 더함
6. Temporal 워커는 SDK 지표를 [정한 라벨과 포트](temporal.md#워커가-맞출-것)로 냄

사내에만 있는 호스트(사내 모델 게이트웨이 등)는 공개 저장소에 적지 않음. `values-company.private.yaml`의 `egress.allow.<구성요소>`에 전체 목록을 다시 적고, 사내 프록시를 거치지 않으면 `egress.noProxy`에도 적음. Compose에는 이 값을 받는 환경 변수가 아직 없음

## 남는 위험

- DNS 질의로 데이터를 내보내는 경로는 쿠버네티스에서 막지 못함. NetworkPolicy는 질의한 이름을 보지 않고 클러스터 DNS가 외부 이름도 물어봄
- 허용한 호스트를 통한 유출은 막지 못함. 예: 다른 계정의 키로 `api.anthropic.com`에 보내기
