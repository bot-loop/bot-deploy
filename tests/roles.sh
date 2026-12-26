#!/usr/bin/env bash
# 서비스별 로그인 역할, 권한, TLS, 비상 접속 확인. 계약은 docs/design/roles.md
# 앞은 렌더링 검사, 뒤는 Compose의 Postgres 두 개와 PgBouncer에 역할마다 접속하는 한 시나리오
# docker, helm, yq, go, openssl이 필요함. 만든 컨테이너·네트워크·볼륨은 끝날 때 지움. 이미지를 미리 넣은 곳은 PULL=never
# 테스트 함수는 run이 이름으로 부름. 작은따옴표 안의 $는 컨테이너의 셸이 풂
# shellcheck disable=SC2016,SC2317,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh
# shellcheck source=tests/lib/planted-format.sh
. tests/lib/planted-format.sh
need docker helm yq go openssl
docker compose version >/dev/null 2>&1 || { echo "docker compose 없음" >&2; exit 2; }
while read -r archive; do
  [ -f "charts/bot-platform/charts/$archive" ] ||
    { echo "helm dependency build charts/bot-platform 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' charts/bot-platform/Chart.yaml)

# 맥의 컨테이너 VM은 임시 폴더를 공유하지 않을 수 있어 저장소 안에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/roles-test.XXXXXX")
project=roles-test-$$
pull=${PULL:-missing}
postgres_image=$(yq '.images[] | select(.name == "postgresql") | .repository + ":" + .tag + "@" + .digest' versions.yaml)
ca=/run/secrets/pg-tls-ca
emergency_pid=

dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$project" \
    --env-file env/local.env --env-file "$tmp/test.env" -f compose/compose.yaml "$@"
}
cleanup() {
  [ -z "$emergency_pid" ] || kill "$emergency_pid" 2>/dev/null
  [ ! -f "$tmp/test.env" ] || dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

is() { [ "$1" = "$2" ] || { echo "기대값 $1"; echo "실제 값 $2"; return 1; }; }
# refuses <출력에 있어야 하는 말> <명령>...
refuses() {
  local want=$1 out
  shift
  if out=$("$@" 2>&1); then
    echo "거부하지 않음: $*"
    echo "$out"
    return 1
  fi
  [[ $out == *"$want"* ]] || { echo "문구가 없음: $want"; echo "$out"; return 1; }
}

# --- 렌더링과 목록

# refuses가 부를 때만 인자가 있음
# shellcheck disable=SC2120
render() { helm template bot-platform charts/bot-platform -n bot-platform -f values-local.yaml "$@"; }
database_roles() { yq -N "select(.kind == \"DatabaseRole\") | $1" "$tmp/chart.yaml"; }
sorted_words() { tr -s ' ,' '\n' | grep . | LC_ALL=C sort; }

# 역할 하나라도 빠진 곳이 있으면 그 배포 대상에서만 접속이 안 되거나 권한이 다름
roles_match_everywhere() {
  local db want members file
  # shellcheck disable=SC2119
  render >"$tmp/chart.yaml" || return 1
  dc config --format json >"$tmp/compose.json" || return 1
  for db in runtime ontology; do
    want=$(yq ".postgres.roles.$db | keys | .[]" charts/bot-platform/values.yaml | LC_ALL=C sort)
    members=$(yq ".postgres.roles.${db}[].setRole[]" charts/bot-platform/values.yaml | LC_ALL=C sort)
    file=sql/roles/create/$db.sql
    echo "$db: CNPG" && is "$want" "$(database_roles "select(.spec.cluster.name == \"$db-pg\" and .spec.login and .spec.name != \"heartbeat\") | .spec.name" |
      LC_ALL=C sort)" || return 1
    echo "$db: SET ROLE 역할" && is "$members" "$(grep -B1 'member.sql' "$file" | sed -n 's/^.set role //p' | LC_ALL=C sort)" &&
      is "$members" "$(database_roles "select(.spec.cluster.name == \"$db-pg\" and (.spec.login | not) and
        .spec.name != \"action_audit\") | .spec.name" | LC_ALL=C sort)" || return 1
    echo "$db: 생성 SQL" && is "$(sorted_words <<<"$want $db")" \
      "$(grep -B1 'login.sql' "$file" | sed -n 's/^.set role //p' | LC_ALL=C sort)" || return 1
    echo "$db: 접속 권한" && is "$want" "$(sed -n "s/^GRANT CONNECT ON DATABASE $db TO \(.*\);/\1/p" "sql/roles/$db.sql" |
      sorted_words)" || return 1
    echo "$db: pg_hba" && is "$want" "$(yq -p=json -oy ".services.$db-pg.environment.PG_SERVICE_ROLES" "$tmp/compose.json" |
      sorted_words)" || return 1
    echo "$db: 비밀번호" && is "$(sorted_words <<<"$want $db")" "$(role_secrets "$db-pg-roles")" || return 1
  done
  echo "감사 역할" && is 'ontology-pg false' "$(database_roles 'select(.spec.name == "action_audit") |
    .spec.cluster.name + " " + (.spec.login | tostring)')" || return 1
  echo "heartbeat 역할" && is "$(printf '%s-pg true %s-pg-heartbeat-db\n' langfuse{,} ontology{,} runtime{,} temporal{,})" \
    "$(database_roles 'select(.spec.name == "heartbeat") | .spec.cluster.name + " " + (.spec.login | tostring) + " " +
      .spec.password.secret' | LC_ALL=C sort)" || return 1
  want=$(yq '.postgres.roles[] | keys | .[]' charts/bot-platform/values.yaml | LC_ALL=C sort)
  echo "PgBouncer" && is "$want" "$(role_secrets pgbouncer)" || return 1
  # 비밀값 파일은 역할 이름과 같은 Secret의 것
  want=$(sed 's/_/-/g; s/$/-db/' <<<"$want")
  is "$want" "$(yq '.secrets[] | select(.k8s == "cnpg" and .name == "*-db") | .name' secrets.schema.yaml | LC_ALL=C sort)" &&
    is "$want" "$(database_roles 'select(.spec.login and .spec.name != "heartbeat") | .spec.password.secret' | LC_ALL=C sort)"
}
role_secrets() {
  yq -p=json -oy ".services.$1.secrets[].target" "$tmp/compose.json" | sed -n 's|^\(/run/secrets/\)\{0,1\}role-||p' | LC_ALL=C sort
}

