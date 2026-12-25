#!/usr/bin/env bash
# Temporal mTLS와 인증서 교체 확인. 결정과 측정값은 docs/design/temporal.md 「mTLS」
# 사용법: tests/temporal-mtls.sh [render|compose|kind]
#   인자 없음  전부
#   render     두 값 파일의 렌더링과 Compose 설정, 경보 규칙. 규칙 검사에만 컨테이너를 씀
#   compose    Compose의 서버 하나에서 접속 거부, 만료 지표, certs.sh로 교체
#   kind       서비스마다 파드 3개인 서버에서 접속 거부, cert-manager로 교체
# 교체는 워크플로가 도는 채로 하고 흐름마다 완료 사이의 가장 긴 공백을 잼
# 만든 컨테이너·볼륨·클러스터는 끝날 때 지움. 이미지를 미리 넣은 곳은 PULL=never
# 테스트 함수는 run이 이름으로 부름. 작은따옴표 안의 $는 컨테이너의 셸이 풂
# shellcheck disable=SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh
# shellcheck source=tests/lib/cnpg-backup.sh
. tests/lib/cnpg-backup.sh

mode=${1:-all}
case $mode in
  all | kind) need docker helm yq python3 go openssl kind kubectl crane ;;
  render) need docker helm yq python3 ;;
  compose) need docker yq go openssl ;;
  *) echo "사용법: tests/temporal-mtls.sh [render|compose|kind]" >&2; exit 2 ;;
