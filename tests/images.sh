#!/usr/bin/env bash
# tools/images.sh와 local/preload.sh 검사. crane·docker·kind는 가짜를 써서 네트워크와 데몬이 필요 없음
set -uo pipefail
cd "$(dirname "$0")/.."
root=$PWD

command -v yq >/dev/null || { echo "yq 없음" >&2; exit 2; }

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
mkdir "$tmp/bin"

cat >"$tmp/bin/crane" <<'FAKE'
#!/usr/bin/env bash
# $REG/<sha256 hex>를 내용 검증 없이 돌려주는 레지스트리
set -eu
echo "crane $*" >>"$STATE/calls"
case "$1" in
  manifest) cat "$REG/${2##*@sha256:}" ;;
  pull)
    [ "$2" = --format=oci ]
    child=${3##*@sha256:}
    mkdir -p "$4/blobs/sha256"
    echo '{"imageLayoutVersion":"1.0.0"}' >"$4/oci-layout"
    for hex in "$child" $(yq -p=json -oy '.config.digest, .layers[].digest' "$REG/$child.orig" | sed 's/^sha256://'); do
      if [ -f "$REG/$hex" ]; then cp "$REG/$hex" "$4/blobs/sha256/$hex"; fi
    done
    ;;
  *) exit 64 ;;
esac
FAKE

cat >"$tmp/bin/docker" <<'FAKE'
#!/usr/bin/env bash
# $STATE/<위치>에 적재된 repository@digest를 적는 docker. 위치는 docker나 kind 노드 이름
set -eu
echo "docker $*" >>"$STATE/calls"

# unpack <tar> <위치>: 레이아웃을 풀고 이름과 다이제스트를 출력
unpack() {
  local dir=${STATE:?}/unpacked/${2:?} name digest
  rm -rf "${dir:?}" && mkdir -p "$dir" && tar -C "$dir" -xf "$1"
  [ -f "$dir/oci-layout" ]
  name=$(yq -p=json -oy '.manifests[0].annotations["io.containerd.image.name"]' "$dir/index.json")
  digest=$(yq -p=json -oy '.manifests[0].digest' "$dir/index.json")
  [ -f "$dir/blobs/sha256/${digest#sha256:}" ]
  echo "$name $digest"
}

case "$1 $2" in
  "version -f") echo arm64 ;;
  "image inspect") grep -qxF "$3" "$STATE/docker" ;;
  "load -q")
    out=$(unpack "$4" docker)
    read -r name digest <<<"$out"
    [ -n "${NO_DIGEST_REF:-}" ] || echo "${name%:*}@${digest}" >>"$STATE/docker"
    ;;
  "exec -i")
    [ "$4 $5 $6 $7 $8 $9" = "ctr -n k8s.io images import -" ]
    cat >"$STATE/$3.tar"
    unpack "$STATE/$3.tar" "$3" >"$STATE/$3.imported"
    ;;
  "exec "*)
    node=$2
    case "$3 $4" in
      "crictl inspecti") grep -qxF "$6" "$STATE/$node" ;;
      "ctr -n")
        read -r name digest <"$STATE/$node.imported"
        [ "$5 $6 $7 $8 $9 ${10}" = "k8s.io images tag --force $name ${name%:*}@${digest}" ]
        echo "${10}" >>"$STATE/$node"
        ;;
      *) exit 64 ;;
    esac
    ;;
  *) exit 64 ;;
esac
FAKE

cat >"$tmp/bin/kind" <<'FAKE'
#!/usr/bin/env bash
[ "$4" = lab ] && printf '%s\n' lab-control-plane lab-worker lab-external-load-balancer
exit 0
FAKE
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

# 내용을 가짜 레지스트리에 넣고 sha256 hex를 출력
put() {
  printf '%s' "$1" >"$REG/new"
  local hex
  hex=$(sha256 "$REG/new")
  mv "$REG/new" "$REG/$hex"
  echo "$hex"
}

