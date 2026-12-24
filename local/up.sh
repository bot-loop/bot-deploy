#!/usr/bin/env bash
# 개인 맥에 env/local.env의 구성을 띄움. 다시 실행하면 바뀐 서비스만 다시 만듦
# 이미지 적재 → .env → 비밀값 파일과 인증서 → compose/deploy.sh. 확인은 local/doctor.sh, 정리는 local/down.sh
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=local/lib.sh
. local/lib.sh

[ $# -eq 0 ] || die "사용법: local/up.sh"
need docker yq crane openssl
use_openssl
engine_has "$compose_gib" >&2 || exit 1
store_keeps_digests >&2 || exit 1
# 셸에 남아 있으면 deploy.sh가 복제 포트를 여는 서버 2대 구성을 더함
unset PG_PEER_ADDRESS

# 셸 변수가 env 파일보다 우선하므로 파일이 아닌 렌더링 결과를 봄
dc config --format json >"$tmp/config.json"
# shellcheck disable=SC2016  # $s는 yq 변수
open=$(yq -p=json -oy '.services | to_entries | .[] | .key as $s | .value.ports[] | select(.host_ip != "127.0.0.1") |
  $s + " " + (.host_ip // "0.0.0.0") + ":" + .published' "$tmp/config.json")
[ -z "$open" ] || die "127.0.0.1이 아닌 주소에 여는 포트가 있음: ${open}"

make_env
yq -p=json -oy '.services[].image' "$tmp/config.json" | sort -u | as_versions >"$tmp/images.yaml"
local/preload.sh "$tmp/images.yaml"

edge=$(yq -p=json -oy '.secrets.edge-tls-crt.file' "$tmp/config.json")
secrets=${edge%/edge-tls/tls.crt}
local/secrets.sh files --out "$secrets"
compose/tls/certs.sh issue "$secrets"
compose/proxy/cert.sh issue "$secrets" "$(yq -p=json -oy '.services.proxy.environment.WEBHOOK_HOST' "$tmp/config.json")"

compose/deploy.sh env/local.env
echo "기동 끝. 확인은 local/doctor.sh, 정리는 local/down.sh"
