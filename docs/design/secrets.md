# 비밀값의 이름과 주입

- 작업: `dp.secrets` (#8). 근거: ADR-0006, `docs/design/tasks/dp-umbrella.md`, `docs/design/tasks/dp-values.md`
- Secret 이름·키의 원본은 저장소 루트 `secrets.schema.yaml`. 두 환경에서 파드·컨테이너가 읽는 이름과 키가 같음

## 환경별 출처

| 대상 | 출처 | 만드는 방법 |
|---|---|---|
| 사내 쿠버네티스 | 사내 시크릿 저장소 | `local/secrets.sh external`로 뽑은 `ExternalSecret`을 적용 |
| 사내 Compose 서버 | 서버의 0600 파일 | `local/secrets.sh files`, 직접 둔 파일은 `local/secrets.sh check` |
| 개인 맥 Compose | `.env` | `local/secrets.sh files` |
| 개인 맥 kind | `.env` | `local/secrets.sh k8s --context <이름>` |

- 연동 리소스는 차트 밖에 둠(`dp-values.md`). 차트에는 비밀값 출처를 고르는 값 키가 없음

## `.env` 형식

- 저장소 루트의 `.env`(`--env`로 바꿈). 권한이 0600이 아니면 거부
- 한 줄에 `이름=값`. 값은 `=` 뒤의 글자 그대로이고 셸로 실행하지 않음. 따옴표로 시작하는 값, 앞뒤 공백, CR, 같은 이름 두 번은 거부
- `#`로 시작하는 줄과 빈 줄은 무시
- 개인 맥에서 `.env`가 없으면 `local/up.sh`와 `local/kind-up.sh`가 `local/random-env.sh`의 무작위 값으로 만듦. 이전 데이터 볼륨이나 클러스터가 남아 있으면 만들지 않고 멈춤
- 아래 이름이 하나라도 없거나 비면 이름을 모두 알리고 아무것도 만들지 않음

| 이름 | Secret / 키 | 비고 |
|---|---|---|
| `RUNTIME_DB_PASSWORD` | `runtime-pg-app` / `password` | 쿠버네티스에서는 CNPG가 만듦. 비밀값 파일에만 씀 |
| `ONTOLOGY_DB_PASSWORD` | `ontology-pg-app` / `password` | 위와 같음 |
| `TEMPORAL_DB_PASSWORD` | `temporal-pg-app` / `password` | 위와 같음 |
| `LANGFUSE_DB_PASSWORD` | `langfuse-pg-app` / `password` | 위와 같음 |
| `BOT_APPROVAL_DB_PASSWORD` | `bot-approval-db` / `password` | 서비스의 로그인 역할([역할](roles.md)). 쿠버네티스에서는 CNPG가 만듦 |
| `BOT_RUNTIME_DB_PASSWORD` | `bot-runtime-db` / `password` | 위와 같음 |
| `ONTOLOGY_ANALYST_DB_PASSWORD` | `ontology-analyst-db` / `password` | 위와 같음 |
| `ONTOLOGY_API_DB_PASSWORD` | `ontology-api-db` / `password` | 위와 같음 |
| `ONTOLOGY_DERIVE_DB_PASSWORD` | `ontology-derive-db` / `password` | 위와 같음 |
| `ONTOLOGY_SYNC_DB_PASSWORD` | `ontology-sync-db` / `password` | 위와 같음 |
| `POSTGRES_REPLICATION_PASSWORD` | `postgres-replication` / `password` | Compose 서버 2대의 대기 복제. 쿠버네티스에서는 쓰지 않음. 두 서버가 같은 값 |
| `POSTGRES_BACKUP_PASSPHRASE` | `postgres-backup-cipher` / `passphrase` | pgBackRest 저장소 암호. 위와 같음. 잃으면 백업을 읽을 수 없으므로 서버 밖에도 둠 |
| `POSTGRES_BACKUP_S3_ACCESS_KEY`, `POSTGRES_BACKUP_S3_SECRET_KEY` | `postgres-backup-s3` / `access-key`, `secret-key` | 원격 백업 저장소. 로컬 쿠버네티스에서는 내장 SeaweedFS의 백업 계정이 됨. 로컬 Compose는 원격 저장소를 쓰지 않지만 빈 값은 거부되므로 아무 값이나 적음 |
| `LANGFUSE_SALT` | `langfuse-app` / `salt` | |
| `LANGFUSE_ENCRYPTION_KEY` | `langfuse-app` / `encryption-key` | 16진수 64자리(`openssl rand -hex 32`) |
| `LANGFUSE_NEXTAUTH_SECRET` | `langfuse-app` / `nextauth-secret` | |
| `LANGFUSE_PROJECT_PUBLIC_KEY` | `langfuse-app` / `project-public-key` | `pk-lf-`로 시작하는 임의 값. Collector와 일일 작업이 씀 |
| `LANGFUSE_PROJECT_SECRET_KEY` | `langfuse-app` / `project-secret-key` | `sk-lf-`로 시작하는 임의 값 |
| `OBS_ALERT_WEBHOOK_URL` | `langfuse-app` / `alert-webhook-url` | [일일 작업](obs.md#일일-작업)의 실패와 [Postgres 경보](postgres.md#알림)를 받을 Slack 웹훅의 `https://` 주소. 보내지 않으려면 `none` |
| `LANGFUSE_REDIS_PASSWORD` | `langfuse-redis-auth` / `default` | |
| `LANGFUSE_CLICKHOUSE_PASSWORD` | `langfuse-clickhouse` / `password` | |
| `LANGFUSE_S3_ACCESS_KEY` | `langfuse-s3` / `accessKey` | Langfuse와 일일 작업이 씀 |
| `LANGFUSE_S3_SECRET_KEY` | `langfuse-s3` / `secretKey` | |
| `OPENSEARCH_ADMIN_PASSWORD` | `opensearch-admin` / `password` | OpenSearch의 비밀번호 강도 검사를 통과해야 함 |
| `LANGFUSE_OIDC_CLIENT_ID`, `LANGFUSE_OIDC_CLIENT_SECRET` | `langfuse-oidc` / `client-id`, `client-secret` | IdP에 등록한 Langfuse 클라이언트 |
| `TEMPORAL_WEB_OIDC_CLIENT_ID`, `TEMPORAL_WEB_OIDC_CLIENT_SECRET` | `temporal-web-oidc` / `client-id`, `client-secret` | #32가 읽을 예정 |

- `langfuse-s3`의 `seaweedfs_s3_config`는 두 `LANGFUSE_S3` 키로 조립함. 구조는 Langfuse 차트가 만드는 것과 같음. `k8s` 명령은 `postgres-backup` 버킷만 쓰는 계정을 더함. 사내와 Compose의 SeaweedFS에는 원격 백업 저장소의 키를 넣지 않음
- 값의 형식과 강도(길이, 16진수 여부)는 스크립트가 검사하지 않음. 틀리면 해당 구성요소가 시작할 때 실패함
- `<클러스터>-pg-heartbeat-db` 넷은 쿠버네티스에서 CNPG가 만들고 Compose에는 없음([역할](roles.md)). `secrets.schema.yaml`의 `generated`에 이름만 두고 `.env`에 넣지 않음
- `temporal-internode-tls`, `temporal-frontend-tls`, `temporal-worker-tls`, `temporal-web-tls`, `bot-dispatcher-tls`, `bot-worker-tls`, `<클러스터>-pg-server-tls` 넷, `pgbouncer-tls`는 cert-manager가 발급([TLS 인증서](tls.md)). `.env`에 넣지 않음

## 비밀값 파일

- 위치는 `out/secrets/<Secret>/<키>`(`--out`으로 바꿈). 파일 0600, 폴더 0700, 끝에 줄바꿈 없음. `out/`은 git 밖
- `check`는 `--out` 폴더와 그 아래 Secret 폴더의 0700도 검사(상위 폴더의 setgid를 물려받은 2700은 허용). 직접 둔 폴더가 넓으면 `chmod 700`
- `--out`이 저장소 안이면 만들 파일이 모두 git이 무시하는 경로여야 함. 아니거나 이미 추적 중이면 `files`와 `check` 모두 거부. 심볼릭 링크는 풀어서 판단
- `files`는 모든 대상 경로와 폴더를 확인한 뒤에 파일을 옮김. 파일 자리에 폴더가 있거나 폴더 자리에 파일이 있으면 어떤 파일도 바꾸지 않음. 옮기는 도중의 입출력 오류까지 되돌리지는 않음
- Compose(#14)는 이 파일을 `secrets:`의 `file:`로 읽기 전용 주입
- 파일 출처의 Compose secret은 `uid`, `gid`, `mode`를 바꾸지 못함([Compose 명세](https://docs.docker.com/reference/compose-file/services/#secrets)). 리눅스 서버에서 컨테이너 사용자가 파일 소유자와 다르면 0600 파일을 읽지 못할 수 있음. `up`마다 도는 `secrets-owner` 서비스가 소유자를 구성요소별 사용자로 바꿈([표](tasks/dp-compose.md#비밀값-파일의-소유자를-컨테이너-사용자로))
- 값을 바꾸면 파일을 다시 만들고 `docker compose ... up -d --force-recreate <서비스>`. 리눅스 서버에서는 소유자가 바뀐 뒤라 `local/secrets.sh`를 root로 실행

## 쿠버네티스 Secret(로컬)

- `--context`를 반드시 지정. 네임스페이스 `bot-platform`이 먼저 있어야 함(첫 설치 1단계의 `--create-namespace`)
- 서버 측 적용(server-side apply). `last-applied-configuration` 주석에 값이 복사되지 않음

## 사내 시크릿 저장소

[External Secrets Operator](https://external-secrets.io/)의 `external-secrets.io/v1` 형식. 플랫폼이 다른 방식을 주면 `secrets.schema.yaml`의 이름·키를 그 방식으로 만듦.

```sh
local/secrets.sh external --store <이름> [--store-kind SecretStore] [--remote-prefix <접두어>]
```

- 저장소에는 Secret마다 항목 하나(`<접두어><Secret 이름>`, 접두어 기본값 `bot-platform/`)를 두고 그 속성 이름을 키와 같게 함
- `seaweedfs_s3_config`는 저장소에 두지 않고 `ExternalSecret`의 템플릿이 S3 키 둘로 조립
- 저장소 이름이 든 출력은 공개 저장소에 커밋하지 않음

## 값이 새지 않게 하는 장치

- 스크립트는 `set +x`로 시작하고 값을 명령 인자로 넘기지 않음. 오류에는 파일 경로, 줄 번호, 변수 이름만 씀
- `.env`는 `.gitignore`, 비밀값 파일은 `out/` 아래
- `tests/secrets.sh`가 성공·실패 경로의 출력을 모아 가짜 값과 그 base64가 없는지 확인

## 다른 이슈가 정할 비밀값

| 비밀값 | 이슈 |
|---|---|
| 인증이 필요한 아웃바운드 프록시 | #10 |
| Codec 키 | #35 |

더하는 PR은 `secrets.schema.yaml`과 위 표를 함께 고침.

## 확인 못 한 것

- 클러스터 적용. `k8s`의 서버 측 적용과 External Secrets Operator가 만드는 Secret은 돌려 보지 못함. `ExternalSecret`은 CRD 3.0.0의 스키마와 대조, 템플릿은 Helm으로 렌더링해 확인
- 사내 시크릿 저장소의 종류와 연동 방식(#1에서 확인). 저장소에 따라 `remoteRef`의 `property`를 지원하지 않을 수 있음
