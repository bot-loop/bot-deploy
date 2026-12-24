# 스키마 마이그레이션 계약

- 작업: `dp.migrate` (#23). 구현은 `dp.migrate.impl`
- 근거: ADR-0004, ADR-0006, `docs/design/postgres.md`, `docs/design/tasks/dp-umbrella.md`, `docs/design/tasks/dp-compose.md`, `docs/design/tasks/dp-argocd.md`
- 확인 표시: 「시제품 확인」은 2026-12-23에 저장소 밖 사본에 이 계약대로 만들어 돌려 본 결과. SQL 동작은 PostgreSQL 18.7과 Go 1.27.4, pgx 5.13.0. 렌더링은 Helm 4.3.1과 3.22.1, Compose 설정은 Docker Compose 5.6.0. 컨테이너와 클러스터는 띄우지 못함
- 「구현 확인」은 2026-12-23에 GitHub Actions `ubuntu-24.04`(amd64)에서 `tests/migrate.sh`와 `tests/migrate-kind.sh`로 돌려 본 결과

## 목표

- 서비스 이미지에 든 `migrations/`를 배포 전에 한 가지 도구로 적용. 세 배포 대상이 같은 도구 이미지와 같은 서비스 이미지를 씀
- 잠금을 5초 넘게 기다리면 실패하고, 실패하면 새 서비스가 시작되지 않으며 돌던 서비스는 이전 스키마로 계속 돎
- 한 버전 전 서비스가 깨지는 스키마 변경과 이미 적용한 파일의 수정을 거부

## 범위 밖

| 항목 | 맡는 이슈 |
|---|---|
| 서비스별 로그인 역할, 표·열 권한, `sslmode=verify-full` | #24. [역할과 비상 접속](../roles.md) |
| Temporal과 Langfuse의 스키마. 각 제품의 도구가 적용 | #32, #13 |
| 서비스 이미지와 차트, 서비스 저장소의 CI | 서비스 저장소. 아래 「서비스 저장소가 할 일」 |
| 정의 차이에서 SQL 초안 만들기 | bot-loop/ontology#8 |
| 데이터 채우기(backfill). 서비스 코드가 나눠서 함 | 서비스 저장소 |
| 되돌리는 SQL. 잘못된 변경은 새 번호로 고치고 데이터는 ADR-0004의 시점 복구 | 없음 |

- 이 저장소에는 아직 봇 서비스가 없음. 구현 PR은 도구와 템플릿, 예시 서비스로 도는 테스트까지이고 실제 마이그레이션 Job은 첫 서비스를 더하는 PR에서 생김

## 결정

### 도구는 따로, SQL은 서비스 이미지에

- 도구 이미지(`ghcr.io/bot-loop/migrate`)가 정적 실행 파일을 공유 볼륨에 복사하고, 서비스 이미지로 띄운 컨테이너가 그 파일을 실행해 자기 `/migrations`를 읽음
- SQL과 서비스 코드의 다이제스트가 같으므로 서비스와 다른 버전의 SQL이 적용될 수 없음
- 잠금 상한과 거부 규칙은 도구에 있어 서비스가 바꾸거나 옛 버전으로 우회하지 못함
- 서비스 이미지에 셸과 `cp`가 없어도 됨. 서비스 이미지에서 SQL을 꺼내 오는 방식은 `cp`가 필요해 쓰지 않음

### 마이그레이션 역할은 DB 소유자

- `runtime` DB는 `runtime`, `ontology` DB는 `ontology`가 적용. 두 역할은 superuser가 아님. C에서는 `compose/postgres/entrypoint.sh`가 이미 만들고 A에서는 CNPG가 `Cluster`(#19)의 `initdb.owner`로 만듦
- 서비스는 이 역할로 접속하지 않음. 서비스별 로그인 역할과 권한은 [역할과 비상 접속](../roles.md)
- `runtime-pg-app`, `ontology-pg-app` Secret을 그대로 써서 새 비밀값이 없음. ontology 저장소의 `ontology_migrator`는 이 `ontology`를 가리킴
- PgBouncer를 거치지 않고 `<클러스터>-rw`에 직접 연결. 세션 잠금(advisory lock)을 쓰기 때문

### 깨지는 변경은 SQL 문장 대신 카탈로그로 판정

- 파일을 적용하는 트랜잭션 안에서 적용 전과 후의 표·열 목록을 비교하고, 허용하지 않은 차이가 있으면 롤백. `DO` 블록의 동적 SQL로 지운 표도 잡힘(시제품 확인). SQL 파서가 필요 없음
- 한 버전 전 서비스를 깨뜨리는 변경으로 보는 것

| 변경 | 판정 |
|---|---|
| 표가 사라짐(삭제, 이름 변경) | 적용 전에 있던 표가 없음. 파티션은 뺌 |
| 열이 사라짐(삭제, 이름 변경) | 적용 전에 있던 열이 없음 |
| 타입 변경 | `format_type` 결과가 다름 |
| 기본값 없는 `NOT NULL` | 있던 표에 그런 열이 생기거나, 있던 열이 그렇게 바뀜 |

- 위 변경은 축소(contract) 파일에서만 허용. 파일 첫머리에 `-- bot-migrate: contract after=<번호>`를 적음. `<번호>`는 그 열을 쓰지 않게 준비한 확장 파일
- 축소 파일의 조건 둘. 하나라도 어기면 거부
  - `after` 파일이 앞 배포에서 적용됐음. 기록의 `release`가 지금 배포와 다른 것으로 확인. 이 서비스가 처음 배포되는 DB는 옛 서비스가 없으므로 함께 적용할 수 있음
  - 지우는 열이 기본값 없는 `NOT NULL`이 아님. 그런 열은 지금 도는 서비스가 값을 넣고 있다는 뜻이라 처음 배포에서도 거부. 처음 배포가 아니면 이번 실행을 시작할 때의 열도 봄. 같은 배포의 앞 파일이 `NOT NULL`을 풀고 `after`에 더 오래된 번호를 적어도 거부됨
- 둘째 조건은 열을 지울 때만 봄. 표를 통째로 지우는 축소 파일은 `after` 조건만 확인
- 처음 배포인지는 기록의 `release`가 모두 지금 배포와 같은지로 가름. 첫 배포가 중간에 실패해 이미지를 다시 만들었으면 처음 배포로 보지 않음
- 준비할 스키마 변경이 없는 열(이미 null을 받는 열)은 `COMMENT ON COLUMN ... IS '쓰지 않음'` 한 줄짜리 확장 파일을 앞 배포에 넣고 `after`로 가리킴
- 새 `CHECK`, 고유 인덱스, 외래 키, 뷰와 함수의 변경은 이 비교로 판정하지 못함. 서비스 저장소 CI가 한 버전 전 서비스를 새 스키마에서 돌려 확인

### 잠금과 시간 상한

| 항목 | 값 | 이유 |
|---|---|---|
| `lock_timeout` | 5초 | 표 잠금을 기다리는 동안 뒤에 온 읽기도 줄을 섬. 대기 중인 `ALTER TABLE` 1초 뒤에 시작한 `SELECT`가 4.0초 멈춤(시제품 확인) |
| `statement_timeout` | 30초 | 파일 하나를 문장 하나로 보내므로 파일 전체의 상한. 표 잠금을 쥐고 있는 최대 시간 |
| `statement_timeout`, 인덱스 파일 | 15분 | `CONCURRENTLY`는 읽기와 쓰기를 막지 않음 |
| 다른 마이그레이션을 기다리는 시간 | 2분 | `runtime` DB를 bot-runtime과 bot-approval이 함께 씀 |
| Job 전체(`activeDeadlineSeconds`) | 20분 | 설치 명령의 `--timeout 20m`과 같음 |

- 값은 도구의 상수. 환경 변수나 값 파일로 바꾸지 못하고 SQL 파일에 두 설정 이름이 있으면 거부
- `lock_timeout`은 잠금마다 따로 셈([PostgreSQL 문서](https://www.postgresql.org/docs/18/runtime-config-client.html#GUC-LOCK-TIMEOUT)). 표 여럿을 한 파일에서 바꾸면 파일 상한 30초가 전체를 막음
- 두 상한은 접속할 때 세션 기본값으로 줌. 파일마다 `RESET ALL`로 시작해 앞 파일이 바꾼 설정(`search_path` 등)이 다음 파일에 남지 않음
- 도구 안에서 재시도하지 않음. Argo CD는 `retry`(5번)가, Helm과 Compose는 사람이 다시 실행
- 동시에 도는 마이그레이션은 DB마다 하나. `pg_try_advisory_lock`을 1초마다 시도함. `pg_advisory_lock`으로 기다리면 그 문장의 스냅숏을 `CREATE INDEX CONCURRENTLY`가 기다려 `deadlock detected`로 끝나고 무효 인덱스가 남음(시제품 확인)

### 배포 순서

| 대상 | 방법 | 실패했을 때 |
|---|---|---|
| Helm | `pre-install,pre-upgrade` hook Job | hook이 실패하면 릴리스가 실패하고 다른 리소스는 바뀌지 않음([Helm 문서](https://helm.sh/docs/topics/charts_hooks/)) |
| Argo CD | 두 hook이 `PreSync`로 대응됨([Argo CD 문서](https://argo-cd.readthedocs.io/en/stable/user-guide/helm/#helm-hooks)) | 동기화가 멈추고 매니페스트를 적용하지 않음([문서](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/)) |
| Compose | `compose/deploy.sh`가 마이그레이션을 먼저 돌리고 성공하면 `up` | 스크립트가 0이 아닌 코드로 끝나고 `up`을 실행하지 않음 |

- 첫 설치가 두 단계에서 세 단계로 늘어남. hook은 같은 릴리스의 `Cluster`보다 먼저 돌므로 데이터 구성요소를 먼저 준비하고 서비스를 마지막에 켬. Argo CD는 이미 데이터 다음에 서비스를 동기화함
- 기본 거부 NetworkPolicy(`docs/design/egress.md`) 아래에서 `migrate` 파드는 DNS와 `runtime-pg`, `ontology-pg`의 5432에만 닿음. hook은 같은 릴리스의 정책보다 먼저 돌므로 이 경로는 서비스가 없을 때도 첫 단계(`tags.operators`)에서 만듦
- Compose에서 `up`만 쓰지 않는 이유: `up`은 바뀐 컨테이너를 모두 멈추고 다시 만든 뒤에 시작 단계로 넘어가고, `depends_on`은 시작 단계에서 기다림([v5.6.0의 up](https://github.com/docker/compose/blob/v5.6.0/pkg/compose/up.go), [재생성 순서](https://github.com/docker/compose/blob/v5.6.0/pkg/compose/reconcile.go)). 이 순서면 마이그레이션이 실패했을 때 옛 서비스는 이미 지워진 상태. 소스를 읽어 확인했고, 마이그레이션 반복문을 뺀 `deploy.sh`로 돌리면 `compose_failed_migration_keeps_old_service`가 실패함(구현 확인)
- 서비스가 `migrate-<서비스>`의 완료를 기다리는 `depends_on`은 그대로 둠. 누가 `up`을 직접 실행해도 새 서비스가 옛 스키마에서 시작하지는 않음
- Argo CD의 선택 동기화(selective sync)는 hook을 실행하지 않음([문서](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/)). 서비스 Application에는 쓰지 않음. 서비스는 필요한 열이 없으면 시작하지 않아야 함(bot-approval의 `Open`이 그렇게 함)

## 공개 인터페이스

### 서비스 이미지의 `migrations/`

- 경로는 이미지 안 `/migrations`. 다른 사용자도 읽을 수 있어야 함(폴더 0755, 파일 0644). 리눅스 이미지
- 폴더에는 `NNNN_이름.sql`만 둠. 이름은 영문 소문자, 숫자, 밑줄. 번호는 `0001`부터 빠짐없이 이어짐
- 한 번 배포한 파일은 고치거나 지우거나 이름을 바꾸지 않음
- 파일 하나가 트랜잭션 하나. `BEGIN`, `COMMIT`과 psql 명령(`\...`)은 쓰지 않음
- 표 이름에 스키마를 적지 않으면 `public`. 파일에 역할 이름을 적는 `GRANT`는 [역할 목록](../roles.md#역할)의 이름만 씀
- 지시문은 첫 SQL보다 앞의 주석 줄에 적음

| 지시문 | 뜻 |
|---|---|
| 없음 | 확장 파일. 옛 서비스가 계속 돌 수 있는 변경만 |
| `-- bot-migrate: contract after=0003` | 축소 파일. `0003`은 자기보다 앞 번호 |
| `-- bot-migrate: no-transaction` | 인덱스 문장 하나. `CREATE [UNIQUE] INDEX CONCURRENTLY IF NOT EXISTS <이름> ON ...`이나 `DROP INDEX CONCURRENTLY IF EXISTS <이름>` |

- 데이터가 있는 표의 인덱스는 `no-transaction` 파일로 만듦. 일반 `CREATE INDEX`는 최대 30초 동안 쓰기를 막음

열 하나를 없애는 예. 두 번에 나눠 배포함

```sql
-- 배포 N: 0003_reason_nullable.sql. 이 배포의 코드부터 reason을 쓰지 않음
ALTER TABLE proposals ALTER COLUMN reason DROP NOT NULL;
```

```sql
-- 배포 N+1: 0004_drop_reason.sql
-- bot-migrate: contract after=0003
ALTER TABLE proposals DROP COLUMN reason;
```

### 명령

| 명령 | 하는 일 |
|---|---|
| `bot-migrate install <폴더>` | 자기 실행 파일을 `<폴더>/bot-migrate`에 권한 0555로 복사. 임시 이름으로 쓴 뒤 이름을 바꿈 |
| `bot-migrate up [-dir /migrations]` | 폴더의 파일을 검사하고 남은 것을 번호순으로 적용 |

종료 코드는 성공 0, 거부나 실패 1, 잘못된 인자와 빠진 환경 변수 2. 로그는 표준 오류에 한 줄씩이고 파일 이름과 걸린 시간을 적음. 비밀번호와 접속 문자열, SQL 본문, 서버 오류의 `DETAIL`(행의 값이 들어감)은 적지 않음

`up`이 읽는 환경 변수. Helm과 Compose에서 키가 같음

| 키 | 값 |
|---|---|
| `MIGRATE_SERVICE` | 서비스 이름. 적용 기록의 구분자라 바꾸지 않음 |
| `MIGRATE_RELEASE` | 서비스 이미지 문자열(`repository:tag@digest`). 앞 배포인지 가르는 값 |
| `MIGRATE_PASSWORD_FILE` | 비밀번호 파일의 경로 |
| `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER`, `PGSSLMODE`, `PGSSLROOTCERT` | libpq와 같은 뜻 |

- `PGSSLMODE`는 `verify-full`만 받음. 다른 값이면 접속하기 전에 2로 끝남
- 위 아홉 개 중 하나라도 비면 접속하기 전에 2로 끝남. `PGPASSWORD`와 `PGOPTIONS`는 쓰지 않음

### `up`의 순서

1. 폴더를 읽어 이름, 번호, 지시문을 검사. 파일이 하나도 없으면 실패
2. 접속(제한 10초). 세션 설정은 `lock_timeout` 5초, `statement_timeout` 30초, `search_path` `public`, `application_name` `bot-migrate/<서비스>`
3. `pg_try_advisory_lock(1651337575)`을 최대 2분 시도
4. 기록 표가 없으면 만듦
5. 기록과 비교. 이름이나 체크섬이 다른 파일이 있으면 실패
6. 남은 축소 파일의 `after` 조건을 모두 확인. 어기면 아무것도 적용하지 않고 실패
7. 파일마다 한 트랜잭션에서 표·열 목록 → SQL → 표·열 목록 비교 → 기록 추가 → 커밋. 실패하면 거기서 멈추고 앞 파일은 적용된 채로 남음
8. 서비스 역할의 권한을 한 트랜잭션에서 다시 맞춤([권한을 주는 곳](../roles.md#권한을-주는-곳)). 남은 파일이 없어도 실행

- 종료 신호를 받으면 서버에 취소 요청을 보냄(pgx의 `CancelRequestContextWatcherHandler`). 연결만 끊으면 서버의 문장이 상한까지 계속 돌고 다음 실행이 그동안 기다림(시제품에서 19초)
- 이미지보다 앞선 번호가 기록에 있으면 그 수를 로그에 적고 성공. 서비스를 이전 이미지로 되돌릴 때 막지 않기 위함
- 되돌릴 수 있는 범위는 한 배포 앞까지. 축소를 적용한 뒤 두 배포 앞으로 돌아가면 그 서비스가 쓰는 열이 없음

기록 표. 체크섬은 파일 바이트의 SHA-256

```sql
CREATE SCHEMA IF NOT EXISTS bot_migrate;
CREATE TABLE IF NOT EXISTS bot_migrate.history (
    service    text        NOT NULL,
    version    integer     NOT NULL,
    name       text        NOT NULL,
    sha256     text        NOT NULL,
    release    text        NOT NULL,
    applied_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (service, version)
);
```

트랜잭션 파일은 아래 모양으로 감싸 보냄. PL/pgSQL의 `EXECUTE`는 문장 여럿을 받고 `COMMIT`은 `EXECUTE of transaction commands is not implemented`로 거부함(시제품 확인). 파일 안의 `COMMIT`이 검사와 기록을 빠져나가지 못함. `<합>`은 파일 체크섬 앞 16자리라 본문과 겹치지 않음

```sql
DO $d<합>$ BEGIN EXECUTE $m<합>$<파일 내용>$m<합>$; END $d<합>$
```

표·열 목록

```sql
SELECT n.nspname || '.' || c.relname, coalesce(a.attname, ''),
       coalesce(format_type(a.atttypid, a.atttypmod), ''),
       coalesce(a.attnotnull AND NOT a.atthasdef AND a.attidentity = '', false),
       c.relispartition
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
 WHERE c.relkind IN ('r', 'p') AND c.relpersistence <> 't'
   AND n.nspname <> 'information_schema' AND n.nspname !~ '^pg_' AND n.nspname <> 'bot_migrate'
```

`no-transaction` 파일의 순서

1. 같은 이름의 무효 인덱스(`pg_index.indisvalid`가 거짓)가 있으면 `DROP INDEX CONCURRENTLY`. 앞 실행이 잠금 상한에 걸리면 무효 인덱스가 남고 `IF NOT EXISTS`가 그것을 있는 것으로 봄(시제품 확인)
2. `statement_timeout`을 15분으로 바꾸고 확장 프로토콜로 문장 하나를 보냄. 문장이 둘이면 서버가 거부(시제품 확인)
3. 그 표에 만든 인덱스가 있고 유효한지 확인하고 기록 추가. 기록 직전에 죽으면 다음 실행이 `IF NOT EXISTS`로 지나가고 기록만 남김

### 값(`charts/bot-platform/values.yaml`)

두 대상이 같으므로 오버레이에는 넣지 않음

```yaml
migrate:
  # 첫 발행 전이라 비어 있음. services가 있으면 렌더링이 실패함
  image:
    repository: ghcr.io/bot-loop/migrate
    tag: ""
  databases:
    runtime:
      host: runtime-pg-rw
      user: runtime
      secretName: runtime-pg-app
      caSecretName: runtime-pg-server-tls
    ontology:
      host: ontology-pg-rw
      user: ontology
      secretName: ontology-pg-app
      caSecretName: ontology-pg-server-tls
  # <서비스 하위 차트의 키>: {database: runtime}
  services: {}
```

- 서비스 이미지는 따로 적지 않고 하위 차트의 값 `<서비스>.image`(`repository`, `tag`)를 읽음. Job과 Deployment의 이미지가 갈라질 수 없음
- 스키마: 루트 `required`에 `migrate`. 모든 단계 `additionalProperties: false`. `image.tag`는 빈 문자열이나 `pinnedTag`, `databases`의 키는 `runtime`과 `ontology`, `services`의 키는 `^[a-z][a-z0-9-]*$`이고 값은 `database` 하나(`databases`의 키 중 하나)

### Job(`charts/bot-platform/templates/migrate/job.yaml`)

`tags.services`로 감싸고 `migrate.services`마다 하나. 렌더링은 시제품 확인

```yaml
{{- if .Values.tags.services }}
{{- $tool := .Values.migrate.image }}
{{- range $service, $m := .Values.migrate.services }}
{{- $db := index $.Values.migrate.databases $m.database }}
{{- $image := include "bot-platform.image" (dig $service "image" dict $.Values.AsMap) }}
---
apiVersion: batch/v1
kind: Job
metadata:
  name: migrate-{{ $service }}
  namespace: {{ $.Release.Namespace }}
  annotations:
    helm.sh/hook: pre-install,pre-upgrade
    helm.sh/hook-delete-policy: before-hook-creation
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 1200
  template:
    metadata:
      labels:
        app.kubernetes.io/name: migrate
        app.kubernetes.io/instance: {{ $.Release.Name }}
        app.kubernetes.io/component: {{ $service }}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65532
        runAsGroup: 65532
        fsGroup: 65532
        seccompProfile: {type: RuntimeDefault}
      initContainers:
        - name: install
          image: {{ include "bot-platform.image" $tool }}
          args: [install, /opt/bot-migrate]
          volumeMounts:
            - {name: bin, mountPath: /opt/bot-migrate}
      containers:
        - name: migrate
          image: {{ $image }}
          command: [/opt/bot-migrate/bot-migrate]
          args: [up]
          env:
            - {name: MIGRATE_SERVICE, value: {{ $service }}}
            - {name: MIGRATE_RELEASE, value: {{ $image | quote }}}
            - {name: MIGRATE_PASSWORD_FILE, value: /run/secrets/migrate-password}
            - {name: PGHOST, value: {{ $db.host }}}
            - {name: PGPORT, value: "5432"}
            - {name: PGDATABASE, value: {{ $m.database }}}
            - {name: PGUSER, value: {{ $db.user }}}
            - {name: PGSSLMODE, value: verify-full}
            - {name: PGSSLROOTCERT, value: /run/postgres-ca/ca.crt}
          volumeMounts:
            - {name: bin, mountPath: /opt/bot-migrate, readOnly: true}
            - {name: password, mountPath: /run/secrets, readOnly: true}
            - {name: postgres-ca, mountPath: /run/postgres-ca, readOnly: true}
      volumes:
        - name: bin
          emptyDir: {sizeLimit: 64Mi}
        - name: password
          secret:
            secretName: {{ $db.secretName }}
            defaultMode: 0440
            items: [{key: password, path: migrate-password}]
        - name: postgres-ca
          secret:
            secretName: {{ $db.caSecretName }}
            items: [{key: ca.crt, path: ca.crt}]
{{- end }}
{{- end }}
```

- 두 컨테이너에 똑같이 더할 것: `securityContext`(`allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities: {drop: [ALL]}`), `resources`(요청 50m·32Mi, 상한 메모리 64Mi)
- 실패한 Job은 다음 배포까지 남아 `kubectl logs job/migrate-<서비스>`로 볼 수 있음
- `argocd.argoproj.io/hook` 주석을 서비스 차트에 쓰지 않음. 하나라도 있으면 Argo CD가 Helm hook을 모두 무시함([문서](https://argo-cd.readthedocs.io/en/stable/user-guide/helm/#helm-hooks))
- `helm rollback`은 이 hook을 실행하지 않음. 스키마는 앞선 채로 서비스만 돌아감

### Compose

`compose/migrate/base.yaml`에 공통 항목을 두고 서비스가 `extends`로 가져감. `include`에 넣지 않음

```yaml
services:
  install:
    user: "0:0"
    command: [install, /opt/bot-migrate]
    restart: "no"
    network_mode: none
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    logging: {driver: json-file, options: {max-size: 10m, max-file: "5"}}
    volumes: [migrate-bin:/opt/bot-migrate]
    deploy: {resources: {limits: {cpus: "0.25", memory: 64M, pids: 32}}}
  up:
    # 비밀번호 파일은 0600이고 소유자가 배포 계정이라 root로 읽음
    user: "0:0"
    entrypoint: [/opt/bot-migrate/bot-migrate]
    command: [up]
    restart: "no"
    read_only: true
    cap_drop: [ALL]
    cap_add: [DAC_READ_SEARCH]
    security_opt: ["no-new-privileges:true"]
    logging: {driver: json-file, options: {max-size: 10m, max-file: "5"}}
    environment:
      MIGRATE_PASSWORD_FILE: /run/secrets/migrate-password
      PGPORT: "5432"
      PGSSLMODE: verify-full
      PGSSLROOTCERT: /run/secrets/postgres-ca
    volumes: [migrate-bin:/opt/bot-migrate:ro]
    networks: [data]
    deploy: {resources: {limits: {cpus: "0.25", memory: 64M, pids: 32}}}
```

`compose/migrate.yaml`은 구현 PR에서 `services: {}`와 볼륨 `migrate-bin` 선언까지. 첫 서비스를 더하는 PR이 아래처럼 채움(bot-approval의 예)

```yaml
services:
  migrate-install:
    extends: {file: migrate/base.yaml, service: install}
    image: ghcr.io/bot-loop/migrate:<태그>@sha256:<다이제스트>
  migrate-bot-approval:
    extends: {file: migrate/base.yaml, service: up}
    image: &bot-approval ghcr.io/bot-loop/bot-approval:<태그>@sha256:<다이제스트>
    environment:
      MIGRATE_SERVICE: bot-approval
      MIGRATE_RELEASE: *bot-approval
      PGHOST: runtime-pg-rw
      PGDATABASE: runtime
      PGUSER: runtime
    secrets:
      - {source: runtime-pg-app-password, target: migrate-password}
      - {source: runtime-pg-server-tls-ca, target: postgres-ca}
    depends_on:
      migrate-install: {condition: service_completed_successfully}
      runtime-pg-roles: {condition: service_completed_successfully}
volumes:
  migrate-bin:
```

- 서비스 쪽에는 `depends_on: {migrate-bot-approval: {condition: service_completed_successfully}}`. 빠지면 기존 규칙 검사(`rejects_unwaited_one_shot`)가 거부
- 예시 서비스를 넣은 구성이 `tests/compose.sh`의 규칙을 모두 통과(시제품 확인. 렌더링만)

`compose/deploy.sh <env 파일>...`

```sh
files=(-f "$root/compose.yaml")     # PG_PEER_ADDRESS가 있으면 postgres/pair.yaml도 더함
compose() { docker compose "${env_args[@]}" "${files[@]}" "$@"; }
services=$(compose config --services)
for service in $services; do
  case $service in migrate-install) ;; migrate-*) compose run --rm -T "$service" ;; esac
done
compose up -d --wait
```

- `set -euo pipefail`. `config`가 실패하거나 마이그레이션 하나라도 실패하면 그 코드로 끝나고 `up`까지 가지 않음
- 첫 설치도 같은 명령. `run`이 `depends_on`의 Postgres를 먼저 띄움. 첫 설치의 `PG_INIT=allow`는 셸에서 그대로 줌
- 서버 2대 구성(#28)은 `compose config --environment`의 `PG_PEER_ADDRESS`로 알아봄. `pair.yaml` 없이 배포하면 Postgres가 상대 서버를 모르는 설정으로 다시 떠 복제가 끊기므로 인자로 고르게 하지 않음. 주 서버에서만 실행. 대기 서버의 Postgres는 읽기 전용이라 마이그레이션이 실패하고, 마이그레이션할 서비스가 없으면 앱까지 띄움
- `run`은 설정이 바뀐 의존 서비스도 다시 만듦. Postgres 설정과 마이그레이션을 같은 배포에 넣으면 마이그레이션이 실패해도 Postgres는 재시작된 뒤임
- `up`에서 `migrate-*`가 한 번 더 돌지만 적용할 것이 없어 바로 끝남

### 도구 이미지

- `images/migrate/Dockerfile`. 실행 파일은 이미지 밖에서 만들어 복사하므로 내려받는 기반 이미지가 없음

```dockerfile
FROM scratch
ARG TARGETARCH
COPY ${TARGETARCH}/bot-migrate /bot-migrate
USER 65532:65532
ENTRYPOINT ["/bot-migrate"]
```

- 빌드: `CGO_ENABLED=0 GOOS=linux GOARCH=<amd64|arm64> go build -trimpath -ldflags='-s -w' -o out/migrate/<아키텍처>/bot-migrate ./tools/migrate`. 빌드 컨텍스트는 `out/migrate`
- 발행은 `.github/workflows/migrate-image.yml`: `main` push에서 `tools/migrate/**`, `images/migrate/**`, `go.mod`, `go.sum`이 바뀌었을 때와 수동 실행. 권한은 `contents: read`, `packages: write`. 두 아키텍처를 `docker buildx build --provenance=false --push`로 올리고 태그는 `git-<커밋 앞 12자리>`. 다이제스트를 작업 요약에 출력
- 다이제스트는 발행 뒤에 정해지므로 구현 PR은 `migrate.image.tag`를 비워 둠. 구현 PR이 병합되면 발행된 다이제스트를 첫 서비스 PR이 고정
- GHCR 패키지는 처음에 비공개로 만들어짐([GitHub 문서](https://docs.github.com/en/packages/learn-github-packages/configuring-a-packages-access-control-and-visibility)). 공개로 바꾸는 일은 조직 관리자가 화면에서 한 번 함. 바꾸기 전에는 `local/preload.sh`가 이 이미지를 받지 못함

### 서비스를 처음 더하는 PR

`dp-umbrella.md`의 「서비스 차트 추가」에 더해 함께 고침

| 파일 | 내용 |
|---|---|
| `charts/bot-platform/values.yaml` | `migrate.image.tag`(처음 한 번), `migrate.services.<서비스>.database` |
| `versions.yaml` | `images`에 `migrate`(처음 한 번)와 서비스 이미지 |
| `compose/migrate.yaml`, `compose/services.yaml` | `migrate-install`(처음 한 번), `migrate-<서비스>`, 서비스의 `depends_on` |
| `tools/deploy-consistency/services.yaml`, `config/migrate.schema.json` | #15의 검사가 병합돼 있으면 두 컨테이너의 짝과 위 여덟 키 |
| `charts/bot-platform/templates/network/_network.tpl` | 서비스 파드가 쓰는 내부 경로. `migrate` 파드의 경로는 이미 있음 |

### 서비스 저장소가 할 일

- 이미지에 `/migrations`를 넣음. 하위 차트의 값에 `image.repository`, `image.tag`를 둠
- PR CI에서 빈 Postgres 18에 아래 순서로 실행. 도구는 `go install github.com/bot-loop/bot-deploy/tools/migrate@<커밋>`으로 받음(실행 파일 이름은 `migrate`)

```sh
MIGRATE_RELEASE=previous migrate up -dir <마지막 배포 태그의 migrations>
MIGRATE_RELEASE=next migrate up -dir migrations
<마지막 배포 태그의 DB 테스트를 이 DB에서 실행>
```

- 둘째 줄이 한 배포에 확장과 축소를 함께 넣은 PR을 거부하고, 셋째 줄이 한 버전 전 서비스가 새 스키마에서 도는지 확인. 아직 배포한 적이 없으면 둘째 줄만 실행

## 오류 종류와 실패 때 동작

| 상황 | 메시지에 들어가는 말 | 남는 상태 |
|---|---|---|
| 빠진 환경 변수, 잘못된 인자 | `<키>가 비어 있음`, 사용법 | 접속하지 않음. 종료 코드 2 |
| 파일이 없음, 이름이나 번호가 틀림, 모르는 지시문 | `마이그레이션 파일이 없음`, `파일 이름이 NNNN_이름.sql이 아님`, `번호가 이어지지 않음`, `모르는 지시문` | 접속하지 않음 |
| 시간 상한 설정이 든 파일 | `시간 상한을 바꿀 수 없음` | 접속하지 않음 |
| 적용한 파일의 내용이나 이름이 바뀜 | `적용된 파일이 바뀜`과 두 체크섬의 앞 12자리 | 아무것도 적용하지 않음 |
| 확장과 축소가 한 배포에 있음 | `<번호>를 앞 배포에서 먼저 적용해야 함` | 아무것도 적용하지 않음 |
| 지시문 없이 깨지는 변경 | `옛 서비스를 깨뜨리는 변경: <표.열>: <종류>` | 그 파일은 롤백. 앞 파일은 적용됨 |
| 서비스가 쓰는 열 삭제 | `지금 서비스가 쓰는 열 삭제: <표.열>` | 같음 |
| 잠금 5초 초과 | `canceling statement due to lock timeout (SQLSTATE 55P03)` | 같음. 다시 실행하면 이어서 적용 |
| 파일 30초 초과 | `canceling statement due to statement timeout (SQLSTATE 57014)` | 같음 |
| 같은 이름의 인덱스가 다른 표에 있음 | `<표>에 유효한 인덱스 <이름>가 없음` | 기록하지 않음. 이름을 바꾼 새 이미지로 다시 배포 |
| 인덱스 파일 실패 | 위 두 메시지 | 무효 인덱스가 남고 다음 실행이 지움 |
| 다른 마이그레이션이 2분 넘게 돎 | `다른 마이그레이션이 끝나지 않음` | 아무것도 적용하지 않음 |
| SQL 오류 | 파일 이름, 서버 메시지, SQLSTATE | 그 파일은 롤백 |
| 비밀번호 파일이 없거나 비어 있음 | 파일 경로 | 접속하지 않음 |
| 접속 실패, 인증 실패 | 호스트와 역할. 비밀번호는 없음 | 아무것도 적용하지 않음 |
| 도중에 종료 신호 | `canceling statement due to user request (SQLSTATE 57014)` | 그 파일은 롤백 |
| 도구 이미지를 고정하지 않고 서비스를 더함 | 렌더링: `형식이 아님` | 클러스터는 그대로 |
| 하위 차트가 없는 서비스 이름 | 같음(`이미지 "<nil>"`) | 같음 |

- 서비스 둘 가운데 하나만 실패해도 배포 전체가 멈춤. 먼저 끝난 서비스의 스키마는 앞서 있지만 옛 서비스와 호환되는 변경뿐임
- 앞 배포의 마이그레이션은 됐는데 서비스 교체가 실패해 두 버전 전 서비스가 돌고 있으면 도구는 알 수 없음. 축소가 든 배포 전에 앞 배포의 서비스가 돌고 있는지 사람이 확인

## 테스트

### 안전장치마다 빼면 실패해야 하는 테스트

| 안전장치 | 빼는 방법 | 실패해야 하는 테스트 |
|---|---|---|
| `lock_timeout` 5초 | 세션 설정에서 삭제하거나 10초로 변경 | `TestUp_LockTimeout`, `compose_lock_contention_keeps_old_service` |
| 시간 상한을 바꾸는 파일 거부 | 해당 검사 삭제 | `TestLoad_RejectsTimeoutSetting` |
| `statement_timeout` 30초 | 세션 설정에서 삭제 | `TestUp_StatementTimeout` |
| 열 삭제를 한 번에 하는 마이그레이션 거부(지시문 없음) | 카탈로그 비교 삭제 | `TestUp_RejectsUndeclaredChange` |
| 같은 거부(확장과 축소가 한 배포) | `after`의 `release` 비교 삭제 | `TestUp_RejectsContractInSameRelease` |
| 같은 거부(서비스가 쓰는 열) | 기본값 없는 `NOT NULL` 검사 삭제. 적용 직전과 실행 시작 때의 열을 보는 두 조건 각각 | `TestUp_RejectsDropOfRequiredColumn` |
| 적용된 파일의 체크섬 변경 거부 | 체크섬 비교 삭제 | `TestUp_RejectsChangedFile` |
| 적용된 파일의 이름 변경 거부 | 이름 비교 삭제 | `TestUp_RejectsRenamedFile` |
| 파일 안의 `COMMIT` 거부 | `DO`로 감싸지 않고 전송 | `TestUp_RejectsCommitInFile` |
| 동시 실행 차단 | advisory lock 삭제 | `TestUp_ConcurrentRunsSerialize` |
| 대기 중 교착 방지 | `pg_try_advisory_lock` 반복을 `pg_advisory_lock`으로 변경 | `TestUp_WaiterDoesNotBlockConcurrentIndex` |
| 무효 인덱스 정리 | 정리 단계 삭제 | `TestUp_RebuildsInvalidIndex` |
| 종료 신호 때 서버 문장 취소 | 취소 요청 설정 삭제 | `TestUp_CancelStopsServerStatement` |
| 빈 폴더 거부 | 해당 검사 삭제 | `TestLoad_RejectsEmptyDir` |
| 실패하면 배포 중단(Helm) | hook 주석 삭제, `backoffLimit` 변경 | `job_is_blocking_hook`, `kind_failed_job_keeps_old_service` |
| 실패하면 배포 중단(Compose) | `deploy.sh`에서 마이그레이션 반복문 삭제 | `compose_failed_migration_keeps_old_service` |
| 서버 2대 구성의 복제 유지 | `deploy.sh`에서 `pair.yaml`을 더하는 부분 삭제 | `deploy_keeps_pair_on_two_servers` |
| Job과 서비스의 이미지가 같음 | 템플릿에서 이미지를 다른 값으로 읽음 | `job_uses_service_image` |

- 구현에서 표의 조건을 하나씩 뺐을 때 해당 테스트가 실패하는 것을 확인
- `TestUp_LockTimeout`은 다른 연결이 표를 읽는 트랜잭션을 연 채로 두고, SQLSTATE가 `55P03`이며 걸린 시간이 4초 이상 8초 미만일 때만 통과

### 나머지 테스트

| 이름 | 확인하는 것 |
|---|---|
| `TestLoad_RejectsBadName`, `TestLoad_RejectsGap`, `TestLoad_RejectsUnknownDirective`, `TestLoad_RejectsBadAfter`, `TestLoad_RejectsOtherNoTransaction` | 파일 규약 |
| `TestBreaking` | 표 이름 변경, 열 이름 변경, 타입 변경, 기본값 없는 `NOT NULL` 추가, 파티션 삭제, 허용되는 추가 |
| `TestUp_FreshDatabaseAppliesAll` | 처음 배포에서 확장과 축소를 함께 적용. 중간에 실패한 뒤 같은 `release`로 다시 실행해도 이어서 적용 |
| `TestUp_Idempotent` | 두 번째 실행은 적용 0개, 종료 코드 0 |
| `TestUp_OlderImageAfterRollback` | 기록이 이미지보다 앞서도 성공 |
| `TestUp_PartialFailureKeepsEarlierFiles` | 둘째 파일이 실패하면 첫째만 기록됨 |
| `TestUp_ErrorHidesPasswordAndDetail` | 틀린 비밀번호와 고유 제약 위반의 출력에 비밀번호와 행의 값이 없음 |
| `TestUp_RequiresEnvironment` | 여덟 키를 하나씩 비우면 종료 코드 2 |
| `TestUp_TimeoutsPerFile` | 인덱스 파일은 15분, 그다음 파일은 다시 30초와 5초. 앞 파일이 바꾼 `search_path`가 남지 않음 |
| `TestUp_GivesUpWaiting` | 다른 마이그레이션이 끝나지 않으면 상한 뒤에 실패 |
| `TestUp_RejectsIndexOnOtherTable`, `TestUp_IndexFileTakesOneStatement` | 다른 표의 같은 이름 인덱스, 문장이 둘인 인덱스 파일을 거부 |
| `TestReadConfig_IgnoresOtherSettings`, `TestReadConfig_RejectsEmptyPassword` | `PGPASSWORD`, `PGOPTIONS`를 쓰지 않음. 빈 비밀번호 파일 거부 |
| `TestInstall_ReplacesRunningBinary` | 실행 중인 파일이 있어도 교체되고 권한이 0555 |
| `renders_no_job_without_services`, `job_only_in_services_stage` | 서비스가 없거나 `tags.services=false`면 Job이 없음 |
| `unpinned_tool_rejected`, `unknown_service_rejected`, `unknown_database_rejected` | 렌더링 거부 |
| `databases_match_clusters` | `migrate.databases`의 호스트, 역할, Secret, DB가 CNPG `Cluster` 정의와 같음 |
| `network_opens_only_migration_databases` | `tags.services=false`로 렌더링한 정책에서 Job 파드의 라벨로 닿는 곳이 DNS 말고는 `migrate.databases`의 두 Postgres 5432뿐이고 받는 쪽 정책도 열려 있음 |
| `job_containers_are_restricted` | 두 컨테이너의 `securityContext`와 메모리 상한 |
| `deploy_requires_env_file` | 인자가 없으면 종료 코드 2 |
| `same_env_keys_in_helm_and_compose` | 두 정의의 환경 변수 키가 위 여덟 개와 같음 |
| `compose_fixture_passes_rules` | 예시 서비스를 넣은 구성이 사내 env의 예시 값으로 `tests/compose.sh check`를 통과 |
| `compose_new_service_runs_after_success` | 잠금을 풀고 다시 배포하면 새 서비스가 새 스키마에서 돎. 볼륨의 도구를 지워 두어 배포마다 도구를 다시 설치하는 것도 확인 |
| `old_service_runs_on_new_schema` | 이전 이미지로 되돌려 배포하면 새 스키마에서 이전 예시 서비스의 쓰기가 계속 성공 |

- `compose_lock_contention_keeps_old_service`(이슈의 완료 조건): 예시 서비스 v1이 자기 표에 행을 계속 넣는 상태에서 다른 연결이 표 잠금을 쥐고 v2를 배포. `deploy.sh`가 1로 끝나고, v1 컨테이너의 ID와 `StartedAt`이 그대로이며, 새 열이 없고, 잠금을 푼 뒤 행 수가 늘어야 통과. 표 잠금은 `ALTER TABLE`과 충돌하고 `INSERT`와는 충돌하지 않는 `ACCESS SHARE`(읽기 트랜잭션)를 씀
- `kind_failed_job_keeps_old_service`는 같은 시나리오를 Helm으로 함. `helm upgrade`가 실패하고 Deployment의 이미지와 파드 UID가 그대로여야 통과
- `kind_data_stage_enforces_policies`: 설치 2단계처럼 `tags.services=false`로 설치한 뒤 기본 거부 정책이 접속을 막기 시작하는지 확인. 뒤의 Job은 이 정책 아래에서 돎

### 작성 규칙

- 단위 테스트는 `go test -race ./tools/migrate/...`로 돌고 DB가 필요 없음. DB 테스트는 `integration` 빌드 태그를 붙이고 `tests/migrate.sh`가 Postgres 컨테이너를 띄워 실행. 접속 정보가 없으면 건너뛰지 않고 실패
- `tests/migrate.sh`의 순서: 렌더링 검사 → DB 테스트 → Compose 시나리오. `docker`, `helm`, `yq`, `python3`, `go`, `openssl`이 없으면 2로 끝남
- Postgres는 `versions.yaml`의 `postgresql` 이미지. superuser가 아닌 `CREATEDB` 역할로 접속하고 테스트마다 DB를 새로 만듦. 포트는 `127.0.0.1`에 자동 배정
- Compose 시나리오는 `compose/`의 사본에서 돎. 사본의 `include`를 `postgres.yaml`과 `migrate.yaml`로 줄이고, `runtime-pg`와 그 의존 서비스(`pgbackrest-files`, `backup-relay`)만 남기고, `migrate.yaml`을 예시 서비스로 바꿔 사본의 `deploy.sh`를 실행. `deploy.sh`에 테스트용 인자를 두지 않음
- 프로젝트 이름은 셸의 `COMPOSE_PROJECT_NAME`으로 따로 줌. 끝나면 이 프로젝트의 컨테이너와 볼륨, 만든 이미지만 지움
- 비밀값과 인증서는 배포와 같은 `local/secrets.sh files`와 `compose/tls/certs.sh issue`로 만듦. kind의 Postgres는 WAL 아카이브를 끔(pgBackRest 없음)
- 비밀값과 예시 파일은 `out/` 아래 임시 폴더에 둠. 맥의 컨테이너 VM은 `/var/folders`를 공유하지 않을 수 있음
- `tests/migrate-kind.sh`: kind 클러스터를 만들고 Postgres `Deployment` 하나와, 우산 차트 사본에서 마이그레이션 템플릿과 네트워크 정책만 남기고 예시 서비스 하위 차트를 넣은 차트를 설치. 이 테스트는 CI에서 돌리고 로컬은 자원이 될 때만
- `ok <이름>`이나 `FAIL <이름>`을 출력하고 끝까지 실행한 뒤 실패가 있으면 1로 끝남. 건너뛰기 분기를 두지 않음

## 파일별 변경

| 파일 | 내용 |
|---|---|
| `tools/migrate/main.go` | 명령, 환경 변수, 종료 코드, `install` |
| `tools/migrate/files.go`, `files_test.go` | 폴더 읽기와 지시문 |
| `tools/migrate/schema.go`, `schema_test.go` | 표·열 목록과 비교 |
| `tools/migrate/up.go`, `up_test.go`(`integration` 태그), `main_test.go` | 적용 순서와 DB 테스트, 환경 변수와 `install` 테스트 |
| `go.mod`, `go.sum` | `github.com/jackc/pgx/v5` |
| `images/migrate/Dockerfile` | 위 내용 |
| `charts/bot-platform/templates/migrate/job.yaml` | 위 템플릿 |
| `charts/bot-platform/values.yaml`, `values.schema.json` | `migrate` 키 |
| `charts/bot-platform/templates/network/_network.tpl` | `migrate` 파드 → 두 Postgres 5432 |
| `compose/migrate/base.yaml`, `compose/migrate.yaml`, `compose/deploy.sh` | 위 내용. `deploy.sh`는 실행 권한 |
| `tests/migrate.sh`, `tests/migrate-kind.sh` | 위 테스트. 실행 권한 |
| `tests/fixtures/migrate/` | 두 스크립트가 함께 쓰는 `lib.sh`, 예시 서비스의 코드와 `Dockerfile`(셸 없는 이미지), 하위 차트, `migrate.yaml`, kind용 `postgres.yaml`, SQL. 이미지 `vN`은 마이그레이션을 `0001`부터 N개 가지고 `v3`의 `0003`은 거부되는 파일 |
| `tests/egress.sh` | 서비스가 없으면 Job 파드도 없으므로 `allow-migrate`는 「맞는 파드가 없음」 검사에서 뺌. 라벨은 `tests/migrate.sh`가 대조 |
| `tests/schema.sh` | `versions_match_rendered_images`가 `postgres.image`처럼 `migrate.image`도 더함. `tag`가 비어 있으면 더하지 않음 |
| `.github/workflows/ci.yml`, `.github/workflows/migrate-image.yml` | 아래 CI, 위 발행 |
| `docs/design/tasks/dp-umbrella.md` | 「설치 명령」을 세 단계로. 「서비스 차트 추가」에 이 문서 링크 |
| `docs/design/tasks/dp-compose.md`, `README.md` | 기동 명령을 `compose/deploy.sh`로, 폴더 표, 마이그레이션 절 |
| `docs/design/tasks/dp-argocd.md` | 서비스 단계의 `PreSync`, 선택 동기화 금지 |
| `docs/design/tasks/dp-values.md` | 설치 단계 수 |
| `docs/design/postgres.md` | 「보안」의 마이그레이션 역할이 DB 소유자라는 것 |
| `docs/design/tasks/dp-migrate.md` | 구현하며 달라진 것 |

세 단계 설치 명령. 1단계는 지금과 같음

```sh
helm upgrade bot-platform charts/bot-platform -n bot-platform -f values-local.yaml \
  --set tags.services=false --wait --timeout 20m
helm upgrade bot-platform charts/bot-platform -n bot-platform -f values-local.yaml --wait --timeout 20m
```

다른 작업과 겹치는 파일

| 파일 | 다른 작업 | 이 작업이 고치는 것 |
|---|---|---|
| `charts/bot-platform/values.yaml`, `values.schema.json` | #9, #10, #13, #19 | 루트 키 `migrate`만 |
| `tests/schema.sh` | #10 | `migrate.image` 줄만 |
| `charts/bot-platform/templates/network/_network.tpl` | #10 | #10이 먼저 병합돼 이 작업이 `migrate` 파드 → `runtime-pg`, `ontology-pg` 5432를 더함. 파드 라벨은 위 템플릿의 `name`과 `instance` |
| `compose/postgres/entrypoint.sh`, `compose/postgres.yaml` | #24, #28 | 고치지 않음 |
| `.github/workflows/ci.yml`, `README.md` | 여러 작업 | 자기 작업 이름과 절만 더함 |
| `local/up.sh` | #6 | 고치지 않음. #6이 `up` 대신 `compose/deploy.sh`를 부름 |
| `tools/deploy-consistency/services.yaml` | #15 | 고치지 않음. 기본 렌더링에 Job이 없음. 첫 서비스 PR이 짝을 더함 |

- `values-company.yaml`, `values-local.yaml`, `values-diff-allow.yaml`, `secrets.schema.yaml`, `versions.yaml`, `tests/compose.sh`, `env/`는 바뀌지 않음

### CI(`.github/workflows/ci.yml`)

- 작업 `migrate`: `ubuntu-24.04`, `timeout-minutes: 15`. `actions/setup-go`, `azure/setup-helm`과 의존성 받기는 다른 작업과 같은 커밋 SHA와 명령. 단계는 `shellcheck -x`(`compose/deploy.sh`, `tests/migrate.sh`, `tests/migrate-kind.sh`, `lib.sh`) → `go vet -tags integration` → `go test -race ./tools/migrate/...` → `tests/migrate.sh`
- 작업 `migrate-kind`: `timeout-minutes: 20`. kind와 crane 설치 → `tests/migrate-kind.sh`

## 검증 명령

```sh
helm lint charts/bot-platform
go test -race ./tools/migrate/... && tests/migrate.sh
tests/schema.sh && tests/argocd.sh && tests/render-same.sh && tests/compose.sh && tests/secrets.sh
go run ./tools/values-diff
```

- 구현 PR은 이슈의 완료 조건(잠금 경합 테스트)을 채움. 할 일 가운데 「한 버전 전 서비스가 새 스키마에서 도는지 CI 확인」은 예시 서비스로만 채워지고, 실제 서비스의 확인은 서비스 저장소의 CI가 맡음

## 다른 저장소에 남는 일

- bot-approval `migrations/0004_drop_proposal_content.sql` 첫 줄에 `-- bot-migrate: contract after=0003`이 필요함. 지시문 없이 네 파일을 적용하면 `0004`에서 거부되고, 넣으면 처음 배포에서 네 파일이 모두 적용됨(시제품 확인). 아직 배포한 적이 없어 파일을 고쳐도 됨
- bot-approval, bot-runtime, ontology: 「서비스 저장소가 할 일」. ontology의 버전 간 확인은 bot-loop/ontology#13
- GHCR 패키지를 공개로 바꾸는 일: 조직 관리자

## 구현 확인

- 볼륨에 복사한 실행 파일이 셸 없는 서비스 이미지에서 실행됨. Compose와 kind 모두
- `cap_drop: [ALL]`에 `DAC_READ_SEARCH`만 더한 root가 소유자가 다른 0600 비밀번호 파일을 읽음. 빼면 배포가 실패함
- `docker compose run`이 끝난 `migrate-install`을 배포마다 다시 실행하고 돌던 서비스는 건드리지 않음
- Helm hook Job이 실패하면 `helm upgrade`가 실패하고 돌던 Deployment의 이미지와 파드가 그대로임. hook 주석을 빼면 `kind_failed_job_keeps_old_service`가 실패함

## 확인 못 한 것

클러스터와 레지스트리가 필요한 것

- Argo CD의 `PreSync` 대응과 실패 뒤 재시도. 문서로만 확인하고 적용해 보지 못함
- CNPG가 띄운 Postgres에 마이그레이션 Job이 붙는 것과 `runtime-pg-app` Secret의 키. kind 테스트의 Postgres는 Compose와 같은 시작 스크립트로 띄운 것이고 `Cluster` 정의와는 이름만 대조함. kind 스모크(#5)는 서비스를 켜지 않아 Job이 없음. 서비스를 더하는 bot-loop/bot-runtime#30에서 확인
- 이미지 발행 워크플로. `main`에 병합된 뒤 처음 돎. [미확인] 이 조직에서 `GITHUB_TOKEN`의 `packages: write`만으로 새 GHCR 패키지가 만들어지는지

운영에서 정할 것

- 30초와 15분이 실제 데이터 크기에서 충분한지. 서비스가 배포된 뒤 #38의 부하 테스트에서 봄
