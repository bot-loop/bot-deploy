#!/usr/bin/env bash
# env/local.env의 전체 구성을 compose/deploy.sh로 띄워 확인. 이미지를 받는 네트워크와 메모리 10GiB쯤이 필요함
# 비밀값은 매번 만든 임시 값. 끝나면 이 스크립트가 띄운 프로젝트의 컨테이너, 네트워크, 볼륨만 지움
# 실패하면 컨테이너 상태와 로그를 out/compose-smoke에 남김
# 단계 함수는 마지막 반복문에서 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/../.." || exit

for tool in docker yq python3 go openssl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

tmp=$(mktemp -d)
project=bot-compose-smoke-$$
artifacts=out/compose-smoke
# 배포 스크립트가 쓰는 값도 같아야 하므로 프로젝트 이름을 변수로 줌. 포트 0은 빈 포트를 자동으로 고름
environment=(env -i "PATH=$PATH" "HOME=$HOME" "COMPOSE_PROJECT_NAME=$project" "BOT_SECRETS_DIR=$tmp/secrets" PROXY_HTTPS_PORT=0)
dc() { "${environment[@]}" docker compose --env-file env/local.env -f compose/compose.yaml "$@"; }
cleanup() {
  dc down -v --remove-orphans --timeout 10 >/dev/null 2>"$tmp/down" || cat "$tmp/down" >&2
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
# shellcheck source=ci/compose/lib.sh
. ci/compose/lib.sh

images_are_loaded() { within 900 "${environment[@]}" docker compose --env-file env/local.env -f compose/compose.yaml pull --quiet --policy missing; }

stack_becomes_healthy() {
  within 1200 "${environment[@]}" compose/deploy.sh env/local.env || return 1
  all_healthy
}

postgres_accepts_writes() {
  local name
  for name in runtime ontology temporal langfuse; do
    dc exec -T -u postgres "$name-pg" psql -XAtq -v ON_ERROR_STOP=1 -d "$name" \
      -c 'CREATE TEMP TABLE smoke AS SELECT 1 AS n' -c 'SELECT current_database(), n, pg_is_in_recovery() FROM smoke' \
      >"$tmp/row" || return 1
    [ "$(cat "$tmp/row")" = "$name|1|f" ] || { echo "$name-pg: $(cat "$tmp/row")"; return 1; }
  done
}

# temporal <인자>...: UI가 쓰는 클라이언트 인증서로 frontend에 접속. 비밀값 폴더가 0700이라 root로 읽음
temporal() {
  docker run --rm --user 0:0 --network "${project}_app" -v "$tmp/secrets/temporal-web-tls:/tls:ro" "$(yq '.services.temporal-schema.image' compose/data.yaml)" \
    temporal "$@" --address bot-platform-temporal-frontend:7233 --tls-server-name temporal-frontend \
    --tls-ca-path /tls/ca.crt --tls-cert-path /tls/tls.crt --tls-key-path /tls/tls.key
}
# describe는 DB에서 클러스터 정보를 읽음
temporal_serves() {
  temporal operator cluster health >"$tmp/health" || return 1
  grep -qx SERVING "$tmp/health" || { cat "$tmp/health"; return 1; }
  temporal operator cluster describe
}

opensearch() {
  # shellcheck disable=SC2016  # 컨테이너 안의 셸이 풂
  dc exec -T opensearch sh -euc '
    printf "user = \"admin:%s\"\n" "$(cat /run/secrets/opensearch-admin-password)" |
      curl -fsSk -K - -H "content-type: application/json" "$@"' - "$@"
}
opensearch_stores_a_document() {
  opensearch -X PUT 'https://opensearch-cluster-master:9200/compose-smoke/_doc/1?refresh=true' -d '{"n": 1}' || return 1
  opensearch 'https://opensearch-cluster-master:9200/compose-smoke/_count' >"$tmp/count" || return 1
  [ "$(yq -p=json '.count' "$tmp/count")" = 1 ] || { cat "$tmp/count"; return 1; }
}

# Collector가 받은 기록이 ClickHouse까지 저장됐는지 봄
collector_receives_example_run() {
  local trace
  trace=$(emit) || { cat "$tmp/emitted"; return 1; }
  # 강제 종료 뒤에 다시 부를 때 먼저 저장한 기록을 세지 않게 함
  ! grep -qx "$trace" "$tmp/traces" 2>/dev/null || { echo "먼저 보낸 trace와 ID가 같음: $trace"; return 1; }
  echo "$trace" >>"$tmp/traces"
  wait_for 300 stored "$trace"
}

every_service_comes_back_after_kill() {
  local service services start rc=0
  services=$(long_running) && [ -n "$services" ] || return 1
  for service in $services; do
    start=$SECONDS
    if comes_back "$service" 300 </dev/null; then echo "$service: $((SECONDS - start))초"; else rc=1; fi
  done
  # 뒤에 끝낸 서비스 때문에 앞의 서비스가 멈추지 않았는지 다시 봄
  wait_for 300 all_healthy || rc=1
  return "$rc"
}

make_secrets "$tmp/secrets" && build_example_run "$tmp/emit" linux || exit 1
ran=0 failed=0
run() {
  local start=$SECONDS
  ran=$((ran + 1))
  if "$1" >"$tmp/out" 2>&1; then
    echo "ok $1 ($((SECONDS - start))초)"
    [ "$1" != every_service_comes_back_after_kill ] || sed 's/^/    /' "$tmp/out"
  else
    echo "FAIL $1"
    sed 's/^/    /' "$tmp/out"
    failed=$((failed + 1))
    return 1
  fi
}
# 뜨지 않은 구성에서 뒤 단계의 실패는 원인을 가림
if run images_are_loaded && run stack_becomes_healthy; then
  for t in postgres_accepts_writes temporal_serves opensearch_stores_a_document collector_receives_example_run \
    every_service_comes_back_after_kill postgres_accepts_writes temporal_serves opensearch_stores_a_document \
    collector_receives_example_run; do
    run "$t"
  done
fi
echo "${ran}개 실행, ${failed}개 실패"
if [ "$failed" -gt 0 ]; then
  save_logs "$artifacts"
  echo "로그: ${artifacts}"
  exit 1
fi
