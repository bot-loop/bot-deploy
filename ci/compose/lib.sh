# shellcheck shell=bash
# Compose로 실제 기동하는 검사가 함께 쓰는 함수. ci/compose/smoke.sh, tests/compose-smoke.sh, tests/obs-live.sh가 읽음
# 읽는 쪽이 임시 폴더 tmp와, 프로젝트 이름 project, 그 이름으로 docker compose를 부르는 함수 dc를 정의함
# shellcheck disable=SC2154

busybox=$(yq '.services.secrets-owner.image' compose/services.yaml)
# 예제 실행 기록을 보내는 명령. 버전을 고정함
emit_module=github.com/bot-loop/bot-record
emit_version=v0.1.2-0.20261222133832-8c893a09bee4

# wait_for <초> <명령>...
wait_for() {
  local end=$((SECONDS + $1))
  shift
  until "$@" >"$tmp/wait" 2>&1; do
    [ "$SECONDS" -lt "$end" ] || { echo "시간 초과: $*"; cat "$tmp/wait"; return 1; }
    sleep 3
  done
}

# within <초> <명령>...: 시간이 지나면 명령이 띄운 프로세스까지 끝내고 124. 계속 다시 시작하는 컨테이너는 up --wait를 끝내지 않음
within() {
  python3 -c '
import os, signal, subprocess, sys
p = subprocess.Popen(sys.argv[2:], start_new_session=True)
try:
    code = p.wait(int(sys.argv[1]))
except (subprocess.TimeoutExpired, KeyboardInterrupt) as e:
    os.killpg(p.pid, signal.SIGKILL)
    p.wait()
    print(f"시간 초과({sys.argv[1]}초): {sys.argv[2:]}" if isinstance(e, subprocess.TimeoutExpired) else "중단", file=sys.stderr)
    code = 124
sys.exit(code if code >= 0 else 128 - code)' "$@"
}

# all_healthy: 정상이 아닌 서비스마다 한 줄. 하나라도 있으면 1
# 상시 서비스는 실행 중이고 healthy, 일회성 서비스(restart: "no")는 종료 코드 0이어야 함
all_healthy() {
  local ids
  dc config --format json >"$tmp/config.json" && ids=$(dc ps -aq) || return 1
  [ -n "$ids" ] || { echo "컨테이너 없음"; return 1; }
  xargs docker inspect <<<"$ids" >"$tmp/containers.json" || return 1
  PYTHONUTF8=1 python3 - "$tmp/config.json" "$tmp/containers.json" <<'PY'
import json
import sys

config, containers = (json.load(open(path, encoding="utf-8")) for path in sys.argv[1:])
states = {}
for container in containers:
    labels = container["Config"]["Labels"]
    if labels["com.docker.compose.oneoff"] == "False":
        states.setdefault(labels["com.docker.compose.service"], []).append(container["State"])

failed = False
for name, service in sorted(config["services"].items()):
    found = states.get(name, [])
    if len(found) != 1:
        problem = f"컨테이너 {len(found)}개"
    else:
        state = found[0]
        if service.get("restart") == "no":
            got = f"{state['Status']}, 종료 코드 {state['ExitCode']}"
            problem = "" if got == "exited, 종료 코드 0" else got
        else:
            health = (state.get("Health") or {}).get("Status", "헬스체크 없음")
            problem = "" if (state["Status"], health) == ("running", "healthy") else f"{state['Status']}, {health}"
    if problem:
        print(f"{name}: {problem}")
        failed = True
sys.exit(failed)
PY
}

# long_running: 상시 서비스의 이름을 한 줄에 하나씩
long_running() {
  dc config --format json | yq -p=json -oy '.services | to_entries | .[] | select(.value.restart != "no") | .key'
}

# returned <컨테이너> <전에 시작한 시각>: 다시 시작했고 healthy인지
returned() {
  local state
  state=$(docker inspect -f '{{.State.Status}} {{.State.Health.Status}} {{.State.StartedAt}}' "$1") || return 1
  echo "$state"
  case $state in
    "running healthy $2") return 1 ;;
    "running healthy "*) ;;
    *) return 1 ;;
  esac
}

