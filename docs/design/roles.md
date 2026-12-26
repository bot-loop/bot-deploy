# Postgres 서비스별 역할과 비상 접속

서비스는 자기 로그인 역할로만 접속하고 표와 열 단위로 받은 권한만 씀. 모든 클라이언트는 `sslmode=verify-full`. 이슈 #24. 보안 결정의 원본은 [Postgres 구성](postgres.md#보안).

## 역할

| 클러스터 | 역할 | 쓰는 곳 | 권한 |
|---|---|---|---|
| `runtime` | `bot_approval` | bot-approval 서비스 | `approval_proposals`, `approval_approvers`의 `SELECT`, `INSERT`. `approval_proposals`는 `rejected_by`, `rejected_at`, `claimed_at`, `finished_at`, `run_err`만 `UPDATE` |
| `runtime` | `bot_runtime` | bot-runtime 서비스 | 접속과 스키마 `USAGE`까지. 표 권한은 표를 만드는 PR에서 더함 |
| `ontology` | `ontology_api` | 온톨로지 API | 표 권한은 ontology 저장소의 마이그레이션이 가짐. 아래 셋도 같음 |
| `ontology` | `ontology_derive` | 파생 작업 | |
| `ontology` | `ontology_analyst` | 사람의 조회 | |
| `ontology` | `ontology_sync` | 수집기 | 자기 권한 없음. `SET LOCAL ROLE ontology_sync_<출처>`로 출처 하나를 골라 씀 |
| `ontology` | `ontology_sync_<출처>` 13개 | 로그인하지 않음 | 출처가 소유한 열의 쓰기 |
| `ontology` | `action_audit` | 로그인하지 않음 | 액션 기록 표의 쓰기를 pgAudit이 남기는 기준([감사 로그](postgres.md#감사-로그)). 구성원이 없음 |
| 둘 다 | `runtime`, `ontology` | 마이그레이션 | DB 소유자. 서비스는 이 역할로 접속하지 않음 |
| A의 넷 모두 | `heartbeat` | `<클러스터>-pg-heartbeat` 파드 | `postgres` DB 접속과 `ops.heartbeat`의 `at` 열 `UPDATE`만([백업](postgres.md#cloudnativepg-백업)). C는 백업 컨테이너가 유닉스 소켓으로 써서 이 역할이 없음 |
| Compose의 넷 모두 | `postgres_exporter` | 지표 수집 | `pg_monitor`만. 비밀번호가 없고 유닉스 소켓으로만 접속. 백업 컨테이너가 만듦([수집](postgres.md#수집)) |

- 로그인 역할은 모두 `NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS`
- ontology 저장소의 설계에 있는 `ontology_migrator`는 만들지 않음. DB 소유자 `ontology`가 그 일을 함([마이그레이션 계약](tasks/dp-migrate.md#마이그레이션-역할은-db-소유자))
- `ontology_sync`에 로그인 하나만 둔 이유: 서비스마다 로그인 역할 하나라는 결정을 따름. 출처 13개에 로그인을 따로 주면 비밀번호가 12개 늘고 수집기는 접속 풀을 출처마다 가져야 함
- 트랜잭션 풀링이라 `SET ROLE`은 다음 트랜잭션에 남지 않는다고 볼 수 없음. 트랜잭션 안에서 `SET LOCAL ROLE`을 씀

## 역할을 만드는 곳

| 대상 | 만드는 것 | 비밀번호 |
|---|---|---|
| A 쿠버네티스 | `templates/postgres/roles.yaml`의 `DatabaseRole` | CNPG가 만들어 Secret `<역할>-db`에 둠(밑줄은 붙임표로) |
| A의 `heartbeat` | `postInitSQL`이 로그인 없이 만들고 권한을 줌. `templates/pg-backup/heartbeat.yaml`의 `DatabaseRole`이 로그인과 비밀번호를 더함 | CNPG가 만들어 Secret `<클러스터>-pg-heartbeat-db`에 둠 |
| C Compose | 일회성 서비스 `runtime-pg-roles`, `ontology-pg-roles`가 `sql/roles/create/<클러스터>.sql`을 실행 | `.env`의 `<역할>_DB_PASSWORD` |
| B 공용 PG | 운영 팀이 같은 SQL을 실행 | 환경 변수 `PASSWORD_<역할>` |

- C는 배포할 때마다 실행하므로 비밀번호를 바꾸고 배포하면 반영됨. PgBouncer는 시작할 때 사용자 목록을 만들므로 `up -d --force-recreate pgbouncer`가 더 필요
- C의 대기 서버에서는 건너뜀. 역할은 주 서버에서 복제됨
- `password.mode: generate`를 고른 이유: `managed.roles`는 `username`이 든 Secret을 먼저 만들어야 해서 비밀값 스크립트가 늘어남. 교체는 Secret을 지우면 CNPG가 새로 만드는 방식일 것으로 보이나 [미확인]
- 목록에서 뺀 역할은 저절로 지워지지 않음. `REASSIGN OWNED`, `DROP OWNED`, `DROP ROLE`을 손으로 실행

B에서 실행하는 예

```sh
PASSWORD_runtime=... PASSWORD_bot_approval=... PASSWORD_bot_runtime=... \
  psql -X -d postgres -f sql/roles/create/runtime.sql
```

## 권한을 주는 곳

`bot-migrate up`이 마이그레이션 파일을 적용한 뒤 `sql/roles/<DB>.sql`과 `sql/roles/services/<서비스>.sql`을 한 트랜잭션에서 실행함. 둘 다 도구에 들어 있음.

- 세 대상 모두 「표 생성 → 권한 → 서비스 시작」 순서가 됨. 적용할 파일이 없는 배포에서도 실행해 손으로 바꾼 권한을 되돌림
- DB 소유자로 실행하므로 superuser가 필요 없음
- 먼저 `REVOKE ALL`을 하고 다시 줌. 앞 배포나 마이그레이션 파일이 넓게 준 권한이 남지 않음
- `PUBLIC`의 DB 접속, 임시 표, `public` 스키마 권한을 거둠. 역할을 새로 만들어도 권한을 주기 전에는 접속하지 못함
- 액션 기록 표(`obj_proposal`, `obj_approval`, `obj_execution`, `obj_outcome`, `proposal_event`)와 연쇄 표(`action_ref`, `action_log`, `action_log_head`)는 `PUBLIC`과 `ontology_*` 역할에서 `UPDATE`, `DELETE`, `TRUNCATE`를 거둠. ontology 저장소가 실수로 줘도 배포할 때 사라짐
- `obj_proposal.status`와 연쇄 표를 쓰는 트리거는 `SECURITY DEFINER`이고 `erase_action()`은 DB 소유자만 실행하므로 회수한 뒤에도 동작함
- 표 이름은 ontology 저장소의 마이그레이션과 맞춰야 함. 목록에 있는 이름의 표가 없어도 오류가 나지 않으므로, 그쪽에서 액션 기록 표를 더하거나 이름을 바꾸면 `sql/roles/ontology.sql`과 `tests/fixtures/roles/ontology/`를 같이 고침
- 권한 SQL에 적은 역할이 DB에 없으면 마이그레이션이 실패함. 역할을 더할 때는 역할이 든 차트를 먼저 배포하고, 권한 SQL이 든 `migrate` 이미지로 올리는 PR을 그다음에 배포

역할을 더하는 PR이 고치는 곳

| 파일 | 내용 |
|---|---|
| `charts/bot-platform/values.yaml` | `postgres.roles.<클러스터>` |
| `sql/roles/create/<클러스터>.sql`, `sql/roles/<클러스터>.sql` | 역할, 접속 권한 |
| `sql/roles/services/<서비스>.sql` | 표와 열 권한. 표가 이 저장소의 소관일 때 |
| `compose/postgres.yaml`, `compose/pgbouncer.yaml` | `PG_SERVICE_ROLES`, `<클러스터>-pg-roles`와 `pgbouncer`의 비밀값 |
| `secrets.schema.yaml`, [비밀값](secrets.md) | `<역할>-db` |

하나라도 빠지면 `tests/roles.sh`의 `roles_match_everywhere`가 실패함.

## TLS

| 접속 | 서버가 요구 | 클라이언트가 확인 |
|---|---|---|
| 마이그레이션 → Postgres | `hostssl` | `bot-migrate`는 `PGSSLMODE`가 `verify-full`이 아니면 접속하기 전에 종료 코드 2 |
| 서비스 → PgBouncer | `client_tls_sslmode = require` | 인증서 `pgbouncer-tls`, 이름은 A가 풀 이름, C가 `pgbouncer` |
| PgBouncer → Postgres | `hostssl` | `server_tls_sslmode = verify-full` |
| heartbeat → Postgres | `hostssl` | `PGSSLMODE=verify-full`. 파드에 `<클러스터>-pg-server-tls`의 `ca.crt`만 붙임 |
| 비상 접속 → Postgres | `hostssl` | 접속하는 사람이 `verify-full`을 씀 |

- `tests/compose.sh`가 `PGSSLMODE`나 접속 문자열의 `sslmode`가 `verify-full`이 아닌 Compose 서비스를 거부함
- `tests/schema.sh`가 렌더링한 차트에 같은 검사를 함. `PGHOST`가 있는 컨테이너에 `PGSSLMODE`나 `PGSSLROOTCERT`가 없어도 실패. `DATABASE_HOST`로 받는 Langfuse의 접속은 이 검사가 보지 못함([보안](postgres.md#cloudnativepg의-인증서와-접속-규칙))
- A의 마이그레이션 Job은 `migrate.databases.<DB>.caSecretName`의 `ca.crt`만 붙임. 서버 인증서의 Secret `<클러스터>-pg-server-tls`를 가리킴
- A의 네 클러스터와 C의 네 서버 모두 `hostssl`만 받음([접속 규칙](postgres.md#cloudnativepg의-인증서와-접속-규칙))

## 비상 접속

사람이 DB를 직접 고쳐야 할 때만 씀. 요청자와 승인자가 다른 사람이어야 하고 최대 240분.

```sh
sql/roles/emergency.sh issue --database runtime --minutes 30 --by <요청자> --approved-by <승인자> \
  --out ./emergency-password -- kubectl -n bot-platform exec -i runtime-pg-1 -c postgres -- psql
```

- `--` 뒤는 superuser로 주 서버에 접속하는 `psql` 명령. Compose는 `docker exec -i -u postgres <runtime-pg 컨테이너> psql`
- 역할 `emergency_<임의 8자리>`를 만들고 비밀번호를 권한 0600 파일에 씀. 화면과 서버 로그에는 비밀번호가 남지 않음
- 역할은 DB 소유자의 권한을 가짐. superuser가 아니라 기록 설정을 끄거나 자기 역할의 `VALID UNTIL`을 바꾸지 못함. 소유자이므로 액션 기록 표도 고칠 수 있음
- 소유자 권한은 `WITH SET FALSE`로 줌. `SET ROLE`로 소유자가 되면 소유자의 비밀번호를 바꿔 두고 회수한 뒤에도 접속할 수 있음. 직접 바꾸는 `ALTER ROLE runtime PASSWORD`도 거부됨
- 명령은 기한까지 기다렸다가 로그인을 막고, 남은 세션을 끊고, 만든 객체를 DB 소유자에게 넘긴 뒤 역할을 지움. Ctrl-C로 일찍 끝내도 같음
- 기록: 서버 로그에 발급(요청자, 승인자, 기간), 그 역할의 모든 SQL 문장(`log_statement = all`), 회수가 남음. 로그 보관은 [Postgres 구성](postgres.md#보안)의 감사 항목
- 두 사람 확인은 이름이 다른지만 봄. 승인 자체는 이슈나 메신저에 남기고, superuser 접속 권한을 가진 사람이 확인한 뒤 실행함

소유자 권한으로 만든 코드까지는 막지 못함. Postgres는 인덱스를 만들거나 `ANALYZE`할 때 표현식의 함수를 표 소유자로 실행하므로, 그런 함수로 소유자의 비밀번호를 바꿀 수 있음(Postgres 18.7에서 확인). 회수한 뒤 할 일

- 서버 로그에서 그 역할의 `CREATE`, `ALTER` 문장을 확인하고 승인한 일에 없는 함수, 트리거, 인덱스를 지움
- 그런 문장이 있었으면 객체를 지운 다음 소유자의 비밀번호를 새 값으로 바꿈. 순서를 바꾸면 자동 `ANALYZE`가 비밀번호를 다시 바꿀 수 있음

명령을 실행한 단말이 강제 종료(`SIGKILL`, 전원)되면 회수가 실행되지 않음. `VALID UNTIL` 뒤에는 새 접속이 거부되지만 붙어 있던 세션은 남음. 아래로 회수

```sh
sql/roles/emergency.sh revoke --database runtime emergency_<임의 8자리> -- <psql 명령>
```

## superuser로 앱 DB에 붙을 때

앱 역할은 DB 소유자라 `public`에 함수를 만들고 DB의 `search_path`를 바꿀 수 있음. 인자 형식이 정확히 맞는 `public.format`은 `pg_catalog.format`보다 먼저 불리므로, superuser가 `search_path`를 정하지 않고 `format`을 부르면 앱 역할이 superuser가 됨(Postgres 18.7에서 확인).

- superuser로 여는 `psql`에는 `PGOPTIONS='-c search_path=pg_catalog'`를 줌. 접속 옵션은 DB와 역할의 설정보다 우선함
- 부르는 쪽이 `psql` 명령을 넘기는 스크립트는 첫 문장에서 `SET search_path = pg_catalog`를 실행함. 그 앞에 함수를 부르는 문장을 두지 않음
- 앱의 표, 시퀀스, 뷰에는 스키마를 적음. 이 설정에서는 `public`을 찾지 않음. `\dt`도 `\dt public.*`로 적음

| 앱 DB에 superuser로 붙는 곳 | 방법 |
|---|---|
| `docs/runbooks/postgres-upgrade.sh`, `docs/runbooks/compose-upgrade.sh` | 접속 옵션 |
| `sql/roles/emergency.sh` | 첫 문장 |
| 논리 복제([업그레이드](../runbooks/postgres-upgrade.md#메이저-논리-복제)), 표 크기([디스크 가득 참](../runbooks/postgres/disk-full.md), [첫 달 비교](../measurements/postgres-capacity.md#첫-달-비교))의 명령 | 접속 옵션 |
| 런북의 `pg_dump`, `vacuumdb` | 도구가 접속하자마자 `search_path`를 비우므로 옵션을 더하지 않음 |

적용하지 않는 곳

- `postgres` DB에만 붙는 명령. 앱 역할이 소유하지 않고, Postgres 15부터 소유자가 아니면 `public`에 객체를 만들지 못함
- 앱이 붙기 전에 DB를 만드는 `compose/postgres/entrypoint.sh`
- `tests/`, `ci/`, `loadtest/`, `tools/pg-capacity/sample/`이 시험용으로 만들고 지우는 DB
- 파드에서 도는 작업. heartbeat는 전용 역할, 복구 확인은 앱 역할로 접속함

## 확인

`tests/roles.sh`. 렌더링 검사 뒤에 Compose의 `runtime-pg`, `ontology-pg`, `pgbouncer`를 띄우고 역할마다 접속함.

| 안전장치 | 테스트 |
|---|---|
| 서비스 역할 사이 쓰기 거부 | `other_service_cannot_write`, `bot_approval_cannot_delete_or_ddl`, `sync_writes_only_its_columns` |
| 다른 DB 접속 거부, 두 DB의 `PUBLIC` 권한 회수 | `other_database_is_closed` |
| 액션 기록 수정 거부 | `action_journal_is_append_only` |
| 권한을 거둔 뒤에도 트리거와 `erase_action()`이 동작 | `action_journal_functions_still_work` |
| 액션 기록 쓰기의 감사 기록 | `action_journal_writes_are_audited` |
| `verify-full`이 아닌 접속 거부 | `migrate_rejects_unverified_server`, `plaintext_is_refused`, `client_refuses_unverified_server`, `pgbouncer_requires_tls_and_service_role`, `tests/compose.sh`의 `rejects_unverified_postgres_tls`, `tests/schema.sh`의 `postgres_clients_verify_server`와 `unverified_postgres_client_is_rejected` |
| heartbeat 역할의 권한 | `tests/cnpg-pitr.sh`의 `heartbeat_writes_every_cluster`, `heartbeat_role_only_updates_the_time` |
| 비상 접속의 기한, 기록, 두 사람 | `emergency_expires_and_is_recorded`, `emergency_is_revoked_on_interrupt`, `emergency_rejects_bad_requests` |
| 비밀번호가 로그에 남지 않음 | `passwords_stay_out_of_logs` |
| superuser가 앱 역할의 함수를 부르지 않음 | `emergency_never_calls_app_functions`, `superuser_commands_pin_search_path`, `tests/cnpg-upgrade.sh`의 `record_never_calls_app_functions`와 `upgrade_never_calls_app_functions`, `tests/compose-upgrade.sh`의 `superuser_never_calls_planted_functions` |

A에서 역할이 만들어지고 생성된 비밀번호로 접속되는지는 `tests/egress-components.sh`가 kind에서 확인함.

## 확인 못 한 것

- B의 공용 PG에서 운영 팀이 이 SQL을 실행할 수 있는지. [요구 조건](postgres-shared-request.md)의 회신이 없음
- CNPG가 만든 비밀번호의 교체
- 이 문서의 비상 접속 명령을 CNPG 파드에 실행하는 것. 시험은 Compose의 Postgres에서 함