database_roles_are_unprivileged() {
  is false "$(database_roles '.spec | (.superuser, .createdb, .createrole, .replication, .bypassrls)' | sort -u)" &&
    is 'ontology_sync false' "$(database_roles 'select(.spec.inRoles) | .spec.name + " " + (.spec.inherit | tostring)')" &&
    is '' "$(database_roles 'select((.spec.login | not) and .spec.password) | .spec.name')" &&
    is generate "$(database_roles 'select(.spec.login) | .spec.password.mode' | sort -u)"
}

chart_rejects_role_attributes() {
  refuses "additional properties 'superuser' not allowed" render --set postgres.roles.runtime.bot_approval.superuser=true &&
    refuses "at '/postgres/roles/runtime'" render --set postgres.roles.runtime.postgres.setRole= &&
    refuses "at '/postgres/roles'" render --set postgres.roles.temporal.some_role.setRole=
}

# CA Secret에는 CA 키도 들어 있으므로 인증서만 붙임
migrate_job_verifies_server() {
  make_chart "$tmp/chart" &&
    helm template bot-platform "$tmp/chart" "${service_values[@]}" \
      --set-string "migrate.image.tag=test@sha256:$(printf '0%.0s' $(seq 64))" >"$tmp/migrate.yaml" || return 1
  local job='select(.kind == "Job" and .metadata.name == "migrate-example") | .spec.template.spec'
  is 'verify-full /run/postgres-ca/ca.crt' "$(yq -N "$job | .containers[0].env | map(select(.name == \"PGSSL*\") | .value) | join(\" \")" "$tmp/migrate.yaml")" &&
    is 'runtime-pg-server-tls ca.crt' "$(yq -N "$job | .volumes[] | select(.name == \"postgres-ca\") | .secret |
      .secretName + \" \" + (.items | map(.key) | join(\" \"))" "$tmp/migrate.yaml")"
}

pgbouncer_verifies_servers() {
  yq '.configs.pgbouncer-config.content' compose/pgbouncer.yaml | sed -n 's/^ *\(.*_tls_sslmode = .*\)/\1/p' >"$tmp/modes"
  diff <(printf '%s\n' 'client_tls_sslmode = require' 'server_tls_sslmode = verify-full') "$tmp/modes"
}

emergency_rejects_bad_requests() {
  local minutes
  # psql 명령이 false라 검사를 지나치면 다른 문구로 실패함
  issue() {
    sql/roles/emergency.sh issue --database "${4:-runtime}" --minutes "$1" --by "$2" --approved-by "$3" --out "$tmp/none" -- false
  }
  refuses '요청자와 승인자가 같음' issue 10 alice alice && refuses '요청자와 승인자가 같음' issue 10 alice Alice &&
    refuses '--approved-by 형식이 다름' issue 10 alice '' && refuses '--by 형식이 다름' issue 10 "a'; DROP" bob &&
    refuses '--database 형식이 다름' issue 10 alice bob 'x"; DROP' || return 1
  for minutes in 0 241 999 -1 1h ''; do
    refuses '--minutes는 1에서 240까지' issue "$minutes" alice bob || return 1
  done
  refuses '비상 접속 역할이 아님' sql/roles/emergency.sh revoke --database runtime bot_approval -- false &&
    refuses '발급하지 못함' issue 10 alice bob || return 1
  [ ! -e "$tmp/none" ] || { echo "비밀번호 파일이 남음"; return 1; }
}

# 문서와 스크립트에서 superuser로 앱 DB에 psql을 여는 줄. 접속 옵션은 같은 줄이나 다음 줄에 있음
superuser_commands_pin_search_path() {
  local found
  found=$(git ls-files -z docs charts compose tools sql | xargs -0 awk '
    # 역슬래시로 이은 줄은 한 명령
    { line = held $0 }
    /\\$/ { held = substr(line, 1, length(line) - 1); next }
    { held = "" }
    line ~ /(-c postgres|-u postgres|as_superuser) .*psql / && line ~ / -d / && line !~ / -d postgres/ {
      print (line ~ /PGOPTIONS=.-c search_path=pg_catalog. |as_superuser / ? "pinned" : "open") " " FILENAME ": " line
    }') || return 1
  is '' "$(grep '^open' <<<"$found")" &&
    # 찾는 규칙이 틀려 아무것도 못 찾아도 통과하지 않게 함
    is 'docs/measurements/postgres-capacity.md docs/runbooks/compose-upgrade.sh docs/runbooks/postgres-upgrade.md docs/runbooks/postgres-upgrade.sh docs/runbooks/postgres/disk-full.md' \
      "$(cut -d' ' -f2 <<<"$found" | tr -d : | LC_ALL=C sort -u | xargs)"
}

# --- Compose. 위에서 아래로 이어지는 한 시나리오

up() { dc up -d --wait --wait-timeout 180 --quiet-pull --pull "$pull" "$@" >"$tmp/up" 2>&1 || { cat "$tmp/up"; dc logs --tail 30; return 1; }; }
cluster_of() { case $1 in ontology*) echo ontology ;; *) echo runtime ;; esac; }
password_of() {
  case $1 in
    runtime | ontology) cat "$tmp/secrets/$1-pg-app/password" ;;
    *) cat "$tmp/secrets/${1//_/-}-db/password" ;;
  esac
}
# connect <역할> <접속 문자열> <psql 인자>...: 역할의 클러스터 컨테이너에서 psql을 실행
connect() {
  local role=$1 dsn=$2
  shift 2
  dc exec -T -e PGPASSWORD="$(password_of "$role")" "$(cluster_of "$role")-pg" \
    psql -XAtq -v ON_ERROR_STOP=1 -d "user=$role connect_timeout=5 $dsn" "$@"
}
# as <역할> <SQL>...: 자기 DB에 verify-full로 접속해 문장을 차례로 실행
as() {
  local role=$1 db sql args=()
  shift
  db=$(cluster_of "$role")
  for sql in "$@"; do args+=(-c "$sql"); done
  connect "$role" "host=$db-pg-rw dbname=$db sslmode=verify-full sslrootcert=$ca" "${args[@]}"
}
denied() { local role=$1; shift; refuses 'permission denied' as "$role" "$@"; }
# admin <DB> <psql 인자>...: superuser, 유닉스 소켓
admin() { local db=$1; shift; dc exec -T -u postgres "$db-pg" psql -XAtq -v ON_ERROR_STOP=1 -d "$db" "$@"; }

