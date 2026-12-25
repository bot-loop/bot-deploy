#!/usr/bin/env bash
# 복구 리허설 검사. 설명은 docs/design/postgres.md 「복구 리허설」
# 사용법: tests/restore-check.sh [static|compose|kind]
#   인자 없음  전부
#   static     Helm과 Compose의 설정 대조, 권한과 매니페스트. 컨테이너를 띄우지 않음
#   compose    Compose 프로젝트에서 runtime, ontology, temporal의 원격 백업을 복구하고 깨진 데이터를 찾는지 확인
#   kind       kind 클러스터에서 차트의 NetworkPolicy 아래 runtime-pg를 다른 네임스페이스에 복구
# 만든 컨테이너와 클러스터만 지움. 앞 단계의 결과를 뒤에서 쓰므로 실패하면 멈춤
# 단계 함수는 step이 이름으로 부름. 작은따옴표 안의 $는 컨테이너의 셸이 풂
# shellcheck disable=SC2329,SC2016
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

mode=${1:-all}
case $mode in
  all) tools="helm yq python3 go docker openssl kind kubectl crane" ;;
  static) tools="helm yq python3" ;;
  compose) tools="yq python3 go docker openssl" ;;
  kind) tools="helm yq go docker openssl kind kubectl crane" ;;
  *) echo "사용법: tests/restore-check.sh [static|compose|kind]" >&2; exit 2 ;;
esac
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

chart=charts/bot-platform
ns=bot-platform
rehearsal=$ns-restore-check
id=restorecheck$$
# 맥의 VM은 홈 폴더만 공유하므로 저장소 안(git 밖)에 둠
tmp=$PWD/out/$id
mkdir -p "$tmp"
image=localhost/restore-check:$id
fake_digest=sha256:$(printf 'a%.0s' {1..64})
kind_name=

cleanup() {
  [ -z "$kind_name" ] || kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig"
  if [ -e "$tmp/live.env" ]; then
    dc down -v --timeout 1 >/dev/null 2>&1
    docker rm -fv "$id-s3" >/dev/null 2>&1
  fi
  [ ! -e "$tmp/built" ] || docker rmi -f "$image" >/dev/null 2>&1
  # 리눅스에서는 컨테이너의 root가 비밀값 파일의 소유자를 바꿔 둠
  rm -rf "${tmp:?}" 2>/dev/null ||
    docker run --rm --network none -v "$PWD/out:/out" "$(pinned busybox)" rm -rf "/out/$id"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() { echo "$*"; return 1; }
pinned() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
# until_ok <초> <명령>...
until_ok() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || { echo "시간 안에 되지 않음: $*"; return 1; }
    sleep 1
  done
}

ran=0
step() {
  local start=$SECONDS
  ran=$((ran + 1))
  if "$@" >"$tmp/log" 2>&1; then
    echo "ok $1 ($((SECONDS - start))초)"
    sed -n 's/^측정: /    /p' "$tmp/log"
  else
    echo "FAIL $1"
    sed 's/^/    /' "$tmp/log"
    [ -z "$kind_name" ] || diagnose
    exit 1
  fi
}

# ---------------------------------------------------------------- static

# render <파일> <helm 인자>...: 도구 이미지를 정한 렌더링
render() {
  local file=$1
  shift
  helm template bot-platform "$chart" -n "$ns" --set-string "postgres.restoreCheck.image.tag=test@$fake_digest" "$@" >"$file" 2>"$tmp/helm.err" ||
    { cat "$tmp/helm.err"; return 1; }
}
local_values=(-f values-local.yaml)
company_values=(-f values-company.yaml -f tests/fixtures/values/company-site.yaml)

renders_both_targets() { render "$tmp/local.yaml" "${local_values[@]}" && render "$tmp/company.yaml" "${company_values[@]}"; }

# 발행 전에는 아무것도 만들지 않음
nothing_without_image() {
  helm template bot-platform "$chart" -n "$ns" "${local_values[@]}" 2>/dev/null >"$tmp/none.yaml" || return 1
  [ -s "$tmp/none.yaml" ] && ! grep -n 'job_name: restore-check\|name: restore-check\|-restore-check$' "$tmp/none.yaml"
}

# 서비스 계정의 권한은 리허설 네임스페이스의 Role 하나뿐
no_permission_in_production() {
  local file
  for file in "$tmp/local.yaml" "$tmp/company.yaml"; do
    diff <(yq -N 'select(.subjects[]?.name == "restore-check") | .kind + " " + .metadata.namespace + " " + .roleRef.kind + "/" + .roleRef.name' "$file") \
      <(echo "RoleBinding $rehearsal Role/restore-check") || return 1
    [ "$(yq -N 'select(.kind == "Role" and .metadata.name == "restore-check") | .metadata.namespace' "$file")" = "$rehearsal" ] || return 1
  done
}

