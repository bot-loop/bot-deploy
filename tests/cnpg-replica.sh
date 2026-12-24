#!/usr/bin/env bash
# CloudNativePG 원격지 replica cluster의 렌더링 검사와 데이터센터 전환 테스트
# 사용법: tests/cnpg-replica.sh [render]
#   인자 없음: 전부. 데이터센터를 흉내 낸 kind 클러스터 둘과 그 밖의 백업 저장소 컨테이너를 만들고 끝나면 지움
#   render: 클러스터가 필요 없는 검사만
# 값과 이유: docs/design/postgres.md 「원격지 replica cluster」, 절차: docs/runbooks/postgres-dr.md
# 단계 함수는 step이 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
ns=bot-platform
pg=runtime-pg
db=runtime
# 데이터센터 장애의 RPO·RTO(ADR-0004)
rpo_ms=300000
rto_ms=14400000
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5

mode=${1:-all}
case "$mode" in
  all) tools="helm yq python3 kind kubectl docker crane openssl" ;;
  render) tools="helm yq python3" ;;
  *) echo "사용법: tests/cnpg-replica.sh [render]" >&2; exit 2 ;;
esac
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

tmp=$(mktemp -d)
kinds=()
kind_name=
store=
writer=
cleanup() {
  local name
  [ -z "$writer" ] || kill "$writer" 2>/dev/null
  for name in ${kinds[@]+"${kinds[@]}"}; do
    kind delete cluster --name "$name" --kubeconfig "$tmp/deleted"
  done
  [ -z "$store" ] || docker rm -f -v "$store" >/dev/null
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# shellcheck source=tests/lib/cnpg-backup.sh
. tests/lib/cnpg-backup.sh

render_checks() {
  PYTHONUTF8=1 python3 - <<'PY'
import functools
import json
import os
import subprocess
import sys
import tempfile

CHART = "charts/bot-platform"
TARGETS = {
    "company": ["-f", "values-company.yaml", "-f", "tests/fixtures/values/company-site.yaml"],
    "local": ["-f", "values-local.yaml"],
}
KEYS = ["langfuse", "ontology", "runtime", "temporal"]
PLUGIN = "barman-cloud.cloudnative-pg.io"
TOKENS = {key: f"token-{key}" for key in KEYS}
GUARD = "bot-platform-postgres-promotion"


def same(got, want, where):
    if got != want:
        raise AssertionError(f"{where}: 기대 {want}, 실제 {got}")


def run(args, **kwargs):
    return subprocess.run(args, capture_output=True, text=True, **kwargs)


def helm(target, values, *args):
    with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
        json.dump(values, f)
        f.flush()
        return run(["helm", "template", "bot-platform", CHART, "-n", "bot-platform",
                    *TARGETS[target], "-f", f.name, *args])


@functools.lru_cache(maxsize=None)
def render_json(target, values):
    out = helm(target, json.loads(values))
    if out.returncode:
        raise AssertionError(out.stderr)
    docs = run(["yq", "-o=json", "-I0", "."], input=out.stdout)
    if docs.returncode:
        raise AssertionError(docs.stderr)
    return {f"{d['kind']}/{d['metadata']['name']}": d for d in map(json.loads, docs.stdout.splitlines()) if d}


def render(target, values=None):
    return render_json(target, json.dumps(values or {}))


def site(name, primary, workloads=True, **replica):
    peer = {"main": "remote", "remote": "main"}[name]
    values = {"postgres": {"replica": {
        "self": name, "peer": peer, "primary": primary, **replica,
        "peerStore": {"endpointURL": f"https://{peer}.example.com:9443", "bucket": f"{peer}-backup",
                      "endpointCIDRs": ["10.1.0.5/32"], "endpointCASecret": "peer-ca", "credentialsSecret": "peer-s3"},
    }}}
    if not workloads:
        values["workloads"] = {"enabled": False}
    return values


STANDBY = site("remote", "main", workloads=False)


def rejects(values, *wanted):
    out = helm("company", values)
    if not out.returncode:
        raise AssertionError(f"렌더링이 성공함: {values}")
    for w in wanted:
        if w not in out.stderr:
            raise AssertionError(f"stderr에 없음: {w}\n{out.stderr}")


def one_site_has_no_replication():
    for target in TARGETS:
        docs = render(target)
        for key in KEYS:
            spec = docs[f"Cluster/{key}-pg"]["spec"]
            same([k for k in ("replica", "externalClusters", "monitoring") if k in spec], [], f"{target}/{key}")
            same("initdb" in spec["bootstrap"], True, f"{target}/{key} bootstrap")
        same([k for k in docs if "peer" in k or "replica-alerts" in k or "heartbeat-metrics" in k], [], target)


def sites_replicate_through_each_others_store():
    for target in TARGETS:
        for name, primary in (("main", "main"), ("main", "remote"), ("remote", "main"), ("remote", "remote")):
            peer = {"main": "remote", "remote": "main"}[name]
            docs = render(target, site(name, primary))
            for key in KEYS:
                where = f"{target}/{name}/{primary}/{key}"
                doc = docs[f"Cluster/{key}-pg"]
                spec = doc["spec"]
                major = spec["imageName"].split(":")[1].split(".")[0]
                same(spec["replica"], {"self": name, "primary": primary, "source": peer}, where)
                same({e["name"]: e["plugin"] for e in spec["externalClusters"]}, {
                    s: {"name": PLUGIN, "parameters": {"barmanObjectName": store, "serverName": f"{key}-pg-{major}"}}
                    for s, store in ((name, "postgres-backup"), (peer, "postgres-peer-backup"))}, where)
                same(spec["plugins"][0]["parameters"], {"barmanObjectName": "postgres-backup", "serverName": f"{key}-pg-{major}"}, where)
                same("annotations" in doc["metadata"], False, where)
                same(docs[f"Deployment/{key}-pg-heartbeat"]["spec"]["replicas"], int(name == primary), where)
                if name == primary:
                    same(list(spec["bootstrap"]), ["initdb"], where)
                else:
                    same(spec["bootstrap"], {"recovery": {"source": peer, "database": key, "owner": key}}, where)


def peer_store_is_reachable_and_uses_its_own_credentials():
    docs = render("company", STANDBY)
    conf = docs["ObjectStore/postgres-peer-backup"]["spec"]["configuration"]
    same((conf["destinationPath"], conf["endpointURL"], conf["endpointCA"], conf["s3Credentials"]),
         ("s3://main-backup/barman", "https://main.example.com:9443", {"name": "peer-ca", "key": "ca.crt"},
          {"accessKeyId": {"name": "peer-s3", "key": "access-key"},
           "secretAccessKey": {"name": "peer-s3", "key": "secret-key"}}), "상대 저장소")
    same("retentionPolicy" in docs["ObjectStore/postgres-peer-backup"]["spec"], False, "상대의 백업을 지우지 않음")
    same(docs["NetworkPolicy/postgres-backup-external"]["spec"]["egress"],
         [{"to": [{"ipBlock": {"cidr": cidr}}], "ports": [{"protocol": "TCP", "port": port}]}
          for cidr, port in (("10.0.2.30/32", 443), ("10.1.0.5/32", 9443))], "저장소로 나가는 길")


def standby_runs_postgres_only():
    docs = render("company", STANDBY)
    pods = {k for k in docs if k.split("/")[0] in
            ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "ClickHouseCluster", "KeeperCluster")}
    # 앱이 없으면 아무 일도 하지 않는 프록시는 켜 둠. 대기의 경보를 평가하고 보내는 Prometheus와 Alertmanager도 켜 둠
    allowed = {f"Deployment/{key}-pg-heartbeat" for key in KEYS} | {
        "CronJob/postgres-snapshot-cleanup", "StatefulSet/prometheus", "StatefulSet/alertmanager"} | {
        f"Deployment/{name}" for name in (
            "bot-platform-clickhouse-operator-controller-manager", "bot-platform-cloudnative-pg",
            "bot-platform-plugin-barman-cloud", "edge-proxy", "egress-gateway", "egress-guard", "egress-obs",
            "egress-outbox", "egress-worker")}
    same(sorted(pods - allowed), [], "대기 데이터센터에 있으면 안 되는 구성요소")
    for key in KEYS:
        same(f"Cluster/{key}-pg" in docs, True, key)
    promoted = render("company", site("remote", "remote", isolated="main"))
    for name in ("temporal-frontend", "obs-daily"):
        same(f"Deployment/bot-platform-{name}" in promoted, True, f"승격한 뒤의 {name}")


def migrations_wait_for_promotion():
    # 서비스 차트가 아직 없어 값 스키마 밖의 예시 서비스를 줌
    def jobs(name, primary):
        image = {"repository": "registry.example.com/x", "tag": "v1@sha256:" + "0" * 64}
        values = site(name, primary)
        values.update(migrate={"image": image, "services": {"example": {"database": "runtime"}}}, example={"image": image})
        out = helm("company", values, "--skip-schema-validation")
        if out.returncode:
            raise AssertionError(out.stderr)
        return "name: migrate-example" in out.stdout
    same((jobs("remote", "main"), jobs("remote", "remote")), (False, True), "대기와 주의 마이그레이션 Job")


def isolation_is_written_on_the_cluster():
    docs = render("company", site("remote", "remote", isolated="main"))
    for key in KEYS:
        same(docs[f"Cluster/{key}-pg"]["metadata"]["annotations"], {"bot-platform/isolated": "main"}, key)


def each_cluster_gets_its_own_token():
    docs = render("company", site("remote", "remote", promotionTokens=TOKENS))
    for key in KEYS:
        same(docs[f"Cluster/{key}-pg"]["spec"]["replica"]["promotionToken"], TOKENS[key], key)


def bad_topology_is_rejected():
    standby = "대기 데이터센터에는 postgres.replica.isolated와 promotionTokens를 두지 않음"
    rejects(site("remote", "main", isolated="main"), standby)
    rejects(site("remote", "main", promotionTokens=TOKENS), standby)
    rejects(site("remote", "remote", isolated="remote"), 'isolated "remote"는 상대 데이터센터 "main"여야 함')
    rejects(site("remote", "third"), 'primary "third"는 self "remote"나 peer "main"여야 함')
    same_name = site("remote", "remote")
    same_name["postgres"]["replica"]["peer"] = "remote"
    rejects(same_name, "self와 peer가 같음: remote")
    rejects(site("remote", "remote", promotionTokens={"runtime": "x"}), "at '/postgres/replica/promotionTokens'")
    rejects(site("remote", ""), "at '/postgres/replica/primary'")
    no_store = site("remote", "main")
    no_store["postgres"]["replica"]["peerStore"].update(endpointURL="", bucket="")
    rejects(no_store, "at '/postgres/replica/peerStore/endpointURL'", "at '/postgres/replica/peerStore/bucket'")
    # peer를 지우면 대기가 승격하므로 나머지 값이 남아 있으면 거부
    no_peer = site("remote", "main")
    no_peer["postgres"]["replica"]["peer"] = ""
    rejects(no_peer, "at '/postgres/replica/self'", "at '/postgres/replica/primary'")
    rejects({"workloads": {"enabled": False}}, "workloads.enabled=false는 대기 데이터센터에만 씀")
    rejects({"workloads": {"enabled": True}}, "at '/workloads/enabled'")


def promotion_guard_covers_the_namespace():
    for target in TARGETS:
        docs = render(target)
        policy = docs[f"ValidatingAdmissionPolicy/{GUARD}"]["spec"]
        same((policy["failurePolicy"], policy["matchConstraints"]["resourceRules"]),
             ("Fail", [{"apiGroups": ["postgresql.cnpg.io"], "apiVersions": ["*"],
                        "operations": ["UPDATE"], "resources": ["clusters"]}]), target)
        binding = docs[f"ValidatingAdmissionPolicyBinding/{GUARD}"]["spec"]
        same((binding["policyName"], binding["validationActions"], binding["matchResources"]),
             (GUARD, ["Deny"], {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "bot-platform"}}}),
             target)


