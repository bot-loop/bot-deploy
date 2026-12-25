#!/usr/bin/env bash
# docs/runbooks/temporal-upgrade.sh를 kind에서 리허설. 절차와 결과는 docs/runbooks/temporal-upgrade.md
# 사용법: tests/temporal-upgrade.sh [static]
#   인자 없음  전부. 노드 4개짜리 클러스터에서 앞 마이너를 띄우고 워크플로를 돌리는 채로 올림
#   static     클러스터가 필요 없는 검사만
# Compose의 리허설은 tests/compose-upgrade.sh. 올리기 전의 버전도 그 파일의 server_first, tools_first를 씀
# 만든 클러스터는 끝날 때 지움. 테스트 함수는 run이 이름으로 부름
# 작은따옴표 안의 $는 컨테이너의 셸이 풂. A && B || { 실패 }는 둘 중 하나라도 실패하면 실패
# shellcheck disable=SC2015,SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh
# shellcheck source=tests/lib/cnpg-backup.sh
. tests/lib/cnpg-backup.sh

mode=${1:-all}
case $mode in
  all) need docker helm yq python3 go openssl kind kubectl crane ;;
  static) need helm yq ;;
  *) echo "사용법: tests/temporal-upgrade.sh [static]" >&2; exit 2 ;;
