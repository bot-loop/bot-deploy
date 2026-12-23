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
k wait certificate --all --for=condition=Ready --timeout=3m >/dev/null || die "인증서"
echo "ok 운영자와 프록시, 인증서가 준비됨"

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
k wait databaserole --all --for=jsonpath='{.status.applied}'=true --timeout=3m || die "서비스 역할"
# 마이그레이션 Job이 하는 일. CNPG의 DB 소유자도 권한을 줄 수 있음
for db in runtime ontology; do
  k exec -i "$db-pg-1" -c postgres -- psql -Xq1 -v ON_ERROR_STOP=1 -d "$db" -c "SET ROLE $db" -f - <"sql/roles/$db.sql" ||
    die "$db 권한"
done
# CNPG가 만든 비밀번호와 마이그레이션 Job이 붙이는 CA로 접속됨
password=$(k get secret bot-approval-db -o jsonpath='{.data.password}' | base64 -d)
[ "$(k get secret runtime-pg-server-tls -o jsonpath='{.data.ca\.crt}' | base64 -d)" = \
  "$(k exec runtime-pg-1 -c postgres -- cat /controller/certificates/server-ca.crt)" ] || die "runtime-pg-server-tls가 서버의 CA가 아님"
[ "$(k exec runtime-pg-1 -c postgres -- env PGPASSWORD="$password" psql -XAtq -d \
  'host=runtime-pg-rw hostaddr=127.0.0.1 user=bot_approval dbname=runtime sslmode=verify-full sslrootcert=/controller/certificates/server-ca.crt' \
  -c "SELECT current_user, rolsuper OR rolcreatedb OR rolcreaterole FROM pg_roles WHERE rolname = current_user")" = 'bot_approval|f' ] ||
  die "bot_approval 접속"
members="SELECT count(*) FROM pg_auth_members JOIN pg_roles r ON r.oid = member WHERE rolname = 'ontology_sync'"
[ "$(k exec ontology-pg-1 -c postgres -- psql -XAtq -d postgres -c "$members")" = 13 ] || die "ontology_sync의 출처 역할"
echo "ok 서비스 역할이 만들어지고 verify-full로 접속됨"
k wait clickhousecluster,keepercluster --all --for=condition=Ready --timeout=5m || die "ClickHouse"
k wait job -l app.kubernetes.io/name=temporal --for=condition=Complete --timeout=5m || die "Temporal 스키마"
for name in $(k get deployment,statefulset,daemonset -o name); do
  k rollout status "$name" --timeout=8m || die "$name"
done
echo "ok 모든 구성요소가 준비됨"
k logs deployment/bot-platform-obs-daily | grep -F 'ok 개인정보 가림' || die "obs-daily → Collector → Langfuse → ClickHouse"
echo "ok Collector로 보낸 trace가 ClickHouse에 저장됨"
k exec deployment/bot-platform-temporal-admintools -- temporal operator cluster health || die "admintools → frontend"
echo "ok admintools가 frontend에 닿음"
