#!/usr/bin/env bash
# local/의 기동, 정리, 점검 스크립트 검사. 저장소의 임시 사본에서 돌리고 docker·colima·kind·helm·kubectl·crane은 가짜라 컨테이너를 띄우지 않음
# docker compose config만 실제 docker를 씀. 실제 기동은 .github/workflows/local.yml
# 테스트 함수는 마지막 반복문에서 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

for tool in docker yq python3 openssl git; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
mkdir -p "$tmp/bin" "$tmp/repo"
git ls-files -co --exclude-standard -z | xargs -0 tar cf - | tar xf - -C "$tmp/repo" || exit 2
smoke_node_image=$(sed -n 's/^node_image=//p' ci/kind/smoke.sh)
REAL_DOCKER=$(command -v docker)
export REAL_DOCKER STATE="$tmp/state"
cd "$tmp/repo" || exit 2

cat >"$tmp/bin/docker" <<'FAKE'
#!/usr/bin/env bash
echo "docker $*" >>"$STATE/calls"
[ ! -e "$STATE/down" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
case "$1 $2" in
  "context show") cat "$STATE/context" ;;
  "info -f")
    case $3 in
      '{{.MemTotal}}') cat "$STATE/memory" ;;
      '{{.DriverStatus}}') cat "$STATE/store" ;;
      *) echo 29.5.2 ;;
    esac
    ;;
  "version -f") echo arm64 ;;
  "volume ls") cat "$STATE/volumes" ;;
  "ps -aq") cat "$STATE/nodes" ;;
  "image inspect") ! grep -qxF "$3" "$STATE/missing" ;;
  "exec "*) ! grep -qxF "${!#}" "$STATE/missing" ;;
  "inspect -f") cat "$STATE/ports" ;;
  "inspect "*) cat "$STATE/containers.json" ;;
  "compose "*)
    case " $* " in
      *" config "*) exec "$REAL_DOCKER" "$@" ;;
      *" ps "*) [ ! -s "$STATE/containers.json" ] || echo container ;;
    esac
    ;;
  *) exit 64 ;;
esac
FAKE
cat >"$tmp/bin/colima" <<'FAKE'
#!/usr/bin/env bash
echo "colima $*" >>"$STATE/calls"
[ "$*" = "list --json" ] || exit 64
echo '{"name":"other","status":"Stopped","cpus":1,"memory":1073741824}'
echo '{"name":"default","status":"Running","cpus":4,"memory":10737418240}'
FAKE
cat >"$tmp/bin/kind" <<'FAKE'
#!/usr/bin/env bash
echo "kind $* KUBECONFIG=${KUBECONFIG:-}" >>"$STATE/calls"
case "$1 $2" in
  "create cluster") echo node >"$STATE/nodes" ;;
  "get nodes") echo bot-platform-control-plane ;;
esac
FAKE
cat >"$tmp/bin/helm" <<'FAKE'
#!/usr/bin/env bash
echo "helm $*" >>"$STATE/calls"
case "$1 $2" in
  "list -n") cat "$STATE/release" ;;
  "get values") cat "$STATE/values" ;;
esac
FAKE
cat >"$tmp/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "kubectl $*" >>"$STATE/calls"
case "$*" in
  "get pods -A -o json") cat "$STATE/pods.json" ;;
  *"wait clusters.postgresql.cnpg.io,"*) [ ! -e "$STATE/data-not-ready" ] ;;
esac
FAKE
cat >"$tmp/bin/crane" <<'FAKE'
#!/usr/bin/env bash
echo "crane $*" >>"$STATE/calls"
exit 1
FAKE
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"

# 테스트마다 새 상태: 메모리가 넉넉한 colima, 모든 이미지, 컨테이너와 클러스터 없음
setup() {
  rm -rf "${STATE:?}" out .env charts/bot-platform/charts
  mkdir "$STATE"
  : | tee "$STATE/calls" "$STATE/volumes" "$STATE/nodes" "$STATE/missing" "$STATE/ports" >"$STATE/containers.json"
  echo colima >"$STATE/context"
  gib 16 >"$STATE/memory"
  echo '[[driver-type io.containerd.snapshotter.v1]]' >"$STATE/store"
  echo '[]' >"$STATE/release"
  echo '{}' >"$STATE/values"
}
# gib <수> [<천분율>]: 바이트
gib() { echo $(($1 * 1073741824 * ${2:-1000} / 1000)); }

