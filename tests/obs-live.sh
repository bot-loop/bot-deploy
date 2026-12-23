#!/usr/bin/env bash
# compose/obs.yaml을 실제로 띄워 확인. 이미지를 받는 네트워크와 메모리 6GiB쯤이 필요함
# 비밀값은 매번 만든 임시 값. 끝나면 이 스크립트가 띄운 컨테이너와 볼륨만 지움
# 단계 함수는 마지막 반복문에서 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit

for tool in docker yq python3 go openssl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

# 예제 실행 기록을 보내는 명령. 버전을 고정함
emit_module=github.com/bot-loop/bot-record
emit_version=v0.1.2-0.20261222133832-8c893a09bee4

tmp=$(mktemp -d)
project=bot-obs-live-$$
overrides=(-f "$tmp/receiver.yaml")
dc() {
  env -i PATH="$PATH" HOME="$HOME" BOT_SECRETS_DIR="$tmp/secrets" docker compose -p "$project" \
    --env-file env/local.env -f compose/compose.yaml "${overrides[@]}" "$@"
}
cleanup() {
  dc down -v --remove-orphans --timeout 5 >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT

worker=$(yq '.services.obs-daily.image' compose/obs.yaml)
busybox=$(yq '.services.otel-probe.image' compose/obs.yaml)

prepare() {
  local var
  while read -r var; do
    case $var in
      LANGFUSE_PROJECT_PUBLIC_KEY) echo "$var=pk-lf-$(openssl rand -hex 16)" ;;
      LANGFUSE_PROJECT_SECRET_KEY) echo "$var=sk-lf-$(openssl rand -hex 16)" ;;
      OBS_ALERT_WEBHOOK_URL) echo "$var=https://hooks.slack.com/hook" ;;
      *) echo "$var=$(openssl rand -hex 32)" ;;
    esac
  done < <(yq '.secrets[].keys[] | .env // ""' secrets.schema.yaml | grep .) >"$tmp/.env"
  chmod 600 "$tmp/.env"
  # Postgres 서버 인증서는 비밀값과 따로 발급함
  local/secrets.sh files --env "$tmp/.env" --out "$tmp/secrets" >/dev/null &&
    compose/tls/certs.sh issue "$tmp/secrets" >/dev/null || return 1
  auth=$(sed -n 's/^LANGFUSE_PROJECT_PUBLIC_KEY=//p' "$tmp/.env"):$(sed -n 's/^LANGFUSE_PROJECT_SECRET_KEY=//p' "$tmp/.env")
  auth=$(printf '%s' "$auth" | openssl base64 -A)

  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=hooks.slack.com \
    -addext subjectAltName=DNS:hooks.slack.com -keyout "$tmp/webhook.key" -out "$tmp/webhook.crt" 2>"$tmp/openssl.log" ||
    { cat "$tmp/openssl.log"; return 1; }
  # 하루짜리 시험용 키. 컨테이너의 사용자가 읽을 수 있어야 함
  chmod 644 "$tmp/webhook.key" "$tmp/webhook.crt"

  # 받은 알림을 한 줄씩 출력하는 서버. 실제 웹훅 호스트의 이름으로 바깥 네트워크에만 붙어 egress-obs를 거쳐야 닿음
  cat >"$tmp/receiver.yaml" <<YAML
services:
  alert-receiver:
    image: $worker
    entrypoint: [node, -e, 'const f = (n) => require("fs").readFileSync("/tls/webhook." + n); require("https").createServer({key: f("key"), cert: f("crt")}, (q, r) => {let b = ""; q.on("data", (d) => b += d); q.on("end", () => {console.log("ALERT " + b); r.end()})}).listen(443)']
    volumes: ["$tmp/webhook.key:/tls/webhook.key:ro", "$tmp/webhook.crt:/tls/webhook.crt:ro"]
    networks: {egress: {aliases: [hooks.slack.com]}}
  obs-daily:
    environment: {NODE_EXTRA_CA_CERTS: /tls/webhook.crt}
    volumes: ["$tmp/webhook.crt:/tls/webhook.crt:ro"]
  # Langfuse 대신 정해 둔 차례로 답하는 서버. 차례가 끝나면 200
  langfuse-stub:
    image: $worker
    entrypoint: [node, -e, 'const codes = [401, 403, 429, 500, 503, 200, 400, 413]; require("http").createServer((q, r) => {q.resume(); q.on("end", () => {const c = codes.shift() ?? 200; console.log("STATUS " + c); r.writeHead(c); r.end()})}).listen(9000)']
    networks: [app]