def standby_alerts_on_every_cluster():
    alerts = "ConfigMap/bot-platform-postgres-replica-alerts"
    same(alerts in render("company", site("main", "main")), False, "주 데이터센터")
    text = render("company", STANDBY)[alerts]["data"]["postgres-replica.rules.yaml"]
    rules = json.loads(run(["yq", "-o=json", "."], input=text).stdout)["groups"][0]["rules"]
    same(sorted((r["alert"], r["labels"]["cluster"], r["labels"]["severity"]) for r in rules),
         sorted((a, f"{k}-pg", "page") for a in ("PostgresReplicaClusterStale", "PostgresReplicaClusterAgeMissing")
                for k in KEYS), "경보")


def heartbeat_age_is_readable_by_the_exporter():
    for key in KEYS:
        sql = render("company")[f"Cluster/{key}-pg"]["spec"]["bootstrap"]["initdb"]["postInitSQL"]
        for grant in ("GRANT USAGE ON SCHEMA ops TO pg_monitor", "GRANT SELECT ON ops.heartbeat TO pg_monitor"):
            same(grant in sql, True, f"{key}: {grant}")


def standby_can_be_restored_to_a_point_in_time():
    doc = render("company", STANDBY)["Cluster/runtime-pg"]
    out = run(["yq", "-o=json", "--from-file", "docs/runbooks/postgres-cnpg-restore.yq"], input=json.dumps(doc),
              env={**os.environ, "TARGET": "2026-12-23 09:41:00+09:00"})
    spec = json.loads(out.stdout)["spec"]
    same((spec["bootstrap"]["recovery"]["database"], spec["bootstrap"]["recovery"]["owner"], "replica" in spec),
         ("runtime", "runtime", False), "대기에서 만든 시점 복구 매니페스트")


