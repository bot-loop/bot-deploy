# shellcheck shell=bash
# local/의 기동, 정리, 점검 스크립트가 함께 쓰는 값과 함수. 저장소 루트에서 source
# colima를 시작하거나 설정을 바꾸지 않음. 같은 VM의 다른 컨테이너도 멈추기 때문
# shellcheck disable=SC2034

# VM에 줄 메모리(GiB). docs/design/infra-sizing.md 「단계별 서버 사양」, ADR-0006 「개인 맥」
compose_gib=10
kind_gib=12

project=${COMPOSE_PROJECT_NAME:-$(yq '.name' compose/compose.yaml)}
cluster=bot-platform
ns=bot-platform
chart=charts/bot-platform
# 이 폴더가 있으면 클러스터는 kind-up.sh가 만든 것
kind_dir=$PWD/out/kind

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

die() {
  echo "$*" >&2
  exit 1
}

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || die "${tool} 없음"
  done
}

dc() { docker compose --env-file env/local.env -f compose/compose.yaml "$@"; }

# colima_profile: docker가 colima에 붙어 있으면 그 프로필 이름
colima_profile() {
  case $(docker context show) in
    colima) echo default ;;
    colima-*) docker context show | sed 's/^colima-//' ;;
    *) return 1 ;;
  esac
}

engine_answers() {
  docker info -f '{{.ServerVersion}}' >/dev/null && return
  echo "docker에 연결하지 못함. colima를 쓰면 먼저 시작: colima start --cpu 4 --memory $1 (kind는 --memory ${kind_gib})"
  return 1
}

# engine_has <GiB>: docker가 도는 기계(맥에서는 VM)의 메모리가 모자라면 필요한 값을 알리고 1
# VM에 준 메모리에서 커널 몫이 빠져 보임(6GiB VM에서 3.8%). 5%까지는 받아들임
engine_has() {
  local bytes
  engine_answers "$1" || return 1
  bytes=$(docker info -f '{{.MemTotal}}') || return 1
  if [ $((bytes / 1048576)) -lt $(($1 * 1024 * 95 / 100)) ]; then
    echo "docker의 메모리 부족: $((bytes / 1048576))MiB. VM에 필요한 값은 ${1}GiB(colima는 --memory ${1})"
    echo "colima를 다시 시작하면 다른 컨테이너도 멈추므로 이 스크립트는 바꾸지 않음"
    return 1
  fi
}

# 예전 이미지 저장소는 적재한 이미지를 repository@digest로 찾지 못해 한참 받은 뒤에 실패함
store_keeps_digests() {
  docker info -f '{{.DriverStatus}}' >"$tmp/store" || return 1
  grep -qF io.containerd.snapshotter "$tmp/store" && return
  echo "docker가 containerd 이미지 저장소를 쓰지 않음. 켜는 방법은 README 「개인 맥에서 띄우기」"
  return 1
}

# 맥의 /usr/bin/openssl은 LibreSSL이라 인증서 발급이 실패하고, Homebrew의 openssl@3은 PATH에 들어가지 않음
use_openssl() {
  local prefix
  case $(openssl version) in OpenSSL*) return ;; esac
  if ! prefix=$(brew --prefix openssl@3) || [ ! -x "$prefix/bin/openssl" ]; then die "OpenSSL 없음. brew install openssl@3"; fi
  export PATH="$prefix/bin:$PATH"
}

# as_versions: 표준 입력의 repository:tag@digest 목록을 preload.sh가 읽는 표로 바꿈
as_versions() {
  echo "images:"
  sed -E 's/^(.+):([^:@]+)@(sha256:[0-9a-f]+)$/  - {repository: "\1", tag: "\2", digest: "\3"}/'
}

cluster_nodes() { docker ps -aq --filter "label=io.x-k8s.kind.cluster=$cluster"; }

# 이름이 같아도 kind-up.sh가 만들지 않은 클러스터에는 설치하거나 지우지 않음
cluster_is_ours() {
  [ -d "$kind_dir" ] && return
  echo "local/kind-up.sh가 만들지 않은 kind 클러스터가 있음: ${cluster}"
  return 1
}

# make_env: .env가 없으면 무작위 값으로 만듦. 다른 비밀번호로 만든 데이터가 남아 있으면 거부
make_env() {
  local volumes nodes
  [ ! -e .env ] || return 0
  volumes=$(docker volume ls -q --filter "label=com.docker.compose.project=$project")
  nodes=$(cluster_nodes)
  [ -z "$volumes" ] || die ".env가 없는데 이전 데이터 볼륨이 남아 있음. 이전 .env를 되돌리거나 local/down.sh --volumes로 데이터를 지움"
  [ -z "$nodes" ] || die ".env가 없는데 kind 클러스터가 남아 있음. 이전 .env를 되돌리거나 local/down.sh --kind로 지움"
  # 로컬은 일일 작업의 실패 알림을 보내지 않음
  (umask 077 && local/random-env.sh | sed 's/^\(OBS_ALERT_WEBHOOK_URL\)=.*/\1=none/' >"$tmp/env")
  mv "$tmp/env" .env
  echo ".env를 무작위 값으로 만듦"
}