esac
chart=charts/bot-platform
if [ "$mode" != compose ]; then
  while read -r archive; do
    [ -f "$chart/charts/$archive" ] || { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
  done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")
fi

ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# 교체하는 동안 한 흐름이 쉬어도 되는 시간. 파드를 다시 띄우지 않으므로 노드 비우기의 60초보다 짧게 잡음
gap_limit_ms=10000
# 공통 CA가 서명한 클라이언트 인증서 전부. frontend에는 들어가고 서비스 사이 포트에서는 거부당해야 함
clients=(bot-worker-tls bot-dispatcher-tls temporal-web-tls temporal-worker-tls temporal-frontend-tls)
# 맥의 컨테이너 VM은 임시 폴더를 공유하지 않을 수 있어 저장소 안에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/temporal-mtls.XXXXXX")
project=temporal-mtls-$$
kind_name=
cleanup() {
  docker rm -f "$project-flow" >/dev/null 2>&1
  [ ! -f "$tmp/test.env" ] || dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  [ -z "$kind_name" ] || kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig" >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# scenario <이름>...: 앞 단계의 상태를 다음 단계가 쓰므로 실패하면 멈춤
scenario() {
  local t before=$failed
  for t in "$@"; do
    run "$t"
    [ "$failed" -eq "$before" ] || return 1
  done
}
image() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
build_flow() {
  CGO_ENABLED=0 GOOS=linux GOARCH=$(docker version -f '{{.Server.Arch}}') go build -trimpath -ldflags='-s -w' \
    -o "$tmp/flow" ./tests/fixtures/temporal/flow
}

# --- 접속. s_client를 부르는 컨테이너는 대상마다 다름

# handshake <주소> <서버 이름> [<인증서 폴더>]: 서버를 실제 CA로 검증하고 받은 인증서를 냄. 폴더가 없으면 인증서 없이 접속
# 서버의 CA는 부르는 쪽이 정한 frontend_ca, internode_ca
# 서버가 먼저 보내는 HTTP/2 프레임의 널 바이트는 뺌
# TLS 1.3은 서버가 악수가 끝난 뒤에 거부를 알려 s_client가 0으로 끝나므로 1.2로 접속함
handshake() {
  local with=() ca=$frontend_ca
  [ "$2" != temporal-internode ] || ca=$internode_ca
  [ $# -lt 3 ] || with=(-cert "$3/tls.crt" -key "$3/tls.key")
  s_client openssl s_client -connect "$1" -servername "$2" -verify_hostname "$2" -verify_return_error \
    -CAfile "$ca" -alpn h2 -tls1_2 ${with[@]+"${with[@]}"} 2>&1 | tr -d '\0'
}
serial() { openssl x509 -noout -serial; }
served_serial() { handshake "$@" >"$tmp/handshake" && serial <"$tmp/handshake"; }

# refuses_strangers <주소> <서버 이름> <맞는 인증서> <거부할 인증서>...
# 맞는 인증서는 받아들이므로 거부가 접속 실패 때문이 아님
refuses_strangers() {
  local out address=$1 server=$2 stranger
  out=$(handshake "$1" "$2" "$3") || { echo "$1: 맞는 인증서를 거부함"; tail -n 20 <<<"$out"; return 1; }
  if out=$(handshake "$1" "$2"); then echo "$1: 인증서 없는 접속을 받아들임"; return 1; fi
  grep -qE 'alert (bad certificate|certificate required|handshake failure)' <<<"$out" ||
    { echo "$1: 다른 이유로 실패"; tail -n 20 <<<"$out"; return 1; }
  shift 3
  for stranger; do
    if out=$(handshake "$address" "$server" "$stranger"); then echo "$address: $stranger 인증서를 받아들임"; return 1; fi
    grep -qE 'alert (unknown ca|bad certificate)' <<<"$out" ||
      { echo "$address: $stranger 다른 이유로 실패"; tail -n 20 <<<"$out"; return 1; }
  done
}
# accepts_clients <주소>: 공통 CA의 클라이언트 인증서는 모두 frontend에 들어감
accepts_clients() {
  local name out
  for name in "${clients[@]}"; do
    out=$(handshake "$1" temporal-frontend "$client_dir/$name") || { echo "$1: $name 인증서를 거부함"; tail -n 20 <<<"$out"; return 1; }
  done
}
# 네임스페이스 삭제는 Temporal의 worker 서비스가 frontend에 접속해 돌리는 시스템 워크플로. cli는 부르는 쪽이 정함
system_workflow_runs() {
  local name=system-check-$RANDOM
  wait_until 60 "$name 생성" cli operator namespace create -n "$name" --retention 1d &&
    wait_until 60 "$name 삭제" cli operator namespace delete -n "$name" --yes
}

# --- 흐름의 기록. 형식은 tests/fixtures/temporal/flow/main.go. 부르는 쪽이 fetch_flow를 정함

# flows_ok_after <시각 ms> <건수>: 흐름 다섯이 모두 그 뒤에 그만큼 진행했는지
flows_ok_after() {
  fetch_flow 2>/dev/null &&
    awk -v t="$1" -v n="$2" '$3 == "ok" && $1 > t {c[$2]++} END {for (s in c) if (c[s] >= n) k++; exit k != 5}' "$tmp/flow.log"
}
last_ms() { fetch_flow 2>/dev/null && tail -n 1 "$tmp/flow.log" | cut -d' ' -f1; }
# measure <이름> <시작 ms> <끝 ms>: 그 사이에 걸친 공백. 한도를 넘거나 실패나 재시도가 있으면 1
measure() {
  fetch_flow || return 1
  awk -v name="$1" -v from="$2" -v to="$3" -v limit="$gap_limit_ms" '
    $3 == "fail" || $3 == "retry" {bad[$3]++; print; next}
    $3 != "ok" {next}
    {if (($2 in last) && $1 > from && last[$2] < to && $1 - last[$2] > gap[$2]) gap[$2] = $1 - last[$2]; last[$2] = $1}
    $1 > from && $1 < to {n[$2]++}
    END {
      for (s in gap) {flows++; if (s == "runs") runs = gap[s]; else if (gap[s] > steady) steady = gap[s]}
      printf "측정 %s: %.0f초 동안 쉬지 않는 워크플로의 가장 긴 공백 %.1f초, 새 워크플로의 완료 사이 가장 긴 공백 %.1f초, 완료 %d건, 실패 %d건, 다시 보낸 시작 요청 %d번\n",
        name, (to - from) / 1000, steady / 1000, runs / 1000, n["runs"], bad["fail"], bad["retry"]
      exit !(flows == 5 && steady <= limit && runs <= limit && !bad["fail"] && !bad["retry"])
    }' "$tmp/flow.log" >"$tmp/measure"
  local rc=$?
  cat "$tmp/measure"
  cat "$tmp/measure" >>"$tmp/measured"
  return "$rc"
}
every_run_finished() {
  fetch_flow && awk '$2 == "runs" {n[$3]++} END {printf "새 워크플로 시작 %d건, 완료 %d건\n", n["start"], n["ok"]
    exit !(n["start"] > 0 && n["start"] == n["ok"] && !n["fail"])}' "$tmp/flow.log" >"$tmp/finished"
  local rc=$?
  cat "$tmp/finished"
  return "$rc"
}

# --- 렌더링

render_checks() {
  PYTHONUTF8=1 python3 - <<'PY'
import functools
import json
import os
import re
import subprocess
import sys

CHART = "charts/bot-platform"
HELM = {
    "company": ["-f", "values-company.yaml", "-f", "tests/fixtures/values/company-site.yaml"],
    "local": ["-f", "values-local.yaml"],
}
COMPOSE = {
    "company": ["--env-file", "env/company.env", "--env-file", "tests/fixtures/compose/company-site.env"],
    "local": ["--env-file", "env/local.env"],
}
CLIENTS = {"temporal-web-tls": "temporal-web", "temporal-worker-tls": "temporal-worker",
           "bot-dispatcher-tls": "bot-dispatcher", "bot-worker-tls": "bot-worker"}
SERVERS = {"temporal-internode-tls": "temporal-internode", "temporal-frontend-tls": "temporal-frontend"}


def check(ok, message):
    if not ok:
        raise AssertionError(message)


def command(args, stdin=None):
    env = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"]}
    out = subprocess.run(args, capture_output=True, text=True, input=stdin, env=env)
    return out.returncode, out.stdout, out.stderr


def yaml_docs(text):
    code, out, err = command(["yq", "-o=json", "-I0", "."], text)
    check(code == 0, err)
    return [d for d in map(json.loads, out.splitlines()) if d is not None]


@functools.lru_cache(maxsize=None)
def helm(target, *args):
    code, out, err = command(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *HELM[target], *args])
    check(code == 0, err)
    return {(d["kind"], d["metadata"]["name"]): d for d in yaml_docs(out)}


@functools.lru_cache(maxsize=None)
def compose(target):
    code, out, err = command(["docker", "compose", *COMPOSE[target], "-f", "compose/compose.yaml", "config", "--format", "json"])
    check(code == 0, err)
    return json.loads(out)


def rejects(path, *args):
    code, _, err = command(["helm", "template", "bot-platform", CHART, *args])
    check(code != 0, f"렌더링이 성공함: {args}")
    # 동적 설정의 키는 이름에 점이 있음
    pointer = path.replace(".", "/").replace("system/enable", "system.enable")
    check(f"at '/{pointer}'" in err, f"stderr에 없음: {path}\n{err}")


def server_config(text):
    # 서버가 시작할 때 푸는 자리표시자
    docs = yaml_docs("\n".join(line.split("{{")[0] + "x" if "{{" in line else line for line in text.splitlines()))
    check(len(docs) == 1, "Temporal 설정이 문서 하나가 아님")
    return docs[0]


# 대상마다 (이름, 서버 설정, 실행 중에 바뀌는 설정)
def configs():
    for target in HELM:
        docs = helm(target)
        yield (f"Helm {target}", docs["ConfigMap", "bot-platform-temporal-config"]["data"]["config_template.yaml"],
               docs["ConfigMap", "bot-platform-temporal-dynamic-config"]["data"]["dynamic_config.yaml"])
        files = compose(target)["configs"]
        yield (f"Compose {target}", files["temporal-config"]["content"], files["temporal-dynamic-config"]["content"])


def both_sides_verify_certificates():
    for where, text, _ in configs():
        tls = server_config(text)["global"]["tls"]
        for name in ("internode", "frontend"):
            folder = f"/etc/temporal/tls/{name}"
            want = {
                "server": {"certFile": f"{folder}/tls.crt", "keyFile": f"{folder}/tls.key", "requireClientAuth": True,
                           "clientCaFiles": [f"{folder}/ca.crt"]},
                "client": {"serverName": f"temporal-{name}", "rootCaFiles": [f"{folder}/ca.crt"]},
            }
            check(tls[name] == want, f"{where} {name}: {tls[name]}")
        folder = "/etc/temporal/tls/worker"
        want = {"certFile": f"{folder}/tls.crt", "keyFile": f"{folder}/tls.key",
                "client": {"serverName": "temporal-frontend", "rootCaFiles": [f"{folder}/ca.crt"]}}
        check(tls["systemWorker"] == want, f"{where} systemWorker: {tls['systemWorker']}")


# 공통 CA로 서명하면 봇의 인증서로 history와 matching에 접속할 수 있음
def internode_has_its_own_ca():
    ca, leaf = "temporal-internode-ca", "temporal-internode-tls"
    for target in HELM:
        docs = helm(target)
        signed = {n for (kind, n), d in docs.items() if kind == "Certificate" and d["spec"]["issuerRef"]["name"] == ca}
        check(signed == {leaf}, f"{target}: {ca}가 서명하는 인증서 {signed}")
        check(docs["Certificate", leaf]["spec"]["issuerRef"]["kind"] == "Issuer", f"{target}: 발급자 종류")
        check(docs["Issuer", ca]["spec"] == {"ca": {"secretName": ca}}, f"{target}: {docs['Issuer', ca]['spec']}")
        root = docs["Certificate", ca]["spec"]
        check(root["isCA"] and root["secretName"] == ca and root["privateKey"]["rotationPolicy"] == "Never", f"{target}: {root}")
        check(docs["Issuer", root["issuerRef"]["name"]]["spec"] == {"selfSigned": {}}, f"{target}: 상위 발급자")
    certs = "tls.certificates"
    rejects(f"{certs}.{leaf}", "--set", f"{certs}.{leaf}.ca=null")
    rejects(f"{certs}.{leaf}.ca", "--set", f"{certs}.{leaf}.ca=other-ca")
    rejects(f"{certs}.bot-worker-tls", "--set", f"{certs}.bot-worker-tls.ca={ca}")
    rejects("temporal.server.tls.internode.secretName", "--set", "temporal.server.tls.internode.secretName=temporal-frontend-tls")


# 멤버십 포트만 따로 켜야 하고 기본값은 평문
def membership_uses_tls():
    for where, _, text in configs():
        got = yaml_docs(text)[0].get("system.enableRingpopTLS")
        check(got == [{"value": True}], f"{where}: {got}")
    path = "temporal.server.dynamicConfig"
    for value in ("null", '[{"value":false}]'):
        rejects(f"{path}.system.enableRingpopTLS", "--set-json", f'{path}={{"system.enableRingpopTLS":{value}}}')


# 간격이 없으면 서버는 시작할 때 읽은 인증서를 만료될 때까지 씀
def changed_files_are_read_again():
    seen = set()
    for where, text, _ in configs():
        tls = server_config(text)["global"]["tls"]
        check(re.fullmatch(r"[1-9]\d*[sm]", tls["refreshInterval"]), f"{where}: {tls['refreshInterval']}")
        check(tls["expirationChecks"]["warningWindow"] == "336h", f"{where}: 만료 경보의 창 {tls['expirationChecks']}")
        seen.add(json.dumps([tls["refreshInterval"], tls["expirationChecks"]], sort_keys=True))
    check(len(seen) == 1, f"대상마다 다름: {seen}")
    # subPath로 붙인 Secret은 kubelet이 갱신하지 않음
    for target in HELM:
        for service in ("frontend", "history", "matching", "worker"):
            pod = helm(target)["Deployment", f"bot-platform-temporal-{service}"]["spec"]["template"]["spec"]
            secrets = {v["name"]: v["secret"] for v in pod["volumes"] if "secret" in v}
            for name in ("internode", "frontend", "worker"):
                mounts = [m for c in pod["containers"] for m in c["volumeMounts"] if m["mountPath"] == f"/etc/temporal/tls/{name}"]
                check(len(mounts) == 1 and "subPath" not in mounts[0] and
                      secrets[mounts[0]["name"]] == {"secretName": f"temporal-{name}-tls"}, f"{target} {service} {name}: {mounts}")
    path = "temporal.server.config.tls"
    for value in ("0", "0s", "60m", "1h"):
        rejects(f"{path}.refreshInterval", "--set-string", f"{path}.refreshInterval={value}")
        rejects(f"{path}.expirationChecks.checkInterval", "--set-string", f"{path}.expirationChecks.checkInterval={value}")
    for key in ("refreshInterval", "expirationChecks", "systemWorker"):
        rejects(f"{path}.{key}", "--set", f"{path}.{key}=null")
    rejects(f"{path}.expirationChecks.warningWindow", "--set-string", f"{path}.expirationChecks.warningWindow=24h")


# 이름은 ClaimMapper가 역할을 정할 주체(ADR-0005). 클라이언트 인증서로는 서버 노릇을 할 수 없음
def every_client_has_its_own_certificate():
    for target in HELM:
        certs = {n: d["spec"] for (kind, n), d in helm(target).items() if kind == "Certificate"}
        for names, usages in ((CLIENTS, ["client auth"]), (SERVERS, ["server auth", "client auth"])):
            for name, host in names.items():
                got = certs[name]
                check(got["commonName"] == host and got["dnsNames"][0] == host and got["usages"] == usages, f"{target} {name}: {got}")


# 같은 이름의 수집 작업이 둘이면 Prometheus가 설정을 읽지 못함. 지표를 거르는 목록에서 빠지면 만료 경보가 울리지 않음
def keeps_expiry_metrics(where, config):
    names = [j["job_name"] for j in config["scrape_configs"]]
    check(len(names) == len(set(names)), f"{where}: 이름이 겹치는 수집 작업 {names}")
    job = next(j for j in config["scrape_configs"] if j["job_name"] == "temporal")
    for rule in job.get("metric_relabel_configs", []):
        check(rule["action"] == "keep" and rule["source_labels"] == ["__name__"], f"{where}: 모르는 규칙 {rule}")
        for name in ("certificates_expiring", "certificates_expired"):
            check(re.fullmatch(rule["regex"], name), f"{where}: 저장하지 않는 지표 {name}")


def prometheus_reads_expiry():
    with open("compose/monitor/prometheus.yaml", encoding="utf-8") as f:
        keeps_expiry_metrics("compose", yaml_docs(f.read())[0])
    for target in HELM:
        docs = helm(target)
        config = yaml_docs(docs["ConfigMap", "prometheus"]["data"]["prometheus.yaml"])[0]
        check({"temporal", "cert-manager"} <= {j["job_name"] for j in config["scrape_configs"]}, f"{target}: 수집 대상 없음")
        keeps_expiry_metrics(target, config)
        volumes = docs["StatefulSet", "prometheus"]["spec"]["template"]["spec"]["volumes"]
        sources = [s["configMap"]["name"] for v in volumes if v["name"] == "rules" for s in v["projected"]["sources"]]
        for name in ("bot-platform-tls-alerts", "bot-platform-temporal-tls-alerts"):
            check(name in sources and ("ConfigMap", name) in docs, f"{target}: Prometheus가 {name}을 읽지 않음")
        with open("alerts/temporal-tls.yaml", encoding="utf-8") as f:
            check(docs["ConfigMap", "bot-platform-temporal-tls-alerts"]["data"]["temporal-tls.yaml"].strip() == f.read().strip(),
                  f"{target}: 규칙이 alerts/temporal-tls.yaml과 다름")
        services = compose(target)["services"]
        check(set(services["temporal"]["networks"]) & set(services["prometheus"]["networks"]), f"{target}: Compose에서 닿지 않음")
        check("temporal-tls-alerts" in [c["source"] for c in services["prometheus"]["configs"]], f"{target}: Compose가 규칙을 읽지 않음")
    # Temporal이 없는 대기 데이터센터에서 지표 없음 경보가 울리지 않게 함
    code, out, err = command(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *HELM["local"],
                              "--show-only", "templates/temporal-tls/alerts.yaml", "--set", "workloads.enabled=false",
                              "--set", "postgres.replica.peer=dc-b"])
    check(code != 0 and "could not find template" in err or not yaml_docs(out), f"대기에도 규칙이 있음: {out}{err}")


TESTS = [
    both_sides_verify_certificates, internode_has_its_own_ca, membership_uses_tls, changed_files_are_read_again,
    every_client_has_its_own_certificate, prometheus_reads_expiry,
]
failed = 0
for test in TESTS:
    try:
        test()
        print(f"ok {test.__name__}", flush=True)
    except Exception as e:
        failed += 1
        print(f"FAIL {test.__name__}")
        print("\n".join("    " + line for line in f"{type(e).__name__}: {e}".splitlines()), flush=True)
print(f"{len(TESTS)}개 실행, {failed}개 실패")
sys.exit(1 if failed else 0)
PY
}
alert_rules_pass_their_tests() {
  docker run --rm --network none -v "$PWD/alerts:/alerts:ro" --entrypoint promtool "$(image prometheus)" \
    check rules --lint=all --lint-fatal /alerts/temporal-tls.yaml &&
    docker run --rm --network none -v "$PWD/alerts:/alerts:ro" --entrypoint promtool "$(image prometheus)" \
      test rules /alerts/tests/temporal-tls_test.yaml
}

