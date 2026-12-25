#!/usr/bin/env bash
# Temporal 배포 확인. 결정과 측정값은 docs/design/temporal.md
# 사용법: tests/temporal.sh [render|compose|kind]
#   인자 없음  전부
#   render     두 값 파일의 렌더링과 Compose 설정 대조. 컨테이너를 띄우지 않음
#   compose    Compose의 서버 하나를 띄워 네임스페이스, shard 수, 워크플로 실행을 봄
#   kind       노드 4개(제어부 1, 워커 3)짜리 클러스터에서 노드를 하나씩 비우며 워크플로의 공백을 잼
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
  all) need docker helm yq python3 go openssl kind kubectl crane ;;
  render) need docker helm yq python3 ;;
  compose) need docker yq go openssl ;;
  kind) need docker helm yq python3 go openssl kind kubectl crane ;;
  *) echo "사용법: tests/temporal.sh [render|compose|kind]" >&2; exit 2 ;;
esac
chart=charts/bot-platform
if [ "$mode" != compose ]; then
  while read -r archive; do
    [ -f "$chart/charts/$archive" ] || { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
  done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")
fi

ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# 노드를 비우는 동안 한 흐름이 쉬어도 되는 시간(docs/design/temporal.md 「노드 비우기 측정」)
gap_limit_ms=60000
services=(frontend history matching worker)
# 맥의 컨테이너 VM은 임시 폴더를 공유하지 않을 수 있어 저장소 안에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/temporal-test.XXXXXX")
project=temporal-test-$$
kind_name=
cleanup() {
  docker rm -f "$project-flow" >/dev/null 2>&1
  [ ! -f "$tmp/test.env" ] || dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  [ -z "$kind_name" ] || kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig" >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$project" \
    --env-file env/local.env --env-file "$tmp/test.env" -f compose/compose.yaml "$@"
}
# scenario <이름>...: 앞 단계의 상태를 다음 단계가 쓰므로 실패하면 멈춤
scenario() {
  local t before=$failed
  for t in "$@"; do
    run "$t"
    [ "$failed" -eq "$before" ] || return 1
  done
}
# refuses <출력에 있어야 하는 말> <명령>...
refuses() {
  local want=$1 out
  shift
  if out=$("$@" 2>&1); then
    echo "거부하지 않음: $*"
    echo "$out"
    return 1
  fi
  [[ $out == *"$want"* ]] || { echo "문구가 없음: $want"; echo "$out"; return 1; }
}
build_flow() {
  CGO_ENABLED=0 GOOS=linux GOARCH=$(docker version -f '{{.Server.Arch}}') go build -trimpath -ldflags='-s -w' \
    -o "$tmp/flow" ./tests/fixtures/temporal/flow
}

# --- 렌더링

render_checks() {
  PYTHONUTF8=1 python3 - <<'PY'
import functools
import json
import os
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
SERVICES = ["frontend", "history", "matching", "worker"]
SHARDS = 512
NAMESPACES = {"bot-runtime": "30d", "ontology": "30d"}
# 스키마 작업, 관리 접속, 지표 수집, 백업의 몫
RESERVED = 20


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
def helm(target):
    code, out, err = command(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *HELM[target]])
    check(code == 0, err)
    return yaml_docs(out)


@functools.lru_cache(maxsize=None)
def compose(target):
    code, out, err = command(["docker", "compose", *COMPOSE[target], "-f", "compose/compose.yaml", "config", "--format", "json"])
    check(code == 0, err)
    return json.loads(out)


def rejects(wanted, *args):
    code, _, err = command(["helm", "template", "bot-platform", CHART, *args])
    check(code != 0, f"렌더링이 성공함: {args}")
    check(wanted in err, f"stderr에 없음: {wanted}\n{err}")


def one(docs, kind, name):
    found = [d for d in docs if d["kind"] == kind and d["metadata"]["name"] == name]
    check(len(found) == 1, f"{kind}/{name}: {len(found)}개")
    return found[0]


def deployment(target, service):
    return one(helm(target), "Deployment", f"bot-platform-temporal-{service}")


def is_temporal(doc):
    return doc["metadata"].get("labels", {}).get("app.kubernetes.io/name") == "temporal"


def server_config(text):
    # 서버가 시작할 때 푸는 자리표시자
    docs = yaml_docs("\n".join(line.split("{{")[0] + "x" if "{{" in line else line for line in text.splitlines()))
    check(len(docs) == 1, "Temporal 설정이 문서 하나가 아님")
    return docs[0]


def helm_config(target):
    return server_config(one(helm(target), "ConfigMap", "bot-platform-temporal-config")["data"]["config_template.yaml"])


def compose_config(target):
    return server_config(compose(target)["configs"]["temporal-config"]["content"])


def shards_are_512_everywhere():
    for target in HELM:
        for name, config in (("Helm", helm_config(target)), ("Compose", compose_config(target))):
            got = config["persistence"]["numHistoryShards"]
            check(got == SHARDS, f"{name} {target}: numHistoryShards {got}")
    path = "temporal.server.config.persistence.numHistoryShards"
    for wrong in (4, 1024):
        rejects("at '/temporal/server/config/persistence/numHistoryShards'", "--set", f"{path}={wrong}")


def company_runs_three_of_each():
    for service in SERVICES:
        got = deployment("company", service)["spec"]["replicas"]
        check(got >= 3, f"{service}: 레플리카 {got}")


def compose_runs_all_services_in_one():
    for target in COMPOSE:
        servers = [(n, s) for n, s in compose(target)["services"].items() if s["image"].startswith("ghcr.io/bot-loop/temporal-server:")]
        check([n for n, _ in servers] == ["temporal"], f"{target}: 서버 {[n for n, _ in servers]}")
        env = servers[0][1]["environment"]
        for key in ("SERVICES", "TEMPORAL_SERVICES"):
            check(sorted(env[key].split(",")) == SERVICES, f"{target}: {key}={env[key]}")


# 하위 차트는 값이 비면 PDB를 만들지 않음
def every_service_has_a_disruption_budget():
    for target in HELM:
        budgets = [d for d in helm(target) if d["kind"] == "PodDisruptionBudget"]
        for service in [*SERVICES, "web"]:
            spec = deployment(target, service)["spec"]
            labels = spec["template"]["metadata"]["labels"]
            found = [b["spec"] for b in budgets if b["spec"]["selector"]["matchLabels"].items() <= labels.items()]
            check(len(found) == 1, f"{target} {service}: PDB {len(found)}개")
            check(found[0]["selector"] == spec["selector"], f"{target} {service}: PDB가 다른 파드도 고름")
            check({k: v for k, v in found[0].items() if k != "selector"} == {"maxUnavailable": 1},
                  f"{target} {service}: {found[0]}")
    for path in [*(f"server.{s}" for s in SERVICES), "web"]:
        at = f"at '/temporal/{path.replace('.', '/')}"
        rejects(f"{at}'", "--set", f"temporal.{path}.podDisruptionBudget=null")
        for wrong in ("null", "3"):
            rejects(f"{at}/podDisruptionBudget/maxUnavailable'", "--set", f"temporal.{path}.podDisruptionBudget.maxUnavailable={wrong}")


def every_service_is_spread_over_nodes():
    for target in HELM:
        for service in [*SERVICES, "web"]:
            pod = deployment(target, service)["spec"]["template"]
            rules = [r for r in pod["spec"].get("topologySpreadConstraints", [])
                     if r["topologyKey"] == "kubernetes.io/hostname" and r["whenUnsatisfiable"] == "DoNotSchedule"]
            check(len(rules) == 1, f"{target} {service}: 노드 분산 규칙 {len(rules)}개")
            wanted = rules[0]["labelSelector"]["matchLabels"]
            check(rules[0]["maxSkew"] == 1 and wanted["app.kubernetes.io/component"] == service and
                  wanted.items() <= pod["metadata"]["labels"].items(), f"{target} {service}: {rules[0]}")
            check(rules[0].get("nodeTaintsPolicy") == "Honor", f"{target} {service}: 비운 노드를 빈 노드로 셈")


def every_container_has_resources():
    for target in HELM:
        seen = 0
        for doc in filter(is_temporal, helm(target)):
            pod = doc.get("spec", {}).get("template", {}).get("spec")
            for container in [*pod.get("initContainers", []), *pod["containers"]] if pod else []:
                seen += 1
                resources = container.get("resources") or {}
                missing = [f"{a}.{b}" for a, b in (("requests", "cpu"), ("requests", "memory"), ("limits", "memory"))
                           if not (resources.get(a) or {}).get(b)]
                check(not missing, f"{target} {doc['metadata']['name']}/{container['name']}: {missing} 없음")
        # 서버 넷, web, admin-tools, 스키마 Job 셋, 네임스페이스 Job 셋
        check(seen == 12, f"{target}: 컨테이너 {seen}개")


# 배포하는 동안에는 서비스마다 파드가 하나 더 뜸(maxSurge 25%, 올림)
def connections_fit_postgres():
    for target in HELM:
        replicas = [deployment(target, s)["spec"]["replicas"] for s in SERVICES]
        check(all("strategy" not in deployment(target, s)["spec"] for s in SERVICES), "배포 방식이 기본값이 아님")
        pods = sum(n + -(-n // 4) for n in replicas)
        per_pod = sum(s["sql"].get("maxConns", 10**6) for s in helm_config(target)["persistence"]["datastores"].values())
        limit = int(one(helm(target), "Cluster", "temporal-pg")["spec"]["postgresql"]["parameters"].get("max_connections", 100))
        check(pods * per_pod <= limit - RESERVED, f"{target}: 파드 {pods}개 × 연결 {per_pod}개, max_connections {limit}")


def namespaces_match_compose():
    for target in HELM:
        job = one(helm(target), "Job", "bot-platform-temporal-namespace")
        scripts = [c["args"][0] for c in job["spec"]["template"]["spec"]["initContainers"]]
        for (name, retention), script in zip(NAMESPACES.items(), scripts, strict=True):
            check(f"describe -n {name} ||" in script and script.endswith(f"create -n {name} --retention {retention}"), script)
        service = compose(target)["services"]["temporal-namespaces"]
        script = service["command"][-1].replace("$$", "$")
        check(f"for namespace in {' '.join(NAMESPACES)}; do" in script, script)
        check(set(NAMESPACES.values()) == {"30d"} and "--retention 30d;" in script, script)
        check(compose(target)["services"]["temporal-ui"]["depends_on"]["temporal-namespaces"]["condition"]
              == "service_completed_successfully", "네임스페이스를 만들기 전에 UI가 뜸")


def password_comes_from_existing_secret():
    for target in HELM:
        seen = 0
        for doc in filter(is_temporal, helm(target)):
            check(doc["kind"] != "Secret", f"{target}: 차트가 만든 Secret {doc['metadata']['name']}")
            pod = doc.get("spec", {}).get("template", {}).get("spec")
            for container in [*pod.get("initContainers", []), *pod["containers"]] if pod else []:
                for env in container.get("env", []):
                    if "PASSWORD" in env["name"]:
                        seen += 1
                        check(env.get("valueFrom") == {"secretKeyRef": {"name": "temporal-pg-app", "key": "password"}},
                              f"{target} {container['name']} {env['name']}")
        # 서버 넷의 저장소 둘, 스키마 Job의 저장소 둘
        check(seen == 10, f"{target}: 비밀번호 환경 변수 {seen}개")


# SSO가 없는 UI로 들어오는 길이 없어야 함
def web_ui_is_closed():
    for target in HELM:
        docs = helm(target)
        service = one(docs, "Service", "bot-platform-temporal-web")
        check(service["spec"]["type"] == "ClusterIP", f"{target}: Service {service['spec']['type']}")
        for doc in docs:
            check(doc["kind"] != "Ingress" or "temporal-web" not in json.dumps(doc), f"{target}: {doc['metadata']['name']}")
        labels = deployment(target, "web")["spec"]["template"]["metadata"]["labels"]
        policies = [d for d in docs if d["kind"] == "NetworkPolicy" and
                    d["spec"]["podSelector"].get("matchLabels", {}).items() <= labels.items()]
        check(any("Ingress" in p["spec"]["policyTypes"] for p in policies), f"{target}: UI에 걸린 ingress 정책이 없음")
        for policy in policies:
            for rule in policy["spec"].get("ingress") or []:
                ports = [p.get("port") for p in rule.get("ports") or [{}]]
                check(not {None, 8080, "http"} & set(ports), f"{target}: {policy['metadata']['name']}이 UI로 가는 길을 엶")
        ui = compose(target)["services"]["temporal-ui"]
        check(not ui.get("ports") and set(ui["networks"]) == {"app"}, f"{target}: Compose의 temporal-ui")
    rejects("at '/temporal/web/ingress/enabled'", "--set", "temporal.web.ingress.enabled=true")
    rejects("at '/temporal/web/service/type'", "--set", "temporal.web.service.type=NodePort")


def auto_setup_image_is_rejected():
    digest = "sha256:" + "a" * 64
    for path in ("server", "admintools", "web", "server.internal-frontend", *(f"server.{s}" for s in SERVICES)):
        for repository, tag in (("docker.io/temporalio/auto-setup", "1.33.0"), ("registry.example.com/temporal", "1.33.0-auto-setup")):
            rejects("auto-setup 이미지는 개발용", "--set", f"temporal.{path}.image.repository={repository}",
                    "--set", f"temporal.{path}.image.tag={tag}@{digest}")
    with open("versions.yaml", encoding="utf-8") as f:
        check("auto-setup" not in f.read(), "versions.yaml에 auto-setup 이미지가 있음")
    for target in HELM:
        check("auto-setup" not in json.dumps(helm(target)), f"{target}: 렌더링에 auto-setup 이미지가 있음")
        check("auto-setup" not in json.dumps(compose(target)), f"{target}: Compose에 auto-setup 이미지가 있음")


TESTS = [
    shards_are_512_everywhere, company_runs_three_of_each, compose_runs_all_services_in_one,
    every_service_has_a_disruption_budget, every_service_is_spread_over_nodes, every_container_has_resources,
    connections_fit_postgres, namespaces_match_compose, password_comes_from_existing_secret, web_ui_is_closed,
    auto_setup_image_is_rejected,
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

# namespaces_kept_30_days <temporal CLI를 부르는 명령>...
namespaces_kept_30_days() {
  local name got
  for name in bot-runtime ontology; do
    got=$("$@" operator namespace describe -n "$name" -o json | yq -p=json '.config.workflowExecutionRetentionTtl') || return 1
    [ "$got" = 2592000s ] || { echo "$name: 보관 ${got}"; return 1; }
  done
}
# shards_in_db <temporal CLI를 부르는 명령>...: 서버는 설정이 아니라 DB에 기록된 값을 씀
shards_in_db() {
  local got
  got=$("$@" operator cluster describe -o json | yq -p=json '.historyShardCount') || return 1
  [ "$got" = 512 ] || { echo "DB의 shard 수: ${got}"; return 1; }
}

# --- Compose

compose_cli() { dc run --rm --no-deps -T --entrypoint temporal temporal-namespaces "$@" 2>"$tmp/cli" || { cat "$tmp/cli" >&2; return 1; }; }
compose_starts() {
  make_secrets "$tmp" && build_flow || return 1
  # secrets-owner가 소유자를 바꾸므로 클라이언트는 사본을 씀
  mkdir "$tmp/client" && cp -R "$tmp"/secrets/{bot-worker-tls,bot-dispatcher-tls} "$tmp/flow" "$tmp/client/" &&
    chmod -R a+rX "$tmp/client" || return 1
  printf '%s\n' "BOT_SECRETS_DIR=$tmp/secrets" PG_INIT=allow >"$tmp/test.env"
  dc up -d --wait --wait-timeout 300 --quiet-pull --pull "${PULL:-missing}" temporal-ui >"$tmp/up" 2>&1 ||
    { cat "$tmp/up"; dc logs --tail 40 temporal temporal-schema temporal-namespaces; return 1; }
}
compose_shards_are_512() { shards_in_db compose_cli; }
compose_namespaces_exist() { namespaces_kept_30_days compose_cli; }
# 배포마다 다시 도는 작업이 이미 있는 네임스페이스를 바꾸거나 실패하지 않음
compose_namespaces_rerun() {
  compose_cli operator namespace update -n ontology --retention 40d || return 1
  dc run --rm --no-deps -T temporal-namespaces >"$tmp/rerun" 2>&1 || { cat "$tmp/rerun"; return 1; }
  local got
  got=$(compose_cli operator namespace describe -n ontology -o json | yq -p=json '.config.workflowExecutionRetentionTtl')
  [ "$got" = 3456000s ] || { echo "다시 돈 작업이 보관 기간을 바꿈: $got"; return 1; }
}
compose_runs_workflows() {
  local image
  image=$(yq '.services.temporal-namespaces.image' compose/data.yaml)
  docker run --rm --name "$project-flow" --network "${project}_app" -v "$tmp/client:/client:ro" --entrypoint /client/flow "$image" \
    -address bot-platform-temporal-frontend:7233 -server-name temporal-frontend -tls /client/bot-worker-tls \
    -starter-tls /client/bot-dispatcher-tls -namespace bot-runtime -for 15s \
    >"$tmp/compose-flow" 2>"$tmp/compose-flow.err" || { tail -n 20 "$tmp/compose-flow.err"; return 1; }
  awk '$3 == "start" {next} $3 != "ok" {bad = 1; print} {n[$2]++} END {for (s in n) if (n[s] >= 5) k++; if (k != 5) {print "진행한 흐름 " k + 0 "개"; bad = 1}; exit bad}' \
    "$tmp/compose-flow"
}
compose_tests() {
  scenario compose_starts compose_shards_are_512 compose_namespaces_exist compose_namespaces_rerun compose_runs_workflows
  dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  rm -f "$tmp/test.env"
}

# --- kind

pg=temporal-pg
status() { k get cluster "$pg" -o jsonpath="{.status.$1}"; }
# 노드 컨테이너와 파드가 같은 커널 시계를 씀. 호스트 시계와는 다를 수 있음
now_ms() { docker exec "${kind_name}-control-plane" date +%s%3N; }
pg_admin() { k exec "$(status currentPrimary)" -c postgres -- psql -XAtq -v ON_ERROR_STOP=1 -d temporal -c "$1"; }
postgres_healthy() {
  local primary
  [ "$(status readyInstances)" = 3 ] || return 1
  primary=$(status currentPrimary)
  [ -n "$primary" ] && [ "$primary" = "$(status targetPrimary)" ] || return 1
  [ "$(pg_admin "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND sync_state = 'quorum'" 2>/dev/null)" = 2 ]
}
temporal_ready() {
  local service
  for service in "${services[@]}"; do
    k rollout status "deployment/bot-platform-temporal-$service" --timeout="${1:-300s}" || return 1
  done
}
kind_cli() { k exec client -- temporal "$@"; }

# install_operator <의존성 이름>: 사내 레플리카 수로 설치
install_operator() {
  local archive
  archive=$(name=$1 yq '.dependencies[] | select(.name == strenv(name)) | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")
  name=$1 yq '.[strenv(name)]' "$chart/values.yaml" >"$tmp/$1.yaml"
  name=$1 yq '.[strenv(name)]' values-company.yaml >"$tmp/$1-company.yaml"
  helm install "$1" "$chart/charts/$archive" -n "$ns" --create-namespace \
    -f "$tmp/$1.yaml" -f "$tmp/$1-company.yaml" --wait --timeout 180s >/dev/null
}

# 차트의 정책 전부. 운영자는 릴리스 이름이 달라 라벨이 맞지 않고 client는 차트에 없어 따로 엶
apply_policies() {
  yq 'select(.kind == "NetworkPolicy")' "$tmp/company.yaml" >"$tmp/policies.yaml"
  k apply -f "$tmp/policies.yaml" && k apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: test-operators}
spec:
  podSelector: {matchExpressions: [{key: app.kubernetes.io/name, operator: In, values: [cloudnative-pg, plugin-barman-cloud]}]}
  policyTypes: [Ingress, Egress]
  ingress: [{}]
  egress: [{}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: test-from-operators}
spec:
  podSelector: {}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchExpressions: [{key: app.kubernetes.io/name, operator: In, values: [cloudnative-pg, plugin-barman-cloud]}]}}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: test-client}
spec:
  podSelector: {matchLabels: {app: client}}
  policyTypes: [Egress]
  egress: [{to: [{podSelector: {matchLabels: {app.kubernetes.io/name: temporal}}}], ports: [{port: 7233}, {port: 8080}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: test-to-frontend}
spec:
  podSelector: {matchLabels: {app.kubernetes.io/name: temporal, app.kubernetes.io/component: frontend}}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {app: client}}}], ports: [{port: 7233}]}]