compose_starts() {
  GOARCH=$(docker version -f '{{.Server.Arch}}') CGO_ENABLED=0 GOOS=linux \
    go build -trimpath -o "$tmp/bot-migrate" ./tools/migrate || return 1
  # 백업 저장소가 없으면 archive-push가 실패하고, 컨테이너의 1번 프로세스인 Postgres가 고아가 된 그 프로세스의
  # 종료 코드를 자기 자식의 비정상 종료로 보고 모든 세션을 끊음. 그래서 백업 서비스까지 띄우고 아카이브를 기다림
  up pgbouncer runtime-pg-backup ontology-pg-backup &&
    wait_until 180 "runtime WAL 아카이브" archives runtime && wait_until 180 "ontology WAL 아카이브" archives ontology &&
    # 문장을 모두 남기는 서버에서도 비밀번호가 로그에 없어야 함
    admin runtime -c "ALTER SYSTEM SET log_statement = 'ddl'" -c 'SELECT pg_reload_conf()'
}

archives() {
  [ "$(admin "$1" -c "SELECT last_archived_time > coalesce(last_failed_time, '-infinity') FROM pg_stat_archiver" 2>/dev/null)" = t ]
}

# migrate <DB> <서비스> <호스트> <sslmode>
migrate() {
  docker run --rm --network "${project}_data" --user 0:0 --entrypoint /bot-migrate \
    -v "$tmp/bot-migrate:/bot-migrate:ro" -v "$PWD/tests/fixtures/roles/$1:/migrations:ro" \
    -v "$tmp/secrets/$1-pg-app/password:/run/password:ro" -v "$tmp/secrets/ca.crt:/run/ca.crt:ro" \
    -e MIGRATE_SERVICE="$2" -e MIGRATE_RELEASE=test -e MIGRATE_PASSWORD_FILE=/run/password -e PGHOST="$3" -e PGPORT=5432 \
    -e PGDATABASE="$1" -e PGUSER="$1" -e PGSSLMODE="$4" -e PGSSLROOTCERT=/run/ca.crt "$postgres_image" up
}
migrate_rejects_unverified_server() {
  refuses 'PGSSLMODE는 verify-full만 됨: require' migrate runtime bot-approval runtime-pg-rw require &&
    # 같은 서버를 인증서에 없는 이름으로 부름
    refuses 'certificate is valid for' migrate runtime bot-approval runtime-pg verify-full &&
    is 0 "$(admin runtime -c "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'")"
}
migrations_apply_grants() {
  migrate runtime bot-approval runtime-pg-rw verify-full && migrate ontology ontology ontology-pg-rw verify-full &&
    # 적용할 파일이 없는 배포도 권한을 다시 맞춤
    admin runtime -c 'GRANT DELETE ON approval_proposals TO bot_runtime' &&
    migrate runtime bot-approval runtime-pg-rw verify-full
}