# --- Compose

dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$project" \
    --env-file env/local.env --env-file "$tmp/test.env" -f compose/compose.yaml -f "$tmp/fast.yaml" "$@"
}
compose_s_client() {
  docker run --rm -i --network "${project}_app" -v "$tmp/client:/client:ro" --entrypoint "" "$(image postgresql)" "$@" </dev/null
}
# publish <비밀값 폴더> <폴더>: 클라이언트 컨테이너는 다른 사용자로 돌아 사본을 읽음
publish() {
  local name
  for name in temporal-internode-tls "${clients[@]}"; do
    mkdir -p "$2/$name" && cp "$1/$name"/{tls.crt,tls.key,ca.crt} "$2/$name/" || return 1
  done
  chmod -R a+rX "$2"
}
# 만료가 13일 남은 인증서로 시작함. certs.sh issue가 30일 미만을 모두 다시 발급하므로 날마다 도는 교체와 같음
compose_starts() {
  printf '%s\n' "BOT_SECRETS_DIR=$tmp/secrets" PG_INIT=allow >"$tmp/test.env"
  # 간격만 줄이고 나머지 설정은 그대로
  yq '{"configs": {"temporal-config": {"content": (.configs.temporal-config.content |
    sub("refreshInterval: 5m", "refreshInterval: 3s") | sub("checkInterval: 10m", "checkInterval: 3s"))}}}' compose/data.yaml >"$tmp/fast.yaml"
  [ "$(grep -cE '(refresh|check)Interval: 3s' "$tmp/fast.yaml")" = 2 ] || { echo "간격을 바꾸지 못함"; return 1; }
  (export CERT_DAYS=13 && make_secrets "$tmp") && compose/tls/certs.sh issue "$tmp/other-ca" >/dev/null && build_flow || return 1
  publish "$tmp/secrets" "$tmp/client" && publish "$tmp/other-ca" "$tmp/client/other" && cp "$tmp/flow" "$tmp/client/" || return 1
  dc up -d --wait --wait-timeout 300 --quiet-pull --pull "${PULL:-missing}" temporal-ui prometheus >"$tmp/up" 2>&1 ||
    { cat "$tmp/up"; dc logs --tail 40 temporal temporal-schema temporal-namespaces prometheus; return 1; }
}
# 7233 frontend, 7243 frontend의 HTTP API, 7234 history, 7235 matching, 6933~6939 멤버십
compose_refuses_strangers() {
  local port
  for port in 7233 7243; do
    refuses_strangers "temporal:$port" temporal-frontend /client/bot-worker-tls /client/other/bot-worker-tls \
      /client/temporal-internode-tls && accepts_clients "temporal:$port" || return 1
  done
  for port in 7234 7235 6933 6934 6935 6939; do
    refuses_strangers "temporal:$port" temporal-internode /client/temporal-internode-tls /client/other/temporal-internode-tls \
      "${clients[@]/#//client/}" || return 1
  done
}
compose_cli() {
  docker run --rm --network "${project}_app" -v "$tmp/client:/client:ro" --entrypoint temporal "$(image admin-tools)" "$@" \
    --address bot-platform-temporal-frontend:7233 --tls-server-name temporal-frontend --tls-ca-path /client/temporal-frontend-tls/ca.crt \
    --tls-cert-path /client/temporal-frontend-tls/tls.crt --tls-key-path /client/temporal-frontend-tls/tls.key
}
compose_system_workflow_runs() { system_workflow_runs; }
compose_system_workflow_runs_after_rotation() { system_workflow_runs; }
compose_query() { dc exec -T prometheus promtool query instant http://127.0.0.1:9090 "$1" 2>&1; }
compose_has() { [ -n "$(compose_query "$1")" ]; }
compose_expiring_certificates_are_counted() {
  wait_until 90 "13일 남은 인증서 셋" compose_has 'max by (instance) (certificates_expiring{instance="temporal"}) == 3' ||
    { compose_query 'certificates_expiring'; compose_query up; return 1; }
  compose_has 'ALERTS{alertname="TemporalCertificateExpiresWithin14Days",alertstate="pending"}' ||
    wait_until 60 "경보 대기" compose_has 'ALERTS{alertname="TemporalCertificateExpiresWithin14Days",alertstate="pending"}'
}
compose_fetch_flow() { docker logs "$project-flow" >"$tmp/flow.log" 2>"$tmp/flow.err"; }
compose_flows_start() {
  docker run -d --name "$project-flow" --network "${project}_app" -v "$tmp/client:/client:ro" --entrypoint /client/flow \
    "$(image admin-tools)" -address bot-platform-temporal-frontend:7233 -server-name temporal-frontend -tls /client/bot-worker-tls \
    -starter-tls /client/bot-dispatcher-tls -namespace bot-runtime >/dev/null || return 1
  wait_until 120 "흐름마다 20건" flows_ok_after 0 20 || { cat "$tmp/flow.err"; return 1; }
}
compose_serves() {
  [ "$(served_serial temporal:7233 temporal-frontend /client/bot-worker-tls)" = "$1" ] &&
    [ "$(served_serial temporal:7234 temporal-internode /client/temporal-internode-tls)" = "$2" ]
}
# 리눅스에서는 secrets-owner가 소유자를 바꿔 두어 운영처럼 root로 발급함
issue_again() {
  if [ -w "$tmp/secrets/temporal-frontend-tls/tls.key" ]; then
    compose/tls/certs.sh issue "$tmp/secrets"
  else
    sudo -n env "PATH=$PATH" compose/tls/certs.sh issue "$tmp/secrets"
  fi
}
compose_certificates_change_without_restart() {
  local before start frontend internode old_frontend old_internode
  old_frontend=$(serial <"$tmp/client/temporal-frontend-tls/tls.crt") && old_internode=$(serial <"$tmp/client/temporal-internode-tls/tls.crt") &&
    compose_serves "$old_frontend" "$old_internode" || return 1
  before=$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' "$(dc ps -q temporal)")
  start=$(last_ms)
  issue_again >"$tmp/issued" || { cat "$tmp/issued"; return 1; }
  # 새 클라이언트 인증서도 받아들이는지 함께 봄
  docker run --rm --network none --user 0:0 -v "$tmp/secrets:/from:ro" -v "$tmp/client:/to" "$(image busybox)" sh -euc '
    for name; do
      cp "/from/$name/tls.crt" "/from/$name/tls.key" "/from/$name/ca.crt" "/to/$name/"
    done
    chmod -R a+rX /to' sh temporal-internode-tls "${clients[@]}" || return 1
  frontend=$(serial <"$tmp/client/temporal-frontend-tls/tls.crt") && internode=$(serial <"$tmp/client/temporal-internode-tls/tls.crt") || return 1
  if [ "$frontend" = "$old_frontend" ] || [ "$internode" = "$old_internode" ]; then echo "새로 발급되지 않음"; return 1; fi
  wait_until 60 "새 인증서" compose_serves "$frontend" "$internode" || return 1
  wait_until 60 "교체 뒤의 진행" flows_ok_after "$(last_ms)" 20 && measure "Compose 교체" "$start" "$(last_ms)" || return 1
  [ "$(docker inspect -f '{{.Id}} {{.State.StartedAt}} {{.RestartCount}}' "$(dc ps -q temporal)")" = "$before" ] ||
    { echo "서버가 다시 시작됨"; return 1; }
}
compose_expiry_count_clears() { wait_until 60 "만료 임박 0개" compose_has 'max(certificates_expiring{instance="temporal"}) == 0'; }
# 파일을 하나씩 바꾸는 사이에 읽어도 쓰던 인증서를 그대로 씀
compose_mismatched_files_are_not_loaded() {
  local serving
  serving=$(served_serial temporal:7233 temporal-frontend /client/bot-worker-tls) || return 1
  docker run --rm --network none --user 0:0 -v "$tmp/secrets:/to" "$(image busybox)" sh -euc \
    'cat /to/temporal-internode-tls/tls.crt >/to/temporal-frontend-tls/tls.crt' || return 1
  wait_until 30 "읽기 실패 기록" mismatch_is_logged &&
    [ "$(served_serial temporal:7233 temporal-frontend /client/bot-worker-tls)" = "$serving" ] && flows_ok_after "$(($(last_ms) - 5000))" 3
}
mismatch_is_logged() { dc logs --no-log-prefix temporal 2>/dev/null | grep 'failed to load certificates' | grep -q 'private key does not match public key'; }
compose_every_run_finished() {
  docker stop -t 60 "$project-flow" >/dev/null && [ "$(docker inspect -f '{{.State.ExitCode}}' "$project-flow")" = 0 ] && every_run_finished
}
compose_tests() {
  # refuses_strangers와 measure가 부르는 이름
  s_client() { compose_s_client "$@"; }
  fetch_flow() { compose_fetch_flow; }
  cli() { compose_cli "$@"; }
  client_dir=/client
  frontend_ca=/client/temporal-frontend-tls/ca.crt internode_ca=/client/temporal-internode-tls/ca.crt
  scenario compose_starts compose_refuses_strangers compose_system_workflow_runs compose_expiring_certificates_are_counted \
    compose_flows_start compose_certificates_change_without_restart compose_system_workflow_runs_after_rotation compose_expiry_count_clears compose_mismatched_files_are_not_loaded \
    compose_every_run_finished || { echo "--- 진단"; dc ps -a; dc logs --tail 30 temporal; }
  docker rm -f "$project-flow" >/dev/null 2>&1
  dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  rm -f "$tmp/test.env"
}

# --- kind

server_certificates=(temporal-internode-tls temporal-frontend-tls temporal-worker-tls)
services=(frontend history matching worker)
kind_s_client() { k exec client -c openssl -- "$@" </dev/null; }
kind_cli() { k exec client -c temporal -- temporal "$@"; }

# CNPG 대신 인증서와 접속 이름이 같은 Postgres 하나. DB의 구성은 tests/temporal.sh가 확인함
apply_postgres() {
  k apply -f - <<YAML
apiVersion: v1
kind: Service
metadata: {name: temporal-pg-rw}
spec: {selector: {cnpg.io/cluster: temporal-pg}, ports: [{port: 5432}]}
---
apiVersion: v1
kind: Pod
metadata: {name: temporal-pg, labels: {cnpg.io/cluster: temporal-pg}}
spec:
  securityContext: {runAsUser: 26, runAsGroup: 26, fsGroup: 26}
  containers:
    - name: postgres
      image: $(image postgresql)
      env: [{name: PASSWORD, valueFrom: {secretKeyRef: {name: temporal-pg-app, key: password}}}]
      command:
        - bash
        - -euc
        - |
          export PATH="\$(pg_config --bindir):\$PATH" PGDATA=/data/pg
          initdb -A trust -U postgres >/dev/null
          pg_ctl -w -o '-c listen_addresses= -k /tmp' start >/dev/null
          psql -X -h /tmp -U postgres -v ON_ERROR_STOP=1 -v password="\$PASSWORD" <<'SQL'
          CREATE ROLE temporal LOGIN PASSWORD :'password';
          CREATE DATABASE temporal OWNER temporal;
          CREATE DATABASE temporal_visibility OWNER temporal;
          SQL
          pg_ctl -w stop >/dev/null
          echo 'hostssl all all all scram-sha-256' >"\$PGDATA/pg_hba.conf"
          exec postgres -c listen_addresses='*' -c unix_socket_directories=/tmp -c max_connections=300 \
            -c ssl=on -c ssl_cert_file=/tls/tls.crt -c ssl_key_file=/tls/tls.key
      readinessProbe: {exec: {command: [pg_isready, -h, 127.0.0.1]}, periodSeconds: 2}
      volumeMounts: [{name: data, mountPath: /data}, {name: tls, mountPath: /tls}]
  volumes:
    - {name: data, emptyDir: {}}
    - {name: tls, secret: {secretName: temporal-pg-server-tls, defaultMode: 0440}}
YAML
}

# 차트의 정책 전부에, 차트에 없는 client가 Temporal의 모든 포트로 가는 길을 더함
apply_policies() {
  k apply -f "$tmp/policies.yaml" >/dev/null && k apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: test-client}
spec:
  podSelector: {matchLabels: {app: client}}
  policyTypes: [Egress]
  egress: [{to: [{podSelector: {matchLabels: {app.kubernetes.io/name: temporal}}}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: test-to-temporal}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: temporal}}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {app: client}}}]}]
