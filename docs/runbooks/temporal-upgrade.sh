#!/usr/bin/env bash
# 쿠버네티스의 Temporal 서버를 올림. 절차와 이유: docs/runbooks/temporal-upgrade.md
# 사용법:
#   temporal-upgrade.sh check <값 파일>...      올릴 수 있는지 확인만
#   temporal-upgrade.sh upgrade <값 파일>...    확인, 스키마 Job, 서비스를 하나씩 교체. 실패하면 멈추고 바꾼 서비스는 전 이미지로
#   temporal-upgrade.sh rollback                upgrade로 바꾼 이미지를 한 번 전으로. 스키마는 그대로 둠
# <값 파일>은 배포에 쓰는 Helm 값 파일 전부. 올릴 이미지는 저장소의 차트를 이 값으로 렌더링해 읽음
# UPGRADE_TIMEOUT: 서비스 하나의 교체를 기다리는 초. 기본 600
# SCHEMA_TIMEOUT: 스키마 Job을 기다리는 초. 기본 14400
# yq 식의 $는 셸 변수가 아님. A && B || die는 둘 중 하나라도 실패하면 die
# shellcheck disable=SC2015,SC2016
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
prefix=bot-platform-temporal
# 공식 문서가 흔한 순서로 드는 것. shard를 옮기는 history가 마지막
servers=(frontend worker matching history)
deployments=("${servers[@]}" admintools)
schema_job=$prefix-schema-upgrade
previous=bot-platform/temporal-previous-image

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

die() {
  echo "$*" >&2
  exit 1
}

k() { kubectl -n bot-platform "$@"; }

# version <이미지>: 다이제스트로 고정한 이미지의 태그 앞 버전
version() {
  [[ $1 =~ ^[^@]+:([0-9]+\.[0-9]+\.[0-9]+)(-[^@:/]*)?@sha256:[0-9a-f]{64}$ ]] ||
    die "중단: <버전 태그>@sha256:<다이제스트> 형식이 아닌 이미지: $1"
  echo "${BASH_REMATCH[1]}"
}

# live <서비스> <yq 식>
live() { k get deployment "$prefix-$1" -o json | yq -p=json -oy "$2"; }
live_image() { live "$1" '.spec.template.spec.containers[0].image'; }
previous_image() { live "$1" '.metadata.annotations["'"$previous"'"] // ""'; }

# wanted <서비스>: 차트를 렌더링한 결과의 이미지
wanted() {
  local image
  image=$(name=$prefix-$1 yq 'select(.kind == "Deployment" and .metadata.name == strenv(name)) |
    .spec.template.spec.containers[0].image' "$tmp/rendered.yaml")
  [ -n "$image" ] || die "중단: 렌더링한 차트에 $prefix-$1이 없음"
  echo "$image"
}

render() {
  local file args=()
  for file in "$@"; do args+=(-f "$file"); done
  helm template bot-platform "$root/charts/bot-platform" -n bot-platform "${args[@]}" >"$tmp/rendered.yaml" 2>"$tmp/helm" ||
    { cat "$tmp/helm" >&2; die "중단: 차트를 렌더링하지 못함"; }
}

# require_one_step <지금 버전> <올릴 버전>: 같은 마이너의 패치이거나 바로 다음 마이너
require_one_step() {
  awk -v old="$1" -v new="$2" 'BEGIN {
    split(old, a, "."); split(new, b, ".")
    exit !(a[1] == b[1] && (b[2] == a[2] + 1 || (b[2] == a[2] && b[3] + 0 >= a[3] + 0)))
  }' || die "중단: Temporal은 마이너를 하나씩만 올림: $1 -> $2"
}