# 복구하는 Cluster는 운영과 같은 폴더를 읽고 같은 이미지와 볼륨 크기를 쓰며, 저장소에 쓰는 설정이 없음
manifests_only_read_the_archive() {
  local target name
  for target in local company; do
    for name in runtime ontology temporal langfuse; do
      n=$name.yaml yq 'select(.kind == "ConfigMap" and .metadata.name == "restore-check") | .data[strenv(n)]' "$tmp/$target.yaml" >"$tmp/restored.yaml"
      n=$name-pg yq 'select(.kind == "Cluster" and .metadata.name == strenv(n))' "$tmp/$target.yaml" >"$tmp/production.yaml"
      [ "$(yq '.spec | [has("plugins"), has("backup"), has("replica"), .instances != 1] | any' "$tmp/restored.yaml")" = false ] ||
        { echo "$target/$name: 저장소에 쓰는 설정이 있음"; return 1; }
      diff <(yq -o=json '[.spec.externalClusters[0].plugin.parameters.serverName, .spec.imageName, .spec.storage, .spec.walStorage, .spec.resources]' "$tmp/restored.yaml") \
        <(yq -o=json '[.spec.plugins[0].parameters.serverName, .spec.imageName, .spec.storage, .spec.walStorage, .spec.resources]' "$tmp/production.yaml") || return 1
    done
  done
  # 운영의 ObjectStore에만 보관 기간이 있음. 여기서 백업을 지우지 않음
  [ "$(yq -N 'select(.kind == "ObjectStore") | .metadata.namespace + " " + (.spec | has("retentionPolicy") | tostring)' "$tmp/company.yaml" | sort)" = \
    "$(printf '%s true\n%s false' "$ns" "$rehearsal" | sort)" ] || fail "ObjectStore의 보관 기간"
}

# 요일, 시각, 상한과 클러스터마다 여는 DB가 두 대상에서 같고, 실제 DB 목록과도 같음
targets_agree() {
  yq 'select(.kind == "ConfigMap" and .metadata.name == "restore-check") | .data."config.json"' "$tmp/local.yaml" >"$tmp/helm.json"
  local view='del(.kube, .local, .clusters[].secrets) | sort_keys(..)'
  [ "$(yq -p=json '.clusters | length' "$tmp/helm.json")" = 4 ] &&
    diff <(yq -p=json -o=json "$view" "$tmp/helm.json") <(yq -p=json -o=json "$view" tools/restore-check/compose.json) &&
    diff <(yq -p=json '.clusters[] | .name + " " + (.databases | join(" "))' tools/restore-check/compose.json | sort) \
      <(yq '.services[] | select(.environment.PG_DATABASES) | .environment.PG_ROLE + " " + .environment.PG_DATABASES' compose/postgres.yaml | sort)
}

standby_does_not_rehearse() {
  render "$tmp/standby.yaml" "${company_values[@]}" --set workloads.enabled=false --set postgres.replica.self=east,postgres.replica.peer=west,postgres.replica.primary=west \
    --set-json 'postgres.replica.peerStore={"endpointURL":"https://peer.example.com","bucket":"peer","endpointCIDRs":["10.0.3.30/32"]}' || return 1
  [ "$(yq 'select(.kind == "Deployment" and .metadata.name == "restore-check") | .spec.replicas' "$tmp/standby.yaml")" = 0 ] &&
    [ "$(yq 'select(.kind == "Deployment" and .metadata.name == "restore-check") | .spec.replicas' "$tmp/company.yaml")" = 1 ]
}

external_store_is_reachable() {
  local egress='select(.kind == "NetworkPolicy" and .metadata.name == "restore-check-rehearsal") | .spec.egress[] | select(.to[].ipBlock.cidr == "10.0.2.30/32") | .ports[].port'
  [ "$(yq "$egress" "$tmp/company.yaml")" = 443 ] && [ -z "$(yq "$egress" "$tmp/local.yaml")" ]
}

schema_rejects_bad_schedule() {
  local bad path
  for bad in weekday=7 hour=24 timeout=0h timeout=4 image.tag=latest; do
    if helm template bot-platform "$chart" "${local_values[@]}" --set "postgres.restoreCheck.$bad" >/dev/null 2>"$tmp/helm.err"; then
      fail "받아들임: $bad"
      return
    fi
    path=${bad%%=*}
    grep -q "at '/postgres/restoreCheck/${path/.//}'" "$tmp/helm.err" || { cat "$tmp/helm.err"; return 1; }
  done
}

