#!/usr/bin/env bash
# CloudNativePG 클러스터 템플릿의 렌더링 검사와 kind 장애 조치 테스트
# 사용법: tests/cnpg-failover.sh [render]
#   인자 없음: 전부. 노드 4개(제어부 1, 워커 3)짜리 kind 클러스터를 만들고 끝나면 지움
#   render: 클러스터가 필요 없는 검사만
# 값과 이유: docs/design/postgres.md 「CloudNativePG 클러스터 값」
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
ns=bot-platform
pg=runtime-pg
db=runtime
# 서버 장애 RTO(ADR-0004)
rto_ms=120000
# 장애 전에 쌓아 둘 확인된 커밋
min_commits=100
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5

mode=${1:-all}
case "$mode" in
  all) tools="helm yq python3 kind kubectl docker crane" ;;
  render) tools="helm yq python3" ;;
  *) echo "사용법: tests/cnpg-failover.sh [render]" >&2; exit 2 ;;
esac
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

tmp=$(mktemp -d)
kind_name=
# shellcheck disable=SC2329 # trap이 부름
cleanup() {
  [ -z "$kind_name" ] || kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig"
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

render_checks() {
  PYTHONUTF8=1 python3 - <<'PY'
import copy
import json
import re
import subprocess
import sys

CHART = "charts/bot-platform"
TARGETS = {
    "company": ["-f", "values-company.yaml", "-f", "tests/fixtures/values/company-site.yaml"],
    "local": ["-f", "values-local.yaml"],
}
MIB = {"Mi": 1, "Gi": 1024, "Ti": 1024 * 1024}


def check(ok, message):
    if not ok:
        raise AssertionError(message)


def same(got, want, where):
    check(got == want, f"{where}: 기대 {want}, 실제 {got}")


def output(args, **kwargs):
    out = subprocess.run(args, capture_output=True, text=True, **kwargs)
    check(out.returncode == 0, out.stderr)
    return out.stdout


def load(path):
    return json.loads(output(["yq", "-o=json", ".", path]))


def render(target):
    text = output(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *TARGETS[target]])
    docs = [json.loads(line) for line in output(["yq", "-o=json", "-I0", "."], input=text).splitlines()]
    return [d for d in docs if d]


DOCS = {target: render(target) for target in TARGETS}


def clusters(target):
    found = {d["metadata"]["name"]: d["spec"] for d in DOCS[target] if d["kind"] == "Cluster"
             and d["apiVersion"].startswith("postgresql.cnpg.io/")}
    same(sorted(found), ["langfuse-pg", "ontology-pg", "runtime-pg", "temporal-pg"], f"{target} 클러스터")
    return found


def every():
    return [(f"{t}/{name}", name, spec) for t in TARGETS for name, spec in clusters(t).items()]


def sizes_come_from_values():
    for target, args in TARGETS.items():
        values, storage_class = load(args[1])["postgres"], load(args[-1])["postgres"]["storageClass"]
        for name, spec in clusters(target).items():
            want = values["clusters"][name.removesuffix("-pg")]
            where = f"{target}/{name}"
            same(spec["instances"], want["instances"], where)
            same(spec["storage"], {"storageClass": storage_class, "size": want["storageSize"]}, where)
            same(spec["walStorage"], {"storageClass": storage_class, "size": want["walStorageSize"]}, where)
            same(spec["resources"], want["resources"], where)


def company_commits_wait_for_a_standby():
    for name, spec in clusters("company").items():
        same(spec["instances"], 3, name)
        same(spec["postgresql"].get("synchronous"),
             {"method": "any", "number": 1, "dataDurability": "required", "failoverQuorum": True}, name)


def local_single_instance_has_no_synchronous():
    # CNPG는 number가 인스턴스 수 이상인 Cluster를 거부함
    for name, spec in clusters("local").items():
        same(spec["instances"], 1, name)
        check("synchronous" not in spec["postgresql"], f"{name}: 1인스턴스에 synchronous가 있음")


def instances_never_share_a_node():
    for where, _, spec in every():
        got = {k: spec["affinity"].get(k) for k in ("enablePodAntiAffinity", "podAntiAffinityType", "topologyKey")}
        same(got, {"enablePodAntiAffinity": True, "podAntiAffinityType": "required",
                   "topologyKey": "kubernetes.io/hostname"}, where)


def instances_spread_over_zones():
    for where, name, spec in every():
        same(spec["affinity"].get("additionalPodAntiAffinity"), {
            "preferredDuringSchedulingIgnoredDuringExecution": [{
                "weight": 100,
                "podAffinityTerm": {
                    "topologyKey": "topology.kubernetes.io/zone",
                    "labelSelector": {"matchLabels": {"cnpg.io/cluster": name}},
                },
            }],
        }, where)


def disruption_budget_only_with_standbys():
    for where, _, spec in every():
        same(spec["enablePDB"], spec["instances"] > 1, where)


def delays_are_fixed():
    for where, _, spec in every():
        same([spec[k] for k in ("failoverDelay", "switchoverDelay", "stopDelay")], [0, 120, 120], where)


def slots_keep_at_most_half_of_wal_volume():
    for where, _, spec in every():
        number, unit = re.fullmatch(r"(\d+)(\w+)", spec["walStorage"]["size"]).groups()
        same(spec["postgresql"]["parameters"]["max_slot_wal_keep_size"],
             f"{int(number) * MIB[unit] // 2}MB", where)


def clients_point_at_rendered_clusters():
    values = load(f"{CHART}/values.yaml")
    sql = [d["sql"] for d in values["temporal"]["server"]["config"]["persistence"]["datastores"].values()]
    langfuse = values["langfuse"]["postgresql"]
    clients = [(s["connectAddr"].removesuffix(":5432"), s["existingSecret"], s["user"], s["databaseName"])
               for s in sql]
    clients.append((langfuse["host"], langfuse["auth"]["existingSecret"],
                    langfuse["auth"]["username"], langfuse["auth"]["database"]))
    for target in TARGETS:
        # (rw 서비스, 앱 Secret, 소유 역할, DB)
        served = {(f"{n}-rw", f"{n}-app", s["bootstrap"]["initdb"]["owner"], s["bootstrap"]["initdb"]["database"])
                  for n, s in clusters(target).items()}
        for doc in DOCS[target]:
            if doc["kind"] == "Database" and doc["apiVersion"].startswith("postgresql.cnpg.io/"):
                s = doc["spec"]
                n = s["cluster"]["name"]
                served.add((f"{n}-rw", f"{n}-app", s["owner"], s["name"]))
        missing = [c for c in clients if c not in served]
        check(not missing, f"{target}: 클러스터 템플릿이 만들지 않는 접속 대상: {missing}")


def operators_run_on_different_nodes():
    found = [d for d in DOCS["company"] if d["kind"] == "Deployment"
             and d["spec"]["template"]["metadata"]["labels"].get("app.kubernetes.io/name") == "cloudnative-pg"]
    same(len(found), 1, "CNPG 운영자 Deployment 수")
    spec = found[0]["spec"]
    same(spec["replicas"], 2, "CNPG 운영자 레플리카")
    same(spec["template"]["spec"].get("topologySpreadConstraints"), [{
        "maxSkew": 1, "topologyKey": "kubernetes.io/hostname", "whenUnsatisfiable": "DoNotSchedule",
        "labelSelector": {"matchLabels": {"app.kubernetes.io/name": "cloudnative-pg"}},
    }], "CNPG 운영자 분산")


def checks_report_bad_specs():
    """렌더링 결과 하나를 잘못된 값으로 바꿔 넣고 해당 검사가 보고하는지 확인"""
    global DOCS
    good = DOCS
    preferred_zone = "preferredDuringSchedulingIgnoredDuringExecution"
    cases = [
        ("dataDurability preferred", company_commits_wait_for_a_standby,
         lambda s: s["postgresql"]["synchronous"].update(dataDurability="preferred")),
        ("dataDurability 없음", company_commits_wait_for_a_standby,
         lambda s: s["postgresql"]["synchronous"].pop("dataDurability")),
        ("영역 규칙 없음", instances_spread_over_zones,
         lambda s: s["affinity"].pop("additionalPodAntiAffinity")),
        ("다른 클러스터의 영역 규칙", instances_spread_over_zones,
         lambda s: s["affinity"]["additionalPodAntiAffinity"][preferred_zone][0]["podAffinityTerm"]
         ["labelSelector"]["matchLabels"].update({"cnpg.io/cluster": "other-pg"})),
    ]
    for label, test, change in cases:
        DOCS = copy.deepcopy(good)
        try:
            change(clusters("company")["temporal-pg"])
            try:
                test()
            except AssertionError as e:
                check("temporal-pg" in str(e), f"{label}: 다른 이유로 실패함: {e}")
            else:
                raise AssertionError(f"{label}: {test.__name__}이 통과함")
        finally:
            DOCS = good


TESTS = [
    sizes_come_from_values, company_commits_wait_for_a_standby, local_single_instance_has_no_synchronous,
    instances_never_share_a_node, instances_spread_over_zones, disruption_budget_only_with_standbys,
    delays_are_fixed, slots_keep_at_most_half_of_wal_volume, clients_point_at_rendered_clusters,
    operators_run_on_different_nodes, checks_report_bad_specs,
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

# compare_commits <확인된 커밋 파일> <행 파일>: 확인됐는데 행이 없는 id가 하나라도 있으면 실패
compare_commits() {
  local lost
  [ -s "$1" ] || { echo "확인된 커밋 기록이 비어 있음"; return 1; }
  [ -s "$2" ] || { echo "읽은 행이 없음"; return 1; }
  lost=$(comm -23 <(cut -d' ' -f1 "$1" | LC_ALL=C sort -u) <(LC_ALL=C sort -u "$2")) || return 1
  if [ -n "$lost" ]; then
    echo "확인된 커밋 유실 $(wc -l <<<"$lost" | tr -d ' ')건: $(head -n 5 <<<"$lost" | tr '\n' ' ')"
    return 1
  fi
}

comparison_reports_lost_commit() {
  printf '%s\n' '1-1 100' '1-2 200' >"$tmp/confirmed"
  printf '%s\n' 1-1 1-2 1-3 >"$tmp/rows"
  compare_commits "$tmp/confirmed" "$tmp/rows" || return 1
  printf '%s\n' 1-1 1-3 >"$tmp/rows"
  if compare_commits "$tmp/confirmed" "$tmp/rows" >"$tmp/out"; then echo "빠진 행을 찾지 못함"; return 1; fi
  grep -qF '유실 1건: 1-2' "$tmp/out" || { cat "$tmp/out"; return 1; }
  : >"$tmp/rows"
  if compare_commits "$tmp/confirmed" "$tmp/rows" >"$tmp/out"; then echo "빈 행 목록을 통과시킴"; return 1; fi
}

k() { kubectl -n "$ns" "$@"; }

# wait_until <초> <설명> <명령...>
wait_until() {
  local limit=$1 what=$2 start=$SECONDS
  shift 2
  until "$@"; do
    [ $((SECONDS - start)) -lt "$limit" ] || { echo "${limit}초 안에 끝나지 않음: ${what}"; return 1; }
    sleep 1
  done
}

# 노드 컨테이너와 파드가 같은 커널 시계를 씀. 호스트 시계와는 다를 수 있음
now_ms() { docker exec "${kind_name}-control-plane" date +%s%3N; }
status() { k get cluster "$pg" -o jsonpath="{.status.$1}"; }
node_of() { k get pod "$1" -o jsonpath='{.spec.nodeName}'; }
sql() { k exec "$1" -c postgres -- psql -qXAt -v ON_ERROR_STOP=1 -d "$db" -c "$2"; }

# 스트리밍 대기 둘까지 봐야 다음 장애에서 승격할 정족수가 있음
healthy() {
  local primary
  [ "$(status readyInstances)" = 3 ] || return 1
  primary=$(status currentPrimary)
  [ -n "$primary" ] && [ "$primary" = "$(status targetPrimary)" ] || return 1
  [ "$(sql "$primary" "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND sync_state = 'quorum'" \
    2>/dev/null)" = 2 ]
}

create_cluster() {
  local operator
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=cnpg-failover-$$
  {
    printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - role: control-plane\n'
    printf '  - {role: worker, labels: {topology.kubernetes.io/zone: %s}}\n' a b c
  } >"$tmp/kind.yaml"
  kind create cluster --name "$kind_name" --image "$node_image" --config "$tmp/kind.yaml" --wait 180s || return 1

  yq '{"images": [.images[] | select(.name == "cloudnative-pg" or .name == "postgresql")],
    "prerequisites": .prerequisites}' versions.yaml >"$tmp/images.yaml"
  local/preload.sh --kind "$kind_name" "$tmp/images.yaml" || return 1

  # 서버와 복제 인증서를 cert-manager가 발급함
  helm install cert-manager oci://quay.io/jetstack/charts/cert-manager \
    --version "$(yq '.prerequisites[] | select(.name == "cert-manager") | .version' versions.yaml)" \
    -n cert-manager --create-namespace -f charts/cert-manager-values.yaml --wait --timeout 300s >/dev/null || return 1
  kubectl apply -f compose/tls/clusterissuer-local.yaml >/dev/null || return 1

  operator=$(yq '.dependencies[] | select(.name == "cloudnative-pg") | "cloudnative-pg-" + .version + ".tgz"' \
    "$chart/Chart.yaml")
  yq '.["cloudnative-pg"]' "$chart/values.yaml" >"$tmp/operator.yaml"
  yq '.["cloudnative-pg"]' values-company.yaml >"$tmp/operator-company.yaml"
  helm install cnpg "$chart/charts/$operator" -n "$ns" --create-namespace \
    -f "$tmp/operator.yaml" -f "$tmp/operator-company.yaml" --wait --timeout 180s >/dev/null || return 1

  # 인스턴스 수와 복제 설정은 사내 값 그대로, 디스크와 자원만 kind에 맞춤
  helm template bot-platform "$chart" -n "$ns" --set tls.clusterIssuer=local-ca \
    -f values-company.yaml -f tests/fixtures/values/company-site.yaml \
    --set "postgres.storageClass=standard,postgres.clusters.$db.storageSize=1Gi,postgres.clusters.$db.walStorageSize=1Gi" \
    --set "postgres.clusters.$db.resources.requests.cpu=100m,postgres.clusters.$db.resources.requests.memory=256Mi" \
    --set "postgres.clusters.$db.resources.limits.cpu=1000m,postgres.clusters.$db.resources.limits.memory=512Mi" |
    pg=$pg yq 'select((.kind == "Cluster" and .metadata.name == strenv(pg)) or
      ((.kind == "Certificate" or .kind == "Issuer") and
        (.metadata.name | test("^(pg-selfsigned|" + strenv(pg) + "-.*)$"))))' >"$tmp/cluster.yaml" || return 1
  wait_until 60 "Cluster 적용" k apply -f "$tmp/cluster.yaml" || return 1
  wait_until 600 "3인스턴스 준비" healthy || return 1
  sql "$(status currentPrimary)" "CREATE TABLE commits (id text PRIMARY KEY); GRANT ALL ON commits TO $db"
}

