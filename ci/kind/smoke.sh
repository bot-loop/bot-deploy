#!/usr/bin/env bash
# values-local.yaml로 kind에 설치하고 데이터 구성요소와 Collector가 준비됐는지 확인. 하나라도 아니면 1로 끝남
# 사용법: ci/kind/smoke.sh
#   노드 하나짜리 클러스터를 만들고 끝나면 지움. 이미지를 받을 인터넷과 메모리 12GiB쯤이 필요
#   실패하면 이벤트와 파드 로그를 out/kind-smoke.<임의 문자>에 남김
# 단계 함수는 step이 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
# shellcheck source=tests/lib/live.sh
. tests/lib/live.sh

chart=charts/bot-platform
ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5

for tool in helm yq kind kubectl docker crane go python3 openssl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

tmp=$(mktemp -d)
cluster=kind-smoke-$$
export KUBECONFIG="$tmp/kubeconfig"
forward=
cleanup() {
  [ -z "$forward" ] || kill "$forward" 2>/dev/null
  kind delete cluster --name "$cluster" >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

k() { kubectl -n "$ns" "$@"; }

# 설치. 순서와 명령은 docs/design/tasks/dp-umbrella.md 「설치 명령」

cluster_is_created() { kind create cluster --name "$cluster" --image "$node_image" --wait 180s; }

images_are_loaded() {
  yq 'del(.composeImages)' versions.yaml >"$tmp/images.yaml" && local/preload.sh --kind "$cluster" "$tmp/images.yaml"
}

cert_manager_is_installed() {
  helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
    --version "$(yq '.prerequisites[] | select(.name == "cert-manager") | .version' versions.yaml)" \
    -n cert-manager --create-namespace -f charts/cert-manager-values.yaml --wait &&
    kubectl apply -f compose/tls/clusterissuer-local.yaml
}

operators_are_installed() {
  helm install bot-platform "$chart" -n "$ns" --create-namespace -f values-local.yaml \
    --set tags.data=false,tags.services=false --wait &&
    k wait certificate --all --for=condition=Ready --timeout=3m
}

secrets_are_created() {
  random_env >"$tmp/env" && chmod 600 "$tmp/env" &&
    local/secrets.sh k8s --context "kind-$cluster" --env "$tmp/env"
}

data_is_installed() {
  helm upgrade bot-platform "$chart" -n "$ns" -f values-local.yaml --set tags.services=false --wait --timeout 20m
}

# 확인. --wait은 운영자가 만든 리소스의 상태를 모두 보지는 않아 따로 봄

postgres_clusters_are_ready() {
  yq '.postgres.clusters | keys | .[] | . + "-pg"' values-local.yaml | sort >"$tmp/want" &&
    k get clusters.postgresql.cnpg.io -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' >"$tmp/got" || return 1
  if [ ! -s "$tmp/want" ] || ! diff "$tmp/want" <(sort "$tmp/got"); then
    echo "Cluster 목록이 values-local.yaml과 다름"
    return 1
  fi
  k wait clusters.postgresql.cnpg.io --all --for=condition=Ready --timeout=5m &&
    k wait databaseroles.postgresql.cnpg.io --all --for=jsonpath='{.status.applied}'=true --timeout=3m
}

temporal_frontend_answers() {
  local health
  k wait job -l app.kubernetes.io/name=temporal --for=condition=Complete --timeout=5m &&
    k rollout status deployment/bot-platform-temporal-frontend --timeout=5m || return 1
  health=$(k exec deployment/bot-platform-temporal-admintools -- temporal operator cluster health) || return 1
  [ "$health" = SERVING ] || { echo "frontend의 응답: ${health}"; return 1; }
}

workloads_are_ready() {
  local names name
  k wait clickhousecluster,keepercluster --all --for=condition=Ready --timeout=5m || return 1
  names=$(k get deployment,statefulset,daemonset -o name) && [ -n "$names" ] || return 1
  for name in $names; do k rollout status "$name" --timeout=5m || return 1; done
}

# 적재하지 않은 이미지는 노드가 레지스트리에서 받아 옴. versions.yaml에서 빠진 이미지가 여기서 드러남
no_image_is_pulled_by_node() {
  kubectl get events -A --field-selector reason=Pulled \
    -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' >"$tmp/pulled" || return 1
  [ -s "$tmp/pulled" ] || { echo "Pulled 이벤트가 없음"; return 1; }
  ! grep 'Successfully pulled' "$tmp/pulled"
}

# until_ok <횟수> <명령>...: 3초 간격으로 다시 함
until_ok() {
  local left=$1
  shift
  until "$@"; do
    left=$((left - 1))
    [ "$left" -gt 0 ] || { echo "시간 초과: $*"; return 1; }
    sleep 3
  done
}

forwarded_port() {
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$tmp/forward")
  [ -n "$port" ]
}
# 예제 기록의 span은 실행 하나와 단계 둘
example_run_is_stored() {
  [ "$(k exec "$clickhouse" -- clickhouse-client --password "$password" \
    -q "SELECT uniqExact(span_id) FROM events_full WHERE trace_id = '$trace'")" = 3 ]
}

# 기본 거부 정책은 파드 사이의 통신만 막으므로 port-forward로 보냄. botrecord-emit은 평문 http를 루프백에만 보냄
collector_receives_example_run() {
  local port trace clickhouse password
  build_example_run "$tmp/emit" || return 1
  k port-forward --address 127.0.0.1 service/bot-platform-otel-collector :4318 >"$tmp/forward" 2>&1 &
  forward=$!
  until_ok 10 forwarded_port || { cat "$tmp/forward"; return 1; }
  "$tmp/emit/botrecord-emit" -endpoint "http://127.0.0.1:$port/v1/traces" -service kind-smoke \
    <"$tmp/emit/run.json" >"$tmp/emitted" || { cat "$tmp/emitted" "$tmp/forward"; return 1; }
  trace=$(sed -n 's/.*trace_id=\([0-9a-f]*\).*/\1/p' "$tmp/emitted")
  [ -n "$trace" ] || { echo "trace_id가 없음"; cat "$tmp/emitted"; return 1; }
  clickhouse=$(k get pods -l clickhouse.com/role=clickhouse-server -o name) && [ -n "$clickhouse" ] &&
    password=$(k get secret langfuse-clickhouse -o jsonpath='{.data.password}' | base64 -d) || return 1
  until_ok 60 example_run_is_stored
}

diagnose() {
  local logs
  mkdir -p out && logs=$(mktemp -d out/kind-smoke.XXXXXX) || return
  kubectl get events -A --sort-by=.lastTimestamp >"$logs/events.txt"
  kubectl get pods -A -o wide >"$logs/pods.txt"
  k describe pods >"$logs/pods-describe.txt"
  k get clusters.postgresql.cnpg.io,clickhousecluster,keepercluster -o yaml >"$logs/clusters.yaml"
  # 파드마다 이전 컨테이너까지의 로그와 kubelet, containerd 로그
  kind export logs "$logs/nodes" --name "$cluster"
  kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp | tail -30
  cat "$logs/pods.txt"
  echo "이벤트와 로그: $logs"
}

ran=0 failed=0
step() {
  local start=$SECONDS
  ran=$((ran + 1))
  if "$1" >"$tmp/out" 2>&1; then
    echo "ok $1 ($((SECONDS - start))초)"
  else
    echo "FAIL $1 ($((SECONDS - start))초)"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
    return 1
  fi
}

# 설치가 실패하면 뒤 단계의 실패는 원인을 가림
for t in cluster_is_created images_are_loaded cert_manager_is_installed operators_are_installed secrets_are_created \
  data_is_installed; do
  step "$t" || break
done
if [ "$failed" -eq 0 ]; then
  for t in postgres_clusters_are_ready temporal_frontend_answers workloads_are_ready no_image_is_pulled_by_node \
    collector_receives_example_run; do
    step "$t"
  done
fi
echo "${ran}개 실행, ${failed}개 실패"
if [ "$failed" -gt 0 ]; then
  diagnose 2>&1 | sed 's/^/    /'
  exit 1
fi