# 운영 Postgres의 볼륨과 소켓을 붙이지 않고, 원격 저장소의 설정은 백업 컨테이너와 같음
compose_does_not_mount_production() {
  local mounts
  mounts=$(yq '.services.restore-check.volumes[]' compose/restore-check.yaml)
  [ -n "$mounts" ] && ! grep -E '_PG_DATA|_PG_WAL|-pg-socket' <<<"$mounts" &&
    diff <(yq -o=json '.services.restore-check.environment' compose/restore-check.yaml) \
      <(yq -o=json '.x-environment | del(.PG_PEER)' compose/postgres.yaml) &&
    [ "$(yq '.services.restore-check.image' compose/restore-check.yaml)" = "$(yq '.x-postgres.image' compose/postgres.yaml)" ]
}

# tests/compose.sh의 규칙과 같은 계산. include에 들어가면 그쪽이 검사함
compose_config_label_is_current() {
  python3 - <<'PY'
import hashlib, re, sys
files = {"postgres-lib": "compose/postgres/lib.sh", "restore-check-config": "tools/restore-check/compose.json",
         "restore-check-postgres": "tools/restore-check/postgres.sh"}
h = hashlib.sha256()
for name in sorted(files):
    with open(files[name], "rb") as f:
        h.update(name.encode() + b"\0" + f.read() + b"\0")
with open("compose/restore-check.yaml", encoding="utf-8") as f:
    got = re.search(r'bot-platform\.config: "(\w+)"', f.read()).group(1)
if got != h.hexdigest()[:12]:
    sys.exit(f"bot-platform.config 라벨 {got}, 기대값 {h.hexdigest()[:12]}")
PY
}

# ---------------------------------------------------------------- 도구 이미지

build_image() {
  local arch
  arch=$(docker version -f '{{.Server.Arch}}') || return 1
  mkdir -p "$tmp/image/$arch"
  CGO_ENABLED=0 GOOS=linux GOARCH=$arch go build -trimpath -ldflags='-s -w' -o "$tmp/image/$arch/restore-check" ./tools/restore-check || return 1
  touch "$tmp/built"
  docker build -q --build-arg "TARGETARCH=$arch" -t "$image" -f tools/restore-check/Dockerfile "$tmp/image"
}

# ---------------------------------------------------------------- compose

dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$id" \
    --env-file env/local.env --env-file "$tmp/live.env" -f compose/compose.yaml -f compose/restore-check.yaml -f "$tmp/override.yaml" "$@"
}
# sql <클러스터> <DB> <psql 인자>...
sql() { local c=$1 d=$2; shift 2; dc exec -T -u postgres "$c-pg" psql -XAtq -v ON_ERROR_STOP=1 -d "$d" "$@"; }

make_bucket() {
  docker exec "$id-s3" sh -c 'echo "s3.bucket.create --name pg-backup" | weed shell >/dev/null 2>&1
    echo s3.bucket.list | weed shell 2>/dev/null | grep -q pg-backup'
}
backed_up() {
  local c
  for c in runtime ontology temporal; do
    dc exec -T "$c-pg-backup" sh -c '[ -e /run/bot-postgres/state/last.2 ]' || return 1
  done
}

compose_starts() {
  local name
  yq '.secrets[].keys[].env | select(. != null)' secrets.schema.yaml | while read -r name; do
    echo "$name=$(openssl rand -hex 16)"
  done >"$tmp/dotenv"
  chmod 600 "$tmp/dotenv"
  local/secrets.sh files --env "$tmp/dotenv" --out "$tmp/secrets" >/dev/null &&
    compose/tls/certs.sh issue "$tmp/secrets" >/dev/null || return 1
  mkdir "$tmp/s3"
  AK=$(cat "$tmp/secrets/postgres-backup-s3/access-key") SK=$(cat "$tmp/secrets/postgres-backup-s3/secret-key") \
    yq -n -o=json '{"identities": [{"name": "backup", "credentials": [{"accessKey": strenv(AK),
      "secretKey": strenv(SK)}], "actions": ["Admin", "Read", "Write", "List", "Tagging"]}]}' >"$tmp/s3/s3.json"
  chmod 644 "$tmp/s3/s3.json"
  cat >"$tmp/live.env" <<ENV