# 응답을 받은 INSERT만 id와 시각을 적음. 주 노드와 함께 끊기지 않게 제어부 노드에 둠.
# statement_timeout을 걸면 동기 대기가 취소되면서 복제 안 된 커밋이 성공으로 돌아오므로 프로세스를 끊음
start_writer() {
  local image
  image=$(yq 'select(.kind == "Cluster") | .spec.imageName' "$tmp/cluster.yaml")
  k apply -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata:
  name: writer
spec:
  nodeName: ${kind_name}-control-plane
  terminationGracePeriodSeconds: 0
  containers:
    - name: writer
      image: ${image}
      env:
        - {name: PGHOST, value: ${pg}-rw}
        - {name: PGDATABASE, value: ${db}}
        - {name: PGUSER, value: ${db}}
        - {name: PGCONNECT_TIMEOUT, value: "2"}
        - name: PGPASSWORD
          valueFrom: {secretKeyRef: {name: ${pg}-app, key: password}}
      command:
        - bash
        - -c
        - |
          write() {
            local i=0
            while :; do
              i=\$((i + 1))
              if timeout 5 psql -qX -v ON_ERROR_STOP=1 -c "INSERT INTO commits VALUES ('\$1-\$i')" 2>/dev/null; then
                echo "\$1-\$i \$(date +%s%3N)" >>/tmp/confirmed.\$1
              fi
              sleep 0.05
            done
          }
          for w in 1 2 3 4; do write \$w & done
          wait
YAML
  k wait --for=condition=Ready pod/writer --timeout=60s >/dev/null || return 1
  wait_until 120 "확인된 커밋 ${min_commits}건" enough_commits
}

