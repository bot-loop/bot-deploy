#!/usr/bin/env bash
# docs/runbooks/compose-upgrade.sh를 실제 컨테이너로 리허설. 서비스, Temporal, Postgres 마이너·메이저와 되돌리기
# 서버 1대 구성은 Compose 프로젝트 c, 서버 2대 구성은 a(주)와 b(대기). 두 서버를 잇는 방법은 tests/compose-pg.sh와 같음
# docker, go, yq, openssl이 필요함. 만든 컨테이너·네트워크·볼륨·이미지는 끝날 때 지움. 앞 단계의 결과를 뒤에서 쓰므로 실패하면 멈춤
# 단계 함수는 마지막 반복문에서 이름으로 부름. A && B || fail은 둘 중 하나라도 실패하면 fail
# 작은따옴표 안의 $는 컨테이너의 셸이 풂
# shellcheck disable=SC2015,SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh
need docker go yq openssl
docker compose version >/dev/null 2>&1 || { echo "docker compose 없음" >&2; exit 2; }

image() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }

# 올리기 전의 이미지. Temporal은 versions.yaml의 바로 앞 마이너여야 하므로 마이너를 올리는 PR에서 함께 바꿈
pg_repository=ghcr.io/cloudnative-pg/postgresql
pg_first=$pg_repository:17.11-202611090810-standard-trixie@sha256:b310491521ece4ec0f5a44008ac607352e96bff20883833d0acd833d80d26c5b
pg_minor=$pg_repository:17.12-202612210809-standard-trixie@sha256:dc2d793bc3dcadc6b956ebe666f0f16e56e8112feda6d3940b9f7d6f37cd7e8b
pg_major=$(image postgresql)
server_first=docker.io/temporalio/server:1.32.4@sha256:2626fe0b9d50c6db7337f079442c9ac2ea2b141306d16ba4ed1645e73b8e2139
tools_first=docker.io/temporalio/admin-tools:1.32.4@sha256:23566c9013ff7d89f9e6cb30c92361e2f34110ebb52d0236a56b75fe8bd4fc08
server_next=$(yq '.services.temporal.image' compose/data.yaml)
tools_next=$(yq '.services.temporal-schema.image' compose/data.yaml)
busybox=$(yq '.services.secrets-owner.image' compose/services.yaml)

id=upgrade$$
tag=$id
# 맥의 VM은 홈 폴더만 공유하므로 저장소 안(git 밖)에 둠
work=$PWD/out/$id
tmp=$work
site=$work/site
mkdir -p "$work"

cleanup() {
  local p
  docker rm -fv "$id-s3" "$id-writer" >/dev/null 2>&1
  for p in a b c; do
    docker ps -aq --filter "label=com.docker.compose.project=$id-$p" | xargs docker rm -fv >/dev/null 2>&1
    docker network ls -q --filter "label=com.docker.compose.project=$id-$p" | xargs docker network rm >/dev/null 2>&1
    docker volume ls -q --filter "label=com.docker.compose.project=$id-$p" | xargs docker volume rm >/dev/null 2>&1
  done
  docker network rm "$id-wire" "$id-addr-a" "$id-addr-b" >/dev/null 2>&1
  # 내용이 같으면 다른 실행의 이미지와 ID가 같으므로 이름으로 지움
  docker images --format '{{.Repository}}:{{.Tag}}' --filter "reference=test.invalid/*:*$id*" | xargs docker rmi -f >/dev/null 2>&1
  # 리눅스에서는 컨테이너의 root가 만든 파일이 남음
  docker run --rm --network none -v "$work:/work" "$busybox" sh -c 'rm -rf /work/*' >/dev/null 2>&1
  rm -rf "${work:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
  echo "$*"
  return 1
}
is() { [ "$1" = "$2" ] || fail "기대값 $1, 실제 값 $2"; }

# until_ok <초> <명령>...
until_ok() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 1
  done
}

# 환경을 비워 셸 변수를 막음
clean=(env -i "PATH=$PATH" "HOME=$HOME")
[ -z "${DOCKER_HOST:-}" ] || clean+=("DOCKER_HOST=$DOCKER_HOST")

# dc <a|b|c> <docker compose 인자>...
dc() {
  local p=$1 files=(-f "$site/compose/compose.yaml")
  shift
  [ "$p" = c ] || files+=(-f "$site/compose/postgres/pair.yaml")
  "${clean[@]}" docker compose -p "$id-$p" --env-file "$site/env/local.env" --env-file "$work/common.env" \
    --env-file "$work/$p.env" "${files[@]}" "$@"
}

# upgrade <a|b|c> <명령> [인자]...: 사람이 서버에서 실행하는 것과 같게 부름
upgrade() {
  local p=$1
  shift
  "${clean[@]}" "PATH=${stub:+$stub:}$PATH" "COMPOSE_PROJECT_NAME=$id-$p" "UPGRADE_STATE=$work/state" UPGRADE_TIMEOUT="${wait:-120}" \
    UPGRADE_COPY_TIMEOUT=300 "$site/docs/runbooks/compose-upgrade.sh" "$@" "$site/env/local.env" "$work/common.env" "$work/$p.env"
}

