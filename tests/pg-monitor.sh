#!/usr/bin/env bash
# Postgres 지표 수집과 경보 검사. 설명은 docs/design/postgres.md 「모니터링과 경보」
# 사용법: tests/pg-monitor.sh [static|live]
#   인자 없음  전부
#   static     규칙 테스트, 설정 문법, Helm과 Compose와 대시보드의 대조. promtool과 amtool이 없으면 docker로 돌림
#   live       Compose로 runtime-pg와 수집 쪽을 띄워 지표 이름, exporter의 권한, 경보, 웹훅까지 확인하고 나머지 Postgres 셋을 더 띄움. 만든 것은 끝나면 지움
# 테스트 함수는 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

mode=${1:-all}
case $mode in
  all) tools="helm yq python3 docker openssl" ;;
  static) tools="helm yq python3" ;;
  live) tools="yq docker openssl" ;;
  *) echo "사용법: tests/pg-monitor.sh [static|live]" >&2; exit 2 ;;
esac
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

# 맥의 VM은 홈 폴더만 공유하므로 저장소 안(git 밖)에 둠
id=pgmonitor$$
tmp=$PWD/out/$id
mkdir -p "$tmp/rules"

dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$id" \
    --env-file env/local.env --env-file "$tmp/live.env" -f compose/compose.yaml "$@"
}
cleanup() {
  docker rm -fv "$id-webhook" "$id-webhook-none" >/dev/null 2>&1
  [ ! -e "$tmp/live.env" ] || dc down -v --timeout 1 >/dev/null 2>&1
  # 리눅스에서는 컨테이너의 root가 비밀값 파일의 소유자를 바꿔 둠
  rm -rf "${tmp:?}" 2>/dev/null ||
    docker run --rm --network none -v "$PWD/out:/out" "$(image busybox)" rm -rf "/out/$id"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

image() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }

# prom_tool <promtool|amtool> <인자>...: 경로는 저장소 기준
prom_tool() {
  local tool=$1 from=prometheus
  shift
  if command -v "$tool" >/dev/null; then "$tool" "$@"; return; fi
  [ "$tool" = promtool ] || from=alertmanager
  docker run --rm --network none -v "$PWD:/repo:ro" -w /repo --entrypoint "$tool" "$(image $from)" "$@"
}

ran=0 failed=0
run() {
  ran=$((ran + 1))
  if "$1" >"$tmp/log" 2>&1; then
    echo "ok $1"
  else
    echo "FAIL $1"
    sed 's/^/    /' "$tmp/log"
    failed=$((failed + 1))
  fi
}

# ---------------------------------------------------------------- static

rules_pass_their_tests() {
  prom_tool promtool check rules --lint=all --lint-fatal alerts/postgres.yaml alerts/capacity.yaml &&
    prom_tool promtool test rules alerts/tests/postgres_test.yaml alerts/tests/capacity_test.yaml
}

# 경보마다 울리는 경우와 울리지 않는 경우가 하나 이상
every_alert_has_both_cases() { both_cases postgres && both_cases capacity; }
# both_cases <규칙 파일 이름>
both_cases() {
  yq -o=json . "alerts/$1.yaml" >"$tmp/rules.json" && yq -o=json . "alerts/tests/$1_test.yaml" >"$tmp/tests.json" &&
    PYTHONUTF8=1 python3 - "$tmp/rules.json" "$tmp/tests.json" <<'PY'
import json
import sys

rules, tests = (json.load(open(p, encoding="utf-8")) for p in sys.argv[1:])
alerts = {r["alert"] for g in rules["groups"] for r in g["rules"] if "alert" in r}
fires, quiet = set(), set()
for t in tests["tests"]:
    for c in t.get("alert_rule_test", []):
        (fires if c["exp_alerts"] else quiet).add(c["alertname"])
missing = [f"울리는 사례 없음: {a}" for a in sorted(alerts - fires)]
missing += [f"울리지 않는 사례 없음: {a}" for a in sorted(alerts - quiet)]
missing += [f"규칙에 없는 경보: {a}" for a in sorted((fires | quiet) - alerts)]
print("\n".join(missing) or f"경보 {len(alerts)}개")
sys.exit(1 if missing else 0)
PY
}

render_helm() {
  helm template bot-platform charts/bot-platform -n bot-platform -f values-local.yaml 2>"$tmp/helm.err" >"$tmp/helm.yaml" ||
    { cat "$tmp/helm.err"; return 1; }
}
# config_map <이름> <키>
config_map() { n=$1 k=$2 yq 'select(.kind == "ConfigMap" and .metadata.name == strenv(n)) | .data[strenv(k)]' "$tmp/helm.yaml"; }