YAML
  # 개인정보를 가리지 않는 Collector
  yq 'del(.processors.redaction) | .service.pipelines.traces.processors |= map(select(. != "redaction"))' \
    compose/obs/otel-collector.yaml >"$tmp/unmasked-collector.yaml"
  printf 'configs: {otel-collector-config: {file: %s}}\n' "$tmp/unmasked-collector.yaml" >"$tmp/unmasked.yaml"
  # span의 link를 버리지 않는 Collector. ClickHouse에는 옮기지 않고 버킷의 수신 원본에만 남음
  yq '.processors."transform/expose".trace_statements[].statements |= map(select(. != "set(span.links, nil)"))' \
    compose/obs/otel-collector.yaml >"$tmp/links-collector.yaml"
  if ! grep -q 'span\.links' compose/obs/otel-collector.yaml || grep -q 'span\.links' "$tmp/links-collector.yaml"; then
    echo "Collector 설정에서 link를 버리는 문장을 빼지 못함"
    return 1
  fi
  printf 'configs: {otel-collector-config: {file: %s}}\n' "$tmp/links-collector.yaml" >"$tmp/links.yaml"
  # 문장을 한 묶음으로 합친 Collector. 이벤트가 없는 span에서는 아무 문장도 실행되지 않음
  yq '(.processors."transform/expose", .processors."transform/restore") |= (.trace_statements |= [.[].statements[]])' \
    compose/obs/otel-collector.yaml >"$tmp/one-group-collector.yaml"
  if [ "$(yq '.processors[] | select(has("trace_statements")) | .trace_statements | map(tag) | unique | .[]' "$tmp/one-group-collector.yaml" | sort -u)" != '!!str' ]; then
    echo "Collector 설정의 문장을 한 묶음으로 합치지 못함"
    return 1
  fi
  printf 'configs: {otel-collector-config: {file: %s}}\n' "$tmp/one-group-collector.yaml" >"$tmp/one-group.yaml"
  # 보낼 곳만 langfuse-stub으로 바꾼 Collector
  yq '.exporters."otlp_http/langfuse".endpoint = "http://langfuse-stub:9000"' \
    compose/obs/otel-collector.yaml >"$tmp/stub-collector.yaml"
  printf 'configs: {otel-collector-config: {file: %s}}\n' "$tmp/stub-collector.yaml" >"$tmp/stub.yaml"

  mkdir "$tmp/emit" || return 1
  (
    cd "$tmp/emit" && go mod init emit && go get "$emit_module/cmd/botrecord-emit@$emit_version" &&
      CGO_ENABLED=0 GOOS=linux go build -o botrecord-emit "$emit_module/cmd/botrecord-emit"
  ) >"$tmp/go.log" 2>&1 || { cat "$tmp/go.log"; return 1; }
  # 예제의 시각을 지금으로 옮김. 그대로 두면 보관 기간이 지난 뒤에 지워짐
  python3 - "$(cd "$tmp/emit" && go list -m -f '{{.Dir}}' "$emit_module")/cmd/botrecord-emit/testdata/run.json" >"$tmp/run.json" <<'PY'
import datetime
import json
import sys

fmt = "%Y-%m-%dT%H:%M:%SZ"
with open(sys.argv[1], encoding="utf-8") as f:
    run = json.load(f)
shift = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) - datetime.datetime.strptime(run["end"], fmt)
for item in (run, *run["steps"]):
    for key in ("start", "end"):
        item[key] = (datetime.datetime.strptime(item[key], fmt) + shift).strftime(fmt)
json.dump(run, sys.stdout)
PY
}

# wait_for <초> <명령>...
wait_for() {
  local end=$((SECONDS + $1))
  shift
  until "$@" >"$tmp/wait" 2>&1; do
    [ "$SECONDS" -lt "$end" ] || { echo "시간 초과: $*"; cat "$tmp/wait"; return 1; }
    sleep 3
  done
}
healthy() {
  local id
  id=$(dc ps -q "$1") && [ -n "$id" ] && [ "$(docker inspect -f '{{.State.Health.Status}}' "$id")" = healthy ]
}