enough_commits() {
  confirmed "$tmp/now" 2>/dev/null && [ "$(wc -l <"$tmp/now")" -ge "$min_commits" ]
}

confirmed() { k exec writer -- sh -c 'cat /tmp/confirmed.*' >"$1"; }

# confirmed_after <시각 ms>: 그 뒤에 확인된 커밋이 있는지
confirmed_after() {
  confirmed "$tmp/now" 2>/dev/null && awk -v t="$1" '$2 > t {found = 1} END {exit !found}' "$tmp/now"
}

# 확인 기록을 먼저 읽고 행을 나중에 읽음. 그 사이에 늘어난 행은 유실 판정에 영향이 없음
verify_commits() {
  confirmed "$tmp/confirmed" || return 1
  sql "$1" "SELECT id FROM commits" >"$tmp/rows" || return 1
  compare_commits "$tmp/confirmed" "$tmp/rows"
}

promoted_from() {
  local now
  now=$(status currentPrimary)
  [ -n "$now" ] && [ "$now" != "$1" ]
}

# timeline <장애 시각 ms>: 장애 뒤 승격에 관여한 이벤트와 경과 초. 이벤트 시각은 초 단위
timeline() {
  kubectl get events -A -o json >"$tmp/events" || return 1
  python3 - "$1" "$tmp/events" <<'PY'
import datetime
import json
import sys

fault = int(sys.argv[1]) / 1000
reasons = {"NodeNotReady", "LeaderElection", "PrimaryStatusCheckFailed", "FailingOver", "FailoverTarget"}
with open(sys.argv[2], encoding="utf-8") as f:
    events = json.load(f)["items"]
rows = set()
for e in events:
    if e["reason"] not in reasons:
        continue
    stamp = e.get("firstTimestamp") or e.get("eventTime") or e["metadata"]["creationTimestamp"]
    after = datetime.datetime.fromisoformat(stamp).timestamp() - fault
    if after >= -1:
        rows.add((round(after), e["reason"], e["involvedObject"]["name"]))
for after, reason, name in sorted(rows):
    print(f"  +{after}초 {reason} {name}")
PY
}

