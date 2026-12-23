#!/usr/bin/env bash
# compose/와 env/의 규칙 검사. 컨테이너와 네트워크를 쓰지 않음. 규칙은 docs/design/tasks/dp-compose.md
# 사용법: tests/compose.sh                               전체 테스트
#         tests/compose.sh check [--pair] <env 파일>...  배포에 줄 env 파일로 렌더링해 규칙만 검사. --pair는 서버 2대 구성
# 테스트 함수는 마지막 반복문에서 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail

usage='사용법: tests/compose.sh [check [--pair] <env 파일>...]'
env_args=()
files=(-f compose/compose.yaml)
pair=(-f compose/postgres/pair.yaml)
if [ $# -gt 0 ]; then
  if [ "$1" != check ] || [ $# -lt 2 ]; then echo "$usage" >&2; exit 2; fi
  shift
  if [ "$1" = --pair ]; then
    files+=("${pair[@]}")
    shift
  fi
  [ $# -gt 0 ] || { echo "$usage" >&2; exit 2; }
  for file in "$@"; do
    case $file in /*) ;; *) file=$PWD/$file ;; esac
    env_args+=(--env-file "$file")
  done
fi
cd "$(dirname "$0")/.." || exit

for tool in docker yq python3; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
docker compose version >/dev/null 2>&1 || { echo "docker compose 없음" >&2; exit 2; }

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

# render <docker compose 인자>...: 셸 변수가 env 파일보다 우선하므로 환경을 비움. profile이 붙은 서비스도 모두 펼침
render() {
  env -i PATH="$PATH" HOME="$HOME" docker compose --profile '*' "$@" config --format json
}

# rules <렌더링 JSON>: 어긴 곳마다 stderr에 한 줄. 하나라도 있으면 1
rules() {
  yq '(.images[], .composeImages[]) | .repository + ":" + .tag + "@" + .digest' versions.yaml >"$tmp/images"
  PYTHONUTF8=1 python3 - "$1" "$tmp/images" <<'PY'
import hashlib
import ipaddress
import json
import os
import re
import sys
from collections import Counter

with open(sys.argv[1], encoding="utf-8") as f:
    project = json.load(f)
with open(sys.argv[2], encoding="utf-8") as f:
    pinned = set(f.read().split())

services = project["services"]
configs = project.get("configs") or {}
private = [ipaddress.ip_network(n) for n in
           ("127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7")]
secret_name = re.compile(r"(PASSWORD|SECRET|TOKEN|SALT|PRIVATE_KEY|ENCRYPTION_KEY|ACCESS_KEY|ACCESS_KEY_ID|API_KEY)$",
                         re.I)
always_ok = re.compile(r"(^|;|\|\||\n)\s*((/usr)?/bin/)?(true|:|exit\s+0)\s*;?\s*$")
pg_dirs = ("/var/lib/postgresql/data", "/var/lib/postgresql/wal")
sockets = ("/run/docker.sock", "/var/run/docker.sock")
errors = []
proxies = {n for n in project.get("networks") or {} if n.startswith("egress-")}

waited = {name for s in services.values() for name, d in (s.get("depends_on") or {}).items()
          if d["condition"] == "service_completed_successfully"}


def positive(value):
    return value is not None and float(value) > 0


def closed_address(value):
    try:
        ip = ipaddress.ip_address(value)
    except ValueError:
        return False
    return any(ip in net for net in private)


def noop(test):
    if test[0] == "CMD-SHELL":
        script = test[1]
    elif len(test) > 3 and os.path.basename(test[1]) in ("sh", "bash") and re.fullmatch(r"-\w*c", test[-2]):
        script = test[-1]
    else:
        script = " ".join(test[1:])
    return bool(always_ok.search(script))


def reaches_socket(source):
    source = os.path.normpath(source)
    return os.path.basename(source) == "docker.sock" or \
        any(s.startswith(source.rstrip("/") + "/") for s in sockets)


# 설정 이름순으로 <이름>\0<내용>\0을 이은 SHA-256의 앞 12자리
def config_hash(names):
    h = hashlib.sha256()
    for name in sorted(names):
        c = configs[name]
        if "file" in c:
            with open(c["file"], "rb") as f:
                content = f.read()
        else:
            content = c["content"].replace("$$", "$").encode()
        h.update(name.encode() + b"\0" + content + b"\0")
    return h.hexdigest()[:12]


def pg_sources(service):
    return {v["target"].rstrip("/"): os.path.normpath(v["source"]) for v in service.get("volumes") or []
            if v.get("source") and v["target"].rstrip("/") in pg_dirs}


# 백업 컨테이너(<이름>-backup)는 자기 Postgres와 같은 볼륨을 씀
pg_use = Counter(source for source, _ in {(source, name.removesuffix("-backup")) for name, s in services.items()
                                          for source in pg_sources(s).values()})

# 바깥 경로가 있는 네트워크와 거기에 붙을 수 있는 서비스 하나
external = {"edge": "proxy", "backup": "backup-relay", "replication": "postgres-peer"}

for name, s in services.items():
    def bad(text):
        errors.append(f"{name}: {text}")

    one_shot = s.get("restart") == "no" and name in waited
    if not one_shot:
        if s.get("restart") != "unless-stopped":
            bad("재시작 정책이 unless-stopped가 아님")
        health = s.get("healthcheck") or {}
        test = health.get("test") or ["NONE"]
        if health.get("disable") or test[0] == "NONE":
            bad("헬스체크 없음")
        elif noop(test):
            bad("항상 성공하는 헬스체크")

    for port in s.get("ports") or []:
        if name not in ("proxy", "postgres-peer"):
            bad(f"포트 공개 금지: {port.get('published', port['target'])}")
        elif not closed_address(port.get("host_ip", "")):
            bad(f"외부에 열린 포트: {port.get('host_ip') or '0.0.0.0'}")

    limits = ((s.get("deploy") or {}).get("resources") or {}).get("limits") or {}
    for key, label in (("cpus", "CPU"), ("memory", "메모리"), ("pids", "프로세스 수")):
        if not positive(limits.get(key)):
            bad(f"{label} 상한 없음")

    mode = s.get("network_mode")
    networks = s.get("networks") or {}
    if mode and mode != "none":
        bad(f"network_mode {mode} 금지")
    if not mode and (not networks or "default" in networks):
        bad("네트워크를 지정하지 않음")
    for network, only in external.items():
        if network in networks and name != only:
            bad(f"{network} 네트워크는 {only}만")
    # egress-<구성요소> 프록시만 바깥 경로(egress)를 갖고 자기 네트워크 하나에서만 요청을 받음
    own = {n for n in networks if n.startswith("egress-")}
    if name in proxies:
        if set(networks) != {"egress", name}:
            bad(f"프록시의 네트워크는 egress와 {name}만")
    elif "egress" in networks:
        bad("egress 네트워크는 egress-* 프록시만")
    elif len(own) > 1:
        bad(f"egress-* 네트워크가 둘 이상: {', '.join(sorted(own))}")

    if "build" in s or s.get("image") not in pinned:
        bad(f"versions.yaml에 없는 이미지: {'build' if 'build' in s else s.get('image')}")

    for key, value in (s.get("environment") or {}).items():
        if secret_name.search(key) and value != "":
            bad(f"환경 변수에 비밀값: {key}")
        # 서버 인증서와 호스트 이름을 확인하지 않는 Postgres 접속
        modes = [value] if key == "PGSSLMODE" else re.findall(r"\bsslmode=([\w-]*)", value or "")
        if any(mode != "verify-full" for mode in modes):
            bad(f"Postgres 접속이 verify-full이 아님: {key}")

    if "ALL" not in (s.get("cap_drop") or []):
        bad("cap_drop ALL 없음")
    if "no-new-privileges:true" not in (s.get("security_opt") or []):
        bad("no-new-privileges 없음")
    if s.get("privileged") or s.get("pid") or s.get("ipc", "private") not in ("private", "none"):
        bad("privileged·pid·ipc 공유 금지")
    if s.get("use_api_socket") or any(v["type"] == "bind" and reaches_socket(v["source"])
                                      for v in s.get("volumes") or []):
        bad("docker.sock 마운트 금지")

    logging = s.get("logging") or {}
    options = logging.get("options") or {}
    if logging.get("driver") != "json-file" or not options.get("max-size") or not options.get("max-file"):
        bad("로그 회전 없음")

    for other, d in (s.get("depends_on") or {}).items():
        if d["condition"] not in ("service_healthy", "service_completed_successfully"):
            bad(f"depends_on {other}: 헬스 조건 없음")

    # 같은 경로를 두 Postgres가 써도 거부
    sources = pg_sources(s)
    if sources and (len(set(sources.values())) < len(pg_dirs) or any(pg_use[v] > 1 for v in sources.values())):
        bad("데이터·WAL 볼륨이 나뉘지 않음")

    if s.get("configs"):
        want = config_hash(c["source"] for c in s["configs"])
        if (s.get("labels") or {}).get("bot-platform.config") != want:
            bad(f"bot-platform.config 라벨이 설정 내용과 다름. 기대값 {want}")

for name, network in (project.get("networks") or {}).items():
    if name not in external and name != "egress" and not network.get("internal"):
        errors.append(f"네트워크 {name}: internal 아님")
    if network.get("internal") and \
            (network.get("driver_opts") or {}).get("com.docker.network.bridge.gateway_mode_ipv4") != "isolated":
        errors.append(f"네트워크 {name}: 호스트에 닿을 수 있음(gateway_mode_ipv4가 isolated가 아님)")

for line in errors:
    print(line, file=sys.stderr)
sys.exit(1 if errors else 0)
PY
}

if [ ${#env_args[@]} -gt 0 ]; then
  render "${env_args[@]}" "${files[@]}" >"$tmp/check.json" || exit 1
  rules "$tmp/check.json" || exit 1
  # 서버를 잃으면 백업도 잃음(ADR-0004)
  if [ "$(yq -p=json -oy '.services.runtime-pg.environment.POSTGRES_BACKUP_ENDPOINT_URL' "$tmp/check.json")" = none ]; then
    echo "원격 백업 저장소 없음: POSTGRES_BACKUP_ENDPOINT_URL" >&2
    exit 1
  fi
  echo "규칙 통과"
  exit 0
fi

local_args=(--env-file env/local.env -f compose/compose.yaml)
site=tests/fixtures/compose/company-site.env
company_args=(--env-file env/company.env --env-file "$site" -f compose/compose.yaml)
pair_env=tests/fixtures/compose/company-pair.env

# 어떤 규칙도 어기지 않는 서비스의 본문. 테스트가 이름을 붙이고 한 곳만 바꿈
busybox=$(yq '.images[] | select(.name == "busybox") | .repository + ":" + .tag + "@" + .digest' versions.yaml)
good="
    image: $busybox
    restart: unless-stopped
    healthcheck: {test: [CMD, test, -e, /tmp]}
    cap_drop: [ALL]
    security_opt: ['no-new-privileges:true']
    logging: {driver: json-file, options: {max-size: 10m, max-file: '5'}}
    networks: [app]
    deploy: {resources: {limits: {cpus: '0.1', memory: 16M, pids: 16}}}"

# with <override 내용>: 정상 구성에 override 하나를 더해 규칙을 돌리고 stderr를 $tmp/err에 둠
with() {
  printf '%s\n' "$1" >"$tmp/override.yaml"
  render "${local_args[@]}" -f "$tmp/override.yaml" >"$tmp/override.json" || return 2
  rules "$tmp/override.json" 2>"$tmp/err"
}

# rejects <override 내용> <기대하는 stderr 전체>
rejects() {
  with "$1"
  local rc=$?
  [ "$rc" -eq 1 ] || { echo "종료 코드 $rc, 기대값 1"; cat "$tmp/err"; return 1; }
  diff <(printf '%s\n' "$2") "$tmp/err"
}

accepts() {
  with "$1" || { cat "$tmp/err"; return 1; }
}

# ui <temporal-ui에 더할 항목> <기대하는 문구>
ui() {
  rejects "services: {temporal-ui: {$1}}" "temporal-ui: $2"
}

proxy_port() {
  printf 'services: {proxy: {ports: !override [%s]}}\n' "$1"
}

rules_pass_local() { render "${local_args[@]}" >"$tmp/local.json" && rules "$tmp/local.json"; }
rules_pass_company() { render "${company_args[@]}" >"$tmp/company.json" && rules "$tmp/company.json"; }

rules_pass_pair() {
  render "${company_args[@]}" --env-file "$pair_env" "${pair[@]}" >"$tmp/pair.json" && rules "$tmp/pair.json"
}
# pair.yaml의 포트도 사설 주소에만
rejects_replication_port_on_any_address() {
  { cat "$pair_env"; echo PG_REPLICATION_ADDRESS=0.0.0.0; } >"$tmp/open.env"
  render "${company_args[@]}" --env-file "$tmp/open.env" "${pair[@]}" >"$tmp/open.json" || return 1
  if rules "$tmp/open.json" 2>"$tmp/err"; then echo "통과함"; return 1; fi
  diff <(printf 'postgres-peer: 외부에 열린 포트: %s\n' 0.0.0.0 0.0.0.0 0.0.0.0 0.0.0.0) "$tmp/err"
}

rejects_missing_healthcheck() { ui 'healthcheck: !reset null' '헬스체크 없음'; }
rejects_disabled_healthcheck() {
  ui 'healthcheck: {disable: true}' '헬스체크 없음' &&
    ui 'healthcheck: !override {test: [NONE]}' '헬스체크 없음' &&
    ui 'healthcheck: !override {interval: 10s}' '헬스체크 없음'
}
rejects_noop_healthcheck() {
  local test
  for test in '[CMD, "true"]' '[CMD, /bin/true]' '"true"' '"exit 0"' '":"' '[CMD-SHELL, "wget -q x || true"]' \
    '[CMD-SHELL, "wget -q x; exit 0"]' '[CMD, sh, -c, "exit 0"]'; do
    ui "healthcheck: {test: $test}" '항상 성공하는 헬스체크' || { echo "$test"; return 1; }
  done
}

rejects_port_on_other_service() {
  ui 'ports: ["127.0.0.1:18080:8080"]' '포트 공개 금지: 18080' && ui 'ports: ["8080"]' '포트 공개 금지: 8080'
}
rejects_profiled_port() {
  rejects "services:
  debug:$good
    profiles: [debug]
    ports: ['8080:8080']" 'debug: 포트 공개 금지: 8080'
}
rejects_proxy_port_without_host_ip() { rejects "$(proxy_port '"443:8443"')" 'proxy: 외부에 열린 포트: 0.0.0.0'; }
rejects_proxy_port_on_any_address() {
  rejects "$(proxy_port '"0.0.0.0:443:8443"')" 'proxy: 외부에 열린 포트: 0.0.0.0' &&
    rejects "$(proxy_port '"[::]:443:8443"')" 'proxy: 외부에 열린 포트: ::'
}
rejects_proxy_port_on_public_address() {
  rejects "$(proxy_port '"203.0.113.10:443:8443"')" 'proxy: 외부에 열린 포트: 203.0.113.10' &&
    rejects "$(proxy_port '"172.32.0.1:443:8443"')" 'proxy: 외부에 열린 포트: 172.32.0.1'
}
accepts_proxy_port_on_loopback() { accepts "$(proxy_port '"127.0.0.1:8443:8443", "[::1]:8443:8443"')"; }
accepts_proxy_port_on_private_address() { accepts "$(proxy_port '"10.0.0.10:443:8443"')"; }

# limit <항목> <문구>: 지운 것과 0을 모두 거부
limit() {
  ui "deploy: {resources: {limits: {$1: !reset null}}}" "$2" && ui "deploy: {resources: {limits: {$1: $3}}}" "$2"
}
rejects_missing_cpus_limit() { limit cpus 'CPU 상한 없음' '"0"'; }
rejects_missing_memory_limit() { limit memory '메모리 상한 없음' '"0"'; }
rejects_missing_pids_limit() { limit pids '프로세스 수 상한 없음' -1; }
rejects_missing_deploy() {
  ui 'deploy: !reset null' $'CPU 상한 없음\ntemporal-ui: 메모리 상한 없음\ntemporal-ui: 프로세스 수 상한 없음'
}

rejects_host_network() { ui 'networks: !reset null, network_mode: host' 'network_mode host 금지'; }
rejects_shared_network() {
  ui 'networks: !reset null, network_mode: "service:pgbouncer"' 'network_mode service:pgbouncer 금지
temporal-ui: depends_on pgbouncer: 헬스 조건 없음'
}
rejects_external_network() { rejects 'networks: {data: {internal: false}}' '네트워크 data: internal 아님'; }
rejects_network_reaching_host() {
  rejects 'networks: {app: {driver_opts: !reset null}}' \
    '네트워크 app: 호스트에 닿을 수 있음(gateway_mode_ipv4가 isolated가 아님)'
}
rejects_edge() { ui 'networks: {edge: {}}' 'edge 네트워크는 proxy만'; }
rejects_backup_network() { ui 'networks: {backup: {}}' 'backup 네트워크는 backup-relay만'; }
rejects_replication_network() {
  rejects 'services: {runtime-pg: {networks: {replication: {}}}}
networks: {replication: {}}' 'runtime-pg: replication 네트워크는 postgres-peer만'
}
rejects_external_network_on_service() { ui 'networks: {egress: {}}' 'egress 네트워크는 egress-* 프록시만'; }
rejects_two_egress_networks() {
  ui 'networks: {egress-worker: {}, egress-guard: {}}' 'egress-* 네트워크가 둘 이상: egress-guard, egress-worker'
}
accepts_one_egress_network() { accepts 'services: {temporal-ui: {networks: {egress-worker: {}}}}'; }
rejects_shared_egress_proxy() {
  rejects 'services: {egress-worker: {networks: {app: {}}}}' \
    'egress-worker: 프록시의 네트워크는 egress와 egress-worker만'
}
rejects_default_network() {
  ui 'networks: !reset null' '네트워크를 지정하지 않음
네트워크 default: internal 아님'
}

rejects_missing_cap_drop() { ui 'cap_drop: !reset null' 'cap_drop ALL 없음'; }
rejects_new_privileges() { ui 'security_opt: !reset null' 'no-new-privileges 없음'; }
rejects_privileged() { ui 'privileged: true' 'privileged·pid·ipc 공유 금지'; }
rejects_host_pid() { ui 'pid: host' 'privileged·pid·ipc 공유 금지'; }
rejects_host_ipc() { ui 'ipc: host' 'privileged·pid·ipc 공유 금지'; }
rejects_docker_socket() {
  local source
  for source in /var/run/docker.sock /var/run / /home/user/.colima/default/docker.sock; do
    ui "volumes: ['$source:/host:ro']" 'docker.sock 마운트 금지' || { echo "$source"; return 1; }
  done
  ui 'use_api_socket: true' 'docker.sock 마운트 금지'
}

rejects_unknown_image() {
  local other
  other=${busybox%?}
  case $busybox in *0) other=${other}1 ;; *) other=${other}0 ;; esac
  ui "image: '$other'" "versions.yaml에 없는 이미지: $other" &&
    ui 'image: "docker.io/library/busybox:1.37.0"' 'versions.yaml에 없는 이미지: docker.io/library/busybox:1.37.0'
}
rejects_build() { ui 'build: {context: .}' 'versions.yaml에 없는 이미지: build'; }

rejects_restart() {
  ui 'restart: always' '재시작 정책이 unless-stopped가 아님' && ui 'restart: "no"' '재시작 정책이 unless-stopped가 아님'
}
rejects_unwaited_one_shot() {
  rejects "services:
  once:${good/restart: unless-stopped/restart: \"no\"}" 'once: 재시작 정책이 unless-stopped가 아님'
}

# !override가 없으면 병합이 옵션을 버려 드라이버 조건을 빼도 거부됨
rejects_other_log_driver() {
  ui 'logging: !override {driver: local, options: {max-size: 10m, max-file: "5"}}' '로그 회전 없음'
}
rejects_unrotated_logs() {
  ui 'logging: {options: {max-size: !reset null}}' '로그 회전 없음' &&
    ui 'logging: {options: {max-file: !reset null}}' '로그 회전 없음'
}

# 값은 메시지에 나오지 않음. 기대한 stderr 전체와 비교하므로 함께 확인됨
rejects_plain_secret() {
  local key
  for key in DB_PASSWORD CLIENT_SECRET GH_TOKEN APP_SALT TLS_PRIVATE_KEY APP_ENCRYPTION_KEY S3_ACCESS_KEY \
    S3_ACCESS_KEY_ID LLM_API_KEY; do
    ui "environment: {$key: leak-me}" "환경 변수에 비밀값: $key" || return 1
  done
  # 값을 적지 않으면 셸에서 넘어옴
  ui 'environment: {DB_PASSWORD: null}' '환경 변수에 비밀값: DB_PASSWORD'
}

rejects_unverified_postgres_tls() {
  local mode
  for mode in disable allow prefer require verify-ca; do
    ui "environment: {PGSSLMODE: $mode}" 'Postgres 접속이 verify-full이 아님: PGSSLMODE' || return 1
  done
  ui 'environment: {DATABASE_URL: "postgres://db/app?sslmode=require"}' 'Postgres 접속이 verify-full이 아님: DATABASE_URL' &&
    accepts 'services: {temporal-ui: {environment: {PGSSLMODE: verify-full}}}'
}

rejects_shared_data_and_wal() {
  rejects 'services: {runtime-pg: {volumes: ["runtime-pg-data:/var/lib/postgresql/wal"]}}' \
    'runtime-pg: 데이터·WAL 볼륨이 나뉘지 않음'
}
# 다른 Postgres의 백업 컨테이너가 같은 볼륨을 붙이는 실수
rejects_backup_of_other_postgres() {
  rejects 'services: {ontology-pg-backup: {volumes: ["runtime-pg-data:/var/lib/postgresql/data:ro"]}}' \
    'ontology-pg-backup: 데이터·WAL 볼륨이 나뉘지 않음
runtime-pg: 데이터·WAL 볼륨이 나뉘지 않음
runtime-pg-backup: 데이터·WAL 볼륨이 나뉘지 않음'
}
rejects_missing_wal_volume() {
  rejects 'services: {runtime-pg: {volumes: !override ["runtime-pg-data:/var/lib/postgresql/data"]}}' \
    'runtime-pg: 데이터·WAL 볼륨이 나뉘지 않음'
}

rejects_stale_config_label() {
  cp compose/postgres/entrypoint.sh "$tmp/entrypoint.sh"
  echo '# 바뀜' >>"$tmp/entrypoint.sh"
  local want name lines=
  want=$( (printf 'postgres-entrypoint\0'; cat "$tmp/entrypoint.sh"
    printf '\0postgres-lib\0'; cat compose/postgres/lib.sh; printf '\0') |
    python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:12])')
  for name in langfuse ontology runtime temporal; do
    lines="$lines${lines:+$'\n'}${name}-pg: bot-platform.config 라벨이 설정 내용과 다름. 기대값 $want"
  done
  rejects "configs: {postgres-entrypoint: {file: '$tmp/entrypoint.sh'}}" "$lines"
}

rejects_started_dependency() {
  ui 'depends_on: {temporal: {condition: service_started}}' 'depends_on temporal: 헬스 조건 없음'
}

render_ignores_shell_variables() (
  render "${local_args[@]}" >"$tmp/plain.json" || exit 1
  export RUNTIME_PG_MEMORY=1M PG_INIT=deny
  render "${local_args[@]}" | cmp - "$tmp/plain.json"
)

# max_connections에서 스키마 작업과 관리 접속 몫 10개를 남김
temporal_pool_fits_postgres() {
  render "${local_args[@]}" >"$tmp/pool.json" || return 1
  yq -p=json -oy '.configs.temporal-config.content' "$tmp/pool.json" | sed 's/{{.*}}/x/' >"$tmp/temporal.yaml"
  local pool limit
  pool=$(yq '.persistence.datastores[].sql.maxConns' "$tmp/temporal.yaml" |
    awk '!/^[1-9][0-9]*$/ { exit 1 } { t += $1 } END { print t + 0 }') ||
    { echo "maxConns가 없는 저장소가 있음"; return 1; }
  pool=$((pool * $(yq '.services | length' "$tmp/temporal.yaml")))
  limit=$(yq -p=json -oy '.services.temporal-pg.command[]' "$tmp/pool.json" | sed -n 's/^-cmax_connections=//p')
  if [ "$pool" -eq 0 ] || [ "$pool" -gt $((limit - 10)) ]; then
    echo "연결 상한 ${pool}, max_connections ${limit}"
    return 1
  fi
}

temporal_shards_match_chart() {
  local shards
  shards=$(yq '.configs.temporal-config.content' compose/data.yaml | sed -n 's/^ *numHistoryShards: //p')
  [ -n "$shards" ] &&
    [ "$shards" = "$(yq '.temporal.server.config.persistence.numHistoryShards' charts/bot-platform/values.yaml)" ]
}

pairs() { grep -v -e '^#' -e '^$' "$1"; }
keys() { pairs "$1" | cut -d= -f1; }

env_same_keys() {
  [ -z "$(keys env/local.env | sort | uniq -d)" ] || { echo "두 번 적은 키가 있음"; return 1; }
  diff <(keys env/company.env) <(keys env/local.env)
}
env_values_differ() {
  local same
  same=$(comm -12 <(pairs env/company.env | sort) <(pairs env/local.env | sort))
  [ -z "$same" ] || { echo "값이 같음: $same"; return 1; }
}
env_has_no_secret_keys() {
  ! keys env/company.env | grep -E '(PASSWORD|SECRET|TOKEN|SALT|PRIVATE_KEY|ENCRYPTION_KEY|ACCESS_KEY|ACCESS_KEY_ID|API_KEY)$'
}

# 아직 읽는 Compose 파일이 없어도 되는 키. 읽는 이슈는 계약 문서의 「뒤 작업이 읽는 키」 표
pending='TEMPORAL_HOST CODEC_HOST LANGFUSE_URL
OIDC_ISSUER_URL OIDC_ADMIN_GROUP OIDC_VIEWER_GROUP
OTEL_COLLECTOR_CPUS OTEL_COLLECTOR_MEMORY OTEL_COLLECTOR_DATA
LANGFUSE_WEB_CPUS LANGFUSE_WEB_MEMORY LANGFUSE_WORKER_CPUS LANGFUSE_WORKER_MEMORY
CLICKHOUSE_CPUS CLICKHOUSE_MEMORY CLICKHOUSE_DATA
CLICKHOUSE_KEEPER_CPUS CLICKHOUSE_KEEPER_MEMORY CLICKHOUSE_KEEPER_DATA
VALKEY_CPUS VALKEY_MEMORY VALKEY_DATA SEAWEEDFS_CPUS SEAWEEDFS_MEMORY SEAWEEDFS_DATA'

# 주석과 $$를 뺀 보간 자리
interpolations() { sed -e 's/^ *#.*//' -e 's/\$\$//g' compose/*.yaml | grep -oE '\$[^}]*\}?'; }

env_keys_used_or_pending() {
  interpolations | sed -E 's/^\$\{?([A-Za-z0-9_]+).*/\1/' | sort -u >"$tmp/used"
  keys env/local.env | sort >"$tmp/declared"
  [ -s "$tmp/used" ] || { echo "Compose가 읽는 키를 찾지 못함"; return 1; }
  [ -z "$(comm -23 "$tmp/used" "$tmp/declared")" ] ||
    { echo "env에 없는 키:"; comm -23 "$tmp/used" "$tmp/declared"; return 1; }
  comm -13 "$tmp/used" "$tmp/declared" >"$tmp/unused"
  # shellcheck disable=SC2086  # 목록을 단어로 나눔
  comm -23 "$tmp/unused" <(printf '%s\n' $pending | sort) >"$tmp/stray"
  [ ! -s "$tmp/stray" ] || { echo "읽는 곳이 없는 키:"; cat "$tmp/stray"; return 1; }
}
variables_are_required() {
  ! interpolations | grep -vE '^\$\{[A-Z0-9_]+:\?\}$'
}

company_blank_keys_match_site() {
  diff <(pairs env/company.env | sed -n 's/=$//p') <(keys "$site") && ! pairs "$site" | grep '=$'
}
company_without_site_rejected() {
  if render --env-file env/company.env -f compose/compose.yaml >/dev/null 2>"$tmp/err"; then
    echo "렌더링이 성공함"
    return 1
  fi
  # 빈 키가 여럿이면 Compose가 먼저 알리는 키는 실행마다 다를 수 있음
  sed -n 's/.*required variable \([A-Z0-9_]*\) is missing a value.*/\1/p' "$tmp/err" |
    grep -qxF "$(pairs env/company.env | sed -n 's/=$//p')" || { cat "$tmp/err"; return 1; }
}

service_defined_once() {
  yq -N '.services // {} | keys | .[]' compose/*.yaml | sort >"$tmp/names"
  uniq -d "$tmp/names" >"$tmp/twice"
  cat "$tmp/twice"
  [ -s "$tmp/names" ] && [ ! -s "$tmp/twice" ]
}
networks_in_root_only() {
  local found
  found=$(for f in compose/*.yaml; do [ "$(yq 'has("networks")' "$f")" = false ] || echo "$f"; done)
  [ "$found" = compose/compose.yaml ] || { echo "$found"; return 1; }
}
no_dotenv_in_compose_dir() { [ ! -e compose/.env ]; }

# memory_total <env 파일> <상한 MiB>
memory_total() {
  local total
  total=$(pairs "$1" | sed -n 's/^[A-Z_]*_MEMORY=//p' |
    awk '/^[0-9]+G$/ { t += $1 * 1024; next } /^[0-9]+M$/ { t += $1; next } { exit 1 } END { print t + 0 }') || return 1
  echo "$1: ${total}MiB, 상한 $2MiB"
  [ "$total" -gt 0 ] && [ "$total" -le "$2" ]
}
memory_limits_fit_server() { memory_total env/local.env 10240 && memory_total env/company.env 36864; }

check_command() {
  local out
  out=$(tests/compose.sh check env/company.env "$site" 2>&1) || { echo "$out"; return 1; }
  ! tests/compose.sh check env/company.env >/dev/null 2>&1 || { echo "빈 값을 통과시킴"; return 1; }
  out=$(tests/compose.sh check --pair env/company.env "$site" "$pair_env" 2>&1) || { echo "$out"; return 1; }
  { cat "$site"; echo POSTGRES_BACKUP_ENDPOINT_URL=none; } >"$tmp/no-remote.env"
  if tests/compose.sh check env/company.env "$tmp/no-remote.env" >/dev/null 2>"$tmp/err"; then
    echo "원격 저장소 없이 통과시킴"
    return 1
  fi
  diff <(echo '원격 백업 저장소 없음: POSTGRES_BACKUP_ENDPOINT_URL') "$tmp/err" || return 1
  # 두 Postgres가 같은 디스크 경로를 쓰는 실수
  { cat "$site"; echo ONTOLOGY_PG_DATA=/srv/bot-platform/data/runtime-pg/; } >"$tmp/shared.env"
  if tests/compose.sh check env/company.env "$tmp/shared.env" >/dev/null 2>"$tmp/err"; then
    echo "같은 경로를 통과시킴"
    return 1
  fi
  diff <(printf '%s: 데이터·WAL 볼륨이 나뉘지 않음\n' ontology-pg ontology-pg-backup runtime-pg runtime-pg-backup) "$tmp/err"
}

ran=0 failed=0
for t in rules_pass_local rules_pass_company rules_pass_pair rejects_replication_port_on_any_address \
  rejects_missing_healthcheck rejects_disabled_healthcheck rejects_noop_healthcheck \
  rejects_port_on_other_service rejects_profiled_port rejects_proxy_port_without_host_ip \
  rejects_proxy_port_on_any_address rejects_proxy_port_on_public_address \
  accepts_proxy_port_on_loopback accepts_proxy_port_on_private_address \
  rejects_missing_cpus_limit rejects_missing_memory_limit rejects_missing_pids_limit rejects_missing_deploy \
  rejects_host_network rejects_shared_network rejects_external_network rejects_network_reaching_host rejects_edge \
  rejects_backup_network rejects_replication_network rejects_external_network_on_service \
  rejects_two_egress_networks accepts_one_egress_network rejects_shared_egress_proxy rejects_default_network \
  rejects_missing_cap_drop rejects_new_privileges rejects_privileged rejects_host_pid rejects_host_ipc \
  rejects_docker_socket rejects_unknown_image rejects_build rejects_restart rejects_unwaited_one_shot \
  rejects_other_log_driver rejects_unrotated_logs rejects_plain_secret rejects_unverified_postgres_tls \
  rejects_shared_data_and_wal rejects_backup_of_other_postgres rejects_missing_wal_volume rejects_stale_config_label rejects_started_dependency \
  render_ignores_shell_variables temporal_pool_fits_postgres temporal_shards_match_chart \
  env_same_keys env_values_differ env_has_no_secret_keys env_keys_used_or_pending variables_are_required \
  company_blank_keys_match_site company_without_site_rejected \
  service_defined_once networks_in_root_only no_dotenv_in_compose_dir memory_limits_fit_server check_command; do
  ran=$((ran + 1))
  if "$t" >"$tmp/out" 2>&1; then
    echo "ok $t"
  else
    echo "FAIL $t"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
