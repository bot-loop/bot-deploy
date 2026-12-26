# bot-deploy

bot-loop 봇 플랫폼을 사내 쿠버네티스(Helm), 쿠버네티스 없는 사내 서버(Docker Compose), 개인 맥(Compose 기본)에 배포하는 저장소다. 세 대상은 같은 컨테이너 이미지와 같은 설정 키를 쓰고 값만 다르다. Postgres 운영 방식만 대상에 따라 다르다(ADR-0004).

결정 문서: [Postgres 자체 운영](docs/decisions/0004-postgres-자체-운영.md), [Temporal 자체 운영](docs/decisions/0005-temporal-자체-운영.md), [세 배포 대상](docs/decisions/0006-사내-로컬-동일-배포.md). 상세는 [Postgres 구성](docs/design/postgres.md), [Temporal 구성](docs/design/temporal.md), [인프라 산정](docs/design/infra-sizing.md), [관측 구성](docs/design/obs.md). 공용 PG 운영 팀에 보내는 [요구 조건 회신 양식](docs/design/postgres-shared-request.md)(미회신).

## 폴더

| 경로 | 내용 | 상태 |
|---|---|---|
| `charts/bot-platform/` | 우산 Helm 차트, `values.schema.json`. 운영자와 데이터 구성요소([계약](docs/design/tasks/dp-umbrella.md)) | 일부 있음 |
| `versions.yaml` | 차트·이미지·Postgres·Temporal 버전 고정 표 | 있음 |
| `alerts/` | Postgres 경보 규칙(`postgres.yaml`, 볼륨 증가 추세 `capacity.yaml`), Temporal 경보 규칙(`temporal.yaml`)과 테스트, Alertmanager 설정. Helm과 Compose가 같이 읽음([Postgres](docs/design/postgres.md#모니터링과-경보), [Temporal](docs/design/temporal.md#지표와-경보)) | 있음 |
| `dashboards/temporal/` | 봇 그룹별 Temporal 대시보드([대시보드](docs/design/temporal.md#대시보드)) | 있음. 워커의 SDK 지표는 아직 없음 |
| `charts/cert-manager-values.yaml` | 먼저 설치하는 cert-manager의 고정값 | 있음 |
| `compose/tls/` | cert-manager `ClusterIssuer`와 Compose용 인증서 발급·검사([TLS 인증서](docs/design/tls.md)) | 있음 |
| `compose/proxy/` | Compose 프록시의 인증서 발급·검사([웹훅 인바운드](docs/design/ingress.md)) | 있음 |
| `tools/images.sh` | `versions.yaml`에서 뽑은 이미지 목록 | 있음 |
| `tests/` | `schema.sh`(값 검사, 렌더링, 버전 대조), `render-same.sh`(사내·로컬 렌더링 대조, 값 파일 검사), `argocd.sh`(Application과 단계별 렌더링), `images.sh`(이미지 목록과 적재), `secrets.sh`(비밀값 스크립트, 스키마와 차트·Compose 참조 대조), `compose.sh`(Compose 규칙과 env 파일), `compose-pg.sh`(Compose Postgres의 백업·승격·복구, docker 필요), `compose-upgrade.sh`(Compose의 서비스·Temporal·Postgres 업그레이드와 되돌리기 리허설, docker 필요), `pg-monitor.sh`(Postgres 경보 규칙, 수집 설정 대조, 웹훅까지 가는 알림, docker 필요), `temporal-authz.sh`(Temporal 서버 이미지와 소스 대조, 권한 없는 요청의 거부, docker 필요), `temporal-upgrade.sh`(Temporal 서버의 마이너 업그레이드, 중단 조건, 되돌리기 리허설, docker와 kind 필요), `temporal-monitor.sh`(Temporal 경보 규칙과 수집 설정 대조, 워커 없는 큐와 DB·서버 중단으로 울리는 경보, docker 필요), `obs.sh`(관측 설정과 일일 작업), `obs-collector.sh`(Collector가 개인정보를 자리마다 가리는지, docker 필요), `obs-live.sh`(관측 구성요소 실제 기동), `cnpg-failover.sh`(Postgres 클러스터 렌더링, kind 장애 조치), `cnpg-pitr.sh`(CNPG 백업 렌더링, kind 시점 복구와 아카이브 경보), `cnpg-upgrade.sh`(업그레이드 스크립트의 중단 조건과 대조, kind 마이너·메이저 리허설), `cnpg-replica.sh`(원격지 replica cluster 렌더링, kind 둘의 데이터센터 전환), `pg-security.sh`(Postgres 접속 TLS와 감사 로그, kind와 Compose), `restore-check.sh`(복구 리허설이 깨진 데이터를 찾는지, docker와 kind 필요), `migrate.sh`·`migrate-kind.sh`(마이그레이션 도구와 실패했을 때의 배포), `pool.sh`(연결 풀 렌더링과 Compose 대조, 상한을 넘은 요청의 대기, 풀을 거친 장애 조치, docker와 kind 필요), `roles.sh`(서비스 역할마다 되는 동작과 거부되는 동작, TLS 검증, 비상 접속, docker 필요), `tls.sh`(인증서 발급·갱신·경보, docker와 kind 필요), `egress.sh`(아웃바운드 허용 목록, 프록시와 정책을 띄운 접속 확인), `egress-components.sh`(차트를 kind에 설치해 정책 아래에서 구성요소 기동 확인), `kind-smoke.sh`(kind 스모크의 실패 처리), `local.sh`(맥 기동·정리·점검 스크립트의 거부 조건과 순서. 컨테이너는 띄우지 않음), `ingress.sh`(웹훅 프록시의 경로·발신 IP·크기·속도 제한, docker와 kind 필요), `runbooks.sh`(호출 경보와 런북의 일대일 대응, 런북의 링크와 명령 문법), `doc-links.sh`(문서 상대 링크, 공용 PG 요구 항목 대조) | 있음 |
| `ci/kind/smoke.sh` | `values-local.yaml`을 kind에 설치하는 스모크. 서비스를 거치는 확인은 bot-loop/bot-runtime#30에서 더함 | 일부 있음 |
| `values-company.yaml`, `values-local.yaml` | 두 대상에서 다른 Helm 값([계약](docs/design/tasks/dp-values.md)) | 있음 |
| `ci/compose/` | `env/local.env` 전체 구성의 기동 스모크([계약](docs/design/tasks/dp-compose.md#기동-스모크)). 판정 함수의 테스트는 `tests/compose-smoke.sh`(docker 필요) | 있음 |
| `compose/`, `env/company.env`, `env/local.env` | Compose 파일과 환경별 값([계약](docs/design/tasks/dp-compose.md)). `deploy.sh`는 마이그레이션이 성공한 뒤 서비스를 올림. `compose/postgres/`는 Postgres의 백업·승격 스크립트, 감사 로그 수집 설정, 서버 2대 구성 | 있음 |
| `egress-allow.yaml` | 구성요소별 외부 호스트 허용 목록([아웃바운드와 네트워크 정책](docs/design/egress.md)) | 있음 |
| `sql/roles/` | 서비스별 로그인 역할과 권한 SQL, 비상 접속 스크립트([역할과 비상 접속](docs/design/roles.md)) | 있음. CNPG 파드에서 비상 접속은 못 해 봄 |
| `tools/migrate`, `images/migrate/` | 스키마 마이그레이션 도구와 이미지([계약](docs/design/tasks/dp-migrate.md)) | 있음. 이 도구를 쓰는 서비스는 아직 없음 |
| `tools/pg-capacity` | 표별 첫해 용량 산정, 사내 볼륨이 산정값의 3배인지 검사, 실제 증가량과 비교([Postgres 첫해 용량](docs/measurements/postgres-capacity.md)) | 있음. 첫 달 비교는 운영 뒤 |
| `tools/restore-check` | 매주 원격 백업을 별도 인스턴스에 복구해 확인하는 도구와 이미지([복구 리허설](docs/design/postgres.md#복구-리허설)) | 있음. 이미지 발행 전이라 꺼져 있음 |
| `values-diff-allow.yaml`, `tools/values-diff` | 환경별 값 차이 허용 목록과 검사기 | 있음 |
| `config/`, `tools/deploy-consistency` | 서비스별 환경 변수 키와 형식, Helm·Compose 이미지와 환경 변수 키 일치 검사 | 있음 |
| `argocd/` | 사내 Argo CD Application. 동기화 단계, 버전 올림, 되돌림([계약](docs/design/tasks/dp-argocd.md)) | 있음. 적용은 못 해 봄 |
| `secrets.schema.yaml` | Secret 이름·키 목록([비밀값](docs/design/secrets.md)) | 있음 |
| `local/` | 개인 맥의 기동·정리·점검([개인 맥에서 띄우기](#개인-맥에서-띄우기)). `preload.sh`(이미지 사전 적재), `secrets.sh`(비밀값 파일·Secret 생성), `random-env.sh`(무작위 `.env`) | 있음 |
| `loadtest/temporal/persistence/` | Temporal persistence 부하 테스트와 Cassandra 문턱 판정([방법과 결과](docs/measurements/temporal-persistence.md)) | 있음. 사내 서버에서는 못 재 봄 |
| `loadtest/temporal/shards/` | Temporal history shard 수 512와 1024 비교([방법과 결과](docs/measurements/temporal-shards.md)) | 있음. 사내 서버에서는 못 재 봄 |
| `temporal-server/` | 인증서 주체마다 되는 요청을 나눈 Temporal 서버와 이미지([권한](docs/design/temporal.md#권한)) | 있음 |
| `docs/decisions/`, `docs/design/`, `docs/runbooks/`, `docs/measurements/` | 결정, 설계, 런북, 측정 | 일부 있음 |

## 개인 맥에서 띄우기

기본은 Compose다. 쿠버네티스 동작을 볼 때만 kind를 쓴다(ADR-0006).

| | Compose | kind |
|---|---|---|
| VM 최소 | 4 vCPU, 메모리 10GiB | 4 vCPU, 메모리 12GiB |
| 맥 메모리 | 18GB 이상, 권장 32GB | 권장 32GB |
| SSD 여유 | 60GB 이상, 권장 100GB | 같음 |

숫자의 근거는 [인프라 산정](docs/design/infra-sizing.md#1단계-로컬)이고 추정값이다. VM에 준 메모리가 모자라면 스크립트가 필요한 값을 알리고 시작하지 않는다. 다른 컨테이너가 이미 쓰는 메모리는 계산에 넣지 않는다.

맥마다 한 번 설치한다.

```sh
brew install colima docker docker-compose yq crane openssl@3
mkdir -p ~/.docker/cli-plugins
ln -sfn "$(brew --prefix)/opt/docker-compose/bin/docker-compose" ~/.docker/cli-plugins/docker-compose
colima start --cpu 4 --memory 10 --disk 60     # kind도 쓰면 --memory 12
```

Compose로 띄운다. 이미지 적재, 무작위 `.env`, 비밀값 파일, 인증서, 기동을 차례로 한다.

```sh
local/up.sh
local/doctor.sh             # 메모리, 이미지 다이제스트, 컨테이너 헬스, 열린 포트. 비정상이면 1
local/down.sh               # 데이터 볼륨은 남김. 지우려면 --volumes
```

kind에 `values-local.yaml`을 설치한다. 차트 저장소 등록은 「차트 검사」와 같다.

```sh
brew install kind kubernetes-cli helm
helm repo add temporal https://go.temporal.io/helm-charts
helm repo add langfuse https://langfuse.github.io/langfuse-k8s
helm repo add opensearch https://opensearch-project.github.io/helm-charts
local/kind-up.sh
local/doctor.sh --kind
export KUBECONFIG=$PWD/out/kind/kubeconfig     # ~/.kube/config는 바꾸지 않음
local/down.sh --kind        # 클러스터와 그 안의 데이터를 지움
```

- 포트는 `127.0.0.1`에만 연다. 다른 주소로 열리는 설정이면 두 스크립트가 시작하지 않는다. 8443을 이미 쓰면 `PROXY_HTTPS_PORT=<번호> local/up.sh`
- 스크립트는 colima를 시작하거나 다시 시작하지 않는다. 같은 VM의 다른 컨테이너가 멈추기 때문이다
- docker가 containerd 이미지 저장소를 써야 한다. 예전 저장소를 쓰는 VM이면 두 스크립트가 시작하지 않는다. `~/.colima/default/colima.yaml`에 `docker: {features: {containerd-snapshotter: true}}`를 적고 colima를 다시 시작한다. 예전 저장소의 이미지와 컨테이너는 보이지 않게 된다
- 맥에 들어 있는 `openssl`은 LibreSSL이라 인증서를 발급하지 못한다. `local/up.sh`는 Homebrew의 `openssl@3`을 찾아 쓴다
- 데이터가 남아 있는데 `.env`가 없으면 멈춘다. 새 비밀번호로는 남은 데이터를 열 수 없다
- `local/up.sh`가 끝나지 않으면 다른 터미널에서 `local/doctor.sh`로 비정상 서비스를 찾는다
- 맥용이다. 리눅스에서는 비밀값 파일의 소유자가 컨테이너 사용자로 바뀌어 `local/up.sh`를 다시 실행하면 실패한다

## 차트 검사

`helm`, `yq`(mikefarah v4), `python3`, Go가 필요하다. `tests/argocd.sh`는 `lua5.1`이나 `luajit`도 필요하다. HTTP 차트 저장소 셋은 기계마다 한 번 등록한다. `Chart.lock`이 있으면 등록 없이는 `helm dependency build`가 실패한다.

```sh
helm repo add temporal https://go.temporal.io/helm-charts
helm repo add langfuse https://langfuse.github.io/langfuse-k8s
helm repo add opensearch https://opensearch-project.github.io/helm-charts
helm dependency build charts/bot-platform
helm lint charts/bot-platform
tests/schema.sh
tests/render-same.sh
go test ./tools/values-diff/...
go run ./tools/values-diff
go test ./tools/deploy-consistency/...   # docker compose도 필요. 컨테이너는 띄우지 않음
go run ./tools/deploy-consistency
tests/argocd.sh
go test ./tools/pg-capacity/...
tests/pg-monitor.sh static               # promtool, amtool이 없으면 docker 필요
tests/obs.sh                             # docker compose와 node도 필요. 컨테이너는 띄우지 않음
tests/obs-collector.sh                   # docker 필요
```

`tools/values-diff`는 다음 셋 중 하나라도 있으면 실패한다(종료 코드 1). 검사 자체를 못 하면 2다. CI는 빌드한 실행 파일을 돌려 두 코드가 그대로 보인다. `go run`은 0이 아닌 종료 코드를 모두 1로 바꾸고 2는 stderr의 `exit status 2`로만 남긴다.

- `values-company.yaml`과 `values-local.yaml` 가운데 한쪽에만 있는 키. `null`은 없는 키로 본다
- `values-diff-allow.yaml`의 `values` 절에 없는데 값이 다른 키
- 두 렌더링의 kind·이름 목록 차이

키 경로는 점으로 나눈다. 키 안의 점은 `\.`, 역슬래시는 `\\`로 출력한다(`{"a.b": 1}`은 `a\.b`, `{a: {b: 1}}`은 `a.b`). 점이 든 키는 `values-diff-allow.yaml`에 이름으로 적을 수 없고 `*`로만 맞는다.

## Helm과 Compose 일치 검사

`tools/deploy-consistency`는 `helm template`과 `docker compose config`의 결과를 사내 예시 값과 로컬 값으로 각각 뽑아 비교한다. 다음 중 하나라도 있으면 실패한다(종료 코드 1). 렌더링이나 설정 파일 읽기에 실패하면 2다. CI는 `values-diff`처럼 빌드한 실행 파일을 돌려 두 코드가 그대로 보인다.

- `versions.yaml`과 다른 이미지. 태그와 다이제스트를 모두 본다
- `config/<서비스>.schema.json`에 없는 환경 변수, 스키마에 있는데 빠진 환경 변수, 형식이 다른 값
- `tools/deploy-consistency/services.yaml`에 없는 컨테이너. `helm test`로만 실행되는 파드는 뺀다
- Postgres가 시작할 때 불러오는 확장이 `services.yaml`의 목록과 다름. 두 대상의 이미지 다이제스트가 같아 버전과 설치된 확장은 이미지 비교로 확인한다

서비스를 더하거나 바꿀 때

- 두 대상에 있는 서비스는 `services.yaml`의 `services`에 짝을 적고 `config/<서비스>.schema.json`을 만든다. 한 대상에만 있으면 `single`에 이유와 함께 적는다
- 비밀값과 파드 주소처럼 시작할 때 정해지는 값은 스키마에 `x-runtime: true`로 적는다. Helm은 `valueFrom`, Compose는 빈 값이어야 한다
- 한 대상에만 있는 환경 변수는 `x-only`(`helm`이나 `compose`)와 이유 `x-why`를 적는다
- 한쪽 정의를 뒤 이슈가 만들면 `pending`에 그 이슈 번호를 적는다. 정의가 모두 들어왔는데 `pending`이 남아 있으면 실패한다

설치는 세 단계다. 명령은 [계약 문서](docs/design/tasks/dp-umbrella.md#설치-명령)에 있다. CI의 `kind-smoke`가 서비스를 켜기 전인 2단계까지 `values-local.yaml`로 kind에 설치하고 Postgres 클러스터, Temporal frontend, Collector가 받은 예제 실행 기록을 확인한다. 사내 클러스터 설치는 아직 돌려 보지 못했다.

```sh
ci/kind/smoke.sh        # 노드 1개짜리 kind 클러스터를 새로 만들고 끝나면 지움. docker, kind, kubectl, crane, openssl과 메모리 12GiB쯤이 필요
tests/kind-smoke.sh     # 준비 안 된 구성요소마다 smoke.sh가 1로 끝나는지. 클러스터가 필요 없음
```

실패하면 이벤트와 파드 로그가 `out/kind-smoke.*`에 남는다. CI에서는 실행 결과의 산출물 `kind-smoke`로 받는다.

Postgres 장애 조치 테스트는 `docker`, `kind`, `kubectl`, `crane`도 필요하다. 노드 4개짜리 kind 클러스터를 새로 만들고 끝나면 지운다.

```sh
tests/cnpg-failover.sh          # 렌더링 검사, 주 파드 삭제, 주 노드 차단, 확인된 커밋 대조
tests/cnpg-failover.sh render   # 렌더링 검사만
tests/cnpg-pitr.sh              # 백업, 임의 시각 복구와 행 대조, 스냅샷 정리, 저장소를 멈춘 아카이브 경보. 노드 1개
tests/cnpg-pitr.sh render       # 렌더링 검사만
tests/cnpg-upgrade.sh           # 마이너, 논리 복제, 실패한 메이저, in-place 메이저와 이전 백업 복구. 노드 3개
tests/cnpg-upgrade.sh render    # 클러스터가 필요 없는 검사만
tests/cnpg-replica.sh           # 데이터센터 전환. kind 클러스터 둘과 저장소 컨테이너. 승격 거부, 계획된 전환, 데이터센터 하나를 끈 전환
tests/cnpg-replica.sh render    # 렌더링 검사만
tests/pool.sh                   # 연결 풀. 아래 셋 전부
tests/pool.sh render            # 두 값 파일의 렌더링과 Compose 설정 대조, 비밀번호 조회 함수의 권한
tests/pool.sh compose           # prepared statement 재사용, 연결 상한에서 대기, 읽기 풀 분리
tests/pool.sh kind              # 주·대기 라우팅, 서비스 역할의 비밀번호 해시 조회 거부, 풀을 거친 장애 조치의 재연결 시간과 실패 요청 수. 노드 4개
```

사내 클러스터의 Postgres 이미지는 [업그레이드 런북](docs/runbooks/postgres-upgrade.md)대로 스크립트로 먼저 올리고 버전 PR을 나중에 병합한다. 차트의 정책이 다른 경로의 이미지 변경을 거부한다.

Temporal 서버도 [업그레이드 런북](docs/runbooks/temporal-upgrade.md)대로 스크립트로 먼저 올리고 버전 PR을 나중에 병합한다. 여기에는 거부하는 정책이 없어, 먼저 병합하면 확인 없이 바뀐다.

접속 TLS와 감사 로그 테스트도 같은 도구와 `openssl`이 필요하다.

```sh
tests/pg-security.sh          # 평문 거부, 복제 인증서, 감사 기록과 OpenSearch 전송
tests/pg-security.sh render   # 렌더링 검사만
```

Temporal persistence 부하 테스트는 `docker`, Go, `openssl`, `yq`가 필요하다. `temporal-pg`와 Temporal을 새 Compose 프로젝트로 띄우고 끝나면 지운다.

```sh
loadtest/temporal/persistence/test.sh          # 두 저장소가 다른 DB인지 Helm과 Compose 렌더링으로 확인. helm과 docker compose도 필요. 컨테이너는 띄우지 않음
loadtest/temporal/persistence/run.sh --smoke   # 짧은 부하로 도구를 확인. 문턱은 판정하지 않음
loadtest/temporal/shards/run.sh --smoke        # history shard 수 512와 1024로 위 부하를 차례로 돌림. shard 수는 고르지 않음
```

노드를 비워도 워크플로가 이어지는지는 노드 4개짜리 kind 클러스터에서 확인한다. `docker`, `helm`, `yq`, Go, `openssl` 3, `kind`, `kubectl`, `crane`이 필요하고 만든 것은 끝나면 지운다.

```sh
tests/temporal.sh            # 아래 셋 전부
tests/temporal.sh render     # shard 수, PDB, 자원, 연결 상한, 네임스페이스를 Helm과 Compose에서 대조. 컨테이너는 띄우지 않음
tests/temporal.sh compose    # 단일 서버의 네임스페이스와 워크플로 실행. Docker Engine 28 이상
tests/temporal.sh kind       # 워커 노드를 하나씩 비우며 공백 측정, 두 번째 축출 거부
```

Temporal의 접속 거부와 인증서 교체도 같은 도구로 확인한다.

```sh
(cd temporal-server && go test -race ./...)   # 권한 표, 시작 거부, 거부 기록
tests/temporal-authz.sh          # 배포 이미지의 실행 파일과 소스 대조, 실제 인증서로 거부 확인. crane 필요
tests/temporal-authz.sh static   # 검사가 없는 이미지와 우회하는 설정의 거부. 컨테이너는 띄우지 않음

tests/temporal-mtls.sh           # 아래 셋 전부
tests/temporal-mtls.sh render    # 인증서 검증, 다시 읽는 간격, 만료 경보를 Helm과 Compose에서 대조
tests/temporal-mtls.sh compose   # 인증서 없는 접속과 다른 CA 거부, 봇 인증서의 서비스 사이 포트 접속 거부, certs.sh로 교체하는 동안의 공백 측정
tests/temporal-mtls.sh kind      # 서버 파드 12개에서 cert-manager로 두 번 교체하는 동안의 공백 측정
```

Temporal 경보는 규칙 테스트와 Compose에서 실제로 울리는 확인으로 나뉜다. `promtool`이 없으면 `docker`로 돌린다.

```sh
tests/temporal-monitor.sh static   # 규칙 테스트, Helm과 Compose와 대시보드 대조. helm, yq, python3 필요
tests/temporal-monitor.sh live     # 지표 이름과 경보 발화 확인. 30분쯤 걸림. docker, yq, Go, openssl 3 필요. Docker Engine 28 이상
```

## 값 파일

로컬은 `-f values-local.yaml` 하나를 준다. 사내는 자리표시자(`.invalid`)를 채운 파일을 함께 준다. 자리표시자가 남으면 렌더링이 실패한다.

```sh
cp tests/fixtures/values/company-site.yaml values-company.private.yaml   # 실제 값으로 고침. git 밖
helm template bot-platform charts/bot-platform -n bot-platform \
  -f values-company.yaml -f values-company.private.yaml
```

## Compose 기동

`docker compose`와 `yq`(mikefarah v4), `python3`가 필요하다. Temporal과 Postgres는 인증서 Secret(`temporal-*-tls`, `*-pg-server-tls`), 프록시는 `edge-tls`가 비밀값 폴더에 있어야 시작한다.

```sh
docker compose --env-file env/local.env -f compose/compose.yaml config -q
tests/compose.sh          # 규칙과 env 파일 검사. 컨테이너를 띄우지 않음
```

개인 맥은 `local/up.sh`가 아래를 차례로 한다.

```sh
local/preload.sh
local/secrets.sh files
compose/tls/certs.sh issue out/secrets
compose/proxy/cert.sh issue out/secrets webhook.localhost
compose/deploy.sh env/local.env
```

사내 서버는 `env/company.env`의 빈 값을 `env/company.private.env`(git 밖)에 채우고 먼저 규칙을 검사한다. 빈 값이 남거나 원격 백업 저장소가 `none`이면 실패한다.

```sh
tests/compose.sh check env/company.env env/company.private.env
PG_INIT=allow compose/deploy.sh env/company.env env/company.private.env     # PG_INIT=allow는 첫 설치에만
```

전체 구성을 임시 비밀값으로 띄워 확인하는 스모크는 `ci/compose/smoke.sh`다. 메모리 10GiB쯤이 필요하고 끝나면 자기가 띄운 프로젝트만 지운다. 실패하면 `out/compose-smoke/`에 컨테이너 상태와 로그가 남는다.

- Postgres 경보가 울렸을 때: [런북 색인](docs/runbooks/postgres/README.md)
- Temporal 경보가 울렸을 때: [경보별 절차](docs/runbooks/temporal/alerts.md)
- Postgres 서버 2대 구성, 승격, 동기 복제: [수동 승격 런북](docs/runbooks/postgres-manual-promote.md). 새 서버나 특정 시각으로 복구: [백업 복구 런북](docs/runbooks/postgres-compose-restore.md)
- 이미지를 올릴 때: [업그레이드 런북](docs/runbooks/compose-upgrade.md). 백업을 확인하고 하나씩 교체하며, 정상이 되지 않으면 전 이미지로 되돌림
- 서버 준비: `vm.max_map_count`는 262144 이상, `OPENSEARCH_DATA` 폴더의 소유자는 uid 1000
- 포트는 `proxy`만 열 수 있음. 다른 서비스는 `docker compose exec`로 들어감
- 프록시는 웹훅 두 경로만 관문으로 넘김. 앞단과 Jira의 주소를 채우는 방법은 [웹훅 인바운드](docs/design/ingress.md#발신-ip)

## 스키마 마이그레이션

서비스 이미지의 `/migrations/NNNN_이름.sql`을 배포 전에 적용한다. Helm은 `pre-install,pre-upgrade` Job, Compose는 `compose/deploy.sh`가 실행한다. 실패하면 새 서비스를 시작하지 않고 돌던 서비스는 이전 스키마로 계속 돈다. 파일 규약과 서비스를 더하는 방법은 [계약 문서](docs/design/tasks/dp-migrate.md)에 있다.

- 표 잠금을 5초 넘게 기다리거나 파일 하나가 30초를 넘으면 실패한다. 다시 실행하면 이어서 적용한다
- 열이나 표를 없애는 변경은 두 배포로 나눈다. 앞 배포에서 쓰지 않게 만들고 다음 배포에서 `-- bot-migrate: contract after=<번호>`를 적은 파일로 지운다
- 한 번 적용한 파일을 고치면 실패한다. 새 번호로 고친다

```sh
go test -race ./tools/migrate/...   # DB가 필요 없는 테스트
tests/migrate.sh                    # Postgres 컨테이너와 임시 Compose 프로젝트를 띄우고 끝나면 지움. docker, openssl도 필요
tests/migrate-kind.sh               # 같은 시나리오를 Helm과 kind로. kind, kubectl, crane도 필요
```

실패한 Job의 로그는 `kubectl -n bot-platform logs job/migrate-<서비스>`로 본다.

## 아웃바운드

봇 서비스는 구성요소별 프록시(`egress-<구성요소>:3128`)로만 나가고, 프록시는 `egress-allow.yaml`의 호스트만 통과시킨다. 구조와 새 서비스를 더하는 방법은 [아웃바운드와 네트워크 정책](docs/design/egress.md)에 있다.

```sh
tests/egress.sh static    # 목록 대조와 렌더링
tests/egress.sh           # 전부. docker, crane, kind, kubectl이 필요. 만든 컨테이너와 클러스터는 끝나면 지움
```

## 비밀값

`.env`(git 밖, 권한 0600)에서 비밀값 파일이나 Secret을 만든다. 변수 이름, 사내 시크릿 저장소 연동은 [비밀값](docs/design/secrets.md)에 있다.

```sh
chmod 600 .env
local/secrets.sh files                          # Compose용 out/secrets/<Secret>/<키>
local/secrets.sh k8s --context kind-<클러스터>  # 로컬 kind의 Secret
local/secrets.sh external --store <저장소 이름> # 사내용 ExternalSecret 매니페스트
```

## 이미지 사전 적재

VM 안에서 레지스트리에 못 나가는 환경이 있어 호스트에서 `crane`으로 받아 넣는다. `crane`, `docker`, `yq`(mikefarah v4)가 필요하고 kind에는 `kind`도 필요하다.

```sh
tools/images.sh                          # repository:tag@digest 목록
local/preload.sh                         # docker(Compose)에 적재
local/preload.sh --kind <클러스터>       # kind 노드에 적재
```

- 받은 index, manifest, config, layer의 sha256이 고정 다이제스트에서 이어지지 않으면 적재하지 않는다
- 이미 그 다이제스트가 있으면 받지 않는다
- docker는 containerd 이미지 저장소가 필요하다. 예전 저장소는 적재한 이미지를 다이제스트로 찾지 못해 스크립트가 실패한다
- kind에는 `kind load image-archive` 대신 노드의 `ctr images import`를 쓴다. 이 기기 플랫폼만 담은 아카이브라 모든 플랫폼을 요구하는 `kind load`는 실패한다
- 목록에는 `prerequisites`의 cert-manager 이미지도 들어간다

검사는 `tests/images.sh`이고 네트워크와 docker 데몬을 쓰지 않는다.

## 환경별로 달라도 되는 값

- 레플리카·인스턴스 수와 자원, 보관 기간
- 도메인과 인증서 발급자(사내 CA, 로컬 자체 서명)
- 웹훅 앞단과 Jira의 주소
- 비밀값 출처(사내 시크릿 저장소나 서버의 0600 파일, 로컬 `.env`)
- 아웃바운드(허용 목록 프록시 다음에 사내는 회사 프록시, 로컬은 직접)
- IdP(사내 SSO, 로컬 개발용 OIDC)

이 밖의 키가 다르면 CI가 실패한다.
