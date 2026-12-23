#!/usr/bin/env bash
# 대기 데이터센터의 Cluster가 더 받을 WAL이 없는지 확인. 승격하기 전에 실행함
# 사용법: docs/runbooks/postgres-dr-check.sh <kubectl 컨텍스트> [클러스터...]
#   클러스터 기본값: runtime ontology temporal langfuse
# 종료 코드 0: 2분 동안 heartbeat가 그대로. 1: 하나라도 바뀌었거나 읽지 못함
# 주 데이터센터가 저장소에만 쓰지 못하고 살아 있는 경우는 구분하지 못함. 격리는 사람이 확인함
set -euo pipefail

context=${1:?첫 인자로 대기 데이터센터의 kubectl 컨텍스트가 필요함}
shift
[ $# -gt 0 ] || set -- runtime ontology temporal langfuse
# 살아 있는 주 서버는 archive_timeout 60초와 heartbeat 간격 20초 안에 WAL을 보냄
window=120

k() { kubectl --context "$context" -n bot-platform "$@"; }

heartbeat() {
  local pod
  pod=$(k get cluster "$1-pg" -o jsonpath='{.status.currentPrimary}')
  k exec -c postgres "$pod" -- psql -XAtq -v ON_ERROR_STOP=1 -d postgres \
    -c "SELECT pg_is_in_recovery(), at FROM ops.heartbeat"
}

before=()
for cluster in "$@"; do
  row=$(heartbeat "$cluster")
  [ "${row%%|*}" = t ] || { echo "${cluster}-pg: 대기가 아님" >&2; exit 1; }
  before+=("$row")
done
echo "${window}초 동안 새 WAL이 오는지 봄"
sleep "$window"

arriving=0
for cluster in "$@"; do
  row=$(heartbeat "$cluster")
  if [ "$row" = "${before[0]}" ]; then
    echo "${cluster}-pg: 마지막 heartbeat ${row#*|}. 이 뒤의 쓰기는 없음"
  else
    echo "${cluster}-pg: WAL이 계속 도착함(${before[0]#*|} -> ${row#*|}). 주 데이터센터가 살아 있거나 재생이 끝나지 않음" >&2
    arriving=1
  fi
  before=("${before[@]:1}")
done
exit "$arriving"
