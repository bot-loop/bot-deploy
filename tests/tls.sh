#!/usr/bin/env bash
# 인증서 발급·갱신·만료 경보와 Compose 발급 스크립트 검사
# docker, kind, 레지스트리 접속이 필요함. 만든 kind 클러스터는 끝날 때 지우고 사용자 kubeconfig는 건드리지 않음
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
certs=compose/tls/certs.sh
ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
prometheus=docker.io/prom/prometheus
prometheus_tag=v3.17.0
prometheus_digest=sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c
company=(-f values-company.yaml -f tests/fixtures/values/company-site.yaml)
local_env=(-f values-local.yaml)

for tool in helm yq openssl docker kind kubectl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

tmp=$(mktemp -d)
cluster=tls-test-$$
server_pid=
export KUBECONFIG=$tmp/kubeconfig
cleanup() {
  [ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null
  if grep -qxF "$cluster" <<<"$(kind get clusters 2>/dev/null)"; then
    kind delete cluster --name "$cluster" >/dev/null 2>&1
  fi
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
  echo "$*"
  return 1
}

# render <환경> : Certificate, internode 전용 CA, 경보 ConfigMap만 $tmp/<환경>.yaml에 씀
render() {
  local args=("${local_env[@]}")
  [ "$1" = local ] || args=("${company[@]}")
  helm template bot-platform "$chart" -n "$ns" "${args[@]}" \
    -s templates/tls/certificates.yaml -s templates/temporal-tls/internode-ca.yaml -s templates/tls/alerts.yaml >"$tmp/$1.yaml"
}

# cert <환경> <이름> <yq 식>
cert() {
  n=$2 yq -N "select(.kind == \"Certificate\" and .metadata.name == strenv(n)) | $3" "$tmp/$1.yaml"
}

# CA의 인증서는 뺌
cert_names() {
  yq -N 'select(.kind == "Certificate" and .spec.isCA != true) | .metadata.name' "$tmp/$1.yaml"
}

has_san() {
  grep -qxF "$2" <<<"$(cert local "$1" '.spec.dnsNames[]')" || fail "$1 SAN에 $2 없음"
}

renders_same_certificates() {
  render company && render local || return 1
  [ "$(cert_names local | wc -l)" -eq 11 ] || fail "인증서가 11개가 아님: $(cert_names local)" || return 1
  diff <(yq -N 'select(.kind == "Certificate") | del(.spec.issuerRef.name)' "$tmp/company.yaml") \
    <(yq -N 'select(.kind == "Certificate") | del(.spec.issuerRef.name)' "$tmp/local.yaml")
}

issuer_follows_values() {
  local env want got
  for env in company local; do
    want=$(yq '.tls.clusterIssuer' values-local.yaml)
    [ "$env" = local ] || want=$(yq '.tls.clusterIssuer' tests/fixtures/values/company-site.yaml)
    got=$(yq -N 'select(.kind == "Certificate" and (.metadata.name | test("^temporal-internode-") | not)) | .spec.issuerRef.kind + "/" + .spec.issuerRef.name' \
      "$tmp/$env.yaml" | sort -u)
    [ "$got" = "ClusterIssuer/$want" ] || fail "$env 발급자: $got" || return 1
    got=$(cert "$env" temporal-internode-tls '.spec.issuerRef.kind + "/" + .spec.issuerRef.name')
    [ "$got" = Issuer/temporal-internode-ca ] || fail "$env internode 발급자: $got" || return 1
  done
}

lifetime_is_90_days_and_renews_before_alert() {
  local name duration before
  for name in $(cert_names local); do
    duration=$(cert local "$name" '.spec.duration')
    before=$(cert local "$name" '.spec.renewBefore')
    [ "$duration" = 2160h ] || fail "$name duration: $duration" || return 1
    [ "${before%h}" -gt $((14 * 24)) ] && [ "${before%h}" -lt "${duration%h}" ] ||
      fail "$name renewBefore: $before" || return 1
    [ "$(cert local "$name" '.spec.secretName')" = "$name" ] || fail "$name secretName이 이름과 다름" || return 1
  done
}

# 구성요소가 읽는 Secret 이름과 접속 이름이 인증서에 있는지
certificates_match_consumers() {
  local path secret server
  for path in server.tls.internode server.tls.frontend web.tls; do
    secret=$(yq ".temporal.$path.secretName" "$chart/values.yaml")
    server=$(yq ".temporal.$path.serverName" "$chart/values.yaml")
    grep -qxF "$secret" <<<"$(cert_names local)" || fail "Temporal이 읽는 Secret의 인증서가 없음: $secret" || return 1
    [ "$path" = web.tls ] && secret=$(yq '.temporal.server.tls.frontend.secretName' "$chart/values.yaml")
    has_san "$secret" "$server" || return 1
  done
  for path in $(yq '.postgres.clusters | keys | .[]' "$chart/values.yaml"); do
    has_san "$path-pg-server-tls" "$path-pg-rw" || return 1
    has_san "$path-pg-server-tls" "$path-pg-rw.$ns.svc" || return 1
  done
  has_san temporal-pg-server-tls \
    "$(yq '.temporal.server.config.persistence.datastores.default.sql.connectAddr' "$chart/values.yaml" | cut -d: -f1)" &&
    has_san langfuse-pg-server-tls "$(yq '.langfuse.postgresql.host' "$chart/values.yaml")"
}

schema_rejects_bad_certificate() {
  local args
  for args in 'tls.certificates.temporal-web-tls.usages[0]=any' 'tls.certificates.temporal-web-tls.zz=1' \
    'tls.certificates.temporal-web-tls.dnsNames=null'; do
    if helm template bot-platform "$chart" -n "$ns" --set "$args" >/dev/null 2>"$tmp/err"; then
      fail "렌더링이 성공함: $args" || return 1
    fi
    grep -qF temporal-web-tls "$tmp/err" || { cat "$tmp/err"; return 1; }
  done
}

compose_names_and_sans_match_chart() {
  "$certs" issue "$tmp/compose" && "$certs" check "$tmp/compose" || return 1
  diff <(cert_names local | sort) <(find "$tmp/compose" -mindepth 1 -maxdepth 1 -type d | sed 's|.*/||' | sort) || return 1
  local name
  for name in $(cert_names local); do
    diff <(cert local "$name" '.spec.dnsNames[]' | sort) \
      <(openssl x509 -in "$tmp/compose/$name/tls.crt" -noout -ext subjectAltName |
        grep -o 'DNS:[^, ]*' | cut -d: -f2 | sort) || return 1
  done
}

compose_keys_are_private() {
  local open
  open=$(find "$tmp/compose" -name '*.key' ! -perm 600)
  [ -z "$open" ] || fail "0600이 아닌 키: $open" || return 1
  [ "$(find "$tmp/compose" -name ca.key)" = "$tmp/compose/ca.key" ] || fail "CA 키가 인증서 폴더에 있음"
}

# check_rejects <디렉터리> <메시지>
check_rejects() {
  if "$certs" check "$1" >"$tmp/check" 2>&1; then
    fail "검사가 통과함: $1" || return 1
  fi
  grep -qF -- "$2" "$tmp/check" || { echo "메시지에 없음: $2"; cat "$tmp/check"; return 1; }
}

compose_check_rejects_san_mismatch() {
  NAMESPACE=other check_rejects "$tmp/compose" "runtime-pg-server-tls: SAN 불일치"
}

compose_check_rejects_expiring_and_expired() {
  CERT_DAYS=13 "$certs" issue "$tmp/expiring" >/dev/null || return 1
  check_rejects "$tmp/expiring" "temporal-web-tls: 만료됐거나" || return 1
  CERT_DAYS=15 "$certs" issue "$tmp/enough" >/dev/null && "$certs" check "$tmp/enough"
}

compose_check_rejects_broken_files() {
  cp -R "$tmp/compose" "$tmp/broken"
  cp "$tmp/broken/temporal-web-tls/tls.key" "$tmp/broken/runtime-pg-server-tls/tls.key"
  check_rejects "$tmp/broken" "runtime-pg-server-tls: 키와 인증서가 짝이 아님" || return 1
  cp "$tmp/enough/ca.crt" "$tmp/broken/ca.crt"
  check_rejects "$tmp/broken" "temporal-web-tls: ca.crt가 현재 CA와 다름"
}

compose_issue_replaces_only_failing() {
  cp -R "$tmp/compose" "$tmp/reissue"
  rm "$tmp/reissue/temporal-web-tls/tls.key"
  "$certs" issue "$tmp/reissue" >"$tmp/issued" || return 1
  if [ "$(grep -c '^유지 ' "$tmp/issued")" -ne 10 ] || ! grep -qx '발급 temporal-web-tls' "$tmp/issued"; then
    cat "$tmp/issued"
    return 1
  fi
  cmp "$tmp/compose/ca.crt" "$tmp/reissue/ca.crt" && "$certs" check "$tmp/reissue"
}

compose_failed_issue_keeps_files() {
  CERT_DAYS=20 "$certs" issue "$tmp/unsigned" >/dev/null || return 1
  cp -R "$tmp/unsigned" "$tmp/unsigned-before"
  rm "$tmp/unsigned/ca.key" "$tmp/unsigned-before/ca.key"
  if "$certs" issue "$tmp/unsigned" >/dev/null 2>&1; then
    fail "CA 키가 없는데 발급이 성공함" || return 1
  fi
  diff -r "$tmp/unsigned-before" "$tmp/unsigned" && "$certs" check "$tmp/unsigned"
}

compose_uses_given_ca() {
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 365 -subj /CN=test-company-ca \
    -keyout "$tmp/company-ca.key" -out "$tmp/company-ca.crt" -addext keyUsage=critical,keyCertSign 2>/dev/null &&
    "$certs" issue "$tmp/given" "$tmp/company-ca.crt" "$tmp/company-ca.key" >/dev/null &&
    "$certs" check "$tmp/given" &&
    openssl verify -CAfile "$tmp/company-ca.crt" "$tmp/given/temporal-web-tls/tls.crt" || return 1
  [ ! -e "$tmp/given/ca.key" ] || fail "받은 CA인데 CA 키를 새로 만듦"
}

# signed_by <CA 인증서> <인증서 폴더>
signed_by() { openssl verify -CAfile "$1" "$2/tls.crt" >/dev/null 2>&1; }

# 사내 CA를 줘도 internode는 전용 CA가 서명하고, 공통 CA만 바꾸면 internode 인증서는 그대로
compose_internode_has_its_own_ca() {
  local dir=$tmp/internode name=temporal-internode-tls other
  "$certs" issue "$dir" >/dev/null && cp -R "$dir/$name" "$tmp/internode-before" &&
    "$certs" issue "$dir" "$tmp/company-ca.crt" "$tmp/company-ca.key" >"$tmp/issued" || return 1
  if ! grep -qx "유지 $name" "$tmp/issued" || [ "$(grep -c '^발급 ' "$tmp/issued")" -ne 10 ]; then
    cat "$tmp/issued"
    return 1
  fi
  diff -r "$tmp/internode-before" "$dir/$name" && signed_by "$dir/temporal-internode-ca.crt" "$dir/$name" || return 1
  if signed_by "$dir/ca.crt" "$dir/$name"; then fail "공통 CA가 internode 인증서를 검증함" || return 1; fi
  for other in $(cert_names local); do
    [ "$other" != "$name" ] || continue
    if signed_by "$dir/temporal-internode-ca.crt" "$dir/$other"; then fail "internode CA가 $other를 검증함" || return 1; fi
  done
  # 공통 CA로 되돌린 인증서는 검사가 거부하고, 전용 CA를 지우고 발급하면 새 CA로 바뀜
  cp -R "$dir" "$tmp/internode-shared" && cp "$dir/bot-worker-tls/"* "$tmp/internode-shared/$name/" &&
    check_rejects "$tmp/internode-shared" "$name: ca.crt가 현재 CA와 다름" || return 1
  rm "$dir"/temporal-internode-ca.* && "$certs" issue "$dir" "$tmp/company-ca.crt" "$tmp/company-ca.key" >"$tmp/issued" || return 1
  if [ "$(grep '^발급 ' "$tmp/issued")" != "발급 $name" ]; then cat "$tmp/issued"; return 1; fi
  "$certs" check "$dir" || return 1
  if cmp -s "$tmp/internode-before/ca.crt" "$dir/$name/ca.crt"; then fail "전용 CA가 그대로임"; fi
}

# issue_fails_and_keeps <발급 스크립트> <디렉터리> <메시지> <CA 인자>...: 발급이 실패하고 폴더 안 파일이 그대로인지
issue_fails_and_keeps() {
  local script=$1 dir=$2 wanted=$3
  shift 3
  rm -rf "$tmp/kept"
  cp -R "$dir" "$tmp/kept" || return 1
  if "$script" issue "$dir" "$@" >"$tmp/issue" 2>&1; then
    fail "발급이 성공함: $*" || return 1
  fi
  grep -qF -- "$wanted" "$tmp/issue" || { echo "메시지에 없음: $wanted"; cat "$tmp/issue"; return 1; }
  diff -r "$tmp/kept" "$dir" && "$certs" check "$dir"
}

# certs_with_values <폴더> [<yq 식>]: 발급 스크립트 사본을 두고, 식을 주면 고친 values.yaml도 둠
certs_with_values() {
  mkdir -p "$1/compose/tls" "$1/$chart" && cp "$certs" "$1/compose/tls/" || return 1
  [ $# -eq 1 ] || yq "$2" "$chart/values.yaml" >"$1/$chart/values.yaml"
}

compose_failed_ca_change_keeps_files() {
  local dir=$tmp/ca-change leaf=$tmp/given/temporal-web-tls
  "$certs" issue "$dir" >/dev/null || return 1
  issue_fails_and_keeps "$certs" "$dir" "do not match" "$tmp/company-ca.crt" "$dir/ca.key" &&
    issue_fails_and_keeps "$certs" "$dir" "$tmp/no.key" "$tmp/company-ca.crt" "$tmp/no.key" &&
    issue_fails_and_keeps "$certs" "$dir" "$tmp/no.crt" "$tmp/no.crt" "$tmp/company-ca.key" &&
    issue_fails_and_keeps "$certs" "$dir" "CA·용도" "$leaf/tls.crt" "$leaf/tls.key" || return 1
  # 앞 인증서는 서명되고 마지막 하나만 실패하는 경우
  certs_with_values "$tmp/bad-last" '.tls.certificates.zz-tls = {"dnsNames": ["zz"], "usages": ["bad"]}' &&
    issue_fails_and_keeps "$tmp/bad-last/$certs" "$dir" "extendedKeyUsage" \
      "$tmp/company-ca.crt" "$tmp/company-ca.key" || return 1
  "$certs" issue "$dir" "$tmp/company-ca.crt" "$tmp/company-ca.key" >/dev/null &&
    cmp "$tmp/company-ca.crt" "$dir/ca.crt" && "$certs" check "$dir"
}

compose_unreadable_certificate_list_fails() {
  local command root
  certs_with_values "$tmp/list-missing" &&
    certs_with_values "$tmp/list-empty" '.tls.certificates = {}' &&
    certs_with_values "$tmp/list-null" 'del(.tls.certificates)' || return 1
  for root in "$tmp/list-missing" "$tmp/list-empty" "$tmp/list-null"; do
    for command in issue check; do
      if "$root/$certs" "$command" "$root/out" >"$tmp/list" 2>&1; then
        fail "$command 종료 코드 0: $root" || return 1
      fi
      grep -qF "값이 비었거나 읽지 못함" "$tmp/list" || { cat "$tmp/list"; return 1; }
    done
    [ ! -e "$root/out" ] || fail "실패했는데 폴더를 만듦: $root" || return 1
    issue_fails_and_keeps "$root/$certs" "$tmp/compose" "값이 비었거나 읽지 못함" || return 1
  done
  # 목록은 읽지만 용도가 없는 인증서는 만료 검사를 건너뛰지 않고 실패
  certs_with_values "$tmp/no-usages" '.tls.certificates.temporal-web-tls.usages = []' || return 1
  if "$tmp/no-usages/$certs" check "$tmp/compose" >"$tmp/list" 2>&1; then
    fail "용도가 없는데 검사가 통과함" || return 1
  fi
  issue_fails_and_keeps "$tmp/no-usages/$certs" "$tmp/compose" "usages"
}

# connect <접속 이름> <CA> <s_client 추가 인자>...
connect() {
  local host=$1 ca=$2
  shift 2
  openssl s_client -connect "127.0.0.1:$port" -CAfile "$ca" -servername "$host" -verify_hostname "$host" \
    -verify_return_error "$@" </dev/null >"$tmp/client" 2>&1
}

# refused <stderr에 있어야 하는 문자열> <connect 인자>...
refused() {
  local wanted=$1
  shift
  if connect "$@"; then
    fail "연결이 성공함: $*" || return 1
  fi
  grep -qF -- "$wanted" "$tmp/client" || { echo "다른 이유로 실패"; cat "$tmp/client"; return 1; }
}

# tls_connection <인증서 폴더> <접속 이름>: 이름이 맞으면 연결, SAN에 없는 이름과 만료 뒤 시각은 거부
tls_connection() {
  local dir=$1 host=$2 try=0 result=0
  openssl s_server -accept 127.0.0.1:0 -cert "$dir/tls.crt" -key "$dir/tls.key" -www >"$tmp/server" 2>&1 &
  server_pid=$!
  until port=$(sed -n 's/^ACCEPT .*:\([0-9][0-9]*\)$/\1/p' "$tmp/server") && [ -n "$port" ]; do
    try=$((try + 1))
    [ "$try" -lt 50 ] || { cat "$tmp/server"; return 1; }
    sleep 0.1
  done
  connect "$host" "$dir/ca.crt" || { cat "$tmp/client"; result=1; }
  refused "hostname mismatch" "other.$host" "$dir/ca.crt" || result=1
  refused "certificate has expired" "$host" "$dir/ca.crt" -attime $(($(date +%s) + 91 * 86400)) || result=1
  kill "$server_pid" 2>/dev/null
  wait "$server_pid" 2>/dev/null
  server_pid=
  return "$result"
}

alert_fires_14_days_before_expiry() {
  mkdir -p "$tmp/rules"
  yq -N 'select(.kind == "ConfigMap") | .data."tls.rules.yaml"' "$tmp/local.yaml" >"$tmp/rules/tls.rules.yaml"
  # 평가 시각은 0에서 시작. 만료 15일 남음은 조용하고 13일 남음은 1시간 뒤 경보
  cat >"$tmp/rules/test.yaml" <<EOF
rule_files: [tls.rules.yaml]
evaluation_interval: 1m
tests:
  - interval: 1m
    input_series:
      - series: 'certmanager_certificate_expiration_timestamp_seconds{namespace="$ns",name="far"}'
        values: '$((15 * 86400 + 7200))+0x120'
      - series: 'certmanager_certificate_expiration_timestamp_seconds{namespace="$ns",name="near"}'
        values: '$((13 * 86400))+0x120'
    alert_rule_test:
      - eval_time: 90m
        alertname: CertificateExpiresWithin14Days
        exp_alerts:
          - exp_labels:
              namespace: $ns
              name: near
            exp_annotations:
              summary: '인증서 near 만료까지 14일 미만. 자동 갱신 실패를 확인'
EOF
  if command -v crane >/dev/null; then
    printf 'images:\n  - {repository: %s, tag: %s, digest: "%s"}\nprerequisites: []\n' \
      "$prometheus" "$prometheus_tag" "$prometheus_digest" >"$tmp/prometheus.yaml"
    local/preload.sh "$tmp/prometheus.yaml" || return 1
  fi
  tar -C "$tmp/rules" -cf - . | docker run --rm -i --network none --entrypoint sh \
    "$prometheus@$prometheus_digest" -c 'cd /tmp && tar -xf - && promtool test rules test.yaml'
}

cluster_with_cert_manager() {
  kind create cluster --name "$cluster" --image "$node_image" --wait 180s || return 1
  # 레지스트리에 노드가 직접 닿지 않는 환경에서는 호스트의 crane으로 미리 적재
  if command -v crane >/dev/null; then
    yq '{"images": [], "prerequisites": [.prerequisites[] | select(.name == "cert-manager") |
      .images |= map(select(.name != "cert-manager-startupapicheck" and .name != "cert-manager-acmesolver"))]}' \
      versions.yaml >"$tmp/cert-manager-images.yaml"
    local/preload.sh --kind "$cluster" "$tmp/cert-manager-images.yaml" || return 1
  fi
  local repository version
  repository=$(yq '.prerequisites[] | select(.name == "cert-manager") | .repository' versions.yaml)
  version=$(yq '.prerequisites[] | select(.name == "cert-manager") | .version' versions.yaml)
  helm upgrade --install cert-manager "$repository/cert-manager" --version "$version" -n cert-manager \
    --create-namespace -f charts/cert-manager-values.yaml --set startupapicheck.enabled=false \
    --wait --timeout 5m && kubectl create namespace "$ns"
}