TESTS = [
    one_site_has_no_replication, sites_replicate_through_each_others_store,
    peer_store_is_reachable_and_uses_its_own_credentials, standby_runs_postgres_only,
    migrations_wait_for_promotion,
    isolation_is_written_on_the_cluster, each_cluster_gets_its_own_token, bad_topology_is_rejected,
    promotion_guard_covers_the_namespace, standby_alerts_on_every_cluster,
    heartbeat_age_is_readable_by_the_exporter, standby_can_be_restored_to_a_point_in_time,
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
print(f"렌더링 {len(TESTS)}개 실행, {failed}개 실패")
sys.exit(1 if failed else 0)
PY
}

# compare_rows <응답한 행 파일> <승격한 쪽의 행 파일>: 뒤쪽에서 이어서 빠진 것만 허용. 중간이 비거나 모르는 행이 있으면 실패
compare_rows() {
  [ -s "$1" ] || { echo "응답한 행 기록이 비어 있음"; return 1; }
  [ -s "$2" ] || { echo "읽은 행이 없음"; return 1; }
  head -n "$(wc -l <"$2" | tr -d ' ')" "$1" | cmp -s - "$2" ||
    { echo "승격한 쪽의 행이 응답한 순서의 앞부분과 다름"; return 1; }
}

comparison_allows_only_a_missing_tail() {
  printf '%s\n' '1|100' '2|200' '3|300' >"$tmp/acked"
  printf '%s\n' '1|100' '2|200' >"$tmp/rows"
  compare_rows "$tmp/acked" "$tmp/rows" || return 1
  printf '%s\n' '1|100' '3|300' >"$tmp/rows"
  if compare_rows "$tmp/acked" "$tmp/rows" >/dev/null; then echo "중간에 빠진 행을 찾지 못함"; return 1; fi
  printf '%s\n' '1|100' '2|200' '3|300' '4|400' >"$tmp/rows"
  if compare_rows "$tmp/acked" "$tmp/rows" >/dev/null; then echo "모르는 행을 통과시킴"; return 1; fi
}

