#!/usr/bin/env bash
# 개인 맥의 kind에 values-local.yaml을 설치. 쿠버네티스 동작을 볼 때만 씀. 다시 실행하면 마지막 단계만 적용
# 설치 순서와 명령은 docs/design/tasks/dp-umbrella.md 「설치 명령」. 확인은 local/doctor.sh --kind, 정리는 local/down.sh --kind
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=local/lib.sh
. local/lib.sh

[ $# -eq 0 ] || die "사용법: local/kind-up.sh"
need docker yq crane openssl kind kubectl helm
engine_has "$kind_gib" >&2 || exit 1
store_keeps_digests >&2 || exit 1

# listenAddress를 생략하면 kind가 0.0.0.0에 엶
open=$(yq '((.networking.apiServerAddress // "127.0.0.1"), (.nodes[].extraPortMappings[] | .listenAddress // "0.0.0.0")) |
  select(. != "127.0.0.1")' local/kind.yaml)
[ -z "$open" ] || die "local/kind.yaml이 127.0.0.1이 아닌 주소에 포트를 엶: ${open}"

k() { kubectl -n "$ns" "$@"; }

nodes=$(cluster_nodes)
[ -z "$nodes" ] || cluster_is_ours >&2 || exit 1
make_env

while read -r archive; do
  if [ ! -f "$chart/charts/$archive" ]; then
    helm dependency build "$chart"
    break
  fi
done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")

# 사용자의 kubeconfig와 현재 컨텍스트를 바꾸지 않음
export KUBECONFIG="$kind_dir/kubeconfig"
if [ -z "$nodes" ]; then
  yq '.nodes[].image' local/kind.yaml | sort -u | as_versions >"$tmp/node.yaml"
  local/preload.sh "$tmp/node.yaml"
  mkdir -p "$kind_dir"
  kind create cluster --name "$cluster" --config local/kind.yaml --wait 180s
else
  kind export kubeconfig --name "$cluster"
fi
yq 'del(.composeImages)' versions.yaml >"$tmp/images.yaml"
local/preload.sh --kind "$cluster" "$tmp/images.yaml"

# 마지막으로 적용한 값의 태그로 어느 단계까지 왔는지 앎
status=$(helm list -n "$ns" -f '^bot-platform$' -o json | yq -p=json -oy '.[].status')
data=false services=false
if [ -n "$status" ]; then
  helm get values bot-platform -n "$ns" -o json >"$tmp/values.json"
  data=$(yq -p=json -oy '.tags.data' "$tmp/values.json")
  services=$(yq -p=json -oy '.tags.services' "$tmp/values.json")
fi
case "$status $data" in
  ' false' | deployed\ * | 'failed true') ;;
  *) die "끝나지 않은 설치가 있음(릴리스 상태 ${status}). local/down.sh --kind로 지우고 다시 설치" ;;
esac

if [ -z "$status" ]; then
  helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
    --version "$(yq '.prerequisites[] | select(.name == "cert-manager") | .version' versions.yaml)" \
    -n cert-manager --create-namespace -f charts/cert-manager-values.yaml --wait
  kubectl apply -f compose/tls/clusterissuer-local.yaml
  helm install bot-platform "$chart" -n "$ns" --create-namespace -f values-local.yaml \
    --set tags.data=false,tags.services=false --wait
fi
k wait certificate --all --for=condition=Ready --timeout=3m
local/secrets.sh k8s --context "kind-$cluster"
# 서비스를 켠 뒤에 2단계를 적용하면 도는 서비스가 지워짐
if [ "$services" = false ]; then
  helm upgrade bot-platform "$chart" -n "$ns" -f values-local.yaml --set tags.services=false --wait --timeout 20m
fi
k wait databaseroles.postgresql.cnpg.io --all --for=jsonpath='{.status.applied}'=true --timeout=3m
helm upgrade bot-platform "$chart" -n "$ns" -f values-local.yaml --wait --timeout 20m
echo "설치 끝. 확인은 local/doctor.sh --kind, kubectl은 export KUBECONFIG=${KUBECONFIG}"