# add_image <이름> [yq 경로]: 멀티 아키텍처 이미지를 만들어 $VERSIONS에 추가. INDEX, CHILD, CONFIG, LAYER에 hex
add_image() {
  local name=$1 list=${2:-.images}
  CONFIG=$(put "config-$name")
  LAYER=$(put "layer-$name")
  CHILD=$(put "{\"schemaVersion\":2,\"config\":{\"digest\":\"sha256:$CONFIG\"},\"layers\":[{\"digest\":\"sha256:$LAYER\"}]}")
  cp "$REG/$CHILD" "$REG/$CHILD.orig"
  INDEX=$(put "{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"manifests\":[
    {\"digest\":\"sha256:$(printf 'a%.0s' $(seq 64))\",\"platform\":{\"os\":\"linux\",\"architecture\":\"amd64\"}},
    {\"digest\":\"sha256:$CHILD\",\"platform\":{\"os\":\"linux\",\"architecture\":\"arm64\"}}]}")
  item="{\"name\":\"$name\",\"repository\":\"example.test/$name\",\"tag\":\"1.0\",\"digest\":\"sha256:$INDEX\"}" \
    yq -i "$list += [env(item)]" "$VERSIONS"
  REF="example.test/$name:1.0@sha256:$INDEX"
}

preload() {
  "$root/local/preload.sh" "$@" "$VERSIONS"
}

loads() {
  grep -cE '^docker (load|exec -i) ' "$STATE/calls"
}

# fails <stderr에 있어야 하는 문자열> <명령>...
fails() {
  local wanted=$1
  shift
  if "$@" >"$tmp/stdout" 2>"$tmp/err"; then
    echo "명령이 성공함: $*"
    return 1
  fi
  grep -qF -- "$wanted" "$tmp/err" || { echo "stderr에 없음: $wanted"; cat "$tmp/err"; return 1; }
}

# 테스트마다 새 레지스트리, 적재 상태, 이미지 둘(하나는 prerequisites)이 든 versions.yaml
setup() {
  REG=$tmp/$1/reg STATE=$tmp/$1/state VERSIONS=$tmp/$1/versions.yaml
  export REG STATE
  mkdir -p "$REG" "$STATE"
  touch "$STATE/calls" "$STATE/docker" "$STATE/lab-control-plane" "$STATE/lab-worker"
  echo '{"images": [], "prerequisites": [{"name": "pre", "images": []}]}' | yq -p=json -oy >"$VERSIONS"
  add_image pre '.prerequisites[0].images'
  PRE=$REF
  add_image app
  APP=$REF
}

repo_list_covers_versions_yaml() {
  local found want
  found=$("$root/tools/images.sh") || return 1
  want=$(yq '[.images[], .composeImages[], .prerequisites[].images[]] | length' versions.yaml)
  [ "$(printf '%s\n' "$found" | wc -l)" -eq "$want" ] || { echo "항목 수가 다름: ${want}"; return 1; }
  diff <(printf '%s\n' "$found" | sed 's/.*@//' | sort) \
    <(yq '(.images[], .composeImages[], .prerequisites[].images[]) | .digest' versions.yaml | sort)
}

compose_image_is_listed() {
  add_image only-compose .composeImages
  diff <("$root/tools/images.sh" "$VERSIONS") <(printf '%s\n' "$APP" "$REF" "$PRE")
}

added_image_is_listed_and_loaded() {
  preload >"$tmp/stdout" || return 1
  [ "$(loads)" -eq 2 ] || return 1
  add_image later
  diff <("$root/tools/images.sh" "$VERSIONS") <(printf '%s\n' "$APP" "$REF" "$PRE") || return 1
  : >"$STATE/calls"
  preload >"$tmp/stdout" || return 1
  diff "$tmp/stdout" <(printf '%s\n' "있음 $APP" "적재 $REF" "있음 $PRE") || return 1
  [ "$(loads)" -eq 1 ] && grep -qxF "example.test/later@sha256:${INDEX}" "$STATE/docker"
}

present_digest_is_not_fetched() {
  preload >/dev/null || return 1
  : >"$STATE/calls"
  preload >/dev/null || return 1
  ! grep -qE '^(crane|docker load)' "$STATE/calls"
}

layout_keeps_index_and_one_platform() {
  preload >/dev/null || return 1
  # 마지막에 적재한 것은 pre
  diff <(ls "$STATE/unpacked/docker/blobs/sha256" | sort) <(
    index=${PRE##*sha256:}
    child=$(yq -p=json -oy '.manifests[1].digest' "$REG/$index" | sed 's/^sha256://')
    { printf '%s\n' "$index" "$child"
      yq -p=json -oy '.config.digest, .layers[].digest' "$REG/$child" | sed 's/^sha256://'; } | sort)
}

never_pulls_with_docker() {
  preload >/dev/null || return 1
  preload --kind lab >/dev/null || return 1
  ! grep -qE '^docker (pull|exec .* pull)' "$STATE/calls"
}

single_manifest_digest_loads() {
  add_image solo
  yq -i "(.images[] | select(.name == \"solo\") | .digest) = \"sha256:${CHILD}\"" "$VERSIONS"
  preload >/dev/null || return 1
  grep -qxF "example.test/solo@sha256:${CHILD}" "$STATE/docker"
}

# rejects_tampered <INDEX|CHILD|CONFIG|LAYER>: 첫 이미지의 해당 내용을 바꾸면 아무것도 적재하지 않음
rejects_tampered() {
  yq -i '.prerequisites = []' "$VERSIONS"
  echo tampered >>"$REG/${!1}"
  fails "다이제스트 불일치" preload && [ "$(loads)" -eq 0 ]
}

rejects_tampered_on_kind() {
  echo tampered >>"$REG/$LAYER"
  yq -i '.prerequisites = []' "$VERSIONS"
  fails "다이제스트 불일치" preload --kind lab && [ "$(loads)" -eq 0 ]
}

rejects_missing_blob() {
  rm "${REG:?}/${LAYER:?}"
  yq -i '.prerequisites = []' "$VERSIONS"
  fails "blob sha256:${LAYER} 없음" preload && [ "$(loads)" -eq 0 ]
}

rejects_missing_platform() {
  local index
  index=$(put '{"manifests":[{"digest":"sha256:0","platform":{"os":"linux","architecture":"s390x"}}]}')
  yq -i ".prerequisites = [] | .images[0].digest = \"sha256:${index}\"" "$VERSIONS"
  fails "linux/arm64 이미지가 없음" preload && [ "$(loads)" -eq 0 ]
}

# rejects_entry <yq 식> <stderr 문자열>: 마지막 항목 하나가 틀려도 목록도 적재도 없음
rejects_entry() {
  yq -i "(.prerequisites[0].images[0]) |= ($1)" "$VERSIONS"
  fails "$2" "$root/tools/images.sh" "$VERSIONS" || return 1
  [ ! -s "$tmp/stdout" ] || { echo "틀린 항목이 있는데 목록을 출력함"; return 1; }
  fails "$2" preload && [ "$(loads)" -eq 0 ]
}

rejects_empty_list() {
  echo 'images: []' >"$VERSIONS"
  fails "이미지 항목이 없음" "$root/tools/images.sh" "$VERSIONS"
}

fails_without_digest_ref_after_load() {
  NO_DIGEST_REF=1 fails "다이제스트로 참조되지 않음" preload
}

kind_loads_every_node_missing_the_image() {
  echo "example.test/app@${APP##*@}" >"$STATE/lab-control-plane"
  preload --kind lab >/dev/null || return 1
  # app은 worker에만, pre는 두 노드에. 로드 밸런서는 제외
  [ "$(grep -c '^docker exec -i lab-control-plane ' "$STATE/calls")" -eq 1 ] &&
    [ "$(grep -c '^docker exec -i lab-worker ' "$STATE/calls")" -eq 2 ] &&
    ! grep -q load-balancer "$STATE/calls" &&
    [ "$(sort "$STATE/lab-worker")" = "$(printf '%s\n' "example.test/app@${APP##*@}" "example.test/pre@${PRE##*@}")" ] &&
    ! grep -q '^docker load' "$STATE/calls"
}

kind_without_nodes_fails() {
  fails "노드가 없음" preload --kind nope
}

ran=0
failed=0
run() {
  local name=$1
  shift
  ran=$((ran + 1))
  if (setup "$name" && "$@") >"$tmp/out" 2>&1; then
    echo "ok $name"
  else
    echo "FAIL $name"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
  fi
}

for t in repo_list_covers_versions_yaml compose_image_is_listed added_image_is_listed_and_loaded present_digest_is_not_fetched \
  layout_keeps_index_and_one_platform never_pulls_with_docker single_manifest_digest_loads \
  rejects_tampered_on_kind rejects_missing_blob rejects_missing_platform rejects_empty_list \
  fails_without_digest_ref_after_load kind_loads_every_node_missing_the_image kind_without_nodes_fails; do
  run "$t" "$t"
done
for part in INDEX CHILD CONFIG LAYER; do
  run "rejects_tampered_${part}" rejects_tampered "$part"
done
run rejects_missing_digest rejects_entry 'del(.digest)' "형식이 아님"
run rejects_short_digest rejects_entry '.digest = "sha256:abc"' "형식이 아님"
run rejects_missing_tag rejects_entry 'del(.tag)' "형식이 아님"
run rejects_missing_repository rejects_entry 'del(.repository)' "형식이 아님"
run rejects_latest_tag rejects_entry '.tag = "latest"' "latest 태그"

echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