# after_fault <이름> <옛 주 서버> <장애 시각 ms>: 승격, 쓰기 재개, 유실 대조
after_fault() {
  local name=$1 old=$2 fault=$3 new promoted resumed before count
  wait_until 240 "승격" promoted_from "$old" || return 1
  new=$(status currentPrimary)
  promoted=$(python3 -c \
    'import datetime, sys; print(int(datetime.datetime.fromisoformat(sys.argv[1]).timestamp() * 1000))' \
    "$(status currentPrimaryTimestamp)") || return 1
  wait_until 60 "쓰기 재개" confirmed_after "$promoted" || return 1
  [ "$(sql "$new" 'SELECT pg_is_in_recovery()')" = f ] || { echo "${new}가 복구 모드임"; return 1; }
  verify_commits "$new" || return 1

  before=$(awk -v t="$fault" '$2 <= t' "$tmp/confirmed" | wc -l | tr -d ' ')
  count=$(wc -l <"$tmp/confirmed" | tr -d ' ')
  [ "$before" -ge "$min_commits" ] || { echo "장애 전에 확인된 커밋이 ${before}건뿐임"; return 1; }
  resumed=$(awk -v t="$promoted" '$2 > t {print $2}' "$tmp/confirmed" | sort -n | head -n 1)
  echo "측정 ${name}: ${old} -> ${new}, 승격 $((promoted - fault))ms, 쓰기 재개 $((resumed - fault))ms," \
    "확인된 커밋 ${count}건(장애 전 ${before}건) 유실 0건"
  timeline "$fault" || return 1
  [ $((resumed - fault)) -le "$rto_ms" ] || { echo "쓰기 재개가 목표 ${rto_ms}ms를 넘음"; return 1; }
}