# docker kill은 사람이 멈춘 것으로 처리돼 다시 시작하지 않음. 호스트의 PID 네임스페이스에서 신호를 보냄
sigkill() { docker run --rm --pid host --network none "$busybox" kill -KILL "$1"; }

# comes_back <서비스> <초>: 주 프로세스를 SIGKILL로 끝내고 재시작 정책으로 돌아와 healthy가 되는지 봄
comes_back() {
  local id pid started
  id=$(dc ps -q "$1")
  [ -n "$id" ] || { echo "$1: 실행 중인 컨테이너 없음"; return 1; }
  read -r pid started <<<"$(docker inspect -f '{{.State.Pid}} {{.State.StartedAt}}' "$id")"
  [ "${pid:-0}" -gt 0 ] || { echo "$1: 실행 중인 프로세스 없음"; return 1; }
  sigkill "$pid" || return 1
  wait_for "$2" returned "$id" "$started" || { echo "$1: 강제 종료 뒤 돌아오지 않음"; return 1; }
}

# save_logs <폴더>: 컨테이너 상태와 서비스 로그
save_logs() {
  mkdir -p "$1" || return 1
  dc ps -a >"$1/ps.txt" 2>&1
  dc ps -aq | xargs docker inspect -f '{{.Name}} {{json .State}} 재시작={{.RestartCount}}' >"$1/state.txt" 2>&1
  dc logs --no-color --timestamps >"$1/logs.txt" 2>&1
}

# make_secrets <폴더>: 모든 값을 새로 만들어 <폴더>에 비밀값 파일과 인증서를 둠. 값은 $tmp/.env에도 남음
make_secrets() {
  local var
  while read -r var; do
    case $var in
      LANGFUSE_PROJECT_PUBLIC_KEY) echo "$var=pk-lf-$(openssl rand -hex 16)" ;;
      LANGFUSE_PROJECT_SECRET_KEY) echo "$var=sk-lf-$(openssl rand -hex 16)" ;;
      # OpenSearch는 대문자, 소문자, 숫자, 특수문자가 모두 없으면 시작하지 않음
      OPENSEARCH_ADMIN_PASSWORD) echo "$var=Aa1!$(openssl rand -hex 32)" ;;
      OBS_ALERT_WEBHOOK_URL) echo "$var=https://hooks.slack.com/hook" ;;
      *) echo "$var=$(openssl rand -hex 32)" ;;
    esac
  done < <(yq '.secrets[].keys[] | .env // ""' secrets.schema.yaml | grep .) >"$tmp/.env"
  chmod 600 "$tmp/.env"
  # 서버 인증서는 비밀값과 따로 발급함
  local/secrets.sh files --env "$tmp/.env" --out "$1" >/dev/null &&
    compose/tls/certs.sh issue "$1" >/dev/null &&
    compose/proxy/cert.sh issue "$1" webhook.localhost >/dev/null
}

# botrecord-emit을 만들고 예제 실행을 $tmp/run.json에 둠
prepare_emit() {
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

# 평문 http는 루프백에만 보낼 수 있어 Collector와 같은 네트워크 공간에서 실행. trace ID를 출력
emit() {
  local trace
  docker run --rm -i --network "container:$(dc ps -q otel-collector)" -v "$tmp/emit/botrecord-emit:/emit:ro" "$busybox" \
    /emit -endpoint http://127.0.0.1:4318/v1/traces -service "$project" <"$tmp/run.json" >"$tmp/emitted" || return 1
  trace=$(sed -n 's/.*trace_id=\([0-9a-f]*\).*/\1/p' "$tmp/emitted")
  [ -n "$trace" ] && echo "$trace"
}

clickhouse() {
  # shellcheck disable=SC2016  # 컨테이너 안의 셸이 풂
  dc exec -T clickhouse sh -c 'clickhouse-client --password "$(cat /run/secrets/langfuse-clickhouse-password)" -q "$1"' - "$1"
}
# stored <trace ID>: 예제 실행의 span 셋이 모두 저장됐는지
stored() { [ "$(clickhouse "SELECT uniqExact(span_id) FROM events_full WHERE trace_id = '$1'")" = 3 ]; }
