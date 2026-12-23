#!/usr/bin/env bash
# 마이그레이션 Job이 실패하면 도는 Deployment가 그대로인지 kind에서 확인. 계약은 docs/design/tasks/dp-migrate.md
# 노드 하나짜리 클러스터를 만들고 끝나면 지움. 한 시나리오라 앞 테스트가 실패하면 뒤도 실패함
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh
need docker helm yq go openssl kind kubectl crane

node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
ns=bot-platform
mkdir -p out
tmp=$(mktemp -d "$PWD/out/migrate-kind.XXXXXX")
tag=k$$
cluster=migrate-test-$$
export KUBECONFIG=$tmp/kubeconfig

cleanup() {
  kind delete cluster --name "$cluster" >/dev/null 2>&1
  docker image rm "test.invalid/migrate:$tag" "test.invalid/example:$tag"-v{1,2,3} >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

k() { kubectl -n "$ns" "$@"; }
sql() {
  k exec deploy/runtime-pg -- setpriv --reuid=postgres --regid=postgres --init-groups \
    psql -qXAt -v ON_ERROR_STOP=1 -d runtime -c "$1"
}
is() { [ "$1" = "$2" ] || { echo "기대값 $1"; echo "실제 값 $2"; return 1; }; }

# load <이미지>: 노드에 넣고 차트가 쓰는 <태그>@<다이제스트>를 $tmp/<저장소 이름>-<태그>에 적음
load() {
  local node=$cluster-control-plane repo=${1%:*} digest file
  docker save "$1" | docker exec -i "$node" ctr -n k8s.io images import - >/dev/null || return 1
  digest=$(docker exec "$node" ctr -n k8s.io images ls "name==$1" | awk 'NR == 2 {print $3}')
  [ -n "$digest" ] || { echo "$1: 노드에 없음"; return 1; }
  docker exec "$node" ctr -n k8s.io images tag --force "$1" "$repo@$digest" >/dev/null || return 1
  file=${1##*/}
  echo "${1##*:}@$digest" >"$tmp/${file/:/-}"
}

kind_cluster_ready() {
  local name
  kind create cluster --name "$cluster" --image "$node_image" --wait 180s &&
    build_images "$tmp/build" "$tag" && make_chart "$tmp/chart" || return 1
  yq '{"images": [.images[] | select(.name == "postgresql")]}' versions.yaml >"$tmp/images.yaml"
  local/preload.sh --kind "$cluster" "$tmp/images.yaml" || return 1
  load "test.invalid/migrate:$tag" && load "test.invalid/example:$tag-v1" && load "test.invalid/example:$tag-v2" ||
    return 1

  kubectl create namespace "$ns" &&
    make_secrets "$tmp" || return 1
  for name in runtime-pg-app runtime-pg-server-tls postgres-replication postgres-backup-cipher; do
    k create secret generic "$name" --from-file="$tmp/secrets/$name" || return 1
  done
  # 운영에서는 CNPG가 만드는 Secret
  k create secret generic runtime-pg-server-tls --from-file="$tmp/secrets/ca.crt" || return 1
  k create configmap postgres-entrypoint --from-file=entrypoint.sh=compose/postgres/entrypoint.sh \
    --from-file=lib.sh=compose/postgres/lib.sh || return 1
  image=$(yq '.images[0] | .repository + ":" + .tag + "@" + .digest' "$tmp/images.yaml") \
    yq '(select(.kind == "Deployment") | .spec.template.spec.containers[0].image) = strenv(image)' \
    "$fixtures/postgres.yaml" | k apply -f - || return 1
  k rollout status deploy/runtime-pg --timeout=180s &&
    sql 'CREATE ROLE bot_approval' && sql 'CREATE ROLE bot_runtime' # 운영에서는 DatabaseRole이 만듦
}

# deploy <v1|v2>
deploy() {
  helm upgrade --install bot-platform "$tmp/chart" -n "$ns" "${service_values[@]}" \
    --set-string "migrate.image.repository=test.invalid/migrate,migrate.image.tag=$(cat "$tmp/migrate-$tag")" \
    --set-string "example.image.tag=$(cat "$tmp/example-$tag-$1")" --wait --timeout 180s
}
# 이미지, 파드 UID, 재시작 횟수
identity() {
  k get deploy example -o jsonpath='{.spec.template.spec.containers[0].image}{" "}' &&
    k get pods -l app.kubernetes.io/name=example \
      -o jsonpath='{range .items[*]}{.metadata.uid}{" "}{.status.containerStatuses[0].restartCount}{end}'
}

# 정책이 막는 접속. runtime-pg 파드에서 CoreDNS의 지표 포트로
reaches_metrics() {
  local ip
  ip=$(kubectl -n kube-system get pods -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}') && [ -n "$ip" ] &&
    k exec deploy/runtime-pg -- timeout 3 bash -c "</dev/tcp/$ip/9153"
}
metrics_blocked() {
  local out
  out=$(reaches_metrics 2>&1) && return 1
  grep -qF 'exit code 124' <<<"$out"
}

# 설치 2단계. 기본 거부 정책이 실제로 막기 시작한 뒤에 서비스를 켜야 Job의 경로를 확인한 것이 됨
kind_data_stage_enforces_policies() {
  reaches_metrics || { echo "정책 전에는 닿아야 함"; return 1; }
  helm upgrade --install bot-platform "$tmp/chart" -n "$ns" "${service_values[@]}" --set tags.services=false \
    --wait --timeout 180s && wait_until 60 "정책 적용" metrics_blocked
}

kind_first_install() {
  deploy v1 || { k logs job/migrate-example --all-containers; return 1; }
  writes "note = 'v1'"
}

hold_lock() {
  k exec deploy/runtime-pg -- setpriv --reuid=postgres --regid=postgres --init-groups \
    env PGAPPNAME=holder psql -d runtime -c BEGIN -c 'SELECT count(*) FROM items' -c 'SELECT pg_sleep(600)' \
    >/dev/null 2>&1 &
  wait_until 20 "표 잠금" lock_held
}

kind_failed_job_keeps_old_service() {
  local before
  before=$(identity) && hold_lock || return 1
  if deploy v2; then echo "helm upgrade가 성공함"; return 1; fi
  k logs job/migrate-example -c migrate | tee "$tmp/log"
  grep -qF 'canceling statement due to lock timeout (SQLSTATE 55P03)' "$tmp/log" || return 1
  is "$before" "$(identity)" || return 1
  ! has_source_column || { echo "새 열이 생김"; return 1; }
  release_lock && writes "note = 'v1'"
}

kind_new_service_runs_after_success() {
  deploy v2 || { k logs job/migrate-example --all-containers; return 1; }
  has_source_column && writes "source = 'v2'"
}

run kind_cluster_ready kind_data_stage_enforces_policies kind_first_install kind_failed_job_keeps_old_service \
  kind_new_service_runs_after_success
finish