# webhook이 준비되기 전에는 apply가 거절되므로 다시 시도
apply() {
  local try=0
  until kubectl apply "$@" >"$tmp/apply" 2>&1; do
    try=$((try + 1))
    [ "$try" -lt 30 ] || { cat "$tmp/apply"; return 1; }
    sleep 2
  done
}

# secret <이름> <폴더>
secret() {
  local key
  mkdir -p "$2"
  for key in tls.crt tls.key ca.crt; do
    kubectl -n "$ns" get secret "$1" -o "jsonpath={.data.${key/./\\.}}" | openssl base64 -d -A >"$2/$key"
    [ -s "$2/$key" ] || fail "Secret $1에 $key 없음" || return 1
  done
}

# issues <환경> <CA 인증서를 가진 Secret>
issues() {
  local env=$1 name dir ca
  yq 'select(.kind == "Certificate" or .kind == "Issuer")' "$tmp/$env.yaml" >"$tmp/$env-certificates.yaml"
  apply -n "$ns" -f "$tmp/$env-certificates.yaml" &&
    kubectl -n "$ns" wait --for=condition=Ready certificate --all --timeout=180s || return 1
  diff <(cert_names local | sort) \
    <(kubectl -n "$ns" get certificate -o name | sed 's|.*/||' | grep -vx temporal-internode-ca | sort) || return 1
  kubectl -n cert-manager get secret "$2" -o 'jsonpath={.data.tls\.crt}' |
    openssl base64 -d -A >"$tmp/$env-ca.crt"
  kubectl -n "$ns" get secret temporal-internode-ca -o 'jsonpath={.data.tls\.crt}' |
    openssl base64 -d -A >"$tmp/$env-internode-ca.crt"
  for name in $(cert_names "$env"); do
    dir=$tmp/$env-secrets/$name
    secret "$name" "$dir" || return 1
    ca=$tmp/$env-ca.crt
    [ "$name" != temporal-internode-tls ] || ca=$tmp/$env-internode-ca.crt
    cmp "$dir/ca.crt" "$ca" || fail "$name ca.crt가 발급자 CA와 다름" || return 1
    openssl verify -CAfile "$ca" "$dir/tls.crt" >/dev/null || return 1
    diff <(cert "$env" "$name" '.spec.dnsNames[]' | sort) \
      <(openssl x509 -in "$dir/tls.crt" -noout -ext subjectAltName |
        grep -o 'DNS:[^, ]*' | cut -d: -f2 | sort) || return 1
  done
}