proposal="INSERT INTO approval_proposals (id, expires_at, required, card_sha256, content_sha256) VALUES"
bot_approval_works() {
  as bot_approval "$proposal ('p1', 1, 1, 'a', 'b')" "INSERT INTO approval_approvers VALUES ('p1', 'alice')" \
    "UPDATE approval_proposals SET rejected_by = 'x', rejected_at = now(), claimed_at = now(), finished_at = now(), run_err = 'e'" &&
    is '1|1' "$(as bot_approval 'SELECT (SELECT count(*) FROM approval_proposals), (SELECT count(*) FROM approval_approvers)')"
}
bot_approval_cannot_delete_or_ddl() {
  local sql
  for sql in 'DELETE FROM approval_proposals' 'DELETE FROM approval_approvers' 'TRUNCATE approval_approvers' \
    'UPDATE approval_proposals SET required = 0' "UPDATE approval_approvers SET approver = 'bob'" \
    'CREATE TABLE extra ()' 'CREATE TEMP TABLE extra ()' 'CREATE SCHEMA extra' 'SET ROLE runtime' 'SET ROLE bot_runtime'; do
    denied bot_approval "$sql" || return 1
  done
  refuses 'must be owner' as bot_approval 'ALTER TABLE approval_proposals ADD extra int' &&
    refuses 'must be owner' as bot_approval 'DROP TABLE approval_approvers'
}
other_service_cannot_write() {
  local sql
  for sql in "$proposal ('p2', 1, 1, 'a', 'b')" 'UPDATE approval_proposals SET run_err = NULL' 'DELETE FROM approval_proposals' \
    'TRUNCATE approval_proposals' "INSERT INTO approval_approvers VALUES ('p1', 'mallory')" 'SELECT * FROM approval_proposals'; do
    denied bot_runtime "$sql" || return 1
  done
}
other_database_is_closed() {
  # pg_hba.conf가 먼저 막으므로 CONNECT 권한은 따로 봄
  refuses 'no pg_hba.conf entry' connect bot_approval "host=ontology-pg-rw dbname=ontology sslmode=verify-full sslrootcert=$ca" -c 'SELECT 1' &&
    refuses 'no pg_hba.conf entry' connect bot_approval "host=runtime-pg-rw dbname=postgres sslmode=verify-full sslrootcert=$ca" -c 'SELECT 1' &&
    public_is_revoked runtime && public_is_revoked ontology
}
# 권한을 받은 적 없는 역할에 남은 것은 PUBLIC의 권한. 앞이 DB의 CONNECT, 뒤가 public 스키마의 USAGE
public_is_revoked() {
  echo "$1: PUBLIC 권한" && admin "$1" -c 'CREATE ROLE outsider' &&
    is 'f|f' "$(admin "$1" -c "SELECT has_database_privilege('outsider', '$1', 'CONNECT'), has_schema_privilege('outsider', 'public', 'USAGE')")" &&
    admin "$1" -c 'DROP ROLE outsider'
}