YAML
}

# 두 컨테이너가 같은 Secret을 붙여 kubelet이 갱신한 파일을 봄
start_client() {
  local name mounts='' volumes=''
  for name in temporal-internode-tls "${clients[@]}" other-ca-tls; do
    mounts="$mounts{name: $name, mountPath: /tls/$name},"
    volumes="$volumes{name: $name, secret: {secretName: $name}},"
  done
  compose/tls/certs.sh issue "$tmp/other-ca" >/dev/null &&
    k create secret generic other-ca-tls --from-file="$tmp/other-ca/temporal-internode-tls" >/dev/null || return 1
  cat >"$tmp/client.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata: {name: client, labels: {app: client}}
spec:
  terminationGracePeriodSeconds: 0
  containers:
    - {name: openssl, image: "$(image postgresql)", command: [sleep, infinity], volumeMounts: [${mounts%,}]}
    - name: temporal
      image: $(image admin-tools)
      command: [sleep, infinity]
      env:
        - {name: TEMPORAL_ADDRESS, value: "bot-platform-temporal-frontend:7233"}
        - {name: TEMPORAL_TLS_SERVER_NAME, value: temporal-frontend}
        - {name: TEMPORAL_TLS_SERVER_CA_CERT_PATH, value: /tls/temporal-frontend-tls/ca.crt}
        - {name: TEMPORAL_TLS_CLIENT_CERT_PATH, value: /tls/temporal-frontend-tls/tls.crt}
        - {name: TEMPORAL_TLS_CLIENT_KEY_PATH, value: /tls/temporal-frontend-tls/tls.key}
      volumeMounts: [${mounts%,}]
  volumes: [${volumes%,}]
YAML
  k apply -f "$tmp/client.yaml" && k wait --for=condition=Ready pod/client --timeout=60s &&
    k exec -i client -c temporal -- sh -c 'cat >/tmp/flow && chmod +x /tmp/flow' <"$tmp/flow"
}

