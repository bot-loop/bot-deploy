#!/usr/bin/env bash
# Postgres 접속 TLS와 감사 로그. 렌더링 검사, kind, Compose 순으로 확인
# 사용법: tests/pg-security.sh [render]
#   인자 없음: 전부. 노드 4개(제어부 1, 워커 3)짜리 kind 클러스터와 임시 Compose 프로젝트를 만들고 끝나면 지움
#   render: 클러스터가 필요 없는 검사만
# 값과 이유: docs/design/postgres.md 「보안」
# 테스트 함수는 아래 step이 이름으로 부름. 작은따옴표 안의 $는 컨테이너의 셸이 풂.
# A && B || { ...; }는 둘 중 하나라도 실패하면 진단을 남기고 실패함
# shellcheck disable=SC2015,SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
ns=bot-platform
pg=ontology-pg
db=ontology
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# CI는 레지스트리에서 받고, 이미지를 미리 넣은 곳은 PULL=never
pull=${PULL:-missing}

mode=${1:-all}
case "$mode" in
  all) tools="helm yq python3 kind kubectl docker crane openssl" ;;
  render) tools="helm yq python3" ;;
  *) echo "사용법: tests/pg-security.sh [render]" >&2; exit 2 ;;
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
project=
# 맥의 VM은 홈 폴더만 공유하므로 저장소 안(git 밖)에 둠
work=$PWD/out/pgsec$$
cleanup() {
  [ -z "$kind_name" ] || kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig"
  if [ -n "$project" ]; then
    dc down -v --timeout 5 >/dev/null 2>&1
    rm -rf "${work:?}"
  fi
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# shellcheck source=tests/lib/cnpg-backup.sh
. tests/lib/cnpg-backup.sh

render_checks() {
  PYTHONUTF8=1 python3 - <<'PY'
import copy
import json
import subprocess
import sys

CHART = "charts/bot-platform"
TARGETS = {
    "company": ["-f", "values-company.yaml", "-f", "tests/fixtures/values/company-site.yaml"],
    "local": ["-f", "values-local.yaml"],
}
CLUSTERS = ["langfuse", "ontology", "runtime", "temporal"]
CA_FILE = "/etc/temporal/tls/postgres/ca.crt"


def check(ok, message):
    if not ok:
        raise AssertionError(message)


def same(got, want, where):
    check(got == want, f"{where}: 기대 {want}, 실제 {got}")


def output(args, **kwargs):
    out = subprocess.run(args, capture_output=True, text=True, **kwargs)
    check(out.returncode == 0, out.stderr)
    return out.stdout


def parse(text):
    return json.loads(output(["yq", "-o=json", "."], input=text))


def render(target, *extra):
    text = output(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *TARGETS[target], *extra])
    docs = [json.loads(line) for line in output(["yq", "-o=json", "-I0", "."], input=text).splitlines()]
    return {(d["kind"], d["metadata"]["name"]): d for d in docs if d}


DOCS = {target: render(target) for target in TARGETS}


def clusters():
    for target, docs in DOCS.items():
        found = {n.removesuffix("-pg"): d["spec"] for (k, n), d in docs.items()
                 if k == "Cluster" and d["apiVersion"].startswith("postgresql.cnpg.io/")}
        same(sorted(found), CLUSTERS, f"{target} 클러스터")
        for key, spec in found.items():
            yield f"{target}/{key}-pg", docs, key, spec


def certificate(docs, name, where):
    check(("Certificate", name) in docs, f"{where}: Certificate {name}이 없음")
    spec = docs["Certificate", name]["spec"]
    same(spec["secretName"], name, where)
    return spec


def reloads(spec, where):
    # 라벨이 없으면 CNPG가 갱신된 인증서를 읽지 않음
    check("cnpg.io/reload" in spec["secretTemplate"]["labels"], f"{where}: cnpg.io/reload 라벨이 없음")


def server_certificate_comes_from_cert_manager():
    for where, docs, key, spec in clusters():
        certs = spec.get("certificates") or {}
        same([certs.get("serverTLSSecret"), certs.get("serverCASecret")], [f"{key}-pg-server-tls"] * 2, where)
        cert = certificate(docs, f"{key}-pg-server-tls", where)
        reloads(cert, where)
        same(cert["usages"], ["server auth"], where)
        for host in ("rw", "r", "ro"):
            check(f"{key}-pg-{host}" in cert["dnsNames"], f"{where}: SAN에 {key}-pg-{host}가 없음")


def replication_trusts_only_its_own_ca():
    for where, docs, key, spec in clusters():
        certs = spec.get("certificates") or {}
        name, ca = f"{key}-pg-replication-tls", f"{key}-pg-client-ca"
        same([certs.get("replicationTLSSecret"), certs.get("clientCASecret")], [name, name], where)
        cert = certificate(docs, name, where)
        reloads(cert, where)
        same([cert["commonName"], cert["usages"]], ["streaming_replica", ["client auth"]], where)
        same([cert["issuerRef"]["kind"], cert["issuerRef"]["name"]], ["Issuer", ca], where)
        same(docs["Issuer", ca]["spec"], {"ca": {"secretName": ca}}, where)
        root = certificate(docs, ca, where)
        same([root.get("isCA"), root["privateKey"]["rotationPolicy"]], [True, "Never"], where)
        same([root["issuerRef"]["kind"], root["issuerRef"]["name"]], ["Issuer", "pg-selfsigned"], where)


def certificates_are_issued_before_clusters():
    # 함께 만들면 인증서가 늦을 때 CNPG의 재시도 간격만큼 설치가 멈춤
    for target, docs in DOCS.items():
        first = render(target, "--set", "tags.data=false")
        same([n for k, n in first if k == "Cluster"], [], f"{target} 1단계의 Cluster")
        want = {c for (k, n), d in docs.items() if k == "Cluster" and "certificates" in d["spec"]
                for c in d["spec"]["certificates"].values()}
        same(len(want), 2 * len(CLUSTERS), f"{target} Cluster가 읽는 Secret")
        missing = sorted(want - {n for k, n in first if k == "Certificate"})
        same(missing, [], f"{target} 1단계에 없는 인증서")


def plaintext_is_rejected():
    for where, _, _, spec in clusters():
        same(spec["postgresql"].get("pg_hba"),
             ["hostssl all all all scram-sha-256", "host all all all reject"], where)


def ddl_and_role_are_audited():
    for where, docs, key, spec in clusters():
        parameters = spec["postgresql"]["parameters"]
        same(parameters.get("pgaudit.log"), "ddl, role", where)
        same(parameters.get("pgaudit.role"), "action_audit" if key == "ontology" else None, where)


def action_audit_role_cannot_log_in():
    for target, docs in DOCS.items():
        role = docs["DatabaseRole", "action-audit"]["spec"]
        same([role["cluster"]["name"], role["name"], role["login"]], ["ontology-pg", "action_audit", False], target)
        members = [n for (k, n), d in docs.items() if k == "DatabaseRole" and "action_audit" in d["spec"].get("inRoles", [])]
        same(members, [], f"{target} action_audit의 구성원")


def temporal_verifies_database_certificate():
    for target, docs in DOCS.items():
        config = docs["ConfigMap", "bot-platform-temporal-config"]["data"]["config_template.yaml"]
        # Temporal의 템플릿 구문은 YAML이 아님
        config = "\n".join(line for line in config.splitlines() if "{{" not in line)
        stores = parse(config)["persistence"]["datastores"]
        same(sorted(stores), ["default", "visibility"], target)
        for name, store in stores.items():
            same(store["sql"].get("tls"),
                 {"enabled": True, "enableHostVerification": True, "caFile": CA_FILE}, f"{target}/{name}")
        checked = 0
        for (kind, name), doc in docs.items():
            if "temporal" not in name or kind not in ("Deployment", "Job"):
                continue
            pod = doc["spec"]["template"]["spec"]
            for c in pod.get("initContainers", []) + pod["containers"]:
                env = {e["name"]: e.get("value") for e in c.get("env") or []}
                if "SQL_HOST" not in env and "TEMPORAL_DEFAULT_STORE_PASSWORD" not in env:
                    continue
                where = f"{target}/{name}/{c['name']}"
                if "SQL_HOST" in env:
                    same([env.get(k) for k in ("SQL_TLS", "SQL_TLS_CA_FILE", "SQL_TLS_DISABLE_HOST_VERIFICATION")],
                         ["true", CA_FILE, "false"], where)
                volume = [m["name"] for m in c.get("volumeMounts", []) if m["mountPath"] == "/etc/temporal/tls/postgres"]
                same(len(volume), 1, f"{where} CA 마운트")
                secret = [v["secret"] for v in pod["volumes"] if v["name"] == volume[0]]
                # 서버의 비밀 키를 클라이언트에 주지 않음
                same(secret, [{"secretName": "temporal-pg-server-tls",
                               "items": [{"key": "ca.crt", "path": "ca.crt"}]}], where)
                checked += 1
        same(checked, 6, f"{target} Temporal 서버 넷과 스키마 컨테이너 둘")


def audit_log_is_kept_until_delivered():
    for target, docs in DOCS.items():
        config = parse(docs["ConfigMap", "pg-audit"]["data"]["collector.yaml"])
        reader = config["receivers"]["file_log"]
        same(reader["include"], [f"/var/log/pods/bot-platform_*-pg-*_*/postgres/*.log{s}" for s in ("", ".*")], target)
        same([reader["start_at"], reader["storage"]], ["beginning", "file_storage"], target)
        same(reader["retry_on_failure"], {"enabled": True, "max_elapsed_time": "0s"}, target)
        same(config["connectors"]["failover"]["sending_queue"], {"enabled": False}, target)
        same(config["exporters"]["opensearch"]["sending_queue"], {"enabled": False}, target)
        same(config["service"]["pipelines"], {
            "logs/pods": {"receivers": ["file_log"], "exporters": ["failover"]},
            "logs/opensearch": {"receivers": ["failover"], "exporters": ["opensearch"]},
        }, target)
        pod = docs["DaemonSet", "pg-audit"]["spec"]["template"]["spec"]
        check("--feature-gates=stanza.synchronousLogEmitter" in pod["containers"][0]["args"], f"{target}: 동기 전송이 꺼짐")
        same(pod["tolerations"], [{"operator": "Exists"}], target)
        directory = config["extensions"]["file_storage"]["directory"]
        volume = next(m["name"] for m in pod["containers"][0]["volumeMounts"] if m["mountPath"] == directory)
        check("hostPath" in next(v for v in pod["volumes"] if v["name"] == volume), f"{target}: 읽은 위치가 파드와 함께 사라짐")


def compose_delivers_the_same_way():
    # 읽는 방법만 다르고 보내는 방법은 Helm과 같음
    with open("compose/postgres/audit.yaml", encoding="utf-8") as f:
        config = parse(f.read())
    want = parse(DOCS["local"]["ConfigMap", "pg-audit"]["data"]["collector.yaml"])
    reader, helm = (c.pop("receivers")["file_log"] for c in (config, want))
    same(config, want, "compose")
    keys = ("start_at", "storage", "retry_on_failure")
    same([reader.get(k) for k in keys], [helm[k] for k in keys], "compose 읽기")
    service = parse(output(["yq", "-o=json", "explode(.) | .services.pg-audit", "compose/data.yaml"]))
    check("--feature-gates=stanza.synchronousLogEmitter" in service["command"], "compose: 동기 전송이 꺼짐")
    check(f"${{PG_AUDIT_DATA:?}}:{config['extensions']['file_storage']['directory']}" in service["volumes"],
          "compose: 읽은 위치가 컨테이너와 함께 사라짐")


def audit_log_is_kept_13_months():
    for target, docs in DOCS.items():
        data = docs["ConfigMap", "pg-audit"]["data"]
        policy = json.loads(data["retention.json"])["policy"]
        transitions = [t for s in policy["states"] for t in s["transitions"]]
        # 월별 색인의 마지막 날 기록까지 13개월(최대 397일)
        same(transitions, [{"state_name": "delete", "conditions": {"min_index_age": f"{31 + 397}d"}}], target)
        same([p for t in policy["ism_template"] for p in t["index_patterns"]], ["pg-audit-*"], target)
        same(json.loads(data["index.json"])["index_patterns"], ["pg-audit-*"], target)
        exporter = parse(data["collector.yaml"])["exporters"]["opensearch"]
        same([exporter["logs_index"], exporter["logs_index_time_format"]], ["pg-audit", "yyyy.MM"], target)


def checks_report_bad_specs():
    """렌더링 결과 하나를 잘못된 값으로 바꿔 넣고 해당 검사가 보고하는지 확인"""
    global DOCS
    good = DOCS

    def spec(kind, name):
        return DOCS["company"][kind, name]["spec"]

    cases = [
        ("reject 없음", plaintext_is_rejected,
         lambda: spec("Cluster", "temporal-pg")["postgresql"]["pg_hba"].pop()),
        ("reject가 먼저", plaintext_is_rejected,
         lambda: spec("Cluster", "temporal-pg")["postgresql"]["pg_hba"].reverse()),
        ("ddl 없음", ddl_and_role_are_audited,
         lambda: spec("Cluster", "temporal-pg")["postgresql"]["parameters"].update({"pgaudit.log": "role"})),
        ("운영자의 서버 인증서", server_certificate_comes_from_cert_manager,
         lambda: spec("Cluster", "temporal-pg")["certificates"].pop("serverTLSSecret")),
        ("플랫폼 CA가 발급한 복제 인증서", replication_trusts_only_its_own_ca,
         lambda: spec("Certificate", "temporal-pg-replication-tls")
         .update(issuerRef={"kind": "ClusterIssuer", "name": "local-ca"})),
        ("서버 키까지 마운트", temporal_verifies_database_certificate,
         lambda: [v["secret"].pop("items") for v in
                  spec("Deployment", "bot-platform-temporal-history")["template"]["spec"]["volumes"]
                  if v.get("secret", {}).get("secretName") == "temporal-pg-server-tls"]),
    ]
    for label, test, change in cases:
        DOCS = copy.deepcopy(good)
        try:
            change()
            try:
                test()
            except AssertionError as e:
                check("temporal" in str(e), f"{label}: 다른 이유로 실패함: {e}")
            else:
                raise AssertionError(f"{label}: {test.__name__}이 통과함")
        finally:
            DOCS = good


TESTS = [
    server_certificate_comes_from_cert_manager, replication_trusts_only_its_own_ca,
    certificates_are_issued_before_clusters, plaintext_is_rejected,
    ddl_and_role_are_audited, action_audit_role_cannot_log_in, temporal_verifies_database_certificate,
    audit_log_is_kept_until_delivered, compose_delivers_the_same_way, audit_log_is_kept_13_months, checks_report_bad_specs,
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

primary() { k get cluster "$pg" -o jsonpath='{.status.currentPrimary}'; }
# sql <구문>: 주 서버에서 superuser로
sql() { k exec "$(primary)" -c postgres -- psql -qXAt -v ON_ERROR_STOP=1 -d "$db" -c "$1"; }
sql_is() { [ "$(sql "$1" 2>/dev/null)" = "$2" ]; }
# client <접속 문자열에 더할 값> <구문>: 다른 파드에서 앱 역할로
client() { k exec client -- psql -qXAt -v ON_ERROR_STOP=1 "host=$pg-rw dbname=$db user=$db $1" -c "$2"; }

# refused <stderr에 있어야 하는 문구> <명령>...
refused() {
  local want=$1
  shift
  if "$@" >"$tmp/refused" 2>&1; then
    cat "$tmp/refused"
    echo "거부하지 않음: $*"
    return 1
  fi
  grep -qF -- "$want" "$tmp/refused" || { cat "$tmp/refused"; echo "문구가 없음: $want"; return 1; }
}

create_cluster() {
  local operator
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=pg-security-$$
  printf '%s\n' 'kind: Cluster' 'apiVersion: kind.x-k8s.io/v1alpha4' \
    'nodes: [{role: control-plane}, {role: worker}, {role: worker}, {role: worker}]' >"$tmp/kind.yaml"
  kind create cluster --name "$kind_name" --image "$node_image" --config "$tmp/kind.yaml" --wait 180s || return 1

  preload_images cloudnative-pg postgresql opensearch busybox opentelemetry-collector-contrib || return 1
  install_cert_manager || return 1
  operator=$(yq '.dependencies[] | select(.name == "cloudnative-pg") | "cloudnative-pg-" + .version + ".tgz"' \
    "$chart/Chart.yaml")
  yq '.["cloudnative-pg"]' "$chart/values.yaml" >"$tmp/operator.yaml"
  helm install cnpg "$chart/charts/$operator" -n "$ns" --create-namespace \
    -f "$tmp/operator.yaml" --wait --timeout 180s >/dev/null
}

# 로컬 값에서 ontology-pg만 3인스턴스로 바꿔 복제까지 봄. 백업은 tests/cnpg-pitr.sh가 보므로 뺌
install() {
  helm template bot-platform "$chart" -n "$ns" -f values-local.yaml --set postgres.clusters.ontology.instances=3 \
    --set postgres.clusters.ontology.resources.requests.memory=256Mi |
    yq 'select((.metadata.name | test("^(ontology-|action-audit$|pg-selfsigned|pg-audit|opensearch-cluster-master)")) and
      .kind != "NetworkPolicy" and .kind != "ScheduledBackup") |
      del(select(.kind == "Cluster") | .spec.plugins, select(.kind == "Cluster") | .spec.backup)' >"$tmp/install.yaml" || return 1
  printf 'Aa1-%s' "$(openssl rand -hex 16)" >"$tmp/password"
  k create secret generic opensearch-admin --from-file="password=$tmp/password" >/dev/null || return 1
  apply_certificates "$tmp/install.yaml" || return 1
  wait_until 60 "리소스 적용" k apply -f "$tmp/install.yaml" || return 1
  k wait "cluster/$pg" --for=condition=Ready --timeout=600s || return 1
  wait_until 300 "대기 서버 둘" sql_is "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'" 2 || return 1
  k wait databaserole --all --for=jsonpath='{.status.applied}'=true --timeout=180s || return 1
  k apply -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata:
  name: client
spec:
  terminationGracePeriodSeconds: 0
  containers:
    - name: client
      image: $(yq 'select(.kind == "Cluster") | .spec.imageName' "$tmp/install.yaml")
      command: [sleep, infinity]
      env:
        - name: PGPASSWORD
          valueFrom: {secretKeyRef: {name: ${pg}-app, key: password}}
      volumeMounts: [{name: ca, mountPath: /ca}]
  volumes:
    - name: ca
      secret: {secretName: ${pg}-server-tls, items: [{key: ca.crt, path: ca.crt}]}
YAML
  k wait --for=condition=Ready pod/client --timeout=120s
}

plaintext_connection_is_refused() {
  client "sslmode=verify-full sslrootcert=/ca/ca.crt" \
    "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()" >"$tmp/ssl" || return 1
  [ "$(cat "$tmp/ssl")" = t ] || { echo "TLS가 아님"; cat "$tmp/ssl"; return 1; }
  refused "no encryption" client sslmode=disable "SELECT 1"
}

replication_uses_cert_manager_certificate() {
  sql_is "SELECT count(*) FROM pg_stat_replication JOIN pg_stat_ssl USING (pid)
    WHERE ssl AND client_dn = '/CN=streaming_replica' AND issuer_dn = '/CN=$pg-client-ca'" 2 ||
    { sql "SELECT application_name, ssl, client_dn, issuer_dn FROM pg_stat_replication JOIN pg_stat_ssl USING (pid)"; return 1; }
}

# 이름이 같아도 플랫폼 CA가 발급한 인증서로는 복제에 접속하지 못함
replication_refuses_other_ca() {
  k apply -f - >/dev/null <<'YAML' || return 1
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: forged
spec:
  secretName: forged
  commonName: streaming_replica
  usages: [client auth]
  privateKey: {algorithm: ECDSA, size: 256}
  issuerRef: {kind: ClusterIssuer, name: local-ca}
YAML
  k wait certificate/forged --for=condition=Ready --timeout=60s >/dev/null || return 1
  replicate_as "$pg-replication-tls" >"$tmp/replicate" 2>&1 ||
    { cat "$tmp/replicate"; echo "맞는 인증서로 접속하지 못함"; return 1; }
  refused "unknown ca" replicate_as forged
}
replicate_as() {
  local key
  for key in tls.crt tls.key; do
    k get secret "$1" -o "go-template={{index .data \"$key\" | base64decode}}" |
      k exec -i client -- sh -c "umask 077; cat >/tmp/$key" || return 1
  done
  k exec client -- psql -qXAt "host=$pg-rw user=streaming_replica replication=yes sslmode=verify-full \
    sslrootcert=/ca/ca.crt sslcert=/tmp/tls.crt sslkey=/tmp/tls.key" -c IDENTIFY_SYSTEM
}

# audited <yq 조건>: 주 서버의 표준 출력에 조건에 맞는 pgAudit 기록이 있는지
audited() {
  k logs "$(primary)" -c postgres >"$tmp/log" || return 1
  grep '"logger":"pgaudit"' "$tmp/log" >"$tmp/audit" || return 1
  [ -n "$(yq -p=json -o=json -I0 ".record.audit | select($1)" "$tmp/audit")" ]
}

ddl_is_audited() {
  client sslmode=require "CREATE TABLE ddl_probe (id int)" || return 1
  wait_until 30 "CREATE TABLE의 감사 기록" audited \
    '.audit_type == "SESSION" and .class == "DDL" and .command == "CREATE TABLE" and .object_name == "public.ddl_probe"' ||
    { tail -n 5 "$tmp/audit"; return 1; }
}

passwords_are_not_logged() {
  # pgAudit은 password라는 낱말 뒤를 가리므로 역할 이름에 그 낱말을 넣지 않음
  sql "CREATE ROLE login_probe LOGIN PASSWORD 'leak-create'" &&
    sql "alter role login_probe password 'leak-alter'" || return 1
  wait_until 30 "ALTER ROLE의 감사 기록" audited '.class == "ROLE" and .command == "ALTER ROLE" and (.statement | test("REDACTED"))' ||
    { tail -n 5 "$tmp/audit"; return 1; }
  audited '.class == "ROLE" and .command == "CREATE ROLE" and (.statement | test("login_probe"))' ||
    { tail -n 5 "$tmp/audit"; return 1; }
  if grep -n 'leak-' "$tmp/log"; then echo "로그에 비밀번호가 있음"; return 1; fi
}

action_records_are_audited() {
  client sslmode=require "CREATE TABLE obj_outcome (id int); CREATE TABLE other_probe (id int)" || return 1
  # 마이그레이션 Job이 하는 일
  k exec -i "$(primary)" -c postgres -- psql -Xq1 -v ON_ERROR_STOP=1 -d "$db" -c "SET ROLE $db" -f - \
    <"sql/roles/$db.sql" || return 1
  client sslmode=require "INSERT INTO other_probe VALUES (1)" || return 1
  client sslmode=require "INSERT INTO obj_outcome VALUES (1)" &&
    client sslmode=require "UPDATE obj_outcome SET id = 2" || return 1
  wait_until 30 "UPDATE의 객체 감사 기록" audited \
    '.audit_type == "OBJECT" and .class == "WRITE" and .command == "UPDATE" and .object_name == "public.obj_outcome"' ||
    { tail -n 5 "$tmp/audit"; return 1; }
  audited '.audit_type == "OBJECT" and .command == "INSERT" and .object_name == "public.obj_outcome"' ||
    { echo "INSERT의 기록이 없음"; return 1; }
  if audited '.command == "INSERT" and .object_name == "public.other_probe"'; then
    echo "액션 기록이 아닌 표의 쓰기가 기록됨"
    return 1
  fi
}

# os <경로>: OpenSearch에 묻기
os() {
  local exec=(k exec opensearch-cluster-master-0 -c opensearch --)
  [ -n "$kind_name" ] || exec=(dc exec -T opensearch)
  "${exec[@]}" sh -c 'password=${OPENSEARCH_INITIAL_ADMIN_PASSWORD:-$(cat /run/secrets/opensearch-admin-password)}
    curl -sSk --fail-with-body --max-time 20 -u "admin:$password" "https://localhost:9200/$1"' sh "$1"
}
# stored <구문에 든 낱말>: 감사 색인에 그 구문이 있는지
stored() {
  os "pg-audit-*/_search?q=record.audit.statement:$1" 2>/dev/null |
    yq -p=json -e '.hits.total.value > 0' >/dev/null 2>&1
}
retained() {
  os '_plugins/_ism/explain/pg-audit-*' >"$tmp/explain" 2>/dev/null || return 1
  yq -p=json -e '[to_entries[] | select(.key | test("^pg-audit-")) | .value.policy_id] | unique | join(",") | . == "pg-audit"' \
    "$tmp/explain" >/dev/null 2>&1
}

audit_log_reaches_opensearch() {
  k rollout status statefulset/opensearch-cluster-master --timeout=600s &&
    k rollout status daemonset/pg-audit --timeout=600s || return 1
  wait_until 120 "감사 기록 도착" stored ddl_probe || return 1
  wait_until 60 "역할 변경 기록 도착" stored login_probe || return 1
  wait_until 180 "색인의 보관 정책" retained || { cat "$tmp/explain"; return 1; }
  if os 'pg-audit-*/_search?size=1000' | grep -o 'leak-[a-z]*'; then echo "OpenSearch에 비밀번호가 있음"; return 1; fi
}

# OpenSearch가 멈춘 동안의 기록을 수집기까지 다시 시작한 뒤에 보냄
audit_log_survives_outage() {
  k scale statefulset opensearch-cluster-master --replicas=0 >/dev/null &&
    k wait --for=delete pod/opensearch-cluster-master-0 --timeout=180s || return 1
  client sslmode=require "CREATE TABLE outage_probe (id int)" || return 1
  # 수집기가 읽고 보내기에 실패할 시간
  sleep 15
  k delete pod -l app.kubernetes.io/name=pg-audit >/dev/null || return 1
  k scale statefulset opensearch-cluster-master --replicas=1 >/dev/null || return 1
  k rollout status statefulset/opensearch-cluster-master --timeout=600s &&
    k rollout status daemonset/pg-audit --timeout=600s || return 1
  wait_until 180 "중단 중의 감사 기록 도착" stored outage_probe
}

# 환경을 비워 셸 변수를 막음
dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$project" \
    --env-file env/local.env --env-file "$work/env" -f compose/compose.yaml "$@"
}
dc_sql() { dc exec -T -u postgres "$1" psql -XAtq -v ON_ERROR_STOP=1 -d "$2" -c "$3"; }

