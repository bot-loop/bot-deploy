#!/usr/bin/env bash
# Postgres 업그레이드 절차(docs/runbooks/postgres-upgrade.md)의 검사와 kind 리허설
# 사용법: tests/cnpg-upgrade.sh [render]
#   인자 없음: 전부. 노드 3개짜리 kind 클러스터에서 마이너, 논리 복제, 실패한 메이저, in-place 메이저를 돌리고 지움
#   render: 클러스터가 필요 없는 검사만
# 단계 함수는 step이 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
ns=bot-platform
pg=runtime-pg
db=runtime
# 마이너의 쓰기 멈춤 상한. 서버 장애 RTO(ADR-0004)와 같은 값
rto_ms=120000
node_image=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
repository=ghcr.io/cloudnative-pg/postgresql
first=$repository:17.11-202611090810-standard-trixie@sha256:b310491521ece4ec0f5a44008ac607352e96bff20883833d0acd833d80d26c5b
minor=$repository:17.12-202612210809-standard-trixie@sha256:dc2d793bc3dcadc6b956ebe666f0f16e56e8112feda6d3940b9f7d6f37cd7e8b

mode=${1:-all}
case "$mode" in
  all) tools="helm yq kind kubectl docker crane openssl" ;;
  render) tools="helm yq" ;;
  *) echo "사용법: tests/cnpg-upgrade.sh [render]" >&2; exit 2 ;;
esac
for tool in $tools; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")
# 메이저의 목표는 지금 배포하는 이미지
major=$(yq '.images[] | select(.name == "postgresql") | .repository + ":" + .tag + "@" + .digest' versions.yaml)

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
# shellcheck source=tests/lib/planted-format.sh
. tests/lib/planted-format.sh

upgrade() { UPGRADE_TIMEOUT=900 docs/runbooks/postgres-upgrade.sh "$@"; }

# refused <메시지> <명령...>: 명령이 실패하고 출력에 메시지가 있어야 함
refused() {
  local message=$1
  shift
  if "$@" >"$tmp/out" 2>&1; then echo "성공함: $*"; return 1; fi
  grep -qF -- "$message" "$tmp/out" || { echo "출력에 없음: $message"; cat "$tmp/out"; return 1; }
}

# --- 클러스터가 필요 없는 검사

archive_folder_follows_major() {
  local tag want got
  for tag in 18.9 19.0; do
    want=$pg-${tag%.*}
    got=$(helm template bot-platform "$chart" -n "$ns" --show-only templates/postgres/cluster.yaml \
      --set-string "postgres.image.tag=$tag-standard@${major##*@}" |
      yq 'select(.metadata.name == "runtime-pg") | .spec.plugins[0].parameters.serverName') || return 1
    [ "$got" = "$want" ] || { echo "$tag: 기대 $want, 실제 $got"; return 1; }
  done
}

# 전 기록에서 한 줄만 바꾼 후 기록이 거부되는지
comparison_reports_rows_and_extensions() {
  local before="$tmp/before" after="$tmp/after"
  printf '%s\n' 'server|17|17.12' 'ext|runtime|pgaudit|17.2|17.2' 'rows|runtime|public.items|200' \
    'rows|runtime|public.empty|0' >"$before"
  printf '%s\n' 'server|18|18.7' 'ext|runtime|pgaudit|18.1|18.1' 'rows|runtime|public.items|200' \
    'rows|runtime|public.empty|0' >"$after"
  upgrade compare "$before" "$after" >"$tmp/out" || { cat "$tmp/out"; return 1; }
  grep -qF '확장 runtime|pgaudit 17.2 -> 18.1' "$tmp/out" || { cat "$tmp/out"; return 1; }

  changed() {
    sed "$2" "$after" >"$tmp/changed"
    refused "$1" upgrade compare "$before" "$tmp/changed"
  }
  changed '행 수 runtime|public.items 200 -> 199' 's/items|200/items|199/' || return 1
  changed '행 수 runtime|public.items 200 -> 201' 's/items|200/items|201/' || return 1
  changed '없어진 표 runtime|public.empty' '/empty/d' || return 1
  changed '전에 없던 표 runtime|public.new' 's/empty|0/new|0/' || return 1
  changed '없어진 확장 runtime|pgaudit' '/^ext/d' || return 1
  changed '확장 runtime|pgaudit 17.2, 이미지의 버전 18.1' 's/18.1|18.1/17.2|18.1/' || return 1
  changed '대조한 표가 없음' '/^rows/d' || return 1
  : >"$tmp/changed"
  refused '비어 있는 기록' upgrade compare "$before" "$tmp/changed" || return 1

  # 메이저가 같으면 쓰는 동안의 기록이라 늘어난 행은 받아들임
  sed -e 's/^server.*/server|17|17.12/' -e 's/18\.1/17.2/g' -e 's/items|200/items|250/' "$after" >"$tmp/changed"
  upgrade compare "$before" "$tmp/changed" >"$tmp/out" || { cat "$tmp/out"; return 1; }
  sed -i.bak 's/items|250/items|150/' "$tmp/changed"
  refused '행 수 runtime|public.items 200 -> 150' upgrade compare "$before" "$tmp/changed"
}