BOT_SECRETS_DIR=$tmp/secrets
POSTGRES_BACKUP_ENDPOINT_URL=http://s3.test:8333
POSTGRES_BACKUP_BUCKET=pg-backup
ENV
  printf 'services: {restore-check-files: {image: "%s", pull_policy: never}}\n' "$image" >"$tmp/override.yaml"
  docker run -d --name "$id-s3" -v "$tmp/s3:/conf:ro" "$(pinned seaweedfs)" \
    server -dir=/data -ip.bind=0.0.0.0 -master.volumeSizeLimitMB=100 -volume.max=50 -filer -s3 \
    -s3.port=8333 -s3.config=/conf/s3.json || return 1
  until_ok 60 make_bucket || return 1
  dc up --no-start --quiet-pull runtime-pg-backup ontology-pg-backup temporal-pg-backup restore-check &&
    docker network connect --alias s3.test "${id}_backup" "$id-s3" || return 1
  if ! dc up -d --wait --wait-timeout 180 runtime-pg-backup ontology-pg-backup temporal-pg-backup restore-check; then
    dc logs --tail 30
    return 1
  fi
  sql runtime runtime -c 'SET ROLE runtime' -f - <tools/restore-check/testdata/runtime.sql &&
    sql ontology ontology -c 'SET ROLE ontology' -f - <tools/restore-check/testdata/ontology.sql || return 1
  for name in temporal temporal_visibility; do
    sql temporal "$name" -c 'SET ROLE temporal' -c 'CREATE TABLE schema_version (version_partition int, db_name text, curr_version text)' \
      -c "INSERT INTO schema_version VALUES (0, '$name', '1.19')" || return 1
  done
  until_ok 300 backed_up || { dc logs --tail 30 runtime-pg-backup; return 1; }
}

# rehearse <클러스터> [인자]...: 결과를 $tmp/result.json에 두고 도구의 종료 코드를 돌려줌
rehearse() {
  local c=$1 code
  shift
  dc exec -T -u postgres restore-check /opt/restore-check/restore-check run -cluster "$c" "$@" >"$tmp/result.json" 2>"$tmp/run.log"
  code=$?
  cat "$tmp/result.json"
  grep -v '^{' "$tmp/run.log" | tail -n 5
  return "$code"
}
detail() { n=$1 yq -p=json '.checks[] | select(.name == strenv(n)) | .status + " " + .detail' "$tmp/result.json"; }
# found <확인 이름> <상태와 글의 정규식>
found() { [[ $(detail "$1") =~ $2 ]] || fail "$1: $(detail "$1"), 기대 $2"; }
measured() {
  local name seconds size
  read -r name seconds size < <(yq -p=json '[.cluster, .restoreSeconds, .sizeBytes] | join(" ")' "$tmp/result.json")
  [ -n "$size" ] || fail "결과에 크기가 없음" || return 1
  echo "측정: $name 복구 ${seconds}초, DB $((size / 1048576))MiB"
  yq -p=json '.checks[] | "측정:   " + .name + " " + .status + " " + .detail' "$tmp/result.json"
}
# metric <이름> <클러스터>
metric() { dc exec -T restore-check cat /var/lib/bot-metrics/restore-check.prom | sed -n "s/^bot_platform_restore_check_$1{cluster=\"$2\"} //p"; }
metric_is() { [ "$(metric "$1" "$2")" = "$3" ]; }
no_leftovers() { dc exec -T restore-check sh -c '[ ! -e /var/lib/restore-check/data ] && [ ! -e /run/restore-check/socket/.s.PGSQL.5432 ]'; }
refused() { if "$@"; then fail "성공으로 끝남: $*"; fi; }

runtime_is_restored() {
  rehearse runtime && measured || return 1
  found heartbeat '^ok ' && found runtime.rows '^ok 표 2개, 300행' && found runtime.inbox '^ok 마지막 이벤트 ' || return 1
  no_leftovers || fail "복구한 데이터가 남음" || return 1
  until_ok 90 metric_is consecutive_failures runtime-pg 0
}
# 리허설이 운영의 저장소에 새 타임라인을 남기지 않음
archive_is_untouched() {
  local files
  files=$(dc exec -T runtime-pg find /var/lib/pgbackrest/archive/runtime -type f) || return 1
  grep -q '/0000000100000000' <<<"$files" && ! grep -E '/0000000[2-9]|history' <<<"$files"
}
ontology_chain_is_verified() {
  rehearse ontology && measured && found ontology.action_log '^ok 해시 연쇄 200행' &&
    found ontology.definitions '^ok 마이그레이션 2개, 마지막 ontology 0002_history.sql'
}
temporal_databases_open() {
  rehearse temporal && measured && found temporal.schema '^ok .*1.19' && found temporal_visibility.schema '^ok .*1.19'
}