YAML
}

# 비우는 노드와 함께 끊기지 않게 제어부 노드에 둠
start_client() {
  cat >"$tmp/client.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata: {name: client, labels: {app: client}}
spec:
  nodeName: ${kind_name}-control-plane
  terminationGracePeriodSeconds: 0
  containers:
    - name: client
      image: $(yq '.images[] | select(.name == "admin-tools") | .repository + ":" + .tag + "@" + .digest' versions.yaml)
      command: [sleep, infinity]
      env:
        - {name: TEMPORAL_ADDRESS, value: "bot-platform-temporal-frontend:7233"}
        - {name: TEMPORAL_TLS_SERVER_NAME, value: temporal-frontend}
        - {name: TEMPORAL_TLS_SERVER_CA_CERT_PATH, value: /tls/temporal-web-tls/ca.crt}
        - {name: TEMPORAL_TLS_CLIENT_CERT_PATH, value: /tls/temporal-web-tls/tls.crt}
        - {name: TEMPORAL_TLS_CLIENT_KEY_PATH, value: /tls/temporal-web-tls/tls.key}
      volumeMounts:
        - {name: web, mountPath: /tls/temporal-web-tls}
        - {name: worker, mountPath: /tls/bot-worker-tls}
        - {name: dispatcher, mountPath: /tls/bot-dispatcher-tls}
  volumes:
    - {name: web, secret: {secretName: temporal-web-tls}}
    - {name: worker, secret: {secretName: bot-worker-tls}}
    - {name: dispatcher, secret: {secretName: bot-dispatcher-tls}}
YAML
  k apply -f "$tmp/client.yaml" && k wait --for=condition=Ready pod/client --timeout=60s &&
    k exec -i client -- sh -c 'cat >/tmp/flow && chmod +x /tmp/flow' <"$tmp/flow"
}

