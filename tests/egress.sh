#!/usr/bin/env bash
# 아웃바운드 허용 목록, 프록시, NetworkPolicy 검사. 설명은 docs/design/egress.md
# 사용법: tests/egress.sh [static|compose|kind]
#   인자 없음  전부
#   static     목록 대조와 렌더링. 컨테이너를 띄우지 않음
#   compose    프록시를 Compose로 띄우고 접속 확인
#   kind       정책과 프록시를 kind 클러스터에 넣고 접속 확인
# 실제 외부 호스트에는 접속하지 않음. 허용 호스트 이름은 시험용 DNS가 시험용 서버로 풀어 줌
# 테스트 함수는 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
network=$chart/templates/network
ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
company=(-f values-company.yaml -f tests/fixtures/values/company-site.yaml)
# 어느 목록에도 없는 호스트
stranger=not-allowed.example.com
marker=egress-test-target

mode=${1:-all}
case $mode in
  all) tools="helm yq python3 docker kind kubectl crane" ;;
  static) tools="helm yq python3 docker" ;;
  compose) tools="yq docker crane" ;;
  kind) tools="helm yq docker kind kubectl crane" ;;
  *) echo "사용법: tests/egress.sh [static|compose|kind]" >&2; exit 2 ;;
esac
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
if [ "$mode" != compose ]; then
  while read -r name version; do
    [ -f "$chart/charts/${name}-${version}.tgz" ] ||
      { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
  done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")
fi

tmp=$(mktemp -d)
project=
cluster=
cleanup() {
  [ -z "$project" ] || compose down -v --timeout 1 >/dev/null 2>&1
  [ -z "$cluster" ] || kind delete cluster --name "$cluster" --kubeconfig "$tmp/kubeconfig" >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

groups=$(yq '.groups | keys | .[]' egress-allow.yaml)
all_hosts=$(yq '.groups[][].host' egress-allow.yaml | sort -u)
hosts_of() { group=$1 yq '.groups[strenv(group)][].host' egress-allow.yaml; }
image_of() { name=$1 yq '.images[] | select(.name == strenv(name)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
envoy=$(image_of envoy)
busybox=$(image_of busybox)

ran=0 failed=0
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

# --- static

render() { helm template bot-platform "$chart" -n "$ns" "$@"; }

allow_lists_match() {
  yq -o=json '.groups | map_values(map(.host))' egress-allow.yaml >"$tmp/want"
  diff "$tmp/want" <(yq -o=json '.egress.allow' "$chart/values.yaml") &&
    diff "$tmp/want" <(yq -o=json '.services | with_entries(.key |= sub("^egress-", "")) |
      map_values(.environment.EGRESS_ALLOW | split(","))' compose/egress.yaml)
}
every_allowed_host_has_reason() {
  [ -z "$(yq '.groups[][] | select((.why // "") == "") | .host' egress-allow.yaml)" ]
}
worker_and_guard_lists_are_disjoint() {
  [ -z "$(comm -12 <(hosts_of worker | sort) <(hosts_of guard | sort))" ]
}

# rejects <stderr에 있어야 하는 문자열> <helm template 인자>...
rejects() {
  local wanted=$1
  shift
  if render "$@" >/dev/null 2>"$tmp/err"; then
    echo "렌더링이 성공함: $*"
    return 1
  fi
  grep -qF -- "$wanted" "$tmp/err" || { cat "$tmp/err"; return 1; }
}
template_rejects_host_shared_by_worker_and_guard() {
  rejects "같은 호스트가 있음: api.github.com" \
    --set-json 'egress.allow.worker=["api.anthropic.com","api.github.com"]'
}
schema_rejects_bad_allow_entry() {
  local host
  for host in '*' '*.slack.com' .slack.com slack.com. slack.com:443 https://slack.com 192.0.2.1 localhost SLACK.com \
    'slack.com,evil.example.com'; do
    rejects "at '/egress/allow/worker/0'" --set-json "egress.allow.worker=[\"$host\"]" || { echo "$host"; return 1; }
  done
}
schema_rejects_empty_allow_list() {
  rejects "at '/egress/allow/worker': minItems" --set-json 'egress.allow.worker=[]' &&
    rejects "missing property 'worker'" --set-json 'egress.allow.worker=null'
}
schema_rejects_bad_proxy_url() {
  local url
  for url in proxy.example.com:3128 http://proxy.example.com https://proxy.example.com:3128 http://proxy.example.com:3128/x; do
    rejects "at '/egress/proxyURL'" --set-string "egress.proxyURL=$url" || { echo "$url"; return 1; }
  done
}

# 정책의 라벨이 실제 파드와 맞는지, 바깥 주소를 여는 정책이 프록시용 하나뿐인지
policies() {
  render "$@" >"$tmp/render.yaml" || return 1
  yq -o=json -I0 '.' "$tmp/render.yaml" >"$tmp/render.json"
  PYTHONUTF8=1 python3 - "$tmp/render.json" <<'PY'
import ipaddress
import json
import sys

with open(sys.argv[1], encoding="utf-8") as f:
    docs = [d for d in map(json.loads, f) if d]
policies = {d["metadata"]["name"]: d["spec"] for d in docs if d["kind"] == "NetworkPolicy"}
# API 서버가 Job 파드에 붙이는 라벨
pods = [{**(d["spec"]["template"]["metadata"].get("labels") or {}), "batch.kubernetes.io/job-name": d["metadata"]["name"]}
        for d in docs if d["kind"] in ("Deployment", "StatefulSet", "DaemonSet", "Job")]
pods += [d["spec"]["jobTemplate"]["spec"]["template"]["metadata"]["labels"] for d in docs if d["kind"] == "CronJob"]
# 운영자나 뒤의 서비스 차트가 만드는 파드
later = ("cnpg.io/cluster", "cnpg.io/poolerName", "clickhouse.com/role", "bot-platform/egress", "bot-platform/metrics")
# 마이그레이션 Job은 서비스를 더해야 렌더링됨. 라벨은 tests/migrate.sh가 대조
later_policies = ("allow-migrate",)
private = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")]
errors = []

deny = policies.pop("default-deny", None)
if deny != {"podSelector": {}, "policyTypes": ["Ingress", "Egress"]}:
    errors.append(f"기본 거부 정책이 없거나 다름: {deny}")

external = policies.pop("egress-proxy-external")
if external["podSelector"]["matchLabels"].get("app.kubernetes.io/component") != "egress-proxy":
    errors.append("바깥으로 나가는 정책이 프록시가 아닌 파드를 고름")
proxies = [p for p in pods if p.get("app.kubernetes.io/component") == "egress-proxy"]
if len(proxies) != 5:
    errors.append(f"프록시 수: {len(proxies)}")

data = any(d["metadata"]["name"] == "opensearch-cluster-master" for d in docs)
for name, spec in policies.items():
    labels = spec["podSelector"].get("matchLabels") or {}
    if data and labels and name not in later_policies and not any(k in labels for k in later) and \
            not any(labels.items() <= p.items() for p in pods):
        errors.append(f"{name}: 맞는 파드가 없음: {labels}")
    for rule in spec.get("egress") or []:
        if not rule.get("to") or not rule.get("ports"):
            errors.append(f"{name}: 대상이나 포트를 정하지 않은 egress")
        for peer in rule.get("to") or []:
            cidr = peer.get("ipBlock", {}).get("cidr")
            if cidr and not any(ipaddress.ip_network(cidr).subnet_of(n) for n in private):
                errors.append(f"{name}: 바깥 주소를 엶: {cidr}")

print("\n".join(errors))
sys.exit(1 if errors else 0)
PY
}

static_tests() {
  local t
  for t in allow_lists_match every_allowed_host_has_reason worker_and_guard_lists_are_disjoint \
    template_rejects_host_shared_by_worker_and_guard schema_rejects_bad_allow_entry schema_rejects_empty_allow_list \
    schema_rejects_bad_proxy_url; do
    run "$t" "$t"
  done
  run policies_local policies -f values-local.yaml
  run policies_company policies "${company[@]}"
  run policies_first_install policies "${company[@]}" --set tags.data=false
}

# --- 접속 확인. at <위치> <명령>은 단계마다 다르게 정의

# shellcheck disable=SC2016  # 컨테이너 안에서 펼침
probe='
tunnel() { { printf "CONNECT %b HTTP/1.1\r\nHost: %b\r\n\r\n" "$2" "${3:-$2}"; sleep 1; printf "GET / HTTP/1.0\r\n\r\n"; sleep 1; } | nc -w 5 "$1" 3128; }
direct() { { printf "GET / HTTP/1.0\r\n\r\n"; sleep 1; } | nc -w 5 "$1" "$2"; echo "rc=$?"; }
'

# opens <위치> <프록시> <호스트> [서버 표시]: 터널이 열리고 그 서버에 닿음
opens() {
  local out
  out=$(at "$1" "tunnel $2 $3:443" 2>&1)
  if ! grep -q '^HTTP/1.1 200' <<<"$out" || ! grep -qx "${4:-$marker}" <<<"$out"; then
    echo "$1 → $2 → $3: 열려야 함"
    echo "$out"
    return 1
  fi
}
# refuses <위치> <프록시> <CONNECT 대상> [Host 헤더]: 프록시가 응답하고 거부함
refuses() {
  local out
  out=$(at "$1" "tunnel $2 '$3' '${4:-}'" 2>&1 | tr -d '\0')
  if ! head -1 <<<"$out" | grep -qE '^HTTP/1.1 (400|404)' || grep -q "$marker" <<<"$out"; then
    echo "$1 → $2 → $3: 거부해야 함"
    echo "$out"
    return 1
  fi
}
reaches() {
  local out
  out=$(at "$1" "direct $2 $3" 2>&1)
  grep -qx "$marker" <<<"$out" || { echo "$1 → $2:$3: 닿아야 함"; echo "$out"; return 1; }
}
# blocked <위치> <주소> <포트>: 연결 자체가 안 됨. 이름 풀이 실패와 섞이지 않게 IP를 줌
blocked() {
  local out
  out=$(at "$1" "direct $2 $3" 2>&1)
  if [ -z "$2" ] || ! grep -qx 'rc=1' <<<"$out" || grep -q "$marker" <<<"$out"; then
    echo "$1 → $2:$3: 막혀야 함"
    echo "$out"
    return 1
  fi
}

# 모든 구성요소 × 모든 호스트. 자기 목록에 있는 것만 열림
only_listed_hosts_open() {
  local group host listed bad=0
  for group in $groups; do
    listed=$(hosts_of "$group")
    for host in $all_hosts "$stranger"; do
      if grep -qxF "$host" <<<"$listed"; then
        opens "$group" "egress-$group" "$host" || bad=1
      else
        refuses "$group" "egress-$group" "$host:443" || bad=1
      fi
    done
  done
  [ "$bad" -eq 0 ]
}

# 도메인 검사를 우회하던 표기(이슈 #10의 근거)와 CONNECT 대상·Host 불일치
disguised_hosts_refused() {
  local ok target decimal bad=0
  ok=$(hosts_of worker | head -1)
  decimal=$(awk -F. '{ printf "%d", $1 * 16777216 + $2 * 65536 + $3 * 256 + $4 }' <<<"$target_ip")
  for target in "$target_ip:443" "$decimal:443" "[::ffff:$target_ip]:443" "[::ffff:$target_ip%25$ok]:443" \
    "$ok:80" "$ok:8443" "$ok" "$ok.:443" "$ok.$stranger:443" "$stranger:443#$ok:443" "$ok@$stranger:443" \
    "$stranger:443/$ok:443" "$stranger\\000.$ok:443" "$stranger\\r\\n.$ok:443" "$stranger:443 $ok:443"; do
    refuses worker egress-worker "$target" || bad=1
  done
  refuses worker egress-worker "$stranger:443" "$ok:443" || bad=1
  [ "$bad" -eq 0 ]
}
plain_http_refused() {
  local out ok
  ok=$(hosts_of worker | head -1)
  out=$(at worker "{ printf 'GET http://$ok:443/ HTTP/1.1\r\nHost: $ok:443\r\n\r\n'; sleep 1; } | nc -w 5 egress-worker 3128" 2>&1)
  if ! head -1 <<<"$out" | grep -q '^HTTP/1.1 404' || grep -q "$marker" <<<"$out"; then
    echo "$out"
    return 1
  fi
}

# wait_until <초> <설명> <명령>...
wait_until() {
  local deadline=$((SECONDS + $1)) what=$2
  shift 2
  until "$@" >"$tmp/wait" 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || { echo "시간 초과: $what"; cat "$tmp/wait"; return 1; }
    sleep 1
  done
}

test_images() { yq '{"images": [.images[] | select(.name == "envoy" or .name == "busybox")]}' versions.yaml; }

# --- compose

compose() { docker compose -p "$project" --env-file env/local.env -f compose/compose.yaml -f "$tmp/override.yaml" "$@"; }

httpd="[sh, -c, 'mkdir /tmp/www && echo $marker >/tmp/www/index.html && exec httpd -f -p 443 -h /tmp/www']"

# override <프록시 옆 서버의 이름들> <상위 프록시 뒤 서버의 이름들>
override() {
  local group
  echo 'services:'
  for group in $groups; do
    echo "  probe-$group: {image: '$busybox', init: true, command: [sleep, infinity], networks: [app, egress-$group]}"
  done
  cat <<YAML
  outside: {image: '$busybox', init: true, command: [sleep, infinity], networks: [egress]}
  target: {image: '$busybox', init: true, command: $httpd, networks: {egress: {aliases: [$1]}}}
YAML
  [ -n "${2:-}" ] || return 0
  cat <<YAML
  target-beyond: {image: '$busybox', init: true, command: ${httpd/$marker/$marker-beyond}, networks: {beyond: {aliases: [$2]}}}
  upstream:
    extends: {file: $PWD/compose/egress.yaml, service: egress-worker}
    environment: {EGRESS_ALLOW: '$2', EGRESS_PROXY_URL: none, EGRESS_NO_PROXY: none}
    networks: !override {beyond: {}, egress: {aliases: [upstream.example.com]}}
networks: {beyond: {internal: true}}
YAML
}

join() { paste -sd, -; }

compose_up() {
  local group list=()
  for group in $groups; do list+=("egress-$group" "probe-$group"); done
  compose up -d --wait "${list[@]}" "$@" || { compose ps -a; compose logs; return 1; }
  target_ip=$(compose exec -T outside sh -c "nslookup $stranger 2>/dev/null | sed -n 's/^Address: //p'")
}

compose_start() {
  local image
  for image in "$envoy" "$busybox"; do
    docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" ||
      local/preload.sh "$tmp/images.yaml" || return 1
  done
  override "$(printf '%s\n' "$all_hosts" "$stranger" | join)" >"$tmp/override.yaml"
  project=egress-test-$$
  compose_up outside target && [ -n "$target_ip" ]
}
compose_target_is_up() { reaches outside "$target_ip" 443; }
# Docker가 브리지 사이를 따로 막아 서버에 안 닿는 것만으로는 바깥 경로가 없다고 할 수 없음
compose_worker_has_no_direct_route() {
  blocked worker "$target_ip" 443 || return 1
  local out
  out=$(at outside 'ip route') || return 1
  grep -q '^default ' <<<"$out" || { echo "대조 실패: $out"; return 1; }
  out=$(at worker 'ip route') || return 1
  ! grep '^default ' <<<"$out"
}
compose_worker_cannot_use_guard_proxy() {
  local ip
  for ip in $(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$(compose ps -q egress-guard)"); do
    blocked worker "$ip" 3128 || return 1
  done
  opens guard egress-guard api.github.com
}
# 브리지에 호스트 주소가 있으면 컨테이너가 그 주소로 호스트의 서비스에 닿음. egress는 주소가 있어야 하는 대조
compose_worker_cannot_reach_host() {
  local net id out
  for net in egress app egress-worker; do
    id=$(docker network inspect -f '{{.Id}}' "${project}_$net") || return 1
    out=$(docker run --rm --network host "$busybox" ip -4 addr show "br-${id:0:12}") || return 1
    case $net in
      egress) grep -q 'inet ' <<<"$out" || { echo "대조 실패: $out"; return 1; } ;;
      *) ! grep -q 'inet ' <<<"$out" || { echo "$net: $out"; return 1; } ;;
    esac
  done
}
# compose_does_not_start <환경 변수> <기대하는 문구>
compose_does_not_start() {
  local out
  out=$(compose run --rm --no-deps -T -e "$1" \
    --entrypoint 'timeout 5 sh /etc/egress-proxy/egress-proxy.sh' egress-worker 2>&1)
  grep -qF "egress-proxy: $2" <<<"$out" || { echo "$1: 시작하지 않아야 함"; echo "$out"; return 1; }
}
compose_bad_settings_do_not_start() {
  local host
  compose_does_not_start EGRESS_ALLOW= 'EGRESS_ALLOW가 비어 있음' || return 1
  for host in '*' '*.slack.com' 192.0.2.1 slack.com:443; do
    compose_does_not_start "EGRESS_ALLOW=$host" "호스트 이름이 아님: $host" || return 1
  done
  compose_does_not_start EGRESS_PROXY_URL=https://proxy.example.com:3128 'EGRESS_PROXY_URL이 http://' &&
    compose_does_not_start EGRESS_PROXY_URL=http://proxy.example.com 'EGRESS_PROXY_URL이 http://'
}

# 상위 프록시를 주면 그 뒤의 서버에, no_proxy에 적은 호스트는 바로 옆의 서버에 닿음
compose_chain() {
  local skip=api.github.com
  compose down -v --timeout 1 || return 1
  override "$skip,$stranger" "$(grep -vxF "$skip" <<<"$all_hosts" | join)" >"$tmp/override.yaml"
  export EGRESS_PROXY_URL=http://upstream.example.com:3128 EGRESS_NO_PROXY=github.com
  compose_up outside target target-beyond upstream || return 1
  opens worker egress-worker api.anthropic.com "$marker-beyond" &&
    opens gateway egress-gateway wss-primary.slack.com "$marker-beyond" &&
    opens guard egress-guard api.github.com &&
    refuses worker egress-worker "$stranger:443"
}

compose_tests() {
  at() {
    local where=probe-$1
    [ "$1" != outside ] || where=outside
    compose exec -T "$where" sh -c "$probe$2"
  }
  test_images >"$tmp/images.yaml"
  run compose_start compose_start
  local t
  for t in target_is_up worker_has_no_direct_route worker_cannot_reach_host worker_cannot_use_guard_proxy; do
    run "compose_$t" "compose_$t"
  done
  for t in only_listed_hosts_open disguised_hosts_refused plain_http_refused; do run "compose_$t" "$t"; done
  run compose_bad_settings_do_not_start compose_bad_settings_do_not_start
  run compose_upstream_proxy_and_no_proxy compose_chain
}

# --- kind

k() { kubectl -n "$ns" "$@"; }

network_manifests() {
  render "$@" --show-only "${network#"$chart/"}/policies.yaml" --show-only "${network#"$chart/"}/proxies.yaml"
}

pod() { # pod <네임스페이스> <이름> <라벨> <명령>
  cat <<YAML
---
apiVersion: v1
kind: Pod
metadata: {namespace: $1, name: $2, labels: {$3}}
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 0
  containers:
    - {name: main, image: '$busybox', command: $4}
YAML
}

# 파드 주소를 사설이 아닌 대역으로 둬서 다른 네임스페이스의 서버가 외부 호스트처럼 보이게 함
kind_start() {
  local group name
  cluster=egress-test-$$
  export KUBECONFIG="$tmp/kubeconfig"
  printf '%s\n' 'kind: Cluster' 'apiVersion: kind.x-k8s.io/v1alpha4' 'networking: {podSubnet: 198.18.0.0/16}' >"$tmp/kind.yaml"
  kind create cluster --name "$cluster" --image "$node_image" --config "$tmp/kind.yaml" --wait 180s || return 1
  test_images >"$tmp/images.yaml"
  local/preload.sh --kind "$cluster" "$tmp/images.yaml" || return 1

  kubectl create namespace "$ns" && kubectl create namespace outside || return 1
  kubectl -n outside create configmap egress-proxy --from-file=egress-proxy.sh="$network/_egress-proxy.sh.tpl" || return 1
  {
    pod outside target '' "$httpd"
    pod outside outside '' '[sleep, infinity]'
    # 정책이 고르는 라벨이 없는 파드. 기본 거부만 적용됨
    pod "$ns" probe-unlabeled '' "$httpd"
    for group in $groups; do pod "$ns" "probe-$group" "bot-platform/egress: $group" '[sleep, infinity]'; done
    cat <<YAML
---
apiVersion: v1
kind: Pod
metadata: {namespace: outside, name: upstream}
spec:
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 0
  containers:
    - name: main
      image: '$envoy'
      command: [sh, /etc/egress-proxy/egress-proxy.sh]
      env:
        - {name: EGRESS_ALLOW, value: '$(join <<<"$all_hosts")'}
        - {name: EGRESS_PROXY_URL, value: none}
        - {name: EGRESS_NO_PROXY, value: none}
      readinessProbe: {tcpSocket: {port: 3128}}
      volumeMounts: [{name: script, mountPath: /etc/egress-proxy}]
  volumes: [{name: script, configMap: {name: egress-proxy}}]
YAML
  } >"$tmp/pods.yaml"
  wait_until 60 "시험용 파드 만들기" kubectl apply -f "$tmp/pods.yaml" || return 1
  for name in outside "$ns"; do
    kubectl -n "$name" wait pod --all --for=condition=Ready --timeout=120s || return 1
  done

  target_ip=$(kubectl -n outside get pod target -o jsonpath='{.status.podIP}')
  # 허용 호스트와 사내 프록시 이름을 시험용 파드로 풀어 줌
  hosts="hosts {
      $target_ip $(tr '\n' ' ' <<<"$all_hosts") $stranger
      $(kubectl -n outside get pod upstream -o jsonpath='{.status.podIP}') proxy.example.com
      fallthrough
    }
    ready" yq '.data.Corefile |= sub("(?m)^ *ready$", "    " + strenv(hosts))' \
    <(kubectl -n kube-system get configmap coredns -o yaml) | kubectl apply -f - &&
    kubectl -n kube-system rollout restart deployment coredns &&
    kubectl -n kube-system rollout status deployment coredns --timeout=120s
}

# 정책을 넣기 전에는 닿아야 뒤의 「막힘」이 정책 때문임
kind_open_without_policy() {
  reaches worker "$target_ip" 443 && reaches unlabeled "$target_ip" 443 &&
    reaches outside "$(k get pod probe-unlabeled -o jsonpath='{.status.podIP}')" 443
}
kind_apply_local() {
  network_manifests -f values-local.yaml >"$tmp/local.yaml" && kubectl apply -f "$tmp/local.yaml" &&
    rollout && wait_until 60 "정책 적용(CNI가 NetworkPolicy를 지원하지 않으면 실패)" blocked worker "$target_ip" 443
}
rollout() {
  local group
  for group in $groups; do
    k rollout status "deployment/egress-$group" --timeout=120s || { k describe pods -l "app.kubernetes.io/name=egress-$group"; return 1; }
  done
}

kind_worker_has_no_direct_route() {
  blocked worker "$target_ip" 443 &&
    blocked worker "$(kubectl get endpointslice kubernetes -o jsonpath='{.endpoints[0].addresses[0]}')" 6443
}
kind_default_deny_covers_unlabeled_pods() {
  blocked unlabeled "$target_ip" 443 &&
    blocked unlabeled "$(k get service egress-worker -o jsonpath='{.spec.clusterIP}')" 3128 &&
    blocked outside "$(k get pod probe-unlabeled -o jsonpath='{.status.podIP}')" 443
}
kind_worker_cannot_use_guard_proxy() {
  local ip
  ip=$(k get service egress-guard -o jsonpath='{.spec.clusterIP}')
  blocked worker "$ip" 3128 && opens guard "$ip" api.github.com
}
# 사내 값: 상위 프록시를 거치고, 허용 밖은 그대로 거부
kind_company_goes_through_upstream() {
  local before after
  before=$(kubectl -n outside logs upstream | grep -c api.anthropic.com)
  network_manifests "${company[@]}" --set egress.replicas=1 >"$tmp/company.yaml" &&
    kubectl apply -f "$tmp/company.yaml" && rollout &&
    wait_until 60 "사내 프록시 경유" opens worker egress-worker api.anthropic.com || return 1
  after=$(kubectl -n outside logs upstream | grep -c api.anthropic.com)
  [ "$after" -gt "$before" ] || { echo "상위 프록시를 거치지 않음"; return 1; }
  refuses worker egress-worker "$stranger:443" && blocked worker "$target_ip" 443
}

kind_tests() {
  at() {
    case $1 in
      outside) kubectl -n outside exec outside -- sh -c "$probe$2" ;;
      *) k exec "probe-$1" -- sh -c "$probe$2" ;;
    esac
  }
  run kind_start kind_start
  local t
  for t in open_without_policy apply_local worker_has_no_direct_route default_deny_covers_unlabeled_pods \
    worker_cannot_use_guard_proxy; do
    run "kind_$t" "kind_$t"
  done
  run kind_only_listed_hosts_open only_listed_hosts_open
  run kind_company_goes_through_upstream kind_company_goes_through_upstream
}

if [ "$mode" = all ] || [ "$mode" = static ]; then static_tests; fi
if [ "$mode" = all ] || [ "$mode" = compose ]; then compose_tests; fi
if [ "$mode" = all ] || [ "$mode" = kind ]; then kind_tests; fi

echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