called() { grep -qE -- "$1" "$STATE/calls" || { echo "부르지 않음: $1"; cat "$STATE/calls"; return 1; }; }
not_called() { ! grep -E -- "$1" "$STATE/calls"; }
# 앞 줄이 뒤 줄보다 먼저 나오는지
in_order() {
  local last=0 at pattern
  for pattern in "$@"; do
    at=$(grep -nE -- "$pattern" "$STATE/calls" | tail -1 | cut -d: -f1)
    [ "${at:-0}" -gt "$last" ] || { echo "순서가 다름: $pattern"; cat "$STATE/calls"; return 1; }
    last=$at
  done
}
changes='^(docker (compose.* (up|run|down|pull)|load|run)|crane|kind (create|delete)|helm (install|upgrade|dep)|kubectl .*apply)'
# refuses <출력에 있어야 하는 문구> <명령>...: 1로 끝나고 아무것도 띄우거나 만들지 않음
refuses() {
  local want=$1 rc
  shift
  "$@" >"$tmp/log" 2>&1
  rc=$?
  if [ "$rc" -ne 1 ] || ! grep -qF -- "$want" "$tmp/log"; then echo "종료 코드 ${rc}, 문구 없음: ${want}"; cat "$tmp/log"; return 1; fi
  not_called "$changes" || { echo "거부하기 전에 실행함"; return 1; }
  [ ! -e out ] || { echo "거부하기 전에 out을 만듦"; return 1; }
}