# 가짜 kubectl로 start의 중단 조건을 하나씩 확인. 통과하면 다음 일인 기록(exec)까지 감
upgrade_stops_without_recent_backup() {
  local stub="$tmp/stub" now
  mkdir -p "$stub/bin"
  # STUB_FAIL: 실패시킬 「DB SQL」의 글롭. 없으면 모두 실패
  cat >"$stub/bin/kubectl" <<'SH'
#!/usr/bin/env bash
shift 2
case "$1 $2" in
  "get cluster" | "get objectstore" | "get pods") cat "$STUB/$2.json" ;;
  "get jobs") echo '{"items": []}' ;;
  "exec -i")
    echo "$*" >>"$STUB/calls"
    db=${*: -1} sql=$(cat)
    [[ "$db $sql" != ${STUB_FAIL-*} ]] || exit 3
    case "$sql" in
      *server_version_num*) echo 'server|17|17.12' ;;
      *pg_database*) printf '%s\n' langfuse postgres runtime ;;
      *relkind*) echo "rows|$db|public.items|1" ;;
    esac ;;
  *) echo "$*" >>"$STUB/calls"; exit 1 ;;
esac
SH
  chmod +x "$stub/bin/kubectl"
  now=$(yq -n 'now | tz("UTC") | format_datetime("2006-01-02T15:04:05Z")')

  # attempt <메시지, 빈 값이면 통과> <이미지> <cluster.json에 할 yq> [objectstore.json에 할 yq]
  attempt() {
    image=$minor yq -n -o=json '{"spec": {"imageName": strenv(image), "instances": 3, "plugins": [
        {"name": "barman-cloud.cloudnative-pg.io", "isWALArchiver": true, "parameters": {"serverName": "runtime-pg-17"}}]},
      "status": {"phase": "Cluster in healthy state", "readyInstances": 3, "image": strenv(image),
        "currentPrimary": "runtime-pg-1", "conditions": [{"type": "ContinuousArchiving", "status": "True"}]}} | '"$3" \
      >"$stub/cluster.json" || return 1
    image=$minor yq -n -o=json '{"items": [{"spec": {"containers": [{"name": "postgres", "image": strenv(image)}]}}]}' \
      >"$stub/pods.json"
    now=$now yq -n -o=json '{"status": {"serverRecoveryWindow":
      {"runtime-pg-17": {"lastSuccessfulBackupTime": strenv(now)}}}} | '"${4:-.}" >"$stub/objectstore.json" || return 1
    : >"$stub/calls"
    STUB=$stub PATH="$stub/bin:$PATH" docs/runbooks/postgres-upgrade.sh start "$pg" "$2" "$stub/record" \
      >"$tmp/out" 2>&1 && { echo "가짜 kubectl인데 성공함"; return 1; }
    if [ -z "$1" ]; then
      grep -q '^exec' "$stub/calls" || { echo "조건을 다 갖췄는데 멈춤"; cat "$tmp/out"; return 1; }
    else
      grep -qF -- "$1" "$tmp/out" || { echo "출력에 없음: $1"; cat "$tmp/out"; return 1; }
      [ ! -s "$stub/calls" ] || { echo "$1: 멈추지 않고 더 진행함"; cat "$stub/calls"; return 1; }
    fi
  }
  local window='.status.serverRecoveryWindow."runtime-pg-17"'
  attempt "" "$major" . || return 1
  attempt '완료된 기본 백업이 없음' "$major" . 'del(.status)' || return 1
  attempt '완료된 기본 백업이 없음' "$major" . \
    ".status.serverRecoveryWindow.\"runtime-pg-16\" = $window | del($window)" || return 1
  attempt '26시간 안이어야 함' "$major" . "$window.lastSuccessfulBackupTime = \"2026-01-01T00:00:00Z\"" || return 1
  attempt 'WAL 아카이브가 멈춰 있음' "$major" '.status.conditions[0].status = "False"' || return 1
  attempt '준비된 상태가 아님' "$major" '.status.readyInstances = 2' || return 1
  attempt '대기 데이터센터의 클러스터라' "$major" '.spec.replica = {"self": "remote", "primary": "main"}' || return 1
  attempt "" "$first" '.spec.replica = {"self": "remote", "primary": "main"}' || return 1
  attempt "" "$major" '.spec.replica = {"self": "main", "primary": "main"}' || return 1
  attempt '메이저는 내릴 수 없음' "${minor/:17./:16.}" . || return 1
  attempt '이미지' "${minor%@*}" . || return 1
}