compose_starts() {
  kind delete cluster --name "$kind_name" --kubeconfig "$tmp/kubeconfig" && kind_name= || return 1
  project=pgsec$$
  mkdir -p "$work" || return 1
  yq -r '.secrets[].keys[] | .env // ""' secrets.schema.yaml | grep . | while read -r name; do
    # OpenSearch는 대소문자, 숫자, 기호가 섞인 비밀번호만 받음
    printf '%s=Aa1-%s\n' "$name" "$(openssl rand -hex 16)"
  done >"$work/dotenv"
  chmod 600 "$work/dotenv"
  printf 'BOT_SECRETS_DIR=%s\n' "$work/secrets" >"$work/env"
  local/secrets.sh files --env "$work/dotenv" --out "$work/secrets" >/dev/null &&
    compose/tls/certs.sh issue "$work/secrets" >/dev/null || return 1
  # secrets-owner가 소유자를 바꾸면 호스트에서 읽지 못함
  cp -R "$work/secrets" "$tmp/secrets" || return 1
  dc up -d --wait --wait-timeout 300 --quiet-pull --pull "$pull" temporal langfuse-pg pg-audit >"$tmp/up" 2>&1 ||
    { cat "$tmp/up"; dc logs --tail 40; return 1; }
}

compose_temporal_uses_tls() {
  [ "$(dc_sql temporal-pg temporal "SELECT count(*) > 0 AND bool_and(ssl) FROM pg_stat_ssl
    JOIN pg_stat_activity USING (pid) WHERE usename = 'temporal'")" = t ] || { echo "TLS가 아닌 Temporal 접속"; return 1; }
}

