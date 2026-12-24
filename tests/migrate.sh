#!/usr/bin/env bash
# 마이그레이션 Job 렌더링, 도구의 DB 테스트, Compose 배포 시나리오. 계약은 docs/design/tasks/dp-migrate.md
# Postgres 컨테이너와 Compose 프로젝트를 띄우고 끝나면 자기가 만든 것만 지움
# 테스트 함수는 run이 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh
need docker helm yq python3 go openssl
docker compose version >/dev/null 2>&1 || { echo "docker compose 없음" >&2; exit 2; }
while read -r archive; do
  [ -f "charts/bot-platform/charts/$archive" ] ||
    { echo "helm dependency build charts/bot-platform 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' charts/bot-platform/Chart.yaml)

# 맥의 컨테이너 VM은 임시 폴더를 공유하지 않을 수 있어 저장소 안에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/migrate-test.XXXXXX")
tag=t$$
export COMPOSE_PROJECT_NAME=migrate-test-$$
site=$tmp/site
db_container=migrate-test-db-$$
network=charts/bot-platform/templates/network
ingress=charts/bot-platform/templates/ingress
obs=charts/bot-platform/templates/obs
monitor=charts/bot-platform/templates/pg-monitor
security=charts/bot-platform/templates/pg-security

dc() { docker compose --env-file "$site/env/local.env" --env-file "$site/test.env" -f "$site/compose/compose.yaml" "$@"; }

cleanup() {
  docker rm -f "$db_container" >/dev/null 2>&1
  [ ! -f "$site/test.env" ] || dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  docker image rm "test.invalid/migrate:$tag" "test.invalid/example:$tag"-v{1,2,3} >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- 렌더링

zeros=$(printf '0%.0s' $(seq 64))
tool_values=(--set-string "migrate.image.tag=test@sha256:$zeros")

render() { helm template bot-platform "$tmp/chart" -n bot-platform "$@"; }
migrate_jobs() { yq -N 'select(.kind == "Job" and .metadata.name == "migrate-*") | .metadata.name' "$1"; }

# 마이그레이션 역할은 Cluster가 만드는 DB 소유자. CA는 서버 인증서의 Secret에 있음
databases_match_clusters() {
  local want
  want=$(yq '.migrate.databases | to_entries | .[] |
    .value.host + " " + .value.user + " " + .value.secretName + " " +
    .value.caSecretName + " " + .key' charts/bot-platform/values.yaml | sort)
  is "$want" "$(yq -N 'select(.kind == "Cluster" and (.metadata.name == "runtime-pg" or .metadata.name == "ontology-pg")) |
    .metadata.name + "-rw " + .spec.bootstrap.initdb.owner + " " + .metadata.name + "-app " +
    .spec.certificates.serverCASecret + " " + .spec.bootstrap.initdb.database' "$tmp/real.yaml" | sort)"
}

render_fixture() {
  render "${service_values[@]}" "${tool_values[@]}" >"$tmp/rendered.yaml" &&
    yq 'select(.kind == "Job")' "$tmp/rendered.yaml" >"$tmp/job.yaml"
}
job() { yq "$1" "$tmp/job.yaml"; }
# is <기대값> <실제 값>
is() { [ "$1" = "$2" ] || { echo "기대값 $1"; echo "실제 값 $2"; return 1; }; }

# rejects <stderr에 있어야 하는 말> <helm template 인자>...
rejects() {
  local want=$1
  shift
  ! render "$@" >/dev/null 2>"$tmp/err" || { echo "렌더링이 성공함"; return 1; }
  grep -qF -- "$want" "$tmp/err" || { cat "$tmp/err"; return 1; }
}

renders_no_job_without_services() {
  helm template bot-platform charts/bot-platform -n bot-platform -f values-local.yaml >"$tmp/real.yaml" || return 1
  is '' "$(migrate_jobs "$tmp/real.yaml")"
}
# hook이 돌기 전 단계(tags.services=false)에 정책이 있고, Job 파드가 DNS 말고는 두 Postgres에만 닿음
network_opens_only_migration_databases() {
  local want
  helm template bot-platform charts/bot-platform -n bot-platform -f values-local.yaml \
    --set tags.services=false >"$tmp/data-stage.yaml" || return 1
  yq -o=json -I0 'select(.kind == "NetworkPolicy")' "$tmp/data-stage.yaml" >"$tmp/policies.json"
  job '.spec.template.metadata.labels' | yq -o=json >"$tmp/labels.json"
  PYTHONUTF8=1 python3 - "$tmp/policies.json" "$tmp/labels.json" >"$tmp/reach" <<'PY' || return 1
import json
import sys

with open(sys.argv[1], encoding="utf-8") as f:
    policies = [json.loads(line)["spec"] for line in f]
with open(sys.argv[2], encoding="utf-8") as f:
    job = json.load(f)


def rules(pod, direction):
    for p in policies:
        if (p["podSelector"].get("matchLabels") or {}).items() <= pod.items():
            yield from p.get(direction) or []


def ports(rule):
    return {p["port"] for p in rule.get("ports") or [{"port": "모든 포트"}]}


for rule in rules(job, "egress"):
    for peer in rule.get("to") or [{}]:
        if "namespaceSelector" in peer:  # allow-dns
            continue
        target = (peer.get("podSelector") or {}).get("matchLabels")
        if not target:
            print("파드 라벨로 고르지 않은 대상", peer)
            continue
        accepted = set()
        for r in rules(target, "ingress"):
            if any("podSelector" in p and (p["podSelector"].get("matchLabels") or {}).items() <= job.items()
                   for p in r.get("from") or []):
                accepted |= ports(r)
        for port in sorted(ports(rule), key=str):
            print(*target.values(), port, *([] if port in accepted else ["받는 쪽이 막음"]))
PY
  want=$(yq '.migrate.databases[].host | sub("-rw$", "") + " 5432"' charts/bot-platform/values.yaml | sort)
  is "$want" "$(sort "$tmp/reach")"
}
job_only_in_services_stage() {
  is migrate-example "$(migrate_jobs "$tmp/rendered.yaml")" || return 1
  render "${service_values[@]}" "${tool_values[@]}" --set tags.services=false >"$tmp/off.yaml" || return 1
  is '' "$(migrate_jobs "$tmp/off.yaml")"
}
job_is_blocking_hook() {
  is 'pre-install,pre-upgrade before-hook-creation' \
    "$(job '.metadata.annotations | .["helm.sh/hook"] + " " + .["helm.sh/hook-delete-policy"]')" &&
    is '0 1200 Never' \
      "$(job '.spec | [.backoffLimit, .activeDeadlineSeconds, .template.spec.restartPolicy] | join(" ")')"
}
job_uses_service_image() {
  local service
  service=$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$tmp/rendered.yaml")
  is "test.invalid/example:test@sha256:$zeros" "$service" &&
    is "$service" "$(job '.spec.template.spec.containers[0].image')" &&
    is "$service" "$(job '.spec.template.spec.containers[0].env[] | select(.name == "MIGRATE_RELEASE") | .value')" &&
    is "ghcr.io/bot-loop/migrate:test@sha256:$zeros" "$(job '.spec.template.spec.initContainers[0].image')"
}
job_containers_are_restricted() {
  is 2 "$(job '[.spec.template.spec | (.initContainers[], .containers[]) | select(
    .securityContext.allowPrivilegeEscalation == false and .securityContext.readOnlyRootFilesystem == true and
    .securityContext.capabilities.drop[0] == "ALL" and .resources.limits.memory != null)] | length')"
}
unpinned_tool_rejected() { rejects '이미지 "ghcr.io/bot-loop/migrate" 태그 ""' "${service_values[@]}"; }
unknown_service_rejected() {
  rejects '이미지 "<nil>"' "${tool_values[@]}" --set migrate.services.nosuch.database=runtime
}
unknown_database_rejected() {
  rejects "at '/migrate/services/example/database': value must be one of" "${tool_values[@]}" \
    --set migrate.services.example.database=temporal
}

# --- Compose 구성

# make_site <폴더>: 규칙 검사에 필요한 파일의 사본. migrate.yaml은 예시 서비스
make_site() {
  mkdir -p "$1/tests" && cp -R alerts compose env sql versions.yaml "$1" && cp tests/compose.sh "$1/tests" &&
    cp "$fixtures/migrate.yaml" "$1/compose/migrate.yaml" &&
    mkdir -p "$1/$network" "$1/$ingress" "$1/$obs" "$1/$security" "$1/$monitor" && cp "$network/_egress-proxy.sh.tpl" "$1/$network" &&
    cp "$ingress/_edge-proxy.sh.tpl" "$1/$ingress" &&
    cp "$obs/_daily.mjs.tpl" "$obs/_dashboards.json.tpl" "$1/$obs" && cp "$security"/_audit-*.tpl "$1/$security" &&
    cp "$monitor/_alertmanager.sh.tpl" "$1/$monitor"
}

compose_fixture_passes_rules() {
  local rules=$tmp/rules
  make_site "$rules" || return 1
  tag=test digest=sha256:$zeros yq -i '.images += [
    {"name": "migrate", "repository": "test.invalid/migrate", "tag": strenv(tag), "digest": strenv(digest)},
    {"name": "example", "repository": "test.invalid/example", "tag": strenv(tag), "digest": strenv(digest)}]' \
    "$rules/versions.yaml" || return 1
  "$rules/tests/compose.sh" check "$rules/env/company.env" tests/fixtures/compose/company-site.env
}