up_starts_in_order() {
  local/up.sh || return 1
  in_order '^docker info ' '^docker image inspect ' ' up -d --wait$' && not_called '^(crane|kind|helm)' &&
    local/secrets.sh check && certs_are_valid
}
# 맥에서는 검사도 up.sh가 고른 openssl로 함
certs_are_valid() {
  # shellcheck source=/dev/null
  (. local/lib.sh && use_openssl && compose/tls/certs.sh check out/secrets && compose/proxy/cert.sh check out/secrets webhook.localhost)
}
# 맥처럼 PATH에는 LibreSSL만 있고 OpenSSL은 brew의 폴더에만 있음
up_finds_homebrew_openssl() {
  local real
  # shellcheck source=/dev/null
  real=$(. local/lib.sh && use_openssl && command -v openssl) || return 1
  mkdir -p "$STATE/path" "$STATE/keg/bin" || return 1
  # shellcheck disable=SC2016  # 가짜 openssl이 풂
  printf '#!/usr/bin/env bash\n[ "$1" = version ] || exit 64\necho LibreSSL 3.3.6\n' >"$STATE/path/openssl"
  # shellcheck disable=SC2016  # 가짜 brew가 풂
  printf '#!/usr/bin/env bash\n[ "$*" = "--prefix openssl@3" ] && echo "$STATE/keg"\n' >"$STATE/path/brew"
  chmod +x "$STATE/path/openssl" "$STATE/path/brew"
  PATH="$STATE/path:$PATH" refuses "brew install openssl@3" local/up.sh || return 1
  ln -s "$real" "$STATE/keg/bin/openssl"
  PATH="$STATE/path:$PATH" local/up.sh && certs_are_valid
}
up_makes_private_env_once() {
  local/up.sh || return 1
  [ -n "$(find .env -perm 600)" ] && grep -qx 'OBS_ALERT_WEBHOOK_URL=none' .env && cp .env "$STATE/env" || return 1
  echo data >"$STATE/volumes"
  local/up.sh && cmp .env "$STATE/env"
}
# 새로 만든 비밀번호로는 남은 데이터를 열 수 없음
up_refuses_new_env_over_old_data() {
  echo runtime-pg-data >"$STATE/volumes"
  refuses "이전 데이터 볼륨이 남아 있음" local/up.sh && [ ! -e .env ] || return 1
  : >"$STATE/volumes"
  echo node >"$STATE/nodes"
  refuses "kind 클러스터가 남아 있음" local/up.sh && [ ! -e .env ]
}
up_refuses_small_memory() {
  gib 6 962 >"$STATE/memory"
  refuses "VM에 필요한 값은 10GiB" local/up.sh || return 1
  gib 10 940 >"$STATE/memory"
  refuses "VM에 필요한 값은 10GiB" local/up.sh || return 1
  # 10GiB를 준 VM에서 커널 몫이 빠진 값
  gib 10 962 >"$STATE/memory"
  local/up.sh
}
kind_refuses_small_memory() {
  gib 10 >"$STATE/memory"
  refuses "VM에 필요한 값은 12GiB" local/kind-up.sh
}
refuses_old_image_store() {
  echo '[[Backing Filesystem extfs] [Supports d_type true]]' >"$STATE/store"
  refuses "containerd 이미지 저장소를 쓰지 않음" local/up.sh && refuses "containerd 이미지 저장소를 쓰지 않음" local/kind-up.sh
}
refuses_when_engine_is_down() {
  touch "$STATE/down"
  refuses "docker에 연결하지 못함" local/up.sh && refuses "docker에 연결하지 못함" local/kind-up.sh &&
    refuses "docker에 연결하지 못함" local/doctor.sh
}
up_refuses_open_port() {
  local address
  for address in 0.0.0.0 192.168.0.10 ::; do
    PROXY_BIND_ADDRESS=$address refuses "proxy ${address}:8443" local/up.sh || return 1
  done
}
# deploy.sh가 pair.yaml을 더하면 렌더링에 없던 복제 포트가 열림
up_ignores_pair_variables() {
  PG_PEER_ADDRESS=10.0.0.11 PG_REPLICATION_ADDRESS=0.0.0.0 PG_PEER_SOURCE=10.0.0.11 local/up.sh && called ' up -d --wait$' && not_called pair.yaml
}
kind_refuses_open_port() {
  local expression rc=0
  cp local/kind.yaml "$STATE/kind.yaml"
  for expression in '.networking.apiServerAddress = "0.0.0.0"' \
    '.nodes[0].extraPortMappings = [{"containerPort": 80, "hostPort": 8080}]' \
    '.nodes[0].extraPortMappings = [{"containerPort": 80, "hostPort": 8080, "listenAddress": "127.0.0.1"}, {"containerPort": 81, "hostPort": 8081, "listenAddress": "0.0.0.0"}]'; do
    yq "$expression" "$STATE/kind.yaml" >local/kind.yaml
    refuses "127.0.0.1이 아닌 주소에 포트를 엶: 0.0.0.0" local/kind-up.sh || rc=1
  done
  yq '.nodes[0].extraPortMappings = [{"containerPort": 80, "hostPort": 8080, "listenAddress": "127.0.0.1"}]' "$STATE/kind.yaml" >local/kind.yaml
  local/kind-up.sh || rc=1
  cp "$STATE/kind.yaml" local/kind.yaml
  return "$rc"
}
kind_uses_the_smoke_node_image() {
  [ "$(yq '.nodes[].image' local/kind.yaml)" = "docker.io/$smoke_node_image" ]
}