require_ready() {
  local ready
  ready=$(live "$1" '.spec.replicas > 0 and .metadata.generation == .status.observedGeneration and
    .status.replicas == .spec.replicas and .status.updatedReplicas == .spec.replicas and .status.availableReplicas == .spec.replicas')
  [ "$ready" = true ] || die "중단: $prefix-$1의 파드가 모두 준비된 상태가 아님"
}

# require_images_only: 렌더링에 지금 이미지를 넣으면 클러스터와 같아야 함. 설정이 함께 바뀌면 전 이미지로 돌아와도 전 상태가 아님
require_images_only() {
  local rc=0
  server=$from tools=$tools_from yq 'select(.metadata.labels."app.kubernetes.io/name" == "temporal" and
      (.kind == "ConfigMap" or (.kind == "Deployment" and .metadata.labels."app.kubernetes.io/component" != "web"))) |
    with(select(.kind == "Deployment" and .metadata.labels."app.kubernetes.io/component" != "admintools");
      .spec.template.spec.containers[0].image = strenv(server)) |
    with(select(.kind == "Deployment" and .metadata.labels."app.kubernetes.io/component" == "admintools");
      .spec.template.spec.containers[0].image = strenv(tools))' "$tmp/rendered.yaml" >"$tmp/current.yaml"
  k diff --server-side --force-conflicts --field-manager=temporal-upgrade -f "$tmp/current.yaml" >"$tmp/diff" 2>"$tmp/diff.err" || rc=$?
  [ "$rc" -le 1 ] || { cat "$tmp/diff.err" >&2; die "중단: 차트와 클러스터를 비교하지 못함"; }
  [ "$rc" = 0 ] || { cat "$tmp/diff" >&2; die "중단: 이미지 말고 다른 설정도 클러스터와 다름. 설정을 먼저 배포한 뒤 다시 실행"; }
}

# job_state: 스키마 Job이 없으면 none, 끝나지 않았으면 running
job_state() {
  local finished
  k get job "$schema_job" --ignore-not-found -o json >"$tmp/job.json" || return 1
  [ -s "$tmp/job.json" ] || { echo none; return; }
  finished=$(yq -p=json -oy '.status.conditions[] | select(.status == "True" and (.type == "Complete" or .type == "Failed")) | .type' \
    "$tmp/job.json") || return 1
  echo "${finished:-running}"
}

# preflight <값 파일>...: from, to, tools_from, tools_to를 정함. 아무것도 바꾸지 않음
preflight() {
  local service image state
  render "$@"
  from=$(live_image frontend)
  tools_from=$(live_image admintools)
  to=$(wanted frontend)
  tools_to=$(wanted admintools)
  for service in "${servers[@]}"; do
    image=$(live_image "$service")
    [ "$image" = "$from" ] || die "중단: 서비스마다 이미지가 다름. 올리다 멈췄으면 먼저 $0 rollback. frontend $from, $service $image"
    image=$(wanted "$service")
    [ "$image" = "$to" ] || die "중단: 차트의 서비스마다 이미지가 다름. frontend $to, $service $image"
  done
  old=$(version "$from")
  new=$(version "$to")
  tools=$(version "$tools_to")
  [ "$tools" = "$new" ] || die "중단: 스키마 도구($tools)와 서버($new)의 버전이 다름"
  require_one_step "$old" "$new"
  if [ "$from" = "$to" ] && [ "$tools_from" = "$tools_to" ]; then
    echo "이미 $to"
    return
  fi
  for service in "${deployments[@]}"; do require_ready "$service"; done
  require_images_only
  state=$(job_state) || die "중단: 스키마 Job의 상태를 읽지 못함"
  [ "$state" != running ] || die "중단: 앞서 시작한 스키마 Job이 아직 돌고 있음: kubectl -n bot-platform logs job/$schema_job --all-containers --ignore-errors"
  "$root/docs/runbooks/postgres-upgrade.sh" check temporal-pg
  echo "확인 끝: $old -> $new"
}

# 자동으로 다시 하지 않음. 실패한 파드와 로그를 남기고 사람이 원인을 봄
update_schema() {
  local state=running end=$((SECONDS + ${SCHEMA_TIMEOUT:-14400}))
  name=$schema_job yq 'select(.kind == "Job" and .metadata.name == "'"$prefix"'-schema-*") |
    .metadata.name = strenv(name) | .spec.template.metadata.name = strenv(name) | del(.metadata.annotations) |
    .spec.backoffLimit = 0 | .spec.template.spec.restartPolicy = "Never"' "$tmp/rendered.yaml" >"$tmp/job.yaml"
  [ -s "$tmp/job.yaml" ] || die "중단: 렌더링한 차트에 스키마 Job이 없음"
  k delete job "$schema_job" --ignore-not-found --wait >/dev/null
  k create -f "$tmp/job.yaml" >/dev/null
  while [ "$state" = running ]; do
    [ "$SECONDS" -lt "$end" ] ||
      die "중단: 스키마 Job이 끝나지 않음. 서버는 그대로임. SQL을 실행하는 중이면 지우지 말고 끝난 뒤 다시 실행. 파드가 시작하지 못했으면 Job을 지우고 다시 실행: job/$schema_job"
    sleep 2
    # API 서버가 잠깐 답하지 않은 것은 실패로 보지 않음
    state=$(job_state) || state=running
  done
  [ "$state" = Complete ] || {
    # 앞 단계가 실패하면 뒤 컨테이너의 로그는 없음. kubectl이 읽는 순서는 매번 달라, 그 오류에서 멈추면 SQL 오류가 빠짐
    k logs "job/$schema_job" --all-containers --ignore-errors --tail=40 >&2 || true
    die "중단: 스키마 갱신이 실패함($state). 서버는 전 이미지로 계속 돎"
  }
  echo "스키마 갱신 완료"
}