issues_local() {
  apply -f compose/tls/clusterissuer-local.yaml &&
    kubectl wait --for=condition=Ready clusterissuer/local-ca --timeout=180s &&
    issues local local-ca
}

# 유효 1시간, 만료 59분 전 갱신으로 다시 만들면 약 1분 뒤 스스로 갱신함
renews_automatically() {
  local name=temporal-internode-tls first revision='' try=0
  kubectl -n "$ns" delete certificate "$name" && kubectl -n "$ns" delete secret "$name" || return 1
  n=$name yq 'select(.metadata.name == strenv(n)) | .spec.duration = "1h" | .spec.renewBefore = "59m"' \
    "$tmp/local-certificates.yaml" >"$tmp/short.yaml"
  apply -n "$ns" -f "$tmp/short.yaml" &&
    kubectl -n "$ns" wait --for=condition=Ready "certificate/$name" --timeout=120s &&
    secret "$name" "$tmp/before" || return 1
  first=$(openssl x509 -in "$tmp/before/tls.crt" -noout -serial)
  until [ "${revision:-0}" -ge 2 ]; do
    try=$((try + 1))
    [ "$try" -lt 90 ] || { kubectl -n "$ns" describe certificate "$name"; return 1; }
    sleep 2
    revision=$(kubectl -n "$ns" get certificate "$name" -o 'jsonpath={.status.revision}')
  done
  kubectl -n "$ns" wait --for=condition=Ready "certificate/$name" --timeout=60s &&
    secret "$name" "$tmp/after" || return 1
  [ "$(openssl x509 -in "$tmp/after/tls.crt" -noout -serial)" != "$first" ] ||
    fail "갱신 뒤에도 일련번호가 같음" || return 1
  diff <(openssl x509 -in "$tmp/before/tls.crt" -noout -ext subjectAltName) \
    <(openssl x509 -in "$tmp/after/tls.crt" -noout -ext subjectAltName)
}