# 레플리카, 분산, PDB, 연결 상한은 사내 값 그대로. 디스크와 자원만 kind에 맞춤
kind_starts() {
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=temporal-test-$$
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - role: control-plane\n  - role: worker\n  - role: worker\n  - role: worker\n' \
    >"$tmp/kind.yaml"
  build_flow && kind create cluster --name "$kind_name" --image "$node_image" --config "$tmp/kind.yaml" --wait 180s &&
    preload_images cloudnative-pg plugin-barman-cloud plugin-barman-cloud-sidecar postgresql seaweedfs server admin-tools ui &&
    install_cert_manager &&
    install_operator cloudnative-pg && install_operator plugin-barman-cloud || return 1
  # 운영의 저장소는 클러스터 밖에 있어 비우는 노드에 걸리지 않음
  store_node_selector="node-role.kubernetes.io/control-plane"
  apply_secrets && apply_object_store || return 1

  local service small=()
  for service in "${services[@]}"; do
    small+=(--set "temporal.server.$service.resources.requests.cpu=50m,temporal.server.$service.resources.requests.memory=128Mi")
    small+=(--set "temporal.server.$service.resources.limits.memory=512Mi")
  done
  helm template bot-platform "$chart" -n "$ns" -f values-company.yaml -f tests/fixtures/values/company-site.yaml \
    --set postgres.storageClass=standard,tls.clusterIssuer=local-ca \
    --set postgres.clusters.temporal.storageSize=2Gi,postgres.clusters.temporal.walStorageSize=1Gi \
    --set postgres.clusters.temporal.resources.requests.cpu=100m,postgres.clusters.temporal.resources.requests.memory=512Mi \
    --set postgres.clusters.temporal.resources.limits.cpu=1000m,postgres.clusters.temporal.resources.limits.memory=1Gi \
    "${small[@]}" >"$tmp/company.yaml" || return 1
  yq 'select(.apiVersion == "postgresql.cnpg.io/v1" and .kind != "ScheduledBackup" and
      (.metadata.name == "temporal-pg" or .spec.cluster.name == "temporal-pg"))' "$tmp/company.yaml" >"$tmp/postgres.yaml"
  yq 'select((.kind == "Certificate" or .kind == "Issuer") and
      (.metadata.name | test("^(pg-selfsigned|temporal-.*|bot-(worker|dispatcher)-tls)$")))' "$tmp/company.yaml" >"$tmp/pki.yaml"
  yq 'select(.metadata.labels."app.kubernetes.io/name" == "temporal")' "$tmp/company.yaml" >"$tmp/temporal.yaml"
  apply_certificates "$tmp/pki.yaml" && apply_policies || return 1
  wait_until 60 "Cluster 적용" k apply -f "$tmp/postgres.yaml" && wait_until 600 "3인스턴스 준비" postgres_healthy || return 1
  # 설치와 같이 스키마, 서버, 네임스페이스 작업을 한 번에 적용함
  k apply -f "$tmp/temporal.yaml" && k wait job --all --for=condition=Complete --timeout=600s && temporal_ready &&
    k rollout status deployment/bot-platform-temporal-web --timeout=120s && start_client
}
kind_shards_are_512() { shards_in_db kind_cli; }
kind_namespaces_exist() { namespaces_kept_30_days kind_cli; }
kind_web_is_unreachable() {
  local out
  # 이름 풀이와 frontend 접속은 되므로 UI만 막힌 것
  kind_cli operator cluster health && ! out=$(k exec client -- wget -T 5 -q -O /dev/null http://bot-platform-temporal-web:8080/healthz 2>&1) || return 1
  [[ $out == *"timed out"* ]] || { echo "$out"; return 1; }
}

kind_services_are_on_three_nodes() {
  local service nodes
  for service in "${services[@]}"; do
    nodes=$(k get pods -l "app.kubernetes.io/name=temporal,app.kubernetes.io/component=$service" \
      -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l)
    [ "$nodes" -eq 3 ] || { echo "$service: 노드 ${nodes}개"; k get pods -o wide; return 1; }
  done
}

fetch_flow() { k exec client -- cat /tmp/flow.log >"$tmp/flow.log"; }
# flows_ok_after <시각 ms> <건수>: 흐름 다섯이 모두 그 뒤에 그만큼 진행했는지
flows_ok_after() {
  fetch_flow 2>/dev/null &&
    awk -v t="$1" -v n="$2" '$3 == "ok" && $1 > t {c[$2]++} END {for (s in c) if (c[s] >= n) k++; exit k != 5}' "$tmp/flow.log"
}
kind_flows_start() {
  k exec client -- sh -c '{ /tmp/flow -address "$TEMPORAL_ADDRESS" -server-name "$TEMPORAL_TLS_SERVER_NAME" \
    -tls /tls/bot-worker-tls -starter-tls /tls/bot-dispatcher-tls -namespace bot-runtime >/tmp/flow.log 2>/tmp/flow.err; echo $? >/tmp/flow.rc; } >/dev/null 2>&1 &'
  wait_until 120 "흐름마다 20건" flows_ok_after 0 20 || { k exec client -- tail -n 20 /tmp/flow.err; return 1; }
}

# measure <이름> <비우기 시작 ms> <비우기 끝 ms>: 흐름마다 가장 긴 공백과 새 워크플로의 가장 긴 지연.
# 한도를 넘거나 실패한 실행이 있으면 1. 시작 요청의 재시도는 세어서 보여 줌
measure() {
  python3 - "$gap_limit_ms" "$@" "$tmp/flow.log" <<'PY'
import collections
import sys

limit, name, start, end = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
flows, failures, retries, delays = collections.defaultdict(list), [], 0, [0]
with open(sys.argv[5], encoding="utf-8") as f:
    for line in f:
        at, flow, result, detail = line.rstrip("\n").split(" ", 3)
        if result == "ok":
            flows[flow].append(int(at))
            if flow == "runs" and int(at) > start:
                delays.append(int(detail))
        elif result == "retry":
            retries += int(at) > start
        elif result == "fail":
            failures.append(line)
gaps = {flow: max(b - a for a, b in zip(sorted(times), sorted(times)[1:]) if b > start) for flow, times in flows.items()}
steady = [g for flow, g in gaps.items() if flow != "runs"]
print(f"측정 {name}: 비우는 데 {(end - start) / 1000:.1f}초")
print(f"  쉬지 않는 워크플로의 가장 긴 공백 {', '.join(f'{g / 1000:.1f}' for g in sorted(steady))}초")
print(f"  새 워크플로의 완료 사이 가장 긴 공백 {gaps['runs'] / 1000:.1f}초, 완료 {len(delays) - 1}건, 실패 {len(failures)}건")
print(f"  첫 시작 요청부터 완료까지 가장 긴 시간 {max(delays) / 1000:.1f}초, 다시 보낸 시작 요청 {retries}번")
print("".join(failures[:5]), end="")
sys.exit(1 if failures or max(*gaps.values(), *delays) > limit else 0)
PY
}
# drain_node <이름> <노드>: 비운 채로 진행을 확인하고 노드를 되돌림
drain_node() {
  local start end rc=0
  start=$(now_ms)
  kubectl drain "$2" --ignore-daemonsets --delete-emptydir-data --timeout=300s >"$tmp/drain" 2>&1 ||
    { tail -n 20 "$tmp/drain"; return 1; }
  end=$(now_ms)
  if k get pods -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{.metadata.labels.app\.kubernetes\.io/name}{"\n"}{end}' |
    grep -x "$2 temporal"; then
    echo "비운 노드에 Temporal 파드가 남음"
    return 1
  fi
  # 비운 노드 없이도 빠진 파드가 다른 노드에 다시 떠야 함
  wait_until 180 "비운 뒤의 진행" flows_ok_after "$end" 30 && temporal_ready 180s || return 1
  measure "$1" "$start" "$end" >"$tmp/measure" || rc=1
  cat "$tmp/measure"
  cat "$tmp/measure" >>"$tmp/measured"
  kubectl uncordon "$2" && wait_until 420 "노드를 되돌린 뒤의 Postgres" postgres_healthy || return 1
  return "$rc"
}
primary_node() { k get pod "$(status currentPrimary)" -o jsonpath='{.spec.nodeName}'; }
kind_flows_survive_draining_standby_node() {
  local node
  node=$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o name | sed 's|^node/||' | grep -vx "$(primary_node)" | head -n 1)
  drain_node "Postgres 대기 노드" "$node"
}
kind_flows_survive_draining_primary_node() { drain_node "Postgres 주 노드" "$(primary_node)"; }