# DB는 이름순으로 기록함. 마지막이 아닌 DB의 실패도 이미지 변경과 대조를 막아야 함.
# 가짜 kubectl과 정상 상태의 클러스터는 앞 단계의 것
incomplete_record_stops_upgrade() {
  local stub="$tmp/stub" fail
  image=$minor yq -i -p=json -o=json '.spec.imageName = strenv(image) | .status.readyInstances = 3 |
    .status.conditions[0].status = "True" | .spec.replica = {"self": "main", "primary": "main"} |
    .spec.externalClusters = [{"plugin": {"parameters": {"serverName": "old"}}}]' "$stub/cluster.json" || return 1

  # run_with <실패시킬 「DB SQL」의 글롭> <인자...>
  run_with() {
    local fail=$1
    shift
    : >"$stub/calls"
    STUB_FAIL=$fail STUB=$stub PATH="$stub/bin:$PATH" docs/runbooks/postgres-upgrade.sh "$@"
  }
  rm -f "$stub/record"
  run_with none start "$pg" "$first" "$stub/record" >"$tmp/out" 2>&1
  grep -q '^patch cluster' "$stub/calls" || { echo "기록이 온전한데 이미지를 바꾸지 않음"; cat "$tmp/out"; return 1; }
  # 상대 데이터센터와의 복제가 읽는 폴더도 차트처럼 함께 바꿈
  [ "$(grep -o '"serverName":"[^"]*"' "$stub/calls" | sort | uniq -c | tr -s ' ')" = ' 2 "serverName":"runtime-pg-17"' ] ||
    { echo "보관 폴더가 다름"; cat "$stub/calls"; return 1; }
  sed "s#^image|.*#image|$minor|$minor#" "$stub/record" >"$stub/finish"
  if ! run_with none finish "$pg" "$stub/finish" >"$tmp/out" 2>&1 || ! grep -q '표 3개, 3행' "$tmp/out"; then
    echo "기록이 온전한데 대조하지 못함"; cat "$tmp/out"; return 1
  fi

  for fail in 'postgres *server_version_num*' 'postgres *pg_database*' \
    'langfuse *relkind*' 'postgres *relkind*' 'runtime *relkind*'; do
    rm -f "$stub/record"
    refused '전 상태를 기록하지 못함' run_with "$fail" start "$pg" "$first" "$stub/record" || return 1
    ! grep -q '^patch' "$stub/calls" || { echo "$fail: 불완전한 기록으로 이미지를 바꿈"; return 1; }
    [ ! -e "$stub/record" ] || { echo "$fail: 불완전한 기록 파일이 남음"; return 1; }
  done
  for fail in 'langfuse *relkind*' 'postgres *relkind*' 'runtime *relkind*'; do
    refused '후 상태를 기록하지 못해' run_with "$fail" finish "$pg" "$stub/finish" || return 1
  done
}

# --- kind 리허설

# sql <클러스터> <SQL>: 주 서버의 앱 DB에서 superuser로
sql() {
  k exec "$(k get cluster "$1" -o jsonpath='{.status.currentPrimary}')" -c postgres -- \
    psql -qXAt -v ON_ERROR_STOP=1 -d "$db" -c "$2"
}
# catalog_sql <클러스터>: 표준 입력의 SQL을 실행. 런북의 psql_on과 같음
catalog_sql() {
  k exec -i "$(k get cluster "$1" -o jsonpath='{.status.currentPrimary}')" -c postgres -- \
    env PGOPTIONS='-c search_path=pg_catalog' psql -qXAt -v ON_ERROR_STOP=1 -d "$db"
}
superuser_sql() { sql "$pg" "$1"; }
is() { [ "$1" = "$2" ] || { echo "기대값 $1"; echo "실제 값 $2"; return 1; }; }
is_true() { [ "$(sql "$@" 2>/dev/null)" = t ]; }
image_of() { k get cluster "$1" -o jsonpath='{.spec.imageName}'; }

# render_cluster <이미지>: 사내 값의 Cluster. 디스크와 자원만 kind에 맞춤
render_cluster() {
  helm template bot-platform "$chart" -n "$ns" --show-only templates/postgres/cluster.yaml \
    -f values-company.yaml -f tests/fixtures/values/company-site.yaml \
    --set-string "postgres.image.tag=${1#"$repository":}" \
    --set "postgres.storageClass=standard,postgres.clusters.$db.storageSize=1Gi,postgres.clusters.$db.walStorageSize=1Gi" \
    --set "postgres.clusters.$db.resources.requests.cpu=100m,postgres.clusters.$db.resources.requests.memory=256Mi" \
    --set "postgres.clusters.$db.resources.limits.memory=512Mi" \
    --set-string "postgres.clusters.$db.resources.limits.cpu=1" |
    pg=$pg yq 'select(.kind == "Cluster" and .metadata.name == strenv(pg))'
}

create_cluster() {
  export KUBECONFIG="$tmp/kubeconfig"
  kind_name=cnpg-upgrade-$$
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes: [{role: control-plane}, {role: worker}, {role: worker}]\n' \
    >"$tmp/kind.yaml"
  kind create cluster --name "$kind_name" --image "$node_image" --config "$tmp/kind.yaml" --wait 180s || return 1
  # 인스턴스 셋이 서로 다른 노드에 있어야 해 제어부 노드도 씀
  kubectl taint nodes "$kind_name-control-plane" node-role.kubernetes.io/control-plane- >/dev/null || return 1

  preload_images cloudnative-pg plugin-barman-cloud plugin-barman-cloud-sidecar postgresql seaweedfs || return 1
  first=$first minor=$minor yq -n '{"images": ([strenv(first), strenv(minor)] | map(capture("^(?P<repository>[^:]+):(?P<tag>[^@]+)@(?P<digest>.+)$"))),
    "prerequisites": []}' >"$tmp/old-images.yaml" || return 1
  local/preload.sh --kind "$kind_name" "$tmp/old-images.yaml" || return 1

  install_cert_manager || return 1
  kubectl create namespace "$ns" >/dev/null && apply_secrets || return 1
  # 운영자와 NetworkPolicy. 업그레이드 Job과 새 클러스터도 이 정책 아래에서 돎
  helm template bot-platform "$chart" -n "$ns" -f values-local.yaml --set tags.data=false |
    yq 'select(.metadata.name | test("clickhouse|egress-|edge-") | not)' >"$tmp/operators.yaml" || return 1
  kubectl apply -n "$ns" --server-side -f "$tmp/operators.yaml" >/dev/null || return 1
  k rollout status deployment/bot-platform-cloudnative-pg --timeout=180s >/dev/null &&
    k rollout status deployment/bot-platform-plugin-barman-cloud --timeout=180s >/dev/null &&
    certificates_ready || return 1
  apply_object_store || return 1

  helm template bot-platform "$chart" -n "$ns" --show-only templates/postgres/image-guard.yaml |
    kubectl apply -f - >/dev/null || return 1
  render_cluster "$first" >"$tmp/cluster.yaml" || return 1
  wait_until 60 "Cluster 적용" k apply -f "$tmp/cluster.yaml" || return 1
  k wait "cluster/$pg" --for=condition=Ready --timeout=600s || return 1
  k wait "cluster/$pg" --for=condition=ContinuousArchiving --timeout=180s || return 1
  sql "$pg" "SET ROLE $db; CREATE TABLE items (id bigserial PRIMARY KEY, note text);
    INSERT INTO items (note) SELECT 'row ' || i FROM generate_series(1, 20000) i;
    CREATE TABLE commits (id text PRIMARY KEY);
    CREATE MATERIALIZED VIEW filled AS SELECT id FROM items;
    CREATE MATERIALIZED VIEW unfilled AS SELECT id FROM items WITH NO DATA" || return 1
  start_writer
}

# /tmp/target의 「주소 구간 비밀번호」로 INSERT를 반복하고 응답을 받은 것만 id와 시각을 적음
start_writer() {
  k apply -f - >/dev/null <<YAML || return 1
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: writer-out}
spec:
  podSelector: {matchLabels: {app: writer}}
  policyTypes: [Egress]
  egress: [{to: [{podSelector: {matchExpressions: [{key: cnpg.io/cluster, operator: Exists}]}}]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: writer-in}
spec:
  podSelector: {matchExpressions: [{key: cnpg.io/cluster, operator: Exists}]}
  policyTypes: [Ingress]
  ingress: [{from: [{podSelector: {matchLabels: {app: writer}}}], ports: [{port: 5432}]}]
---
apiVersion: v1
kind: Pod
metadata: {name: writer, labels: {app: writer}}
spec:
  terminationGracePeriodSeconds: 0
  containers:
    - name: writer
      image: ${major}
      command:
        - bash
        - -c
        - |
          write() {
            local i=0
            while sleep 0.05; do
              read -r host phase PGPASSWORD </tmp/target
              if [ "\$host" = stop ]; then touch /tmp/stopped.\$1; continue; fi
              rm -f /tmp/stopped.\$1
              i=\$((i + 1))
              export PGPASSWORD
              if PGCONNECT_TIMEOUT=2 timeout 5 psql -h "\$host" -U ${db} -d ${db} -qX -v ON_ERROR_STOP=1 \
                -c "INSERT INTO commits VALUES ('\$phase-\$1-\$i')" 2>/dev/null; then
                echo "\$phase-\$1-\$i \$(date +%s%3N)" >>/tmp/confirmed
              fi
            done
          }
          echo stop >/tmp/target
          for w in 1 2 3 4; do write \$w & done
          wait
YAML
  k wait --for=condition=Ready pod/writer --timeout=60s >/dev/null
}

in_writer() { k exec writer -- bash -c "$1"; }

# write_to <클러스터> <구간>: 쓰기를 시작하고 확인된 커밋 20건을 기다림
write_to() {
  local password
  password=$(k get secret "$1-app" -o jsonpath='{.data.password}' | base64 -d) || return 1
  in_writer "rm -f /tmp/stopped.*; echo '$1-rw $2 $password' >/tmp/next && mv /tmp/next /tmp/target" || return 1
  wait_until 60 "$1에 $2 커밋 20건" in_writer "[ \$(grep -c '^$2-' /tmp/confirmed) -ge 20 ]"
}

stop_writes() {
  in_writer 'rm -f /tmp/stopped.*; echo stop >/tmp/target' || return 1
  wait_until 30 "쓰기 멈춤" in_writer 'ls /tmp/stopped.1 /tmp/stopped.2 /tmp/stopped.3 /tmp/stopped.4 >/dev/null 2>&1'
}

# verify_commits <클러스터> <구간>: 확인된 커밋이 모두 있는지
verify_commits() {
  local lost
  in_writer 'cat /tmp/confirmed' | grep "^$2-" >"$tmp/confirmed" || { echo "$2: 확인된 커밋이 없음"; return 1; }
  sql "$1" "SELECT id FROM commits" | LC_ALL=C sort >"$tmp/rows" || return 1
  lost=$(comm -23 <(cut -d' ' -f1 "$tmp/confirmed" | LC_ALL=C sort) "$tmp/rows") || return 1
  [ -z "$lost" ] || { echo "확인된 커밋 유실: $(head -n 5 <<<"$lost" | tr '\n' ' ')"; return 1; }
  echo "$2: 확인된 커밋 $(wc -l <"$tmp/confirmed" | tr -d ' ')건 유실 0건"
}

# pause_ms <전 구간> <후 구간>: 전 구간의 마지막 커밋부터 후 구간의 첫 커밋까지
pause_ms() {
  in_writer 'cat /tmp/confirmed' | awk -v a="$1-" -v b="$2-" '
    index($1, a) == 1 && $2 > last { last = $2 }
    index($1, b) == 1 && (!first || $2 < first) { first = $2 }
    END { print first - last }'
}

# 형식은 postgres-upgrade.sh가 행 수를 세는 호출과 확장을 갱신하는 호출의 것. 뒤 단계는 모두 이 함수가 있는 DB에서 돎
app_plants_functions() { plant_format "$db" 'text, text, name, name' 'text, name'; }
record_never_calls_app_functions() {
  upgrade record "$pg" >"$tmp/planted" || return 1
  planted_format_is_not_called "$db" || return 1
  grep -q '^rows|runtime|public.items|20000$' "$tmp/planted" || { cat "$tmp/planted"; echo "표를 세지 않음"; return 1; }
}
# 메이저의 finish까지 거친 뒤에 봄. pgaudit을 다시 만드는 SQL도 format으로 만듦
upgrade_never_calls_app_functions() {
  is '2 public, pg_catalog' "$(sql "$pg" "SELECT count(*) || ' ' || current_setting('search_path') FROM pg_proc
    WHERE proname = 'format' AND pronamespace = 'public'::regnamespace")" && planted_format_is_not_called "$db"
}

upgrade_without_backup_is_refused() {
  refused '완료된 기본 백업이 없음' upgrade start "$pg" "$minor" "$tmp/refused" || return 1
  [ "$(image_of "$pg")" = "$first" ] || { echo "이미지가 바뀜"; return 1; }
}

# 자동 동기화가 새 이미지를 먼저 적용하면 백업 확인을 건너뛰게 됨
manifest_cannot_start_an_upgrade() {
  render_cluster "$major" >"$tmp/new.yaml" || return 1
  refused 'docs/runbooks/postgres-upgrade.sh로 먼저' k apply -f "$tmp/new.yaml" || return 1
  [ "$(image_of "$pg")" = "$first" ] || { echo "이미지가 바뀜"; return 1; }
}

minor_updates_standbys_first_then_switches_over() {
  local old last gap
  old=$(k get cluster "$pg" -o jsonpath='{.status.currentPrimary}')
  upgrade backup "$pg" && write_to "$pg" minor || return 1
  upgrade start "$pg" "$minor" "$tmp/minor" && upgrade finish "$pg" "$tmp/minor" || return 1
  stop_writes && verify_commits "$pg" minor || return 1
  [ "$(k get cluster "$pg" -o jsonpath='{.status.currentPrimary}')" != "$old" ] || { echo "스위치오버가 없었음"; return 1; }
  last=$(k get pods -l "cnpg.io/cluster=$pg" --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].metadata.name}')
  [ "$last" = "$old" ] || { echo "옛 주 서버 ${old}가 아닌 ${last}가 마지막에 바뀜"; return 1; }
  gap=$(cut -d' ' -f2 "$tmp/confirmed" | sort -n | awk 'NR > 1 && $1 - p > m {m = $1 - p} {p = $1} END {print m}')
  echo "측정 마이너: 쓰기가 가장 오래 끊긴 시간 ${gap}ms"
  [ "$gap" -le "$rto_ms" ] || { echo "${rto_ms}ms를 넘음"; return 1; }
}

