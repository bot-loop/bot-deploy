#!/usr/bin/env bash
# compose/의 temporal-pg와 Temporal을 새로 띄워 persistence 부하 테스트를 하고 ADR-0005의 문턱을 판정
# 사용법: loadtest/temporal/persistence/run.sh [--smoke] [--data <빈 폴더>] [--env <파일>] [--shards <수>]
#   --smoke  개인 맥 자원으로 짧게 돌려 도구를 확인. 문턱은 판정하지 않음
#   --data   DB 볼륨을 둘 폴더. 운영에서 temporal-pg가 쓸 디스크여야 판정함. 끝나면 비움
#   --env    TEMPORAL_*의 CPU·메모리·shared_buffers를 덮어쓸 파일. 수직 확장 뒤 다시 측정할 때 씀
#   --shards history shard 수. 없으면 compose/의 값. loadtest/temporal/shards/run.sh가 씀
# 결과는 out/temporal-persistence/<시각>/에 남고 컨테이너·네트워크·볼륨은 지움. docker, go, openssl, yq가 필요함
# A && B || fail은 둘 중 하나라도 실패하면 fail
# shellcheck disable=SC2015
set -euo pipefail

usage() { sed -n 's/^# 사용법: /사용법: /p' "$0" >&2; exit 2; }
die() { echo "$*" >&2; exit 2; }

smoke='' data='' extra='' shards=''
while [ $# -gt 0 ]; do
  case $1 in
    --smoke) smoke=1 ;;
    --data | --env | --shards)
      [ $# -ge 2 ] || usage
      case $1 in
        --data) data=$2 ;;
        --env) extra=$2 ;;
        *) shards=$2 ;;
      esac
      shift
      ;;
    *) usage ;;
  esac
  shift
done
if [ -n "$data" ]; then
  [ -d "$data" ] || die "폴더가 아님: $data"
  data=$(cd "$data" && pwd)
  [ -z "$(ls -A "$data")" ] || die "비어 있지 않음: $data"
fi
if [ -n "$extra" ]; then
  [ -f "$extra" ] || die "파일이 없음: $extra"
  extra=$(cd "$(dirname "$extra")" && pwd)/$(basename "$extra")
fi
[[ $shards =~ ^([1-9][0-9]*)?$ ]] || die "shard 수가 아님: $shards"
cd "$(dirname "$0")/../../.."

for tool in docker go openssl yq; do
  command -v "$tool" >/dev/null || die "${tool} 없음"
done

# ADR-0005의 예상 피크는 초당 208 액션, 3배는 625. 시작 간격의 흔들림 때문에 5% 더 검
actions=656 warmup=2m window=10m sizes=env/company.env
if [ -n "$smoke" ]; then
  actions=30 warmup=10s window=30s sizes=env/local.env
fi

id=bot-tp-persist-$$
load=$id-load
# 맥의 VM은 홈 폴더만 공유하므로 저장소 안(git 밖)에 둠
work=$PWD/out/$id
result=out/temporal-persistence/$(date +%Y%m%dT%H%M%S)-$$
sampler=''
mkdir -p "$work" "$result"

dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$id" \
    --env-file env/local.env --env-file "$work/run.env" -f compose/compose.yaml ${shards:+-f "$work/shards.yaml"} "$@"
}
image() { n=$1 yq '.images[] | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
sql() { dc exec -T -u postgres temporal-pg psql -XAtq -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
fail() {
  echo "$*" >&2
  return 1
}

cleanup() {
  local rc=$?
  [ -z "$sampler" ] || kill "$sampler" 2>/dev/null || true
  if [ "$rc" -ne 0 ] && [ -f "$work/run.env" ]; then
    dc logs --no-color --tail 200 >"$result/compose.log" 2>&1 || true
    echo "실패. 로그: $result" >&2
  fi
  docker rm -f "$load" >/dev/null 2>&1 || true
  [ ! -f "$work/run.env" ] || dc down -v --timeout 0 >/dev/null 2>&1 || true
  # DB 파일의 소유자는 컨테이너의 postgres
  [ -z "$data" ] || docker run --rm --network none -v "$data:/data" "$(image busybox)" \
    sh -c 'rm -rf /data/db /data/wal' || echo "비우지 못함: $data" >&2
  rm -rf "${work:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

prepare() {
  local name
  yq -r '.secrets[].keys[] | .env // ""' secrets.schema.yaml | grep . | while read -r name; do
    printf '%s=%s\n' "$name" "$(openssl rand -hex 16)"
  done >"$work/dotenv"
  chmod 600 "$work/dotenv"
  local/secrets.sh files --env "$work/dotenv" --out "$work/secrets" >/dev/null
  compose/tls/certs.sh issue "$work/secrets" >/dev/null
  # secrets-owner가 소유자를 바꾸므로 부하 쪽은 사본을 씀
  mkdir "$work/client"
  # 네임스페이스 등록, 시작, 폴링을 한 접속으로 함. 이 스택 안에서만 쓰는 시스템 권한
  cp "$work"/secrets/temporal-worker-tls/{tls.crt,tls.key,ca.crt} "$work/client/"
  chmod 644 "$work"/client/*

  # 파일에 운영 DB의 경로가 있어도 따라가지 않게 자원 상한만 가져옴
  grep -hE '^TEMPORAL_(PG_)?(CPUS|MEMORY|SHARED_BUFFERS)=' "$sizes" ${extra:+"$extra"} |
    awk -F= '{ last[$1] = $0 } END { for (key in last) print last[key] }' | sort >"$work/sizes.env"
  {
    cat "$work/sizes.env"
    echo "BOT_SECRETS_DIR=$work/secrets"
    echo PG_INIT=allow
    if [ -n "$data" ]; then
      mkdir "$data/db" "$data/wal"
      echo "TEMPORAL_PG_DATA=$data/db"
      echo "TEMPORAL_PG_WAL=$data/wal"
    fi
  } >"$work/run.env"

  CGO_ENABLED=0 go build -o "$work/report" ./loadtest/temporal/persistence
  CGO_ENABLED=0 GOOS=linux GOARCH=$(docker version -f '{{.Server.Arch}}') \
    go build -o "$work/client/persistence" ./loadtest/temporal/persistence
}

# DB 컨테이너의 누적 CPU 시간. 부하 쪽과 시각을 맞추려고 커널의 가동 시간을 씀
sample_cpu() {
  # shellcheck disable=SC2016
  docker exec "$1" sh -c 'while read -r up _ </proc/uptime; do
    while read -r key value; do [ "$key" != usage_usec ] || echo "$up $value"; done </sys/fs/cgroup/cpu.stat
    sleep 5
  done'
}

# configs의 내용은 일부만 덮어쓸 수 없어 compose/의 것을 옮기고 shard 수만 바꿈
set_shards() {
  {
    printf 'configs:\n  temporal-config:\n    content: |\n'
    yq '.configs.temporal-config.content' compose/data.yaml |
      sed -E "s/^( *numHistoryShards: ).*/\1$1/; s/^/      /"
  } >"$work/shards.yaml"
  grep -q "numHistoryShards: $1\$" "$work/shards.yaml" || fail 'compose/에 numHistoryShards가 없음'
}

run_load() {
  docker run --rm --name "$load" --network "${id}_app" --user 1000 --cap-drop ALL --security-opt no-new-privileges:true \
    -v "$work/client:/load:ro" "$(image busybox)" /load/persistence load \
    -address bot-platform-temporal-frontend:7233 -server-name temporal-frontend -tls /load \
    -metrics http://bot-platform-temporal-frontend:9090/metrics \
    -actions "$actions" -warmup "$warmup" -window "$window" -shards "${shards:-0}"
}

# 이미 만든 DB에 shard 수가 다른 서버를 붙이면 부하를 거부하는지
refuses_other_shards() {
  local made=$shards
  shards=$((made * 2))
  set_shards "$shards"
  dc up -d --wait --wait-timeout 300 temporal >"$work/up" 2>&1 || { cat "$work/up" >&2; return 1; }
  if run_load >"$work/refused" 2>&1; then
    fail "shard ${made}개로 만든 DB에 ${shards}개로 부하를 걺"
  fi
  grep -qF "DB의 history shard 수가 $made." "$work/refused" || { cat "$work/refused" >&2; return 1; }
}

# 두 저장소의 표가 서로의 DB에 없고 실행 기록이 제자리에 있는지
stores_are_separate() {
  local completed
  completed=$(yq -p json -o yaml '.executions_completed' "$result/measurement.json")
  [ "$(sql temporal "SELECT to_regclass('executions') IS NOT NULL AND to_regclass('executions_visibility') IS NULL")" = t ] &&
    [ "$(sql temporal_visibility "SELECT to_regclass('executions_visibility') IS NOT NULL AND to_regclass('executions') IS NULL")" = t ] &&
    [ "$(sql temporal 'SELECT count(*) FROM history_node')" -gt "$completed" ] &&
    [ "$(sql temporal_visibility 'SELECT count(*) FROM executions_visibility')" -ge "$completed" ] ||
    fail '기록과 visibility가 다른 DB에 나뉘어 있지 않음'
}

prepare
[ -z "$shards" ] || set_shards "$shards"
echo "기동"
dc up -d --quiet-pull --wait --wait-timeout 300 temporal temporal-pg-backup >"$work/up" 2>&1 || { cat "$work/up" >&2; exit 1; }
db=$(dc ps -q temporal-pg)
cpus=$(docker exec "$db" awk '$1 != "max" { print $1 / $2 }' /sys/fs/cgroup/cpu.max)
[ -n "$cpus" ] || fail 'temporal-pg에 CPU 상한이 없음'

echo "부하: 초당 $actions 액션, 준비 $warmup, 측정 $window"
sample_cpu "$db" >"$result/cpu.txt" &
sampler=$!
run_load >"$result/measurement.json" 2>"$result/load.log" ||
  { cat "$result/load.log" >&2; exit 1; }
kill "$sampler" 2>/dev/null || true
sampler=''
dc exec -T temporal wget -qO- http://127.0.0.1:9090/metrics >"$result/metrics.txt"
stores_are_separate

holds=()
[ -z "$smoke" ] || holds+=(-hold '짧은 확인용 실행(--smoke)')
[ "$(uname -s)" = Linux ] || holds+=(-hold '사내 서버가 아닌 개인 기기의 VM에서 실행함')
[ -n "$data" ] || holds+=(-hold '운영 DB가 쓸 디스크를 --data로 주지 않음')
{
  "$work/report" report -measurement "$result/measurement.json" -cpu "$result/cpu.txt" -cpus "$cpus" \
    -summary "$result/summary.json" ${holds[@]+"${holds[@]}"}
  printf '\n구성: %s, 호스트 %s코어\n\n' "$(git rev-parse --short HEAD)" "$(docker info -f '{{.NCPU}}')"
  sed 's/^/- /' "$work/sizes.env"
} >"$result/report.md"
cat "$result/report.md"

if [ -n "$smoke" ]; then
  yq -p json -o yaml -e '.start_failures == 0 and .executions_started > 0 and
    .executions_completed == .executions_started' "$result/measurement.json" >/dev/null ||
    fail '스모크 부하를 처리하지 못함'
  grep -qx '판정: 판정 보류' "$result/report.md" || fail '스모크가 문턱을 판정함'
  [ -z "$shards" ] || refuses_other_shards
fi
echo "결과: $result"