# refused <있어야 하는 문구> <명령>...: 1로 끝나야 함
refused() {
  local want=$1 rc
  shift
  "$@" >"$work/refused" 2>&1
  rc=$?
  cat "$work/refused"
  is 1 "$rc" && grep -qF -- "$want" "$work/refused" || fail "문구가 없음: $want"
}

ps_id() { docker ps -q --filter "label=com.docker.compose.project=$id-$1" --filter "label=com.docker.compose.service=$2" --filter label=com.docker.compose.oneoff=False; }
identity() { docker inspect -f '{{.Id}} {{.State.StartedAt}}' "$(ps_id "$1" "$2")"; }
# runs <a|b|c> <서비스> <이미지>
runs() { is "$3 healthy" "$(docker inspect -f '{{.Config.Image}} {{.State.Health.Status}}' "$(ps_id "$1" "$2")")"; }
# untouched <문구> <서비스> <명령>...: 거부하고, 서비스 컨테이너를 건드리지 않음
untouched() {
  local want=$1 service=$2 before
  shift 2
  before=$(identity c "$service") || return 1
  refused "$want" "$@" && is "$before" "$(identity c "$service")"
}

# pg <a|b|c> <서비스> <SQL> [DB]
pg() { docker exec -u postgres "$(ps_id "$1" "$2")" psql -qXAt -v ON_ERROR_STOP=1 -d "${4:-runtime}" -c "$3"; }
pg_is() { [ "$(pg "$1" "$2" "$3" 2>/dev/null)" = "$4" ]; }
# tests/fixtures/migrate/lib.sh의 writes와 has_source_column이 씀
sql() { pg c runtime-pg "$1"; }
pg_version="SELECT split_part(current_setting('server_version'), ' ', 1)"

# replace_image <파일> <전> <후>
replace_image() { FROM=$2 TO=$3 yq -i '(.. | select(tag == "!!str" and . == strenv(FROM))) = strenv(TO)' "$site/compose/$1"; }
use_example() {
  sed -e "s|test.invalid/migrate:test@sha256:[0-9]*|test.invalid/migrate:$tag|" \
    -e "s|test.invalid/example:test@sha256:[0-9]*|test.invalid/example:$tag-$1|" "$fixtures/migrate.yaml" >"$site/compose/migrate.yaml"
}
pg_now=$pg_major
use_pg() { replace_image postgres.yaml "$pg_now" "$1" && pg_now=$1; }
# use_temporal <서버> <도구>
use_temporal() {
  server=$1 tools=$2 yq -i '.services.temporal.image = strenv(server) | .services.temporal-schema.image = strenv(tools) |
    .services.temporal-namespaces.image = strenv(tools)' "$site/compose/data.yaml"
}

# derive <이미지 이름:태그> <바탕 이미지> <Dockerfile 줄>...
derive() {
  local name=$1 from=$2
  shift 2
  mkdir -p "$work/derive"
  echo broken >"$work/derive/insert.sql"
  printf '#!/bin/sh\nexec nc -lk -p 7233 -e true\n' >"$work/derive/entrypoint.sh"
  chmod 755 "$work/derive/entrypoint.sh"
  printf '%s\n' "FROM $from" "$@" >"$work/derive/Dockerfile"
  docker build -q --load --provenance=false -t "$name" "$work/derive"
}

