#!/usr/bin/env bash
# 웹훅 프록시 검사. Compose와 kind에 실제로 띄워 경로, 발신 IP, 본문 크기, 요청 속도 제한을 확인
# 사용법: tests/ingress.sh                 전체. docker, kind, 레지스트리 접속이 필요. 만든 컨테이너와 클러스터는 끝나면 지움
#         tests/ingress.sh github-ranges   허용 목록을 GitHub이 공개한 웹훅 발신 대역과 대조. gh가 필요
# 테스트 함수는 마지막 run 줄에서 이름으로 부름
# 작은따옴표 안의 $는 yq 변수
# shellcheck disable=SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
script=$chart/templates/ingress/_edge-proxy.sh.tpl
ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
company=(-f values-company.yaml -f tests/fixtures/values/company-site.yaml)
local_env=(-f values-local.yaml)

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
  done
}

need yq
github_ranges() { yq '.ingress.allow.github[]' "$chart/values.yaml"; }

if [ "${1:-}" = github-ranges ]; then
  need gh
  published=$(gh api meta --jq '.hooks[]') || exit 2
  diff <(github_ranges | sort) <(sort <<<"$published") ||
    { echo "GitHub 웹훅 발신 대역이 바뀜. values.yaml의 ingress.allow.github과 compose/proxy.yaml을 고칠 것"; exit 1; }
  exit 0
fi
[ $# -eq 0 ] || { echo "사용법: tests/ingress.sh [github-ranges]" >&2; exit 2; }

need helm docker kind kubectl curl openssl python3
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

# Docker VM은 홈 폴더만 공유하기도 하므로 바인드 마운트할 파일을 저장소 안(git 밖)에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/ingress-test.XXXXXX")
project=ingress-test-$$
cluster=ingress-test-$$
forward_pid=
export KUBECONFIG=$tmp/kubeconfig

compose() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$project" \
    --env-file env/local.env --env-file "$tmp/test.env" -f compose/compose.yaml -f "$tmp/override.yaml" "$@"
}

