#!/usr/bin/env bash
# CloudNativePG 백업의 렌더링 검사와 kind 시점 복구 테스트
# 사용법: tests/cnpg-pitr.sh [render]
#   인자 없음: 전부. 노드 1개짜리 kind 클러스터를 만들고 끝나면 지움. 차트의 NetworkPolicy도 적용함
#   render: 클러스터가 필요 없는 검사만
# 값과 이유: docs/design/postgres.md 「CloudNativePG 백업」
# 단계 함수는 step이 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
ns=bot-platform
pg=runtime-pg
db=runtime
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5

mode=${1:-all}
case "$mode" in
  all) tools="helm yq python3 kind kubectl docker crane openssl" ;;
  render) tools="helm yq python3" ;;
  *) echo "사용법: tests/cnpg-pitr.sh [render]" >&2; exit 2 ;;
esac
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

# 저장소 안의 폴더 이름은 클러스터 이름과 메이저 버전
server=$pg-$(yq '.platform.postgres | sub("\..*", "")' versions.yaml)

tmp=$(mktemp -d)
kind_name=
cleanup() {
  [ -z "$kind_name" ] || kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig"
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# shellcheck source=tests/lib/cnpg-backup.sh
. tests/lib/cnpg-backup.sh

render_checks() {
  MAJOR=${server##*-} PYTHONUTF8=1 python3 - <<'PY'
import json
import os
import re
import subprocess
import sys

CHART = "charts/bot-platform"
TARGETS = {
    "company": ["-f", "values-company.yaml", "-f", "tests/fixtures/values/company-site.yaml"],
    "local": ["-f", "values-local.yaml"],
}
NAMES = ["langfuse-pg", "ontology-pg", "runtime-pg", "temporal-pg"]
PLUGIN = "barman-cloud.cloudnative-pg.io"
MAJOR = os.environ["MAJOR"]


def same(got, want, where):
    if got != want:
        raise AssertionError(f"{where}: 기대 {want}, 실제 {got}")


def output(args, **kwargs):
    out = subprocess.run(args, capture_output=True, text=True, **kwargs)
    if out.returncode:
        raise AssertionError(out.stderr)
    return out.stdout


def render(*args):
    text = output(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *args])
    docs = [json.loads(line) for line in output(["yq", "-o=json", "-I0", "."], input=text).splitlines()]
    return {f"{d['kind']}/{d['metadata']['name']}": d for d in docs if d}


DOCS = {target: render(*args) for target, args in TARGETS.items()}


def every():
    return [(f"{t}/{n}", n, DOCS[t][f"Cluster/{n}"]["spec"]) for t in TARGETS for n in NAMES]


def wal_goes_through_plugin_only():
    for where, name, spec in every():
        same(spec["plugins"], [{"name": PLUGIN, "isWALArchiver": True, "parameters": {
            "barmanObjectName": "postgres-backup", "serverName": f"{name}-{MAJOR}"}}], where)
        same(spec["postgresql"]["parameters"]["archive_timeout"], "60s", where)
        # 내장 barmanObjectStore는 1.32에서 빠짐
        same(sorted(spec["backup"]), ["volumeSnapshot"], where)


def store_follows_values():
    want = {
        "company": ("35d", "s3://example-postgres-backup/barman", "https://backup.example.com"),
        "local": ("7d", "s3://postgres-backup/barman", "http://bot-platform-s3-all-in-one:8333"),
    }
    for target, wanted in want.items():
        spec = DOCS[target]["ObjectStore/postgres-backup"]["spec"]
        conf = spec["configuration"]
        same((spec["retentionPolicy"], conf["destinationPath"], conf["endpointURL"]), wanted, target)
        same("endpointCA" in conf, False, target)
        same({e["name"]: e["value"] for e in spec["instanceSidecarConfiguration"]["env"]},
             {"AWS_REQUEST_CHECKSUM_CALCULATION": "when_required",
              "AWS_RESPONSE_CHECKSUM_VALIDATION": "when_required"}, target)
    docs = render(*TARGETS["company"], "--set", "postgres.backup.endpointCASecret=store-ca")
    same(docs["ObjectStore/postgres-backup"]["spec"]["configuration"]["endpointCA"],
         {"name": "store-ca", "key": "ca.crt"}, "endpointCASecret")


def sidecar_keeps_pod_guaranteed():
    # 사이드카의 요청과 상한이 다르면 메모리가 모자랄 때 Postgres 파드가 먼저 죽는 등급으로 내려감
    r = DOCS["company"]["ObjectStore/postgres-backup"]["spec"]["instanceSidecarConfiguration"]["resources"]
    same(r["requests"], r["limits"], "사내 사이드카 자원")


def every_cluster_is_backed_up_daily():
    for target in TARGETS:
        hours = []
        for name in NAMES:
            remote = DOCS[target][f"ScheduledBackup/{name}-remote"]["spec"]
            snapshot = DOCS[target][f"ScheduledBackup/{name}-snapshot"]["spec"]
            same((remote["cluster"]["name"], remote["method"], remote["pluginConfiguration"]["name"],
                  remote["immediate"], remote.get("suspend", False)), (name, "plugin", PLUGIN, True, False), name)
            same((snapshot["cluster"]["name"], snapshot["method"], snapshot["suspend"]),
                 (name, "plugin", True) if target == "local" else (name, "volumeSnapshot", False), name)
            for spec in (remote, snapshot):
                fields = spec["schedule"].split()
                same((len(fields), fields[0], fields[3:]), (6, "0", ["*", "*", "*"]), f"{name} 일정")
                hours.append((fields[2], fields[1]))
        same(len(set(hours)), 8, f"{target}: 겹치지 않는 백업 시각 수")


def snapshots_die_with_their_backup():
    for where, _, spec in every():
        same(spec["backup"]["volumeSnapshot"],
             {"className": "none" if where.startswith("local") else "example-snapshot",
              "snapshotOwnerReference": "backup"}, where)


def heartbeat_writes_every_cluster():
    for where, name, spec in every():
        db = name.removesuffix("-pg")
        sql = spec["bootstrap"]["initdb"]["postInitSQL"]
        same(any("CREATE TABLE ops.heartbeat" in s for s in sql), True, f"{where}: 표")
        # DB 소유자는 읽기만. 복구 리허설이 앱 역할로 시각을 읽음
        same([s for s in sql if re.search(rf"\b(heartbeat|{db})$", s)],
             ["CREATE ROLE heartbeat", "GRANT CONNECT ON DATABASE postgres TO heartbeat",
              "GRANT USAGE ON SCHEMA ops TO heartbeat", "GRANT UPDATE (at) ON ops.heartbeat TO heartbeat",
              f"GRANT CONNECT ON DATABASE postgres TO {db}", f"GRANT USAGE ON SCHEMA ops TO {db}",
              f"GRANT SELECT ON ops.heartbeat TO {db}"], f"{where}: 권한")
        docs = DOCS[where.split("/")[0]]
        same(docs[f"DatabaseRole/{name}-heartbeat"]["spec"],
             {"cluster": {"name": name}, "name": "heartbeat", "login": True, "inherit": True, "superuser": False,
              "createdb": False, "createrole": False, "replication": False, "bypassrls": False,
              "password": {"mode": "generate", "secret": f"{name}-heartbeat-db"}}, f"{where}: 역할")
        pod = docs[f"Deployment/{name}-heartbeat"]["spec"]["template"]["spec"]
        env = {e["name"]: e.get("value") or e["valueFrom"]["secretKeyRef"] for e in pod["containers"][0]["env"]}
        same((env["PGHOST"], env["PGUSER"], env["PGPASSWORD"], env["PGOPTIONS"]),
             (f"{name}-rw", "heartbeat", {"name": f"{name}-heartbeat-db", "key": "password"},
              "-c synchronous_commit=local"), where)
        # 서버 키가 든 Secret에서 인증서만 붙임
        same((env["PGSSLMODE"], env["PGSSLROOTCERT"], pod["containers"][0]["volumeMounts"], pod["volumes"]),
             ("verify-full", "/run/postgres-ca/ca.crt",
              [{"name": "postgres-ca", "mountPath": "/run/postgres-ca", "readOnly": True}],
              [{"name": "postgres-ca", "secret": {"secretName": f"{name}-server-tls",
                                                  "items": [{"key": "ca.crt", "path": "ca.crt"}]}}]), f"{where}: TLS")


def external_store_is_reachable_only_when_listed():
    def egress(docs):
        return docs["NetworkPolicy/postgres-backup-external"]["spec"]["egress"]
    same(egress(DOCS["local"]), [], "로컬")
    to = [{"ipBlock": {"cidr": "10.0.2.30/32"}}]
    same(egress(DOCS["company"]), [{"to": to, "ports": [{"protocol": "TCP", "port": 443}]}], "사내")
    docs = render(*TARGETS["company"], "--set", "postgres.backup.endpointURL=https://backup.example.com:9443")
    same(egress(docs)[0]["ports"], [{"protocol": "TCP", "port": 9443}], "포트를 적은 주소")


def restore_manifest_reads_the_original_archive():
    for where, name, spec in every():
        doc = DOCS[where.split("/")[0]][f"Cluster/{name}"]
        got = json.loads(output(["yq", "-o=json", "--from-file", "docs/runbooks/postgres-cnpg-restore.yq"],
                                input=json.dumps(doc), env={**os.environ, "TARGET": "2026-12-23 09:41:00+09:00"}))
        same(got["metadata"]["name"], f"{name}-restore", where)
        s, db = got["spec"], name.removesuffix("-pg")
        same(s["bootstrap"], {"recovery": {"source": "origin", "database": db, "owner": db,
                                           "recoveryTarget": {"targetTime": "2026-12-23 09:41:00+09:00"}}}, where)
        same(s["externalClusters"], [{"name": "origin", "plugin": {
            "name": PLUGIN, "parameters": {"barmanObjectName": "postgres-backup", "serverName": f"{name}-{MAJOR}"}}}], where)
        # 원본의 보관소에 쓰지 않고, 1인스턴스라 동기 복제도 두지 않음
        same(("plugins" in s, "backup" in s, "synchronous" in s["postgresql"], s["instances"]),
             (False, False, False, 1), where)


TESTS = [
    wal_goes_through_plugin_only, store_follows_values, sidecar_keeps_pod_guaranteed,
    every_cluster_is_backed_up_daily, snapshots_die_with_their_backup, heartbeat_writes_every_cluster,
    external_store_is_reachable_only_when_listed, restore_manifest_reads_the_original_archive,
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

# compare_rows <목표 시각의 행 파일> <복구한 행 파일>: 한 행이라도 더 있거나 없으면 실패
compare_rows() {
  local extra missing
  [ -s "$1" ] || { echo "대조할 행이 비어 있음"; return 1; }
  extra=$(comm -13 <(LC_ALL=C sort "$1") <(LC_ALL=C sort "$2")) || return 1
  missing=$(comm -23 <(LC_ALL=C sort "$1") <(LC_ALL=C sort "$2")) || return 1
  [ -z "$extra$missing" ] && return
  [ -z "$extra" ] || echo "목표 시각에 없던 행 $(wc -l <<<"$extra" | tr -d ' ')건: $(head -n 3 <<<"$extra" | tr '\n' ' ')"
  [ -z "$missing" ] || echo "빠진 행 $(wc -l <<<"$missing" | tr -d ' ')건: $(head -n 3 <<<"$missing" | tr '\n' ' ')"
  return 1
}

comparison_reports_extra_and_missing_rows() {
  printf '%s\n' '1|a' '2|b' >"$tmp/want"
  printf '%s\n' '2|b' '1|a' >"$tmp/got"
  compare_rows "$tmp/want" "$tmp/got" || return 1
  printf '%s\n' '1|a' '2|b' '3|c' >"$tmp/got"
  if compare_rows "$tmp/want" "$tmp/got" >"$tmp/out"; then echo "더 있는 행을 찾지 못함"; return 1; fi
  grep -qF '없던 행 1건: 3|c' "$tmp/out" || { cat "$tmp/out"; return 1; }
  printf '%s\n' '1|a' >"$tmp/got"
  if compare_rows "$tmp/want" "$tmp/got" >"$tmp/out"; then echo "빠진 행을 찾지 못함"; return 1; fi
  grep -qF '빠진 행 1건: 2|b' "$tmp/out" || { cat "$tmp/out"; return 1; }
}

# sql <클러스터> <DB> <SQL>
sql() { k exec "$1-1" -c postgres -- psql -qXAt -v ON_ERROR_STOP=1 -d "$2" -c "$3"; }
is_true() { [ "$(sql "$@" 2>/dev/null)" = t ]; }

create_cluster() {
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=cnpg-pitr-$$
  kind create cluster --name "$kind_name" --image "$node_image" --wait 180s || return 1
  preload_images cloudnative-pg plugin-barman-cloud plugin-barman-cloud-sidecar postgresql seaweedfs || return 1
  install_cert_manager || return 1
  kubectl create namespace "$ns" >/dev/null && apply_secrets || return 1

  # 1단계(운영자와 정책)에서 Postgres 백업과 상관없는 것은 뺌
  helm template bot-platform "$chart" -n "$ns" -f values-local.yaml --set tags.data=false |
    yq 'select(.metadata.name | test("clickhouse|egress-|edge-") | not)' >"$tmp/operators.yaml" || return 1
  kubectl apply -n "$ns" --server-side -f "$tmp/operators.yaml" >/dev/null || return 1
  k rollout status deployment/bot-platform-cloudnative-pg --timeout=180s >/dev/null &&
    k rollout status deployment/bot-platform-plugin-barman-cloud --timeout=180s >/dev/null || return 1

  apply_object_store || return 1
  yq "select((.metadata.name | test(\"^${pg}(-remote|-snapshot|-heartbeat)?\$\")) or
    .metadata.name == \"postgres-snapshot-cleanup\")" "$tmp/local.yaml" >"$tmp/postgres.yaml"
  certificates_ready || return 1
  wait_until 60 "Cluster 적용" k apply -f "$tmp/postgres.yaml" || return 1
  k wait "cluster/$pg" --for=condition=Ready --timeout=300s
}

# 저장소의 버킷 안 경로를 나열
stored() {
  k exec deployment/bot-platform-s3-all-in-one -- \
    curl -sSf -H 'Accept: application/json' "http://localhost:8888/buckets/postgres-backup/barman/$1?limit=1000" |
    yq -p=json '.Entries[].FullPath'
}

base_backup_and_wal_reach_the_store() {
  k wait "cluster/$pg" --for=condition=ContinuousArchiving --timeout=180s || return 1
  wait_until 300 "첫 기본 백업" backup_completed || return 1
  stored "$server/base/" | grep -q . || { echo "저장소에 기본 백업이 없음"; return 1; }
  stored "$server/wals/" | grep -q . || { echo "저장소에 WAL이 없음"; return 1; }
}

backup_completed() {
  [ "$(k get backup -l "cnpg.io/scheduled-backup=$pg-remote" -o jsonpath='{.items[0].status.phase}')" = completed ]
}

# 백업 뒤에 쓴 행을 WAL로만 복구함
restores_rows_as_of_target() {
  local target segment restored=$pg-restore
  sql "$pg" "$db" "CREATE TABLE pitr (id int PRIMARY KEY, note text);
    INSERT INTO pitr SELECT i, 'before' FROM generate_series(1, 200) i" || return 1
  sleep 2
  target=$(sql "$pg" "$db" "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00:00'") || return 1
  sql "$pg" "$db" "SELECT * FROM pitr" >"$tmp/at-target" || return 1
  sleep 2
  # 되돌릴 잘못된 쓰기: 추가, 삭제, 수정
  sql "$pg" "$db" "INSERT INTO pitr SELECT i, 'after' FROM generate_series(201, 300) i;
    DELETE FROM pitr WHERE id <= 50; UPDATE pitr SET note = 'after' WHERE id = 100" || return 1
  segment=$(sql "$pg" "$db" "SELECT pg_walfile_name(pg_switch_wal())") || return 1
  wait_until 120 "잘못된 쓰기가 든 WAL ${segment}의 아카이브" \
    is_true "$pg" "$db" "SELECT last_archived_wal >= '$segment' FROM pg_stat_archiver" || return 1

  k get cluster "$pg" -o yaml | TARGET=$target yq --from-file docs/runbooks/postgres-cnpg-restore.yq |
    k apply -f - >/dev/null || return 1
  k wait "cluster/$restored" --for=condition=Ready --timeout=600s || return 1

  sql "$restored" "$db" "SELECT * FROM pitr" >"$tmp/restored" || return 1
  compare_rows "$tmp/at-target" "$tmp/restored" || return 1
  is_true "$restored" postgres "SELECT at <= '$target' AND at > '$target'::timestamptz - interval '1 minute' FROM ops.heartbeat" ||
    { echo "목표 ${target}, 복구한 heartbeat $(sql "$restored" postgres 'SELECT at FROM ops.heartbeat')"; return 1; }
  # 원본에는 잘못된 쓰기가 남아 있어 같은 대조가 실패함
  sql "$pg" "$db" "SELECT * FROM pitr" >"$tmp/live" || return 1
  if compare_rows "$tmp/at-target" "$tmp/live" >"$tmp/out"; then echo "원본에 목표 시각 뒤의 쓰기가 없음"; return 1; fi
  [ "$(stored "" | wc -l | tr -d ' ')" = 1 ] || { echo "복구한 클러스터가 저장소에 씀:"; stored ""; return 1; }
  echo "목표 ${target}: 행 $(wc -l <"$tmp/restored" | tr -d ' ')건 일치"
  k delete cluster "$restored" --wait=false >/dev/null
}

heartbeat_moves_wal_while_idle() {
  local before
  before=$(sql "$pg" "$db" "SELECT archived_count FROM pg_stat_archiver") || return 1
  wait_until 150 "쓰기가 없는 동안 WAL 두 개" \
    is_true "$pg" "$db" "SELECT archived_count >= $before + 2 FROM pg_stat_archiver" || return 1
  # autovacuum도 WAL을 만들 수 있어 heartbeat가 계속 쓰는지 따로 봄
  is_true "$pg" postgres "SELECT at > clock_timestamp() - interval '1 minute' FROM ops.heartbeat" ||
    { echo "heartbeat가 멈춤: $(sql "$pg" postgres 'SELECT at FROM ops.heartbeat')"; return 1; }
}

# heartbeat 파드의 역할, 비밀번호, CA로 접속함. 접속 권한이 있는 postgres DB에서 시각을 고치는 것 말고는 거부됨
as_heartbeat() { k exec "deployment/$pg-heartbeat" -- psql -XAtq -v ON_ERROR_STOP=1 "$@"; }
# denied <문구> <명령...>
denied() {
  local want=$1 out
  shift
  if out=$("$@" 2>&1); then echo "거부하지 않음: $*"; return 1; fi
  [[ $out == *"$want"* ]] || { echo "문구가 없음: $want"; echo "$out"; return 1; }
}
heartbeat_role_only_updates_the_time() {
  local got
  got=$(as_heartbeat -c 'SELECT current_user, ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()') || return 1
  [ "$got" = 'heartbeat|t' ] || { echo "접속한 역할: $got"; return 1; }
  denied 'permission denied for table heartbeat' as_heartbeat -c 'SELECT at FROM ops.heartbeat' &&
    denied 'permission denied for table heartbeat' as_heartbeat -c 'DELETE FROM ops.heartbeat' &&
    denied 'permission denied for table heartbeat' as_heartbeat -c 'UPDATE ops.heartbeat SET one = true' &&
    denied 'permission denied for schema ops' as_heartbeat -c 'CREATE TABLE ops.other (id int)' &&
    # 서버 인증서에 없는 이름으로 부르면 비밀번호를 보내기 전에 끊음
    denied 'does not match host name' as_heartbeat -d "host=other hostaddr=$(k get service "$pg-rw" -o jsonpath='{.spec.clusterIP}')" -c 'SELECT 1' &&
    # DB 소유자는 읽기만
    denied 'permission denied for table heartbeat' k exec "$pg-1" -c postgres -- psql -XAtq -v ON_ERROR_STOP=1 -d postgres \
      -c "SET SESSION AUTHORIZATION $db" -c 'UPDATE ops.heartbeat SET at = clock_timestamp()' &&
    is_true "$pg" postgres "SET SESSION AUTHORIZATION $db; SELECT count(*) = 1 FROM ops.heartbeat"
}

# 실제 스냅샷은 CSI 드라이버가 필요해 Backup 객체만 만듦. 정리는 방식이 아닌 예약 이름의 라벨로 고름
old_snapshot_backups_are_deleted() {
  local item name phase schedule=$pg-snapshot
  # 최근 것이 실패했어도 완료된 셋이 남아야 함
  local backups="20260101173000:completed 20260102173000:failed 20260103173000:completed
    20260104173000:completed 20260105173000:completed 20260106173000:failed"
  for item in $backups; do
    printf -- '---\napiVersion: postgresql.cnpg.io/v1\nkind: Backup\nmetadata: {name: %s, labels: {cnpg.io/scheduled-backup: %s}}\nspec: {method: plugin, pluginConfiguration: {name: none}, cluster: {name: none}}\n' \
      "$schedule-${item%:*}" "$schedule"
  done >"$tmp/backups.yaml"
  printf -- '---\napiVersion: postgresql.cnpg.io/v1\nkind: Backup\nmetadata: {name: manual-20250101173000}\nspec: {method: plugin, pluginConfiguration: {name: none}, cluster: {name: none}}\n' \
    >>"$tmp/backups.yaml"
  k apply -f "$tmp/backups.yaml" >/dev/null || return 1
  # 운영자는 completed와 failed인 백업을 다시 처리하지 않음
  for item in $backups; do
    name=$schedule-${item%:*} phase=${item#*:}
    k patch backup "$name" --subresource=status --type=merge -p "{\"status\": {\"phase\": \"$phase\"}}" >/dev/null || return 1
  done
  k create job --from=cronjob/postgres-snapshot-cleanup cleanup-test >/dev/null || return 1
  k wait --for=condition=Complete job/cleanup-test --timeout=120s >/dev/null || { k logs job/cleanup-test; return 1; }
  k logs job/cleanup-test
  diff <(printf '%s\n' manual-20250101173000 "$schedule-20260103173000" "$schedule-20260104173000" \
    "$schedule-20260105173000" "$schedule-20260106173000") \
    <(k get backup -o name | sed 's|.*/||' | grep -v "^$pg-remote-" | sort)
}

# 주 서버 파드의 exporter가 내보내는 값
scrape() {
  k exec "$pg-1" -c postgres -- bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/9187 && printf "GET /metrics HTTP/1.0\r\n\r\n" >&3 && cat <&3' >"$tmp/metrics"
}
metric() { awk -v m="cnpg_pg_stat_archiver_$1" '$1 == m {printf "%d\n", $2}' "$tmp/metrics"; }

# archive_metric <지표> <비교> <값>
archive_metric() {
  local got
  scrape 2>/dev/null && got=$(metric "$1") && [ -n "$got" ] && test "$got" "$2" "$3"
}

# alert_state <fires|quiet> <경보> <나이 값> <평가 시각>: 나이가 그 값에 머문 주 서버 하나로 규칙을 평가
alert_state() {
  local name=cnpg_pg_stat_archiver_seconds_since_last_archival
  mkdir -p "$tmp/rules"
  yq 'select(.metadata.name == "bot-platform-postgres-alerts") | .data."postgres.yaml"' \
    "$tmp/local.yaml" >"$tmp/rules/postgres.yaml"
  cat >"$tmp/rules/test.yaml" <<YAML
rule_files: [postgres.yaml]
evaluation_interval: 30s
tests:
  - interval: 30s
    input_series:
      - {series: '${name}{cluster="$pg",instance="$pg-1"}', values: '$3x30'}
    promql_expr_test:
      - expr: count(ALERTS{alertname="$2",alertstate="firing",severity="page",instance="$pg-1"}) or vector(0)
        eval_time: $4
        exp_samples: [{labels: '{}', value: $([ "$1" = fires ] && echo 1 || echo 0)}]
YAML
  promtool_test "$tmp/rules" || { echo "$2: 나이 $3, $4 뒤 $1 이어야 함"; return 1; }
}

# 규칙이 읽는 CNPG와 플러그인의 지표 이름이 실제 exporter에 있는지. 이름이 틀리면 경보가 조용히 울리지 않음
rule_metrics_are_exported() {
  local name names missing=
  scrape || return 1
  names=$(grep -oE '\b(cnpg|barman_cloud)_[a-z_]+' alerts/postgres.yaml | sort -u)
  [ -n "$names" ] || return 1
  for name in $names; do
    grep -qE "^$name(\{| )" "$tmp/metrics" || missing="$missing $name"
  done
  for name in 'cnpg_collector_sync_replicas{value="observed"}' 'cnpg_collector_sync_replicas{value="expected"}' \
    'cnpg_pg_settings_setting{name="max_connections"}'; do
    grep -qF "$name " "$tmp/metrics" || missing="$missing $name"
  done
  [ -z "$missing" ] || { echo "exporter에 없는 지표:$missing"; return 1; }
}

alert_thresholds() {
  alert_state quiet PostgresWalArchiveStale 300 5m &&
    alert_state fires PostgresWalArchiveStale 301 1m &&
    alert_state quiet PostgresWalArchiveStale -1 10m &&
    alert_state quiet PostgresWalArchiveNeverSucceeded -1 4m &&
    alert_state fires PostgresWalArchiveNeverSucceeded -1 6m &&
    alert_state quiet PostgresWalArchiveNeverSucceeded 10 10m
}

# 저장소를 실제로 멈추고 지표가 바뀌는지, 그 값으로 경보가 울리는지 봄
failing_archive_shows_in_metrics_and_alerts() {
  local failed since
  scrape || return 1
  failed=$(metric failed_count)
  [ "$(metric seconds_since_last_archival)" -le 300 ] || { echo "멈추기 전부터 아카이브가 밀림"; return 1; }
  alert_state quiet PostgresWalArchiveStale "$(metric seconds_since_last_archival)" 1m || return 1

  k scale deployment/bot-platform-s3-all-in-one --replicas=0 >/dev/null || return 1
  since=$SECONDS
  wait_until 420 "아카이브 나이 5분 초과" archive_metric seconds_since_last_archival -gt 300 || return 1
  echo "저장소를 멈춘 뒤 $((SECONDS - since))초에 나이 $(metric seconds_since_last_archival)초"
  alert_state fires PostgresWalArchiveStale "$(metric seconds_since_last_archival)" 1m || return 1
  # 저장소가 응답하지 않으면 업로드가 재시도를 마칠 때까지 실패로 세지 않아 나이보다 늦음
  wait_until 900 "실패 횟수 증가" archive_metric failed_count -gt "$failed" || return 1
  echo "저장소를 멈춘 뒤 $((SECONDS - since))초에 failed_count $(metric failed_count)"

  k scale deployment/bot-platform-s3-all-in-one --replicas=1 >/dev/null || return 1
  since=$SECONDS
  wait_until 600 "저장소 복귀 뒤 아카이브 재개" archive_metric seconds_since_last_archival -lt 60 || return 1
  echo "저장소를 다시 띄운 뒤 $((SECONDS - since))초에 나이 $(metric seconds_since_last_archival)초"
  alert_state quiet PostgresWalArchiveStale "$(metric seconds_since_last_archival)" 1m
}

diagnose() {
  echo "--- 진단"
  k get cluster,backup,pods,jobs -o wide
  k get events --sort-by=.lastTimestamp | tail -n 40
  k logs -l app.kubernetes.io/name=cloudnative-pg --tail=30
  k logs -l app.kubernetes.io/name=plugin-barman-cloud --tail=30
  k logs "$pg-1" -c plugin-barman-cloud --tail=40
  k logs -l "cnpg.io/cluster=$pg-restore" --all-containers --prefix --tail=40
  k logs -l "app.kubernetes.io/name=$pg-heartbeat" --tail=10
  k logs job/bot-platform-bucket-hook --tail=20
}

run=0
# 앞 단계가 남긴 클러스터 상태를 다음 단계가 쓰므로 실패하면 멈춤
step() {
  run=$((run + 1))
  if "$@"; then
    echo "ok $1 (${SECONDS}초)"
  else
    echo "FAIL $1"
    [ -z "$kind_name" ] || diagnose
    exit 1
  fi
}

step render_checks
step comparison_reports_extra_and_missing_rows
if [ "$mode" = render ]; then
  echo "${run}개 실행, 0개 실패. 클러스터 테스트는 돌리지 않음(render)"
  exit 0
fi
step create_cluster
step base_backup_and_wal_reach_the_store
step restores_rows_as_of_target
step heartbeat_moves_wal_while_idle
step heartbeat_role_only_updates_the_time
step old_snapshot_backups_are_deleted
step rule_metrics_are_exported
step alert_thresholds
step failing_archive_shows_in_metrics_and_alerts
echo "${run}개 실행, 0개 실패"