# runtime-pg와 ontology-pg는 tests/roles.sh가 봄
compose_plaintext_is_refused() {
  local name
  for name in temporal langfuse; do
    dc_client "$name" verify-full >/dev/null && refused "no encryption" dc_client "$name" disable || return 1
  done
}
dc_client() {
  dc exec -T -e PGPASSWORD="$(cat "$tmp/secrets/$1-pg-app/password")" -e PGSSLROOTCERT=/run/secrets/pg-tls-ca "$1-pg" \
    psql -XAtq -d "host=$1-pg-rw dbname=$1 user=$1 sslmode=$2" -c 'SELECT 1'
}

# 여러 줄과 16KiB를 넘는 구문도 한 건으로 들어가야 함
compose_audit_log_reaches_opensearch() {
  local body
  body=$(head -c 40000 /dev/zero | tr '\0' x)
  dc_sql temporal-pg temporal "CREATE TABLE compose_probe (
    id int DEFAULT 1, note text DEFAULT 'a \"b\"')" &&
    printf "CREATE FUNCTION long_probe() RETURNS int LANGUAGE sql AS 'SELECT 1 /* %s */\n -- long_end';" "$body" |
    dc exec -T -u postgres temporal-pg psql -Xq -v ON_ERROR_STOP=1 -d temporal &&
    dc_sql langfuse-pg langfuse "CREATE ROLE login_probe LOGIN PASSWORD 'leak-compose'" || return 1
  # 처음에는 이 서버의 컨테이너 로그를 모두 읽음
  wait_until 300 "여러 줄 구문의 기록" stored compose_probe || return 1
  wait_until 60 "긴 구문의 기록" stored long_end || return 1
  wait_until 60 "역할 변경 기록" stored login_probe || return 1
  wait_until 180 "색인의 보관 정책" retained || { cat "$tmp/explain"; return 1; }
  os 'pg-audit-*/_search?size=1000' >"$tmp/found" || return 1
  if grep -o 'leak-[a-z]*' "$tmp/found"; then echo "OpenSearch에 비밀번호가 있음"; return 1; fi
  yq -p=json -o=json -I0 '.hits.hits[]._source' "$tmp/found" >"$tmp/records"
  [ "$(yq -p=json -oy 'select(.unparsed != null)' "$tmp/records")" = "" ] || { echo "나누지 못한 기록이 있음"; head -c 2000 "$tmp/records"; return 1; }
  yq -p=json -o=json -I0 'select(.record.audit.object_name == "public.compose_probe")' "$tmp/records" >"$tmp/record"
  [ "$(yq -p=json -oy '[.logging_pod, .record.database_name, .record.audit.audit_type, .record.audit.command] | join(" ")' "$tmp/record")" = \
    "temporal-pg temporal SESSION CREATE TABLE" ] || { echo "기록의 필드가 다름"; cat "$tmp/record"; return 1; }
}

