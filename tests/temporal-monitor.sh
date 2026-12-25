#!/usr/bin/env bash
# Temporal 지표 수집과 경보 검사. 설명은 docs/design/temporal.md 「지표와 경보」
# 사용법: tests/temporal-monitor.sh [static|live]
#   인자 없음  전부
#   static     규칙 테스트, Helm과 Compose와 대시보드의 대조. promtool이 없으면 docker로 돌림
#   live       Compose로 Temporal과 Prometheus를 띄워 지표 이름을 보고, 워커 없는 큐와 DB·서버 중단으로 경보를 울림. 30분쯤 걸림
# 만든 컨테이너와 볼륨은 끝날 때 지움. 이미지를 미리 넣은 곳은 PULL=never
# 테스트 함수는 run이 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh

mode=${1:-all}
case $mode in
  all) need helm yq python3 docker go openssl ;;
  static) need helm yq python3 ;;
  live) need yq docker go openssl ;;
  *) echo "사용법: tests/temporal-monitor.sh [static|live]" >&2; exit 2 ;;
esac

# 맥의 컨테이너 VM은 임시 폴더를 공유하지 않을 수 있어 저장소 안에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/temporal-monitor.XXXXXX")
project=temporal-monitor-$$
dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$project" \
    --env-file env/local.env --env-file "$tmp/test.env" -f compose/compose.yaml "$@"
}
image() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
cleanup() {
  docker rm -fv "$project-load" "$project-late" >/dev/null 2>&1
  [ ! -f "$tmp/test.env" ] || dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  # 리눅스에서는 컨테이너의 root가 비밀값 파일의 소유자를 바꿔 둠
  rm -rf "${tmp:?}" 2>/dev/null ||
    docker run --rm --network none -v "$PWD/out:/out" "$(image busybox)" rm -rf "/out/$(basename "$tmp")"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

promtool_run() {
  if command -v promtool >/dev/null; then promtool "$@"; return; fi
  docker run --rm --network none -v "$PWD:/repo:ro" -w /repo --entrypoint promtool "$(image prometheus)" "$@"
}

# --- static

rules_pass_their_tests() {
  promtool_run check rules --lint=all --lint-fatal alerts/temporal.yaml &&
    promtool_run test rules alerts/tests/temporal_test.yaml
}

# 경보마다 울리는 경우와 울리지 않는 경우가 하나 이상
every_alert_has_both_cases() {
  yq -o=json . alerts/temporal.yaml >"$tmp/rules.json" && yq -o=json . alerts/tests/temporal_test.yaml >"$tmp/tests.json" &&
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
sys.exit(1 if missing or not alerts else 0)
PY
}

render() {
  helm template bot-platform charts/bot-platform -n bot-platform -f values-local.yaml "$@" 2>"$tmp/helm.err" >"$tmp/helm.yaml" ||
    { cat "$tmp/helm.err"; return 1; }
}
# config_map <이름> <키>
config_map() { n=$1 k=$2 yq 'select(.kind == "ConfigMap" and .metadata.name == strenv(n)) | .data[strenv(k)]' "$tmp/helm.yaml"; }

helm_reads_the_same_files() {
  render || return 1
  # yq가 끝에 줄바꿈을 하나 더 붙임
  diff <(cat alerts/temporal.yaml; echo) <(config_map bot-platform-temporal-alerts temporal.yaml) &&
    diff <(cat dashboards/temporal/temporal.json; echo) <(config_map bot-platform-temporal-dashboard temporal.json) &&
    yq -e 'select(.kind == "StatefulSet" and .metadata.name == "prometheus") | .spec.template.spec.volumes[].projected.sources[].configMap.name |
      select(. == "bot-platform-temporal-alerts")' "$tmp/helm.yaml"
}

# 규칙이 읽는 지표 이름이 두 대상의 수집 설정에 모두 남고, 규칙이 읽지 않는 이름은 남기지 않음
scrapes_keep_what_rules_read() {
  render || return 1
  config_map prometheus prometheus.yaml | yq -o=json . >"$tmp/helm-prometheus.json" &&
    yq -o=json . compose/monitor/prometheus.yaml >"$tmp/compose-prometheus.json" &&
    PYTHONUTF8=1 python3 - "$tmp" <<'PY'
import json
import re
import sys

configs = {t: json.load(open(f"{sys.argv[1]}/{t}-prometheus.json", encoding="utf-8")) for t in ("helm", "compose")}
text = ""
for path in ("alerts/temporal.yaml", "alerts/temporal-tls.yaml"):
    with open(path, encoding="utf-8") as f:
        text += re.sub(r"^\s*#.*$", "", f.read(), flags=re.M)
# 지표 이름은 여는 중괄호나 범위 앞에 옴. temporal:*와 pg:*는 기록 규칙의 이름
read = set(re.findall(r"(?<![\w:])([a-z_]+)(?=\{[a-z_]+[=!]|\[\d+[mhd]\])", text))
# 라벨 조건 없이 괄호 안에 혼자 있는 이름. 묶는 라벨은 뺌
read |= set(re.findall(r"\(([a-z_]+)\)", re.sub(r"\b(?:by|on|without|ignoring) \([^)]*\)", "", text)))
errors, keeps = [], {}
for target, config in configs.items():
    jobs = {j["job_name"]: j for j in config["scrape_configs"]}
    keeps[target] = [jobs[j]["metric_relabel_configs"] for j in ("temporal", "temporal-sdk")]
    server, sdk = (re.compile(k[0]["regex"]) for k in keeps[target])
    for name in sorted(read):
        if not (sdk if name.startswith("temporal_") else server).fullmatch(name):
            errors.append(f"{target}: 수집하지 않는 지표 {name}")
    extra = [n for n in server.pattern.split("|") if n not in read]
    errors += [f"{target}: 규칙이 읽지 않는 지표 {n}" for n in extra]
if keeps["helm"] != keeps["compose"]:
    errors.append("Helm과 Compose가 남기는 지표가 다름")
print("\n".join(errors) or f"지표 {len(read)}개")
sys.exit(1 if errors else 0)
PY
}

# 큐 이름의 -를 바꾸지 않는 설정. 없으면 라벨이 domain_docs_team이 되어 bot_group이 붙지 않음
queue_names_keep_hyphens() {
  render || return 1
  local target config
  config_map bot-platform-temporal-config config_template.yaml >"$tmp/helm-temporal.yaml"
  yq '.configs.temporal-config.content' compose/data.yaml >"$tmp/compose-temporal.yaml"
  for target in helm compose; do
    # 서버가 시작할 때 푸는 자리표시자를 지움
    config=$(sed 's/{{.*}}/x/' "$tmp/$target-temporal.yaml" | yq -o=json '.global.metrics.prometheus') || return 1
    echo "$config" >"$tmp/$target-metrics.json"
    [ "$(yq -p=json '.sanitizeOptions.valueChars.safeChars' "$tmp/$target-metrics.json")" = _- ] || { echo "$target: $config"; return 1; }
  done
  diff <(yq -p=json -o=json 'sort_keys(..)' "$tmp/helm-metrics.json") <(yq -p=json -o=json 'sort_keys(..)' "$tmp/compose-metrics.json")
}

# Prometheus에서 Temporal과 워커의 9090으로 가는 길이 양쪽 정책에 있음
network_policies_open_the_metrics_port() {
  render || return 1
  local name
  for name in temporal temporal-sdk; do
    n=allow-$name yq -e 'select(.kind == "NetworkPolicy" and .metadata.name == strenv(n)) | .spec.ingress[] |
      select(.from[0].podSelector.matchLabels["app.kubernetes.io/name"] == "prometheus") | .ports[] | select(.port == 9090)' "$tmp/helm.yaml" ||
      return 1
  done
  yq -e 'select(.kind == "NetworkPolicy" and .metadata.name == "allow-prometheus") | [.spec.egress[] | select(.ports[].port == 9090)] | length == 2' "$tmp/helm.yaml"
}

# 워커가 지표 네트워크로 닿는 곳은 Prometheus와 Temporal뿐
compose_metrics_network_is_separate() {
  local members
  members=$(docker compose --env-file env/local.env -f compose/compose.yaml config --format json |
    yq -p=json '.services | to_entries | .[] | select(.value.networks | has("temporal-metrics")) | .key' | sort | xargs)
  [ "$members" = "prometheus temporal" ] || { echo "temporal-metrics에 붙은 서비스: $members"; return 1; }
}

# 조회 API에는 인증이 없음. 컨테이너 안에서 오는 접속만 받음
compose_prometheus_listens_on_loopback() {
  local listen
  listen=$(docker compose --env-file env/local.env -f compose/compose.yaml config --format json |
    yq -p=json '.services.prometheus.command[] | select(test("web.listen-address"))' | xargs)
  [ "$listen" = --web.listen-address=127.0.0.1:9090 ] || { echo "Prometheus가 받는 주소: ${listen:-기본값 0.0.0.0:9090}"; return 1; }
}

# Prometheus 파드를 고르는 정책이 모두 ingress를 비워 둠. 하나라도 열면 그 접속이 허용됨
network_policies_close_prometheus() {
  render || return 1
  yq ea -o=json '[select(.kind == "NetworkPolicy" or (.kind == "StatefulSet" and .metadata.name == "prometheus"))]' \
    "$tmp/helm.yaml" >"$tmp/prometheus-policies.json" &&
    PYTHONUTF8=1 python3 - "$tmp/prometheus-policies.json" <<'PY'
import json
import sys

docs = json.load(open(sys.argv[1], encoding="utf-8"))
pods = [d["spec"]["template"]["metadata"]["labels"] for d in docs if d["kind"] == "StatefulSet"]
if len(pods) != 1:
    sys.exit(f"Prometheus StatefulSet {len(pods)}개")
# matchExpressions는 풀지 않고 고르는 것으로 봄
policies = [d for d in docs if d["kind"] == "NetworkPolicy"
            and (d["spec"]["podSelector"].get("matchLabels") or {}).items() <= pods[0].items()]
closing = [p["metadata"]["name"] for p in policies if "Ingress" in p["spec"].get("policyTypes", [])]
opened = [f'{p["metadata"]["name"]}: {json.dumps(p["spec"]["ingress"])}' for p in policies if p["spec"].get("ingress")]
if not closing:
    sys.exit("Prometheus로 들어오는 접속을 막는 정책 없음")
if opened:
    sys.exit("Prometheus로 들어오는 접속을 여는 정책:\n" + "\n".join(opened))
print("막는 정책:", ", ".join(closing))
PY
}

# 대기 데이터센터에는 Temporal이 없으므로 규칙과 수집 설정도 없음
standby_has_no_temporal_rules() {
  cat >"$tmp/standby.yaml" <<'YAML'
workloads: {enabled: false}
postgres:
  replica:
    self: remote
    peer: main
    primary: main
    peerStore: {endpointURL: "https://main.example.com:9443", bucket: main-backup, endpointCIDRs: [10.1.0.5/32],
      endpointCASecret: peer-ca, credentialsSecret: peer-s3}
YAML
  render -f "$tmp/standby.yaml" || return 1
  ! grep -n 'bot-platform-temporal-\|job_name: temporal' "$tmp/helm.yaml" &&
    grep -q 'job_name: postgres' "$tmp/helm.yaml"
}

dashboard_reads_recorded_names() {
  grep -oE 'temporal:[a-z_0-9:]+' dashboards/temporal/temporal.json | sort -u >"$tmp/shown"
  yq -N '.groups[].rules[].record // ""' alerts/temporal.yaml | grep . | sort -u >"$tmp/recorded"
  [ -s "$tmp/shown" ] || { echo "대시보드에 식이 없음"; return 1; }
  [ -z "$(comm -23 "$tmp/shown" "$tmp/recorded")" ] ||
    { echo "기록 규칙에 없는 이름:"; comm -23 "$tmp/shown" "$tmp/recorded"; return 1; }
  # 대시보드의 봇 그룹 변수로 큐 패널을 고를 수 있어야 함
  yq -e -p=json '[.templating.list[].name] | contains(["bot_group"])' dashboards/temporal/temporal.json &&
    [ "$(yq -p=json '.panels[].targets[].expr | select(test("temporal:(task_queue|workflow|sdk):")) | select(test("bot_group=~") | not)' \
      dashboards/temporal/temporal.json)" = "" ]
}

# --- live

until_ok() { wait_until "$1" "${*:2}" "${@:2}"; }
query() { dc exec -T prometheus promtool query instant http://127.0.0.1:9090 "$1" 2>&1; }
has() { [[ $(query "$1") == *' => '* ]]; }
lacks() { [ -z "$(query "$1")" ]; }
firing() { has "ALERTS{alertname=\"$1\",alertstate=\"firing\"${2:+,$2}}"; }

# client <이름> <인자>...: 지표 네트워크에서 temporal-sdk라는 별칭을 쓰는 워커
client() {
  local name=$1
  shift
  docker create --name "$name" --network "${project}_app" -v "$tmp/client:/client:ro" --entrypoint /client/monitor \
    "$(yq '.services.temporal-namespaces.image' compose/data.yaml)" \
    -address bot-platform-temporal-frontend:7233 -server-name temporal-frontend -tls /client/bot-worker-tls \
    -starter-tls /client/bot-dispatcher-tls -namespace bot-runtime "$@" &&
    docker network connect --alias temporal-sdk "${project}_temporal-metrics" "$name" && docker start "$name"
}

starts() {
  make_secrets "$tmp" || return 1
  mkdir "$tmp/client" || return 1
  CGO_ENABLED=0 GOOS=linux GOARCH=$(docker version -f '{{.Server.Arch}}') go build -trimpath -ldflags='-s -w' \
    -o "$tmp/client/monitor" ./tests/fixtures/temporal/monitor || return 1
  # secrets-owner가 소유자를 바꾸므로 클라이언트는 사본을 씀
  cp -R "$tmp"/secrets/{bot-worker-tls,bot-dispatcher-tls} "$tmp/client/" && chmod -R a+rX "$tmp/client" || return 1
  printf '%s\n' "BOT_SECRETS_DIR=$tmp/secrets" PG_INIT=allow >"$tmp/test.env"
  dc up -d --wait --wait-timeout 300 --quiet-pull --pull "${PULL:-missing}" temporal-ui prometheus >"$tmp/up" 2>&1 ||
    { cat "$tmp/up"; dc logs --tail 40 temporal temporal-schema temporal-namespaces prometheus; return 1; }
  client "$project-load" -queue core -load -abandon domain-docs-team
}

# 규칙이 읽는 이름을 서버와 SDK가 실제로 내는지. service_errors는 서버 오류가 나야 생겨 뒤에서 봄
metrics_are_exported() {
  local name
  for name in $(yq '.scrape_configs[] | select(.job_name == "temporal") | .metric_relabel_configs[0].regex' compose/monitor/prometheus.yaml | tr '|' ' ') \
    temporal_{activity,workflow_task}_schedule_to_start_latency_seconds_bucket temporal_activity_execution_failed_total; do
    [ "$name" != service_errors ] || continue
    until_ok 180 has "$name" || return 1
  done
}

recorded_names_have_values() {
  local expr
  for expr in 'count(temporal:service:expected and on (service_name) temporal:service:reporting == 1) == 4' \
    'temporal:frontend:error_ratio >= 0' \
    'temporal:persistence:latency_p99_seconds{store="default"} > 0' \
    'temporal:persistence:latency_p99_seconds{store="visibility"} > 0' \
    'temporal:shard:wait_p95_seconds{wait="lock"} > 0' \
    'temporal:shard:wait_p95_seconds{wait="io"} > 0' \
    'temporal:task_queue:backlog{namespace="bot-runtime",bot_group="domain-docs-team",task_type="Workflow"} == 3' \
    'temporal:task_queue:backlog_age_seconds{bot_group="domain-docs-team",task_type="Workflow"} > 0' \
    'temporal:task_queue:polled{namespace="bot-runtime",taskqueue="core",task_type="Workflow"}' \
    'temporal:task_queue:schedule_to_start_p95_seconds{bot_group="core",task_type="Activity"} > 0' \
    'temporal:workflow:closed:increase1h{bot_group="core",result="success"} > 0' \
    'temporal:workflow:closed:increase1h{bot_group="core",result="failed"} > 0' \
    'temporal:workflow:closed:increase1h{bot_group="core",result="timeout"} > 0' \
    'temporal:sdk:schedule_to_start_p95_seconds{bot_group="core",task_type="Activity"} > 0' \
    'temporal:sdk:schedule_to_start_p95_seconds{bot_group="core",task_type="Workflow"} > 0' \
    'temporal:sdk:activity_failures:rate5m{bot_group="core",activity_type="work"} > 0'; do
    until_ok 240 has "$expr" || { query '{__name__=~"temporal:.*",namespace!="temporal-system"}'; return 1; }
  done
}

# 워커는 지표를 내주기만 하고 Prometheus의 조회 API에는 닿지 못함
worker_cannot_query_prometheus() {
  local out
  # 같은 네트워크의 서버에는 닿아야 아래 거부가 네트워크 문제와 구분됨
  docker exec "$project-load" wget -T 5 -q -O /dev/null http://bot-platform-temporal-frontend:9090/metrics || return 1
  if out=$(docker exec "$project-load" wget -T 5 -O - http://prometheus:9090/api/v1/query?query=up 2>&1); then
    echo "워커가 조회 API에 닿음: $out"
    return 1
  fi
  [[ $out == *"onnection refused"* ]] || { echo "접속 거부가 아닌 실패: $out"; return 1; }
  until_ok 60 has 'up{job="temporal-sdk"} == 1'
}

# 서버가 큐를 내려 백로그가 줄어든 뒤에도 울림
queue_without_worker_fires() {
  local since=$SECONDS
  until_ok 900 firing TemporalWorkflowTasksNotPolled 'bot_group="domain-docs-team"' ||
    { query '{__name__=~"temporal:task_queue:.*",bot_group="domain-docs-team"}'; return 1; }
  echo "기다린 시간 $((SECONDS - since))초"
  until_ok 420 firing TemporalWorkflowFailuresHigh 'bot_group="core"'
}

# 워커가 있는 큐와 떠 있는 서버에서는 울리지 않음
healthy_parts_stay_quiet() {
  local name
  for name in TemporalServiceMissing TemporalFrontendErrorsHigh TemporalRequestDenied TemporalActivityTasksNotPolled TemporalTaskQueueBacklogOld; do
    lacks "ALERTS{alertname=\"$name\",alertstate=\"firing\"}" || { query "ALERTS{alertname=\"$name\"}"; return 1; }
  done
  lacks 'ALERTS{alertname="TemporalWorkflowTasksNotPolled",alertstate="firing",bot_group!="domain-docs-team"}' ||
    { query 'ALERTS{alertname="TemporalWorkflowTasksNotPolled"}'; return 1; }
}

worker_clears_the_queue_alert() {
  client "$project-late" -queue domain-docs-team || return 1
  until_ok 300 lacks 'ALERTS{alertname="TemporalWorkflowTasksNotPolled"}'
}

stopped_database_fires_frontend_errors() {
  local since=$SECONDS
  dc stop temporal-pg || return 1
  until_ok 900 firing TemporalFrontendErrorsHigh ||
    { query '{__name__=~"temporal:(frontend|service):.*"}'; query 'service_errors{service_name="frontend"}'; return 1; }
  echo "DB를 멈춘 뒤 $((SECONDS - since))초"
}

stopped_server_fires_service_missing() {
  local since=$SECONDS service
  dc stop temporal || return 1
  for service in frontend history matching worker; do
    until_ok 600 firing TemporalServiceMissing "service_name=\"$service\"" || return 1
  done
  echo "서버를 멈춘 뒤 $((SECONDS - since))초"
}

if [ "$mode" != live ]; then
  run rules_pass_their_tests every_alert_has_both_cases helm_reads_the_same_files scrapes_keep_what_rules_read \
    queue_names_keep_hyphens network_policies_open_the_metrics_port compose_metrics_network_is_separate \
    compose_prometheus_listens_on_loopback network_policies_close_prometheus \
    standby_has_no_temporal_rules dashboard_reads_recorded_names
fi
if [ "$mode" != static ]; then
  # 앞 단계의 상태를 뒤 단계가 씀
  for t in starts metrics_are_exported worker_cannot_query_prometheus recorded_names_have_values queue_without_worker_fires \
    healthy_parts_stay_quiet worker_clears_the_queue_alert stopped_database_fires_frontend_errors stopped_server_fires_service_missing; do
    before=$failed
    run "$t"
    [ "$failed" -eq "$before" ] || { docker logs --tail 5 "$project-load" 2>&1; dc logs --tail 20 temporal; break; }
    [ ! -s "$tmp/out" ] || grep -E '초$' "$tmp/out" | sed 's/^/    /'
  done
fi
finish