sync_writes_only_its_columns() {
  as ontology_sync 'SET ROLE ontology_sync_github' "INSERT INTO service (id, name) VALUES ('s1', 'a')" "UPDATE service SET name = 'b'" &&
    is b "$(as ontology_api 'SELECT name FROM service')" &&
    denied ontology_sync 'SET ROLE ontology_sync_github' "UPDATE service SET owner = 'x'" &&
    denied ontology_sync 'SET ROLE ontology_sync_slack' "UPDATE service SET name = 'x'" &&
    # 출처를 고르지 않으면 아무것도 못 함
    denied ontology_sync 'SELECT * FROM service' && denied ontology_sync 'SET ROLE ontology_api' &&
    denied ontology_api "UPDATE service SET name = 'x'" && denied ontology_analyst "INSERT INTO service (id) VALUES ('s2')"
}
# ontology 저장소의 액션 기록 표. 앞의 다섯은 서비스가 더하고 뒤의 셋은 트리거만 씀
action_records=(obj_proposal obj_approval obj_execution obj_outcome proposal_event)
action_tables=("${action_records[@]}" action_ref action_log action_log_head)
action_journal_is_append_only() {
  local table role
  for table in "${action_records[@]}"; do
    as ontology_api "INSERT INTO $table VALUES (1, 'approved')" || return 1
  done
  for table in "${action_tables[@]}"; do
    for role in ontology_api ontology_derive ontology_analyst ontology_sync; do
      denied "$role" "UPDATE $table SET note = 'x'" && denied "$role" "DELETE FROM $table" &&
        denied "$role" "TRUNCATE $table" || return 1
    done
    denied ontology_sync 'SET ROLE ontology_sync_github' "UPDATE $table SET note = 'x'" || return 1
  done
}
# 서비스 역할에서 거둔 권한은 소유자로 도는 트리거와 erase_action에 영향이 없어야 함. 앞 테스트가 넣은 행을 씀
action_journal_functions_still_work() {
  is 'approved' "$(as ontology_api 'SELECT status FROM obj_proposal')" &&
    is '5|5|5' "$(as ontology 'SELECT (SELECT count(*) FROM action_ref), (SELECT count(*) FROM action_log), id FROM action_log_head')" &&
    denied ontology_api 'SELECT erase_action(1)' && as ontology 'SELECT erase_action(1)' &&
    is '0|0|6' "$(as ontology 'SELECT (SELECT count(*) FROM obj_proposal), (SELECT count(*) FROM action_ref), id FROM action_log_head')"
}
# 앞의 두 테스트가 남긴 기록. 소유자의 수정도 남아야 함
# 서비스가 부른 SECURITY DEFINER 트리거의 쓰기는 pgAudit이 남기지 않아 소유자의 쓰기로 연쇄 표를 봄
action_journal_writes_are_audited() {
  local table
  as ontology "INSERT INTO obj_outcome VALUES (2, 'a')" 'UPDATE obj_outcome SET id = 3' 'DELETE FROM obj_outcome' &&
    denied ontology_api 'SET ROLE action_audit' || return 1
  dc logs --no-log-prefix ontology-pg >"$tmp/audit" 2>&1 || return 1
  audit_has() {
    grep -q "$1@.*AUDIT: OBJECT,.*,WRITE,$2,TABLE,public.$3," "$tmp/audit" ||
      { grep AUDIT "$tmp/audit" | tail -n 5; echo "$1의 $2 기록이 없음: $3"; return 1; }
  }
  for table in "${action_records[@]}"; do audit_has ontology_api INSERT "$table" || return 1; done
  for table in "${action_records[@]}" action_ref; do audit_has ontology DELETE "$table" || return 1; done
  audit_has ontology UPDATE obj_outcome && audit_has ontology INSERT action_log &&
    audit_has ontology UPDATE action_log_head || return 1
  if grep 'AUDIT: OBJECT' "$tmp/audit" | grep 'public.service'; then echo "대상이 아닌 표가 기록됨"; return 1; fi
}