compose_audit_log_survives_outage() {
  dc stop opensearch >"$tmp/out" 2>&1 || { cat "$tmp/out"; return 1; }
  dc_sql temporal-pg temporal "CREATE TABLE outage_probe (id int)" || return 1
  sleep 15
  dc restart --no-deps pg-audit >"$tmp/out" 2>&1 &&
    dc up -d --wait --wait-timeout 300 --no-deps --no-recreate opensearch >>"$tmp/out" 2>&1 || { cat "$tmp/out"; return 1; }
  wait_until 180 "중단 중의 감사 기록 도착" stored outage_probe || return 1
  [ "$(docker inspect -f '{{.RestartCount}}' "$(dc ps -q pg-audit)")" = 0 ] || { echo "수집기가 스스로 다시 시작함"; return 1; }
}

diagnose() {
  echo "--- 진단"
  k get cluster,certificate,databaserole,pods -o wide
  k get cluster "$pg" -o jsonpath='{.status.phase}: {.status.phaseReason}{"\n"}'
  k get events --sort-by=.lastTimestamp | tail -n 40
  k logs -l app.kubernetes.io/name=cloudnative-pg --tail=30
  k logs -l app.kubernetes.io/name=pg-audit --all-containers --prefix --tail=20
}

run=0
# 앞 단계가 남긴 상태를 다음 단계가 쓰므로 실패하면 멈춤
step() {
  run=$((run + 1))
  if "$@"; then
    echo "ok $1"
  else
    echo "FAIL $1"
    if [ -n "$kind_name" ]; then diagnose; elif [ -n "$project" ]; then dc ps -a; dc logs --tail 40 pg-audit pg-audit-index; fi
    exit 1
  fi
}

step render_checks
if [ "$mode" = render ]; then
  echo "${run}개 실행, 0개 실패. 클러스터 테스트는 돌리지 않음(render)"
  exit 0
fi
for t in create_cluster install plaintext_connection_is_refused replication_uses_cert_manager_certificate \
  replication_refuses_other_ca ddl_is_audited passwords_are_not_logged action_records_are_audited \
  audit_log_reaches_opensearch audit_log_survives_outage \
  compose_starts compose_temporal_uses_tls compose_plaintext_is_refused \
  compose_audit_log_reaches_opensearch compose_audit_log_survives_outage; do
  step "$t"
done
echo "${run}개 실행, 0개 실패"
