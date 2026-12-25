#!/usr/bin/env bash
# charts/bot-platform의 값 검사, 렌더링 결과, versions.yaml 대조. 클러스터와 네트워크를 쓰지 않음
set -uo pipefail
cd "$(dirname "$0")/.."

chart=charts/bot-platform
fixtures=tests/fixtures/umbrella
pinned='^[a-z0-9.-]+\.[a-z]+/[^@ ]+:[A-Za-z0-9_.-]+@sha256:[0-9a-f]{64}$'
hex64=$(printf 'a%.0s' $(seq 64))

for tool in helm yq; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

render() {
  helm template bot-platform "$chart" -n bot-platform "$@"
}

# rejects '<stderr에 있어야 하는 문자열>'... -- <helm template 인자>...
rejects() {
  local wanted=() w
  while [ "$1" != -- ]; do wanted+=("$1"); shift; done
  shift
  if render "$@" >/dev/null 2>"$tmp/err"; then
    echo "렌더링이 성공함: $*"
    return 1
  fi
  for w in "${wanted[@]}"; do
    grep -qF -- "$w" "$tmp/err" || { echo "stderr에 없음: $w"; cat "$tmp/err"; return 1; }
  done
}

# 렌더링 결과의 이미지 문자열. CRD는 스키마 정의라 뺌
images() {
  yq -N 'select(.kind != "CustomResourceDefinition") | .. | select(tag == "!!map") |
    ((.image | select(tag == "!!str")),
     (.imageName | select(tag == "!!str")),
     (.image | select(tag == "!!map") | select(has("repository")) | .repository + ":" + .tag))' "$1" &&
  yq -N 'select(.kind == "ConfigMap") | .data.SIDECAR_IMAGE | select(. != null)' "$1"
}

schema_rejects_unknown_root_key() {
  rejects "at '': additional properties 'zz_unknown' not allowed" -- --set zz_unknown=1
}

schema_rejects_unknown_key() {
  rejects "at '/$1': additional properties 'zz_unknown' not allowed" -- --set "$1.zz_unknown=1"
}

schema_rejects_unknown_tag_key() {
  rejects "at '/tags': additional properties 'zz_unknown' not allowed" -- --set tags.zz_unknown=true
}

# 이미지 값 경로 전부를 한 번에 틀리게 주고 경로마다 거부를 확인
schema_rejects_tag_without_digest() {
  local path args=() wanted=()
  for path in postgres.image.tag postgres.pooler.image.tag ingress.image.tag egress.image.tag cloudnative-pg.image.tag \
    plugin-barman-cloud.image.tag plugin-barman-cloud.sidecarImage.tag \
    clickhouse-operator.manager.image.tag \
    temporal.server.image.tag temporal.admintools.image.tag temporal.web.image.tag \
    otel-collector.image.tag \
    langfuse.langfuse.web.image.tag langfuse.langfuse.worker.image.tag langfuse.redis.image.tag \
    langfuse.clickhouse.cluster.image.tag langfuse.clickhouse.keeper.image.tag langfuse.s3.image.tag \
    opensearch.image.tag opensearch.persistence.imageTag; do
    args+=(--set-string "${path}=v1")
    wanted+=("at '/${path//.//}': 'v1' does not match pattern")
  done
  rejects "${wanted[@]}" -- "${args[@]}"
}

schema_rejects_short_digest() {
  rejects "at '/postgres/image/tag'" "does not match pattern" -- \
    --set-string "postgres.image.tag=18@sha256:${hex64%a}"
}

schema_rejects_uppercase_digest() {
  rejects "at '/postgres/image/tag'" "does not match pattern" -- \
    --set-string "postgres.image.tag=18@sha256:$(printf '%s' "$hex64" | tr a A)"
}

schema_rejects_latest_with_digest() {
  rejects "at '/postgres/image/tag': 'not' failed" -- --set-string "postgres.image.tag=latest@sha256:${hex64}"
}

schema_rejects_missing_image_tag() {
  rejects "at '/postgres/image': missing property 'tag'" -- --set postgres.image.tag=null
}

schema_rejects_other_shard_count() {
  rejects "at '/temporal/server/config/persistence/numHistoryShards': value must be 512" -- \
    --set temporal.server.config.persistence.numHistoryShards=4
}

template_rejects_bad_digest_without_schema() {
  local repo=ghcr.io/cloudnative-pg/postgresql
  rejects "\"${repo}\"" "형식이 아님" -- --skip-schema-validation --set-string postgres.image.tag=18 &&
  rejects "\"${repo}\"" "형식이 아님" -- --skip-schema-validation \
    --set-string "postgres.image.tag=latest@sha256:${hex64}" &&
  rejects '이미지 "" 태그' "형식이 아님" -- --skip-schema-validation --set-string postgres.image.repository=
}

template_rejects_data_off_on_upgrade() {
  rejects "tags.data=false는 첫 설치에만 씀" -- --is-upgrade --set tags.data=false
}

render_target() {
  render -f "$fixtures/$1.yaml" >"$tmp/$1.yaml"
}

