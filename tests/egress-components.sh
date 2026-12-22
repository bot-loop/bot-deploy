#!/usr/bin/env bash
# 기본 거부 정책 아래에서 차트의 구성요소가 서로 닿아 준비 상태가 되는지 kind에 설치해 확인
# 정책이 필요한 경로를 막으면 준비 상태가 되지 않아 실패함. 이미지를 받을 인터넷과 메모리 12GiB쯤이 필요
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5

for tool in helm yq kind kubectl docker openssl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

tmp=$(mktemp -d)
cluster=egress-components-$$
export KUBECONFIG="$tmp/kubeconfig"
# shellcheck disable=SC2329 # trap이 부름
cleanup() {
  kind delete cluster --name "$cluster" >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

k() { kubectl -n "$ns" "$@"; }
die() {
  echo "FAIL $*"
  k get pods -o wide
  k get events --field-selector type=Warning | tail -40
  k get pods --no-headers | awk '$4 > 0 { print $1 }' | while read -r pod; do
    echo "--- $pod"
    k logs "$pod" --all-containers --previous --tail=20
  done
  exit 1
}

printf '%s\n' 'kind: Cluster' 'apiVersion: kind.x-k8s.io/v1alpha4' \
  'nodes: [{role: control-plane}, {role: worker}, {role: worker}, {role: worker}]' >"$tmp/kind.yaml"
kind create cluster --name "$cluster" --image "$node_image" --config "$tmp/kind.yaml" --wait 180s || exit 1
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager --version "$(yq '.prerequisites[0].version' versions.yaml)" \
  -n cert-manager --create-namespace -f charts/cert-manager-values.yaml --wait >/dev/null || die "cert-manager"
kubectl apply -f compose/tls/clusterissuer-local.yaml >/dev/null || die "발급자"

helm install bot-platform "$chart" -n "$ns" --create-namespace -f values-local.yaml --set tags.data=false \
  --wait --timeout 5m >/dev/null || die "1단계: 운영자, 정책, 프록시"
echo "ok 운영자와 프록시가 준비됨"

# 시험용 비밀값
yq '.secrets[].keys[].env | select(. != null)' secrets.schema.yaml | while read -r name; do
  # OpenSearch는 대소문자, 숫자, 기호가 섞인 비밀번호만 받음
  case $name in
    OPENSEARCH_*) prefix=Aa1- ;;
    LANGFUSE_PROJECT_PUBLIC_KEY) prefix=pk-lf- ;;
    LANGFUSE_PROJECT_SECRET_KEY) prefix=sk-lf- ;;
    *) prefix='' ;;
  esac
  echo "$name=$prefix$(openssl rand -hex 32)"
done >"$tmp/env"
chmod 600 "$tmp/env"
local/secrets.sh k8s --context "kind-$cluster" --env "$tmp/env" >/dev/null || die "비밀값"

# runtime-pg는 복제 경로까지 확인하려고 3인스턴스로 둠
helm upgrade bot-platform "$chart" -n "$ns" -f values-local.yaml --set postgres.clusters.runtime.instances=3 \
  --timeout 12m >/dev/null || die "2단계 설치와 버킷 생성"
k wait cluster --all --for=condition=Ready --timeout=8m || die "Postgres와 복제"
k wait clickhousecluster,keepercluster --all --for=condition=Ready --timeout=5m || die "ClickHouse"
k wait job -l app.kubernetes.io/name=temporal --for=condition=Complete --timeout=5m || die "Temporal 스키마"
for name in $(k get deployment,statefulset -o name); do
  k rollout status "$name" --timeout=8m || die "$name"
done
echo "ok 모든 구성요소가 준비됨"
k logs deployment/bot-platform-obs-daily | grep -F 'ok 개인정보 가림' || die "obs-daily → Collector → Langfuse → ClickHouse"
echo "ok Collector로 보낸 trace가 ClickHouse에 저장됨"
k exec deployment/bot-platform-temporal-admintools -- temporal operator cluster health || die "admintools → frontend"
echo "ok admintools가 frontend에 닿음"
