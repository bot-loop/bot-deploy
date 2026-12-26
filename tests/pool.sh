#!/usr/bin/env bash
# 연결 풀(PgBouncer) 확인. 결정과 측정값은 docs/design/postgres.md 「연결 풀」
# 사용법: tests/pool.sh [render|compose|kind]
#   인자 없음  전부
#   render     두 값 파일의 렌더링과 Compose 설정 대조. 컨테이너를 띄우지 않음
#   compose    Compose의 PgBouncer에 상한을 넘는 요청과 prepared statement를 보냄
#   kind       노드 4개(제어부 1, 워커 3)짜리 클러스터에서 Pooler의 라우팅과 장애 조치를 확인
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
  all) need docker helm yq python3 openssl kind kubectl crane ;;
  render) need docker helm yq python3 ;;
  compose) need docker yq openssl ;;
  kind) need docker helm yq python3 openssl kind kubectl crane ;;
  *) echo "사용법: tests/pool.sh [render|compose|kind]" >&2; exit 2 ;;
esac
chart=charts/bot-platform
if [ "$mode" != compose ]; then
  while read -r archive; do
    [ -f "$chart/charts/$archive" ] || { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
  done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")
fi

ns=bot-platform
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
# 서버 장애 RTO(ADR-0004)
rto_ms=120000
# 맥의 컨테이너 VM은 임시 폴더를 공유하지 않을 수 있어 저장소 안에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/pool-test.XXXXXX")
project=pool-test-$$
kind_name=
cleanup() {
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
is() { [ "$1" = "$2" ] || { echo "기대값 $1"; echo "실제 값 $2"; return 1; }; }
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
# scenario <이름>...: 앞 단계의 상태를 다음 단계가 쓰므로 실패하면 멈춤
scenario() {
  local t before=$failed
  for t in "$@"; do
    run "$t"
    [ "$failed" -eq "$before" ] || return 1
  done
}

# --- 렌더링

render_checks() {
  env -i PATH="$PATH" HOME="$HOME" docker compose --env-file env/local.env -f compose/compose.yaml config --format json \
    >"$tmp/compose.json" || return 1
  PYTHONUTF8=1 python3 - "$tmp/compose.json" <<'PY'
import configparser
import json
import pathlib
import re
import subprocess
import sys

CHART = "charts/bot-platform"
TARGETS = {
    "company": ["-f", "values-company.yaml", "-f", "tests/fixtures/values/company-site.yaml"],
    "local": ["-f", "values-local.yaml"],
}
STANDBY = ["--set", "postgres.replica.self=b,postgres.replica.peer=a,postgres.replica.primary=a",
           "--set", "postgres.replica.peerStore.endpointURL=https://s3.example.com,postgres.replica.peerStore.bucket=peer"]
# 풀 이름 -> (Compose의 [databases] 항목, Compose가 보는 서버)
POOLS = {
    "runtime-pooler-rw": ("runtime", "runtime-pg-rw"),
    "ontology-pooler-rw": ("ontology", "ontology-pg-rw"),
    "ontology-pooler-ro": ("ontology_ro", "ontology-pg-rw"),
}
# Compose에만 적는 값. 쿠버네티스에서는 CNPG가 정함
# https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/pkg/management/pgbouncer/config/config.go
BY_CNPG = {"listen_addr", "listen_port", "unix_socket_dir", "auth_type", "auth_file", "client_tls_cert_file",
           "client_tls_key_file", "server_tls_ca_file", "ignore_startup_parameters"}
BY_POOL = {"max_db_connections", "default_pool_size"}
# 비밀번호 해시를 읽는 함수와 그 권한. 만든 함수는 PUBLIC이 실행할 수 있으므로 회수가 생성 뒤에 와야 함
AUTH_SQL = [
    "CREATE ROLE cnpg_pooler_pgbouncer WITH LOGIN",
    "GRANT CONNECT ON DATABASE postgres TO cnpg_pooler_pgbouncer",
    "CREATE FUNCTION public.user_search(uname text) RETURNS TABLE (usename name, passwd text)"
    " LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp"
    " AS 'SELECT usename, passwd FROM pg_catalog.pg_shadow WHERE usename=$1;'",
    "REVOKE ALL ON FUNCTION public.user_search(text) FROM PUBLIC",
    "GRANT EXECUTE ON FUNCTION public.user_search(text) TO cnpg_pooler_pgbouncer",
]
AUTH_NAMES = r"user_search|cnpg_pooler_pgbouncer|pg_shadow"
# 함수 이름을 적지 않고도 실행 권한을 주는 구문
WIDE_GRANTS = r"\b(functions|routines)\s+in\s+schema\b|\bdefault\s+privileges\b"


def check(ok, message):
    if not ok:
        raise AssertionError(message)


def same(got, want, where):
    check(got == want, f"{where}: 기대 {want}, 실제 {got}")


def helm(args):
    return subprocess.run(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *args],
                          capture_output=True, text=True)


def docs_of(args):
    out = helm(args)
    check(out.returncode == 0, out.stderr)
    lines = subprocess.run(["yq", "-o=json", "-I0", "."], input=out.stdout, capture_output=True, text=True, check=True)
    return [d for d in map(json.loads, lines.stdout.splitlines()) if d]


def rejects(args, wanted):
    out = helm([*TARGETS["local"], *args])
    check(out.returncode != 0, f"렌더링이 성공함: {args}")
    check(wanted in out.stderr, f"stderr에 없음: {wanted}\n{out.stderr}")


with open(sys.argv[1], encoding="utf-8") as f:
    COMPOSE = json.load(f)
ini = configparser.ConfigParser(delimiters=("=",), comment_prefixes=(";",), interpolation=None)
ini.optionxform = str
ini.read_string(COMPOSE["configs"]["pgbouncer-config"]["content"])
DOCS = {target: docs_of(args) for target, args in TARGETS.items()}


def named(docs, kind):
    return {d["metadata"]["name"]: d for d in docs if d["kind"] == kind}


def poolers(docs):
    found = {name: d["spec"] for name, d in named(docs, "Pooler").items()}
    same(sorted(found), sorted(POOLS), "Pooler 목록")
    return found


def database(name):
    """[databases] 한 줄. connect_query는 따옴표 안에 공백이 있어 따로 뗌"""
    line, _, query = ini["databases"][name].partition(" connect_query=")
    return dict(pair.split("=", 1) for pair in line.split()), query


def pools_reach_the_right_server():
    for target, docs in DOCS.items():
        for name, spec in poolers(docs).items():
            key, kind = name.split("-pooler-")
            instances = named(docs, "Cluster")[f"{key}-pg"]["spec"]["instances"]
            want = "r" if kind == "ro" and instances == 1 else kind
            same((spec["cluster"]["name"], spec["type"]), (f"{key}-pg", want), f"{target} {name}")
    same(sorted(ini["databases"]), sorted(d for d, _ in POOLS.values()), "Compose의 DB 목록")
    for name, (db, host) in POOLS.items():
        options, query = database(db)
        same((options["host"], options.get("dbname", db)), (host, name.split("-")[0]), db)
        same(query, "'SET default_transaction_read_only = on'" if db == "ontology_ro" else "", f"{db} connect_query")


def server_connections_have_the_same_total():
    for target, docs in DOCS.items():
        for name, spec in poolers(docs).items():
            db = POOLS[name][0]
            options, _ = database(db)
            total = int(options["max_db_connections"])
            limit, role = (int(spec["pgbouncer"]["parameters"][k]) for k in ("max_db_connections", "default_pool_size"))
            same(limit * spec["instances"], total, f"{target} {name}의 상한 합계")
            same(role * 2, limit + limit % 2, f"{target} {name}의 역할 몫")
            same(int(options["pool_size"]) * 2, total, f"Compose {db}의 역할 몫")


def settings_match_compose():
    want = {k: v for k, v in ini["pgbouncer"].items() if k not in BY_CNPG | {"pool_mode"}}
    for target, docs in DOCS.items():
        for name, spec in poolers(docs).items():
            got = {k: v for k, v in spec["pgbouncer"]["parameters"].items() if k not in BY_POOL}
            same(got, want, f"{target} {name}")
            same(spec["pgbouncer"]["poolMode"], ini["pgbouncer"]["pool_mode"], f"{target} {name} 모드")
    same((want["max_prepared_statements"], ini["pgbouncer"]["pool_mode"]), ("200", "transaction"), "풀 모드")
    same((want["client_tls_sslmode"], want["server_tls_sslmode"]), ("require", "verify-full"), "TLS")


def certificate_covers_every_pool():
    for target, docs in DOCS.items():
        names = named(docs, "Certificate")["pgbouncer-tls"]["spec"]["dnsNames"]
        check({"pgbouncer", *POOLS} <= set(names), f"{target}: 인증서에 없는 풀: {names}")
        for name, spec in poolers(docs).items():
            same(spec["pgbouncer"]["clientTLSSecret"], {"name": "pgbouncer-tls"}, f"{target} {name}")


def pooler_has_its_client_certificate():
    """자동 통합을 쓰지 않으므로 인증서가 없으면 풀이 모든 로그인을 거부함. 역할과 함수는 아래 검사가 봄"""
    for target, args in TARGETS.items():
        docs = DOCS[target]
        certificates = {d["spec"]["secretName"]: d["spec"] for d in docs if d["kind"] == "Certificate"}
        first_stage = named(docs_of([*args, "--set", "tags.data=false"]), "Certificate")
        for name, spec in poolers(docs).items():
            cluster = spec["cluster"]["name"]
            ca = named(docs, "Cluster")[cluster]["spec"]["certificates"]["clientCASecret"]
            secret = spec["pgbouncer"]["serverTLSSecret"]["name"]
            got = certificates[secret]
            same((got["commonName"], got["usages"], got["issuerRef"]),
                 ("cnpg_pooler_pgbouncer", ["client auth"], certificates[ca]["issuerRef"]), f"{target} {name}")
            check(secret in first_stage, f"{target} {name}: 인증서가 Cluster보다 먼저 만들어지지 않음")
            same(spec["pgbouncer"]["authQuery"], "SELECT usename, passwd FROM public.user_search($1)", f"{target} {name}")


def strings(node, path=""):
    if isinstance(node, dict):
        for key, value in node.items():
            yield from strings(value, f"{path}.{key}")
    elif isinstance(node, list):
        for value in node:
            yield from strings(value, path)
    elif isinstance(node, str):
        yield path, node


def only_the_pooler_reads_password_hashes():
    checked = {".spec.bootstrap.initdb.postInitSQL", ".spec.pgbouncer.authQuery", ".spec.commonName"}
    for target, docs in DOCS.items():
        pooled = {spec["cluster"]["name"] for spec in poolers(docs).values()}
        for cluster, d in named(docs, "Cluster").items():
            sql = [" ".join(s.split()) for s in d["spec"]["bootstrap"]["initdb"]["postInitSQL"]]
            same([s for s in sql if re.search(f"{AUTH_NAMES}|{WIDE_GRANTS}", s, re.I)],
                 AUTH_SQL if cluster in pooled else [], f"{target} {cluster}의 비밀번호 조회 구문과 순서")
        # 역할의 inRoles와 postInitApplicationSQL처럼 권한이 새는 다른 자리. CRD는 설명글에 함수 이름이 있음
        same([f"{d['kind']} {d['metadata']['name']}{path}" for d in docs if d["kind"] != "CustomResourceDefinition"
              for path, text in strings(d) if path not in checked and re.search(AUTH_NAMES, text, re.I)],
             [], f"{target}: 비밀번호 조회용 역할이나 함수를 적은 다른 자리")


def compose_pool_has_no_password_function():
    """Compose의 풀은 비밀값으로 만든 사용자 목록을 씀. 조회 함수로 바꾸면 위와 같은 권한 검사를 더해야 함"""
    same(ini["pgbouncer"]["auth_file"], "/run/pgbouncer/userlist.txt", "Compose의 사용자 목록")
    files = [p for root in ("compose", "sql") for p in sorted(pathlib.Path(root).rglob("*")) if p.is_file()]
    check(pathlib.Path("compose/pgbouncer.yaml") in files, "Compose의 풀 설정을 찾지 못함")
    same([str(p) for p in files if re.search(f"auth_query|{AUTH_NAMES}", p.read_text(encoding="utf-8"), re.I)],
         [], "비밀번호 해시를 조회하는 파일")


def owner_cannot_use_the_pool():
    for target, docs in DOCS.items():
        for name, spec in poolers(docs).items():
            owner = named(docs, "Cluster")[spec["cluster"]["name"]]["spec"]["bootstrap"]["initdb"]["owner"]
            same(spec["pgbouncer"]["pg_hba"], [f"host all {owner} 0.0.0.0/0 reject", f"host all {owner} ::/0 reject"],
                 f"{target} {name}")


def direct_clients_bypass_the_pool():
    """Temporal, Langfuse, 마이그레이션, heartbeat. 봇 서비스가 아직 없어 풀을 부르는 곳이 하나도 없어야 함"""
    names = ("pgbouncer", "-pooler-")
    for target, docs in DOCS.items():
        text = json.dumps([d for d in docs if d["kind"] in ("Deployment", "StatefulSet", "Job", "CronJob", "ConfigMap")])
        check("temporal-pg-rw" in text and "langfuse-pg-rw" in text, f"{target}: 직접 접속하는 곳을 찾지 못함")
        check(not any(n in text for n in names), f"{target}: 풀을 부르는 워크로드가 있음")
    for name, service in COMPOSE["services"].items():
        text = json.dumps([service.get("environment"), service.get("command"), service.get("entrypoint")])
        check(name == "pgbouncer" or not any(n in text for n in names), f"Compose {name}: 풀을 부름")
    hosts = subprocess.run(["yq", ".migrate.databases[].host", f"{CHART}/values.yaml"],
                           capture_output=True, text=True, check=True).stdout.split()
    same(hosts, ["runtime-pg-rw", "ontology-pg-rw"], "마이그레이션이 접속하는 곳")


def pods_survive_a_node():
    for target, docs in DOCS.items():
        budgets = named(docs, "PodDisruptionBudget")
        for name, spec in poolers(docs).items():
            select = {"matchLabels": {"cnpg.io/poolerName": name}}
            same(spec["template"]["spec"]["topologySpreadConstraints"],
                 [{"maxSkew": 1, "topologyKey": "kubernetes.io/hostname", "whenUnsatisfiable": "DoNotSchedule",
                   "labelSelector": select}], f"{target} {name} 분산")
            same(budgets[name]["spec"], {"maxUnavailable": 1, "selector": select}, f"{target} {name} PDB")
    check(all(s["instances"] >= 2 for s in poolers(DOCS["company"]).values()), "사내의 풀은 파드 둘 이상")


def standby_site_runs_no_pool():
    for name, spec in poolers(docs_of([*TARGETS["company"], *STANDBY])).items():
        same(spec["instances"], 0, name)


def chart_rejects_bad_pool_values():
    p = "postgres.pooler"
    rejects(["--set", f"{p}.instances=0"], "at '/postgres/pooler/instances'")
    rejects(["--set", f"{p}.serverConnections.runtime.rw=61"], "at '/postgres/pooler/serverConnections/runtime/rw'")
    rejects(["--set", f"{p}.serverConnections.runtime.ro=5"], "additional properties 'ro' not allowed")
    rejects(["--set", f"{p}.serverConnections.temporal.rw=5"], "additional properties 'temporal' not allowed")
    rejects(["--set", f"{p}.zz_unknown=1"], "at '/postgres/pooler': additional properties 'zz_unknown' not allowed")
    # 나눈 값 0은 PgBouncer에서 상한 없음
    rejects(["--set", f"{p}.instances=11"], "serverConnections.ontology.ro 20을 파드 11개로 나누면")


TESTS = [
    pools_reach_the_right_server, server_connections_have_the_same_total, settings_match_compose,
    certificate_covers_every_pool, pooler_has_its_client_certificate, only_the_pooler_reads_password_hashes,
    compose_pool_has_no_password_function, owner_cannot_use_the_pool, direct_clients_bypass_the_pool, pods_survive_a_node,
    standby_site_runs_no_pool, chart_rejects_bad_pool_values,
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

# --- 부하. 풀을 거치는 pgbench를 pooled가 실행하고 superuser의 SQL을 admin이 실행함. 둘은 단계마다 다르게 정의

# 측정 표와 함수. busy는 지금 트랜잭션을 실행 중인 서버 연결 수이고 모든 역할의 것을 셈
load_tables="
  CREATE TABLE seen (role name DEFAULT current_user, own int, total int);
  CREATE TABLE commits (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, at timestamptz DEFAULT now());
  CREATE FUNCTION busy(role name DEFAULT NULL) RETURNS int LANGUAGE sql SECURITY DEFINER AS
    'SELECT count(*)::int FROM pg_stat_activity WHERE datname = ''ontology'' AND state <> ''idle''
       AND usename LIKE ''ontology\_%'' AND usename = coalesce(role, usename)';
  GRANT INSERT ON seen TO ontology_api, ontology_derive, ontology_sync;
  GRANT SELECT, INSERT ON commits TO ontology_api;"
slow='BEGIN;
INSERT INTO seen (own, total) SELECT busy(current_user), busy();
SELECT pg_sleep(0.1);
COMMIT;'

# 클라이언트마다 prepared statement를 만들고 트랜잭션마다 다른 서버 연결을 받음
reuses_prepared_statements() {
  local out
  if ! out=$(pooled ontology_api rw pgbench -n -M prepared -c 20 -j 2 -t 50 -f /dev/stdin 2>&1 <<<'SELECT :client_id::int + 4242;') ||
    ! grep -q '^number of transactions actually processed: 1000/1000$' <<<"$out"; then
    echo "$out"
    return 1
  fi
  # 서버 연결에는 한 번만 준비돼 있고 여러 클라이언트가 함께 씀
  is '1|t' "$(pooled ontology_api rw psql -XAtq -c "SELECT count(*), sum(generic_plans + custom_plans) > 20
    FROM pg_prepared_statements WHERE statement LIKE '%+ 4242%'")"
}

# overload <역할>...: 역할마다 클라이언트 20개가 0.1초짜리 트랜잭션을 5번씩 보냄. 하나라도 실패하면 1
# -M prepared는 쓰지 않음. 준비 요청이 스레드를 막아 연결을 쥔 클라이언트가 같은 스레드에 있으면 서로 기다림
overload() {
  local role pids=() pid bad=0
  for role in "$@"; do
    pooled "$role" rw pgbench -n -c 20 -j 2 -t 5 -f /dev/stdin <<<"$slow" >"$tmp/load.$role" 2>&1 &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || bad=1; done
  for role in "$@"; do
    grep -q '^number of transactions actually processed: 100/100$' "$tmp/load.$role" || bad=1
  done
  [ "$bad" -eq 0 ] || { cat "$tmp"/load.*; return 1; }
}
# 상한을 넘은 요청은 오류 없이 기다렸다가 모두 끝나고, 서버 연결은 상한에 닿되 넘지 않음
one_role_waits_at_its_share() {
  overload ontology_api && is "$1" "$(admin 'SELECT max(own) FROM seen')"
}
all_roles_wait_at_the_limit() {
  admin 'TRUNCATE seen' && overload ontology_api ontology_derive ontology_sync &&
    is "$1" "$(admin 'SELECT max(total) FROM seen')" &&
    is 300 "$(admin 'SELECT count(*) FROM seen')"
}

# --- Compose

password_of() { cat "$tmp/secrets/${1//_/-}-db/password"; }
compose_pooled() {
  local role=$1 db=ontology
  [ "$2" = rw ] || db=ontology_ro
  shift 2
  dc exec -T -e PGPASSWORD="$(password_of "$role")" -e PGHOST=pgbouncer -e PGPORT=6432 -e PGUSER="$role" -e PGDATABASE="$db" \
    -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/run/secrets/pg-tls-ca -e PGCONNECT_TIMEOUT=5 ontology-pg "$@"
}
compose_admin() { dc exec -T -u postgres ontology-pg psql -XAtq -v ON_ERROR_STOP=1 -d ontology -c "$1"; }
archives() {
  [ "$(admin "SELECT last_archived_time > coalesce(last_failed_time, '-infinity') FROM pg_stat_archiver" 2>/dev/null)" = t ]
}

compose_starts() {
  make_secrets "$tmp" || return 1
  printf '%s\n' "BOT_SECRETS_DIR=$tmp/secrets" PG_INIT=allow POSTGRES_BACKUP_ENDPOINT_URL=none >"$tmp/test.env"
  # 백업 저장소가 준비되기 전에는 아카이브가 실패할 때마다 Postgres가 세션을 모두 끊음(tests/roles.sh)
  dc up -d --wait --wait-timeout 180 --quiet-pull --pull "${PULL:-missing}" pgbouncer runtime-pg-backup ontology-pg-backup \
    >"$tmp/up" 2>&1 || { cat "$tmp/up"; dc logs --tail 30; return 1; }
  wait_until 180 "WAL 아카이브" archives && admin "$load_tables"
}
compose_reuses_prepared_statements() { reuses_prepared_statements; }
compose_role_waits_at_its_share() { one_role_waits_at_its_share 5; }
compose_roles_wait_at_the_limit() { all_roles_wait_at_the_limit 10; }

compose_write_pool_is_full() { is 10 "$(admin 'SELECT busy()')" >/dev/null; }
# 쓰기 풀이 꽉 차 있는 동안에도 읽기 풀은 바로 답함
compose_read_pool_is_separate() {
  local pids=() pid role rc=0
  for role in ontology_api ontology_derive ontology_sync; do
    pooled "$role" rw pgbench -n -c 5 -j 1 -t 1 -f /dev/stdin <<<'SELECT pg_sleep(10);' >/dev/null 2>&1 &
    pids+=("$!")
  done
  wait_until 5 "쓰기 풀의 서버 연결 10개" compose_write_pool_is_full &&
    is 1 "$(pooled ontology_analyst ro timeout 2 psql -XAtq -c 'SELECT 1')" || rc=1
  # 같은 때의 쓰기 풀은 기다림. timeout의 종료 코드 124
  pooled ontology_api rw timeout 2 psql -XAtq -c 'SELECT 1'
  is 124 "$?" || rc=1
  for pid in "${pids[@]}"; do wait "$pid" || rc=1; done
  return "$rc"
}
compose_read_pool_refuses_writes() {
  refuses 'cannot execute INSERT in a read-only transaction' \
    pooled ontology_api ro psql -XAtq -v ON_ERROR_STOP=1 -c 'INSERT INTO commits DEFAULT VALUES'
}

compose_tests() {
  pooled() { compose_pooled "$@"; }
  admin() { compose_admin "$@"; }
  scenario compose_starts compose_reuses_prepared_statements compose_role_waits_at_its_share \
    compose_roles_wait_at_the_limit compose_read_pool_is_separate compose_read_pool_refuses_writes
}

# --- kind

pg=ontology-pg
poolers=(ontology-pooler-rw ontology-pooler-ro)
status() { k get cluster "$pg" -o jsonpath="{.status.$1}"; }
# 노드 컨테이너와 파드가 같은 커널 시계를 씀. 호스트 시계와는 다를 수 있음
now_ms() { docker exec "${kind_name}-control-plane" date +%s%3N; }
kind_admin() {
  k exec "$(status currentPrimary)" -c postgres -- psql -XAtq -v ON_ERROR_STOP=1 -d ontology -c "$1"
}
# 접속 이름이 역할마다 다르므로 비밀번호는 client 파드에 파일로 있음
kind_pooled() {
  local role=$1 pool=$2
  shift 2
  k exec -i client -- env PGHOST="ontology-pooler-$pool" PGUSER="$role" \
    sh -c 'PGPASSWORD=$(cat "/run/passwords/$PGUSER/password") exec "$@"' sh "$@"
}

healthy() {
  local primary
  [ "$(status readyInstances)" = 3 ] || return 1
  primary=$(status currentPrimary)
  [ -n "$primary" ] && [ "$primary" = "$(status targetPrimary)" ] || return 1
  [ "$(admin "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND sync_state = 'quorum'" 2>/dev/null)" = 2 ]
}

# install_operator <의존성 이름>: 사내 레플리카 수로 설치
install_operator() {
  local archive
  archive=$(name=$1 yq '.dependencies[] | select(.name == strenv(name)) | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")
  name=$1 yq '.[strenv(name)]' "$chart/values.yaml" >"$tmp/$1.yaml"
  name=$1 yq '.[strenv(name)]' values-company.yaml >"$tmp/$1-company.yaml"
  helm install "$1" "$chart/charts/$archive" -n "$ns" --create-namespace \
    -f "$tmp/$1.yaml" -f "$tmp/$1-company.yaml" --wait --timeout 180s >/dev/null
}

# 인스턴스와 풀의 파드 수는 사내 값 그대로, 디스크와 자원만 kind에 맞춤
kind_starts() {
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=pool-test-$$
  {
    printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - role: control-plane\n'
    printf '  - {role: worker, labels: {topology.kubernetes.io/zone: %s}}\n' a b c
  } >"$tmp/kind.yaml"
  kind create cluster --name "$kind_name" --image "$node_image" --config "$tmp/kind.yaml" --wait 180s &&
    preload_images cloudnative-pg plugin-barman-cloud plugin-barman-cloud-sidecar postgresql pgbouncer seaweedfs &&
    install_cert_manager &&
    install_operator cloudnative-pg && install_operator plugin-barman-cloud || return 1
  # 운영의 저장소는 클러스터 밖에 있어 Postgres 노드의 장애에 걸리지 않음
  store_node_selector="node-role.kubernetes.io/control-plane"
  apply_secrets && apply_object_store || return 1

  helm template bot-platform "$chart" -n "$ns" -f values-company.yaml -f tests/fixtures/values/company-site.yaml \
    --set postgres.storageClass=standard,tls.clusterIssuer=local-ca \
    --set postgres.clusters.ontology.storageSize=1Gi,postgres.clusters.ontology.walStorageSize=1Gi \
    --set postgres.clusters.ontology.resources.requests.cpu=100m,postgres.clusters.ontology.resources.requests.memory=256Mi \
    --set postgres.clusters.ontology.resources.limits.cpu=1000m,postgres.clusters.ontology.resources.limits.memory=512Mi \
    --set postgres.pooler.resources.requests.cpu=20m,postgres.pooler.resources.requests.memory=64Mi \
    >"$tmp/company.yaml" || return 1
  yq 'select(.apiVersion == "postgresql.cnpg.io/v1" and (.metadata.name == "ontology-pg" or
        .spec.cluster.name == "ontology-pg") and .kind != "ScheduledBackup") |
      select(.kind == "Cluster" or .kind == "DatabaseRole" or .kind == "Pooler")' "$tmp/company.yaml" >"$tmp/postgres.yaml"
  yq 'select((.kind == "Certificate" or .kind == "Issuer") and
      (.metadata.name | test("^(pgbouncer-tls|pg-selfsigned|ontology-pg-.*)$")))' "$tmp/company.yaml" >"$tmp/pki.yaml"
  apply_certificates "$tmp/pki.yaml" && apply_policies || return 1
  wait_until 60 "Cluster 적용" k apply -f "$tmp/postgres.yaml" && wait_until 600 "3인스턴스 준비" healthy &&
    k wait "cluster/$pg" --for=condition=ContinuousArchiving --timeout=180s &&
    k wait databaserole --all --for=jsonpath='{.status.applied}'=true --timeout=180s &&
    wait_until 180 "Pooler" poolers_ready || return 1
  # 역할의 접속 권한. 배포할 때는 마이그레이션이 같은 파일을 DB 소유자로 실행함
  { echo 'SET ROLE ontology;' && cat sql/roles/ontology.sql; } |
    k exec -i "$(status currentPrimary)" -c postgres -- psql -XAtq -v ON_ERROR_STOP=1 -d ontology -f - &&
    admin "$load_tables" && start_client &&
    # 역할의 비밀번호와 권한이 대기까지 복제될 때까지
    wait_until 60 "풀을 거친 첫 접속" pools_answer
}
pools_answer() {
  pooled ontology_api rw psql -XAtq -c 'SELECT 1' >/dev/null 2>&1 && pooled ontology_api ro psql -XAtq -c 'SELECT 1' >/dev/null 2>&1
}
poolers_ready() {
  local name
  for name in "${poolers[@]}"; do
    [ "$(k get deployment "$name" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 2 ] || return 1
  done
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
  egress: [{to: [{podSelector: {matchExpressions: [{key: cnpg.io/poolerName, operator: Exists}]}}], ports: [{port: 5432}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: test-to-poolers}
spec:
  podSelector: {matchExpressions: [{key: cnpg.io/poolerName, operator: Exists}]}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {app: client}}}], ports: [{port: 5432}]}]