# api <경로>: Langfuse 공개 API의 응답 본문
api() {
  dc exec -T -e "AUTH=$auth" obs-daily node -e '
    fetch("http://bot-platform-langfuse-web:3000" + process.argv[1], {headers: {authorization: "Basic " + process.env.AUTH}})
      .then(async (r) => { const t = await r.text(); if (!r.ok) throw new Error(r.status + " " + t); console.log(t); })
      .catch((e) => { console.error(e.message); process.exit(1); })' "$1"
}
clickhouse() {
  # shellcheck disable=SC2016  # 컨테이너 안의 셸이 풂
  dc exec -T clickhouse sh -c 'clickhouse-client --password "$(cat /run/secrets/langfuse-clickhouse-password)" -q "$1"' - "$1"
}

# 평문 http는 루프백에만 보낼 수 있어 Collector와 같은 네트워크 공간에서 실행. trace ID를 출력
emit() {
  local trace
  docker run --rm -i --network "container:$(dc ps -q otel-collector)" -v "$tmp/emit/botrecord-emit:/emit:ro" "$busybox" \
    /emit -endpoint http://127.0.0.1:4318/v1/traces -service obs-live <"$tmp/run.json" >"$tmp/emitted" || return 1
  trace=$(sed -n 's/.*trace_id=\([0-9a-f]*\).*/\1/p' "$tmp/emitted")
  [ -n "$trace" ] && echo "$trace"
}
stored() { [ "$(clickhouse "SELECT uniqExact(span_id) FROM events_full WHERE trace_id = '$1'")" = 3 ]; }

stack_becomes_healthy() {
  # langfuse-pg-backup이 pgBackRest 저장소를 만들기 전에는 WAL 보관이 실패하고, 그때마다 Postgres가 모든 연결을 끊고 다시 시작함
  dc up -d --quiet-pull otel-collector langfuse-worker langfuse-pg-backup obs-daily alert-receiver || return 1
  local service
  for service in langfuse-pg-backup otel-collector langfuse-web langfuse-worker; do wait_for 300 healthy "$service" || return 1; done
}

# 첫 실행이 보관 기간, 대시보드, LLM 연결, 개인정보 가림을 모두 통과해야 healthy가 됨
daily_job_passes() {
  wait_for 900 healthy obs-daily || { dc logs --no-log-prefix obs-daily; return 1; }
  dc logs --no-log-prefix obs-daily | grep -F 'ok 개인정보 가림'
}

retention_is_applied() {
  clickhouse "SELECT name FROM system.tables WHERE database = 'default' AND engine_full LIKE '%toIntervalDay(7)%' ORDER BY name" \
    >"$tmp/ttl"
  diff <(printf '%s\n' events_core events_full observations scores traces) "$tmp/ttl"
}

example_run_is_stored() {
  local trace
  trace=$(emit) || { cat "$tmp/emitted"; return 1; }
  wait_for 300 stored "$trace" || return 1
  api "/api/public/v2/observations?traceId=$trace&fields=core,basic" >"$tmp/observations.json" || return 1
  [ "$(yq -p=json '.data | length' "$tmp/observations.json")" = 3 ] || { cat "$tmp/observations.json"; return 1; }
}

