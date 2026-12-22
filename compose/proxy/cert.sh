#!/usr/bin/env bash
# Compose 프록시의 인증서 <디렉터리>/edge-tls 발급과 검사. 서명은 compose/tls/certs.sh issue가 둔 ca.crt와 ca.key로 함
# 사용법: compose/proxy/cert.sh issue|check <디렉터리> <웹훅 도메인>
# issue: 남은 기간이 30일 미만이거나 검사에 실패할 때만 다시 발급
# check: 도메인, 키 짝, 14일 안 만료를 검사하고 어긋나면 1. 회사가 준 인증서에도 씀
set -euo pipefail

usage='사용법: cert.sh issue|check <디렉터리> <웹훅 도메인>'
[ $# -eq 3 ] || { echo "$usage" >&2; exit 1; }
command -v openssl >/dev/null || { echo "openssl 없음" >&2; exit 1; }
dir=$2 host=$3
days=${CERT_DAYS:-90}

# verify <폴더> <남아 있어야 하는 초>
verify() {
  local crt=$1/tls.crt key=$1/tls.key
  if [ ! -f "$crt" ] || [ ! -f "$key" ]; then echo "edge-tls: 파일 없음"; return 1; fi
  openssl x509 -in "$crt" -noout -checkend "$2" >/dev/null || { echo "edge-tls: 만료됐거나 ${2}초 안에 만료"; return 1; }
  openssl x509 -in "$crt" -noout -checkhost "$host" | grep -qF 'does match' ||
    { echo "edge-tls: 도메인이 다름: $host"; return 1; }
  [ "$(openssl x509 -in "$crt" -noout -pubkey)" = "$(openssl pkey -in "$key" -pubout)" ] ||
    { echo "edge-tls: 키와 인증서가 짝이 아님"; return 1; }
}

# 임시 폴더에서 만들고 검사한 뒤에 옮김. 실패하면 쓰던 파일은 그대로
issue() {
  if verify "$dir/edge-tls" $((30 * 86400)) >/dev/null; then
    echo "유지 edge-tls"
    return
  fi
  tmp=$(mktemp -d)
  trap 'rm -rf "${tmp:?}"' EXIT
  printf '%s\n' basicConstraints=critical,CA:FALSE keyUsage=critical,digitalSignature extendedKeyUsage=serverAuth \
    "subjectAltName=DNS:$host" authorityKeyIdentifier=keyid >"$tmp/ext"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=edge-tls \
    -keyout "$tmp/tls.key" -out "$tmp/csr" 2>"$tmp/log" &&
    openssl x509 -req -in "$tmp/csr" -CA "$dir/ca.crt" -CAkey "$dir/ca.key" -days "$days" \
      -extfile "$tmp/ext" -out "$tmp/tls.crt" 2>"$tmp/log" || { cat "$tmp/log" >&2; return 1; }
  verify "$tmp" 0 >&2
  mkdir -p "$dir/edge-tls"
  cp "$tmp/tls.crt" "$tmp/tls.key" "$dir/edge-tls/"
  echo "발급 edge-tls"
}

umask 077
case $1 in
  issue) issue ;;
  check) verify "$dir/edge-tls" $((14 * 86400)) ;;
  *) echo "$usage" >&2; exit 1 ;;
esac