esac
chart=charts/bot-platform
while read -r archive; do
  [ -f "$chart/charts/$archive" ] || { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")

ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# 노드를 비울 때와 같은 상한(docs/design/temporal.md 「노드 비우기 측정」)
gap_limit_ms=60000
servers=(frontend history matching worker)
deployments=("${servers[@]}" admintools)
none=sha256:$(printf '0%.0s' {1..64})

image() { n=$1 yq '.images[] | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
first() { sed -n "s/^$1=//p" tests/compose-upgrade.sh; }
server_first=$(first server_first)
tools_first=$(first tools_first)
server_next=$(image server)
tools_next=$(image admin-tools)
version() { local v=${1%@*}; v=${v##*:}; echo "${v%%-*}"; }
old=$(version "$server_first")
new=$(version "$server_next")
IFS=. read -r major minor _ <<<"$old"

mkdir -p out
tmp=$(mktemp -d "$PWD/out/temporal-upgrade.XXXXXX")
kind_name=
cleanup() {
  [ -z "$kind_name" ] || kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig" >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- 클러스터가 필요 없는 검사

static_rehearsal_starts_one_minor_before() {
  [ "$(version "$tools_first")" = "$old" ] || { echo "올리기 전의 서버와 도구가 다름: $server_first $tools_first"; return 1; }
  [ "$new" = "$(yq .platform.temporal versions.yaml)" ] && [[ $new == "$major.$((minor + 1))."* ]] ||
    { echo "tests/compose-upgrade.sh의 server_first $old 는 $new 의 바로 앞 마이너가 아님"; return 1; }
}
# 이 표시가 없으면 이미지가 바뀐 스키마 Job 때문에 Argo CD의 동기화가 멈춤(docs/design/tasks/dp-argocd.md)
# 차트가 네임스페이스 Job에도 붙이는 것은 같은 문서에 적음. 차트를 올려 달라지면 문서도 고침
static_jobs_are_recreated_by_argocd() {
  local values got
  for values in "-f values-local.yaml" "-f values-company.yaml -f tests/fixtures/values/company-site.yaml"; do
    # shellcheck disable=SC2086 # 인자마다 나눔
    got=$(helm template bot-platform "$chart" -n "$ns" $values 2>/dev/null |
      yq -N 'select(.kind == "Job" and .metadata.labels."app.kubernetes.io/name" == "temporal") |
        (.metadata.name | sub("-[0-9].*", "")) + " " + .metadata.annotations."argocd.argoproj.io/hook" + " " +
        .metadata.annotations."argocd.argoproj.io/hook-delete-policy"' | sort)
    [ "$got" = "bot-platform-temporal-namespace Sync BeforeHookCreation
bot-platform-temporal-schema Sync BeforeHookCreation" ] || { echo "$values: Temporal Job의 hook: $got"; return 1; }
  done
}

# --- 클러스터

# scenario <이름>...: 앞 단계의 상태를 다음 단계가 쓰므로 실패하면 멈춤
scenario() {
  local t before=$failed
  for t in "$@"; do
    run "$t"
    [ "$failed" -eq "$before" ] || return 1
  done
}

values=(values-company.yaml tests/fixtures/values/company-site.yaml "$tmp/kind.yaml")
# script <명령> [더할 값 파일]...
script() {
  local command=$1 args=()
  shift
  [ "$command" = rollback ] || args=("${values[@]}" "$@")
  UPGRADE_TIMEOUT=${wait:-300} SCHEMA_TIMEOUT=180 docs/runbooks/temporal-upgrade.sh "$command" ${args[@]+"${args[@]}"}
}
# refused <출력에 있어야 하는 말> <명령>...: 1로 끝나야 함
refused() {
  local want=$1 rc
  shift
  "$@" >"$tmp/refused" 2>&1
  rc=$?
  cat "$tmp/refused"
  [ "$rc" -eq 1 ] || { echo "종료 코드 ${rc}: $*"; return 1; }
  grep -qF -- "$want" "$tmp/refused" || { echo "문구가 없음: $want"; return 1; }
}
# images <서버 이미지> <도구 이미지>: 그 이미지를 쓰는 값 파일을 만듦
images() {
  server=${1#*:} tools=${2#*:} yq -n '.temporal.server.image.tag = strenv(server) | .temporal.admintools.image.tag = strenv(tools)' >"$tmp/images.yaml"
}
fake_images() { images "x:$1@$none" "x:$2@$none"; }

pg_admin() { k exec temporal-pg-1 -c postgres -- psql -XAtq -v ON_ERROR_STOP=1 -d "${2:-temporal}" -c "$1"; }
schema_versions() { pg_admin 'SELECT curr_version FROM schema_version' temporal && pg_admin 'SELECT curr_version FROM schema_version' temporal_visibility; }
tctl() { k exec deployment/bot-platform-temporal-admintools -- temporal "$@"; }
now_ms() { docker exec "${kind_name}-control-plane" date +%s%3N; }

# server_pods: Deployment의 파드와 이미지. 끝나는 중인 옛 파드는 뺌
server_pods() {
  k get pods -l 'app.kubernetes.io/name=temporal,app.kubernetes.io/component in (frontend,history,matching,worker,admintools,web)' -o json |
    yq -p=json -oy '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.uid + " " + .spec.containers[0].image' | sort
}
# server_generations: 스펙을 고칠 때마다 늘어남. 바꿨다가 되돌려 파드가 그대로인 것도 드러남
server_generations() {
  k get deployments -l app.kubernetes.io/name=temporal \
    -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.generation}{"\n"}{end}' | sort >"$tmp/generations" &&
    [ "$(wc -l <"$tmp/generations")" -eq 6 ] || { echo "Temporal의 Deployment가 여섯이 아님" >&2; return 1; }
  cat "$tmp/generations"
}
# snapshot: 파드와 이미지, Deployment의 세대, 스키마 버전, Job. 거부한 명령의 앞뒤가 같아야 함
snapshot() {
  server_pods && server_generations && k get jobs -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort && schema_versions
}
# untouched <문구> <명령>...
untouched() {
  local want=$1 before after
  shift
  before=$(snapshot) || return 1
  refused "$want" "$@" || return 1
  after=$(snapshot) || return 1
  [ "$before" = "$after" ] || { echo "거부했지만 클러스터가 바뀜"; diff <(echo "$before") <(echo "$after"); return 1; }
}
# runs <서버 이미지> <도구 이미지>: 떠 있는 파드가 모두 그 이미지이고 준비됐는지
runs() {
  local name want got
  for name in "${deployments[@]}"; do
    want=$1
    [ "$name" != admintools ] || want=$2
    k rollout status "deployment/bot-platform-temporal-$name" --timeout=180s || return 1
    got=$(k get pods -l "app.kubernetes.io/name=temporal,app.kubernetes.io/component=$name" -o json |
      yq -p=json '[.items[] | select(.metadata.deletionTimestamp == null) | .spec.containers[0].image] | unique | .[]')
    [ "$got" = "$want" ] || { echo "$name: $got, 기대값 $want"; return 1; }
  done
}

fetch_flow() { k exec client -- cat /tmp/flow.log >"$tmp/flow.log"; }
# progress <건수>: 지금부터 여섯 흐름이 모두 그만큼 진행하는지
progress() {
  local at
  at=$(now_ms) && wait_until 120 "흐름마다 $1건" flows_ok_after "$at" "$1"
}
flows_ok_after() {
  fetch_flow 2>/dev/null &&
    awk -v t="$1" -v n="$2" '$3 == "ok" && $1 > t {c[$2]++} END {for (s in c) if (c[s] >= n) k++; exit k != 6}' "$tmp/flow.log"
}

# install_operator <의존성 이름>
install_operator() {
  local archive
  archive=$(name=$1 yq '.dependencies[] | select(.name == strenv(name)) | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")
  name=$1 yq '.[strenv(name)]' "$chart/values.yaml" >"$tmp/$1.yaml"
  helm install "$1" "$chart/charts/$archive" -n "$ns" --create-namespace -f "$tmp/$1.yaml" --wait --timeout 180s >/dev/null
}

start_client() {
  cat >"$tmp/client.yaml" <<YAML
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  nodeName: ${kind_name}-control-plane
  terminationGracePeriodSeconds: 0
  containers:
    - name: client
      image: $tools_next
      command: [sleep, infinity]
      volumeMounts:
        - {name: worker, mountPath: /tls/bot-worker-tls}
        - {name: dispatcher, mountPath: /tls/bot-dispatcher-tls}
  volumes:
    - {name: worker, secret: {secretName: bot-worker-tls}}
    - {name: dispatcher, secret: {secretName: bot-dispatcher-tls}}
YAML
  k apply -f "$tmp/client.yaml" && k wait --for=condition=Ready pod/client --timeout=60s &&
    k exec -i client -- sh -c 'cat >/tmp/flow && chmod +x /tmp/flow' <"$tmp/flow"
}

# 레플리카, 분산, 배포 방식, 인증서는 사내 값 그대로. Postgres는 로컬 값의 1인스턴스이고 자원만 kind에 맞춤
kind_starts_old_version() {
  export KUBECONFIG="$tmp/kubeconfig"
  local name
  kind_name=temporal-upgrade-$$
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - role: control-plane\n  - role: worker\n  - role: worker\n  - role: worker\n' \
    >"$tmp/nodes.yaml"
  for name in "$server_first" "$tools_first"; do
    image=$name yq -n '{"repository": (strenv(image) | sub(":[^:@]+@.*", "")), "tag": (strenv(image) | sub("@.*", "") | sub(".*:", "")),
      "digest": (strenv(image) | sub(".*@", ""))} | [{"name": .repository} * .]'
  done | yq '{"images": ., "prerequisites": []}' >"$tmp/old-images.yaml"
  CGO_ENABLED=0 GOOS=linux GOARCH=$(docker version -f '{{.Server.Arch}}') go build -trimpath -ldflags='-s -w' \
    -o "$tmp/flow" ./tests/fixtures/temporal/flow &&
    kind create cluster --name "$kind_name" --image "$node_image" --config "$tmp/nodes.yaml" --wait 180s &&
    preload_images cloudnative-pg plugin-barman-cloud plugin-barman-cloud-sidecar postgresql seaweedfs server admin-tools ui &&
    local/preload.sh --kind "$kind_name" "$tmp/old-images.yaml" &&
    install_cert_manager && install_operator cloudnative-pg && install_operator plugin-barman-cloud &&
    apply_secrets && apply_object_store || return 1

  yq -n '.tls.clusterIssuer = "local-ca" | (.temporal.server[("frontend", "history", "matching", "worker")].resources) =
    {"requests": {"cpu": "50m", "memory": "128Mi"}, "limits": {"memory": "512Mi"}}' >"$tmp/kind.yaml"
  helm template bot-platform "$chart" -n "$ns" -f "${values[0]}" -f "${values[1]}" -f "${values[2]}" >"$tmp/company.yaml" 2>"$tmp/helm" ||
    { cat "$tmp/helm"; return 1; }
  yq 'select((.kind == "Certificate" or .kind == "Issuer") and
      (.metadata.name | test("^(pg-selfsigned|temporal-.*|bot-(worker|dispatcher)-tls)$")))' "$tmp/company.yaml" >"$tmp/pki.yaml"
  yq 'select(.apiVersion == "postgresql.cnpg.io/v1" and .kind != "ScheduledBackup" and
      (.metadata.name == "temporal-pg" or .spec.cluster.name == "temporal-pg"))' "$tmp/local.yaml" >"$tmp/postgres.yaml"
  server=$server_first tools=$tools_first server_next=$server_next tools_next=$tools_next yq '
    select(.metadata.labels."app.kubernetes.io/name" == "temporal") |
    (.. | select(tag == "!!str" and . == strenv(server_next))) = strenv(server) |
    (.. | select(tag == "!!str" and . == strenv(tools_next))) = strenv(tools)' "$tmp/company.yaml" >"$tmp/temporal.yaml"
  apply_certificates "$tmp/pki.yaml" &&
    wait_until 60 "Cluster 적용" k apply -f "$tmp/postgres.yaml" && k wait cluster/temporal-pg --for=condition=Ready --timeout=600s || return 1
  # Argo CD와 같이 서버 쪽 적용으로 한 번에
  k apply --server-side --field-manager=argocd-controller -f "$tmp/temporal.yaml" &&
    k wait job --all --for=condition=Complete --timeout=600s && runs "$server_first" "$tools_first" && start_client
}
# across는 옛 버전에서 시작해 되돌리기까지 끝난 뒤 신호를 받아 끝남
kind_flows_start() {
  k exec client -- sh -c '{ /tmp/flow -address bot-platform-temporal-frontend:7233 -server-name temporal-frontend \
    -tls /tls/bot-worker-tls -starter-tls /tls/bot-dispatcher-tls -namespace bot-runtime -across >/tmp/flow.log 2>/tmp/flow.err; echo $? >/tmp/flow.rc; } >/dev/null 2>&1 &'
  progress 10 || { k exec client -- tail -n 20 /tmp/flow.err; return 1; }
}

kind_requires_backup() {
  untouched '완료된 기본 백업이 없음' script upgrade &&
    docs/runbooks/postgres-upgrade.sh backup temporal-pg && wait_until 60 "백업 확인" script check
}
kind_refuses_skipped_minor() {
  local to patch=${old##*.} wrong=("$major.$((minor + 2)).0" "$major.$((minor - 1)).9" "$((major + 1)).$minor.0")
  [ "$patch" = 0 ] || wrong+=("$major.$minor.$((patch - 1))")
  for to in "${wrong[@]}"; do
    fake_images "$to" "$to"
    untouched "마이너를 하나씩만 올림: $old -> $to" script upgrade "$tmp/images.yaml" || return 1
  done
  fake_images "$major.$((minor + 1)).0" "$old"
  untouched "스키마 도구($old)와 서버" script upgrade "$tmp/images.yaml" || return 1
  # 지금 마이너의 다음 패치는 받음
  to=$major.$minor.$((patch + 1))
  fake_images "$to" "$to"
  script check "$tmp/images.yaml"
}
kind_refuses_other_changes() {
  yq -n '.temporal.server.config.persistence.datastores.default.sql.maxConns = 9' >"$tmp/other.yaml"
  untouched '이미지 말고 다른 설정도' script upgrade "$tmp/other.yaml"
}
# 스키마 도구 둘이 함께 돌지 않게 함
kind_refuses_while_schema_job_runs() {
  local job=bot-platform-temporal-schema-upgrade
  k create job "$job" --image="$tools_next" -- sleep 600 &&
    untouched '스키마 Job이 아직 돌고 있음' script upgrade && k delete job "$job" --wait
}
# 스키마 도구의 계정이 표를 고칠 수 없게 해 실제 도구가 실패하게 함. 서버는 계속 읽고 씀
kind_failed_schema_stops() {
  local before after
  pg_admin 'ALTER TABLE executions_visibility OWNER TO postgres; GRANT ALL ON executions_visibility TO temporal' temporal_visibility || return 1
  before=$(server_pods && server_generations) || return 1
  refused '스키마 갱신이 실패함(Failed). 서버는 전 이미지로 계속 돎' script upgrade || return 1
  grep -qF 'must be owner of table executions_visibility' "$tmp/refused" || { echo "SQL 오류가 출력에 없음"; return 1; }
  after=$(server_pods && server_generations) || return 1
  [ "$before" = "$after" ] ||
    { echo "스키마가 실패했는데 서버를 바꿈"; diff <(echo "$before") <(echo "$after"); return 1; }
  runs "$server_first" "$tools_first" && progress 5 &&
    pg_admin 'ALTER TABLE executions_visibility OWNER TO temporal' temporal_visibility
}
# 받을 수 없는 이미지로 첫 서비스에서 멈춤. 스키마는 이미 새 버전
kind_broken_server_returns_to_previous_image() {
  local before
  before=$(schema_versions) && images "x:$new-broken@$none" "$tools_next" || return 1
  wait=40 refused "전 이미지로 되돌림: $server_first" script upgrade "$tmp/images.yaml" || return 1
  [ "$before" != "$(schema_versions)" ] || { echo "스키마가 먼저 바뀌지 않음"; return 1; }
  runs "$server_first" "$tools_first" && progress 5 && refused '전 이미지 기록이 없음' script rollback
}
# timed <이름> <명령>...: 하는 동안 흐름마다 가장 긴 공백을 잼
timed() {
  local name=$1 start end
  shift
  start=$(now_ms)
  "$@" || return 1
  end=$(now_ms)
  progress 10 && python3 - "$name" "$start" "$end" "$gap_limit_ms" "$tmp/flow.log" >"$tmp/gaps" <<'PY'
import collections
import sys

name, start, end, limit = sys.argv[1], *map(int, sys.argv[2:5])
flows, failures, retries = collections.defaultdict(list), 0, 0
with open(sys.argv[5], encoding="utf-8") as f:
    for line in f:
        at, flow, result, _ = line.rstrip("\n").split(" ", 3)
        if result == "ok":
            flows[flow].append(int(at))
        failures += result == "fail"
        retries += result == "retry" and int(at) > start
gaps = {flow: max(b - a for a, b in zip(sorted(t), sorted(t)[1:]) if b > start) for flow, t in flows.items()}
runs = gaps.pop("runs")
print(f"측정 {name}: {(end - start) / 1000:.0f}초, 쉬지 않는 워크플로의 가장 긴 공백 {max(gaps.values()) / 1000:.1f}초, "
      f"새 워크플로의 완료 사이 {runs / 1000:.1f}초, 다시 보낸 시작 요청 {retries}번, 실패 {failures}건")
sys.exit(failures > 0 or max(runs, *gaps.values()) > limit)
PY
  local rc=$?
  cat "$tmp/gaps"
  cat "$tmp/gaps" >>"$tmp/measured"
  return "$rc"
}
kind_upgrades_one_minor() {
  timed "$old -> $new" script upgrade && runs "$server_next" "$tools_next" &&
    tctl operator cluster describe -o json | yq -p=json -e ".serverVersion == \"$new\"" && script check
}
kind_rolls_back_once() {
  timed "$new -> $old 되돌리기" script rollback && runs "$server_first" "$tools_first" &&
    untouched '전 이미지 기록이 없음' script rollback &&
    timed "$old -> $new 다시" script upgrade && runs "$server_next" "$tools_next"
}
# 스크립트가 도중에 끊긴 것과 같은 상태. 이어서 올리지 않고 되돌리게 함
kind_interrupted_upgrade_rolls_back() {
  script rollback && interrupt_upgrade || return 1
  untouched '서비스마다 이미지가 다름' script upgrade && script rollback && runs "$server_first" "$tools_first" &&
    script upgrade && runs "$server_next" "$tools_next"
}
# frontend를 바꾼 직후 스크립트를 죽임
interrupt_upgrade() {
  local pid
  UPGRADE_TIMEOUT=300 docs/runbooks/temporal-upgrade.sh upgrade "${values[@]}" &
  pid=$!
  wait_until 180 "frontend의 새 이미지" frontend_is_next
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  k rollout status deployment/bot-platform-temporal-frontend --timeout=180s
}
frontend_is_next() {
  [ "$(k get deployment bot-platform-temporal-frontend -o jsonpath='{.spec.template.spec.containers[0].image}')" = "$server_next" ]
}
# 앞선 업그레이드가 적어 둔 전 이미지로 돌아가면 마이너를 하나 더 내림
kind_next_failure_keeps_this_version() {
  images "x:$new-broken@$none" "$tools_next"
  wait=40 refused "전 이미지로 되돌림: $server_next" script upgrade "$tmp/images.yaml" && runs "$server_next" "$tools_next"
}
# 버전 PR을 병합한 뒤의 동기화. 파드는 그대로이고, 이미지가 바뀐 스키마 Job은 지우고 다시 만들어야 적용됨
kind_chart_applies_after_upgrade() {
  local before after
  before=$(server_pods) || return 1
  yq 'select(.kind == "Job" and .metadata.name == "bot-platform-temporal-schema-*")' "$tmp/company.yaml" >"$tmp/job.yaml"
  yq 'select(.metadata.labels."app.kubernetes.io/name" == "temporal" and .kind != "Job")' "$tmp/company.yaml" >"$tmp/rest.yaml"
  k apply --server-side --force-conflicts --field-manager=argocd-controller -f "$tmp/rest.yaml" || return 1
  refused 'field is immutable' k apply --server-side --force-conflicts --field-manager=argocd-controller -f "$tmp/job.yaml" &&
    k delete -f "$tmp/job.yaml" --wait && k create -f "$tmp/job.yaml" && k wait -f "$tmp/job.yaml" --for=condition=Complete --timeout=180s &&
    runs "$server_next" "$tools_next" || return 1
  after=$(server_pods) || return 1
  [ "$before" = "$after" ] || { echo "같은 이미지인데 파드가 바뀜"; diff <(echo "$before") <(echo "$after"); return 1; }
}
kind_running_workflows_finish() {
  local got
  got=$(tctl workflow describe -n bot-runtime -w across -o json | yq -p=json .workflowExecutionInfo.status)
  [ "$got" = WORKFLOW_EXECUTION_STATUS_RUNNING ] || { echo "across: $got"; return 1; }
  tctl workflow signal -n bot-runtime -w across --name finish && wait_until 60 "across의 완료" across_completed || return 1
  k exec client -- sh -c 'kill -TERM "$(pidof flow)"' && wait_until 360 "시작한 실행의 완료" k exec client -- test -s /tmp/flow.rc || return 1
  fetch_flow && [ "$(k exec client -- cat /tmp/flow.rc)" = 0 ] &&
    awk '$2 == "runs" {n[$3]++} END {
      printf "새 워크플로 시작 %d건, 완료 %d건\n", n["start"], n["ok"]
      exit !(n["start"] > 0 && n["start"] == n["ok"] && !n["fail"])
    }' "$tmp/flow.log" | tee -a "$tmp/measured"
}
across_completed() {
  [ "$(tctl workflow describe -n bot-runtime -w across -o json | yq -p=json .workflowExecutionInfo.status)" = WORKFLOW_EXECUTION_STATUS_COMPLETED ]
}

diagnose() {
  echo "--- 진단"
  k get cluster,pods,jobs -o wide
  k get events --sort-by=.lastTimestamp | tail -n 40
  k logs -l app.kubernetes.io/name=temporal --all-containers --ignore-errors --prefix --tail=8
  k exec client -- tail -n 20 /tmp/flow.err
}

run static_rehearsal_starts_one_minor_before static_jobs_are_recreated_by_argocd
if [ "$mode" = all ]; then
  scenario kind_starts_old_version kind_flows_start kind_requires_backup kind_refuses_skipped_minor kind_refuses_other_changes \
    kind_refuses_while_schema_job_runs kind_failed_schema_stops kind_broken_server_returns_to_previous_image kind_upgrades_one_minor kind_rolls_back_once \
    kind_interrupted_upgrade_rolls_back kind_next_failure_keeps_this_version kind_chart_applies_after_upgrade kind_running_workflows_finish || diagnose
  [ ! -s "$tmp/measured" ] || cat "$tmp/measured"
fi
finish
