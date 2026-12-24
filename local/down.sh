#!/usr/bin/env bash
# local/up.sh와 local/kind-up.sh가 띄운 것만 정리
# 사용법: local/down.sh [--volumes]   Compose 컨테이너와 네트워크. --volumes면 데이터 볼륨도
#         local/down.sh --kind        kind 클러스터. 데이터도 함께 지워짐
# .env, 비밀값 파일, 적재한 이미지는 남김
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=local/lib.sh
. local/lib.sh

usage='사용법: local/down.sh [--volumes | --kind]'
[ $# -le 1 ] || die "$usage"
need docker yq
case ${1:-} in
  '') dc down --remove-orphans ;;
  --volumes) dc down --remove-orphans --volumes ;;
  --kind)
    need kind
    nodes=$(cluster_nodes)
    if [ -n "$nodes" ]; then
      cluster_is_ours >&2 || exit 1
      KUBECONFIG="$kind_dir/kubeconfig" kind delete cluster --name "$cluster"
    else
      echo "kind 클러스터 없음: ${cluster}"
    fi
    rm -rf "${kind_dir:?}"
    ;;
  *) die "$usage" ;;
esac