# 두 kind의 노드와 파드가 같은 커널 시계를 씀. 호스트 시계와는 다를 수 있음. main은 끝까지 켜 둠
now_ms() { docker exec "cnpg-replica-$$-main-control-plane" date +%s%3N; }
seconds() { awk -v ms="$1" 'BEGIN {printf "%.1f", ms / 1000}'; }

# at <데이터센터>: 뒤따르는 kubectl, helm의 대상
at() { kind_name=cnpg-replica-$$-$1 KUBECONFIG=$tmp/$1.kubeconfig; export KUBECONFIG; }

# sql <DB> <SQL>: at으로 고른 데이터센터의 주(대기면 designated primary) 인스턴스
sql() { k exec "$pg-1" -c postgres -- psql -qXAt -v ON_ERROR_STOP=1 -d "$1" -c "$2"; }
is_true() { [ "$(sql "$@" 2>/dev/null)" = t ]; }

# 데이터센터 밖의 백업 저장소. 데이터센터마다 버킷 하나를 쓰고 상대 버킷은 읽기만 함
start_store() {
  local ref site peer
  ref=$(yq '.images[] | select(.name == "seaweedfs") | .repository + ":" + .tag + "@" + .digest' versions.yaml)
  yq '{"images": [.images[] | select(.name == "seaweedfs")], "prerequisites": []}' versions.yaml >"$tmp/store.yaml"
  docker image inspect "$ref" >/dev/null 2>&1 || docker pull -q "$ref" >/dev/null ||
    local/preload.sh "$tmp/store.yaml" || return 1
  for site in main remote; do
    peer=$([ "$site" = main ] && echo remote || echo main)
    openssl rand -hex 16 >"$tmp/$site.key"
    site=$site peer=$peer key=$(cat "$tmp/$site.key") yq -n -o=json -I0 '{"name": strenv(site),
      "credentials": [{"accessKey": strenv(site), "secretKey": strenv(key)}],
      "actions": (["Read", "Write", "List", "Tagging"] | map(. + ":" + strenv(site))) +
        (["Read", "List"] | map(. + ":" + strenv(peer)))}'
  done | yq -p=json -o=json -I0 ea '[.] | {"identities": .}' >"$tmp/s3.json" || return 1

  store=cnpg-replica-$$-store
  docker create --name "$store" --network kind --entrypoint weed "$ref" server -dir=/data -ip.bind=0.0.0.0 \
    -volume.max=0 -master.volumeSizeLimitMB=1000 -filer -s3 -s3.port=8333 -s3.config=/s3.json >/dev/null &&
    docker cp -q "$tmp/s3.json" "$store:/s3.json" && docker start "$store" >/dev/null || return 1
  wait_until 60 "저장소 기동" docker exec "$store" curl -sSf -o /dev/null http://localhost:8888/ 2>/dev/null || return 1
  for site in main remote; do
    docker exec "$store" curl -sSf -o /dev/null -X POST "http://localhost:8888/buckets/$site/" || return 1
  done
  store_ip=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' "$store")
}