plaintext_is_refused() {
  local role db
  for role in runtime bot_approval bot_runtime ontology ontology_api ontology_sync; do
    db=$(cluster_of "$role")
    refuses 'no encryption' connect "$role" "host=$db-pg-rw dbname=$db sslmode=disable" -c 'SELECT 1' || return 1
  done
  is t "$(as bot_approval 'SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()')"
}
client_refuses_unverified_server() {
  refuses 'does not match host name "runtime-pg"' \
    connect bot_approval "host=runtime-pg dbname=runtime sslmode=verify-full sslrootcert=$ca" -c 'SELECT 1' || return 1
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj /CN=other -keyout /dev/null \
    -out "$tmp/other-ca.crt" 2>/dev/null
  dc exec -T runtime-pg sh -c 'cat >/run/bot-postgres/other-ca.crt' <"$tmp/other-ca.crt" &&
    refuses 'certificate verify failed' connect bot_approval \
      'host=runtime-pg-rw dbname=runtime sslmode=verify-full sslrootcert=/run/bot-postgres/other-ca.crt' -c 'SELECT 1'
}

pooled="host=pgbouncer port=6432 sslrootcert=$ca"
pgbouncer_requires_tls_and_service_role() {
  is 'bot_approval|t' "$(connect bot_approval "$pooled dbname=runtime sslmode=verify-full" \
    -c 'SELECT current_user, ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()')" &&
    is 'ontology_api|t' "$(connect ontology_api "$pooled dbname=ontology sslmode=verify-full" \
      -c 'SELECT current_user, ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()')" &&
    refuses 'SSL required' connect bot_approval "$pooled dbname=runtime sslmode=disable" -c 'SELECT 1' &&
    refuses 'authentication failed' connect runtime "$pooled dbname=runtime sslmode=verify-full" -c 'SELECT 1'
}