logical_replication_moves_to_new_major() {
  local lsn
  write_to "$pg" online || return 1
  sql "$pg" "ALTER ROLE $db REPLICATION" || return 1
  k get cluster "$pg" -o yaml | IMAGE=$major yq --from-file docs/runbooks/postgres-upgrade-logical.yq |
    k apply -f - >/dev/null || return 1
  k wait "cluster/$pg-next" --for=condition=Ready --timeout=600s || return 1
  wait_until 180 "처음 복사" is_true "$pg-next" "SELECT count(*) > 0 AND bool_and(srsubstate = 'r') FROM pg_subscription_rel" || return 1

  stop_writes || return 1
  lsn=$(sql "$pg" "SELECT pg_current_wal_lsn()") || return 1
  wait_until 60 "남은 변경 적용" is_true "$pg" \
    "SELECT bool_and(replay_lsn >= '$lsn') FROM pg_stat_replication WHERE application_name = 'next'" || return 1
  catalog_sql "$pg" >"$tmp/objects" <<'SQL' || return 1
SELECT format('SELECT setval(%L, %s);', format('%I.%I', schemaname, sequencename), last_value)
FROM pg_sequences WHERE last_value IS NOT NULL;
SELECT format('REFRESH MATERIALIZED VIEW %s;', oid::regclass)
FROM pg_class WHERE relkind = 'm' AND relispopulated ORDER BY oid;
SQL
  catalog_sql "$pg-next" <"$tmp/objects" >/dev/null || return 1
  upgrade record "$pg" >"$tmp/origin" && upgrade record "$pg-next" >"$tmp/next" &&
    upgrade compare "$tmp/origin" "$tmp/next" || return 1
  write_to "$pg-next" switched || return 1
  stop_writes || return 1
  verify_commits "$pg-next" online && verify_commits "$pg-next" switched || return 1
  # 스위치오버를 거친 시퀀스는 미리 받아 둔 값만큼(최대 32) 건너뛸 수 있음
  is_true "$pg-next" "INSERT INTO items (note) VALUES ('next') RETURNING id > 20000" ||
    { echo "시퀀스가 이어지지 않음"; return 1; }
  echo "측정 논리 복제: 쓰기 중단 $(pause_ms online switched)ms"

  k delete subscription "$pg-next" >/dev/null && k delete publication "$pg-next" >/dev/null &&
    k delete cluster "$pg-next" >/dev/null || return 1
  sql "$pg" "ALTER ROLE $db NOREPLICATION" || return 1
  is_true "$pg" "SELECT count(*) = 0 FROM pg_replication_slots WHERE slot_type = 'logical'" ||
    { echo "논리 복제 슬롯이 남음"; return 1; }
}

