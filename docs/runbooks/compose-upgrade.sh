#!/usr/bin/env bash
# Compose 구성의 이미지를 하나씩 올림. 절차와 이유: docs/runbooks/compose-upgrade.md
# 사용법:
#   compose-upgrade.sh service <서비스> <env 파일>...                        마이그레이션 뒤 서비스 하나를 교체
#   compose-upgrade.sh temporal <env 파일>...                                스키마 도구 뒤 Temporal 서버를 교체
#   compose-upgrade.sh rollback <서비스> <env 파일>...                       service나 temporal로 올리기 전 이미지로
#   compose-upgrade.sh postgres <이름> <env 파일>...                         Postgres 마이너. 대기 서버 먼저
#   compose-upgrade.sh major-prepare <이름> <전환 env 파일> <env 파일>...    새 메이저의 컨테이너로 복제 시작
#   compose-upgrade.sh major-switch <이름> <전환 env 파일> <env 파일>...     새 메이저로 전환
#   compose-upgrade.sh major-abort <이름> <전환 env 파일> <env 파일>...      전환하지 않고 그만둠
# <이름>은 runtime, ontology, temporal, langfuse
# UPGRADE_TIMEOUT: 컨테이너가 정상이 되기를 기다리는 초. 기본 600
# UPGRADE_COPY_TIMEOUT: 첫 복사와 전체 백업을 기다리는 초. 기본 14400
# UPGRADE_STATE: 되돌릴 이미지를 적는 폴더. 기본 out/compose-upgrade
# 작은따옴표 안의 $는 컨테이너의 셸이 풂. A && B || die는 둘 중 하나라도 실패하면 die
# shellcheck disable=SC2015,SC2016
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
timeout=${UPGRADE_TIMEOUT:-600}
copy_timeout=${UPGRADE_COPY_TIMEOUT:-14400}
state=${UPGRADE_STATE:-$root/out/compose-upgrade}
# 「기본 백업 나이」 경보와 같은 값(26시간)
max_backup_age=93600
old_socket=/var/run/old-postgresql

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

die() {
  echo "$*" >&2
  exit 1
}

usage() {
  sed -n '3,10s/^# \{0,1\}//p' "$0" >&2
  exit 2
}

# until_ok <초> <명령>...
until_ok() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 1
  done
}

dc() { docker compose "${env_args[@]}" "${files[@]}" "$@"; }

# load <env 파일>...: deploy.sh와 같은 파일 묶음으로 구성을 읽음
load() {
  local file environment
  [ $# -gt 0 ] || usage
  env_args=()
  for file in "$@"; do env_args+=(--env-file "$file"); done
  files=(-f "$root/compose/compose.yaml")
  environment=$(dc config --environment)
  case $'\n'$environment in
    *$'\n'PG_PEER_ADDRESS=[!$'\n']*) files+=(-f "$root/compose/postgres/pair.yaml") ;;
  esac
  dc config --format json >"$tmp/config.json"
  project=$(setting .name)
}

setting() { yq -p=json -oy "$1" "$tmp/config.json"; }
has_service() { [ "$(name=$1 setting '.services | has(strenv(name))')" = true ]; }
wanted() { name=$1 setting '.services[strenv(name)].image'; }

container() {
  docker ps -q --filter "label=com.docker.compose.project=$project" \
    --filter "label=com.docker.compose.service=$1" --filter label=com.docker.compose.oneoff=False
}
inspect() {
  local id
  id=$(container "$1") && [ -n "$id" ] || die "중단: $1 컨테이너가 떠 있지 않음"
  docker inspect -f "$2" "$id"
}
running() { inspect "$1" '{{.Config.Image}}'; }

