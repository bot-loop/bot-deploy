#!/usr/bin/env bash
# versions.yaml의 이미지를 호스트에서 crane으로 받아 docker나 kind 노드에 적재
# 사용법: local/preload.sh [--kind <클러스터>] [versions.yaml]
#
# 고정한 인덱스와 이 기기 플랫폼의 manifest·blob만 담은 OCI 레이아웃을 만들어, 적재 뒤에도
# repository@digest로 참조되게 함. docker는 containerd 이미지 저장소가 필요함.
# kind load image-archive는 모든 플랫폼의 blob을 요구하므로 kind 노드에는 ctr로 직접 넣음
set -euo pipefail

die() {
  echo "$*" >&2
  exit 1
}

cluster=
if [ "${1:-}" = --kind ]; then
  cluster=${2:?--kind 뒤에 클러스터 이름이 필요함}
  shift 2
fi
[ $# -le 1 ] || die "사용법: local/preload.sh [--kind <클러스터>] [versions.yaml]"

for tool in crane docker yq ${cluster:+kind}; do
  command -v "$tool" >/dev/null || die "${tool} 없음"
done

refs=$("$(dirname "$0")/../tools/images.sh" "$@")
arch=$(docker version -f '{{.Server.Arch}}')
export arch

nodes=
if [ -n "$cluster" ]; then
  nodes=$(kind get nodes --name "$cluster" | sed '/external-load-balancer$/d')
  [ -n "$nodes" ] || die "kind 클러스터 ${cluster}의 노드가 없음"
fi

work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

# check <파일> <기대 다이제스트>
check() {
  [ -f "$1" ] || die "${ref}: blob ${2} 없음"
  local got
  got=sha256:$(sha256 "$1")
  [ "$got" = "$2" ] || die "${ref}: 다이제스트 불일치. 기대 ${2}, 받은 것 ${got}"
}

# $work/image.tar를 만듦. 받은 내용이 고정 다이제스트에서 이어지지 않으면 중단
fetch() {
  local lay=${work:?}/layout child blobs blob type
  rm -rf "${lay:?}"
  crane manifest "${repo}@${digest}" >"$work/top"
  check "$work/top" "$digest"
  if [ "$(yq -p=json -oy '.manifests | length' "$work/top")" -gt 0 ]; then
    child=$(yq -p=json -oy '[.manifests[] |
      select(.platform.os == "linux" and .platform.architecture == strenv(arch)) | .digest] | .[0]' "$work/top")
    [ "$child" != null ] || die "${ref}: linux/${arch} 이미지가 없음"
  else
    child=$digest
  fi

  crane pull --format=oci "${repo}@${child}" "$lay"
  check "$lay/blobs/sha256/${child#sha256:}" "$child"
  blobs=$(yq -p=json -oy '.config.digest, .layers[].digest' "$lay/blobs/sha256/${child#sha256:}")
  for blob in $blobs; do
    check "$lay/blobs/sha256/${blob#sha256:}" "$blob"
  done

  cp "$work/top" "$lay/blobs/sha256/${digest#sha256:}"
  type=$(yq -p=json -oy '.mediaType // "application/vnd.oci.image.index.v1+json"' "$work/top")
  printf '{"schemaVersion":2,"manifests":[{"mediaType":"%s","digest":"%s","size":%d,"annotations":{"io.containerd.image.name":"%s"}}]}' \
    "$type" "$digest" "$(wc -c <"$work/top")" "$tagged" >"$lay/index.json"
  tar -C "$lay" -cf "$work/image.tar" .
}

in_docker() {
  docker image inspect "${repo}@${digest}" >/dev/null 2>&1
}

# in_node <노드>
in_node() {
  docker exec "$1" crictl inspecti -q "${repo}@${digest}" >/dev/null 2>&1
}

load_docker() {
  docker load -q -i "$work/image.tar" >/dev/null
  in_docker || die "${ref}: 적재했지만 다이제스트로 참조되지 않음. docker의 containerd 이미지 저장소를 켜야 함"
}

# load_node <노드>
load_node() {
  local try=0
  docker exec -i "$1" ctr -n k8s.io images import - <"$work/image.tar" >/dev/null
  docker exec "$1" ctr -n k8s.io images tag --force "$tagged" "${repo}@${digest}" >/dev/null
  # CRI는 containerd 이벤트를 받아 늦게 반영함
  until in_node "$1"; do
    try=$((try + 1))
    [ "$try" -lt 10 ] || die "${ref}: ${1}에 적재했지만 다이제스트로 참조되지 않음"
    sleep 1
  done
}

for ref in $refs; do
  digest=${ref##*@}
  tagged=${ref%@*}
  repo=${tagged%:*}

  missing=
  if [ -z "$cluster" ]; then
    in_docker || missing=docker
  else
    for node in $nodes; do
      in_node "$node" || missing="$missing $node"
    done
  fi
  if [ -z "$missing" ]; then
    echo "있음 ${ref}"
    continue
  fi

  fetch
  if [ -z "$cluster" ]; then
    load_docker
  else
    for node in $missing; do
      load_node "$node"
    done
  fi
  echo "적재 ${ref}"
done