# regproc 열이 있으면 pg_upgrade가 거부함
failed_major_goes_back_to_old_image() {
  upgrade backup "$pg" || return 1
  sql "$pg" "CREATE TABLE blocker (f regproc)" || return 1
  refused 'pg_upgrade가 실패함' upgrade start "$pg" "$major" "$tmp/failed" || return 1
  upgrade revert "$pg" || return 1
  [ "$(image_of "$pg")" = "$minor" ] || { echo "이미지 $(image_of "$pg")"; return 1; }
  upgrade record "$pg" >"$tmp/reverted" && upgrade compare "$tmp/failed" "$tmp/reverted" || return 1
  sql "$pg" "DROP TABLE blocker"
}

# 1초마다 「시각 접속되는지 동기 대기 수」. 메이저 업그레이드의 구간을 나눠 봄
sample() {
  local n
  while sleep 1; do
    n=$(sql "$pg" "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'quorum'
      AND current_setting('server_version_num')::int >= 180000" 2>/dev/null) || n=down
    echo "$(date +%s) $n"
  done >"$tmp/samples"
}

in_place_major_keeps_rows_and_updates_extensions() {
  local began sampler
  write_to "$pg" before && stop_writes || return 1
  began=$(date +%s)
  sample &
  sampler=$!
  upgrade start "$pg" "$major" "$tmp/major" && upgrade finish "$pg" "$tmp/major"
  local rc=$?
  kill "$sampler" 2>/dev/null
  wait "$sampler" 2>/dev/null
  [ "$rc" = 0 ] && write_to "$pg" after && stop_writes || return 1
  verify_commits "$pg" before && verify_commits "$pg" after || return 1
  grep -q '^rows|runtime|public.filled|20000$' "$tmp/major.after" || { echo "구체화 뷰를 세지 않음"; return 1; }
  ! grep -q '|public.unfilled|' "$tmp/major.after" || { echo "채우지 않은 구체화 뷰를 셈"; return 1; }
  grep -q '|pgaudit|18' "$tmp/major.after" || { echo "pgaudit이 새 버전이 아님"; return 1; }
  awk -v t="$began" '
    $2 == "down" { fell = 1; next }
    fell && !up { up = $1 - t }
    fell && $2 > 0 && !sync { sync = $1 - t }
    END { printf "측정 in-place: 새 주 서버 접속 %d초, 첫 동기 대기 %d초\n", up, sync }' "$tmp/samples"
  echo "측정 in-place: 쓰기 중단 $(pause_ms before after)ms"

  # 쓰기를 다시 연 뒤에는 행 수가 달라 같은 대조가 실패함
  refused '행 수 runtime|public.commits' upgrade finish "$pg" "$tmp/major" || return 1
  refused '되돌릴 수 없음' upgrade revert "$pg"
}

# 병합 뒤의 동기화가 이미 올린 클러스터를 다시 건드리지 않는지
manifest_matches_upgraded_cluster() {
  local before
  before=$(k get cluster "$pg" -o jsonpath='{.metadata.generation}')
  k apply -f "$tmp/new.yaml" >/dev/null || return 1
  [ "$(k get cluster "$pg" -o jsonpath='{.metadata.generation}')" = "$before" ] ||
    { echo "차트를 적용하니 spec이 바뀜"; return 1; }
}

upgraded_cluster_writes_to_its_own_folder() {
  upgrade backup "$pg" || return 1
  k get objectstore postgres-backup -o yaml |
    yq -e '.status.serverRecoveryWindow | (has("runtime-pg-17") and has("runtime-pg-18"))' >/dev/null
}

# 메이저 뒤의 되돌리기는 이전 폴더의 백업에서 복구
old_backup_restores_rows_before_the_upgrade() {
  local target
  target=$(grep '^target|' "$tmp/major" | cut -d'|' -f2)
  k get cluster "$pg" -o yaml |
    image=$minor yq '.spec.imageName = strenv(image) | .spec.plugins[0].parameters.serverName = "runtime-pg-17"' |
    TARGET=$target yq --from-file docs/runbooks/postgres-cnpg-restore.yq | k apply -f - >/dev/null || return 1
  k wait "cluster/$pg-restore" --for=condition=Ready --timeout=600s || return 1
  upgrade record "$pg-restore" >"$tmp/restored" || return 1
  diff <(grep '^rows' "$tmp/major") <(grep '^rows' "$tmp/restored") || return 1
  echo "복구 $(grep '^server' "$tmp/restored"), 표 $(grep -c '^rows' "$tmp/restored")개의 행 수 일치"
}

diagnose() {
  echo "--- 진단"
  kubectl get nodes
  k get cluster,backup,publication,subscription,jobs,pods -o wide
  k get objectstore -o yaml | yq '.items[].status'
  k get events --sort-by=.lastTimestamp | tail -n 50
  k logs -l app.kubernetes.io/name=cloudnative-pg --tail=40
  k logs -l "cnpg.io/cluster in ($pg, $pg-next, $pg-restore)" --all-containers --prefix --tail=25 --max-log-requests=40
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

step archive_folder_follows_major
step comparison_reports_rows_and_extensions
step upgrade_stops_without_recent_backup
step incomplete_record_stops_upgrade
if [ "$mode" = render ]; then
  echo "${run}개 실행, 0개 실패. 클러스터 테스트는 돌리지 않음(render)"
  exit 0
fi
step create_cluster
step app_plants_functions
step record_never_calls_app_functions
step upgrade_without_backup_is_refused
step manifest_cannot_start_an_upgrade
step minor_updates_standbys_first_then_switches_over
step logical_replication_moves_to_new_major
step failed_major_goes_back_to_old_image
step in_place_major_keeps_rows_and_updates_extensions
step upgrade_never_calls_app_functions
step manifest_matches_upgraded_cluster
step upgraded_cluster_writes_to_its_own_folder
step old_backup_restores_rows_before_the_upgrade
echo "${run}개 실행, 0개 실패"