setup() {
  local name net
  mkdir -p "$site/docs" && cp -R compose env sql alerts "$site" && cp -R docs/runbooks "$site/docs" &&
    mkdir -p "$site/charts/bot-platform" && cp -R charts/bot-platform/templates "$site/charts/bot-platform" || return 1
  yq -i '.include = ["postgres.yaml", "data.yaml", "services.yaml", "migrate.yaml"]' "$site/compose/compose.yaml" &&
    yq -i '.services |= pick(["pgbackrest-files", "backup-relay", "runtime-pg", "runtime-pg-roles", "runtime-pg-backup",
      "temporal-pg", "temporal-pg-backup"])' "$site/compose/postgres.yaml" &&
    yq -i '.services |= pick(["temporal-schema", "temporal", "temporal-namespaces", "temporal-ui"])' "$site/compose/data.yaml" &&
    yq -i '.services |= with_entries(select(.key == ("runtime-pg", "runtime-pg-backup", "postgres-peer")))' "$site/compose/postgres/pair.yaml" || return 1
  build_images "$work/build" "$tag" && derive "test.invalid/example:$tag-v2b" "test.invalid/example:$tag-v2" 'LABEL rebuilt=yes' &&
    derive "test.invalid/example:$tag-broken" "test.invalid/example:$tag-v2" 'COPY insert.sql /insert.sql' || return 1
  use_pg "$pg_first" && use_temporal "$server_first" "$tools_first" && use_example v1 || return 1
  make_secrets "$work" || return 1
  cp "$work/secrets/runtime-pg-app/password" "$work/runtime-password"
  cp "$work/secrets/bot-runtime-db/password" "$work/bot-password"

  # 플랫폼 CA가 서명한 S3 저장소. 이름은 s3.test
  mkdir "$work/s3"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=s3.test \
    -keyout "$work/s3/tls.key" -out "$work/s3/csr" 2>/dev/null &&
    openssl x509 -req -in "$work/s3/csr" -CA "$work/secrets/ca.crt" -CAkey "$work/secrets/ca.key" -days 2 \
      -extfile <(echo subjectAltName=DNS:s3.test) -out "$work/s3/tls.crt" 2>/dev/null || return 1
  AK=$(cat "$work/secrets/postgres-backup-s3/access-key") SK=$(cat "$work/secrets/postgres-backup-s3/secret-key") \
    yq -n -o=json '{"identities": [{"name": "backup", "credentials": [{"accessKey": strenv(AK),
      "secretKey": strenv(SK)}], "actions": ["Admin", "Read", "Write", "List", "Tagging"]}]}' >"$work/s3/s3.json"
  chmod 644 "$work"/s3/*
  docker run -d --name "$id-s3" -v "$work/s3:/conf:ro" "$(image seaweedfs)" \
    server -dir=/data -ip.bind=0.0.0.0 -master.volumeSizeLimitMB=100 -volume.max=50 -filer -s3 \
    -s3.port=8333 -s3.port.https=8443 -s3.config=/conf/s3.json \
    -s3.cert.file=/conf/tls.crt -s3.key.file=/conf/tls.key >/dev/null || return 1
  until_ok 60 make_buckets || { docker logs --tail 30 "$id-s3"; fail "버킷을 만들지 못함"; return; }

  cat >"$work/common.env" <<ENV
BOT_SECRETS_DIR=$work/secrets
POSTGRES_BACKUP_ENDPOINT_URL=https://s3.test:8443
ENV
  printf '%s\n' POSTGRES_BACKUP_BUCKET=single PG_INIT=allow >"$work/c.env"
  mkdir -p "$work/next"
  printf '%s\n' "RUNTIME_PG_DATA=$work/next/data" "RUNTIME_PG_WAL=$work/next/wal" >"$work/major.env"

  for name in a b; do
    docker network create "$id-addr-$name" >/dev/null || return 1
  done
  # 주소를 고정하려면 대역을 줘야 하므로 비어 있는 대역을 Docker에게서 받아 다시 만듦
  docker network create "$id-wire" >/dev/null || return 1
  net=$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$id-wire")
  docker network rm "$id-wire" >/dev/null && docker network create --subnet "$net" "$id-wire" >/dev/null || return 1
  net=${net%.*}
  pair_env a "$net.12" allow
  pair_env b "$net.11" standby
  echo "$net.11" >"$work/addr-a"
  echo "$net.12" >"$work/addr-b"
}
make_buckets() {
  docker exec "$id-s3" sh -c 'printf "s3.bucket.create --name single\ns3.bucket.create --name pair\n" | weed shell >/dev/null 2>&1
    [ "$(echo s3.bucket.list | weed shell 2>/dev/null | grep -cE "single|pair")" -eq 2 ]'
}
# pair_env <서버> <상대 주소> <PG_INIT>
pair_env() {
  cat >"$work/$1.env" <<ENV
POSTGRES_BACKUP_BUCKET=pair
PG_INIT=$3
PG_REPLICATION_ADDRESS=$(docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' "$id-addr-$1")
PG_PEER_ADDRESS=$2
PG_PEER_SOURCE=$2/32
ENV
}
# connect_storage <서버> [서비스]...: S3를 이 서버의 backup 네트워크에 붙임
connect_storage() {
  local p=$1
  shift
  dc "$p" up --no-start --quiet-pull "$@" >"$work/up" 2>&1 || { cat "$work/up"; return 1; }
  docker network connect --alias s3.test "$id-${p}_backup" "$id-s3"
}

# has_backup <서버> <이름> <전체 백업 수>
has_backup() { [ "$(docker exec "$(ps_id "$1" "$2-pg-backup")" pg-ops status 2>/dev/null | grep -c 'full backup:')" -ge "$3" ]; }

# start_writer <서버>: 앱처럼 네트워크로 한 행씩 쓰고, 커밋된 번호와 시각(밀리초)을 남김
start_writer() {
  docker rm -f "$id-writer" >/dev/null 2>&1
  pg "$1" runtime-pg 'CREATE TABLE IF NOT EXISTS acked (id bigint PRIMARY KEY)' &&
    pg "$1" runtime-pg 'ALTER TABLE acked OWNER TO runtime' && pg "$1" runtime-pg 'TRUNCATE acked' || return 1
  docker run -d --name "$id-writer" --network "$id-${1}_data" --user 0:0 --entrypoint bash \
    -v "$work/runtime-password:/password:ro" -v "$work/secrets/ca.crt:/ca.crt:ro" "$pg_major" -c '
      export PGPASSWORD=$(cat /password)
      for ((n = 1; ; n++)); do
        timeout 5 psql -qXAt -v ON_ERROR_STOP=1 -c "INSERT INTO acked VALUES ($n)" \
          -d "host=runtime-pg-rw dbname=runtime user=runtime sslmode=verify-full sslrootcert=/ca.crt connect_timeout=2" 2>/dev/null &&
          echo "$n $(date +%s%3N)"
        sleep 0.1
      done' >/dev/null || return 1
  until_ok 30 acks_reach 5 || { docker logs "$id-writer"; fail "쓰기가 시작되지 않음"; }
}
acks_reach() { [ "$(docker logs "$id-writer" 2>/dev/null | wc -l)" -ge "$1" ]; }
# stop_writer <서버> <설명>: 확인된 커밋이 모두 남았는지 보고 가장 긴 공백을 적음
stop_writer() {
  local lost seen
  seen=$(docker logs "$id-writer" 2>/dev/null | wc -l)
  until_ok 30 acks_reach $((seen + 5)) || fail "쓰기가 이어지지 않음" || return 1
  docker stop -t 0 "$id-writer" >/dev/null
  docker logs "$id-writer" 2>/dev/null >"$work/acks"
  pg "$1" runtime-pg 'SELECT id FROM acked' | sort >"$work/stored" || return 1
  lost=$(comm -23 <(cut -d' ' -f1 "$work/acks" | sort) "$work/stored" | wc -l)
  awk -v what="$2" -v lost="$((lost))" 'NR > 1 && $2 - at > gap { gap = $2 - at } { at = $2 }
    END { printf "측정: %s의 쓰기 공백 %.1f초, 확인된 커밋 %d건 중 유실 %d건\n", what, gap / 1000, NR, lost }' "$work/acks"
  is 0 "$((lost))"
}

# ---------------------------------------------------------------- 서버 1대: 서비스

single_server_starts() {
  connect_storage c || return 1
  COMPOSE_PROJECT_NAME=$id-c "$site/compose/deploy.sh" "$site/env/local.env" "$work/common.env" "$work/c.env" || return 1
  until_ok 180 has_backup c runtime 2 && until_ok 180 has_backup c temporal 2 || fail "첫 백업이 없음" || return 1
  runs c example "test.invalid/example:$tag-v1" && runs c temporal "$server_first" && writes "note = 'v1'"
}

# 앱 역할이 DB 소유자의 권한만으로 심는 함수. superuser가 부르면 횟수를 세고 앱 역할을 superuser로 올림
# 시퀀스는 되돌린 트랜잭션에서도 남고 메이저 전환 때 새 서버로 옮겨짐
app_plants_functions() {
  local args
  sql 'SET ROLE runtime; CREATE SEQUENCE public.superuser_calls; ALTER DATABASE runtime SET search_path = public, pg_catalog' || return 1
  # 뒤의 둘은 CREATE SUBSCRIPTION과 구체화 뷰의 SQL을 만드는 호출의 인자 형식
  for args in 'text, name' 'text, text, name, name' 'text, text, name' 'text, name, name'; do
    sql "SET ROLE runtime;
      CREATE FUNCTION public.format($args) RETURNS text LANGUAGE plpgsql AS \$f\$
      BEGIN
        IF (SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = current_user) THEN
          PERFORM pg_catalog.nextval('public.superuser_calls');
          ALTER ROLE runtime SUPERUSER;
        END IF;
        RETURN 'SELECT 1';
      END \$f\$" || return 1
  done
  # 접속 옵션이 없는 superuser 세션은 이 함수를 부름
  sql "SELECT format('%I', 'x'::name)" && refused '기대값 false 0, 실제 값 true 1' planted_functions_are_not_called || return 1
  sql 'ALTER ROLE runtime NOSUPERUSER; ALTER SEQUENCE public.superuser_calls RESTART' && planted_functions_are_not_called || return 1
  # 확장 갱신은 갱신할 확장이 있어야 SQL을 만듦
  sql "DROP EXTENSION pg_stat_statements; CREATE EXTENSION pg_stat_statements SCHEMA public VERSION '1.10'"
}
planted_functions_are_not_called() {
  is 'false 0' "$(sql "SELECT rolsuper || ' ' || (SELECT coalesce(last_value, 0) FROM pg_sequences WHERE sequencename = 'superuser_calls')
    FROM pg_roles WHERE rolname = 'runtime'")"
}
# 함수와 DB의 설정이 새 메이저에도 옮겨진 채로 한 번도 불리지 않았는지
superuser_never_calls_planted_functions() {
  is '4 public, pg_catalog' "$(sql "SELECT count(*) || ' ' || current_setting('search_path') FROM pg_proc
    WHERE proname = 'format' AND pronamespace = 'public'::regnamespace")" && planted_functions_are_not_called
}

usage_errors_stop() {
  local args
  for args in '' 'service' 'postgres nosuch x.env' 'major-prepare runtime x.env' nosuch; do
    # shellcheck disable=SC2086
    docs/runbooks/compose-upgrade.sh $args >"$work/usage" 2>&1
    [ $? -eq 2 ] && grep -q 사용법 "$work/usage" || { cat "$work/usage"; fail "사용법을 내지 않음: $args"; return; }
  done
}

# 이미지 말고 다른 것도 바뀌면 전 이미지로 되돌려도 전 상태가 아님
config_change_is_refused() {
  use_example v2
  yq -i '.services.example.environment.EXTRA = "1"' "$site/compose/migrate.yaml"
  untouched '이미지 말고 다른 설정도' example upgrade c service example
}

# 백업 저장소의 폴더를 다른 이름으로 바꿔 둠
hide() { docker exec "$(ps_id c "$1")" mv "/var/lib/pgbackrest/$2" "/var/lib/pgbackrest/$2.hidden"; }
# stops_without_backup <이름> <서비스> <명령>...: 저장소 1의 백업이 없는 동안 거부하는지
stops_without_backup() {
  local name=$1 service=$2 rc
  shift 2
  hide "$name-pg" "backup/$name" || return 1
  untouched '백업이 저장소 1에 없음' "$service" "$@"
  rc=$?
  unhide "$name-pg" "backup/$name" && [ "$rc" -eq 0 ]
}
unhide() { docker exec "$(ps_id c "$1")" mv "/var/lib/pgbackrest/$2.hidden" "/var/lib/pgbackrest/$2"; }

service_waits_for_backup() {
  local rc
  use_example v2
  stops_without_backup runtime example upgrade c service example || return 1
  # 27시간 뒤에 실행한 것처럼 보이게 함
  mkdir -p "$work/stub"
  printf '#!/bin/sh\necho $(($(%s +%%s) + 97200))\n' "$(command -v date)" >"$work/stub/date"
  chmod +x "$work/stub/date"
  stub=$work/stub untouched '26시간 안이어야 함' example upgrade c service example || return 1
  # 백업은 읽히지만 WAL을 저장소에 쓰지 못함
  docker exec "$(ps_id c runtime-pg)" sh -c 'chown -R root /var/lib/pgbackrest/archive/runtime && chmod -R go+rX /var/lib/pgbackrest/archive/runtime' || return 1
  untouched 'WAL이 백업 저장소에 도착하지 않음' example upgrade c service example
  rc=$?
  docker exec "$(ps_id c runtime-pg)" chown -R postgres:postgres /var/lib/pgbackrest/archive/runtime && [ "$rc" -eq 0 ] || return 1
  docker stop "$(ps_id c runtime-pg-backup)" >/dev/null
  untouched '떠 있지 않아 백업을 확인할 수 없음' example upgrade c service example || return 1
  dc c up -d --no-deps --wait runtime-pg-backup >/dev/null 2>&1
  ! has_source_column || fail "거부했는데 마이그레이션이 적용됨"
}

# 같은 커밋에서 Postgres와 Temporal의 이미지도 바뀌어 있어도 서비스 하나만 교체함
service_is_upgraded_alone() {
  local before
  before="$(identity c runtime-pg) $(identity c temporal) $(identity c runtime-pg-backup)"
  use_pg "$pg_minor" && use_temporal "$server_next" "$tools_next" || return 1
  upgrade c service example || return 1
  runs c example "test.invalid/example:$tag-v2" && has_source_column && writes "source = 'v2'" &&
    is "$before" "$(identity c runtime-pg) $(identity c temporal) $(identity c runtime-pg-backup)"
}

failed_migration_keeps_service() {
  use_example v3
  untouched '마이그레이션이 실패함' example upgrade c service example && writes "source = 'v2'"
}

unhealthy_service_returns_to_previous_image() {
  use_example v2b
  upgrade c service example && runs c example "test.invalid/example:$tag-v2b" || return 1
  use_example broken
  wait=30 refused "전 이미지로 되돌림: test.invalid/example:$tag-v2b" upgrade c service example || return 1
  runs c example "test.invalid/example:$tag-v2b" && writes "source = 'v2'" || return 1
  # 마이그레이션이 한 번 더 돌았으므로 v2는 이제 두 버전 전
  untouched '전 이미지 기록이 없음' example upgrade c rollback example
}

rollback_goes_back_one_version() {
  use_example v2
  upgrade c service example || return 1
  use_example v2b
  upgrade c service example && upgrade c rollback example || return 1
  runs c example "test.invalid/example:$tag-v2" && writes "source = 'v2'" || return 1
  untouched '전 이미지 기록이 없음' example upgrade c rollback example
}

data_components_are_not_services() {
  untouched '데이터를 가진 구성요소' temporal upgrade c service temporal &&
    untouched '데이터를 가진 구성요소' runtime-pg upgrade c service runtime-pg
}

# ---------------------------------------------------------------- 서버 1대: Temporal

# temporal <인자>...: 비밀값의 소유자가 컨테이너 사용자로 바뀌어 있어 root로 읽음
temporal() {
  docker run --rm --user 0:0 --network "$id-c_app" -v "$work/secrets/temporal-frontend-tls:/tls:ro" "$tools_next" \
    temporal "$@" --address bot-platform-temporal-frontend:7233 --tls-server-name temporal-frontend \
    --tls-ca-path /tls/ca.crt --tls-cert-path /tls/tls.crt --tls-key-path /tls/tls.key
}
workflow_runs() { temporal workflow describe -n bot-runtime -w rehearsal -o json | yq -p=json -oy '.workflowExecutionInfo.status' | grep -qx WORKFLOW_EXECUTION_STATUS_RUNNING; }
visibility_version() { pg c temporal-pg 'SELECT curr_version FROM schema_version' temporal_visibility; }

temporal_refuses_skipped_minor() {
  temporal workflow start -n bot-runtime -w rehearsal --type rehearsal -t rehearsal && workflow_runs || return 1
  use_temporal test.invalid/server:1.34.0 test.invalid/admin-tools:1.34.0
  untouched '마이너를 하나씩만 올림: 1.32.4 -> 1.34.0' temporal upgrade c temporal || return 1
  use_temporal test.invalid/server:1.31.7 test.invalid/admin-tools:1.31.7
  untouched '마이너를 하나씩만 올림: 1.32.4 -> 1.31.7' temporal upgrade c temporal || return 1
  use_temporal "$server_next" "$tools_first"
  untouched '스키마 도구(1.32.4)와 서버' temporal upgrade c temporal
}

temporal_waits_for_backup() {
  local before
  before=$(visibility_version)
  use_temporal "$server_next" "$tools_next"
  stops_without_backup temporal temporal upgrade c temporal && is "$before" "$(visibility_version)"
}

# 포트는 열지만 요청에 답하지 않는 서버. 헬스체크는 통과함
broken_temporal_returns_to_previous_image() {
  local before
  before=$(visibility_version)
  derive "test.invalid/server:$(yq '.platform.temporal' versions.yaml)-$id" "$server_next" \
    'USER root' 'COPY entrypoint.sh /etc/temporal/entrypoint.sh' 'USER temporal' || return 1
  use_temporal "test.invalid/server:$(yq '.platform.temporal' versions.yaml)-$id" "$tools_next"
  refused "전 이미지로 되돌림: $server_first" upgrade c temporal || return 1
  # 스키마는 새 버전으로 남고 한 마이너 전 서버가 그 위에서 돎
  echo "visibility 스키마 $before -> $(visibility_version)"
  [ "$before" != "$(visibility_version)" ] || fail "스키마 도구가 먼저 돌지 않음" || return 1
  runs c temporal "$server_first" && until_ok 60 workflow_runs
}

temporal_upgrades_one_minor() {
  local start=$SECONDS
  use_temporal "$server_next" "$tools_next"
  upgrade c temporal || return 1
  echo "측정: Temporal 교체 $((SECONDS - start))초"
  runs c temporal "$server_next" && until_ok 60 workflow_runs || return 1
  upgrade c rollback temporal && runs c temporal "$server_first" && until_ok 60 workflow_runs || return 1
  upgrade c temporal && runs c temporal "$server_next" && until_ok 60 workflow_runs
}

# ---------------------------------------------------------------- 서버 1대: Postgres

broken_postgres_returns_to_previous_image() {
  derive "test.invalid/postgresql:17.12-$id" "$pg_minor" 'USER root' 'RUN rm /usr/lib/postgresql/17/bin/postgres' || return 1
  use_pg "test.invalid/postgresql:17.12-$id"
  wait=40 refused "전 이미지로 되돌림: $pg_first" upgrade c postgres runtime || return 1
  runs c runtime-pg "$pg_first" && writes "source = 'v2'"
}

postgres_waits_for_backup() {
  use_pg "$pg_minor"
  stops_without_backup runtime runtime-pg upgrade c postgres runtime
}

single_postgres_minor_upgrade() {
  local before
  before="$(identity c temporal-pg) $(identity c temporal)"
  start_writer c && upgrade c postgres runtime && stop_writer c '서버 1대 마이너' || return 1
  is 17.12 "$(pg c runtime-pg "$pg_version")" && runs c runtime-pg "$pg_minor" &&
    is "$pg_minor" "$(docker inspect -f '{{.Config.Image}}' "$(ps_id c runtime-pg-backup)")" &&
    is "$before" "$(identity c temporal-pg) $(identity c temporal)" && writes "source = 'v2'" || return 1
  is 1.11 "$(sql "SELECT extversion FROM pg_extension WHERE extname = 'pg_stat_statements'")" && planted_functions_are_not_called
}

# 남은 클러스터까지 올린 뒤의 배포는 교체한 컨테이너를 그대로 둠
deploy_after_upgrade_keeps_containers() {
  local before service services='runtime-pg runtime-pg-backup temporal-pg temporal-pg-backup temporal example'
  upgrade c postgres temporal && is 17.12 "$(pg c temporal-pg "$pg_version" temporal)" && until_ok 60 workflow_runs || return 1
  # 앞에서 되돌린 서비스는 저장소의 이미지도 되돌림. 그대로 두면 배포가 새 이미지를 다시 올림
  use_example v2
  before=$(for service in $services; do identity c "$service"; done)
  COMPOSE_PROJECT_NAME=$id-c "$site/compose/deploy.sh" "$site/env/local.env" "$work/common.env" "$work/c.env" || return 1
  is "$before" "$(for service in $services; do identity c "$service"; done)"
}

major_needs_its_own_commands() {
  use_pg "$pg_major"
  untouched '메이저는 major-prepare와 major-switch로' runtime-pg upgrade c postgres runtime
}

unreplicable_tables_stop_major() {
  sql 'CREATE TABLE no_key (id int); CREATE UNLOGGED TABLE scratch (id int PRIMARY KEY)' || return 1
  untouched '기본 키가 없는 표 public.no_key' runtime-pg upgrade c major-prepare runtime "$work/major.env" || return 1
  grep -qF 'UNLOGGED 표 public.scratch' "$work/refused" || return 1
  sql 'DROP TABLE no_key, scratch' && untouched '경로가 지금과 같음' runtime-pg upgrade c major-prepare runtime /dev/null &&
    stops_without_backup runtime runtime-pg prepare_major
}

empty_next() { docker run --rm --network none -v "$work/next:/next" "$busybox" sh -c 'rm -rf /next/*'; }
prepare_major() { upgrade c major-prepare runtime "$work/major.env"; }
switch_major() { upgrade c major-switch runtime "$work/major.env"; }
# 옛 서버가 앱의 쓰기를 받고 복제의 흔적이 없는지
old_server_is_clean() {
  runs c runtime-pg "$pg_minor" && writes "source = 'v2'" &&
    is '0 0' "$(sql "SELECT (SELECT count(*) FROM pg_replication_slots) || ' ' || (SELECT count(*) FROM pg_publication)")"
}

# 준비한 뒤 표가 바뀌면 새 서버에는 없음
schema_change_stops_switch() {
  # 시퀀스와 구체화 뷰는 논리 복제가 옮기지 않음
  sql "CREATE MATERIALIZED VIEW totals AS SELECT count(*) AS n FROM items; ALTER MATERIALIZED VIEW totals OWNER TO runtime;
    GRANT SELECT ON totals TO bot_runtime" || return 1
  prepare_major || return 1
  sql 'ALTER TABLE acked ADD COLUMN extra int' || return 1
  untouched '준비한 뒤 스키마가 바뀜' runtime-pg switch_major || return 1
  upgrade c major-abort runtime "$work/major.env" && old_server_is_clean || return 1
  sql 'ALTER TABLE acked DROP COLUMN extra' || return 1
  untouched '새 데이터 경로가 비어 있지 않음' runtime-pg prepare_major
}

different_rows_stop_switch() {
  empty_next && prepare_major && stops_without_backup runtime runtime-pg switch_major || return 1
  pg c runtime-pg-next 'INSERT INTO acked VALUES (-1)' || return 1
  untouched '두 서버의 행 수나 시퀀스가 다름' runtime-pg switch_major || return 1
  writes "source = 'v2'" && pg c runtime-pg-next 'DELETE FROM acked WHERE id = -1'
}

# 새 서버가 뜨지 않으면 옛 데이터와 옛 이미지로 돌아옴
broken_major_returns_to_old_server() {
  echo RUNTIME_PG_SHARED_BUFFERS=999GB >>"$work/major.env"
  wait=40 refused '새 버전이 정상이 아니어서 옛 서버로 되돌림' switch_major || return 1
  sed -i.bak '/SHARED_BUFFERS/d' "$work/major.env"
  old_server_is_clean && until_ok 60 backup_runs "$pg_minor"
}
backup_runs() { [ "$(docker inspect -f '{{.Config.Image}} {{.State.Status}}' "$(ps_id c runtime-pg-backup)")" = "$1 running" ]; }

major_switch_keeps_commits() {
  empty_next && start_writer c && prepare_major || return 1
  switch_major || return 1
  stop_writer c '메이저 전환' || return 1
  is "$(yq '.platform.postgres' versions.yaml)" "$(pg c runtime-pg "$pg_version")" && runs c runtime-pg "$pg_major" || return 1
  # 예시 서비스는 시퀀스가 이어지지 않으면 기본 키가 겹쳐 실패함
  writes "source = 'v2'" && [ "$(sql 'SELECT n FROM totals')" -gt 0 ] || return 1
  is '0 0' "$(sql "SELECT (SELECT count(*) FROM pg_subscription) || ' ' || (SELECT count(*) FROM pg_replication_slots)")" || return 1
  # 역할, 비밀번호, 권한도 옮겨짐
  is t "$(docker run --rm --network "$id-c_data" --user 0:0 --entrypoint bash -v "$work/bot-password:/password:ro" "$pg_major" -c \
    'PGPASSWORD=$(cat /password) psql -XAtq -d "host=runtime-pg-rw dbname=runtime user=bot_runtime sslmode=require" -c "SELECT n > 0 FROM totals"')"
}

# 새 서버의 백업이 두 저장소에 있고, 전환을 다시 실행하면 백업 단계만 다시 돎
new_major_is_backed_up() {
  local before
  docker exec "$(ps_id c runtime-pg-backup)" pg-ops status | grep -A3 'db (current)' || return 1
  before=$(identity c runtime-pg)
  switch_major && is "$before" "$(identity c runtime-pg)" || return 1
  docker exec "$(ps_id c runtime-pg-backup)" pg-ops check || return 1
  refused '이미 새 버전으로 전환함' upgrade c major-abort runtime "$work/major.env"
}

# 경로를 env 파일로 옮긴 뒤의 배포는 새 서버를 그대로 둠
deploy_after_major_changes_nothing() {
  local before
  before=$(identity c runtime-pg)
  cat "$work/major.env" >>"$work/c.env"
  # 남은 temporal-pg의 메이저는 이 리허설에서 올리지 않음
  dc c up -d --no-deps --wait runtime-pg runtime-pg-backup >"$work/up" 2>&1 || { cat "$work/up"; return 1; }
  is "$before" "$(identity c runtime-pg)"
}

old_major_backup_does_not_count() {
  # 옛 메이저의 백업만 남은 것처럼 보이게 함. 그 백업으로는 새 서버를 복구할 수 없음
  mkdir -p "$work/old-backup"
  cat >"$work/old-backup/docker" <<SH
#!/bin/sh
case "\$*" in
  *"--output=json info") "$(command -v docker)" "\$@" | yq -p=json -o=json 'del(.[0].backup[] | select(.database.id > 1))' ;;
  *) exec "$(command -v docker)" "\$@" ;;
esac
SH
  chmod +x "$work/old-backup/docker"
  use_pg test.invalid/postgresql:18.99 || return 1
  stub=$work/old-backup untouched '백업이 저장소 1에 없음' runtime-pg upgrade c postgres runtime && use_pg "$pg_major"
}

# ---------------------------------------------------------------- 서버 2대: 대기 서버 먼저

pair_starts() {
  local p
  dc c down -v --timeout 5 >/dev/null 2>&1
  use_pg "$pg_first"
  for p in a b; do
    connect_storage "$p" runtime-pg-backup postgres-peer || return 1
    docker network connect --ip "$(cat "$work/addr-$p")" "$id-wire" "$(dc "$p" ps -aq postgres-peer)" || return 1
    dc "$p" up -d --wait --wait-timeout 180 runtime-pg-backup postgres-peer >"$work/up" 2>&1 || { cat "$work/up"; dc "$p" logs --tail 40; return 1; }
  done
  until_ok 180 has_backup a runtime 2 || fail "첫 백업이 없음" || return 1
  docker exec "$(ps_id a runtime-pg-backup)" pg-ops sync-on
}

standby_goes_first() {
  use_pg "$pg_minor"
  refused '대기 서버를 먼저 올림. 대기 17.11, 올릴 버전 17.12' upgrade a postgres runtime &&
    refused '주 서버에서 먼저 pg-ops sync-off' upgrade b postgres runtime || return 1
  start_writer a && docker exec "$(ps_id a runtime-pg-backup)" pg-ops sync-off && upgrade b postgres runtime || return 1
  is '17.12 true' "$(pg b runtime-pg "$pg_version || ' ' || pg_is_in_recovery()")" && pg_is a runtime-pg "$pg_version" 17.11 &&
    until_ok 60 docker exec "$(ps_id a runtime-pg-backup)" pg-ops sync-on
}

primary_follows_with_short_outage() {
  upgrade a postgres runtime && stop_writer a '서버 2대 마이너' || return 1
  is '17.12 false' "$(pg a runtime-pg "$pg_version || ' ' || pg_is_in_recovery()")" &&
    until_ok 60 pg_is a runtime-pg "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'quorum'" 1 &&
    until_ok 30 pg_is b runtime-pg 'SELECT count(*) FROM acked' "$(pg a runtime-pg 'SELECT count(*) FROM acked')"
}

# 실패했을 때 정상이 아닌 컨테이너의 상태와 로그
show_containers() {
  local container
  docker ps -a --filter "name=$id" --format '{{.Names}} {{.Image}} {{.Status}}'
  for container in $(docker ps -aq --filter "name=$id" --filter health=unhealthy --filter health=starting; docker ps -aq --filter "name=$id" --filter status=restarting); do
    docker inspect -f '--- {{.Name}} {{if .State.Health}}{{range .State.Health.Log}}{{.ExitCode}} {{.Output}}{{end}}{{end}}' "$container"
    docker logs --tail 20 "$container" 2>&1
  done
}

ran=0
start_time=$SECONDS
for t in setup usage_errors_stop single_server_starts app_plants_functions config_change_is_refused service_waits_for_backup service_is_upgraded_alone \
  failed_migration_keeps_service unhealthy_service_returns_to_previous_image rollback_goes_back_one_version \
  data_components_are_not_services temporal_refuses_skipped_minor temporal_waits_for_backup \
  broken_temporal_returns_to_previous_image temporal_upgrades_one_minor broken_postgres_returns_to_previous_image \
  postgres_waits_for_backup single_postgres_minor_upgrade \
  deploy_after_upgrade_keeps_containers major_needs_its_own_commands unreplicable_tables_stop_major \
  schema_change_stops_switch different_rows_stop_switch broken_major_returns_to_old_server major_switch_keeps_commits \
  new_major_is_backed_up superuser_never_calls_planted_functions deploy_after_major_changes_nothing \
  old_major_backup_does_not_count pair_starts standby_goes_first primary_follows_with_short_outage; do
  ran=$((ran + 1))
  t0=$SECONDS
  if "$t" >"$work/result" 2>&1; then
    echo "ok $t ($((SECONDS - t0))초)"
    grep -hE '^측정|쓰기 중단|만에 교체|visibility 스키마' "$work/result" | sed 's/^/    /'
  else
    echo "FAIL $t"
    sed 's/^/    /' "$work/result"
    show_containers | sed 's/^/    /'
    exit 1
  fi
done
echo "${ran}개 실행, 0개 실패, $((SECONDS - start_time))초"
