#!/usr/bin/env bash
# cert-manager가 없는 Compose 대상의 인증서 발급과 검사. 이름·SAN·용도는 Helm 차트의 tls.certificates를 읽음
# 사용법: compose/tls/certs.sh issue <디렉터리> [<CA 인증서> <CA 키>]
#         compose/tls/certs.sh check <디렉터리>
# issue: CA를 주지 않으면 <디렉터리>에 자체 서명 CA를 만듦. 남은 기간이 30일 미만이거나 검사에 실패한 인증서만 다시 발급
# check: 체인, SAN, 용도, 키 짝, 14일 안 만료를 검사하고 하나라도 어긋나면 1. 만료 경보는 이 종료 코드를 씀
set -euo pipefail

values="$(dirname "$0")/../../charts/bot-platform/values.yaml"
ns=${NAMESPACE:-bot-platform}
days=${CERT_DAYS:-90}

die() {
  echo "$*" >&2
  exit 1
}

for tool in openssl yq; do
  command -v "$tool" >/dev/null || die "${tool} 없음"
done

# 성공하면 출력을 버리고 실패하면 그대로 보임
quiet() {
  local log
  log=$("$@" 2>&1) || { echo "$log" >&2; return 1; }
}

names() { yq '.tls.certificates | keys | .[]' "$values"; }

# sans <이름>: 차트 템플릿과 같은 규칙으로 SAN을 한 줄에 하나씩
sans() {
  local host
  for host in $(n=$1 yq '.tls.certificates[strenv(n)].dnsNames[]' "$values"); do
    printf '%s\n' "$host" "$host.$ns" "$host.$ns.svc" "$host.$ns.svc.cluster.local"
  done
}

usages() { n=$1 yq '.tls.certificates[strenv(n)].usages[]' "$values"; }

# verify <디렉터리> <이름> <남아 있어야 하는 초>
verify() {
  local d=$1/$2 at usage want got
  local file
  for file in tls.crt tls.key ca.crt; do
    [ -f "$d/$file" ] || { echo "$2: 파일 없음"; return 1; }
  done
  cmp -s "$d/ca.crt" "$1/ca.crt" || { echo "$2: ca.crt가 현재 CA와 다름"; return 1; }
  at=$(($(date +%s) + $3))
  while read -r usage; do
    openssl verify -attime "$at" -CAfile "$d/ca.crt" -purpose "ssl${usage% auth}" "$d/tls.crt" >/dev/null 2>&1 ||
      { echo "$2: 만료됐거나 ${3}초 안에 만료, 또는 CA·용도(${usage}) 불일치"; return 1; }
  done < <(usages "$2")
  want=$(sans "$2" | sort)
  got=$(openssl x509 -in "$d/tls.crt" -noout -ext subjectAltName | grep -o 'DNS:[^, ]*' | cut -d: -f2 | sort)
  [ "$want" = "$got" ] || { echo "$2: SAN 불일치. 규칙과 인증서의 목록이 다름"; return 1; }
  [ "$(openssl x509 -in "$d/tls.crt" -noout -pubkey)" = "$(openssl pkey -in "$d/tls.key" -pubout)" ] ||
    { echo "$2: 키와 인증서가 짝이 아님"; return 1; }
}

issue() {
  local out=$1 ca_crt=${2:-} ca_key=${3:-} name eku
  mkdir -p "$out"
  if [ -n "$ca_crt" ]; then
    [ -n "$ca_key" ] || die "CA 키가 필요함"
    cp "$ca_crt" "$out/ca.crt"
  else
    ca_key=$out/ca.key
    if [ ! -f "$out/ca.crt" ]; then
      quiet openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1825 \
        -subj /CN=bot-platform-local-ca -keyout "$ca_key" -out "$out/ca.crt" \
        -addext keyUsage=critical,keyCertSign,cRLSign
    fi
  fi
  tmp=$(mktemp -d)
  trap 'rm -rf "${tmp:?}"' EXIT
  for name in $(names); do
    if verify "$out" "$name" $((30 * 86400)) >/dev/null; then
      echo "유지 $name"
      continue
    fi
    eku=$(usages "$name" | sed 's/^server auth$/serverAuth/; s/^client auth$/clientAuth/' | paste -sd, -)
    {
      echo "basicConstraints=critical,CA:FALSE"
      echo "keyUsage=critical,digitalSignature"
      echo "extendedKeyUsage=$eku"
      echo "subjectAltName=$(sans "$name" | sed 's/^/DNS:/' | paste -sd, -)"
      echo "authorityKeyIdentifier=keyid"
    } >"$tmp/ext"
    # 서명까지 끝난 뒤에만 옮김. 서명이 실패하면 쓰던 인증서와 키가 그대로 남음
    quiet openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
      -subj "/CN=$(n=$name yq '.tls.certificates[strenv(n)].dnsNames[0]' "$values")" \
      -keyout "$tmp/tls.key" -out "$tmp/csr"
    quiet openssl x509 -req -in "$tmp/csr" -CA "$out/ca.crt" -CAkey "$ca_key" -days "$days" \
      -extfile "$tmp/ext" -out "$tmp/tls.crt"
    mkdir -p "$out/$name"
    cp "$tmp/tls.key" "$tmp/tls.crt" "$out/ca.crt" "$out/$name/"
    echo "발급 $name"
  done
}

check() {
  local name bad=0 count=0
  for name in $(names); do
    count=$((count + 1))
    verify "$1" "$name" $((14 * 86400)) || bad=1
  done
  [ "$count" -gt 0 ] && [ "$bad" -eq 0 ]
}

umask 077
case "${1:-}" in
  issue) [ $# -eq 2 ] || [ $# -eq 4 ] || die "사용법: certs.sh issue <디렉터리> [<CA 인증서> <CA 키>]"; shift; issue "$@" ;;
  check) [ $# -eq 2 ] || die "사용법: certs.sh check <디렉터리>"; check "$2" ;;
  *) die "사용법: certs.sh issue|check <디렉터리>" ;;
esac