# mark_target: 지금을 목표 시각($target)으로 정하고, 그 뒤의 커밋까지 보관되기를 기다림. 그래야 목표에서 멈춤
mark_target() {
  local segment
  sleep 2
  target=$(sql runtime runtime -c "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS') || 'Z'") || return 1
  sleep 2
  "$@" || return 1
  segment=$(sql runtime runtime -c 'SELECT pg_walfile_name(pg_switch_wal())') || return 1
  until_ok 120 archived "$segment"
}
archived() { [ "$(sql runtime postgres -c "SELECT last_archived_wal >= '$1' FROM pg_stat_archiver")" = t ]; }

target_time_is_restored() {
  local target
  sql runtime runtime -c 'CREATE TABLE late (id int)' -c 'ALTER TABLE late OWNER TO runtime' -c 'INSERT INTO late SELECT generate_series(1, 5)' || return 1
  mark_target sql runtime runtime -c 'INSERT INTO late SELECT generate_series(6, 20)' || return 1
  rehearse runtime -at "$target" && measured && found runtime.rows '^none 표 3개, 305행' && found heartbeat '^ok .*목표 시각보다' || return 1
  # 사람이 시각을 정한 리허설은 기록하지 않음
  [ "$(dc exec -T restore-check cat /var/lib/restore-check/results/runtime.json | yq -p=json '.results | length')" = 1 ]
}

# 복구한 앱 DB에는 앱 역할만 들어감. 도구도 같은 규칙을 거치므로 앱 DB를 superuser로 읽을 수 없음
app_databases_refuse_superuser() {
  local out code=0
  rpg restore-check-pg restore runtime || return 1
  restored runtime runtime 'SELECT session_user, rolsuper FROM pg_roles WHERE rolname = session_user' && [ "$out" = 'runtime|f' ] &&
    restored postgres postgres 'SELECT count(*) FROM ops.heartbeat' && [ "$out" = 1 ] &&
    { ! restored postgres runtime 'SELECT 1' && [[ $out == *'no pg_hba.conf entry'* ]]; } &&
    { ! restored ontology runtime 'SELECT 1' && [[ $out == *'no pg_hba.conf entry'* ]]; } || code=1
  rpg restore-check-pg clean runtime && no_leftovers && return "$code"
}
rpg() { dc exec -T -u postgres restore-check "$@"; }
# restored <역할> <DB> <SQL>: 리허설 컨테이너의 임시 Postgres. 결과나 오류를 $out에 둠
restored() {
  out=$(rpg psql -XAtq -h /run/restore-check/socket -U "$1" -d "$2" -c "$3" 2>&1) || { echo "$out"; return 1; }
  echo "$1@$2: $out"
}

# 앱 역할이 도구가 읽는 이름으로 함수를 부르는 뷰를 만들어 둠. 함수는 superuser일 때만 파일을 남김
planted_views_are_refused() {
  local target name error
  sql runtime runtime -c 'SET ROLE runtime' -f - <<'SQL' || return 1
CREATE FUNCTION probe() RETURNS bigint LANGUAGE plpgsql AS $$
BEGIN
  COPY (SELECT 1) TO PROGRAM 'cat >/dev/shm/restore-check-probe';
  RETURN 1;
EXCEPTION WHEN insufficient_privilege THEN
  RETURN 1;
END $$;
ALTER TABLE inbox RENAME TO real_inbox;
CREATE VIEW inbox AS SELECT now() + probe() * interval '0' AS received_at;
CREATE VIEW action_log_head AS SELECT probe() AS seq, ''::bytea AS hash;
CREATE VIEW schema_version AS SELECT current_database()::text AS db_name, probe()::text AS curr_version;
CREATE SCHEMA bot_migrate;
CREATE VIEW bot_migrate.history AS SELECT 'runtime' AS service, 1 AS version, probe()::text AS name, '' AS sha256;
SQL
  # 함수가 superuser로 실행되면 파일이 생기는지 먼저 봄
  sql runtime runtime -c 'SELECT max(received_at) FROM inbox' && dc exec -T runtime-pg test -e /dev/shm/restore-check-probe || return 1
  mark_target sql runtime runtime -c 'SET ROLE runtime' -c 'DROP VIEW inbox, action_log_head, schema_version' \
    -c 'DROP SCHEMA bot_migrate CASCADE' -c 'DROP FUNCTION probe' -c 'ALTER TABLE real_inbox RENAME TO inbox' || return 1
  refused rehearse runtime -at "$target" || return 1
  error=$(yq -p=json .error "$tmp/result.json")
  for name in public.inbox public.action_log_head public.schema_version bot_migrate.history; do
    [[ $error == *"$name: 일반 표가 아님(relkind v)"* ]] || fail "$name의 뷰를 거부하지 않음" || return 1
  done
  dc exec -T restore-check test ! -e /dev/shm/restore-check-probe || fail "뷰의 함수가 superuser로 실행됨" || return 1
  no_leftovers
}

