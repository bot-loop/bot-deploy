#!/usr/bin/env bash
# ci/kind/smoke.sh가 준비 안 된 구성요소를 실패로 끝내는지 확인. kind·kubectl·helm·docker·crane·go는 가짜라 클러스터가 필요 없음
# 테스트 함수는 마지막 반복문에서 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

for tool in yq python3 openssl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
mkdir -p "$tmp/bin" "$tmp/record/cmd/botrecord-emit/testdata"
export CALLS="$tmp/calls" RECORD="$tmp/record" FAULT=
echo '{"start": "2026-01-01T00:00:00Z", "end": "2026-01-01T00:01:00Z", "steps": []}' \
  >"$RECORD/cmd/botrecord-emit/testdata/run.json"

# 가짜는 FAULT에 적은 고장 하나만 내고 나머지는 성공함
cat >"$tmp/bin/kind" <<'FAKE'
#!/usr/bin/env bash
echo "kind $*" >>"$CALLS"
case "$1 $2" in
  "create cluster") [ "$FAULT" != no-cluster ] ;;
  "get nodes") echo node ;;
esac
FAKE

cat >"$tmp/bin/helm" <<'FAKE'
#!/usr/bin/env bash
echo "helm $*" >>"$CALLS"
case "$*" in
  "upgrade bot-platform "*) [ "$FAULT" != data-timeout ] || { echo "Error: context deadline exceeded" >&2; exit 1; } ;;
  "install bot-platform "*) [ "$FAULT" != operators-timeout ] ;;
esac
FAKE

cat >"$tmp/bin/docker" <<'FAKE'
#!/usr/bin/env bash
# 노드에 이미 모든 이미지가 있는 docker
[ "$1" != version ] || echo amd64
[ "$FAULT" != preload ]
FAKE

cat >"$tmp/bin/go" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  list) echo "$RECORD" ;;
  build)
    printf '%s\n' '#!/usr/bin/env bash' 'echo "emit $*" >>"$CALLS"' \
      '[ "$FAULT" = no-trace-id ] || echo "sent trace_id=0af7651916cd43dd8448eb211c80319c"' \
      '[ "$FAULT" != collector-rejects ]' >botrecord-emit
    chmod +x botrecord-emit
    ;;
esac
FAKE

cat >"$tmp/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "kubectl $*" >>"$CALLS"
[ "$1" != -n ] || shift 2
fault() { [ "$FAULT" = "$1" ]; }
case "$*" in
  "get clusters.postgresql.cnpg.io -o jsonpath="*)
    fault cluster-missing || echo runtime-pg
    printf '%s\n' temporal-pg ontology-pg langfuse-pg
    ;;
  "wait clusters.postgresql.cnpg.io "*) ! fault cluster-not-ready ;;
  "wait certificate "*) ! fault certificates-not-ready ;;
  "wait databaseroles.postgresql.cnpg.io "*) ! fault role-not-applied ;;
  "wait job -l app.kubernetes.io/name=temporal "*) ! fault temporal-schema ;;
  "wait clickhousecluster,"*) ! fault clickhouse-not-ready ;;
  "rollout status deployment/bot-platform-temporal-frontend "*) ! fault temporal-not-rolled-out ;;
  "rollout status deployment.apps/web "*) ! fault workload-not-ready ;;
  "exec deployment/bot-platform-temporal-admintools -- temporal operator cluster health")
    if fault temporal-unreachable; then echo "context deadline exceeded" >&2; exit 1; fi
    if fault temporal-not-serving; then echo NOT_SERVING; else echo SERVING; fi
    ;;
  "get deployment,"*) fault no-workloads || printf '%s\n' deployment.apps/web statefulset.apps/queue ;;
  "get events -A --field-selector reason=Pulled "*)
    fault no-pull-events || echo 'Container image "a" already present on machine'
    ! fault image-pulled || echo 'Successfully pulled image "b" in 3s'
    ;;
  "port-forward "*) fault no-port-forward || echo 'Forwarding from 127.0.0.1:40000 -> 4318' ;;
  "get pods -l clickhouse.com/role=clickhouse-server "*) echo pod/clickhouse-0 ;;
  "exec pod/clickhouse-0 "*) if fault not-stored; then echo 2; else echo 3; fi ;;
