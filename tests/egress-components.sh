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

kind create cluster --name "$cluster" --image "$node_image" --wait 180s || exit 1
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager --version "$(yq '.prerequisites[0].version' versions.yaml)" \
  -n cert-manager --create-namespace -f charts/cert-manager-values.yaml --wait >/dev/null || die "cert-manager"

helm install bot-platform "$chart" -n "$ns" --create-namespace -f values-local.yaml --set tags.data=false \
  --wait --timeout 5m >/dev/null || die "1단계: 운영자, 정책, 프록시"
echo "ok 운영자와 프록시가 준비됨"

# 시험용 비밀값, 인증서(#9), DB(#19). 이미 차트가 만들면 건너뜀
yq '.secrets[].keys[].env | select(. != null)' secrets.schema.yaml | while read -r name; do
  # OpenSearch는 대소문자, 숫자, 기호가 섞인 비밀번호만 받음
  case $name in OPENSEARCH_*) prefix=Aa1- ;; *) prefix='' ;; esac
  echo "$name=$prefix$(openssl rand -hex 32)"
done >"$tmp/env"
chmod 600 "$tmp/env"
local/secrets.sh k8s --context "kind-$cluster" --env "$tmp/env" >/dev/null || die "비밀값"
{
  printf '%s\n' '{apiVersion: cert-manager.io/v1, kind: Issuer, metadata: {name: self}, spec: {selfSigned: {}}}' --- \
    '{apiVersion: cert-manager.io/v1, kind: Issuer, metadata: {name: ca}, spec: {ca: {secretName: test-ca}}}' --- \
    '{apiVersion: cert-manager.io/v1, kind: Certificate, metadata: {name: ca}, spec: {isCA: true, commonName: ca, secretName: test-ca, issuerRef: {name: self}}}'
  for name in internode frontend web; do
    echo '---'
    echo "{apiVersion: cert-manager.io/v1, kind: Certificate, metadata: {name: temporal-$name}, spec: {secretName: temporal-$name-tls, dnsNames: [temporal-$name], usages: [server auth, client auth], issuerRef: {name: ca}}}"
  done
  for name in temporal langfuse; do
    cat <<YAML
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: $name-pg}
spec:
  instances: 2
  imageName: $(yq '.postgres.image | .repository + ":" + .tag' "$chart/values.yaml")
  bootstrap: {initdb: {database: $name, owner: $name, postInitSQL: [CREATE DATABASE temporal_visibility OWNER $name]}}
  storage: {size: 1Gi}
YAML
  done
} >"$tmp/fixtures.yaml"
k apply -f "$tmp/fixtures.yaml" >/dev/null || die "인증서와 DB"
k wait cluster --all --for=condition=Ready --timeout=5m || die "Postgres 두 인스턴스 복제"
echo "ok Postgres가 준비됨"

helm upgrade bot-platform "$chart" -n "$ns" -f values-local.yaml --timeout 12m >/dev/null || die "2단계 설치와 버킷 생성"
k wait clickhousecluster,keepercluster --all --for=condition=Ready --timeout=5m || die "ClickHouse"
k wait job -l app.kubernetes.io/name=temporal --for=condition=Complete --timeout=5m || die "Temporal 스키마"
for name in $(k get deployment,statefulset -o name); do
  k rollout status "$name" --timeout=8m || die "$name"
done
echo "ok 모든 구성요소가 준비됨"
k exec deployment/bot-platform-temporal-admintools -- temporal operator cluster health || die "admintools → frontend"
echo "ok admintools가 frontend에 닿음"