# 기준을 읽은 직후 표를 비움. 통계에 남지 않는 삭제라 복구한 행 수가 범위를 벗어남
missing_rows_fail() {
  local pid
  sql runtime runtime -c 'CREATE TABLE victim AS SELECT generate_series(1, 50) AS id' -c 'ALTER TABLE victim OWNER TO runtime' || return 1
  dc exec -T -u postgres restore-check /opt/restore-check/restore-check run -cluster runtime >"$tmp/result.json" 2>"$tmp/run.log" &
  pid=$!
  until_ok 60 grep -q '기준을 읽음' "$tmp/run.log" || return 1
  sql runtime runtime -c 'TRUNCATE victim' -c 'SELECT pg_switch_wal()' >/dev/null || return 1
  refused wait "$pid" || return 1
  cat "$tmp/result.json"
  found runtime.rows '^fail public.victim: 0행, 기대 50$' && no_leftovers && until_ok 90 metric_is consecutive_failures runtime-pg 1
}

broken_chain_fails_and_counts() {
  sql ontology ontology -c "UPDATE action_log SET kind = 'proposal:close_issue' WHERE seq = 100" || return 1
  refused rehearse ontology && found ontology.action_log '^fail 100번: 내용으로 계산한 해시와 다름$' &&
    until_ok 90 metric_is consecutive_failures ontology-pg 1 || return 1
  sql ontology ontology -c 'DELETE FROM action_log WHERE seq = 100' || return 1
  refused rehearse ontology && found ontology.action_log '^fail 101번: 앞 행이 99번$' &&
    until_ok 90 metric_is consecutive_failures ontology-pg 2
}

old_heartbeat_fails() {
  dc stop runtime-pg-backup || return 1
  sql runtime postgres -c "UPDATE ops.heartbeat SET at = clock_timestamp() - interval '6 minutes'" || return 1
  sql runtime runtime -c 'SELECT pg_switch_wal()' >/dev/null
  refused rehearse runtime && found heartbeat '^fail .*상한 300초' && until_ok 90 metric_is consecutive_failures runtime-pg 2 || return 1
  dc start runtime-pg-backup
}

# 예정 시각을 놓친 기록을 두고 다시 띄우면 스스로 한 번 실행하고, 성공하면 연속 실패가 0으로 돌아감
missed_schedule_runs_by_itself() {
  local before
  until_ok 60 fresh_heartbeat || return 1
  dc stop restore-check || return 1
  dc run --rm -T --no-deps --entrypoint bash restore-check -c '
    cd /var/lib/restore-check/results && for f in *.json; do
      sed -i -E "s/\"(since|started)\": \"[^\"]*\"/\"\1\": \"$(date -u +%FT%TZ)\"/" "$f"; done
    sed -i -E "1,/\"finished\"/s/\"(since|started|finished)\": \"[^\"]*\"/\"\1\": \"2020-01-01T00:00:00Z\"/" runtime.json' || return 1
  before=$(date -u +%FT%TZ)
  dc start restore-check || return 1
  if ! until_ok 300 metric_is consecutive_failures runtime-pg 0; then
    dc logs --tail 30 restore-check
    return 1
  fi
  dc exec -T restore-check cat /var/lib/restore-check/results/runtime.json >"$tmp/state.json" || return 1
  if [[ $(yq -p=json '.results[0].started' "$tmp/state.json") < $before ]] || [ "$(yq -p=json '.results[0].ok' "$tmp/state.json")" != true ]; then
    cat "$tmp/state.json"
    return 1
  fi
}
fresh_heartbeat() { [ "$(sql runtime postgres -c "SELECT at > clock_timestamp() - interval '30 seconds' FROM ops.heartbeat")" = t ]; }