evict() {
  printf '{"apiVersion": "policy/v1", "kind": "Eviction", "metadata": {"name": "%s", "namespace": "%s"}}' "$1" "$ns" |
    kubectl create --raw "/api/v1/namespaces/$ns/pods/$1/eviction" -f -
}
kind_budget_blocks_second_eviction() {
  local service pods
  for service in "${services[@]}"; do
    pods=$(k get pods -l "app.kubernetes.io/name=temporal,app.kubernetes.io/component=$service" -o jsonpath='{.items[*].metadata.name}')
    # shellcheck disable=SC2086 # 파드 이름마다 나눔
    set -- $pods
    [ $# -eq 3 ] || { echo "$service: 파드 $#개"; return 1; }
    evict "$1" && refuses 'disruption budget' evict "$2" || return 1
    k rollout status "deployment/bot-platform-temporal-$service" --timeout=180s || return 1
  done
}
# 측정할 때 아직 끝나지 않았던 실행까지 대조함
kind_every_run_finished() {
  k exec client -- sh -c 'kill -TERM "$(pidof flow)"' && wait_until 360 "시작한 실행의 완료" k exec client -- test -s /tmp/flow.rc || return 1
  fetch_flow && awk -v limit="$gap_limit_ms" '$2 == "runs" {n[$3]++} $2 == "runs" && $3 == "ok" && $4 > max {max = $4}
    END {
      printf "새 워크플로 시작 %d건, 완료 %d건, 가장 오래 걸린 것 %.1f초\n", n["start"], n["ok"], max / 1000
      exit !(n["start"] > 0 && n["start"] == n["ok"] && !n["fail"] && max <= limit)
    }' "$tmp/flow.log" >"$tmp/finished"
  local rc=$?
  cat "$tmp/finished"
  cat "$tmp/finished" >>"$tmp/measured"
  [ "$(k exec client -- cat /tmp/flow.rc)" = 0 ] && return "$rc"
}
kind_postgres_had_room() {
  local limit
  limit=$(pg_admin 'SHOW max_connections') || return 1
  echo "연결 $(pg_admin "SELECT count(*) FROM pg_stat_activity WHERE usename = 'temporal'")개, max_connections ${limit}" >>"$tmp/measured"
  [ "$limit" = 300 ] || { echo "max_connections ${limit}"; return 1; }
  ! k logs -l cnpg.io/cluster="$pg" -c postgres --tail=-1 | grep 'too many clients'
}

diagnose() {
  echo "--- 진단"
  kubectl get nodes
  k get cluster,pods,pdb,jobs -o wide
  k get events --sort-by=.lastTimestamp | tail -n 40
  k logs -l app.kubernetes.io/name=temporal --all-containers --prefix --tail=8
  k exec client -- tail -n 20 /tmp/flow.err
}
kind_tests() {
  scenario kind_starts kind_shards_are_512 kind_namespaces_exist kind_web_is_unreachable kind_services_are_on_three_nodes \
    kind_flows_start kind_flows_survive_draining_standby_node kind_flows_survive_draining_primary_node \
    kind_budget_blocks_second_eviction kind_every_run_finished kind_postgres_had_room || diagnose
  [ ! -s "$tmp/measured" ] || cat "$tmp/measured"
}

if [ "$mode" = all ] || [ "$mode" = render ]; then
  render_checks || failed=1
  ran=1
fi
if [ "$mode" = all ] || [ "$mode" = compose ]; then compose_tests; fi
if [ "$mode" = all ] || [ "$mode" = kind ]; then kind_tests; fi
finish