# create_site <데이터센터>: kind 클러스터와 1단계(운영자, 정책)
create_site() {
  at "$1"
  kinds+=("$kind_name")
  kind create cluster --name "$kind_name" --image "$node_image" --wait 180s || return 1
  [ -n "$store" ] || start_store || return 1
  preload_images cloudnative-pg plugin-barman-cloud plugin-barman-cloud-sidecar postgresql || return 1
  install_cert_manager || return 1
  kubectl create namespace "$ns" >/dev/null &&
    k create secret generic postgres-backup-s3 --from-literal=access-key="$1" \
      --from-file=secret-key=<(tr -d '\n' <"$tmp/$1.key") >/dev/null || return 1
  render_site "$1" main --set tags.data=false |
    yq 'select(.metadata.name | test("clickhouse|egress-|edge-") | not)' >"$tmp/operators.yaml" || return 1
  kubectl apply -n "$ns" --server-side -f "$tmp/operators.yaml" >/dev/null || return 1
  k rollout status deployment/bot-platform-cloudnative-pg --timeout=180s >/dev/null &&
    k rollout status deployment/bot-platform-plugin-barman-cloud --timeout=180s >/dev/null &&
    certificates_ready
}

# render_site <데이터센터> <주 데이터센터> [helm 인자...]
render_site() {
  local site=$1 primary=$2 peer
  shift 2
  peer=$([ "$site" = main ] && echo remote || echo main)
  site=$site peer=$peer primary=$primary url=http://$store_ip:8333 cidr=$store_ip/32 yq -n '
    .workloads.enabled = false |
    .postgres.backup = {"endpointURL": strenv(url), "bucket": strenv(site), "endpointCIDRs": [strenv(cidr)]} |
    .postgres.replica = {"self": strenv(site), "peer": strenv(peer), "primary": strenv(primary),
      "peerStore": {"endpointURL": strenv(url), "bucket": strenv(peer), "endpointCIDRs": [strenv(cidr)]}}' \
    >"$tmp/$site.yaml" || return 1
  helm template bot-platform "$chart" -n "$ns" -f values-local.yaml -f "$tmp/$site.yaml" "$@"
}

# apply_site <데이터센터> <주 데이터센터> [helm 인자...]: 클러스터 넷 가운데 runtime-pg만
apply_site() {
  at "$1"
  render_site "$@" >"$tmp/$1.rendered.yaml" || return 1
  yq "select((.metadata.name | test(\"^${pg}(-remote|-heartbeat)?\$\")) or .kind == \"ObjectStore\" or
    .metadata.name == \"postgres-heartbeat-metrics\")" "$tmp/$1.rendered.yaml" >"$tmp/$1.postgres.yaml"
  k apply -f "$tmp/$1.postgres.yaml"
}