rejoined() {
  wait_until 420 "옛 주 서버 $1의 재합류" healthy || return 1
  verify_commits "$(status currentPrimary)"
}

commit_waits_without_standby() {
  local primary standbys rc
  primary=$(status currentPrimary)
  standbys=$(k get pods -l "cnpg.io/cluster=$pg,cnpg.io/podRole=instance" -o json |
    primary=$primary yq -p=json -o=json -I0 '[.items[].metadata.name | select(. != strenv(primary))]')
  k annotate cluster "$pg" "cnpg.io/fencedInstances=$standbys" >/dev/null || return 1
  wait_until 180 "대기 서버 둘 정지" only_primary_ready || return 1
  # 운영자가 preferred라면 synchronous_standby_names를 비울 시간
  sleep 15
  k exec "$primary" -c postgres -- \
    timeout 8 psql -qX -v ON_ERROR_STOP=1 -d "$db" -c "INSERT INTO commits VALUES ('no-standby')"
  rc=$?
  k annotate cluster "$pg" cnpg.io/fencedInstances- >/dev/null || return 1
  [ "$rc" = 124 ] || { echo "대기 서버 없이 INSERT가 종료 코드 ${rc}로 끝남. 기다려야 함"; return 1; }
  wait_until 300 "대기 서버 복귀" healthy
}