YAML
}

# 장애 노드와 함께 끊기지 않게 제어부 노드에 둠. 접속 값은 서비스에 권하는 값(docs/design/postgres.md)
start_client() {
  local image role
  image=$(yq 'select(.kind == "Cluster") | .spec.imageName' "$tmp/postgres.yaml")
  {
    cat <<YAML
apiVersion: v1
kind: Pod
metadata: {name: client, labels: {app: client}}
spec:
  nodeName: ${kind_name}-control-plane
  terminationGracePeriodSeconds: 0
  containers:
    - name: client
      image: ${image}
      command: [sleep, infinity]
      env:
        - {name: PGDATABASE, value: ontology}
        - {name: PGSSLMODE, value: verify-full}
        - {name: PGSSLROOTCERT, value: /run/pool-ca/ca.crt}
        - {name: PGCONNECT_TIMEOUT, value: "5"}
      volumeMounts:
        - {name: ca, mountPath: /run/pool-ca}
YAML
    for role in ontology ontology_api ontology_derive ontology_sync; do
      echo "        - {name: ${role//_/-}, mountPath: /run/passwords/$role}"
    done
    printf '  volumes:\n    - {name: ca, secret: {secretName: pgbouncer-tls, items: [{key: ca.crt, path: ca.crt}]}}\n'
    echo "    - {name: ontology, secret: {secretName: ontology-pg-app}}"
    for role in ontology-api ontology-derive ontology-sync; do
      echo "    - {name: $role, secret: {secretName: $role-db}}"
    done
  } >"$tmp/client.yaml"
  k apply -f "$tmp/client.yaml" && k wait --for=condition=Ready pod/client --timeout=60s
}