helm_reads_the_same_rules_and_routes() {
  render_helm || return 1
  # yq가 끝에 줄바꿈을 하나 더 붙임
  diff <(cat alerts/postgres.yaml; echo) <(config_map bot-platform-postgres-alerts postgres.yaml) &&
    diff <(cat alerts/capacity.yaml; echo) <(config_map bot-platform-postgres-alerts capacity.yaml) &&
    diff <(cat alerts/alertmanager.yaml; echo) <(config_map alertmanager alertmanager.yaml) &&
    diff <(cat charts/bot-platform/templates/pg-monitor/_alertmanager.sh.tpl; echo) <(config_map alertmanager alertmanager.sh)
}

configs_are_valid() {
  config_map prometheus prometheus.yaml >"$tmp/helm-prometheus.yaml"
  cp compose/monitor/prometheus.yaml "$tmp/compose-prometheus.yaml"
  local target
  for target in helm compose; do
    prom_tool promtool check config --syntax-only "out/$id/$target-prometheus.yaml" || return 1
  done
  prom_tool amtool check-config alerts/alertmanager.yaml
}

# 두 대상의 수집 간격, 보관 기간, 알림을 보내는 곳이 같음
prometheus_settings_match() {
  diff <(yq -o=json 'del(.scrape_configs)' "$tmp/helm-prometheus.yaml") \
    <(yq -o=json 'del(.scrape_configs)' "$tmp/compose-prometheus.yaml")
}

# 규칙에 적은 클러스터, 차트의 클러스터, Compose가 모으는 대상이 같음
clusters_match() {
  yq '.groups[].rules[] | select(.record == "pg:cluster:expected") | .labels.cluster' alerts/postgres.yaml | sort >"$tmp/expected"
  [ -s "$tmp/expected" ] &&
    diff "$tmp/expected" <(yq '.postgres.clusters | keys | .[] + "-pg"' charts/bot-platform/values.yaml | sort) &&
    diff "$tmp/expected" <(yq '.scrape_configs[] | select(.job_name == "postgres") | .static_configs[].labels.cluster' \
      "$tmp/compose-prometheus.yaml" | sort)
}

pages_repeat_sooner_than_tickets() {
  [ "$(prom_tool amtool config routes test --config.file=alerts/alertmanager.yaml severity=page)" = slack ] &&
    [ "$(prom_tool amtool config routes test --config.file=alerts/alertmanager.yaml severity=ticket)" = slack ] &&
    [ "$(yq '.route.routes[] | select(.matchers[] == "severity=\"page\"") | .repeat_interval' alerts/alertmanager.yaml)" = 1h ] &&
    [ "$(yq '.route.repeat_interval' alerts/alertmanager.yaml)" = 24h ]
}

dashboard_reads_recorded_names() {
  config_map bot-platform-postgres-dashboard postgres.json >"$tmp/dashboard.json"
  yq -p=json '.panels[].targets[].expr' "$tmp/dashboard.json" | grep -oE 'pg:[a-z_:]+' | sort -u >"$tmp/shown"
  yq -N '.groups[].rules[].record // ""' alerts/postgres.yaml alerts/capacity.yaml | grep . | sort -u >"$tmp/recorded"
  [ -s "$tmp/shown" ] || { echo "대시보드에 식이 없음"; return 1; }
  [ -z "$(comm -23 "$tmp/shown" "$tmp/recorded")" ] ||
    { echo "기록 규칙에 없는 이름:"; comm -23 "$tmp/shown" "$tmp/recorded"; return 1; }
}

# ---------------------------------------------------------------- live