# 대시보드의 위젯마다 같은 조건으로 조회. 봇별 실행 수에 예제 봇이 나와야 함
dashboard_shows_example_run() {
  api '/api/public/unstable/dashboards?limit=100' >"$tmp/dashboards.json" &&
    api '/api/public/unstable/dashboard-widgets?limit=100' >"$tmp/widgets.json" || return 1
  python3 - "$tmp" >"$tmp/queries" <<'PY' || return 1
import datetime
import json
import sys
import urllib.parse

tmp = sys.argv[1]
wanted = json.load(open("charts/bot-platform/templates/obs/_dashboards.json.tpl", encoding="utf-8"))
dashboards = {d["name"]: d for d in json.load(open(f"{tmp}/dashboards.json", encoding="utf-8"))["data"]}
widgets = {w["id"]: w for w in json.load(open(f"{tmp}/widgets.json", encoding="utf-8"))["data"]}
now = datetime.datetime.now(datetime.timezone.utc)
for want in wanted:
    placed = dashboards[want["name"]]["definition"]["widgets"]
    names = [widgets[p["widgetId"]]["name"] for p in placed]
    assert names == [w["name"] for w in want["widgets"]], names
    assert not any(widgets[p["widgetId"]].get("invalid") for p in placed), "잘못된 위젯"
    for w in want["widgets"]:
        query = {"view": w["view"], "dimensions": w["dimensions"], "filters": w["filters"] + want["filters"],
                 "metrics": [{"measure": m["measure"], "aggregation": m["agg"]} for m in w["metrics"]],
                 "fromTimestamp": (now - datetime.timedelta(days=1)).isoformat(),
                 "toTimestamp": (now + datetime.timedelta(hours=1)).isoformat()}
        print("/api/public/v2/metrics?query=" + urllib.parse.quote(json.dumps(query)))
PY
  local path n=0
  while read -r path <&3; do
    n=$((n + 1))
    api "$path" >"$tmp/metrics-$n.json" || return 1
    [ "$(yq -p=json '.data | length' "$tmp/metrics-$n.json")" -gt 0 ] || { echo "위젯 ${n}에 값이 없음"; cat "$tmp/metrics-$n.json"; }
  done 3<"$tmp/queries"
  cat "$tmp/metrics-1.json"
  [ "$n" -eq 6 ] && grep -q 'review-bot' "$tmp/metrics-1.json" && ! grep -q 'obs-daily' "$tmp/metrics-1.json"
}

# Langfuse를 멈춘 채 받고, Collector를 강제로 죽이고 컨테이너까지 바꾼 뒤에도 전달되는지 봄
queue_survives_langfuse_and_collector_loss() {
  local trace old
  dc stop --timeout 10 langfuse-web langfuse-worker || return 1
  trace=$(emit) || { echo "Langfuse가 멈추자 수신도 멈춤"; cat "$tmp/emitted"; return 1; }
  old=$(dc ps -q otel-collector)
  dc kill -s KILL otel-collector && dc rm -f otel-collector && dc up -d --no-deps otel-collector || return 1
  [ "$(dc ps -q otel-collector)" != "$old" ] || { echo "컨테이너가 바뀌지 않음"; return 1; }
  dc up -d --no-deps langfuse-web && wait_for 300 healthy langfuse-web || return 1
  dc up -d --no-deps langfuse-worker || return 1
  wait_for 300 stored "$trace" || { dc logs --no-log-prefix --tail 30 otel-collector; return 1; }
}

# Langfuse는 떠 있고 뒤 저장소만 멈춘 경우
survives_outage_of() {
  local trace
  dc stop --timeout 10 "$1" || return 1
  trace=$(emit) || { cat "$tmp/emitted"; return 1; }
  sleep 20
  dc up -d --no-deps "$1" && wait_for 120 healthy "$1" && wait_for 300 healthy langfuse-web || return 1
  wait_for 120 stored "$trace" || { dc logs --since 5m otel-collector langfuse-worker | tail -60; return 1; }
}
trace_survives_postgres_outage() { survives_outage_of langfuse-pg; }
trace_survives_valkey_outage() { survives_outage_of valkey; }
trace_survives_clickhouse_outage() { survives_outage_of clickhouse; }
trace_survives_seaweedfs_outage() { survives_outage_of seaweedfs; }

# daily_fails_with <Collector 설정을 바꾸는 파일>. 일일 작업이 1로 끝나면 0. 받은 알림은 $tmp/alerts
daily_fails_with() {
  local rc
  overrides+=(-f "$1")
  dc up -d --no-deps --force-recreate otel-collector && wait_for 60 healthy otel-collector || return 1
  dc run --rm -T --no-deps obs-daily once >"$tmp/daily.log" 2>&1
  rc=$?
  overrides=(-f "$tmp/receiver.yaml")
  dc up -d --no-deps --force-recreate otel-collector && wait_for 60 healthy otel-collector || return 1
  cat "$tmp/daily.log"
  dc logs --no-log-prefix alert-receiver | tee "$tmp/alerts"
  [ "$rc" -eq 1 ] || { echo "종료 코드 $rc"; return 1; }
}