render_first_install() {
  render --set tags.data=false >"$tmp/first.yaml" || return 1
  if images "$tmp/first.yaml" | grep -E 'temporalio|bot-loop/temporal-server|langfuse|opensearch|opentelemetry'; then
    echo "1단계에 데이터 구성요소가 들어 있음"
    return 1
  fi
}

rendered_images_pinned() {
  local found
  found=$(images "$tmp/$1.yaml") || return 1
  [ -n "$found" ] || { echo "추출한 이미지가 없음"; return 1; }
  if printf '%s\n' "$found" | grep -vE "$pinned"; then
    return 1
  fi
}

versions_match_rendered_images() {
  local found
  found=$(images "$tmp/$1.yaml") || return 1
  { printf '%s\n' "$found"
    # 기본 렌더링에 나오지 않는 이미지. migrate는 첫 발행 전이면 태그가 비어 있음
    yq '(.postgres.image, .migrate.image) | select(.tag != "") | .repository + ":" + .tag' "$chart/values.yaml"; } |
    sort -u >"$tmp/rendered"
  yq '.images[] | .repository + ":" + .tag + "@" + .digest' versions.yaml | sort -u >"$tmp/pinned"
  diff "$tmp/pinned" "$tmp/rendered" || return 1
  local server postgres
  server=$(yq '.images[] | select(.name == "server") | .tag' versions.yaml)
  postgres=$(yq '.images[] | select(.name == "postgresql") | .tag' versions.yaml)
  # 뒤의 12자리는 temporal-server/의 트리 해시(docs/design/temporal.md 「서버 이미지」)
  [[ $server =~ ^(.+)-[0-9a-f]{12}$ ]] && [ "$(yq '.platform.temporal' versions.yaml)" = "${BASH_REMATCH[1]}" ] ||
    { echo "server 태그가 <platform.temporal>-<해시 12자>가 아님: $server"; return 1; }
  [ "$(yq '.platform.postgres' versions.yaml)" = "${postgres%%-*}" ] ||
    { echo "platform.postgres가 postgresql 태그와 다름: $postgres"; return 1; }
}

versions_match_chart_dependencies() {
  diff <(yq '.charts[] | .name + " " + .version + " " + .repository' versions.yaml) \
    <(yq '.dependencies[] | .name + " " + .version + " " + .repository' "$chart/Chart.yaml")
}

versions_match_cert_manager_values() {
  diff <(yq '.prerequisites[] | select(.name == "cert-manager") | .images[] |
      .repository + ":" + .tag + "@" + .digest' versions.yaml | sort) \
    <(yq '(.image, .webhook.image, .cainjector.image, .startupapicheck.image, .acmesolver.image) |
      .repository + ":" + .tag + "@" + .digest' charts/cert-manager-values.yaml | sort)
}

chart_archives_match_sha256() {
  local name version want got bad=0 count=0
  while read -r name version want; do
    count=$((count + 1))
    got=$( (command -v sha256sum >/dev/null && sha256sum "$chart/charts/${name}-${version}.tgz" ||
      shasum -a 256 "$chart/charts/${name}-${version}.tgz") | cut -d' ' -f1)
    [ "$got" = "$want" ] || { echo "${name} ${version}: versions.yaml ${want}, 받은 파일 ${got}"; bad=1; }
  done < <(yq '.charts[] | .name + " " + .version + " " + .sha256' versions.yaml)
  [ "$count" -gt 0 ] && [ "$bad" -eq 0 ]
}

renders_no_secret_values() {
  local found
  found=$(yq -N 'select(.kind == "Secret") |
    select(((.data // {}) | length) + ((.stringData // {}) | length) > 0) | .metadata.name' "$tmp/company.yaml") ||
    return 1
  [ "$found" = bot-platform-s3-sftp-secret ] || { echo "값이 든 Secret: ${found}"; return 1; }
}

ran=0
failed=0
run() {
  local name=$1
  shift
  ran=$((ran + 1))
  if "$@" >"$tmp/out" 2>&1; then
    echo "ok $name"
  else
    echo "FAIL $name"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
  fi
}

run schema_rejects_unknown_root_key schema_rejects_unknown_root_key
for sub in cloudnative-pg plugin-barman-cloud clickhouse-operator temporal otel-collector langfuse opensearch; do
  run "schema_rejects_unknown_key_${sub}" schema_rejects_unknown_key "$sub"
done
for t in schema_rejects_unknown_tag_key schema_rejects_tag_without_digest schema_rejects_short_digest \
  schema_rejects_uppercase_digest schema_rejects_latest_with_digest schema_rejects_missing_image_tag \
  schema_rejects_other_shard_count template_rejects_bad_digest_without_schema \
  template_rejects_data_off_on_upgrade; do
  run "$t" "$t"
done
for target in company local; do
  run "render_${target}" render_target "$target"
  run "rendered_images_pinned_${target}" rendered_images_pinned "$target"
  run "versions_match_rendered_images_${target}" versions_match_rendered_images "$target"
done
for t in render_first_install versions_match_chart_dependencies versions_match_cert_manager_values \
  chart_archives_match_sha256 renders_no_secret_values; do
  run "$t" "$t"
done

echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