backup_completed() {
  [ "$(k get backup -l "cnpg.io/scheduled-backup=$pg-remote" -o jsonpath='{.items[0].status.phase}')" = completed ]
}

main_site_archives_to_the_store() {
  create_site main || return 1
  wait_until 60 "Cluster 적용" apply_site main main >/dev/null || return 1
  k wait "cluster/$pg" --for=condition=Ready --timeout=300s || return 1
  wait_until 300 "첫 기본 백업" backup_completed || return 1
  sql "$db" "CREATE TABLE writes (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, at timestamptz DEFAULT clock_timestamp());
    ALTER TABLE writes OWNER TO $db; INSERT INTO writes DEFAULT VALUES"
}

# has_row <행 id>: at으로 고른 데이터센터에 그 행이 도착함
has_row() { is_true "$db" "SELECT EXISTS (SELECT FROM writes WHERE id = $1) AND pg_is_in_recovery()"; }

# replicates <주 데이터센터> <대기 데이터센터>: 주에 쓴 행이 저장소의 WAL만으로 대기에 도착함
replicates() {
  local id since
  at "$1"
  id=$(sql "$db" "INSERT INTO writes DEFAULT VALUES RETURNING id") || return 1
  since=$(now_ms)
  at "$2"
  wait_until 300 "$2에 행 ${id} 도착" has_row "$id" || return 1
  echo "$1에 쓴 행이 $(seconds $(($(now_ms) - since)))초 뒤 $2에 도착"
}

remote_site_follows_main() {
  create_site remote || return 1
  wait_until 60 "Cluster 적용" apply_site remote main >/dev/null || return 1
  k wait "cluster/$pg" --for=condition=Ready --timeout=600s || return 1
  replicates main remote || return 1
  # 스트리밍 접속 없이 WAL 파일로만 따라감
  is_true postgres "SELECT NOT EXISTS (TABLE pg_stat_wal_receiver)"
}

age_metric() {
  k exec "$pg-1" -c postgres -- bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/9187 && printf "GET /metrics HTTP/1.0\r\n\r\n" >&3 && cat <&3' |
    awk '$1 ~ /^cnpg_pg_heartbeat_age_seconds/ {printf "%d\n", $2}'
}
age_is() { local age; age=$(age_metric 2>/dev/null) && [ -n "$age" ] && test "$age" "$1" "$2"; }

standby_exports_its_age() {
  at remote
  wait_until 120 "대기의 나이 지표" age_is -le 300 || return 1
  echo "따라가는 동안 나이 $(age_metric)초"
}

# alert_state <fires|quiet> <경보> <지표 값, 없으면 _> <평가 시각>
alert_state() {
  mkdir -p "$tmp/rules"
  yq 'select(.metadata.name == "bot-platform-postgres-replica-alerts") | .data."postgres-replica.rules.yaml"' \
    "$tmp/remote.rendered.yaml" >"$tmp/rules/postgres-replica.rules.yaml"
  cat >"$tmp/rules/test.yaml" <<YAML
rule_files: [postgres-replica.rules.yaml]
evaluation_interval: 30s
tests:
  - interval: 30s
    input_series:
      - {series: 'cnpg_pg_heartbeat_age_seconds{namespace="$ns",pod="$pg-1"}', values: '$3x30'}
    promql_expr_test:
      - expr: count(ALERTS{alertname="$2",alertstate="firing",severity="page",cluster="$pg"}) or vector(0)
        eval_time: $4
        exp_samples: [{labels: '{}', value: $([ "$1" = fires ] && echo 1 || echo 0)}]
YAML
  promtool_test "$tmp/rules" || { echo "$2: 나이 $3, $4 뒤 $1 이어야 함"; return 1; }
}

alert_thresholds() {
  alert_state quiet PostgresReplicaClusterStale 300 5m &&
    alert_state fires PostgresReplicaClusterStale 301 1m &&
    alert_state quiet PostgresReplicaClusterAgeMissing 10 10m &&
    alert_state quiet PostgresReplicaClusterAgeMissing _ 4m &&
    alert_state fires PostgresReplicaClusterAgeMissing _ 6m
}