esac
FAKE

printf '#!/usr/bin/env bash\n' | tee "$tmp/bin/crane" >"$tmp/bin/sleep"
chmod +x "$tmp/bin/"*

# smoke <고장>: 출력은 $tmp/smoke, 만든 로그 폴더는 $logs, 종료 코드는 $code
smoke() {
  : >"$CALLS"
  FAULT=$1 PATH="$tmp/bin:$PATH" ci/kind/smoke.sh >"$tmp/smoke" 2>&1
  code=$?
  logs=$(sed -n 's/^ *이벤트와 로그: //p' "$tmp/smoke")
}

# 이름으로 만든 클러스터 하나만 지움
deletes_only_own_cluster() {
  local name
  name=$(sed -n 's/^kind create cluster --name \([^ ]*\) .*/\1/p' "$CALLS")
  [ -n "$name" ] && [ "$(grep '^kind delete' "$CALLS")" = "kind delete cluster --name $name" ]
}

passes_when_everything_is_ready() {
  smoke none
  cat "$tmp/smoke"
  [ "$code" -eq 0 ] && [ -z "$logs" ] && grep -qx '11개 실행, 0개 실패' "$tmp/smoke" &&
    grep -q '^emit -endpoint http://127\.0\.0\.1:40000/v1/traces ' "$CALLS" && deletes_only_own_cluster
}

# fails_at <단계> <실행한 단계 수> <고장>...: 고장마다 그 단계만 실패하고 1로 끝나며 이벤트와 로그를 남김
fails_at() {
  local want=$1 ran=$2 fault rc=0
  shift 2
  for fault in "$@"; do
    smoke "$fault"
    if [ "$code" -ne 1 ] || [ "$(sed -n 's/^FAIL \([a-z_]*\) .*/\1/p' "$tmp/smoke")" != "$want" ] ||
      ! grep -qx "${ran}개 실행, 1개 실패" "$tmp/smoke" || [ ! -f "$logs/events.txt" ] ||
      ! grep -q '^kind export logs ' "$CALLS" || ! deletes_only_own_cluster; then
      echo "고장 ${fault}: 종료 코드 ${code}"
      cat "$tmp/smoke"
      rc=1
    fi
    case $logs in out/kind-smoke.*) rm -rf "${logs:?}" ;; esac
  done
  return "$rc"
}

stops_when_cluster_is_not_created() { fails_at cluster_is_created 1 no-cluster; }
stops_when_images_are_not_loaded() { fails_at images_are_loaded 2 preload; }
stops_when_operators_time_out() { fails_at operators_are_installed 4 operators-timeout certificates-not-ready; }
stops_when_data_install_times_out() { fails_at data_is_installed 6 data-timeout; }
fails_when_postgres_is_not_ready() {
  fails_at postgres_clusters_are_ready 11 cluster-not-ready cluster-missing role-not-applied
}
fails_when_temporal_is_not_ready() {
  fails_at temporal_frontend_answers 11 temporal-schema temporal-not-rolled-out temporal-unreachable temporal-not-serving
}
fails_when_workload_is_not_ready() {
  fails_at workloads_are_ready 11 clickhouse-not-ready workload-not-ready no-workloads
}
fails_when_node_pulls_image() { fails_at no_image_is_pulled_by_node 11 image-pulled no-pull-events; }
fails_when_example_run_is_lost() {
  fails_at collector_receives_example_run 11 no-port-forward collector-rejects no-trace-id not-stored
}

ran=0 failed=0
for t in passes_when_everything_is_ready stops_when_cluster_is_not_created stops_when_images_are_not_loaded \
  stops_when_operators_time_out stops_when_data_install_times_out fails_when_postgres_is_not_ready \
  fails_when_temporal_is_not_ready fails_when_workload_is_not_ready fails_when_node_pulls_image \
  fails_when_example_run_is_lost; do
  ran=$((ran + 1))
  if "$t" >"$tmp/out" 2>&1; then
    echo "ok $t"
  else
    echo "FAIL $t"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