same_env_keys_in_helm_and_compose() {
  local want
  want=$(printf '%s\n' MIGRATE_PASSWORD_FILE MIGRATE_RELEASE MIGRATE_SERVICE \
    PGDATABASE PGHOST PGPORT PGSSLMODE PGSSLROOTCERT PGUSER)
  is "$want" "$(job '.spec.template.spec.containers[0].env[].name' | LC_ALL=C sort)" || return 1
  docker compose --env-file "$tmp/rules/env/local.env" -f "$tmp/rules/compose/compose.yaml" \
    config --format json >"$tmp/compose.json" || return 1
  is "$want" "$(yq -p=json -oy '.services.migrate-example.environment | keys | .[]' "$tmp/compose.json" | LC_ALL=C sort)"
}

# --- DB 테스트

postgres_image=$(yq '.images[] | select(.name == "postgresql") | .repository + ":" + .tag + "@" + .digest' versions.yaml)

db_psql() { docker exec "$db_container" psql -qXAt -v ON_ERROR_STOP=1 -h /tmp -U postgres "$@"; }
db_ready() { docker exec "$db_container" pg_isready -q -h 127.0.0.1; }

go_db_tests() {
  local address
  mkdir "$tmp/db-tls" &&
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj /CN=db-test \
      -addext subjectAltName=IP:127.0.0.1 -keyout "$tmp/db-tls/tls.key" -out "$tmp/db-tls/tls.crt" 2>/dev/null &&
    chmod 644 "$tmp/db-tls/tls.key" || return 1
  docker run -d --name "$db_container" -p 127.0.0.1::5432 -v "$tmp/db-tls:/tls:ro" --entrypoint bash "$postgres_image" -euc '
    install -m 0600 /tls/tls.key /tmp/tls.key
    initdb -D /tmp/pg -U postgres --auth-local=trust --auth-host=scram-sha-256 >/dev/null
    echo "hostssl all all all scram-sha-256" >>/tmp/pg/pg_hba.conf
    exec postgres -D /tmp/pg -c ssl=on -c ssl_cert_file=/tls/tls.crt -c ssl_key_file=/tmp/tls.key -c listen_addresses="*" -c unix_socket_directories=/tmp' || return 1
  wait_until 60 "Postgres 시작" db_ready || { docker logs "$db_container"; return 1; }
  # 운영의 마이그레이션 역할처럼 superuser가 아님
  openssl rand -hex 16 | tr -d '\n' >"$tmp/db-password"
  db_psql -c "CREATE ROLE migrator LOGIN CREATEDB PASSWORD '$(cat "$tmp/db-password")'" || return 1
  address=$(docker port "$db_container" 5432/tcp) || return 1
  PGHOST=${address%:*} PGPORT=${address##*:} PGUSER=migrator MIGRATE_PASSWORD_FILE=$tmp/db-password \
    PGSSLROOTCERT=$tmp/db-tls/tls.crt \
    go test -race -count=1 -tags integration ./tools/migrate/...
}

# --- Compose 배포. 위에서 아래로 이어지는 한 시나리오

deploy() { "$site/compose/deploy.sh" "$site/env/local.env" "$site/test.env"; }
pg() { dc ps -q runtime-pg; }
sql() { docker exec -u postgres "$(pg)" psql -qXAt -v ON_ERROR_STOP=1 -d runtime -c "$1"; }
example() { docker inspect -f "$1" "$(dc ps -q example)"; }
identity() { example '{{.Id}} {{.State.StartedAt}}'; }
hold_lock() {
  docker exec -d -u postgres -e PGAPPNAME=holder "$(pg)" \
    psql -d runtime -c BEGIN -c 'SELECT count(*) FROM items' -c 'SELECT pg_sleep(600)' &&
    wait_until 10 "표 잠금" lock_held
}

# use_version <v1|v2|v3>: 배포할 서비스 이미지를 바꿈
use_version() {
  sed -e "s|test.invalid/migrate:test@sha256:$zeros|test.invalid/migrate:$tag|" \
    -e "s|test.invalid/example:test@sha256:$zeros|test.invalid/example:$tag-$1|" \
    "$fixtures/migrate.yaml" >"$site/compose/migrate.yaml"
}
runs_version() { is "test.invalid/example:$tag-$1" "$(example '{{.Config.Image}}')"; }

# fails_to_deploy <출력에 있어야 하는 말>: 1로 끝나고 도는 서비스는 그대로여야 함
fails_to_deploy() {
  local before rc
  before=$(identity) || return 1
  deploy >"$tmp/deploy" 2>&1
  rc=$?
  cat "$tmp/deploy"
  is 1 "$rc" && grep -qF -- "$1" "$tmp/deploy" && is "$before" "$(identity)"
}

compose_first_install() {
  build_images "$tmp/build" "$tag" && make_site "$site" || return 1
  make_secrets "$tmp" || return 1
  echo "BOT_SECRETS_DIR=$tmp/secrets" >"$site/test.env"
  yq -i '.include = ["postgres.yaml", "migrate.yaml"]' "$site/compose/compose.yaml" &&
    yq -i '.services |= pick(["pgbackrest-files", "backup-relay", "runtime-pg", "runtime-pg-roles"])' "$site/compose/postgres.yaml" || return 1
  use_version v1
  deploy && runs_version v1 && writes "note = 'v1'"
}

compose_lock_contention_keeps_old_service() {
  hold_lock || return 1
  use_version v2
  fails_to_deploy 'canceling statement due to lock timeout (SQLSTATE 55P03)' || return 1
  ! has_source_column || { echo "새 열이 생김"; return 1; }
  release_lock && writes "note = 'v1'"
}

compose_new_service_runs_after_success() {
  # 앞 배포의 도구를 지워 두면 이번 배포가 도구를 다시 설치해야만 성공함
  docker run --rm --user 0:0 --entrypoint rm -v "${COMPOSE_PROJECT_NAME}_migrate-bin:/bin-volume" "$postgres_image" \
    /bin-volume/bot-migrate || return 1
  deploy && runs_version v2 && has_source_column && writes "source = 'v2'"
}

old_service_runs_on_new_schema() {
  use_version v1
  deploy && runs_version v1 && has_source_column && writes "note = 'v1'"
}

compose_failed_migration_keeps_old_service() {
  use_version v3
  fails_to_deploy '옛 서비스를 깨뜨리는 변경: public.items.note: 열이 사라짐' && writes "note = 'v1'"
}

deploy_requires_env_file() {
  local rc
  compose/deploy.sh 2>"$tmp/err"
  rc=$?
  is 2 "$rc" && grep -qF '사용법' "$tmp/err"
}

# up_files <env 파일>...: deploy.sh가 up에 준 Compose 파일. config만 실제로 돌리고 up은 인자만 적음
up_files() {
  local stub=$tmp/stub
  mkdir -p "$stub"
  cat >"$stub/docker" <<SH
#!/bin/sh
case " \$* " in
  *" config "*) exec "$(command -v docker)" "\$@" ;;
  *) echo "\$*" >>"$stub/calls" ;;