# until_ok <초> <명령>...
until_ok() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || { echo "시간 안에 되지 않음: $*"; return 1; }
    sleep 2
  done
}
query() { dc exec -T prometheus promtool query instant http://127.0.0.1:9090 "$1" 2>&1; }
has() { [ -n "$(query "$1")" ]; }
lacks() { [ -z "$(query "$1")" ]; }
firing() { has "ALERTS{alertname=\"$1\",cluster=\"$2\",alertstate=\"firing\"}"; }

# 웹훅을 받는 곳. egress-obs라는 이름으로 프록시 자리에 앉아 요청 본문을 로그에 남김
webhook_starts() {
  cat >"$tmp/sink.sh" <<'SINK'
length=0
while read -r line; do
  line=${line%?}
  [ -n "$line" ] || break
  case $line in [Cc]ontent-[Ll]ength:*) length=${line#*: } ;; esac
done
{ head -c "$length"; echo; } >&2
printf 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'
SINK
  docker run -d --name "$id-webhook" --network "${id}_egress-obs" --network-alias egress-obs \
    -v "$tmp/sink.sh:/sink.sh:ro" "$(image busybox)" nc -lk -p 3128 -e /bin/sh /sink.sh
}
received() { docker logs "$id-webhook" 2>&1 | grep -F "$1" | grep -qF "$2"; }

starts_without_other_postgres() {
  local name
  yq '.secrets[].keys[].env | select(. != null)' secrets.schema.yaml | while read -r name; do
    echo "$name=$(openssl rand -hex 32)"
  done | sed 's|^OBS_ALERT_WEBHOOK_URL=.*|OBS_ALERT_WEBHOOK_URL=http://hooks.test/services|' >"$tmp/dotenv"
  chmod 600 "$tmp/dotenv"
  local/secrets.sh files --env "$tmp/dotenv" --out "$tmp/secrets" >/dev/null &&
    compose/tls/certs.sh issue "$tmp/secrets" >/dev/null || return 1
  echo "BOT_SECRETS_DIR=$tmp/secrets" >"$tmp/live.env"
  dc up --no-start --quiet-pull alertmanager && webhook_starts || return 1
  dc up -d --wait --wait-timeout 180 --quiet-pull runtime-pg-backup runtime-pg-exporter node-exporter prometheus alertmanager ||
    { dc logs --tail 30; return 1; }
}

# 규칙이 읽는 이름을 postgres_exporter, node_exporter, 백업 컨테이너가 실제로 내는지. 대기 서버에만 있는 이름은 뺌
rule_metrics_are_exported() {
  local name names missing=
  until_ok 180 has 'bot_platform_pg_last_backup_timestamp_seconds > 0' || return 1
  names=$(grep -ohE '\b(bot_platform_pg|pg|node_filesystem)_[a-z_]+' alerts/postgres.yaml alerts/capacity.yaml | sort -u)
  [ -n "$names" ] || return 1
  for name in $names; do
    [ "$name" != bot_platform_pg_wal_receiver_up ] || continue
    has "$name" || missing="$missing $name"
  done
  [ -z "$missing" ] || { echo "내지 않는 지표:$missing"; return 1; }
}

common_names_have_values() { cluster_has_values runtime; }
# cluster_has_values <이름>
cluster_has_values() {
  local c=$1-pg expr
  for expr in "pg:instance:primary{cluster=\"$c\",instance=\"$c\"} == 1" \
    "pg:instance:connections_ratio{cluster=\"$c\"} > 0" \
    "pg:instance:wal_archive_age_seconds{cluster=\"$c\"} >= 0" \
    "pg:cluster:last_backup_timestamp_seconds{cluster=\"$c\",repo=\"1\"} > 0" \
    "pg:cluster:sync_required{cluster=\"$c\",standbys=\"1\"} == 0" \
    "pg:cluster:xid_age{cluster=\"$c\"} > 0" \
    "pg:volume:used_ratio{cluster=\"$c\",volume=\"data\"} > 0 < 1" \
    "pg:volume:used_ratio{cluster=\"$c\",volume=\"wal\"} > 0 < 1" \
    'pg:volume:used_ratio{cluster="postgres-backup",volume="data"} > 0 < 1' \
    "pg:volume:used_bytes{cluster=\"$c\",volume=\"data\"} > 0" \
    "pg:volume:available_bytes{cluster=\"$c\",volume=\"wal\"} > 0"; do
    until_ok 300 has "$expr" || return 1
  done
  until_ok 60 collectors_succeed "$1"
}
# collectors_succeed <이름>: exporter의 수집 항목이 지금 모두 성공함. Prometheus에는 앞 주기의 값이 남아 있을 수 있어 exporter에서 읽음
collectors_succeed() {
  local results
  results=$(dc exec -T "$1-pg-exporter" wget -q -O - http://127.0.0.1:9187/metrics | grep '^pg_scrape_collector_success{')
  [ -n "$results" ] && ! grep -v ' 1$' <<<"$results"
}

# as_exporter <이름> <접속 문자열에 덧붙일 것> <psql 인자>...: exporter 컨테이너의 uid와 접속 문자열로 연 세션
as_exporter() {
  local name=$1 more=$2 user dsn
  shift 2
  dc config --format json >"$tmp/config.json" || return 1
  user=$(s=$name-pg-exporter yq -p=json -oy '.services[strenv(s)].user' "$tmp/config.json")
  dsn=$(s=$name-pg-exporter yq -p=json -oy '.services[strenv(s)].environment.DATA_SOURCE_NAME' "$tmp/config.json")
  dc exec -T "$name-pg" setpriv --reuid="${user%:*}" --regid="${user#*:}" --clear-groups psql -XAtq -d "$dsn $more" "$@" 2>&1
}
# denies <문구> <명령>...: 실패하고 출력에 문구가 있음
denies() {
  local want=$1 out
  shift
  if out=$("$@"); then echo "거부하지 않음: $*"; echo "$out"; return 1; fi
  [[ $out == *"$want"* ]] || { echo "문구가 없음: $want"; echo "$out"; return 1; }
}

exporter_is_not_superuser() { exporter_is_limited runtime; }
# exporter_is_limited <이름>: 접속 옵션을 세션에서 풀어도 pg_monitor의 권한만 남음
exporter_is_limited() {
  local out writable='SET default_transaction_read_only = off'
  out=$(as_exporter "$1" '' -c 'SET ROLE NONE' -c 'SELECT session_user, current_user, rolsuper FROM pg_roles WHERE rolname = current_user' \
    -c 'SELECT roleid::regrole FROM pg_auth_members WHERE member = session_user::regrole')
  [ "$out" = $'postgres_exporter|postgres_exporter|f\npg_monitor' ] || { echo "$out"; return 1; }
  denies 'permission denied to set role "postgres"' as_exporter "$1" '' -c 'SET ROLE NONE' -c 'SET ROLE postgres' &&
    denies 'permission denied for schema ops' as_exporter "$1" '' -c 'SELECT * FROM ops.heartbeat' &&
    denies 'permission denied for schema public' as_exporter "$1" '' -c "$writable" -c 'CREATE TABLE public.probe (id int)' &&
    denies 'permission denied to COPY to or from an external program' as_exporter "$1" '' -c "$writable" \
      -c "COPY (SELECT 1) TO PROGRAM 'cat'" &&
    # 뒤에 온 값이 앞의 값을 덮음
    denies 'Peer authentication failed for user "postgres"' as_exporter "$1" user=postgres -c 'SELECT 1' &&
    denies 'no pg_hba.conf entry' as_exporter "$1" "dbname=$1" -c 'SELECT 1' &&
    denies 'no pg_hba.conf entry' as_exporter "$1" "user=$1" -c 'SELECT 1'
}

# 역할이 없는 데이터 폴더와 권한이 늘어난 역할을 백업 컨테이너가 맞춤
exporter_role_is_repaired() {
  admin 'DROP ROLE postgres_exporter' || return 1
  until_ok 60 exporter_is_limited runtime || return 1
  admin "ALTER ROLE postgres_exporter NOLOGIN NOINHERIT SUPERUSER CREATEDB CREATEROLE REPLICATION BYPASSRLS PASSWORD 'x'" \
    'GRANT postgres TO postgres_exporter WITH ADMIN OPTION' 'GRANT pg_monitor TO postgres_exporter WITH ADMIN OPTION' || return 1
  until_ok 60 exporter_role_is_exact || { exporter_role_state; return 1; }
  exporter_is_limited runtime || return 1
  # 역할을 지웠다 만든 뒤에도 exporter가 다시 접속함
  until_ok 60 collectors_succeed runtime
}
exporter_role_state() {
  admin "SELECT rolcanlogin, rolinherit, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls, rolpassword IS NULL
    FROM pg_authid WHERE rolname = 'postgres_exporter'" "SELECT roleid::regrole, inherit_option, set_option, admin_option
    FROM pg_auth_members WHERE member = 'postgres_exporter'::regrole"
}
exporter_role_is_exact() { [ "$(exporter_role_state)" = $'t|t|f|f|f|f|f|t\npg_monitor|t|f|f' ]; }

# 역할을 맞추는 문장만 실패하게 멤버십 표를 잠금. 1분 넘게 이어지면 헬스체크가 알리고 풀리면 해소됨
exporter_role_failure_is_reported() {
  local rc=0
  admin "ALTER SYSTEM SET lock_timeout = '1s'" 'SELECT pg_reload_conf()' >/dev/null || return 1
  admin 'BEGIN' 'LOCK TABLE pg_auth_members IN ACCESS EXCLUSIVE MODE' "SET application_name = 'lock-holder'" \
    'SELECT pg_sleep(600)' >/dev/null 2>&1 &
  until_ok 150 health_says '지표 수집 역할을 맞추지 못함' || rc=1
  admin "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'lock-holder'" \
    'ALTER SYSTEM RESET lock_timeout' 'SELECT pg_reload_conf()' >/dev/null || return 1
  wait $!
  [ "$rc" = 0 ] && until_ok 60 dc exec -T runtime-pg-backup pg-ops health
}
health_says() { [[ $(dc exec -T runtime-pg-backup pg-ops health 2>&1) == *"$1"* ]]; }
admin() {
  local sql args=()
  for sql in "$@"; do args+=(-c "$sql"); done
  dc exec -T -u postgres runtime-pg psql -XAtq -v ON_ERROR_STOP=1 -d postgres "${args[@]}"
}

every_cluster_is_monitored() {
  local name
  dc up -d --wait --wait-timeout 300 --quiet-pull {ontology,temporal,langfuse}-pg-{backup,exporter} || { dc logs --tail 30; return 1; }
  for name in ontology temporal langfuse; do
    echo "$name"
    until_ok 60 exporter_is_limited "$name" || return 1
    cluster_has_values "$name" || return 1
  done
}

missing_postgres_pages_the_webhook() {
  until_ok 180 firing PostgresPrimaryMissing ontology-pg &&
    until_ok 60 received '[호출] PostgresPrimaryMissing ontology-pg' '쓰기를 받는 주 서버가 1분 동안 보이지 않음' || return 1
  lacks 'ALERTS{cluster="runtime-pg"}' || { query 'ALERTS{cluster="runtime-pg"}'; echo "떠 있는 runtime-pg에서 경보가 남"; return 1; }
}

stopped_postgres_pages_and_resolves() {
  local since=$SECONDS
  dc stop runtime-pg || return 1
  until_ok 180 received '[호출] PostgresPrimaryMissing runtime-pg' '쓰기를 받는 주 서버' || return 1
  echo "runtime-pg를 멈춘 뒤 $((SECONDS - since))초에 웹훅 도착"
  dc start runtime-pg || return 1
  since=$SECONDS
  until_ok 420 received '[해소] PostgresPrimaryMissing runtime-pg' '쓰기를 받는 주 서버' || return 1
  echo "runtime-pg를 다시 띄운 뒤 $((SECONDS - since))초에 해소 알림 도착"
}

none_webhook_sends_nothing() {
  printf none >"$tmp/none"
  chmod 644 "$tmp/none"
  docker run -d --rm --name "$id-webhook-none" --network none --user 1001:1001 --tmpfs /tmp --tmpfs /alertmanager:uid=1001 \
    -v "$tmp/none:/run/secrets/alert-webhook-url:ro" -v "$PWD/alerts/alertmanager.yaml:/etc/alertmanager/alertmanager.yaml:ro" \
    -v "$PWD/charts/bot-platform/templates/pg-monitor/_alertmanager.sh.tpl:/start.sh:ro" \
    --entrypoint sh "$(image alertmanager)" /start.sh || return 1
  local ok=0
  until_ok 120 docker exec "$id-webhook-none" wget -q -O /dev/null http://127.0.0.1:9093/-/ready || ok=1
  docker exec "$id-webhook-none" amtool config routes test --config.file=/tmp/alertmanager.yaml severity=page | grep -qx none || ok=1
  docker logs "$id-webhook-none" 2>&1 | grep -q 'none이라 알림을 보내지 않음' || ok=1
  docker rm -f "$id-webhook-none" >/dev/null 2>&1
  return "$ok"
}

if [ "$mode" != live ]; then
  run rules_pass_their_tests
  run every_alert_has_both_cases
  run helm_reads_the_same_rules_and_routes
  run configs_are_valid
  run prometheus_settings_match
  run clusters_match
  run pages_repeat_sooner_than_tickets
  run dashboard_reads_recorded_names
fi
if [ "$mode" != static ]; then
  run none_webhook_sends_nothing
  run starts_without_other_postgres
  # 뒤 단계는 앞 단계가 띄운 것을 씀
  if [ "$failed" -eq 0 ]; then
    run rule_metrics_are_exported
    run common_names_have_values
    run exporter_is_not_superuser
    run missing_postgres_pages_the_webhook
    run stopped_postgres_pages_and_resolves
    run exporter_role_is_repaired
    run exporter_role_failure_is_reported
    run every_cluster_is_monitored
  fi
fi
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