data_off='helm install bot-platform .*tags.data=false,tags.services=false'
services_off='helm upgrade bot-platform .*--set tags.services=false'
last='helm upgrade bot-platform .*-f values-local.yaml --wait'
kind_installs_in_three_steps() {
  KUBECONFIG=$STATE/mine local/kind-up.sh || return 1
  in_order '^helm dependency build' '^kind create cluster --name bot-platform --config local/kind.yaml' 'install cert-manager .*--version v' \
    'apply -f compose/tls/clusterissuer-local.yaml' "$data_off" 'wait certificate' '--context kind-bot-platform apply' "$services_off" \
    'wait databaseroles' "$last" || return 1
  # 사용자의 kubeconfig를 건드리지 않음
  [ ! -e "$STATE/mine" ] && called "^kind create .* KUBECONFIG=$PWD/out/kind/kubeconfig$"
}
# again <릴리스 상태> <마지막 값>: 만든 클러스터에 다시 실행
again() {
  mkdir -p out/kind && echo node >"$STATE/nodes" && : >"$STATE/calls" || return 1
  local/random-env.sh >.env && chmod 600 .env || return 1
  echo "[{\"name\":\"bot-platform\",\"status\":\"$1\"}]" >"$STATE/release"
  echo "$2" >"$STATE/values"
  local/kind-up.sh
}
kind_rerun_keeps_services() {
  again deployed '{"tags":{"data":true,"services":true}}' && called "$last" && not_called "kind create|helm install|$services_off"
}
kind_rerun_continues_after_operators() {
  again deployed '{"tags":{"data":false,"services":false}}' && not_called 'kind create|helm install' && in_order "$services_off" "$last" &&
    again failed '{"tags":{"data":true,"services":false}}' && not_called 'kind create|helm install' && in_order "$services_off" "$last"
}
kind_refuses_half_installed_release() {
  local state
  for state in 'failed {"tags":{"data":false,"services":false}}' 'pending-upgrade {"tags":{"data":true,"services":true}}'; do
    if again "${state%% *}" "${state#* }" >"$tmp/log" 2>&1; then echo "성공함: $state"; return 1; fi
    grep -F "끝나지 않은 설치가 있음(릴리스 상태 ${state%% *})" "$tmp/log" && not_called 'helm (install|upgrade)' || return 1
  done
}
# 이름만 같은 남의 클러스터
foreign_cluster_is_left_alone() {
  echo node >"$STATE/nodes"
  local/random-env.sh >.env
  refuses "만들지 않은 kind 클러스터" local/kind-up.sh && refuses "만들지 않은 kind 클러스터" local/down.sh --kind
}

down_keeps_data_by_default() {
  local/down.sh && called '^docker compose .* down --remove-orphans$' && not_called '^kind' || return 1
  local/down.sh --volumes && called '^docker compose .* down --remove-orphans --volumes$' && not_called '^kind'
}
down_kind_deletes_only_own_cluster() {
  mkdir -p out/kind && echo node >"$STATE/nodes"
  local/down.sh --kind || return 1
  [ "$(grep '^kind' "$STATE/calls")" = "kind delete cluster --name bot-platform KUBECONFIG=$PWD/out/kind/kubeconfig" ] &&
    not_called '^docker compose' && [ ! -e out/kind ]
}
down_rejects_unknown_argument() { refuses 사용법 local/down.sh --all && refuses 사용법 local/down.sh --kind --volumes; }