esac
SH
  chmod +x "$stub/docker"
  : >"$stub/calls"
  PATH="$stub:$PATH" compose/deploy.sh "$@" || return 1
  grep ' up -d --wait$' "$stub/calls" | grep -oE 'compose/[a-z/]+\.yaml'
}
deploy_keeps_pair_on_two_servers() {
  local company=(env/company.env tests/fixtures/compose/company-site.env)
  is compose/compose.yaml "$(up_files "${company[@]}")" &&
    is $'compose/compose.yaml\ncompose/postgres/pair.yaml' \
      "$(up_files "${company[@]}" tests/fixtures/compose/company-pair.env)"
}

make_chart "$tmp/chart" && render_fixture || exit 2
run renders_no_job_without_services databases_match_clusters network_opens_only_migration_databases \
  job_only_in_services_stage job_is_blocking_hook job_uses_service_image job_containers_are_restricted \
  unpinned_tool_rejected unknown_service_rejected unknown_database_rejected compose_fixture_passes_rules \
  same_env_keys_in_helm_and_compose deploy_requires_env_file deploy_keeps_pair_on_two_servers go_db_tests \
  compose_first_install compose_lock_contention_keeps_old_service compose_new_service_runs_after_success \
  old_service_runs_on_new_schema compose_failed_migration_keeps_old_service
finish