password_change_applies_on_deploy() {
  local old new
  old=$(password_of bot_runtime) new=$(openssl rand -hex 16)
  cat "$tmp/secrets/bot-runtime-db/password" >"$tmp/old-password"
  printf '%s' "$new" >"$tmp/secrets/bot-runtime-db/password"
  # deploy.sh처럼 up이 일회성 서비스를 다시 실행함
  up pgbouncer || return 1
  is 1 "$(as bot_runtime 'SELECT 1')" || return 1
  printf '%s' "$old" >"$tmp/secrets/bot-runtime-db/password"
  refuses 'password authentication failed' as bot_runtime 'SELECT 1' || return 1
  printf '%s' "$new" >"$tmp/secrets/bot-runtime-db/password"
}

emergency() { connect_as_emergency "$1" "host=runtime-pg-rw dbname=runtime sslmode=${3:-verify-full} sslrootcert=$ca" -c "$2"; }
connect_as_emergency() {
  local role=$1 dsn=$2
  shift 2
  dc exec -T -e PGPASSWORD="$(cat "$tmp/emergency")" runtime-pg psql -XAtq -v ON_ERROR_STOP=1 -d "user=$role $dsn" "$@"
}
emergency_role() { admin runtime -c "SELECT rolname FROM pg_roles WHERE rolname LIKE 'emergency%'"; }
no_emergency_role() { [ -z "$(emergency_role)" ]; }
has_emergency_role() { [ -n "$(emergency_role)" ]; }
# start_emergency <분> <psql이 끝난 뒤 기다릴 초>
start_emergency() {
  rm -f "$tmp/emergency"
  # 스크립트가 부를 psql 명령. 함수는 넘길 수 없어 파일로 만듦
  cat >"$tmp/superuser-psql" <<SH
#!/bin/sh
docker exec -i -u postgres "$(dc ps -q runtime-pg)" psql "\$@"
rc=\$?
sleep $2
exit \$rc
SH
  chmod 700 "$tmp/superuser-psql"
  sql/roles/emergency.sh issue --database runtime --minutes "$1" --by alice --approved-by bob --out "$tmp/emergency" \
    -- "$tmp/superuser-psql" >"$tmp/emergency.log" 2>&1 &
  emergency_pid=$!
}
# issue_emergency <분>
issue_emergency() {
  start_emergency "$1" 0
  wait_until 20 "비상 역할 발급" grep -q '발급함' "$tmp/emergency.log" || { cat "$tmp/emergency.log"; return 1; }
}

superuser_sql() { admin runtime -c "$1"; }
# 뒤의 비상 접속 시험은 모두 이 함수가 있는 DB에서 돎. 형식은 emergency.sh의 format 호출과 같음
app_plants_functions() { plant_format runtime 'text, name' 'text, timestamptz'; }
# 발급과 회수를 다 거친 뒤에 봄
emergency_never_calls_app_functions() {
  is '2 public, pg_catalog' "$(admin runtime -c "SELECT count(*) || ' ' || current_setting('search_path') FROM pg_proc
    WHERE proname = 'format' AND pronamespace = 'public'::regnamespace")" && planted_format_is_not_called runtime
}