# refused <설명> <명령...>: 승격 거부 정책이 막고 대기로 남아 있어야 함
refused() {
  local what=$1
  shift
  if "$@" >"$tmp/out" 2>&1; then echo "승격이 거부되지 않음: $what"; return 1; fi
  grep -qF '승격 거부: 주 데이터센터 main의 격리를 확인하지 않음' "$tmp/out" || { echo "$what:"; cat "$tmp/out"; return 1; }
  is_true postgres "SELECT pg_is_in_recovery()" || { echo "거부했지만 승격됨: $what"; return 1; }
}

promotion_without_isolation_is_refused() {
  local isolated='"metadata": {"annotations": {"bot-platform/isolated": "remote"}}'
  at remote
  refused "차트 값만 바꿈" apply_site remote remote &&
    refused "다른 이름의 격리 확인" k patch cluster "$pg" --type=merge -p "{$isolated, \"spec\": {\"replica\": {\"primary\": \"remote\"}}}" &&
    refused "replica 절 삭제" k patch cluster "$pg" --type=json -p '[{"op": "remove", "path": "/spec/replica"}]' &&
    refused "자기 이름을 주 데이터센터로" k patch cluster "$pg" --type=merge -p '{"spec": {"replica": {"self": "main"}}}' &&
    refused "enabled로 끔" k patch cluster "$pg" --type=merge -p '{"spec": {"replica": {"enabled": false, "primary": null, "self": null}}}' ||
    return 1
  # 승격이 아닌 변경은 그대로 받음
  k annotate cluster "$pg" test=1 >/dev/null
}

check_finds_a_living_primary() {
  at remote
  if docs/runbooks/postgres-dr-check.sh "kind-$kind_name" runtime >"$tmp/out" 2>&1; then
    echo "주 데이터센터가 쓰는 동안 확인이 통과함"; cat "$tmp/out"; return 1
  fi
  grep -qF "$pg: WAL이 계속 도착함" "$tmp/out" || { cat "$tmp/out"; return 1; }
}

demoted() { [ -n "$(k get cluster "$pg" -o jsonpath='{.status.demotionToken}')" ]; }

# 새 주 데이터센터의 앱 역할로 rw 서비스에 쓰는지까지 봄
writable() {
  is_true postgres "SELECT NOT pg_is_in_recovery() AND at > to_timestamp($1 / 1000.0) FROM ops.heartbeat"
}

archives_new_timeline() {
  is_true postgres "SELECT left(last_archived_wal, 8) = lpad(upper(to_hex(timeline_id)), 8, '0')
    FROM pg_stat_archiver, pg_control_checkpoint()"
}

planned_switchover_loses_nothing() {
  local token since
  at main
  sql "$db" "INSERT INTO writes SELECT FROM generate_series(1, 200)" || return 1
  since=$(now_ms)
  apply_site main remote >/dev/null || return 1
  wait_until 300 "main의 강등 토큰" demoted || return 1
  token=$(k get cluster "$pg" -o jsonpath='{.status.demotionToken}')
  echo "토큰까지 $(seconds $(($(now_ms) - since)))초"
  wait_until 180 "main이 읽기 전용으로 다시 뜸" is_true postgres "SELECT pg_is_in_recovery()" || return 1
  sql "$db" "SELECT id FROM writes ORDER BY id" >"$tmp/before" || return 1

  token=$token yq -n '.postgres.replica.promotionTokens = ({"runtime": 1, "ontology": 1, "temporal": 1, "langfuse": 1} |
    map_values(strenv(token)))' >"$tmp/tokens.yaml"
  apply_site remote remote -f "$tmp/tokens.yaml" >/dev/null || return 1
  wait_until 600 "remote의 쓰기" writable "$since" || return 1
  echo "강등부터 remote의 쓰기까지 $(seconds $(($(now_ms) - since)))초"
  sql "$db" "SELECT id FROM writes ORDER BY id" >"$tmp/after" || return 1
  [ "$(wc -l <"$tmp/before")" -gt 200 ] || { echo "대조할 행이 모자람"; return 1; }
  diff "$tmp/before" "$tmp/after" || { echo "계획된 전환에서 행이 달라짐"; return 1; }
  # 옛 주 데이터센터는 다시 만들지 않고 따라옴
  replicates remote main || return 1
  at remote
  wait_until 300 "remote의 새 타임라인 아카이브" archives_new_timeline
}