# set_image <서비스> <이미지> <전 이미지 또는 null>: 전 이미지를 같은 요청으로 적어, 도중에 끊겨도 되돌릴 수 있음
set_image() {
  local container
  container=$(live "$1" '.spec.template.spec.containers[0].name') || return 1
  k patch deployment "$prefix-$1" --type=strategic -p "$(container=$container image=$2 before=$3 key=$previous yq -n -o=json -I0 '
    .metadata.annotations[strenv(key)] = (strenv(before) | select(. != "null") // null) |
    .spec.template.spec.containers = [{"name": strenv(container), "image": strenv(image)}]')" >/dev/null
}
rolled_out() { k rollout status "deployment/$prefix-$1" --timeout="${UPGRADE_TIMEOUT:-600}s" >/dev/null; }

# frontend를 거쳐 기록 DB와 visibility DB를 읽음
serves() {
  local try
  for try in 1 2 3 4 5 6; do
    [ "$try" = 1 ] || sleep 5
    if k exec "deployment/$prefix-admintools" -- sh -c \
      'temporal operator namespace describe -n bot-runtime && temporal workflow count -n bot-runtime' >"$tmp/serves" 2>&1; then
      return
    fi
  done
  cat "$tmp/serves" >&2
  return 1
}

# restore: 전 이미지가 적힌 것만 되돌림. 올린 순서의 반대로
restore() {
  local i image service failed=0
  for ((i = ${#deployments[@]} - 1; i >= 0; i--)); do
    service=${deployments[i]}
    image=$(previous_image "$service") || return 1
    [ -n "$image" ] || continue
    set_image "$service" "$image" null && rolled_out "$service" && echo "$service: $image 으로 되돌림" ||
      { echo "$service: $image 으로 되돌리지 못함" >&2; failed=1; }
  done
  return "$failed"
}

abort() {
  k get pods -l app.kubernetes.io/name=temporal -o wide >&2 || true
  restore || die "$1. 전 이미지로도 돌아오지 못함: $from"
  die "$1. 전 이미지로 되돌림: $from"
}

upgrade() {
  local service
  preflight "$@"
  [ "$from" != "$to" ] || [ "$tools_from" != "$tools_to" ] || return 0
  # 두 번 전의 이미지가 남아 있으면 되돌릴 때 마이너를 둘 내림
  for service in "${deployments[@]}"; do k annotate deployment "$prefix-$service" "$previous-" >/dev/null; done
  update_schema
  for service in "${servers[@]}"; do
    set_image "$service" "$to" "$from" && rolled_out "$service" || abort "$service: 새 이미지가 정상이 아님"
    serves || abort "$service: 교체한 뒤 서버가 답하지 않음"
    echo "$service: $to"
  done
  set_image admintools "$tools_to" "$tools_from" && rolled_out admintools && serves || abort "admintools: 새 이미지가 정상이 아님"
  echo "$old -> $new 완료"
}

rollback() {
  local service found=
  for service in "${deployments[@]}"; do found+=$(previous_image "$service"); done
  [ -n "$found" ] || die "중단: 전 이미지 기록이 없음. 한 번 전까지만 되돌릴 수 있음"
  restore || die "되돌리지 못한 서비스가 있음"
  serves || die "되돌린 서버가 답하지 않음"
}

command=${1:-}
[ $# -eq 0 ] || shift
case "$command $#" in
  "rollback 0") rollback ;;
  "check "[1-9]*) preflight "$@" ;;
  "upgrade "[1-9]*) upgrade "$@" ;;
  *) sed -n '3,6s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