# version <이미지>: 태그 앞의 숫자 버전
version() {
  local tag=${1%@*}
  tag=${tag##*:}
  [[ $tag =~ ^[0-9]+\.[0-9]+(\.[0-9]+)? ]] || die "태그에서 버전을 알 수 없는 이미지: $1"
  echo "${BASH_REMATCH[0]}"
}

# dc_image <서비스> <이미지> <docker compose 인자>...: 저장소의 구성에서 이미지만 바꿔 실행
dc_image() {
  service=$1 image=$2 yq -n -o=json '.services[strenv(service)].image = strenv(image)' >"$tmp/image.json"
  shift 2
  dc -f "$tmp/image.json" "$@"
}

# require_image_only <서비스> <지금 이미지>: 이미지만 되돌리면 지금 컨테이너와 같아지는지. 설정도 바뀌었으면 되돌릴 수 없음
require_image_only() {
  local want got
  inspect "$1" '{{.State.Status}} {{.State.Health.Status}}' >"$tmp/health"
  [ "$(cat "$tmp/health")" = 'running healthy' ] || die "중단: $1이 정상이 아님($(cat "$tmp/health")). 되돌릴 기준이 없음"
  want=$(dc_image "$1" "$2" config --hash "$1")
  got=$(inspect "$1" '{{index .Config.Labels "com.docker.compose.config-hash"}}')
  [ "${want##* }" = "$got" ] ||
    die "중단: $1은 이미지 말고 다른 설정도 지금 컨테이너와 다름. 이미지를 올리기 전 커밋에서 compose/deploy.sh로 설정을 먼저 맞춤"
}

# swap <서비스> <지금 이미지> <확인 명령>...: 새 이미지로 다시 만들고, 정상이 되지 않으면 전 이미지로 되돌린 뒤 실패로 끝남
swap() {
  local service=$1 from=$2 start=$SECONDS
  shift 2
  if dc up -d --no-deps --wait --wait-timeout "$timeout" "$service" && "$@"; then
    echo "$service: $((SECONDS - start))초 만에 교체"
    return
  fi
  dc logs --no-log-prefix --tail 40 "$service" >&2 || true
  dc_image "$service" "$from" up -d --no-deps --wait --wait-timeout "$timeout" "$service" ||
    die "$service: 새 이미지가 정상이 아니고 전 이미지로도 돌아오지 못함. 전 이미지: $from"
  die "$service: 새 이미지가 정상이 아니어서 전 이미지로 되돌림: $from"
}

# last_backups <이름>: 저장소마다 번호와, 지금 DB의 마지막 백업이 끝난 시각. 없으면 0
last_backups() {
  docker exec -u postgres "$(container "$1-pg-backup")" /opt/pgbackrest/pgbackrest \
    --config=/run/bot-postgres/pgbackrest.conf --stanza="$1" --log-level-console=off --output=json info |
    yq -p=json -oy '.[0] as $s | $s.repo[].key as $k |
      ([$s.db[] | select(."repo-key" == $k) | .id] | max) as $db |
      ([$s.backup[] | select(.database."repo-key" == $k and .database.id == $db and .error != true) |
        .timestamp.stop] | max) as $stop | "" + $k + " " + ($stop // 0)'
}

# check_backup <이름> [대기 여부]: 모든 저장소에 26시간 안의 백업이 있고 WAL이 도착하는지. 대기의 저장소 1은 승격 전까지 비어 있음
check_backup() {
  local repo stop age seen=0
  [ -n "$(container "$1-pg-backup")" ] || die "중단: $1-pg-backup이 떠 있지 않아 백업을 확인할 수 없음"
  last_backups "$1" >"$tmp/backups" || die "중단: $1-pg의 백업 목록을 읽지 못함"
  while read -r repo stop; do
    [ "${2:-f}" = f ] || [ "$repo" != 1 ] || continue
    seen=$((seen + 1))
    [ "$stop" -gt 0 ] || die "중단: $1-pg의 백업이 저장소 $repo에 없음. 먼저 pg-ops backup full"
    age=$(($(date +%s) - stop))
    [ "$age" -le "$max_backup_age" ] ||
      die "중단: 저장소 $repo의 $1-pg 백업이 ${age}초 전. 26시간 안이어야 함. 먼저 pg-ops backup diff"
    echo "백업 확인: $1-pg 저장소 $repo, ${age}초 전"
  done <"$tmp/backups"
  [ "$seen" -gt 0 ] || die "중단: $1-pg의 백업을 확인할 저장소가 없음"
  [ "${2:-f}" = t ] || docker exec "$(container "$1-pg-backup")" pg-ops check >"$tmp/check" 2>&1 ||
    { cat "$tmp/check" >&2; die "중단: $1-pg의 WAL이 백업 저장소에 도착하지 않음"; }
}

record() { echo "$state/$project.$1"; }
# 마이그레이션이 또 적용되면 그 전 기록의 이미지로는 돌아갈 수 없음
forget() { rm -f "$(record "$1")"; }
remember() {
  mkdir -p "$state"
  printf '%s\n%s\n' "$2" "$3" >"$(record "$1")"
}

# ---------------------------------------------------------------- 봇 서비스

upgrade_service() {
  local service=$1 from to host
  has_service "$service" || die "구성에 없는 서비스: $service"
  [ "$(name=$service setting '.services[strenv(name)].restart')" != no ] || die "일회성 서비스는 교체하지 않음: $service"
  [ "$service" != temporal ] && [ "$(name=$service setting '[.services[strenv(name)].volumes[] | select(.read_only != true)] | length')" = 0 ] ||
    die "$service는 데이터를 가진 구성요소라 이 명령으로 올리지 않음"
  from=$(running "$service")
  to=$(wanted "$service")
  [ "$from" != "$to" ] || { echo "$service: 이미 $to"; return; }
  require_image_only "$service" "$from"
  dc pull --quiet --policy missing "$service"
  if has_service "migrate-$service"; then
    [ "$(wanted "migrate-$service")" = "$to" ] || die "중단: migrate-$service와 $service의 이미지가 다름"
    host=$(name=migrate-$service setting '.services[strenv(name)].environment.PGHOST')
    check_backup "${host%-pg-rw}"
    dc pull --quiet --policy missing migrate-install
    forget "$service"
    # 의존 서비스까지 부르면 같은 커밋의 Postgres 이미지도 함께 바뀜
    dc run --rm -T --no-deps migrate-install &&
      dc run --rm -T --no-deps "migrate-$service" || die "$service: 마이그레이션이 실패함. 서비스는 전 이미지로 계속 돎"
  fi
  swap "$service" "$from" true
  remember "$service" "$from" "$to"
}

rollback() {
  local service=$1 from to file
  file=$(record "$service")
  [ -s "$file" ] || die "중단: $service의 전 이미지 기록이 없음. 한 버전 전까지만 되돌릴 수 있음"
  { read -r from && read -r to; } <"$file"
  [ "$(running "$service")" = "$to" ] || die "중단: 지금 $service는 기록한 이미지가 아님. 기록: $to"
  # 되돌린 뒤 다시 되돌리면 두 버전 전임
  forget "$service"
  dc_image "$service" "$from" up -d --no-deps --wait --wait-timeout "$timeout" "$service" ||
    die "$service: 전 이미지가 정상이 되지 않음: $from"
  echo "$service: $from 으로 되돌림. 이미지 변경 PR도 되돌림"
}

# ---------------------------------------------------------------- Temporal

temporal_serves() { dc run --rm -T --no-deps temporal-namespaces >/dev/null; }

upgrade_temporal() {
  local from to old new tools
  from=$(running temporal)
  to=$(wanted temporal)
  [ "$from" != "$to" ] || { echo "temporal: 이미 $to"; return; }
  old=$(version "$from")
  new=$(version "$to")
  tools=$(version "$(wanted temporal-schema)")
  [ "$tools" = "$new" ] && [ "$(wanted temporal-namespaces)" = "$(wanted temporal-schema)" ] ||
    die "중단: 스키마 도구($tools)와 서버($new)의 버전이 다름"
  awk -v old="$old" -v new="$new" 'BEGIN {
    split(old, a, "."); split(new, b, ".")
    exit !(a[1] == b[1] && (b[2] == a[2] + 1 || (b[2] == a[2] && b[3] >= a[3])))
  }' || die "중단: Temporal은 마이너를 하나씩만 올림: $old -> $new"
  require_image_only temporal "$from"
  check_backup temporal
  dc pull --quiet --policy missing temporal temporal-schema
  forget temporal
  dc run --rm -T --no-deps temporal-schema || die "temporal: 스키마 변경이 실패함. 서버는 전 이미지로 계속 돎"
  swap temporal "$from" temporal_serves
  remember temporal "$from" "$to"
}

# ---------------------------------------------------------------- Postgres

# 앱 역할은 자기 DB의 public에 format 같은 이름의 함수를 만들고 DB의 search_path도 바꿀 수 있음
# superuser가 그 함수를 부르지 않게 pg_catalog만 찾음. 접속 옵션이라 DB의 설정보다 우선함
pg_options='-c search_path=pg_catalog'

# as_superuser <서비스> <명령>...: 컨테이너에서 postgres로 실행. superuser의 psql은 모두 이 함수로 엶
as_superuser() {
  local id
  id=$(container "$1") && [ -n "$id" ] || return 1
  shift
  docker exec -i -u postgres -e PGOPTIONS="$pg_options" "$id" "$@"
}

# sql <서비스> <DB> [psql 인자]...: 표준 입력의 SQL을 superuser로 실행
sql() {
  local on=$1 db=$2
  shift 2
  as_superuser "$on" psql -qXAt -v ON_ERROR_STOP=1 -d "$db" "$@"
}
# load_databases <서비스>: 앱이 쓰는 DB의 이름을 dbs에. 비어 있으면 뒤의 반복이 아무것도 하지 않고 성공함
load_databases() {
  dbs=$(sql "$1" postgres <<<"SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate AND datname <> 'postgres' ORDER BY 1") &&
    [ -n "$dbs" ] || die "중단: $1의 DB 목록을 읽지 못함"
}

# peer <이름> <SQL>: 상대 서버의 같은 클러스터에서 앱 역할로 실행
peer() {
  docker exec "$(container "$1-pg")" sh -c '
    . /usr/local/lib/bot-postgres.sh
    PGPASSWORD=$(secret pg-app-password) PGCONNECT_TIMEOUT=10 psql -qXAt -v ON_ERROR_STOP=1 -c "$1" \
      -d "host=$PG_ROLE-pg-r port=$(peer_port) dbname=${PG_DATABASES%% *} user=$PG_ROLE sslmode=verify-full sslrootcert=$run/ca.crt"
    ' - "$2"
}

server_version="SELECT split_part(current_setting('server_version'), ' ', 1)"

receives_wal() { [ "$(sql "$1" postgres <<<"SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'")" = 1 ]; }

# pg_works <이름> <버전> <대기 여부>: 새 버전으로 떠서 주 서버는 동기 대기까지 커밋하고 대기는 WAL을 받는지
pg_works() {
  local got
  got=$(sql "$1-pg" postgres <<<"$server_version") || return 1
  [ "$got" = "$2" ] || { echo "$1-pg의 버전이 $got임. 이미지는 $2" >&2; return 1; }
  if [ "$3" = t ]; then
    until_ok 60 receives_wal "$1-pg" || { echo "$1-pg가 주 서버에서 WAL을 받지 못함" >&2; return 1; }
  else
    as_superuser "$1-pg" timeout 60 psql -qXAt -v ON_ERROR_STOP=1 -d postgres \
      <<<'UPDATE ops.heartbeat SET at = clock_timestamp()' || { echo "$1-pg에 쓰지 못함" >&2; return 1; }
  fi
}

backup_answers() { docker exec "$(container "$1-pg-backup")" pg-ops status >/dev/null 2>&1; }

upgrade_postgres() {
  local name=$1 service=$1-pg from to new standby got db
  from=$(running "$service")
  to=$(wanted "$service")
  new=$(version "$to")
  if [ "$from" = "$to" ]; then
    echo "$service: 이미 $to"
  else
    [ "${new%%.*}" = "$(version "$from" | cut -d. -f1)" ] ||
      die "중단: 메이저는 major-prepare와 major-switch로 올림: $(version "$from") -> $new"
    require_image_only "$service" "$from"
  fi
  standby=$(sql "$service" postgres <<<'SELECT pg_is_in_recovery()')
  if [ "$from" != "$to" ]; then
    if [ "${#files[@]}" -gt 2 ]; then
      if [ "$standby" = t ]; then
        got=$(peer "$name" 'SHOW synchronous_standby_names') || die "중단: 주 서버의 동기 설정을 확인하지 못함"
        [ -z "$got" ] || die "중단: 대기를 멈추면 쓰기가 멈춤. 주 서버에서 먼저 pg-ops sync-off"
      else
        got=$(peer "$name" "$server_version") || die "중단: 대기 서버의 버전을 확인하지 못함"
        [ "$got" = "$new" ] || die "중단: 대기 서버를 먼저 올림. 대기 $got, 올릴 버전 $new"
      fi
    fi
    check_backup "$name" "$standby"
    dc pull --quiet --policy missing "$service"
    swap "$service" "$from" pg_works "$name" "$new" "$standby"
  fi
  # 같은 이미지를 쓰는 백업 컨테이너. 동기를 끈 동안에는 경보 때문에 unhealthy라 --wait를 쓰지 않음
  dc up -d --no-deps "$service-backup"
  until_ok 60 backup_answers "$name" || die "$service-backup이 응답하지 않음"
  [ "$standby" = f ] || return 0
  # 이미지에 든 확장이 더 새로우면 갱신. 대기에는 복제됨
  load_databases "$service"
  for db in $dbs; do
    sql "$service" "$db" <<'SQL'
SELECT format('ALTER EXTENSION %I UPDATE', extname)
FROM pg_extension JOIN pg_available_extensions ON name = extname WHERE extversion <> default_version \gexec
SQL
  done
}

# ---------------------------------------------------------------- Postgres 메이저. 새 컨테이너로 논리 복제한 뒤 전환

# major_load <이름> <전환 env 파일> <env 파일>...: 지금 구성은 dc, 새 데이터 경로를 쓰는 구성은 dc_new
major_load() {
  name=$1 service=$1-pg next=$1-pg-next
  local major_env=$2
  shift 2
  load "$@"
  new_args=("${env_args[@]}" --env-file "$major_env")
  dc_new config --format json >"$tmp/new.json"
  from=$(running "$service")
  to=$(wanted "$service")
  load_databases "$service"
  # 네트워크 없이 옛 서버의 소켓으로만 복제를 받음. WAL은 보관하지 않음
  service=$service next=$next socket=$old_socket yq -p=json -o=json '
    .services[strenv(service)] | del(.depends_on, .networks) | .network_mode = "none" |
    .environment.PG_INIT = "allow" | .command += ["-carchive_mode=off"] |
    .tmpfs += ["/var/run/postgresql", "/var/lib/pgbackrest"] |
    .volumes = ([.volumes[] | select(.target != "/var/run/postgresql" and .target != "/var/lib/pgbackrest")] +
      [{"type": "volume", "source": strenv(service) + "-socket", "target": strenv(socket), "read_only": true}]) |
    {"services": {strenv(next): .}}' "$tmp/new.json" >"$tmp/next.json"
}
dc_new() { docker compose "${new_args[@]}" "${files[@]}" "$@"; }
dc_next() { dc_new -f "$tmp/next.json" "$@"; }
source_of() { target=$2 service=$service yq -p=json -oy '.services[strenv(service)].volumes[] | select(.target == strenv(target)) | .source' "$1"; }

# in_next <명령>...: 새 컨테이너에서 postgres로 실행. pg_dump 같은 도구는 새 버전의 것을 씀
in_next() { pg_options="$pg_options -c pgaudit.log=none" as_superuser "$next" bash -euo pipefail -c "$@"; }

# 옛 서버의 스키마. 준비한 뒤 바뀌었는지 보는 데 씀
schema() {
  local db
  for db in $dbs; do
    as_superuser "$service" pg_dump --schema-only --create --no-publications -d "$db" >"$tmp/dump" || return 1
    grep -Ev '^(--|\\(un)?restrict )' "$tmp/dump"
  done
}

not_replicable() {
  local db
  for db in $dbs; do
    sql "$service" "$db" <<'SQL' || return 1
SELECT current_database() || ': ' || problem FROM (
  SELECT '기본 키가 없는 표 ' || c.oid::regclass FROM pg_class c JOIN pg_namespace n ON n.oid = relnamespace
  WHERE relkind = 'r' AND relpersistence = 'p' AND nspname NOT IN ('pg_catalog', 'information_schema') AND relreplident <> 'f'
    AND NOT EXISTS (SELECT FROM pg_index WHERE indrelid = c.oid AND (indisprimary AND relreplident = 'd' OR indisreplident))
  UNION ALL SELECT 'UNLOGGED 표 ' || oid::regclass FROM pg_class WHERE relkind = 'r' AND relpersistence = 'u'
  UNION ALL SELECT '큰 객체 ' || count(*) || '개' FROM pg_largeobject_metadata HAVING count(*) > 0
) AS problems (problem);
SQL
  done
}

copied() {
  local db left
  for db in $dbs; do
    left=$(sql "$next" "$db" <<<"SELECT (SELECT count(*) FROM pg_subscription_rel WHERE srsubstate <> 'r') +
      (SELECT count(*) FROM pg_subscription s WHERE subdbid = (SELECT oid FROM pg_database WHERE datname = current_database())) - 1") || return 1
    [ "$left" = 0 ] || return 1
  done
}

major_prepare() {
  local problems db old new target
  old=$(version "$from")
  new=$(version "$to")
  [ "${new%%.*}" -gt "${old%%.*}" ] || die "중단: 메이저를 올리는 변경이 아님: $old -> $new"
  [ -z "$(container "$next")" ] || die "중단: $next가 이미 떠 있음. 이어서 major-switch, 그만두려면 major-abort"
  for target in data wal; do
    [ "$(source_of "$tmp/config.json" "/var/lib/postgresql/$target")" != "$(source_of "$tmp/new.json" "/var/lib/postgresql/$target")" ] ||
      die "중단: 전환 env 파일의 $target 경로가 지금과 같음"
  done
  require_image_only "$service" "$from"
  [ "$(sql "$service" postgres <<<'SELECT pg_is_in_recovery()')" = f ] || die "중단: 대기 서버임. 주 서버에서 올린 뒤 새로 복제함"
  problems=$(not_replicable) || die "중단: 복제할 수 있는지 확인하지 못함"
  [ -z "$problems" ] || die "중단: 논리 복제로 옮길 수 없음"$'\n'"$problems"
  check_backup "$name"
  dc_next pull --quiet --policy missing "$next"
  dc_next run --rm -T --no-deps --entrypoint sh "$next" -c \
    '[ -z "$(ls -A /var/lib/postgresql/data /var/lib/postgresql/wal | grep -v :)" ]' || die "중단: 새 데이터 경로가 비어 있지 않음"

  if [ "$(sql "$service" postgres <<<'SHOW wal_level')" != logical ]; then
    echo "$service: wal_level을 logical로 바꾸려고 재시작"
    sql "$service" postgres <<<"ALTER SYSTEM SET wal_level = 'logical'"
    docker restart "$(container "$service")" >/dev/null
    until_ok "$timeout" is_healthy "$service" || die "$service가 재시작한 뒤 정상이 되지 않음"
  fi
  dc_next up -d --no-deps --wait --wait-timeout "$timeout" "$next"

  # 엔트리포인트가 만든 역할은 속성과 비밀번호만 맞춤
  in_next 'pg_dumpall -h "$1" --roles-only | sed -E "/^CREATE ROLE (postgres|standby|$2);\$/d" |
    psql -qX -v ON_ERROR_STOP=1 -d postgres' - "$old_socket" "$name" >/dev/null
  mkdir -p "$state"
  schema >"$(record "$service").schema"
  for db in $dbs; do
    in_next 'pg_dump -h "$1" --schema-only --create --clean --if-exists --no-publications --no-subscriptions -d "$2" |
      psql -qX -v ON_ERROR_STOP=1 -d postgres' - "$old_socket" "$db" >/dev/null
    sql "$service" "$db" <<<'CREATE PUBLICATION upgrade FOR ALL TABLES'
    sql "$next" "$db" -v socket="$old_socket" <<'SQL'
SELECT format('CREATE SUBSCRIPTION %I CONNECTION %L PUBLICATION upgrade', 'upgrade_' || current_database(),
  format('host=%s user=postgres dbname=%s', :'socket', current_database())) \gexec
SQL
  done
  until_ok "$copy_timeout" copied || die "${copy_timeout}초 안에 첫 복사가 끝나지 않음. 로그: docker logs $(container "$next")"
  echo "$next: 첫 복사가 끝나고 변경을 이어서 받는 중. 다음: major-switch"
}

is_healthy() { [ "$(inspect "$1" '{{.State.Status}} {{.State.Health.Status}}')" = 'running healthy' ]; }

# 앱 역할의 접속을 옛 서버에서 막음. superuser로 도는 복제와 감시에는 적용되지 않음
fence() {
  local db
  for db in $dbs; do
    printf 'ALTER DATABASE "%s" CONNECTION LIMIT 0;\n' "$db" | sql "$service" postgres || return 1
  done
  until_ok 30 no_clients
}
no_clients() {
  [ "$(sql "$service" postgres <<'SQL'
SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity JOIN pg_roles ON rolname = usename
WHERE backend_type = 'client backend' AND NOT rolsuper;
SQL
  )" = 0 ]
}
unfence() {
  local db
  for db in $dbs; do
    printf 'ALTER DATABASE "%s" CONNECTION LIMIT -1;\n' "$db" | sql "$service" postgres || return 1
  done
}

caught_up() {
  [ "$(sql "$service" postgres <<<"SELECT count(*) = 0 FROM pg_replication_slots
    WHERE slot_name LIKE 'upgrade\\_%' AND (confirmed_flush_lsn < '$1' OR NOT active)")" = t ]
}

# rows <서비스>: DB의 표마다 행 수, 시퀀스마다 값
rows() {
  local db
  for db in $dbs; do
    sql "$1" "$db" <<'SQL' || return 1
SELECT format('SELECT current_database(), %L, count(*) FROM %I.%I', nspname || '.' || relname, nspname, relname)
FROM pg_class c JOIN pg_namespace n ON n.oid = relnamespace
WHERE relkind IN ('r', 'm') AND relispopulated AND nspname NOT IN ('pg_catalog', 'information_schema') AND relpersistence <> 't'
ORDER BY nspname, relname \gexec
SELECT current_database(), schemaname || '.' || sequencename, last_value FROM pg_sequences ORDER BY 1, 2;
SQL
  done
}

# 막은 뒤의 남은 변경, 시퀀스, 구체화 뷰를 옮기고 대조한 다음 복제를 지움. 하나라도 실패하면 전환하지 않음
drain() {
  local lsn db
  fence || { echo "앱 접속을 끊지 못함" >&2; return 1; }
  lsn=$(sql "$service" postgres <<<'SELECT pg_current_wal_lsn()') || return 1
  until_ok "$timeout" caught_up "$lsn" || { echo "남은 변경이 적용되지 않음" >&2; return 1; }
  for db in $dbs; do
    sql "$service" "$db" >"$tmp/finish.sql" <<'SQL' || return 1
SELECT format('SELECT setval(%L, %s);', format('%I.%I', schemaname, sequencename), last_value)
FROM pg_sequences WHERE last_value IS NOT NULL;
SELECT format('REFRESH MATERIALIZED VIEW %s;', format('%I.%I', nspname, relname))
FROM pg_class c JOIN pg_namespace n ON n.oid = relnamespace WHERE relkind = 'm' AND relispopulated ORDER BY c.oid;
SQL
    sql "$next" "$db" <"$tmp/finish.sql" >/dev/null || return 1
  done
  rows "$service" >"$tmp/rows.old" && rows "$next" >"$tmp/rows.new" || return 1
  [ -s "$tmp/rows.old" ] && diff "$tmp/rows.old" "$tmp/rows.new" >&2 || { echo "두 서버의 행 수나 시퀀스가 다름" >&2; return 1; }
  # 구독을 발행보다 먼저 지워야 옛 서버의 슬롯도 지워짐
  for db in $dbs; do
    printf 'SET client_min_messages = warning;\nDROP SUBSCRIPTION "upgrade_%s";\n' "$db" | sql "$next" "$db" || return 1
  done
  stop_publishing
}

stop_publishing() {
  local db
  sql "$service" postgres <<'SQL' >/dev/null || return 1
SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_type = 'logical';
ALTER SYSTEM RESET wal_level;
SQL
  for db in $dbs; do
    sql "$service" "$db" <<<'SET client_min_messages = error; DROP PUBLICATION IF EXISTS upgrade' || return 1
  done
}

major_switch() {
  local new start
  new=$(version "$to")
  if [ "$from" = "$to" ]; then
    # 전환한 뒤 백업 단계에서 멈췄을 때
    [ -z "$(container "$next")" ] || die "중단: $service와 $next가 함께 새 이미지로 떠 있음"
  else
    [ -n "$(container "$next")" ] || die "중단: $next가 없음. 먼저 major-prepare"
    [ "$(running "$next")" = "$to" ] || die "중단: $next의 이미지가 저장소와 다름"
    require_image_only "$service" "$from"
    copied || die "중단: 첫 복사가 끝나지 않음"
    schema >"$tmp/schema" || die "중단: 스키마를 읽지 못함"
    cmp -s "$tmp/schema" "$(record "$service").schema" ||
      die "중단: 준비한 뒤 스키마가 바뀜. major-abort 뒤 새 경로를 비우고 major-prepare부터 다시"
    check_backup "$name"
    # 통계는 복제되지 않음
    in_next 'vacuumdb --all --analyze-only --quiet'

    start=$SECONDS
    if ! drain; then
      unfence || die "$service: 전환하지 못했고 접속 제한도 풀지 못함. ALTER DATABASE ... CONNECTION LIMIT -1을 직접 실행"
      die "$service: 전환하지 않음. 옛 서버로 계속 돎. major-abort로 정리"
    fi
    # 두 컨테이너가 같은 데이터 폴더를 열지 않게 먼저 내림
    dc_next rm -sf "$next" >/dev/null
    dc rm -sf "$service-backup" >/dev/null
    if ! dc_new up -d --no-deps --wait --wait-timeout "$timeout" "$service" || ! pg_works "$name" "$new" f; then
      dc_new logs --no-log-prefix --tail 40 "$service" >&2 || true
      dc_image "$service" "$from" up -d --no-deps --wait --wait-timeout "$timeout" "$service" && unfence ||
        die "$service: 새 버전이 정상이 아니고 옛 서버로도 돌아오지 못함. 옛 이미지: $from"
      dc_image "$service-backup" "$from" up -d --no-deps "$service-backup"
      die "$service: 새 버전이 정상이 아니어서 옛 서버로 되돌림. 새 경로를 비우고 major-prepare부터 다시"
    fi
    rm -f "$(record "$service").schema"
    echo "$service: 쓰기 중단 $((SECONDS - start))초, $(version "$from") -> $new"
  fi

  # 새 서버는 시스템 식별자가 달라 백업 저장소에 새 DB로 등록해야 WAL과 백업을 받음
  docker exec -u postgres "$(container "$service")" /opt/pgbackrest/pgbackrest \
    --config=/run/bot-postgres/pgbackrest.conf --stanza="$name" stanza-upgrade ||
    die "$service는 새 버전으로 돎. 백업 저장소에 등록하지 못했으니 원인을 고치고 major-switch를 다시 실행"
  dc_new up -d --no-deps "$service-backup"
  until_ok "$copy_timeout" first_round_done || die "$service는 새 버전으로 돎. 백업 컨테이너의 첫 점검이 끝나지 않음"
  docker exec "$(container "$service-backup")" pg-ops backup full ||
    die "$service는 새 버전으로 돎. 전체 백업이 실패했으니 원인을 고치고 major-switch를 다시 실행"
  echo "$service: 전체 백업 완료. 전환 env 파일의 경로를 env/company.private.env로 옮김"
}

# 백업 컨테이너가 시작하며 하는 점검과 겹치면 저장소 잠금 때문에 백업이 실패함
first_round_done() {
  docker exec "$(container "$service-backup")" bash -c '. /usr/local/lib/bot-postgres.sh
    for repo in $(repos); do [ -e "$run/state/last.$repo" ] || exit 1; done' 2>/dev/null
}

major_abort() {
  [ "$from" != "$to" ] || die "중단: 이미 새 버전으로 전환함"
  dc_next rm -sf "$next"
  until_ok 60 stop_publishing && unfence || die "$service의 복제 설정을 지우지 못함"
  rm -f "$(record "$service").schema"
  echo "$service: 준비를 취소함. 새 데이터 경로는 직접 비움. wal_level은 다음 재시작 때 돌아감"
}

# ----------------------------------------------------------------

command=${1:-}
[ $# -eq 0 ] || shift
case $command in
  temporal)
    load "$@"
    upgrade_temporal
    ;;
  service | rollback)
    [ $# -ge 2 ] || usage
    target=$1
    shift
    load "$@"
    if [ "$command" = service ]; then upgrade_service "$target"; else rollback "$target"; fi
    ;;
  postgres | major-prepare | major-switch | major-abort)
    case ${1:-} in runtime | ontology | temporal | langfuse) ;; *) usage ;; esac
    if [ "$command" = postgres ]; then
      target=$1
      shift
      load "$@"
      upgrade_postgres "$target"
    else
      [ $# -ge 3 ] || usage
      major_load "$@"
      "${command/-/_}"
    fi
    ;;
  *) usage ;;
esac