# 도중에 죽으면 다시 떠서 실패로 세고 남은 데이터를 지움.
# 남은 postmaster.pid의 번호를 다시 뜬 도구가 쓰는 경우. 그 번호로 멈추면 자기를 죽이고 재시작을 되풀이함
killed_rehearsal_counts_as_failure() {
  local pid
  pid=$(dc exec -T restore-check bash -c 'cd /proc && grep -lsx restore-check [0-9]*/comm | cut -d/ -f1') && [ -n "$pid" ] || return 1
  dc exec -T -u postgres restore-check /opt/restore-check/restore-check run -cluster runtime >/dev/null 2>"$tmp/run.log" &
  until_ok 120 dc exec -T restore-check test -d /var/lib/restore-check/data || return 1
  dc kill restore-check || return 1
  wait
  dc run --rm -T --no-deps --entrypoint bash restore-check -c \
    "printf '%s\n' $pid /var/lib/restore-check/data >/var/lib/restore-check/data/postmaster.pid" && dc start restore-check || return 1
  if ! until_ok 90 metric_is consecutive_failures runtime-pg 1; then
    dc logs --tail 30 restore-check
    return 1
  fi
  no_leftovers && [ "$(docker inspect -f '{{.RestartCount}}' "$(dc ps -q restore-check)")" = 0 ] &&
    dc exec -T restore-check cat /var/lib/restore-check/results/runtime.json | grep -q '끝나기 전에 프로세스가 멈춤'
}

# 운영 DB에는 읽기 전용 세션으로만 붙음
production_session_is_read_only() {
  local out
  out=$(sql runtime postgres -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'restore-check'") && [ "$out" = 0 ] || return 1
  ! dc logs --no-log-prefix runtime-pg 2>&1 | grep 'runtime@runtime' | grep -E 'AUDIT|ERROR'
}

# ---------------------------------------------------------------- kind

pg=runtime-pg
db=runtime
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# shellcheck source=tests/lib/cnpg-backup.sh
. tests/lib/cnpg-backup.sh

kr() { kubectl -n "$rehearsal" "$@"; }
ksql() { k exec "$pg-1" -c postgres -- psql -qXAt -v ON_ERROR_STOP=1 -d "$db" -c "$1"; }

kind_starts() {
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=restore-check-$$
  kind create cluster --name "$kind_name" --image "$node_image" --wait 180s || return 1
  preload_images cloudnative-pg plugin-barman-cloud plugin-barman-cloud-sidecar postgresql seaweedfs || return 1
  kind load docker-image --name "$kind_name" "$image" && install_cert_manager || return 1
  kubectl create namespace "$ns" >/dev/null && apply_secrets || return 1

  # 1단계(운영자와 정책)에서 백업과 상관없는 것은 뺌. 네임스페이스가 둘이라 -n을 주지 않음
  render "$tmp/all.yaml" "${local_values[@]}" --set tags.data=false || return 1
  yq 'select(.metadata.name | test("clickhouse|egress-|edge-") | not)' "$tmp/all.yaml" >"$tmp/operators.yaml"
  kubectl config set-context --current --namespace "$ns" >/dev/null
  kubectl apply --server-side -f "$tmp/operators.yaml" >/dev/null || return 1
  k rollout status deployment/bot-platform-cloudnative-pg --timeout=180s &&
    k rollout status deployment/bot-platform-plugin-barman-cloud --timeout=180s && apply_object_store || return 1

  render "$tmp/all.yaml" "${local_values[@]}" || return 1
  p=$pg img=$image yq 'select(.metadata.name == strenv(p) or .metadata.name == strenv(p) + "-remote" or .metadata.name == strenv(p) + "-heartbeat"
      or .metadata.name == "restore-check" or .metadata.namespace == "bot-platform-restore-check")
    | with(select(.kind == "Deployment" and .metadata.name == "restore-check").spec.template.spec;
        .containers[0].image = strenv(img) | .containers[0].imagePullPolicy = "Never"
        # 띄우지 않은 클러스터의 Secret
        | (.volumes[] | select(.name == "postgres") | .projected.sources[].secret.optional) = true)' "$tmp/all.yaml" >"$tmp/postgres.yaml"
  p=$pg yq 'select((.kind == "Certificate" or .kind == "Issuer") and (.metadata.name | test("^" + strenv(p))))' "$tmp/all.yaml" >"$tmp/certs.yaml"
  k apply -f "$tmp/certs.yaml" && certificates_ready || return 1
  wait_until 60 "Postgres 적용" kubectl apply -f "$tmp/postgres.yaml" || return 1
  k wait "cluster/$pg" --for=condition=Ready --timeout=300s &&
    k rollout status deployment/restore-check --timeout=180s || return 1
  k exec -i "$pg-1" -c postgres -- psql -qXAt -v ON_ERROR_STOP=1 -d "$db" -c 'SET ROLE runtime' -f - <tools/restore-check/testdata/runtime.sql &&
    k wait "cluster/$pg" --for=condition=ContinuousArchiving --timeout=180s && wait_until 300 "첫 기본 백업" backup_completed
}
backup_completed() { [ "$(k get backup -l "cnpg.io/scheduled-backup=$pg-remote" -o jsonpath='{.items[0].status.phase}')" = completed ]; }