kind_routes_to_the_right_server() {
  local pool want i
  for pool in rw/f ro/t; do
    want=${pool#*/}
    # 접속마다 다른 파드로 갈 수 있음
    for i in 1 2 3 4 5 6; do
      is "$want" "$(pooled ontology_api "${pool%/*}" psql -XAtq -c 'SELECT pg_is_in_recovery()')" || { echo "$pool $i"; return 1; }
    done
  done
  refuses 'cannot execute INSERT in a read-only transaction' \
    pooled ontology_api ro psql -XAtq -v ON_ERROR_STOP=1 -c 'INSERT INTO commits DEFAULT VALUES'
}
kind_refuses_owner_and_plaintext() {
  refuses 'FATAL' pooled ontology rw psql -XAtq -c 'SELECT 1' &&
    refuses 'SSL required' pooled ontology_api rw env PGSSLMODE=disable psql -XAtq -c 'SELECT 1' &&
    # 풀로 가는 길만 연 파드
    refuses 'timeout expired' pooled ontology_api rw env PGHOST="$pg-rw" PGSSLMODE=require psql -XAtq -c 'SELECT 1'
}
postgres_db() { k exec "$(status currentPrimary)" -c postgres -- psql -XAtq -v ON_ERROR_STOP=1 -d postgres "$@"; }
# 서비스 역할은 postgres DB에 접속하는 것부터 거부되므로(CNPG가 PUBLIC의 CONNECT를 회수) 접속한 뒤의 세션으로 바꿔 부름.
# DB 소유자 ontology는 복구 리허설이 heartbeat를 읽어 접속할 수 있음
kind_service_roles_cannot_read_password_hashes() {
  local role
  for role in ontology ontology_analyst ontology_api ontology_derive ontology_sync; do
    refuses 'permission denied for function user_search' postgres_db -c "SET SESSION AUTHORIZATION $role" \
      -c "SELECT usename FROM public.user_search('postgres')" || return 1
  done
  # 위에서 부르지 않은 역할까지. superuser는 권한 검사를 받지 않음
  is cnpg_pooler_pgbouncer "$(postgres_db -c "SELECT string_agg(rolname, ',' ORDER BY rolname) FROM pg_roles
    WHERE NOT rolsuper AND has_function_privilege(rolname, 'public.user_search(text)', 'EXECUTE')")"
}
kind_reuses_prepared_statements() { reuses_prepared_statements; }
# 파드 둘의 상한은 5씩. 접속이 파드에 고르게 나뉘지 않으면 합계에 닿지 않을 수 있어 넘지 않는 것만 봄
kind_limits_server_connections() {
  local most
  overload ontology_api ontology_derive ontology_sync && most=$(admin 'SELECT max(total) FROM seen') || return 1
  if [ "$most" -lt 5 ] || [ "$most" -gt 10 ]; then
    echo "서버 연결 ${most}개. 5에서 10이어야 함"
    return 1
  fi
}

# 접속을 유지한 채 0.1초마다 요청을 보냄. 요청이나 접속이 실패하면 0.2초 뒤에 새로 접속함
# 기록은 <시각 ms> ok <값> 또는 <시각 ms> fail <오류>
start_streams() {
  k exec client -- bash -c '
    stream() {
      export PGUSER=ontology_api PGPASSWORD
      PGPASSWORD=$(cat /run/passwords/ontology_api/password)
      while :; do
        { printf "%s \\watch i=0.1\n" "$3" |
            psql -XAtq -v ON_ERROR_STOP=1 -v VERBOSITY=terse -d "host=ontology-pooler-$2 tcp_user_timeout=10000 \
              keepalives_idle=5 keepalives_interval=2 keepalives_count=3" -f - 2>"/tmp/error.$1"
        } | while read -r value; do echo "$(date +%s%3N) ok $value"; done >>"/tmp/stream.$1"
        echo "$(date +%s%3N) fail $(tr "\n" " " <"/tmp/error.$1")" >>"/tmp/stream.$1"
        sleep 0.2
      done
    }
    for n in 1 2 3 4; do
      stream "rw$n" rw "INSERT INTO commits DEFAULT VALUES RETURNING id" >/dev/null 2>&1 &
      stream "ro$n" ro "SELECT pg_is_in_recovery()" >/dev/null 2>&1 &
    done'
  wait_until 60 "흐름마다 성공 20건" streams_ok_after 0 20
}
# fetch_streams: 파드의 기록을 <흐름> <시각> <결과> <값>으로 모음
fetch_streams() {
  k exec client -- bash -c 'for f in /tmp/stream.*; do sed "s/^/${f##*.} /" "$f"; done' >"$tmp/streams"
}
# streams_ok_after <시각 ms> <건수>: 흐름 여덟이 모두 그 뒤에 그만큼 성공했는지
streams_ok_after() {
  fetch_streams 2>/dev/null &&
    awk -v t="$1" -v n="$2" '$3 == "ok" && $2 > t {c[$1]++} END {for (s in c) if (c[s] >= n) k++; exit k != 8}' "$tmp/streams"
}
promoted_from() {
  local now
  now=$(status currentPrimary)
  [ -n "$now" ] && [ "$now" != "$1" ]
}

# after_fault <이름> <옛 주 서버> <장애 시각 ms>: 풀을 거친 요청의 공백과 실패를 재고 확인된 커밋을 대조
after_fault() {
  local promoted
  wait_until 240 "승격" promoted_from "$2" || return 1
  promoted=$(python3 -c \
    'import datetime, sys; print(int(datetime.datetime.fromisoformat(sys.argv[1]).timestamp() * 1000))' \
    "$(status currentPrimaryTimestamp)") || return 1
  # 승격 뒤에도 옛 연결의 시간 초과가 남아 있을 수 있어 흐름마다 100건까지 봄
  wait_until 180 "모든 흐름의 재개" streams_ok_after "$promoted" 100 || { tail -n 40 "$tmp/streams"; return 1; }
  admin 'SELECT id FROM commits' >"$tmp/rows" || return 1
  python3 - "$1" "$3" "$promoted" "$rto_ms" "$tmp/streams" "$tmp/rows" >"$tmp/measure" <<'PY'
import collections
import sys

name, fault, promoted, rto = sys.argv[1], *map(int, sys.argv[2:5])
streams = collections.defaultdict(list)
with open(sys.argv[5], encoding="utf-8") as f:
    for line in f:
        stream, at, result, *rest = line.split(" ", 3)
        streams[stream].append((int(at), result, (rest or [""])[0].strip()))
with open(sys.argv[6], encoding="utf-8") as f:
    rows = set(f.read().split())

bad = 0
print(f"측정 {name}: 승격 {(promoted - fault) / 1000:.1f}초")
for kind, label in (("rw", "쓰기 풀"), ("ro", "읽기 풀")):
    gaps, oks, fails, reasons = [], 0, 0, collections.Counter()
    for stream, lines in streams.items():
        if not stream.startswith(kind):
            continue
        times = [at for at, result, _ in lines if result == "ok"]
        gaps.append(max(b - a for a, b in zip(times, times[1:]) if b > fault))
        oks += sum(at > fault for at in times)
        for at, result, text in lines:
            if result == "fail" and at > fault:
                fails += 1
                reasons[text or "이유 없음"] += 1
    print(f"  {label}: 흐름별 가장 긴 공백 {', '.join(f'{g / 1000:.1f}' for g in sorted(gaps))}초, 실패 {fails}건, 성공 {oks}건")
    for text, count in reasons.most_common(6):
        print(f"    {count}건 {text[:200]}")
    if max(gaps) > rto:
        bad = 1
        print(f"  {label}: 공백이 목표 {rto / 1000:.0f}초를 넘음")
confirmed = {value for stream, lines in streams.items() if stream.startswith("rw")
             for _, result, value in lines if result == "ok"}
lost = sorted(confirmed - rows, key=int)
print(f"  확인된 커밋 {len(confirmed)}건, 유실 {len(lost)}건")
sys.exit(1 if bad or lost or not confirmed else 0)
PY
  local rc=$?
  cat "$tmp/measure"
  cat "$tmp/measure" >>"$tmp/measured"
  return "$rc"
}

# net <-I|-D> <노드>: 노드와 그 안 파드의 바깥 통신을 막거나 풂. tests/cnpg-failover.sh와 같음
net() {
  local ipt
  for ipt in iptables ip6tables; do
    docker exec "$2" "$ipt" -w -t raw "$1" PREROUTING -i eth0 -j DROP &&
      docker exec "$2" "$ipt" -w -t mangle "$1" POSTROUTING -o eth0 -j DROP || return 1
  done
}
# 주 서버의 노드에 있던 풀의 파드도 함께 끊김
kind_pool_survives_primary_node_isolation() {
  local old node fault
  old=$(status currentPrimary)
  node=$(k get pod "$old" -o jsonpath='{.spec.nodeName}')
  echo "차단할 노드의 풀 파드: $(k get pods -l cnpg.io/podRole=pooler --field-selector "spec.nodeName=$node" \
    -o jsonpath='{.items[*].metadata.labels.cnpg\.io/poolerName}')" | tee -a "$tmp/measured"
  fault=$(now_ms) && net -I "$node" && after_fault "주 노드 차단" "$old" "$fault" && net -D "$node" &&
    wait_until 420 "옛 주 서버의 재합류" healthy && wait_until 120 "Pooler" poolers_ready
}
kind_pool_survives_primary_pod_deletion() {
  local old fault
  old=$(status currentPrimary)
  fault=$(now_ms) && k delete pod "$old" --grace-period=1 --wait=false && after_fault "주 파드 삭제" "$old" "$fault"
}

diagnose() {
  echo "--- 진단"
  kubectl get nodes
  k get cluster,pooler,pods,networkpolicy -o wide
  k get pooler -o yaml | yq '.items[].status'
  k get events --sort-by=.lastTimestamp | tail -n 40
  k logs -l cnpg.io/podRole=pooler --prefix --tail=30
  k logs -l app.kubernetes.io/name=cloudnative-pg --prefix --tail=30
}
kind_tests() {
  pooled() { kind_pooled "$@"; }
  admin() { kind_admin "$@"; }
  scenario kind_starts kind_routes_to_the_right_server kind_refuses_owner_and_plaintext \
    kind_service_roles_cannot_read_password_hashes kind_reuses_prepared_statements kind_limits_server_connections \
    start_streams kind_pool_survives_primary_node_isolation kind_pool_survives_primary_pod_deletion || diagnose
  [ ! -s "$tmp/measured" ] || cat "$tmp/measured"
}

if [ "$mode" = all ] || [ "$mode" = render ]; then
  render_checks || failed=1
  ran=1
fi
if [ "$mode" = all ] || [ "$mode" = compose ]; then compose_tests; fi
if [ "$mode" = all ] || [ "$mode" = kind ]; then kind_tests; fi
finish
