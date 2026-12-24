# 운영 Compose 구성 계약

- 작업: `dp.compose` (#14). 구현은 `dp.compose.impl`
- 근거: ADR-0004(형태 C), ADR-0005, ADR-0006, `docs/design/postgres.md`, `docs/design/infra-sizing.md`, `docs/design/tasks/dp-values.md`
- 확인 표시: 「시제품 확인」은 2026-12-22에 저장소 밖 사본에 이 계약대로 만들어 Docker Compose 5.6.0, Docker Engine 29.5.2(arm64 리눅스 VM)에서 돌려 본 결과. 「구현 확인」은 2026-12-23에 GitHub Actions `ubuntu-24.04`(amd64, 메모리 16GB, Docker Engine 28.0.4, Compose 2.38.2)에서 `env/local.env`로 전체를 띄운 결과

## 목표

- `compose/deploy.sh env/<대상>.env` 하나로 쿠버네티스 없는 서버와 개인 맥에 같은 구성을 띄움
- 헬스체크, 자원 상한, 재시작 정책, 로그 회전이 빠진 서비스와 바깥에 열린 포트를 병합과 배포 전에 거부
- 뒤 작업은 자기 구성요소 파일만 고침

## 범위 밖

| 항목 | 맡는 이슈 |
|---|---|
| `compose/obs.yaml`의 내용(OTel Collector, Langfuse, ClickHouse, Keeper, Valkey, SeaweedFS) | #13 |
| `compose/proxy.yaml`의 내용(TLS 종료, 웹훅 경로) | #11 |
| Temporal UI의 SSO, Langfuse와 Temporal UI의 프록시 경로 | #32, #11 |
| `compose/egress.yaml`의 내용(아웃바운드 프록시) | #10 |
| `compose/migrate.yaml`의 내용(마이그레이션 일회성 서비스) | #23 |
| pgBackRest, 스트리밍 대기, Postgres TLS, pgAudit 규칙 | #28 |
| 비밀값 파일 만들기, 인증서 발급 | #8, #9 |
| CI 기동 스모크, Helm과의 키 일치 검사 | #16, #15 |
| Authorizer를 넣은 Temporal 서버 | #34 |
| 봇 서비스 | 서비스 저장소가 이미지를 낸 뒤 버전 PR |

- 이슈 #14의 할 일 가운데 리버스 프록시와 관측 구성요소는 위 이슈의 파일로 채워짐. #14의 완료 조건 「CI 스모크 통과」는 #16에서 채워지므로 구현 PR은 `Refs #14`로 열고 이슈를 닫지 않음

## 결정

### 구성요소별 파일과 소유자

| 파일 | 서비스 | `dp.compose.impl`이 하는 일 | 이후 소유 |
|---|---|---|---|
| `compose/compose.yaml` | 없음 | `name`, `include`, `networks`만 | #14 |
| `compose/postgres.yaml` | `runtime-pg`, `ontology-pg`, `temporal-pg`, `langfuse-pg`. #28이 `<이름>-pg-backup` 넷, `backup-relay`, `pgbackrest-files`를, #24가 `runtime-pg-roles`, `ontology-pg-roles`를 더함 | 구현 | #28, #24 |
| `compose/pg-exporter.yaml`, `compose/monitor/prometheus.yaml` | `<이름>-pg-exporter` 넷, `node-exporter`, `prometheus`, `alertmanager`, 일회성 `monitor-owner`([모니터링](../postgres.md#모니터링과-경보)) | #26이 만듦 | #26 |
| `compose/postgres/pair.yaml` | `postgres-peer`. 서버 2대 구성에서만 `-f`로 더함 | #28이 만듦 | #28 |
| `compose/data.yaml` | `temporal-schema`, `temporal`, `temporal-ui`, `opensearch`, `pg-audit-index`, `pg-audit`([감사 로그](../postgres.md#감사-로그)) | 구현 | #32, #33, #34 |
| `compose/services.yaml` | `secrets-owner`, `pgbouncer` | 구현 | #14. 봇 서비스가 여기에 들어감 |
| `compose/obs.yaml` | `otel-collector`, `langfuse-web`, `langfuse-worker`, `clickhouse`, `clickhouse-keeper`, `valkey`, `seaweedfs`, `obs-daily`, 일회성 `otel-probe`, `langfuse-buckets`([관측 구성](../obs.md)) | main에 있으면 아래 규칙에 맞게 고침, 없으면 빈 파일 | #13 |
| `compose/proxy.yaml` | `proxy`([웹훅 인바운드](../ingress.md)) | 같음 | #11 |
| `compose/egress.yaml` | `egress-gateway`, `egress-worker`, `egress-outbox`, `egress-guard`, `egress-obs` | 같음 | #10 |
| `compose/migrate.yaml` | `migrate-install`, `migrate-<서비스>`. 첫 서비스 PR이 채움(`dp-migrate.md`) | 빈 목록과 볼륨 `migrate-bin` | #23 |

- 빈 파일은 `# 소유: #<번호>` 한 줄과 `services: {}`. `include`에 없는 파일이 있으면 `config`가 실패하므로(시제품 확인) 목록과 파일을 처음부터 다 둠. 뒤 작업은 `compose.yaml`을 고치지 않음
- 다른 파일의 서비스, 네트워크, `secrets`는 이름으로 참조할 수 있음(시제품 확인)
- 서비스 이름 하나는 파일 하나에만 적음. 두 파일에 같은 이름이 있으면 Compose 5.6.0은 경고 없이 먼저 읽은 쪽만 쓰고 0으로 끝남(시제품 확인). [명세](https://docs.docker.com/reference/compose-file/include/)는 경고를 낸다고 적고 있어 실제 동작과 다름. 테스트로 막음
- 네트워크는 `compose.yaml`에만 선언. 다른 파일이 같은 이름을 다르게 선언해도 오류가 나지 않음(시제품 확인)

```yaml
name: bot-platform

include:
  - postgres.yaml
  - pg-exporter.yaml
  - data.yaml
  - obs.yaml
  - services.yaml
  - proxy.yaml
  - egress.yaml
  - migrate.yaml

# internal 네트워크에는 바깥으로 나가는 경로가 없음. 다른 파일은 이름만 참조하고 다시 선언하지 않음
# isolated: 브리지에 호스트 주소를 두지 않아 컨테이너가 호스트에서 도는 서비스에도 닿지 못함. Docker Engine 28 이상
x-internal: &internal
  internal: true
  driver_opts: {com.docker.network.bridge.gateway_mode_ipv4: isolated}

networks:
  data: *internal
  app: *internal
  # 지표 수집과 알림. 다른 서비스는 붙지 않음
  monitor: *internal
  edge: {}
  # backup-relay가 원격 백업 저장소로 나가는 길
  backup: {}
  # 바깥 경로가 있는 egress에는 egress-* 프록시만 붙음. 봇 서비스는 자기 프록시의 네트워크 하나에만 붙음
  egress: {}
  egress-gateway: *internal
  egress-worker: *internal
  egress-outbox: *internal
  egress-guard: *internal
  egress-obs: *internal
```

### 네트워크

| 이름 | 바깥 경로 | 붙는 서비스 |
|---|---|---|
| `data` | 없음(`internal`) | Postgres 넷, `pgbouncer`, `temporal`, `temporal-schema`, ClickHouse, Keeper, Valkey, SeaweedFS |
| `app` | 없음(`internal`) | `pgbouncer`, `temporal`, `temporal-ui`, `opensearch`, `pg-audit`, `otel-collector`, Langfuse, 봇 서비스, `proxy` |
| `monitor` | 없음(`internal`) | `*-pg-exporter`, `node-exporter`, `prometheus`, `alertmanager` |
| `edge` | 있음 | `proxy`만 |
| `backup` | 있음 | `backup-relay`만. 원격 백업 저장소로 나가는 길 |
| `replication` | 있음 | `postgres-peer`만. 서버 2대 구성(`compose/postgres/pair.yaml`)에만 있음 |
| `egress` | 있음 | `egress-*` 프록시만 |
| `egress-<구성요소>` 다섯 | 없음(`internal`) | 그 프록시와 그 구성요소의 봇 서비스. `egress-obs`는 `obs-daily`와 `alertmanager` |

- Langfuse는 `data`와 `app`에 함께 붙음
- `app`에서 바깥 IP로 접속하면 `Network is unreachable`(시제품 확인). 외부 호출은 `compose/egress.yaml`의 프록시로만 나감([아웃바운드와 네트워크 정책](../egress.md))
- 별칭으로 Helm 서비스 이름(`temporal-pg-rw`, `bot-platform-temporal-frontend`, `opensearch-cluster-master`, `bot-platform-s3-all-in-one` 등)을 줘서 접속 주소 환경 변수의 값이 Helm과 같게 함

### 포트

- 포트를 여는 서비스는 `proxy` 하나. 서버 2대 구성에서는 `postgres-peer`가 `PG_REPLICATION_ADDRESS`의 15432~15435를 더 엶. 호스트 주소는 `PROXY_BIND_ADDRESS`이고 루프백이나 사설 대역만 허용. 주소를 생략하거나 `0.0.0.0`, `::`이면 거부
- 디버깅은 `docker compose exec`로 함. 로컬에서도 다른 서비스의 포트를 열지 않음
- Docker가 연 포트는 ufw 규칙보다 먼저 처리됨([Docker 문서](https://docs.docker.com/engine/network/packet-filtering-firewalls/)). 서버 방화벽만 믿지 않고 바인딩 주소로 막음
- Langfuse와 Temporal UI는 OIDC 설정이 들어오기 전에는 프록시 경로를 만들지 않음. 경로를 여는 PR과 SSO를 켜는 PR이 같아야 함

### 비밀값 파일의 소유자를 컨테이너 사용자로

- 비밀값은 `<BOT_SECRETS_DIR>/<Secret 이름>/<키>` 파일(#8의 형식, 0600)을 `secrets:`의 `file:`로 붙임. Secret 이름과 키는 Helm과 같음
- 파일 출처의 secret은 바인드 마운트라 `uid`·`gid`·`mode`가 무시됨(Compose 경고로 확인). 리눅스에서는 소유자가 다른 0600 파일을 읽지 못해 `temporal-schema`가 `Permission denied`로 끝남(시제품 확인)
- 맥의 virtiofs 공유 폴더에서는 읽는 사용자가 소유자로 보여 이 문제가 드러나지 않음(시제품 확인). 맥에서 통과한 것을 서버 통과로 적지 않음
- 규칙: 파일 하나의 소유자는 그 값을 쓰는 클라이언트 쪽 컨테이너 사용자. 같은 파일을 읽는 서버 쪽 컨테이너(Postgres, PgBouncer, Valkey, ClickHouse, SeaweedFS)는 root로 시작해 읽고 권한을 내려놓음
- 소유자는 일회성 서비스 `secrets-owner`가 맞춤. `up`마다 다시 실행되고(시제품 확인) 끝나기 전에는 클라이언트가 시작하지 않음

| uid | Secret |
|---|---|
| 1000 | `temporal-pg-app`, `temporal-internode-tls`, `temporal-frontend-tls`, `temporal-web-tls`, `temporal-web-oidc`, `opensearch-admin` |
| 1001 | `langfuse-app`, `langfuse-pg-app`, `langfuse-redis-auth`, `langfuse-clickhouse`, `langfuse-s3`, `langfuse-oidc` |
| 101 | `edge-tls`(#11이 만드는 프록시 인증서) |
| 바꾸지 않음 | `runtime-pg-app`, `ontology-pg-app`, 서비스 역할의 `*-db`, `*-pg-server-tls`, `pgbouncer-tls`, `postgres-replication`, `postgres-backup-cipher`, `postgres-backup-s3`. root로 시작하는 컨테이너만 읽음 |

- uid는 이미지 설정에서 읽은 값(Temporal·OpenSearch 1000, Langfuse 1001). 이미지를 올릴 때 다시 확인
- 비밀값을 환경 변수로만 받는 이미지는 시작 명령에서 파일을 읽어 `export`한 뒤 `exec`. 그 변수는 `environment`에 빈 값으로 적음. 값은 `docker inspect`에 남지 않고 #15는 키 집합을 볼 수 있음
- 값이나 인증서를 바꾼 뒤에는 `up -d --force-recreate <서비스>`

### 설정 내용이 바뀌면 컨테이너를 다시 만들기

- `configs`의 내용만 바꾸고 `up -d`를 하면 컨테이너가 그대로 남아 옛 설정으로 돎(시제품 확인). 라벨 값을 바꾸면 다시 만들어짐(시제품 확인)
- `configs`를 쓰는 서비스는 라벨 `bot-platform.config`에 내용의 해시를 적음. 계산: 설정을 이름순으로 놓고 `<이름>\0<내용>\0`을 이어 붙인 SHA-256의 앞 12자리. 테스트가 렌더링 결과와 대조하고 기대값을 알려 줌
- 설정 내용에 `${...}` 보간을 쓰지 않음. 대상마다 해시가 달라져 라벨을 적을 수 없음. 환경마다 다른 값은 `environment`로 넘김

### Postgres

- 이미지는 Helm과 같은 `ghcr.io/cloudnative-pg/postgresql`. 진입점과 초기화 기능이 없어(이미지 설정 확인) `compose/postgres/entrypoint.sh`를 붙임
- 볼륨은 컨테이너마다 데이터와 WAL 둘. `initdb --waldir`로 나눔(시제품 확인)
- superuser는 컨테이너 안 유닉스 소켓의 peer 인증만. 네트워크로는 `pg_hba.conf`에 앱 역할, 서비스 역할, 비상 역할과 그 DB만 있음(원격 superuser 거부를 시제품 확인)
- `stop_signal: SIGINT`(빠른 종료). 이 이미지에는 종료 신호 설정이 없어 Docker 기본값 SIGTERM이 가고 모든 접속이 끊길 때까지 기다림([PostgreSQL 문서](https://www.postgresql.org/docs/18/server-shutdown.html))
- 빈 데이터 디렉터리 보호: `PG_INIT=deny`면 초기화를 거부. 디스크 마운트가 빠진 채 재부팅했을 때 빈 DB로 서비스가 시작되는 일을 막음. 데이터만 비고 WAL이 남아 있으면 `allow`여도 거부(둘 다 시제품 확인)
- 초기화는 `pgdata.init`에서 끝낸 뒤 `pgdata`로 이름을 바꿈. 중간에 죽으면 다음 시작 때 지우고 처음부터 다시 함
- `PG_INIT`은 빈 볼륨에만 쓰임. `allow`는 새 DB, `standby`는 상대 서버에서 복제, `restore`는 백업에서 복구, `deny`는 거부
- `pg_hba.conf`는 시작할 때마다 진입 스크립트가 다시 씀. 손으로 고친 내용은 남지 않음
- `runtime-pg`와 `ontology-pg`의 역할과 비밀번호는 `<이름>-pg-roles`가 배포마다 맞춤([역할](../roles.md)). `temporal-pg`와 `langfuse-pg`는 비밀번호 파일을 바꿔도 이미 만든 역할의 비밀번호가 바뀌지 않음

### Temporal

- 한 프로세스에 네 서비스. [소규모 배포 문서](https://docs.temporal.io/self-hosted-guide/small-deployment)의 구성이고 shard 512를 첫 시작 전에 정함
- 설정 파일은 Helm이 렌더링한 `config_template.yaml`과 같은 구조. 다른 곳은 로그 수준 `info`, `publicClient.hostPort` `127.0.0.1:7233`, 두 datastore의 `maxConns: 10`·`maxIdleConns: 10`
- 연결 상한이 없으면 Temporal이 `temporal-pg`의 연결 100개를 다 써서 `too many clients already`가 나고 `temporal-schema`가 실패함(시제품 확인). 상한은 서비스 4개 × 저장소 2개 × 10 = 80개로 잡음(계산값). 적용한 뒤 워크플로가 없는 상태에서 관측한 최대는 28개, 거부 0건
- frontend와 internode 모두 mTLS. 클라이언트 인증서가 없는 접속은 거부(시제품 확인). 인증서 이름은 `dp-values.md`와 같음
- 서버는 Authorizer가 없다는 경고를 남기고 시작함. ADR-0005에 따라 #34가 끝나기 전에는 사내에 배포하지 않음

### OpenSearch

- `discovery.type: single-node`를 쓰지 않고 Helm과 같은 변수(`node.name`, `cluster.initial_master_nodes`, `discovery.seed_hosts`)를 씀. 이 방식은 부트스트랩 검사가 적용되므로 서버 호스트의 `vm.max_map_count`가 262144 이상이어야 함. 컨테이너가 바꾸지 않으므로 서버 준비 때 설정([설치 문서](https://docs.opensearch.org/latest/install-and-configure/install-opensearch/index/))

### 이미지

- Compose 파일에 `repository:tag@digest` 전체를 적고 `versions.yaml`과 대조
- `versions.yaml`의 `images`는 `tests/schema.sh`가 Helm 렌더링 결과와 같은지 비교하므로 Compose에만 나오는 이미지는 새 목록 `composeImages`에 둠. 항목 형식은 `images`와 같고 `tools/images.sh`가 함께 출력
- 첫 항목은 PgBouncer: `ghcr.io/cloudnative-pg/pgbouncer`, `1.26.2-202612211230-trixie`, `sha256:8de393efefa500815547af9008474a8af5ae7b1d50ef2197a027443c345d7b28`. CNPG `Pooler`가 차트에 들어오면 `images`로 옮김

## 공개 인터페이스

### 명령

```sh
# 로컬. PG_INIT=allow가 기본. local/up.sh가 차례로 실행
local/preload.sh
local/secrets.sh files
compose/tls/certs.sh issue out/secrets
compose/proxy/cert.sh issue out/secrets webhook.localhost
compose/deploy.sh env/local.env

# 사내 서버. 회사 값은 env/company.private.env(git 밖). 뒤의 파일이 우선함
tests/compose.sh check env/company.env env/company.private.env
PG_INIT=allow compose/deploy.sh env/company.env env/company.private.env     # 첫 설치에만 PG_INIT=allow
```

- `compose/deploy.sh`는 `migrate-*`를 먼저 실행하고 모두 성공하면 `up -d --wait`. `up`을 바로 쓰면 마이그레이션이 실패했을 때 옛 서비스가 이미 지워진 뒤임(`dp-migrate.md`). env에 `PG_PEER_ADDRESS`가 있으면 `postgres/pair.yaml`도 더함
- `local/secrets.sh`는 #8, `compose/tls/certs.sh`는 #9가 만듦. 서버에서는 파일 소유자가 바뀐 뒤 `certs.sh`를 root로 실행해야 함
- 셸에 있는 같은 이름의 변수가 env 파일보다 우선함([우선순위](https://docs.docker.com/compose/how-tos/environment-variables/variable-interpolation/), 시제품 확인). 테스트와 `check`는 `env -i`로 환경을 비우고 렌더링. 첫 설치의 `PG_INIT=allow`는 이 우선순위를 씀
- `include`한 파일은 `compose/.env`가 있으면 `--env-file`을 준 때에도 기본값으로 읽음(시제품 확인). `compose/.env`를 두지 않음

### env 파일

- 두 파일의 키는 같고 값은 모두 다름. 값이 같으면 env에 두지 않고 Compose 파일에 적음
- 비밀값을 넣지 않음. 이름이 아래 정규식에 맞는 키를 거부. 서비스의 `environment`에도 같은 규칙을 쓰고 빈 값만 허용

```text
(PASSWORD|SECRET|TOKEN|SALT|PRIVATE_KEY|ENCRYPTION_KEY|ACCESS_KEY|ACCESS_KEY_ID|API_KEY)$
```

- 회사가 정하는 값은 `env/company.env`에 빈 값. Compose 파일은 모든 변수를 `${이름:?}`로 읽어서 채우지 않으면 `config`와 `up`이 실패함(시제품 확인)
- 테스트는 `tests/fixtures/compose/company-site.env`의 예시 값(`example.com`, `10.0.0.10`)을 비공개 파일 자리에 씀

이 작업이 읽는 키

| 키 | company | local |
|---|---|---|
| `BOT_SECRETS_DIR` | `/etc/bot-platform/secrets` | `../out/secrets` |
| `PG_INIT` | `deny` | `allow` |
| `<이름>_PG_DATA`, `<이름>_PG_WAL`(이름은 `RUNTIME`, `ONTOLOGY`, `TEMPORAL`, `LANGFUSE`) | 빈 값 | `<이름>-pg-data`, `<이름>-pg-wal`(소문자) |
| `<이름>_PG_CPUS` | `2` | `1` |
| `<이름>_PG_MEMORY` | `1G`. `TEMPORAL`은 `2G` | `384M` |
| `<이름>_PG_SHARED_BUFFERS` | 메모리의 25%: `256MB`, `512MB` | `96MB` |
| `PGBOUNCER_CPUS` | `0.5` | `0.25` |
| `PGBOUNCER_MEMORY` | `256M` | `64M` |
| `TEMPORAL_CPUS` | `2` | `1` |
| `TEMPORAL_MEMORY` | `1792M` | `768M` |
| `TEMPORAL_UI_CPUS` | `0.5` | `0.25` |
| `TEMPORAL_UI_MEMORY` | `256M` | `128M` |
| `OPENSEARCH_DATA` | 빈 값 | `opensearch-data` |
| `OPENSEARCH_CPUS` | `2` | `1` |
| `OPENSEARCH_MEMORY` | `4G` | `1536M` |
| `PG_AUDIT_DATA` | 빈 값 | `pg-audit-data` |
| `OPENSEARCH_JAVA_OPTS` | `-Xms2g -Xmx2g` | `-Xms768m -Xmx768m` |

뒤 작업이 읽는 키. env 파일은 여러 작업이 함께 쓰므로 여기서 한 번에 정함

| 키 | company | local | 읽는 이슈 |
|---|---|---|---|
| `PROXY_BIND_ADDRESS` | 빈 값 | `127.0.0.1` | #11 |
| `PROXY_HTTPS_PORT` | `443` | `8443` | #11 |
| `WEBHOOK_HOST` | 빈 값 | `webhook.localhost` | #11 |
| `WEBHOOK_TRUSTED_PROXIES` | 빈 값 | `127.0.0.1/32` | #11 |
| `WEBHOOK_JIRA_ALLOW` | 빈 값 | `127.0.0.1/32` | #11 |
| `TEMPORAL_HOST` | 빈 값 | `temporal.localhost` | #32 |
| `CODEC_HOST` | 빈 값 | `codec.localhost` | #35 |
| `LANGFUSE_URL` | 빈 값 | `https://langfuse.localhost:8443` | #13 |
| `OIDC_ISSUER_URL` | 빈 값 | `http://dev-oidc:5556` | #13, #32 |
| `OIDC_ADMIN_GROUP` | 빈 값 | `bot-platform-admin` | #32 |
| `OIDC_VIEWER_GROUP` | 빈 값 | `bot-platform-viewer` | #32 |
| `LANGFUSE_RETENTION_DAYS` | `90` | `7` | #13 |
| `EGRESS_PROXY_URL` | 빈 값 | `none` | #10 |
| `EGRESS_NO_PROXY` | 빈 값 | `none` | #10 |
| `POSTGRES_BACKUP_ENDPOINT_URL` | 빈 값 | `none` | #28 |
| `POSTGRES_BACKUP_BUCKET` | 빈 값 | `postgres-backup` | #28 |
| `POSTGRES_BACKUP_RETENTION_DAYS` | `35` | `7` | #28 |
| `POSTGRES_BACKUP_DATA` | 빈 값 | `postgres-backup-data` | #28 |
| `RESTORE_CHECK_DATA` | 빈 값 | `restore-check-data` | #39 |
| `OTEL_COLLECTOR_CPUS`, `OTEL_COLLECTOR_MEMORY` | `1`, `512M` | `0.5`, `384M` | #13 |
| `LANGFUSE_WEB_CPUS`, `LANGFUSE_WEB_MEMORY` | `2`, `2560M` | `1`, `1G` | #13 |
| `LANGFUSE_WORKER_CPUS`, `LANGFUSE_WORKER_MEMORY` | `2`, `2560M` | `1`, `1G` | #13 |
| `CLICKHOUSE_CPUS`, `CLICKHOUSE_MEMORY` | `4`, `6G` | `1`, `2G` | #13 |
| `CLICKHOUSE_KEEPER_CPUS`, `CLICKHOUSE_KEEPER_MEMORY` | `0.5`, `1G` | `0.25`, `256M` | #13 |
| `VALKEY_CPUS`, `VALKEY_MEMORY` | `1`, `1G` | `0.25`, `128M` | #13 |
| `SEAWEEDFS_CPUS`, `SEAWEEDFS_MEMORY` | `2`, `2G` | `0.5`, `512M` | #13 |
| `PROMETHEUS_DATA`, `ALERTMANAGER_DATA` | 빈 값 | `<서비스 이름>-data` | #26 |
| `OTEL_COLLECTOR_DATA`, `CLICKHOUSE_DATA`, `CLICKHOUSE_KEEPER_DATA`, `VALKEY_DATA`, `SEAWEEDFS_DATA` | 빈 값 | `<서비스 이름>-data` | #13 |

- `*_DATA`와 `*_WAL`은 볼륨 이름이나 절대 경로. 로컬은 이름 있는 볼륨, 사내는 데이터 디스크와 WAL 디스크의 경로(예: `/srv/bot-platform/wal/runtime-pg`). 짧은 문법 `${키:?}:<컨테이너 경로>`로 적으면 두 형식을 모두 받음(시제품 확인)
- `EGRESS_PROXY_URL=none`은 직접 연결, `EGRESS_NO_PROXY=none`은 추가 예외 없음. 빈 값을 채우지 않은 값과 구분하려고 둠
- `POSTGRES_BACKUP_ENDPOINT_URL=none`은 원격 저장소 없음. 처음에 정한 `http://seaweedfs:8333`은 같은 기기라 지키는 것이 없고 SeaweedFS가 없으면 `up --wait`가 실패해 바꿈. `check`는 `none`을 거부
- `POSTGRES_BACKUP_DATA`는 데이터와 다른 디스크의 경로. 네 클러스터가 함께 씀
- 서버 2대 구성의 `PG_PEER_ADDRESS`, `PG_PEER_SOURCE`, `PG_REPLICATION_ADDRESS`는 `pair.yaml`을 더할 때만 읽으므로 두 env에 두지 않고 `env/company.private.env`에 적음
- 아래 합계에는 값이 같아 env에 없는 상한이 빠져 있음: `<이름>-pg-backup` 128M × 4, `pg-audit` 256M, `backup-relay` 64M, `<이름>-pg-exporter` 64M × 4, `node-exporter` 64M, `prometheus` 512M, `alertmanager` 128M
- 메모리 합계는 local 9,408MiB, company 26.75GiB. 상한은 local 10GiB(맥 VM), company 36GiB(48GiB에서 에이전트 8, 운영체제 2, 봇 서비스 2를 뺀 값)
- 숫자는 `infra-sizing.md`의 1단계와 2단계 최소 열을 나눈 추정값. CPU 상한의 합계는 코어 수를 넘으며 예약이 아닌 최대치임

### 모든 서비스에 붙는 항목

| 항목 | 상시 서비스 | 일회성 서비스 |
|---|---|---|
| `restart` | `unless-stopped` | `"no"`. 다른 서비스가 `service_completed_successfully`로 기다려야 함 |
| `healthcheck` | 필수. `interval` 10초, `timeout` 5초, `retries` 6이 기본 | 없음 |
| `deploy.resources.limits` | `cpus`, `memory`, `pids` | 같음 |
| `logging` | `json-file`, `max-size: 10m`, `max-file: "5"` | 같음 |
| `cap_drop` | `[ALL]`. 필요한 권한만 `cap_add` | 같음 |
| `security_opt` | `["no-new-privileges:true"]` | 같음 |
| `networks` | 이름을 적음. 기본 네트워크를 쓰지 않음 | `network_mode: none` 허용 |
| `depends_on` | `service_healthy`나 `service_completed_successfully` | 같음 |

- YAML 앵커는 파일을 넘지 못하므로 파일마다 `x-` 항목으로 적음
- Docker의 재시작 정책은 프로세스가 끝났을 때 적용됨. 헬스체크 실패만으로는 재시작하지 않음

### 헬스체크 명령

| 서비스 | 명령 | 확인 |
|---|---|---|
| `*-pg` | `pg_isready -q -h 127.0.0.1 -U <역할> -d <DB>`. 초기화 중에는 소켓만 열려 실패 | 시제품 확인 |
| `pgbouncer` | `pg_isready -q -h 127.0.0.1 -p 6432` | 시제품 확인 |
| `temporal` | `nc -z 127.0.0.1 7233`. Helm 프로브와 같은 TCP 확인 | 시제품 확인 |
| `temporal-ui` | `wget -q -O /dev/null http://127.0.0.1:8080/healthz` | 시제품 확인 |
| `opensearch` | 아래 | 구현 확인 |
| `otel-collector` | 아래 | 시제품 확인 |
| `*-pg-exporter`, `node-exporter` | `wget -q -O /dev/null http://127.0.0.1:<9187 또는 9100>/`. Postgres가 멈춰도 성공함. Postgres의 상태는 경보가 봄 | `tests/pg-monitor.sh live` |
| `prometheus`, `alertmanager` | `wget -q -O /dev/null http://127.0.0.1:<9090 또는 9093>/-/ready` | 같음 |
| `proxy` | `bash -c "exec 3<>/dev/tcp/127.0.0.1/8443"`. 이미지에 `wget`과 `nc`가 없음 | 구현 확인 |
| `langfuse-web` | `wget -q -O /dev/null http://127.0.0.1:3000/api/public/ready` | 도구만 확인. 경로는 Helm 프로브 |
| `langfuse-worker` | `wget -q -O /dev/null http://127.0.0.1:3030/api/ready` | 같음 |
| `clickhouse` | `wget -q -O /dev/null http://127.0.0.1:8123/ping` | 도구만 확인 |
| `clickhouse-keeper` | 아래 | 이미지 단독 실행으로 확인 |
| `valkey` | 아래. 비밀번호가 없어도 `valkey-cli ping`은 0으로 끝나므로 출력을 비교 | 이미지 단독 실행으로 확인 |
| `seaweedfs` | `wget -q -O /dev/null http://127.0.0.1:9333/cluster/status`. 서버 인자에 `-ip.bind=0.0.0.0`이 있어야 응답함 | 이미지 단독 실행으로 확인 |

```yaml
# clickhouse-keeper
test: [CMD-SHELL, '[ "$$(echo ruok | nc 127.0.0.1 9181)" = imok ]']
# valkey
test: [CMD-SHELL, '[ "$$(REDISCLI_AUTH="$$(cat /run/secrets/langfuse-redis-auth)" valkey-cli ping)" = PONG ]']
```

- `opensearch`는 비밀번호가 프로세스 인자에 남지 않게 표준 입력으로 넘김. `interval` 15초, `timeout` 10초, `retries` 8, `start_period` 2분

```yaml
healthcheck:
  test:
    - CMD-SHELL
    - >-
      printf 'user = "admin:%s"\n' "$$(cat /run/secrets/opensearch-admin-password)" |
      curl -fsk -K - -o /dev/null 'https://127.0.0.1:9200/_cluster/health?wait_for_status=yellow&timeout=3s'
```

- `otel-collector` 이미지에는 셸도 `wget`도 없음. 이미 고정된 `busybox` 이미지로 일회성 서비스 `otel-probe`를 두고 볼륨에 실행 파일과 라이브러리를 복사해 읽기 전용으로 붙임. 이 `busybox`는 동적 링크라 파일 하나만 복사하면 실행되지 않음. Compose의 이미지 마운트는 Docker가 실험 기능이라고 경고해 쓰지 않음

```yaml
# otel-probe
command: [sh, -euc, "cp /lib/ld-linux-* /probe/ld.so; cp /lib/lib*.so* /bin/busybox /probe/; chmod 0555 /probe/*"]
# otel-collector
healthcheck:
  test: [CMD, /probe/ld.so, --library-path, /probe, /probe/busybox, wget, -q, -O, /dev/null, "http://127.0.0.1:13133/"]
```

### `compose/postgres.yaml`과 `compose/postgres/`

Postgres 넷은 이름과 자원만 다르고 `temporal-pg`의 `PG_DATABASES`는 `temporal temporal_visibility`. 라벨 값은 따옴표로 감쌈. 숫자로 읽히는 해시(`1e1234567890`)가 다른 문자열로 바뀌는 것을 막음

| 파일 | 내용 |
|---|---|
| `entrypoint.sh` | 볼륨 소유자, 첫 데이터(`PG_INIT`), `pg_hba.conf`, 인증서 사본, 공통 시작 인자(TLS, WAL 보관, pgAudit) |
| `ops.sh` | 백업 컨테이너의 `pg-ops`. heartbeat, 경보, 지표 파일, 백업, 동기 복제 켜고 끄기, 승격 |
| `lib.sh` | 위 둘이 함께 읽음. pgBackRest 설정을 tmpfs에 만듦 |
| `backup-relay.sh`, `backup-relay.cfg` | 원격 저장소로 가는 중계기 |
| `pair.yaml`, `peer.cfg` | 서버 2대 구성 |

- 실행하는 파일은 권한 0755로 커밋. 바인드 마운트라 Compose의 `mode`가 무시되고 파일 권한이 그대로 쓰임
- 내려간 뒤 프로세스의 유효 권한은 0(`CapEff` 0, 시제품 확인)
- Postgres 진입점은 `max_connections` 100을 받음. `runtime`과 `ontology`는 PgBouncer 풀 20과 10이 상한
- 백업 방식과 경보는 [Postgres 구성](../postgres.md#compose의-pgbackrest), 서버 2대의 절차는 [수동 승격 런북](../../runbooks/postgres-manual-promote.md)

### `compose/services.yaml`

```yaml
services:
  secrets-owner:
    image: docker.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
    command:
      - sh
      - -euc
      - |
        cd /secrets
        own() {
          uid=$$1; shift
          for dir; do
            [ -d "$$dir" ] || continue
            chown "$$uid" "$$dir"/*
            chmod 0600 "$$dir"/*
          done
        }
        own 101 edge-tls
        own 1000 temporal-pg-app temporal-internode-tls temporal-frontend-tls temporal-web-tls temporal-web-oidc opensearch-admin
        own 1001 langfuse-app langfuse-pg-app langfuse-redis-auth langfuse-clickhouse langfuse-s3 langfuse-oidc
    restart: "no"
    network_mode: none
    cap_drop: [ALL]
    cap_add: [CHOWN, DAC_OVERRIDE, FOWNER]
    security_opt: ["no-new-privileges:true"]
    logging: {driver: json-file, options: {max-size: 10m, max-file: "5"}}
    volumes: [{type: bind, source: "${BOT_SECRETS_DIR:?}", target: /secrets, bind: {create_host_path: false}}]
    deploy: {resources: {limits: {cpus: "0.25", memory: 32M, pids: 16}}}

  pgbouncer:
    labels: {bot-platform.config: "0b81d950b2f6"}
    image: ghcr.io/cloudnative-pg/pgbouncer:1.26.2-202612211230-trixie@sha256:8de393efefa500815547af9008474a8af5ae7b1d50ef2197a027443c345d7b28
    user: root
    entrypoint:
      - sh
      - -euc
      - |
        umask 077
        for file in /run/secrets/role-*; do
          printf '"%s" "%s"\n' "$${file##*/role-}" "$$(cat "$$file")"
        done >/run/pgbouncer/userlist.txt
        cat /run/secrets/runtime-pg-server-tls-ca /run/secrets/ontology-pg-server-tls-ca >/run/pgbouncer/server-ca.crt
        cp /run/secrets/pgbouncer-tls-crt /run/pgbouncer/tls.crt
        cp /run/secrets/pgbouncer-tls-key /run/pgbouncer/tls.key
        chown -R pgbouncer:pgbouncer /run/pgbouncer
        exec setpriv --reuid=pgbouncer --regid=pgbouncer --init-groups pgbouncer /etc/pgbouncer/bot.ini
    restart: unless-stopped
    stop_signal: SIGINT
    cap_drop: [ALL]
    cap_add: [CHOWN, DAC_OVERRIDE, SETGID, SETUID]
    security_opt: ["no-new-privileges:true"]
    logging: {driver: json-file, options: {max-size: 10m, max-file: "5"}}
    configs: [{source: pgbouncer-config, target: /etc/pgbouncer/bot.ini}]
    # DB 소유자(runtime, ontology)는 마이그레이션만 쓰고 여기를 거치지 않음
    secrets:
      - {source: bot-approval-db-password, target: role-bot_approval}
      - {source: bot-runtime-db-password, target: role-bot_runtime}
      - {source: ontology-analyst-db-password, target: role-ontology_analyst}
      - {source: ontology-api-db-password, target: role-ontology_api}
      - {source: ontology-derive-db-password, target: role-ontology_derive}
      - {source: ontology-sync-db-password, target: role-ontology_sync}
      - runtime-pg-server-tls-ca
      - ontology-pg-server-tls-ca
      - pgbouncer-tls-crt
      - pgbouncer-tls-key
    tmpfs: [/run/pgbouncer]
    depends_on:
      runtime-pg: {condition: service_healthy}
      runtime-pg-roles: {condition: service_completed_successfully}
      ontology-pg: {condition: service_healthy}
      ontology-pg-roles: {condition: service_completed_successfully}
    networks: [data, app]
    healthcheck:
      test: [CMD, pg_isready, -q, -h, 127.0.0.1, -p, "6432"]
      interval: 10s
      timeout: 5s
      retries: 6
      start_period: 15s
    deploy: {resources: {limits: {cpus: "${PGBOUNCER_CPUS:?}", memory: "${PGBOUNCER_MEMORY:?}", pids: 64}}}

configs:
  pgbouncer-config:
    content: |
      [databases]
      runtime = host=runtime-pg-rw pool_size=20
      ontology = host=ontology-pg-rw pool_size=10

      [pgbouncer]
      listen_addr = *
      listen_port = 6432
      unix_socket_dir =
      auth_type = scram-sha-256
      auth_file = /run/pgbouncer/userlist.txt
      client_tls_sslmode = require
      client_tls_cert_file = /run/pgbouncer/tls.crt
      client_tls_key_file = /run/pgbouncer/tls.key
      server_tls_sslmode = verify-full
      server_tls_ca_file = /run/pgbouncer/server-ca.crt
      pool_mode = transaction
      max_prepared_statements = 200
      max_client_conn = 1000
```

- `secrets-owner`가 없는 디렉터리를 건너뛰는 이유: `edge-tls`처럼 뒤 이슈가 만드는 Secret이 있음. 실제로 쓰는 파일이 없으면 그 서비스의 마운트가 `bind source path does not exist`로 실패함(시제품 확인)

### `compose/data.yaml`

```yaml
  temporal-schema:
    image: docker.io/temporalio/admin-tools:1.33.0@sha256:6a92ffde3fd4d949204e3216b0c749bcc536b2902ec808ea665059762fcca27f
    restart: "no"
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    logging: *logging
    environment: {SQL_PLUGIN: postgres12, SQL_HOST: temporal-pg-rw, SQL_PORT: "5432", SQL_USER: temporal, SQL_PASSWORD: ""}
    command:
      - sh
      - -euc
      - |
        SQL_PASSWORD="$$(cat /run/secrets/temporal-pg-app-password)"
        export SQL_PASSWORD
        for db in temporal temporal_visibility; do
          case $$db in temporal) dir=temporal ;; *) dir=visibility ;; esac
          SQL_DATABASE=$$db temporal-sql-tool setup-schema -v 0.0
          SQL_DATABASE=$$db temporal-sql-tool update-schema --schema-dir "/etc/temporal/schema/postgresql/v12/$$dir/versioned"
        done
    secrets: [temporal-pg-app-password]
    depends_on: {temporal-pg: {condition: service_healthy}, secrets-owner: {condition: service_completed_successfully}}
    networks: [data]
    deploy: {resources: {limits: {cpus: "0.5", memory: 256M, pids: 64}}}
```

| 서비스 | 핵심 설정 |
|---|---|
| `temporal` | `environment`: `SERVICES`와 `TEMPORAL_SERVICES`는 `history,matching,frontend,worker`, `TEMPORAL_SERVER_CONFIG_FILE_PATH`는 `/etc/temporal/config/config_template.yaml`, `POD_IP`와 두 `*_STORE_PASSWORD`는 빈 값. 시작 명령이 세 값을 채우고 `/etc/temporal/entrypoint.sh`를 `exec`. `POD_IP`는 `hostname -i`의 첫 주소 |
| `temporal`의 secrets | 인증서 6개를 `target`의 절대 경로로 `/etc/temporal/tls/{internode,frontend}/{tls.crt,tls.key,ca.crt}`에 붙임 |
| `temporal`의 configs | `temporal-config`(위 설정 파일), `temporal-dynamic-config`(`/etc/temporal/dynamic_config/dynamic_config.yaml`, 내용 `{}`) |
| `temporal`의 depends_on | `temporal-pg` 헬스, `temporal-schema` 완료 |
| `temporal-ui` | `environment`는 Helm 렌더링의 `temporal-web`과 같음. `temporal-web-tls`를 `/etc/temporal/tls/`에 붙임. `temporal` 헬스와 `secrets-owner` 완료를 기다림 |
| `opensearch` | `entrypoint`가 `OPENSEARCH_INITIAL_ADMIN_PASSWORD`를 파일에서 채우고 `./opensearch-docker-entrypoint.sh opensearch`를 `exec`. `ulimits.nofile` 65536, `stop_grace_period` 1분, 볼륨은 `/usr/share/opensearch/data` |

### 규칙 검사 `tests/compose.sh`

- `tests/compose.sh`: 전체 테스트. 컨테이너와 네트워크를 쓰지 않고 `docker compose config --format json`의 결과를 검사
- `tests/compose.sh check [--pair] <env 파일>...`: 실제 배포에 줄 env 파일로 렌더링해 아래 규칙만 검사. 사내 배포 전에 실행
- 규칙을 어긴 곳마다 stderr에 `<서비스>: <문구>` 한 줄. 끝까지 검사한 뒤 하나라도 있으면 1로 끝남
- 도구는 `docker compose`, `yq`(mikefarah v4), `python3`. bash 3.2에서 동작
- `--profile '*'`로 렌더링. 주지 않으면 `profiles`가 붙은 서비스가 결과에서 빠져 규칙을 피함

## 오류 종류와 실패 때 동작

| 상황 | 막는 곳 | 메시지에 들어가는 말 | 동작 |
|---|---|---|---|
| 회사 값을 채우지 않음 | Compose | `required variable <키> is missing a value` | `config`와 `up`이 1로 끝남. 돌던 컨테이너는 그대로 |
| 비밀값 파일 누락 | Docker | `bind source path does not exist` | `up` 실패 |
| 헬스체크가 없거나 비활성화됨 | 규칙 검사 | `<서비스>: 헬스체크 없음` | 1로 끝남 |
| 항상 성공하는 헬스체크(`true`, `exit 0`, `:`로 끝나는 명령. `\|\| true` 포함) | 규칙 검사 | `항상 성공하는 헬스체크` | 같음 |
| `proxy`가 아닌 서비스의 포트 | 규칙 검사 | `포트 공개 금지: <포트>` | 같음 |
| 주소 생략, `0.0.0.0`, `::`, 공인 주소 | 규칙 검사 | `외부에 열린 포트: <주소>` | 같음 |
| 자원 상한 누락이나 0 | 규칙 검사 | `CPU 상한 없음`, `메모리 상한 없음`, `프로세스 수 상한 없음` | 같음 |
| `network_mode`가 `none`이 아님 | 규칙 검사 | `network_mode <값> 금지` | 같음 |
| `versions.yaml`에 없는 이미지, `build` | 규칙 검사 | `versions.yaml에 없는 이미지: <이미지>` | 같음 |
| 재시작 정책이 다르거나 아무도 기다리지 않는 일회성 서비스 | 규칙 검사 | `재시작 정책이 unless-stopped가 아님` | 같음 |
| 환경 변수의 비밀값 | 규칙 검사 | `환경 변수에 비밀값: <키>`. 값은 출력하지 않음 | 같음 |
| `cap_drop`·`no-new-privileges` 누락, `privileged`·`pid`·`ipc` 공유, `docker.sock`이나 그 상위 폴더 마운트, `use_api_socket` | 규칙 검사 | `cap_drop ALL 없음`, `no-new-privileges 없음`, `privileged·pid·ipc 공유 금지`, `docker.sock 마운트 금지` | 같음 |
| 네트워크 규칙 위반 | 규칙 검사 | `네트워크를 지정하지 않음`, `<edge, backup, replication> 네트워크는 <서비스>만`, `네트워크 <이름>: internal 아님` | 같음 |
| 로그 회전 누락, 헬스 조건 없는 의존, 같은 데이터·WAL 볼륨(다른 Postgres와 같은 경로 포함) | 규칙 검사 | `로그 회전 없음`, `depends_on <이름>: 헬스 조건 없음`, `데이터·WAL 볼륨이 나뉘지 않음` | 같음 |
| 라벨을 고치지 않은 설정 변경 | 규칙 검사 | `bot-platform.config 라벨이 설정 내용과 다름. 기대값 <12자리>` | 같음 |
| 빈 데이터 볼륨, `PG_INIT=deny` | 진입 스크립트 | `데이터 볼륨이 비어 있음` | 컨테이너가 1로 끝나고 재시작을 반복. 기록하지 않음 |
| 시점 복구 결과가 목표 시각과 다름 | 진입 스크립트 | `복구한 시각이 목표와 다름` | 컨테이너가 1로 끝남. 데이터를 쓰지 않음 |
| 원격 저장소가 `none`인 배포 값 | `check` | `원격 백업 저장소 없음` | 1로 끝남 |
| WAL만 남은 볼륨 | 진입 스크립트 | `WAL 볼륨에 기록이 있는데 데이터 볼륨이 비어 있음` | 같음 |
| Temporal 스키마 실패 | Compose | `service "temporal-schema" didn't complete successfully` | `temporal`이 시작하지 않고 `up`이 1로 끝남 |
| 상시 서비스 프로세스 종료 | Docker | 없음 | 자동 재시작. Postgres 프로세스를 SIGKILL로 끝낸 뒤 5초 안에 헬스 복귀(시제품 확인) |
| `docker`, `yq`, `python3`이 없음 | 테스트 | `<도구> 없음` | 종료 코드 2 |

- 강제 종료 테스트에 `docker kill`을 쓰지 않음. 사람이 멈춘 것으로 처리돼 재시작하지 않음(시제품 확인). 호스트 PID 네임스페이스에서 `docker inspect -f '{{.State.Pid}}'`로 얻은 프로세스에 SIGKILL을 보냄. #16도 같은 방법을 씀

## 테스트

### 안전장치마다 빼면 실패해야 하는 테스트

| 안전장치 | 빼는 방법 | 실패해야 하는 테스트 |
|---|---|---|
| 헬스체크 없는 서비스 거부 | 헬스체크 존재 검사 삭제 | `rejects_missing_healthcheck`, `rejects_disabled_healthcheck` |
| 항상 성공하는 헬스체크 거부 | 해당 검사 삭제 | `rejects_noop_healthcheck` |
| 외부에 열린 포트 거부(서비스) | `proxy` 이름 검사 삭제 | `rejects_port_on_other_service` |
| 외부에 열린 포트 거부(주소) | 주소 검사 삭제 | `rejects_proxy_port_without_host_ip`, `rejects_proxy_port_on_any_address`, `rejects_proxy_port_on_public_address` |
| 자원 상한 없는 서비스 거부 | 상한 검사 삭제 | `rejects_missing_cpus_limit`, `rejects_missing_memory_limit`, `rejects_missing_pids_limit` |
| host 네트워크 금지 | `network_mode` 검사 삭제 | `rejects_host_network` |
| 바깥 경로 차단 | `internal` 검사, `edge`·`backup`·`replication`의 서비스 검사, 기본 네트워크 검사 삭제 | `rejects_external_network`, `rejects_edge`, `rejects_backup_network`, `rejects_replication_network`, `rejects_default_network` |
| 컨테이너 권한 축소 | `cap_drop` 검사, `no-new-privileges` 검사, `privileged`·`pid`·`ipc` 검사, `docker.sock` 검사 삭제 | `rejects_missing_cap_drop`, `rejects_new_privileges`, `rejects_privileged`, `rejects_host_pid`, `rejects_host_ipc`, `rejects_docker_socket` |
| 고정한 이미지만 허용 | 이미지 목록 대조, `build` 검사 삭제 | `rejects_unknown_image`, `rejects_build` |
| 재시작 정책 | 정책 검사 삭제 | `rejects_restart`, `rejects_unwaited_one_shot` |
| 로그 회전 | 드라이버 조건, 옵션 조건 삭제 | `rejects_other_log_driver`, `rejects_unrotated_logs` |
| 환경 변수의 비밀값 거부 | 키 이름 검사 삭제 | `rejects_plain_secret` |
| 데이터·WAL 볼륨 분리 | 두 출처 비교, 볼륨 누락 검사 삭제 | `rejects_shared_data_and_wal`, `rejects_backup_of_other_postgres`, `check_command`, `rejects_missing_wal_volume` |
| `profiles`가 붙은 서비스 검사 | `--profile '*'` 삭제 | `rejects_profiled_port` |
| 설정 변경 때 재생성 | 라벨 비교 삭제 | `rejects_stale_config_label` |
| 헬스 조건 없는 의존 거부 | 조건 검사 삭제 | `rejects_started_dependency` |
| 셸 변수 차단 | `env -i` 삭제 | `render_ignores_shell_variables` |
| Temporal 연결 상한 | `maxConns`를 20으로 변경 | `temporal_pool_fits_postgres` |

- 구현에서 표의 조건을 하나씩 뺐을 때 해당 테스트가 실패하는 것을 확인
- `rejects_other_log_driver`는 `!override`로 `max-size`와 `max-file`을 남긴 채 드라이버만 바꿈. 일반 병합은 드라이버가 바뀌면 옵션을 버려서 드라이버 조건을 빼도 통과함(시제품 확인)

### 나머지 테스트

| 이름 | 확인하는 것 |
|---|---|
| `rules_pass_local`, `rules_pass_company` | 두 대상의 렌더링이 모든 규칙을 통과 |
| `accepts_proxy_port_on_loopback`, `accepts_proxy_port_on_private_address` | `127.0.0.1`과 `10.0.0.10`에 연 `proxy` 포트는 통과 |
| `env_same_keys`, `env_values_differ` | 두 env의 키가 같고 값이 모두 다름 |
| `env_has_no_secret_keys` | env 키 이름에 비밀값 이름이 없음 |
| `env_keys_used_or_pending` | Compose가 읽는 키는 모두 env에 있음. env에만 있는 키는 「뒤 작업이 읽는 키」 표의 목록 안에 있음. 목록의 키를 읽기 시작해도 실패하지 않음 |
| `variables_are_required` | Compose가 읽는 변수는 모두 `${이름:?}` 형식 |
| `company_blank_keys_match_site` | `company.env`의 빈 키와 예시 파일의 키가 같음 |
| `company_without_site_rejected` | 예시 파일 없이 실패하고 stderr의 `required variable <키> is missing a value`가 빈 키 가운데 하나를 가리킴 |
| `service_defined_once` | `compose/*.yaml` 전체에서 서비스 이름이 겹치지 않음 |
| `networks_in_root_only` | 최상위 `networks`가 `compose.yaml`에만 있음 |
| `no_dotenv_in_compose_dir` | `compose/.env`가 없음 |
| `temporal_shards_match_chart` | `numHistoryShards`가 `charts/bot-platform/values.yaml`과 같음 |
| `check_command` | `check`가 회사 예시 값은 통과시키고 빈 값과 두 Postgres가 같은 경로를 쓰는 값은 거부 |
| `memory_limits_fit_server` | 두 env의 `*_MEMORY` 합계가 상한 안 |

### 작성 규칙

- 거부 테스트는 정상 구성에 override 파일 하나를 `-f`로 더해 만들고 stderr 전체가 기대한 문구와 같을 때만 통과. 다른 규칙으로 실패한 것을 통과로 치지 않음
- 항목을 지울 때는 `!reset null`, 통째로 바꿀 때는 `!override`([병합 명세](https://docs.docker.com/reference/compose-file/merge/))
- `ok <이름>`이나 `FAIL <이름>`을 출력하고 끝까지 실행한 뒤 실패가 있으면 1로 끝남. 건너뛰기 분기를 두지 않음

## 파일별 변경

| 파일 | 내용 |
|---|---|
| `compose/compose.yaml`, `compose/services.yaml`, `compose/data.yaml` | 위 계약 |
| `env/company.env`, `env/local.env` | 위 키 표 |
| `tests/compose.sh` | 위 테스트. 실행 권한 |
| `docs/design/tasks/dp-compose.md` | 구현하며 달라진 것 |
| `compose/postgres.yaml`, `compose/postgres/entrypoint.sh` | Postgres 넷 |
| `compose/obs.yaml`, `compose/proxy.yaml`, `compose/egress.yaml`, `compose/migrate.yaml` | 빈 파일. main에 있으면 규칙에 맞게 고침 |
| `tests/fixtures/compose/company-site.env` | 회사 예시 값 |
| `versions.yaml` | `composeImages` 목록 |
| `tools/images.sh`, `tests/images.sh` | `composeImages` 출력과 개수 검사 |
| `secrets.schema.yaml`, `tests/secrets.sh`, `docs/design/secrets.md` | `runtime-pg-app`·`ontology-pg-app`의 `password` 추가. Compose 참조와 스키마 대조 |
| `.gitignore` | `*.private.env` 한 줄 |
| `.github/workflows/ci.yml` | 아래 CI |
| `README.md` | 폴더 표의 상태, 기동 명령 |

- 뒤 작업의 touches에도 모자란 것이 있음: #28은 `compose/postgres/entrypoint.sh`, #10과 #11은 새 이미지를 넣을 `versions.yaml`, #10은 바깥 네트워크를 더할 `compose/compose.yaml`과 `tests/compose.sh`
- 구현 순서: `versions.yaml`과 `tools/images.sh` → `compose/` → `env/` → `tests/compose.sh` → CI

### CI(`.github/workflows/ci.yml`)

- 작업 `compose`를 더함. `ubuntu-24.04`, `timeout-minutes: 10`, 액션은 다른 작업과 같은 커밋 SHA
- 단계: `shellcheck compose/postgres/entrypoint.sh tests/compose.sh` → `docker compose --env-file env/local.env -f compose/compose.yaml config -q` → `tests/compose.sh`

## 검증 명령

```sh
docker compose --env-file env/local.env -f compose/compose.yaml config -q
tests/compose.sh
tests/images.sh
```

기동 확인은 VM 메모리가 허락할 때 한 구성요소씩 함. 프로젝트 이름을 `-p`로 따로 주고 끝나면 `down -v`

- `runtime-pg`, `ontology-pg`, `pgbouncer`, `temporal-ui`를 `up -d --wait`으로 띄우고 종료 코드 0. 같은 명령을 세 번 되풀이해도 0이고 `temporal-pg` 로그에 `too many clients`가 없음
- `temporal-ui`와 `runtime-pg`의 프로세스를 SIGKILL로 끝낸 뒤 `RestartCount`가 1이 되고 헬스로 돌아옴
- 비밀값 파일을 리눅스 파일시스템에 두고 소유자를 다른 uid로 바꾼 상태에서 같은 확인

구현 확인

- 서비스 8개와 일회성 2개가 이미지 내려받기를 포함해 65초 만에 모두 healthy. `up -d --wait`를 두 번 더 해도 0, `too many clients` 0건
- 비밀값 폴더의 소유자를 uid 4242로 바꾼 뒤 기동해도 통과. `docker inspect` 출력에 `.env`의 값이 없음. 호스트에 열린 포트 없음
- 8개 프로세스를 하나씩 SIGKILL하면 `RestartCount`가 1이 되고 6~7초 뒤 healthy. OpenSearch는 37초
- Docker 데몬을 재시작하면 38초 뒤 8개 모두 healthy
- PgBouncer 경유 접속은 되고, 원격 superuser 접속과 다른 DB 접속은 `pg_hba.conf`에서 거부
- 데이터 볼륨만 지운 경우와 `PG_INIT=deny`에서 초기화를 거부

### 기동 스모크

`ci/compose/smoke.sh`(#16)가 PR마다 `env/local.env`의 전체 구성을 띄움. CI 작업은 `.github/workflows/compose-smoke.yml`의 `compose-smoke`

- 임시 비밀값과 인증서로 `compose/deploy.sh`를 그대로 실행. 프로젝트 이름은 실행마다 다르고 프록시 포트는 `127.0.0.1`의 빈 포트
- `up --wait`의 종료 코드와 따로, Compose에 정의된 서비스마다 컨테이너 상태를 봄. 상시 서비스는 실행 중이고 `healthy`, 일회성 서비스는 종료 코드 0
- Postgres 넷에 쓰기, Temporal은 UI의 클라이언트 인증서로 `cluster health`와 `cluster describe`, OpenSearch는 문서 저장과 조회, Collector는 `botrecord-emit`의 예제 기록이 ClickHouse에 저장되는지 확인
- 상시 서비스의 주 프로세스를 하나씩 SIGKILL로 끝내 300초 안에 다시 시작해 `healthy`가 되는지 보고, 전부 끝낸 뒤 위의 확인을 되풀이
- 실패하면 컨테이너 상태와 `docker compose logs`를 `out/compose-smoke/`에 두고 CI가 산출물 `compose-smoke`로 올림
- 판정 함수는 `ci/compose/lib.sh`. `tests/compose-smoke.sh`가 비정상 헬스, 헬스체크 없음, 실패한 일회성 서비스, 없는 컨테이너, 돌아오지 않는 서비스를 만들어 실패하는지 확인
- 관문 → 워커 → 기록은 봇 서비스가 들어온 뒤 bot-loop/bot-runtime#30에서 더함
- 구현 확인(CI `ubuntu-24.04`, 2026-12-23): 이미지 내려받기 64초, 전체 기동 100초. 상시 서비스 27개가 SIGKILL 뒤 모두 복귀. 24개는 13초 안, SeaweedFS 18초, `langfuse-web` 28초, OpenSearch 52초

## 확인 못 한 것

- 부하 중 메모리 상한의 적정성. 스모크는 요청이 거의 없는 상태
- 이 구현을 arm64에서 띄우는 것: arm64는 시제품으로만 확인
- 데몬 재시작이 아닌 실제 서버 재부팅
- Temporal 연결 상한 10의 부하 중 성능: #30의 부하 테스트에서 확인
- 사내 서버의 디스크 경로, 바인딩 주소, 파일시스템 종류