rehearse_kind() {
  local code
  k exec deployment/restore-check -- /restore-check run -cluster runtime >"$tmp/result.json" 2>"$tmp/run.log"
  code=$?
  cat "$tmp/result.json"
  tail -n 5 "$tmp/run.log"
  return "$code"
}

kind_restores_into_other_namespace() {
  local uid
  uid=$(k get cluster "$pg" -o jsonpath='{.metadata.uid}')
  rehearse_kind && measured && found heartbeat '^ok ' && found runtime.rows '^ok 표 2개, 300행' && found runtime.inbox '^ok ' || return 1
  [ "$(k get cluster "$pg" -o jsonpath='{.metadata.uid}')" = "$uid" ] && [ "$(ksql 'SELECT count(*) FROM inbox')" = 300 ]
}
# 복구한 클러스터, 볼륨, 저장소의 자격 증명이 남지 않음
kind_leaves_nothing() {
  local left
  left=$(kr get clusters.postgresql.cnpg.io,pods,pvc -o name; kr get secret postgres-backup-s3 --ignore-not-found -o name)
  [ -z "$left" ] || fail "남은 것: $left"
}
kind_account_cannot_touch_production() {
  local account=system:serviceaccount:$ns:restore-check verb what
  for what in clusters.postgresql.cnpg.io secrets pods persistentvolumeclaims; do
    for verb in get create delete patch; do
      [ "$(k auth can-i "$verb" "$what" --as "$account" 2>/dev/null)" = no ] || { echo "$ns에서 $verb $what 가능"; return 1; }
    done
  done
  [ "$(kr auth can-i create clusters.postgresql.cnpg.io --as "$account")" = yes ]
}
kind_results_reach_metrics() {
  kr get configmap restore-check-results -o jsonpath='{.data.runtime}' | yq -p=json '.failures == 0 and .results[0].ok' | grep -qx true || return 1
  k port-forward deployment/restore-check 18080:8080 >/dev/null 2>&1 &
  local pid=$! code
  until_ok 90 kind_metric 'bot_platform_restore_check_duration_seconds{cluster="runtime-pg"} '
  code=$?
  kill "$pid"
  return "$code"
}
kind_metric() { python3 -c 'import sys, urllib.request; sys.exit(sys.argv[1] not in urllib.request.urlopen("http://127.0.0.1:18080/metrics", timeout=5).read().decode())' "$1" 2>/dev/null; }

diagnose() {
  echo "--- 진단"
  kubectl get cluster,pods,pvc,jobs -A -o wide
  kr get events --sort-by=.lastTimestamp | tail -n 20
  k logs deployment/restore-check --tail=30
  k logs -l app.kubernetes.io/name=cloudnative-pg --tail=20
  k logs -l app.kubernetes.io/name=plugin-barman-cloud --tail=20
  kr logs -l "cnpg.io/cluster=$pg-rehearsal" --all-containers --prefix --tail=30
  k logs "$pg-1" -c plugin-barman-cloud --tail=15
  k get backup -o wide
}

if [ "$mode" = all ] || [ "$mode" = static ]; then
  step renders_both_targets
  step nothing_without_image
  step no_permission_in_production
  step manifests_only_read_the_archive
  step targets_agree
  step standby_does_not_rehearse
  step external_store_is_reachable
  step schema_rejects_bad_schedule
  step compose_does_not_mount_production
  step compose_config_label_is_current
fi
[ "$mode" = static ] || step build_image
if [ "$mode" = all ] || [ "$mode" = compose ]; then
  step compose_starts
  step runtime_is_restored
  step archive_is_untouched
  step ontology_chain_is_verified
  step temporal_databases_open
  step target_time_is_restored
  step app_databases_refuse_superuser
  step planted_views_are_refused
  step missing_rows_fail
  step broken_chain_fails_and_counts
  step old_heartbeat_fails
  step missed_schedule_runs_by_itself
  step killed_rehearsal_counts_as_failure
  step production_session_is_read_only
fi
if [ "$mode" = all ] || [ "$mode" = kind ]; then
  step kind_starts
  step kind_restores_into_other_namespace
  step kind_leaves_nothing
  step kind_account_cannot_touch_production
  step kind_results_reach_metrics
fi
echo "${ran}개 실행, 0개 실패"