# remote에 이어서 쓰고 응답받은 행만 기록. remote가 꺼지면 끝남
write_until_lost() {
  local row
  : >"$tmp/acked"
  while row=$(sql "$db" "INSERT INTO writes DEFAULT VALUES RETURNING id, floor(extract(epoch FROM at) * 1000)" 2>/dev/null); do
    echo "$row" >>"$tmp/acked"
  done
}

site_loss_stays_within_objectives() {
  local killed last kept lost recovered first
  at remote
  write_until_lost &
  writer=$!
  # 저장소에 도착한 구간과 도착하지 못한 구간이 모두 생기게 아카이브 간격보다 오래 씀
  sleep 150
  killed=$(now_ms)
  docker kill "$kind_name-control-plane" >/dev/null || return 1
  wait "$writer"
  writer=
  last=$(tail -n 1 "$tmp/acked")

  at main
  docs/runbooks/postgres-dr-check.sh "kind-$kind_name" runtime || return 1
  age_is -ge 120 || { echo "주 데이터센터를 잃었는데 나이 지표가 $(age_metric)초"; return 1; }
  apply_site main main --set postgres.replica.isolated=remote >/dev/null || return 1
  wait_until 600 "main의 쓰기" writable "$killed" || return 1
  recovered=$(($(now_ms) - killed))

  first=$(head -n 1 "$tmp/acked")
  sql "$db" "SELECT id, floor(extract(epoch FROM at) * 1000) FROM writes WHERE id >= ${first%|*} ORDER BY id" >"$tmp/rows" || return 1
  compare_rows "$tmp/acked" "$tmp/rows" || return 1
  kept=$(tail -n 1 "$tmp/rows")
  lost=$((${last#*|} - ${kept#*|}))
  echo "remote를 끈 때부터 main의 쓰기까지 $(seconds "$recovered")초(확인 2분 포함), 잃은 구간 $(seconds "$lost")초," \
    "응답한 $(wc -l <"$tmp/acked" | tr -d ' ')건 가운데 $(($(wc -l <"$tmp/acked") - $(wc -l <"$tmp/rows")))건"
  [ "$lost" -le "$rpo_ms" ] || { echo "잃은 구간이 RPO 5분을 넘음"; return 1; }
  [ "$recovered" -le "$rto_ms" ] || { echo "전환이 RTO 4시간을 넘음"; return 1; }
  wait_until 300 "main의 새 타임라인 아카이브" archives_new_timeline
}

diagnose() {
  local site
  for site in main remote; do
    [ -f "$tmp/$site.kubeconfig" ] || continue
    echo "--- 진단: $site"
    at "$site"
    k get cluster,backup,pods,jobs -o wide --request-timeout=10s || continue
    k get cluster "$pg" -o yaml | yq '{"spec": .spec.replica, "status": .status}'
    k get events --sort-by=.lastTimestamp | tail -n 30
    k logs -l app.kubernetes.io/name=cloudnative-pg --tail=30
    k logs -l "cnpg.io/cluster=$pg" --all-containers --prefix --tail=40
    k logs -l "app.kubernetes.io/name=$pg-heartbeat" --tail=10
  done
  [ -z "$store" ] || docker logs --tail 20 "$store"
}

run=0
# 앞 단계가 남긴 상태를 다음 단계가 쓰므로 실패하면 멈춤
step() {
  run=$((run + 1))
  if "$@"; then
    echo "ok $1 (${SECONDS}초)"
  else
    echo "FAIL $1"
    [ ${#kinds[@]} -eq 0 ] || diagnose
    exit 1
  fi
}

step render_checks
step comparison_allows_only_a_missing_tail
if [ "$mode" = render ]; then
  echo "${run}개 실행, 0개 실패. 클러스터 테스트는 돌리지 않음(render)"
  exit 0
fi
step main_site_archives_to_the_store
step remote_site_follows_main
step standby_exports_its_age
step alert_thresholds
step promotion_without_isolation_is_refused
step check_finds_a_living_primary
step planned_switchover_loses_nothing
step site_loss_stays_within_objectives
echo "${run}개 실행, 0개 실패"