emergency_expires_and_is_recorded() {
  local role session log password want
  issue_emergency 1 || return 1
  password=$(cat "$tmp/emergency")
  role=$(emergency_role)
  is 600 "$(stat -c %a "$tmp/emergency" 2>/dev/null || stat -f %Lp "$tmp/emergency")" || return 1
  emergency "$role" "UPDATE approval_proposals SET run_err = 'fixed by hand'" && emergency "$role" 'CREATE TABLE left_behind ()' &&
    refuses 'permission denied to set parameter' emergency "$role" "SET log_statement = 'none'" &&
    refuses 'permission denied' emergency "$role" "ALTER ROLE $role VALID UNTIL 'infinity'" &&
    # 소유자의 비밀번호를 바꾸면 회수한 뒤에도 소유자로 접속할 수 있음
    refuses 'permission denied to set role "runtime"' emergency "$role" 'SET ROLE runtime' &&
    refuses 'permission denied to alter role' emergency "$role" "ALTER ROLE runtime PASSWORD 'left-behind'" &&
    refuses 'no encryption' emergency "$role" 'SELECT 1' disable || return 1
  emergency "$role" 'SELECT pg_sleep(120)' >"$tmp/session" 2>&1 &
  session=$!
  wait_until 90 "기한이 지난 뒤 회수" no_emergency_role || { cat "$tmp/emergency.log"; return 1; }
  wait "$emergency_pid" || { cat "$tmp/emergency.log"; return 1; }
  emergency_pid=
  if wait "$session"; then echo "세션이 끊기지 않음"; return 1; fi
  grep -qF 'terminating connection due to administrator command' "$tmp/session" || { cat "$tmp/session"; return 1; }
  [ ! -e "$tmp/emergency" ] || { echo "비밀번호 파일이 남음"; return 1; }
  is runtime "$(admin runtime -c "SELECT tableowner FROM pg_tables WHERE tablename = 'left_behind'")" || return 1
  log=$(dc logs --no-log-prefix runtime-pg 2>&1)
  for want in "비상 접속 발급: $role, 요청 alice, 승인 bob, 1분" "비상 접속 회수: $role" \
    "$role@runtime" "statement: UPDATE approval_proposals SET run_err = 'fixed by hand'"; do
    [[ $log == *"$want"* ]] || { echo "로그에 없음: $want"; return 1; }
  done
  [[ $log != *"$password"* ]] || { echo "로그에 비밀번호가 있음"; return 1; }
}
interrupt_revokes() {
  kill -TERM "$emergency_pid"
  wait "$emergency_pid"
  is 130 $? || return 1
  emergency_pid=
  no_emergency_role || { cat "$tmp/emergency.log"; return 1; }
  [ ! -e "$tmp/emergency" ] || { echo "비밀번호 파일이 남음"; return 1; }
}
emergency_is_revoked_on_interrupt() { issue_emergency 30 && interrupt_revokes; }
emergency_is_revoked_while_issuing() {
  # 역할은 커밋됐고 발급 명령은 아직 끝나지 않은 때
  start_emergency 30 3
  wait_until 20 "비상 역할 생성" has_emergency_role && interrupt_revokes
}

passwords_stay_out_of_logs() {
  local file
  dc logs >"$tmp/logs" 2>&1
  grep -qF 'AUDIT: SESSION' "$tmp/logs" || { echo "감사 로그가 없음"; return 1; }
  for file in "$tmp"/secrets/*-db/password "$tmp"/secrets/*-pg-app/password "$tmp/old-password"; do
    ! grep -qF -- "$(cat "$file")" "$tmp/logs" || { echo "로그에 비밀번호가 있음: ${file#"$tmp"/}"; return 1; }
  done
}

make_secrets "$tmp" || exit 2
printf '%s\n' "BOT_SECRETS_DIR=$tmp/secrets" PG_INIT=allow POSTGRES_BACKUP_ENDPOINT_URL=none >"$tmp/test.env"
run roles_match_everywhere database_roles_are_unprivileged chart_rejects_role_attributes migrate_job_verifies_server \
  pgbouncer_verifies_servers emergency_rejects_bad_requests superuser_commands_pin_search_path \
  compose_starts migrate_rejects_unverified_server migrations_apply_grants bot_approval_works \
  bot_approval_cannot_delete_or_ddl other_service_cannot_write other_database_is_closed sync_writes_only_its_columns \
  action_journal_is_append_only action_journal_functions_still_work action_journal_writes_are_audited \
  plaintext_is_refused client_refuses_unverified_server pgbouncer_requires_tls_and_service_role password_change_applies_on_deploy app_plants_functions \
  emergency_expires_and_is_recorded emergency_is_revoked_on_interrupt emergency_is_revoked_while_issuing \
  emergency_never_calls_app_functions passwords_stay_out_of_logs
finish
