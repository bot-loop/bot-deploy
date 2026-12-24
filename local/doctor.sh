#!/usr/bin/env bash
# 띄운 구성이 정상인지 점검. 하나라도 아니면 1. 아무것도 바꾸지 않음
# 사용법: local/doctor.sh          Compose
#         local/doctor.sh --kind   kind 클러스터
# 점검 함수는 check가 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit
# shellcheck source=local/lib.sh
. local/lib.sh

case "$#${1:-}" in
  0) gib=$compose_gib ;;
  1--kind) gib=$kind_gib ;;
  *) die "사용법: local/doctor.sh [--kind]" ;;
esac
need docker yq python3
[ $# -eq 0 ] || need kubectl helm

export KUBECONFIG="$kind_dir/kubeconfig"
# all_healthy를 읽음
# shellcheck source=/dev/null
. ci/compose/lib.sh

show_engine() {
  local profile
  if ! profile=$(colima_profile); then
    echo "docker 컨텍스트: $(docker context show)"
    return
  fi
  colima list --json >"$tmp/colima" || return 1
  profile=$profile yq -p=json -oy 'select(.name == strenv(profile)) | "colima " + .name + ": " + .status + ", " + .cpus +
    " vCPU, " + (.memory / 1073741824) + "GiB"' "$tmp/colima"
}

memory_is_enough() { engine_has "$gib"; }

# loopback_only <컨테이너 ID 목록>
loopback_only() {
  [ -n "$1" ] || { echo "컨테이너 없음"; return 1; }
  # shellcheck disable=SC2016  # $n은 docker 템플릿 변수
  xargs docker inspect -f '{{$n := .Name}}{{range .NetworkSettings.Ports}}{{range .}}{{$n}} {{.HostIp}} {{.HostPort}}{{"\n"}}{{end}}{{end}}' \
    <<<"$1" | sed '/^$/d' >"$tmp/ports" || return 1
  awk '$2 != "127.0.0.1" { print "127.0.0.1이 아닌 주소에 열린 포트: " $0; bad = 1 } END { exit bad }' "$tmp/ports"
}

# all_loaded <이미지 목록 파일> <명령>...: 이미지마다 명령 뒤에 repository@digest를 붙여 있는지 봄
all_loaded() {
  local ref rc=0 list=$1
  shift
  [ -s "$list" ] || { echo "이미지 목록이 비었음"; return 1; }
  while read -r ref; do
    if "$@" "$(sed -E 's/:[^:@]+@/@/' <<<"$ref")" >/dev/null 2>&1 </dev/null; then
      echo "있음 $ref"
    else
      echo "없음 $ref"
      rc=1
    fi
  done <"$list"
  return "$rc"
}

compose_images_are_loaded() {
  dc config --format json >"$tmp/config.json" &&
    yq -p=json -oy '.services[].image' "$tmp/config.json" | sort -u >"$tmp/images" || return 1
  all_loaded "$tmp/images" docker image inspect
}
compose_ports_are_loopback() {
  local ids
  ids=$(dc ps -q) && loopback_only "$ids"
}

kind_nodes_are_ours() {
  local nodes
  nodes=$(cluster_nodes) || return 1
  [ -n "$nodes" ] || { echo "kind 클러스터 없음: ${cluster}"; return 1; }
  cluster_is_ours
}
kind_images_are_loaded() {
  local node rc=0
  yq 'del(.composeImages)' versions.yaml >"$tmp/versions.yaml" && tools/images.sh "$tmp/versions.yaml" >"$tmp/images" || return 1
  for node in $(cluster_nodes); do
    all_loaded "$tmp/images" docker exec "$node" crictl inspecti -q || rc=1
  done
  return "$rc"
}
kind_ports_are_loopback() {
  local nodes
  nodes=$(cluster_nodes) && loopback_only "$nodes"
}
release_is_deployed() {
  local got
  got=$(helm list -n "$ns" -f '^bot-platform$' -o json | yq -p=json -oy '.[].status') || return 1
  [ "$got" = deployed ] || { echo "릴리스 상태: ${got:-없음}"; return 1; }
}
# 운영자가 만드는 리소스는 파드가 아예 없어도 드러나게 따로 봄
data_is_ready() {
  kubectl -n "$ns" wait clusters.postgresql.cnpg.io,clickhousecluster,keepercluster --all --for=condition=Ready --timeout=1s
}
# Job의 파드는 다시 시도하면 실패한 것이 남으므로 뺌
pods_are_ready() {
  kubectl get pods -A -o json >"$tmp/pods.json" || return 1
  yq -p=json -oy '.items[] | select(.metadata.ownerReferences[0].kind != "Job") |
    .metadata.namespace + "/" + .metadata.name + " " + .status.phase + " Ready=" +
    ((.status.conditions // [] | map(select(.type == "Ready")) | .[0].status) // "없음")' "$tmp/pods.json" >"$tmp/pods" || return 1
  [ -s "$tmp/pods" ] || { echo "파드 없음"; return 1; }
  ! grep -v ' Running Ready=True$' "$tmp/pods"
}

failed=0
check() {
  if "$1" >"$tmp/out" 2>&1; then
    echo "ok $1"
  else
    echo "FAIL $1"
    failed=$((failed + 1))
    sed 's/^/    /' "$tmp/out"
    return 1
  fi
  case $1 in *_images_are_loaded | show_engine) sed 's/^/    /' "$tmp/out" ;; esac
}

engine_answers "$gib" >&2 || exit 1
check show_engine
check memory_is_enough
check store_keeps_digests
if [ $# -eq 0 ]; then
  for t in compose_images_are_loaded all_healthy compose_ports_are_loopback; do check "$t"; done
elif check kind_nodes_are_ours; then
  for t in kind_ports_are_loopback kind_images_are_loaded release_is_deployed data_is_ready pods_are_ready; do check "$t"; done
fi
[ "$failed" -eq 0 ] || { echo "${failed}개 비정상"; exit 1; }
echo "모두 정상"
