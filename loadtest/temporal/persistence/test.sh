#!/usr/bin/env bash
# 컨테이너 없이 하는 확인. Helm과 Compose의 두 저장소가 다른 DB인지, run.sh가 잘못된 인자를 거부하는지
# 테스트 함수는 마지막 반복문에서 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 2

for tool in docker helm yq; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

chart=charts/bot-platform
persistence=temporal.server.config.persistence

# rejects <stderr에 있어야 하는 문구> <helm template 인자>...
rejects() {
  local want=$1
  shift
  if helm template bot-platform "$chart" "$@" >/dev/null 2>"$tmp/err"; then
    echo "렌더링이 성공함: $*"
    return 1
  fi
  grep -qF -- "$want" "$tmp/err" || { cat "$tmp/err"; return 1; }
}

# stores: 표준 입력의 Temporal 설정에서 두 저장소가 실제로 붙는 주소와 DB
stores() {
  sed 's/{{[^}]*}}/x/' | yq '.persistence | (.datastores[.defaultStore], .datastores[.visibilityStore]) |
    .sql.connectAddr + "/" + .sql.databaseName'
}
expect_stores() {
  local want=$'temporal-pg-rw:5432/temporal\ntemporal-pg-rw:5432/temporal_visibility'
  [ "$1" = "$want" ] || { echo "저장소: $1"; return 1; }
}

helm_stores_are_separate() {
  helm template bot-platform "$chart" -n bot-platform -f "$1" ${2:+-f "$2"} >"$tmp/helm.yaml" || return 1
  expect_stores "$(yq -N 'select(.kind == "ConfigMap") | .data."config_template.yaml" | select(. != null)' "$tmp/helm.yaml" | stores)"
}
helm_company_stores_are_separate() { helm_stores_are_separate values-company.yaml tests/fixtures/values/company-site.yaml; }
helm_local_stores_are_separate() { helm_stores_are_separate values-local.yaml; }
compose_stores_are_separate() {
  docker compose --env-file env/local.env -f compose/compose.yaml config >"$tmp/compose.yaml" || return 1
  expect_stores "$(yq '.configs.temporal-config.content' "$tmp/compose.yaml" | stores)"
}

schema_rejects_one_database() {
  rejects "at '/${persistence//.//}/datastores/visibility/sql/databaseName'" \
    --set "$persistence.datastores.visibility.sql.databaseName=temporal" &&
    rejects "at '/${persistence//.//}/datastores/default/sql/databaseName'" \
      --set "$persistence.datastores.default.sql.databaseName=temporal_visibility"
}
schema_rejects_one_store() {
  rejects "at '/${persistence//.//}/visibilityStore'" --set "$persistence.visibilityStore=default" &&
    rejects "at '/${persistence//.//}/defaultStore'" --set "$persistence.defaultStore=visibility"
}

# refuses <문구> <run.sh 인자>...: Docker를 부르기 전에 2로 끝남. 거부하지 않아도 컨테이너를 띄우지 않게 docker를 가짜로 바꿈
refuses() {
  local want=$1 rc
  shift
  mkdir -p "$tmp/bin" && printf '#!/bin/sh\necho "docker를 부름" >&2\nexit 1\n' >"$tmp/bin/docker" && chmod +x "$tmp/bin/docker"
  PATH="$tmp/bin:$PATH" loadtest/temporal/persistence/run.sh "$@" >"$tmp/out" 2>&1
  rc=$?
  if [ "$rc" -ne 2 ] || ! grep -qF -- "$want" "$tmp/out"; then
    echo "종료 코드 $rc"
    cat "$tmp/out"
    return 1
  fi
}
run_refuses_folder_in_use() {
  mkdir "$tmp/db" && touch "$tmp/db/PG_VERSION" && refuses '비어 있지 않음' --smoke --data "$tmp/db" &&
    [ -e "$tmp/db/PG_VERSION" ]
}
run_refuses_wrong_arguments() {
  refuses '폴더가 아님' --data "$tmp/none" && refuses '파일이 없음' --env "$tmp/none" &&
    refuses '사용법' --data && refuses '사용법' --smok
}

ran=0 failed=0
for t in helm_company_stores_are_separate helm_local_stores_are_separate compose_stores_are_separate \
  schema_rejects_one_database schema_rejects_one_store run_refuses_folder_in_use run_refuses_wrong_arguments; do
  ran=$((ran + 1))
  if "$t" >"$tmp/log" 2>&1; then
    echo "ok $t"
  else
    echo "FAIL $t"
    sed 's/^/    /' "$tmp/log"
    failed=$((failed + 1))
  fi
done
echo "${ran}개 실행, ${failed}개 실패"
[ "$failed" -eq 0 ]