issues_company() {
  local name
  name=$(yq '.tls.clusterIssuer' tests/fixtures/values/company-site.yaml)
  kubectl -n "$ns" delete certificate --all && kubectl -n "$ns" delete secret --all || return 1
  kubectl -n cert-manager create secret tls company-ca \
    --cert="$tmp/company-ca.crt" --key="$tmp/company-ca.key" || return 1
  NAME=$name yq '.metadata.name = strenv(NAME)' compose/tls/clusterissuer-company.yaml >"$tmp/issuer.yaml"
  apply -f "$tmp/issuer.yaml" &&
    kubectl wait --for=condition=Ready "clusterissuer/$name" --timeout=120s &&
    issues company company-ca || return 1
  if openssl verify -CAfile "$tmp/local-ca.crt" "$tmp/company-secrets/temporal-web-tls/tls.crt" >/dev/null 2>&1; then
    fail "사내 발급 인증서가 로컬 CA로도 검증됨"
  fi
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

for t in renders_same_certificates issuer_follows_values lifetime_is_90_days_and_renews_before_alert \
  certificates_match_consumers schema_rejects_bad_certificate compose_names_and_sans_match_chart \
  compose_keys_are_private compose_check_rejects_san_mismatch compose_check_rejects_expiring_and_expired \
  compose_check_rejects_broken_files compose_issue_replaces_only_failing compose_failed_issue_keeps_files \
  compose_uses_given_ca compose_internode_has_its_own_ca compose_failed_ca_change_keeps_files compose_unreadable_certificate_list_fails; do
  run "$t" "$t"
done
run tls_connection_compose tls_connection "$tmp/compose/runtime-pg-server-tls" runtime-pg-rw
run alert_fires_14_days_before_expiry alert_fires_14_days_before_expiry
run cluster_with_cert_manager cluster_with_cert_manager
# 뒤 검사는 모두 이 클러스터가 필요함
[ "$failed" -eq 0 ] || { echo "${ran}개 실행, ${failed}개 실패. 클러스터 검사 앞에서 중단"; exit 1; }
run issues_local issues_local
run tls_connection_local tls_connection "$tmp/local-secrets/temporal-frontend-tls" temporal-frontend
run renews_automatically renews_automatically
run issues_company issues_company
run tls_connection_company tls_connection "$tmp/company-secrets/temporal-frontend-tls" temporal-frontend

echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