only_primary_ready() {
  [ "$(status readyInstances)" = 1 ] &&
    [ "$(sql "$(status currentPrimary)" 'SELECT count(*) FROM pg_stat_replication')" = 0 ]
}

primary_pod_delete_promotes_without_loss() {
  local old fault
  old=$(status currentPrimary)
  fault=$(now_ms) || return 1
  k delete pod "$old" --grace-period=1 --wait=false >/dev/null || return 1
  after_fault "주 파드 삭제" "$old" "$fault" && rejoined "$old"
}

node_ready() {
  [ "$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]
}

# net <-I|-D> <노드>: 노드와 그 안 파드의 바깥 통신을 막거나 풂. docker exec는 계속 됨.
# kind 네트워크에는 IPv6 주소도 있어 IPv4만 막으면 kubelet이 API 서버에 계속 닿음
net() {
  local ipt
  for ipt in iptables ip6tables; do
    docker exec "$2" "$ipt" -w -t raw "$1" PREROUTING -i eth0 -j DROP &&
      docker exec "$2" "$ipt" -w -t mangle "$1" POSTROUTING -o eth0 -j DROP || return 1
  done
}

primary_node_isolation_promotes_without_loss() {
  local old node fault
  old=$(status currentPrimary)
  node=$(node_of "$old")
  echo "주 노드 ${node}, 운영자 노드 $(k get pods -l app.kubernetes.io/name=cloudnative-pg \
    -o jsonpath='{.items[*].spec.nodeName}')"
  fault=$(now_ms) || return 1
  net -I "$node" || return 1
  after_fault "주 노드 차단" "$old" "$fault" || return 1
  if node_ready "$node"; then echo "${node}가 Ready라 차단되지 않았음"; return 1; fi
  net -D "$node" || return 1
  wait_until 120 "${node} 복귀" node_ready "$node" || return 1
  rejoined "$old"
}

live_comparison_catches_deleted_row() {
  local primary id
  primary=$(status currentPrimary)
  confirmed "$tmp/confirmed" || return 1
  id=$(head -n 1 "$tmp/confirmed" | cut -d' ' -f1)
  sql "$primary" "DELETE FROM commits WHERE id = '$id'" || return 1
  if verify_commits "$primary" >"$tmp/out"; then echo "지운 행 ${id}을 찾지 못함"; return 1; fi
  grep -qF "유실 1건: $id" "$tmp/out" || { cat "$tmp/out"; return 1; }
}

diagnose() {
  echo "--- 진단"
  kubectl get nodes
  k get cluster,pods -o wide
  k get failoverquorum "$pg" -o yaml
  k get events --sort-by=.lastTimestamp | tail -n 40
  k logs -l app.kubernetes.io/name=cloudnative-pg --prefix --tail=40
}

run=0
# 앞 단계가 남긴 클러스터 상태를 다음 단계가 쓰므로 실패하면 멈춤
step() {
  run=$((run + 1))
  if "$@"; then
    echo "ok $1"
  else
    echo "FAIL $1"
    [ -z "$kind_name" ] || diagnose
    exit 1
  fi
}

step render_checks
step comparison_reports_lost_commit
if [ "$mode" = render ]; then
  echo "${run}개 실행, 0개 실패. 클러스터 테스트는 돌리지 않음(render)"
  exit 0
fi
step create_cluster
# 동기 대기에 걸린 연결은 클라이언트가 끊겨도 남으므로 쓰기 파드보다 먼저 실행
step commit_waits_without_standby
step start_writer
step primary_pod_delete_promotes_without_loss
step primary_node_isolation_promotes_without_loss
step live_comparison_catches_deleted_row
echo "${run}개 실행, 0개 실패"
