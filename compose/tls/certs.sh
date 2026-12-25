#!/usr/bin/env bash
# cert-manager가 없는 Compose 대상의 인증서 발급과 검사. 이름·SAN·용도는 Helm 차트의 tls.certificates를 읽음
# 사용법: compose/tls/certs.sh issue <디렉터리> [<CA 인증서> <CA 키>]
#         compose/tls/certs.sh check <디렉터리>
# issue: CA를 주지 않으면 <디렉터리>에 자체 서명 CA를 만듦. 차트에서 ca를 적은 인증서는 받은 CA와 관계없이
#        <디렉터리>/<ca>.crt의 전용 CA가 서명하고, 없으면 만듦. 남은 기간이 30일 미만이거나 검사에 실패한 인증서만 다시 발급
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

# list <yq 식>: 한 줄에 하나씩. 읽지 못하거나 비었으면 실패
list() {
  local out
  if ! out=$(yq "$1" "$values") || [ -z "$out" ]; then
    echo "값이 비었거나 읽지 못함: $1 (${values})" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

names() { list '.tls.certificates | keys | .[]'; }

# sans <이름>: 차트 템플릿과 같은 규칙으로 SAN을 한 줄에 하나씩
sans() {
  local host hosts
  hosts=$(n=$1 list '.tls.certificates[strenv(n)].dnsNames[]') || return 1
  for host in $hosts; do
    printf '%s\n' "$host" "$host.$ns" "$host.$ns.svc" "$host.$ns.svc.cluster.local"
  done
}

usages() { n=$1 list '.tls.certificates[strenv(n)].usages[]'; }

# ca_of <이름>: 서명하는 CA의 파일 이름. 차트에 ca가 없으면 공통 CA인 ca
ca_of() { n=$1 list '.tls.certificates[strenv(n)].ca // "ca"'; }

# verify <디렉터리> <이름> <남아 있어야 하는 초> <현재 CA 인증서>
verify() {
  local d=$1/$2 at usage uses want got
  local file
  for file in tls.crt tls.key ca.crt; do
    [ -f "$d/$file" ] || { echo "$2: 파일 없음"; return 1; }
  done
  cmp -s "$d/ca.crt" "$4" || { echo "$2: ca.crt가 현재 CA와 다름"; return 1; }
  at=$(($(date +%s) + $3))
  uses=$(usages "$2") || return 1
  while read -r usage; do
    openssl verify -attime "$at" -CAfile "$d/ca.crt" -purpose "ssl${usage% auth}" "$d/tls.crt" >/dev/null 2>&1 ||
      { echo "$2: 만료됐거나 ${3}초 안에 만료, 또는 CA·용도(${usage}) 불일치"; return 1; }
  done <<<"$uses"
  want=$(sans "$2" | sort) || return 1
  got=$(openssl x509 -in "$d/tls.crt" -noout -ext subjectAltName | grep -o 'DNS:[^, ]*' | cut -d: -f2 | sort)
  [ "$want" = "$got" ] || { echo "$2: SAN 불일치. 규칙과 인증서의 목록이 다름"; return 1; }
  [ "$(openssl x509 -in "$d/tls.crt" -noout -pubkey)" = "$(openssl pkey -in "$d/tls.key" -pubout)" ] ||
    { echo "$2: 키와 인증서가 짝이 아님"; return 1; }
}

# new_ca <CA 이름> <키> <인증서>: 5년짜리 자체 서명 CA
new_ca() {
  local cn=$1
  [ "$cn" != ca ] || cn=bot-platform-local-ca
  quiet openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1825 \
    -subj "/CN=$cn" -keyout "$2" -out "$3" -addext keyUsage=critical,keyCertSign,cRLSign
}

# 새 파일은 모두 임시 폴더에서 만들고 검사함. 하나라도 실패하면 <디렉터리>를 바꾸지 않음
issue() {
  local out=$1 given_crt=${2:-} given_key=${3:-} list name san eku new ca ca_key issued=
  list=$(names)
  tmp=$(mktemp -d)
  trap 'rm -rf "${tmp:?}"' EXIT
  new=$tmp/new
  mkdir "$new"
  for name in $list; do
    ca=$(ca_of "$name")
    if [ "$ca" = ca ] && [ -n "$given_crt" ]; then
      [ -n "$given_key" ] || die "CA 키가 필요함"
      ca_key=$given_key
      cp "$given_crt" "$new/ca.crt"
    elif [ -f "$new/$ca.key" ]; then
      ca_key=$new/$ca.key
    elif [ -f "$out/$ca.crt" ]; then
      ca_key=$out/$ca.key
      cp "$out/$ca.crt" "$new/$ca.crt"
    else
      ca_key=$new/$ca.key
      new_ca "$ca" "$ca_key" "$new/$ca.crt"
    fi
    if verify "$out" "$name" $((30 * 86400)) "$new/$ca.crt" >/dev/null; then
      echo "유지 $name"
      continue
    fi
    san=$(sans "$name")
    eku=$(usages "$name" | sed 's/^server auth$/serverAuth/; s/^client auth$/clientAuth/' | paste -sd, -)
    {
      echo "basicConstraints=critical,CA:FALSE"
      echo "keyUsage=critical,digitalSignature"
      echo "extendedKeyUsage=$eku"
      echo "subjectAltName=DNS:${san//$'\n'/,DNS:}"
      echo "authorityKeyIdentifier=keyid"
    } >"$tmp/ext"
    mkdir "$new/$name"
    quiet openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
      -subj "/CN=${san%%$'\n'*}" -keyout "$new/$name/tls.key" -out "$tmp/csr"
    quiet openssl x509 -req -in "$tmp/csr" -CA "$new/$ca.crt" -CAkey "$ca_key" -days "$days" \
      -extfile "$tmp/ext" -out "$new/$name/tls.crt"
    cp "$new/$ca.crt" "$new/$name/ca.crt"
    verify "$new" "$name" 0 "$new/$ca.crt" >&2
    issued="$issued $name"
  done
  mkdir -p "$out"
  cp -R "$new/." "$out/"
  for name in $issued; do
    echo "발급 $name"
  done
}

check() {
  local list name ca bad=0
  list=$(names)
  for name in $list; do
    ca=$(ca_of "$name")
    verify "$1" "$name" $((14 * 86400)) "$1/$ca.crt" || bad=1
  done
  [ "$bad" -eq 0 ]
}

umask 077
case "${1:-}" in
  issue) [ $# -eq 2 ] || [ $# -eq 4 ] || die "사용법: certs.sh issue <디렉터리> [<CA 인증서> <CA 키>]"; shift; issue "$@" ;;
  check) [ $# -eq 2 ] || die "사용법: certs.sh check <디렉터리>"; check "$2" ;;
  *) die "사용법: certs.sh issue|check <디렉터리>" ;;
esac