cleanup() {
  [ -z "$forward_pid" ] || kill "$forward_pid" 2>/dev/null
  [ ! -f "$tmp/override.yaml" ] || compose down -v --remove-orphans >/dev/null 2>&1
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

# render <환경>: 인그레스 템플릿만 $tmp/<환경>.yaml에 씀
render() {
  local args=("${local_env[@]}")
  [ "$1" = local ] || args=("${company[@]}")
  helm template bot-platform "$chart" -n "$ns" "${args[@]}" \
    -s templates/ingress/ingress.yaml -s templates/ingress/edge-proxy.yaml >"$tmp/$1.yaml"
}

ingress_opens_only_webhook_paths() {
  local env host
  for env in company local; do
    render "$env" || return 1
    host=webhook.localhost
    [ "$env" = local ] || host=webhook.example.com
    diff - <(yq -N 'select(.kind == "Ingress") | .spec | .tls[] as $t | .rules[] | .host as $h | .http.paths[] |
      [$h, $t.hosts[0], $t.secretName, .path, .pathType, .backend.service.name, .backend.service.port.name] |
      join(" ")' "$tmp/$env.yaml" | grep .) <<EXPECTED || return 1
$host $host edge-tls /webhooks/github Exact edge-proxy http
$host $host edge-tls /webhooks/jira Exact edge-proxy http
EXPECTED
    [ "$(yq -N 'select(.kind == "Certificate") | .spec.secretName + " " + .spec.dnsNames[]' "$tmp/$env.yaml" | grep .)" = "edge-tls $host" ] ||
      fail "$env 인증서의 도메인이 다름" || return 1
  done
}

helm_and_compose_allow_same_github_ranges() {
  local want
  want=$(github_ranges | paste -sd, -)
  [ "$want" = "$(yq '.services.proxy.environment.WEBHOOK_GITHUB_ALLOW' compose/proxy.yaml)" ] ||
    fail "compose/proxy.yaml의 목록이 values.yaml과 다름"
}

# 목록이 비거나 전체를 여는 대역이 들어가면 발신 IP 검사가 없는 것과 같음
schema_rejects_open_ranges() {
  local key value
  for key in allow.github allow.jira trustedProxies; do
    for value in '[]' '["0.0.0.0/0"]' '["::/0"]' '["10.0.0.1"]' '["10.0.0.0/33"]'; do
      if helm template bot-platform "$chart" -n "$ns" --set-json "ingress.$key=$value" >/dev/null 2>"$tmp/err"; then
        fail "렌더링이 성공함: $key $value" || return 1
      fi
      grep -qF "at '/ingress/${key//.//}" "$tmp/err" || { cat "$tmp/err"; return 1; }
    done
  done
}

# start <이름=값>...: 기본 환경에 인자를 덮어 스크립트를 실행. envoy 자리에는 성공하는 명령을 둠
start() {
  env -i PATH="$tmp/bin:$PATH" WEBHOOK_HOST=webhook.localhost WEBHOOK_GITHUB_ALLOW=192.0.2.0/24 \
    WEBHOOK_JIRA_ALLOW=192.0.2.0/24 WEBHOOK_TRUSTED_PROXIES=192.0.2.0/24 PROXY_TLS=off "$@" \
    sh "$script" >"$tmp/start" 2>&1
}

script_rejects_open_ranges() {
  local key value
  mkdir -p "$tmp/bin"
  printf '#!/bin/sh\n' >"$tmp/bin/envoy"
  chmod +x "$tmp/bin/envoy"
  start A=1 || { cat "$tmp/start"; return 1; }
  for key in WEBHOOK_GITHUB_ALLOW WEBHOOK_JIRA_ALLOW WEBHOOK_TRUSTED_PROXIES; do
    for value in '' 0.0.0.0/0 ::/0 192.0.2.0/24,0.0.0.0/0 192.0.2.1 192.0.2.0/33 "192.0.2.0/24'}"; do
      if start "$key=$value"; then fail "시작함: $key=$value" || return 1; fi
      grep -qF "edge-proxy: $key" "$tmp/start" || { cat "$tmp/start"; return 1; }
    done
  done
  for value in WEBHOOK_HOST= 'WEBHOOK_HOST=*' PROXY_TLS= PROXY_TLS=yes; do
    if start "$value"; then fail "시작함: $value" || return 1; fi
    grep -qF "edge-proxy: ${value%%=*}" "$tmp/start" || { cat "$tmp/start"; return 1; }
  done
}

cert_is_issued_and_checked() {
  local cert=compose/proxy/cert.sh dir=$tmp/secrets host=webhook.localhost
  compose/tls/certs.sh issue "$dir" >/dev/null && "$cert" issue "$dir" "$host" && "$cert" check "$dir" "$host" &&
    openssl verify -CAfile "$dir/ca.crt" -purpose sslserver "$dir/edge-tls/tls.crt" || return 1
  [ -z "$(find "$dir/edge-tls" -type f ! -perm 600)" ] || fail "0600이 아닌 파일이 있음" || return 1
  [ "$("$cert" issue "$dir" "$host")" = "유지 edge-tls" ] || fail "남은 인증서를 다시 발급함" || return 1
  if "$cert" check "$dir" other.localhost >"$tmp/cert"; then fail "다른 도메인을 통과시킴" || return 1; fi
  grep -qF '도메인이 다름' "$tmp/cert" || { cat "$tmp/cert"; return 1; }

  cp -R "$dir" "$tmp/expiring"
  rm -r "$tmp/expiring/edge-tls"
  CERT_DAYS=13 "$cert" issue "$tmp/expiring" "$host" >/dev/null || return 1
  if "$cert" check "$tmp/expiring" "$host" >"$tmp/cert"; then fail "13일 남은 인증서를 통과시킴" || return 1; fi
  grep -qF '안에 만료' "$tmp/cert" || { cat "$tmp/cert"; return 1; }
  # 발급에 실패하면 쓰던 파일이 남음
  cp -R "$tmp/expiring" "$tmp/no-ca"
  rm "$tmp/no-ca/ca.key"
  if "$cert" issue "$tmp/no-ca" "$host" >/dev/null 2>&1; then fail "CA 키 없이 발급함" || return 1; fi
  diff -r "$tmp/expiring/edge-tls" "$tmp/no-ca/edge-tls" || return 1
  cp "$dir/edge-tls/tls.key" "$tmp/expiring/edge-tls/tls.key"
  CERT_DAYS=90 "$cert" issue "$tmp/expiring" "$host" >/dev/null && "$cert" check "$tmp/expiring" "$host" || return 1
  cp "$dir/edge-tls/tls.key" "$tmp/expiring/edge-tls/tls.key"
  if "$cert" check "$tmp/expiring" "$host" >"$tmp/cert"; then fail "짝이 아닌 키를 통과시킴" || return 1; fi
  grep -qF '짝이 아님' "$tmp/cert" || { cat "$tmp/cert"; return 1; }
}

envoy=$(yq '.images[] | select(.name == "envoy") | .repository + ":" + .tag + "@" + .digest' versions.yaml)

# 관문 자리의 서버. 받은 경로를 응답 헤더로 돌려줌
stub='static_resources:
  listeners:
    - address: {socket_address: {address: 0.0.0.0, port_value: 8080}}
      filter_chains:
        - filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: gateway
                http_filters:
                  - name: envoy.filters.http.buffer
                    typed_config: {"@type": type.googleapis.com/envoy.extensions.filters.http.buffer.v3.Buffer, max_request_bytes: 33554432}
                  - name: envoy.filters.http.router
                    typed_config: {"@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router}
                route_config:
                  virtual_hosts:
                    - name: all
                      domains: ["*"]
                      response_headers_to_add: [{header: {key: x-gateway-path, value: "%REQ(:PATH)%"}}]
                      routes: [{match: {prefix: /}, direct_response: {status: 202}}]'

# needed_images <이름>...: 이미지 목록 파일을 만들어 경로를 출력
needed_images() {
  NAMES=" $* " yq '{"images": [.images[] | select(.name as $n | strenv(NAMES) | contains(" " + $n + " "))], "prerequisites": []}' \
    versions.yaml >"$tmp/images.yaml"
  echo "$tmp/images.yaml"
}

# up <WEBHOOK_TRUSTED_PROXIES> <WEBHOOK_JIRA_ALLOW>: 프록시를 띄우고 base에 주소를 둠
up() {
  printf '%s\n' "BOT_SECRETS_DIR=$tmp/secrets" PROXY_HTTPS_PORT=0 \
    "WEBHOOK_TRUSTED_PROXIES=$1" "WEBHOOK_JIRA_ALLOW=$2" >"$tmp/test.env"
  compose up -d --wait proxy gateway || { compose logs; return 1; }
  local port
  port=$(compose port proxy 8443) && port=${port##*:} || return 1
  base=https://webhook.localhost:$port
  curl_args=(--cacert "$tmp/secrets/ca.crt" --resolve "webhook.localhost:$port:127.0.0.1")
}

compose_proxy_starts() {
  if command -v crane >/dev/null; then
    local/preload.sh "$(needed_images envoy busybox)" || return 1
  fi
  IMAGE=$envoy STUB=$stub yq -n '.services.gateway = {"image": strenv(IMAGE), "command": ["--config-yaml", strenv(STUB)],
    "networks": ["app"], "healthcheck": {"test": ["CMD", "bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/8080"],
    "interval": "1s"}}' >"$tmp/override.yaml"
  up 192.0.2.0/24 192.0.2.0/24 || return 1
  # 호스트에서 연 연결은 edge 네트워크의 게이트웨이 주소로 보임
  peer=$(docker network inspect "${project}_edge" -f '{{(index .IPAM.Config 0).Gateway}}') && [ -n "$peer" ] &&
    up "$peer/32" "$jira"
}

# send <기대 상태 코드> <발신 IP> <경로> <curl 인자>...: 202는 관문까지 가고 나머지는 가지 않아야 함. 본문은 body
body='{}'
send() {
  local want=$1 from=$2 path=$3 got reached
  shift 3
  got=$(curl -s -m 20 -D "$tmp/headers" -o /dev/null -w '%{http_code}' "${curl_args[@]}" --path-as-is -X POST --data-binary "$body" \
    ${from:+-H "X-Forwarded-For: $from"} "$@" "$base$path")
  reached=$(tr -d '\r' <"$tmp/headers" | sed -n 's/^x-gateway-path: //p')
  [ "$got" = "$want" ] || fail "$path ($from) $*: $got, 기대값 $want" || return 1
  if [ "$want" = 202 ]; then
    [ "$reached" = "$path" ] || fail "관문이 받은 경로: $reached, 기대값 $path"
  else
    [ -z "$reached" ] || fail "거부했는데 관문까지 감: $reached"
  fi
}

jira=198.51.100.7/32
outsider=203.0.113.9
github_ip=140.82.112.1
jira_ip=${jira%/*}

webhooks_reach_gateway() {
  local range
  for range in $(github_ranges); do
    send 202 "${range%/*}" /webhooks/github || return 1
  done
  send 202 "$github_ip" '/webhooks/github?x=1' && send 202 "$jira_ip" '/webhooks/jira?secret=query-secret'
}

rejects_other_paths() {
  local path from
  for from in "$github_ip" "$jira_ip"; do
    for path in / /webhooks /webhooks/ /webhooks/github/ /webhooks/github/x /webhooks/jira/ /webhooks/jirax /webhooks/GITHUB \
      /webhooks//github /webhooks/%67ithub /webhooks/jira/../github /webhooks/github/../../admin /webhooks/slack /healthz; do
      send 403 "$from" "$path" || return 1
    done
  done
}

rejects_other_methods_and_hosts() {
  send 403 "$github_ip" /webhooks/github -X GET && send 403 "$github_ip" /webhooks/github -X PUT &&
    send 403 "$github_ip" /webhooks/github -H 'Host: temporal.localhost'
}

rejects_unlisted_addresses() {
  send 403 "$outsider" /webhooks/github && send 403 "$outsider" /webhooks/jira || return 1
  # 헤더가 없으면 앞단의 주소를 발신 주소로 봄
  send 403 '' /webhooks/github && send 403 '' /webhooks/jira || return 1
  # 경로마다 목록이 다름
  send 403 "$jira_ip" /webhooks/github && send 403 "$github_ip" /webhooks/jira
}

# 앞단은 받은 헤더의 오른쪽에 실제 주소를 붙임. 왼쪽은 보낸 쪽이 적은 값
rejects_forged_left_entries() {
  send 403 "$github_ip, $outsider" /webhooks/github && send 403 "$github_ip, $outsider, $peer" /webhooks/github &&
    send 403 "$github_ip" /webhooks/github -H "X-Forwarded-For: $outsider" &&
    send 202 "$outsider, $github_ip" /webhooks/github && send 202 "$outsider, $github_ip, $peer" /webhooks/github
}

limits_body_size() {
  local path from body
  head -c 2097152 /dev/zero >"$tmp/max"
  head -c 2097153 /dev/zero >"$tmp/over"
  for path in github jira; do
    from=$github_ip
    [ "$path" = github ] || from=$jira_ip
    body=@$tmp/max
    send 202 "$from" "/webhooks/$path" -H 'Expect:' || return 1
    body=@$tmp/over
    send 413 "$from" "/webhooks/$path" -H 'Expect:' &&
      send 413 "$from" "/webhooks/$path" -H 'Expect:' -H 'Transfer-Encoding: chunked' || return 1
  done
}

# flood <발신 IP> <경로>: 요청 1000개를 한꺼번에 보내 상태 코드마다 개수를 $tmp/flood에 둠
flood() {
  curl -s -Z --parallel-max 50 -m 60 -o /dev/null -w '%{http_code}\n' "${curl_args[@]}" -X POST -d '{}' \
    -H "X-Forwarded-For: $1" "$base$2?n=[1-1000]" | sort | uniq -c | awk '{ print $2, $1 }' >"$tmp/flood"
  [ "$(awk '{ t += $2 } END { print t }' "$tmp/flood")" = 1000 ] || { cat "$tmp/flood"; return 1; }
}

limits_request_rate_per_path() {
  # 목록 밖 요청은 제한량을 쓰지 않고 거부됨
  flood "$outsider" /webhooks/github || return 1
  [ "$(cat "$tmp/flood")" = "403 1000" ] || { cat "$tmp/flood"; return 1; }
  flood "$github_ip" /webhooks/github || return 1
  send 202 "$jira_ip" /webhooks/jira || return 1
  cat "$tmp/flood"
  awk '$1 == 202 { ok = $2 } $1 == 429 { over = $2 } $1 != 202 && $1 != 429 { bad = 1 }
    END { exit !(ok >= 200 && over > 0 && !bad) }' "$tmp/flood"
}

log_has_address_without_query() {
  compose logs --no-log-prefix proxy >"$tmp/log" 2>&1
  # grep -q는 먼저 끝나 앞의 grep을 SIGPIPE로 실패시킴
  grep -F "\"client\":\"$jira_ip\"" "$tmp/log" | grep -F '"path":"/webhooks/jira"' >/dev/null ||
    fail "발신 주소와 경로가 로그에 없음" || return 1
  ! grep -F query-secret "$tmp/log" || fail "질의 문자열이 로그에 남음"
}

unavailable_gateway_is_not_acknowledged() {
  compose stop -t 1 gateway >/dev/null 2>&1 || return 1
  local got
  got=$(curl -s -m 20 -o /dev/null -w '%{http_code}' "${curl_args[@]}" -X POST -d '{}' \
    -H "X-Forwarded-For: $github_ip" "$base/webhooks/github")
  [ "$got" = 503 ] || fail "상태 코드 $got, 기대값 503"
}

# 연결한 주소가 신뢰하는 앞단이 아니면 헤더를 무시하고 연결 주소로 판정
ignores_header_from_untrusted_peer() {
  up 192.0.2.0/24 "$peer/32" && send 403 "$github_ip" /webhooks/github && send 403 '' /webhooks/github &&
    send 202 "$outsider" /webhooks/jira && send 202 '' /webhooks/jira
}

cluster_starts() {
  kind create cluster --name "$cluster" --image "$node_image" --wait 180s || return 1
  if command -v crane >/dev/null; then
    local/preload.sh --kind "$cluster" "$(needed_images envoy)" || return 1
  fi
}

# Certificate는 cert-manager가 없어 뺌(발급은 tests/tls.sh). 인그레스 컨트롤러도 없어 Ingress는 API 서버의 형식 검사까지
helm_proxy_serves() {
  local try=0 port
  render local && yq 'select(.kind != "Certificate")' "$tmp/local.yaml" >"$tmp/apply.yaml" || return 1
  IMAGE=$envoy STUB=$stub yq -n '{"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "gateway",
    "labels": {"app.kubernetes.io/name": "gateway", "app.kubernetes.io/instance": "bot-platform"}},
    "spec": {"containers": [{"name": "gateway", "image": strenv(IMAGE), "args": ["--config-yaml", strenv(STUB)]}]}}' \
    >"$tmp/gateway.yaml"
  kubectl create namespace "$ns" && kubectl -n "$ns" apply -f "$tmp/gateway.yaml" -f "$tmp/apply.yaml" &&
    kubectl -n "$ns" expose pod gateway --port 8080 || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready pod/gateway --timeout=120s ||
    ! kubectl -n "$ns" rollout status deployment/edge-proxy --timeout=120s; then
    kubectl -n "$ns" describe pods
    kubectl -n "$ns" logs deployment/edge-proxy
    return 1
  fi
  kubectl -n "$ns" port-forward --address 127.0.0.1 service/edge-proxy :http >"$tmp/forward" 2>&1 &
  forward_pid=$!
  until port=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\) .*/\1/p' "$tmp/forward") && [ -n "$port" ]; do
    try=$((try + 1))
    [ "$try" -lt 50 ] || { cat "$tmp/forward"; return 1; }
    sleep 0.2
  done
  base=http://webhook.localhost:$port
  curl_args=(--resolve "webhook.localhost:$port:127.0.0.1")
  try=0
  until send 202 "$github_ip" /webhooks/github >"$tmp/send"; do
    try=$((try + 1))
    [ "$try" -lt 15 ] || { cat "$tmp/send"; kubectl -n "$ns" logs deployment/edge-proxy; return 1; }
    sleep 1
  done
  send 403 "$outsider" /webhooks/github && send 403 "$github_ip" /webhooks/github/x && send 403 "$github_ip" /webhooks/jira
}

# connects <대상>: 그 파드에서 API 서버로 연결되는지
connects() {
  # $KUBERNETES_SERVICE_HOST는 파드의 환경 변수
  kubectl -n "$ns" exec "$1" -- timeout 3 bash -c 'exec 3<>"/dev/tcp/$KUBERNETES_SERVICE_HOST/443"' 2>/dev/null
}

network_policy_limits_proxy_to_gateway() {
  connects pod/gateway || fail "정책이 없는 파드도 연결되지 않아 비교할 수 없음" || return 1
  ! connects deployment/edge-proxy || fail "프록시 파드가 API 서버에 연결됨"
}

ran=0
failed=0
run() {
  ran=$((ran + 1))
  if "$1" >"$tmp/out" 2>&1; then
    echo "ok $1"
  else
    echo "FAIL $1"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
  fi
}
# 뒤 검사가 모두 앞 단계의 결과를 쓰면 여기서 멈춤
stop_if_failed() {
  [ "$failed" -eq 0 ] || { echo "${ran}개 실행, ${failed}개 실패. 뒤 검사는 실행하지 않음"; exit 1; }
}

run ingress_opens_only_webhook_paths
run helm_and_compose_allow_same_github_ranges
run schema_rejects_open_ranges
run script_rejects_open_ranges
run cert_is_issued_and_checked
stop_if_failed
run compose_proxy_starts
stop_if_failed
run webhooks_reach_gateway
run rejects_other_paths
run rejects_other_methods_and_hosts
run rejects_unlisted_addresses
run rejects_forged_left_entries
run limits_body_size
run limits_request_rate_per_path
run log_has_address_without_query
run unavailable_gateway_is_not_acknowledged
run ignores_header_from_untrusted_peer
run cluster_starts
stop_if_failed
run helm_proxy_serves
run network_policy_limits_proxy_to_gateway

echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