# 레플리카와 mTLS 설정은 사내 값 그대로. 자원과 다시 읽는 간격만 줄임
kind_starts() {
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=temporal-mtls-$$
  build_flow && kind create cluster --name "$kind_name" --image "$node_image" --wait 180s &&
    preload_images postgresql server admin-tools prometheus && install_cert_manager && kubectl create namespace "$ns" &&
    apply_secrets && k create secret generic temporal-pg-app --from-literal=password="$(openssl rand -hex 16)" >/dev/null || return 1
  local service small=()
  for service in "${services[@]}"; do
    small+=(--set "temporal.server.$service.resources.requests.cpu=50m,temporal.server.$service.resources.requests.memory=128Mi")
    small+=(--set "temporal.server.$service.resources.limits.memory=512Mi")
  done
  helm template bot-platform "$chart" -n "$ns" -f values-company.yaml -f tests/fixtures/values/company-site.yaml \
    --set tls.clusterIssuer=local-ca,temporal.server.config.tls.refreshInterval=3s \
    --set temporal.server.config.tls.expirationChecks.checkInterval=3s "${small[@]}" >"$tmp/company.yaml" || return 1
  yq 'select((.kind == "Certificate" and .spec.issuerRef.kind == "ClusterIssuer" and (.metadata.name | test("^(temporal|bot)-.*-tls$"))) or
    ((.kind == "Certificate" or .kind == "Issuer") and (.metadata.name | test("^temporal-internode-"))))' "$tmp/company.yaml" >"$tmp/pki.yaml"
  yq 'select(.kind == "NetworkPolicy")' "$tmp/company.yaml" >"$tmp/policies.yaml"
  yq 'select(.metadata.labels."app.kubernetes.io/name" == "temporal" and .metadata.labels."app.kubernetes.io/component" != "web")' \
    "$tmp/company.yaml" >"$tmp/temporal.yaml"
  yq 'select(.metadata.name == "prometheus" or .metadata.name == "bot-platform-prometheus" or
    (.kind == "ConfigMap" and (.metadata.name | test("-alerts$"))))' "$tmp/company.yaml" >"$tmp/prometheus-all.yaml"
  apply_certificates "$tmp/pki.yaml" && apply_policies && apply_postgres &&
    k wait --for=condition=Ready pod/temporal-pg --timeout=180s || return 1
  k apply -f "$tmp/temporal.yaml" -f "$tmp/prometheus-all.yaml" >/dev/null &&
    k wait job --all --for=condition=Complete --timeout=600s || return 1
  for service in "${services[@]}"; do
    k rollout status "deployment/bot-platform-temporal-$service" --timeout=300s || return 1
  done
  k rollout status statefulset/prometheus --timeout=180s && start_client
}
# pods_of <서비스>: 파드마다 주소 한 줄
pods_of() {
  k get pods -l "app.kubernetes.io/name=temporal,app.kubernetes.io/component=$1" --field-selector=status.phase=Running \
    -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}'
}
kind_refuses_strangers() {
  local ip target port
  ip=$(pods_of frontend | head -n 1)
  for port in 7233 7243; do
    refuses_strangers "$ip:$port" temporal-frontend /tls/bot-worker-tls /tls/other-ca-tls /tls/temporal-internode-tls &&
      accepts_clients "$ip:$port" || return 1
  done
  for target in frontend:6933 history:7234 history:6934 matching:7235 matching:6935 worker:6939; do
    ip=$(pods_of "${target%:*}" | head -n 1)
    refuses_strangers "$ip:${target#*:}" temporal-internode /tls/temporal-internode-tls /tls/other-ca-tls "${clients[@]/#//tls/}" ||
      { echo "$target"; return 1; }
  done
}
kind_system_workflow_runs() { system_workflow_runs; }
kind_system_workflow_runs_after_rotation() { system_workflow_runs; }
kind_query() { k exec prometheus-0 -c prometheus -- promtool query instant http://127.0.0.1:9090 "$1" 2>&1; }
kind_has() { [ -n "$(kind_query "$1")" ]; }
# 차트의 NetworkPolicy와 권한 아래에서 두 지표를 모음
kind_prometheus_reads_expiry() {
  wait_until 120 "Temporal 파드 12개의 만료 지표" kind_has 'count(max by (instance) (certificates_expiring{job="temporal"}) == 0) == 12' ||
    { kind_query up; return 1; }
  wait_until 60 "cert-manager의 만료 시각" kind_has \
    "min(certmanager_certificate_expiration_timestamp_seconds{namespace=\"$ns\",name=~\"temporal-.*|bot-.*\"}) - time() > 80 * 86400" ||
    { kind_query up; return 1; }
  local rules name
  rules=$(k exec prometheus-0 -c prometheus -- wget -q -O - http://127.0.0.1:9090/api/v1/rules) || return 1
  for name in CertificateExpiresWithin14Days TemporalCertificateExpiresWithin14Days; do
    grep -qF "\"name\":\"$name\"" <<<"$rules" || { echo "Prometheus가 읽지 않은 규칙: $name"; return 1; }
  done
}
kind_fetch_flow() { k exec client -c temporal -- cat /tmp/flow.log >"$tmp/flow.log"; }
kind_flows_start() {
  k exec client -c temporal -- sh -c '{ /tmp/flow -address "$TEMPORAL_ADDRESS" -server-name "$TEMPORAL_TLS_SERVER_NAME" \
    -tls /tls/bot-worker-tls -starter-tls /tls/bot-dispatcher-tls -namespace bot-runtime >/tmp/flow.log 2>/tmp/flow.err; echo $? >/tmp/flow.rc; } >/dev/null 2>&1 &'
  wait_until 120 "흐름마다 20건" flows_ok_after 0 20 || { k exec client -c temporal -- tail -n 20 /tmp/flow.err; return 1; }
}
secret_serial() { k get secret "$1" -o 'jsonpath={.data.tls\.crt}' | openssl base64 -d -A | serial; }
# renew <이름>: cmctl renew와 같이 발급을 요청하고 새 인증서를 기다림
renew() {
  local before
  before=$(secret_serial "$1") || return 1
  k get certificate "$1" -o json | now=$(date -u +%Y-%m-%dT%H:%M:%SZ) yq -p=json -o=json '.status.conditions += [{"type": "Issuing",
    "status": "True", "reason": "ManuallyTriggered", "message": "test", "lastTransitionTime": strenv(now)}]' |
    k replace --subresource=status -f - >/dev/null || return 1
  wait_until 60 "$1 재발급" serial_changed "$1" "$before"
}
serial_changed() { [ "$(secret_serial "$1")" != "$2" ]; }
# 모든 파드가 Secret의 새 인증서를 내는지
every_pod_serves_new() {
  local frontend internode ip
  frontend=$(secret_serial temporal-frontend-tls) && internode=$(secret_serial temporal-internode-tls) || return 1
  for ip in $(pods_of frontend); do
    [ "$(served_serial "$ip:7233" temporal-frontend /tls/bot-worker-tls)" = "$frontend" ] || return 1
  done
  for ip in $(pods_of history); do
    [ "$(served_serial "$ip:7234" temporal-internode /tls/temporal-internode-tls)" = "$internode" ] || return 1
  done
  for ip in $(pods_of matching); do
    [ "$(served_serial "$ip:7235" temporal-internode /tls/temporal-internode-tls)" = "$internode" ] || return 1
  done
}
server_pods() {
  k get pods -l 'app.kubernetes.io/name=temporal,app.kubernetes.io/component in (frontend,history,matching,worker)' \
    -o jsonpath='{range .items[*]}{.metadata.uid} {.status.containerStatuses[*].restartCount}{"\n"}{end}' | sort
}
# kubelet이 파일을 바꾸는 데 1분 남짓 걸려 파드마다 새 인증서를 읽는 때가 다름
rotate() {
  local name before start
  before=$(server_pods)
  [ "$(wc -l <<<"$before")" -eq 12 ] || { echo "서버 파드가 12개가 아님"; return 1; }
  start=$(last_ms)
  for name in "${server_certificates[@]}" bot-worker-tls; do renew "$name" || return 1; done
  wait_until 240 "모든 파드의 새 인증서" every_pod_serves_new || return 1
  # 새로 접속하는 클라이언트는 갱신된 자기 인증서로 들어옴
  kind_cli operator cluster health &&
    wait_until 60 "교체 뒤의 진행" flows_ok_after "$(last_ms)" 20 && measure "$1" "$start" "$(last_ms)" || return 1
  diff <(echo "$before") <(server_pods) || { echo "서버 파드가 다시 시작됨"; return 1; }
}
kind_first_rotation_keeps_workflows() { rotate "kind 첫 교체"; }
# 서비스 사이 포트의 CA도 새로 발급함. 남은 서버는 옛 CA를 읽어 둔 채로 새 CA가 서명한 인증서를 검증함
kind_second_rotation_keeps_workflows() { renew temporal-internode-ca && rotate "kind 두 번째 교체"; }
# 새 파드는 새 인증서로 멤버십에 들어오고 남은 파드와 새로 접속함. worker는 새 인증서로 frontend에 접속함
kind_new_pods_join_after_rotation() {
  local service pod
  for service in history matching worker; do
    pod=$(k get pods -l "app.kubernetes.io/name=temporal,app.kubernetes.io/component=$service" -o jsonpath='{.items[0].metadata.name}')
    k delete pod "$pod" >/dev/null && k rollout status "deployment/bot-platform-temporal-$service" --timeout=180s || return 1
  done
  wait_until 120 "새 파드와의 진행" flows_ok_after "$(last_ms)" 30
}
kind_every_run_finished() {
  k exec client -c temporal -- sh -c 'kill -TERM "$(pidof flow)"' &&
    wait_until 360 "시작한 실행의 완료" k exec client -c temporal -- test -s /tmp/flow.rc || return 1
  every_run_finished && [ "$(k exec client -c temporal -- cat /tmp/flow.rc)" = 0 ]
}
diagnose() {
  echo "--- 진단"
  k get pods,jobs,certificate -o wide
  k get events --sort-by=.lastTimestamp | tail -n 30
  k logs -l app.kubernetes.io/name=temporal --all-containers --prefix --tail=8
  k exec client -c temporal -- tail -n 20 /tmp/flow.err
}
kind_tests() {
  s_client() { kind_s_client "$@"; }
  fetch_flow() { kind_fetch_flow; }
  cli() { kind_cli "$@"; }
  client_dir=/tls
  frontend_ca=/tls/bot-worker-tls/ca.crt internode_ca=/tls/temporal-internode-tls/ca.crt
  scenario kind_starts kind_refuses_strangers kind_system_workflow_runs kind_prometheus_reads_expiry kind_flows_start kind_first_rotation_keeps_workflows \
    kind_second_rotation_keeps_workflows kind_new_pods_join_after_rotation \
    kind_system_workflow_runs_after_rotation kind_every_run_finished || diagnose
}

if [ "$mode" = all ] || [ "$mode" = render ]; then
  render_checks || failed=1
  ran=1
  run alert_rules_pass_their_tests
fi
if [ "$mode" = all ] || [ "$mode" = compose ]; then compose_tests; fi
if [ "$mode" = all ] || [ "$mode" = kind ]; then kind_tests; fi
[ ! -s "$tmp/measured" ] || cat "$tmp/measured"
finish