# running [<yq 식>]: 모든 서비스가 정상인 컨테이너 목록을 식으로 바꿔 둠
running() {
  docker compose --env-file env/local.env -f compose/compose.yaml config --format json |
    yq -p=json -o=json '[.services | to_entries | .[] | {"Config": {"Labels": {"com.docker.compose.oneoff": "False",
      "com.docker.compose.service": .key}}, "State": {"Status": "running", "ExitCode": 0, "Health": {"Status": "healthy"}}, "once": .value.restart == "no"}] |
      (.[] | select(.once) | .State.Status) = "exited"' |
    yq -p=json -o=json "${1:-.}" >"$STATE/containers.json"
  echo '/bot-platform-proxy-1 127.0.0.1 8443' >"$STATE/ports"
}
kind_running() {
  mkdir -p out/kind && echo node >"$STATE/nodes"
  echo '/bot-platform-control-plane 127.0.0.1 40000' >"$STATE/ports"
  echo '[{"name":"bot-platform","status":"deployed"}]' >"$STATE/release"
  echo '{"items": [
    {"metadata": {"namespace": "a", "name": "web"}, "status": {"phase": "Running", "conditions": [{"type": "Ready", "status": "True"}]}},
    {"metadata": {"namespace": "a", "name": "job", "ownerReferences": [{"kind": "Job"}]}, "status": {"phase": "Failed"}}]}' >"$STATE/pods.json"
}
# finds <점검>: 그 점검 하나만 실패하고 1로 끝남
finds() {
  local want=$1 rc
  shift
  local/doctor.sh "$@" >"$tmp/log" 2>&1
  rc=$?
  if [ "$rc" -ne 1 ] || [ "$(sed -n 's/^FAIL //p' "$tmp/log")" != "$want" ]; then echo "종료 코드 $rc, 기대한 점검 $want"; cat "$tmp/log"; return 1; fi
}
doctor_passes_healthy_compose() {
  running || return 1
  local/doctor.sh >"$tmp/log" 2>&1 || { cat "$tmp/log"; return 1; }
  grep -x 'ok all_healthy' "$tmp/log" && grep -qx '    colima default: Running, 4 vCPU, 10GiB' "$tmp/log" &&
    grep -q '있음 ghcr.io/bot-loop/temporal-server:.*@sha256:' "$tmp/log" && grep -qx '모두 정상' "$tmp/log"
}
doctor_finds_compose_faults() {
  running && gib 6 >"$STATE/memory" && finds memory_is_enough || return 1
  setup && running && echo '[]' >"$STATE/store" && finds store_keeps_digests || return 1
  setup && running '.[0].State.Health.Status = "unhealthy"' && finds all_healthy || return 1
  setup && running && echo '/x 0.0.0.0 5432' >>"$STATE/ports" && finds compose_ports_are_loopback || return 1
  setup && running && yq '.images[] | select(.name == "busybox") | .repository + "@" + .digest' versions.yaml >"$STATE/missing" &&
    [ -s "$STATE/missing" ] && finds compose_images_are_loaded && grep '없음 .*busybox:' "$tmp/log"
}
doctor_reports_nothing_running() {
  ! local/doctor.sh >"$tmp/log" 2>&1 && grep -x 'FAIL all_healthy' "$tmp/log" && grep -x 'FAIL compose_ports_are_loopback' "$tmp/log" &&
    ! local/doctor.sh --kind >"$tmp/log" 2>&1 && grep -x 'FAIL kind_nodes_are_ours' "$tmp/log"
}
doctor_passes_healthy_kind() {
  kind_running
  local/doctor.sh --kind >"$tmp/log" 2>&1 || { cat "$tmp/log"; return 1; }
  grep -x 'ok pods_are_ready' "$tmp/log" && grep -qx '모두 정상' "$tmp/log"
}
doctor_finds_kind_faults() {
  kind_running && gib 10 >"$STATE/memory" && finds memory_is_enough --kind || return 1
  setup && kind_running && echo '/x 0.0.0.0 80' >>"$STATE/ports" && finds kind_ports_are_loopback --kind || return 1
  setup && kind_running && yq '.images[0] | .repository + "@" + .digest' versions.yaml >"$STATE/missing" &&
    finds kind_images_are_loaded --kind || return 1
  setup && kind_running && echo '[{"status":"failed"}]' >"$STATE/release" && finds release_is_deployed --kind || return 1
  setup && kind_running && echo '[]' >"$STATE/release" && finds release_is_deployed --kind || return 1
  setup && kind_running && touch "$STATE/data-not-ready" && finds data_is_ready --kind || return 1
  setup && kind_running && yq -i -o=json '.items[0].status.conditions[0].status = "False"' "$STATE/pods.json" &&
    finds pods_are_ready --kind && grep 'a/web Running Ready=False' "$tmp/log" || return 1
  setup && kind_running && yq -i -o=json '.items[0].status = {"phase": "Pending"}' "$STATE/pods.json" && finds pods_are_ready --kind
}
# 어느 스크립트도 colima를 시작, 정지하지 않음
colima_is_only_listed() {
  local/up.sh && local/kind-up.sh && running && local/doctor.sh && local/down.sh && local/down.sh --kind || return 1
  called '^colima list' && ! grep '^colima' "$STATE/calls" | grep -v '^colima list --json$'
}

ran=0 failed=0
for t in up_starts_in_order up_makes_private_env_once up_refuses_new_env_over_old_data up_refuses_small_memory \
  kind_refuses_small_memory up_finds_homebrew_openssl refuses_old_image_store refuses_when_engine_is_down up_refuses_open_port up_ignores_pair_variables kind_refuses_open_port \
  kind_uses_the_smoke_node_image kind_installs_in_three_steps kind_rerun_keeps_services kind_rerun_continues_after_operators \
  kind_refuses_half_installed_release foreign_cluster_is_left_alone down_keeps_data_by_default down_kind_deletes_only_own_cluster \
  down_rejects_unknown_argument doctor_passes_healthy_compose doctor_finds_compose_faults doctor_reports_nothing_running \
  doctor_passes_healthy_kind doctor_finds_kind_faults colima_is_only_listed; do
  ran=$((ran + 1))
  if setup && "$t" >"$tmp/out" 2>&1; then
    echo "ok $t"
  else
    echo "FAIL $t"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