daily_job_alerts_when_masking_is_off() {
  daily_fails_with "$tmp/unmasked.yaml" || return 1
  [ "$(grep -c '^ALERT ' "$tmp/alerts")" -eq 1 ] && grep -q '^ALERT .*가려지지 않은 개인정보가 events_full에 저장됨' "$tmp/alerts" || return 1
  # 개인 키와 이름으로 가리는 속성도 가림이 없으면 저장되는 자리에 있어야 확인이 됨
  grep -q 'privateKey, password, secret, api_key, authorization; 이벤트 없는 span: .*privateKey, password, secret, api_key, authorization (trace' "$tmp/alerts" ||
    { echo "개인 키나 이름으로 가리는 속성이 알림에 없음"; return 1; }
  dc logs --no-log-prefix egress-obs | grep -F '"host":"hooks.slack.com:443"' || { echo "알림이 egress-obs를 거치지 않음"; return 1; }
  dc run --rm -T --no-deps obs-daily once
}

daily_job_alerts_when_only_the_bucket_leaks() {
  daily_fails_with "$tmp/links.yaml" || return 1
  grep -q '^ALERT .*가려지지 않은 개인정보가 langfuse-events에 저장됨: linkTraceState, linkAttribute; 이벤트 없는 span: linkTraceState, linkAttribute (trace' "$tmp/alerts"
}

daily_job_alerts_when_spans_without_events_are_skipped() {
  daily_fails_with "$tmp/one-group.yaml" || return 1
  grep -q '^ALERT .*가려지지 않은 개인정보가 events_full에 저장됨: 이벤트 없는 span: phone, ' "$tmp/alerts"
}

stub_answers() { dc logs --no-log-prefix langfuse-stub | sed -n 's/^STATUS //p' | xargs; }
stub_answered() { [ "$(stub_answers)" = "$1" ]; }

# docs/design/obs.md 「디스크 큐」의 응답 표. 한 trace가 다시 보낼 응답을 모두 거쳐 200을 받고, 400과 413은 한 번에 끝남
collector_follows_response_table() {
  local rc=0 retried='401 403 429 500 503 200' all='401 403 429 500 503 200 400 413 200'
  overrides+=(-f "$tmp/stub.yaml")
  dc up -d --no-deps langfuse-stub && dc up -d --no-deps --force-recreate otel-collector &&
    wait_for 60 healthy otel-collector && emit && wait_for 300 stub_answered "$retried" &&
    emit && wait_for 60 stub_answered "$retried 400" && emit && wait_for 60 stub_answered "$retried 400 413" &&
    emit && wait_for 60 stub_answered "$all" || rc=1
  # 버린 것을 다시 보내면 재시도 간격의 상한 30초 안에 요청이 더 옴
  if [ "$rc" -eq 0 ]; then sleep 45; stub_answered "$all" || rc=1; fi
  echo "받은 응답: $(stub_answers)"
  [ "$rc" -eq 0 ] || dc logs --no-log-prefix --tail 30 otel-collector
  overrides=(-f "$tmp/receiver.yaml")
  dc up -d --no-deps --force-recreate otel-collector && wait_for 60 healthy otel-collector || return 1
  return "$rc"
}

# 실패한 때의 컨테이너 상태와 Langfuse 쪽 로그
diagnose() {
  dc ps -aq | xargs docker inspect -f '{{.Name}} {{.State.Status}} OOMKilled={{.State.OOMKilled}} 재시작={{.RestartCount}}'
  dc logs --since 3m --tail 60 langfuse-pg langfuse-web
}

prepare || exit 1
ran=0 failed=0
for t in stack_becomes_healthy daily_job_passes retention_is_applied example_run_is_stored dashboard_shows_example_run \
  queue_survives_langfuse_and_collector_loss trace_survives_postgres_outage trace_survives_valkey_outage \
  trace_survives_clickhouse_outage trace_survives_seaweedfs_outage daily_job_alerts_when_masking_is_off \
  daily_job_alerts_when_only_the_bucket_leaks daily_job_alerts_when_spans_without_events_are_skipped \
  collector_follows_response_table; do
  ran=$((ran + 1))
  start=$SECONDS
  if "$t" >"$tmp/out" 2>&1; then
    echo "ok $t ($((SECONDS - start))초)"
  else
    echo "FAIL $t"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
    diagnose 2>&1 | sed 's/^/    /'
    # 첫 단계가 실패하면 뒤 단계의 실패는 원인을 가림
    if [ "$t" = stack_becomes_healthy ]; then dc logs --tail 40; break; fi
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
