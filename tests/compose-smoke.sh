#!/usr/bin/env bash
# ci/compose/lib.sh의 판정이 비정상을 놓치지 않는지, busybox만 쓰는 작은 Compose 프로젝트로 확인
# 전체 구성의 기동은 ci/compose/smoke.sh. 끝나면 이 스크립트가 띄운 프로젝트만 지움
# 테스트 함수는 마지막 반복문에서 이름으로 부름
# shellcheck disable=SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit

for tool in docker yq python3; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

tmp=$(mktemp -d)
project=bot-compose-smoke-test-$$
dc() { docker compose -p "$project" -f "$tmp/compose.yaml" "$@"; }
trap 'dc down -v --timeout 0 >/dev/null 2>&1; rm -rf "${tmp:?}"' EXIT
# shellcheck source=ci/compose/lib.sh
. ci/compose/lib.sh

# start [<yq 식>]: 정상 구성을 식으로 바꿔 띄움
start() {
  dc down -v --timeout 0 >/dev/null 2>&1
  cat >"$tmp/base.yaml" <<YAML
services:
  init:
    image: $busybox
    command: ["true"]
    restart: "no"
  server:
    image: $busybox
    command: [sh, -c, "echo started; touch /state/ran; exec sleep 3600"]
    restart: unless-stopped
    volumes: ["state:/state"]
    healthcheck: {test: [CMD, test, -e, /state/ran], interval: 1s, retries: 2}
volumes: {state: {}}
YAML
  yq "${1:-.}" "$tmp/base.yaml" >"$tmp/compose.yaml" || return 1
  dc up -d --pull never 2>"$tmp/up" || { cat "$tmp/up"; return 1; }
}

# reports <문구>: all_healthy가 그 한 줄만 내고 실패하는지
reports() {
  local got rc
  got=$(all_healthy); rc=$?
  [ "$rc $got" = "1 $1" ] || { echo "종료 코드 ${rc}, 출력: ${got}"; return 1; }
}

healthy_project_passes() {
  start && wait_for 30 all_healthy
}
reports_unhealthy_service() {
  start '.services.server.healthcheck.test = ["CMD", "false"]' && wait_for 30 reports "server: running, unhealthy"
}
# 아직 확인이 끝나지 않은 서비스를 정상으로 치지 않음
reports_starting_service() {
  start '.services.server.healthcheck |= {"test": ["CMD", "false"], "interval": "1s", "start_period": "10m"}' &&
    wait_for 30 reports "server: running, starting"
}
reports_missing_healthcheck() {
  start 'del(.services.server.healthcheck)' && wait_for 30 reports "server: running, 헬스체크 없음"
}
reports_stopped_service() {
  start && wait_for 30 all_healthy && dc kill server 2>/dev/null && wait_for 30 reports "server: exited, unhealthy"
}
reports_failed_one_shot() {
  start '.services.init.command = ["sh", "-c", "exit 3"]' && wait_for 30 reports "init: exited, 종료 코드 3"
}
reports_missing_container() {
  start && wait_for 30 all_healthy && dc rm -sf server 2>/dev/null && reports "server: 컨테이너 0개" &&
    dc down -v --timeout 0 2>/dev/null && reports "컨테이너 없음"
}

lists_only_long_running_services() {
  start && [ "$(long_running)" = server ]
}
killed_service_comes_back() {
  local before
  start && wait_for 30 all_healthy || return 1
  before=$(docker inspect -f '{{.State.StartedAt}}' "$(dc ps -q server)")
  comes_back server 30 || return 1
  [ "$(docker inspect -f '{{.RestartCount}}' "$(dc ps -q server)")" = 1 ] &&
    [ "$(docker inspect -f '{{.State.StartedAt}}' "$(dc ps -q server)")" != "$before" ]
}
# fails_to_come_back <서비스>
fails_to_come_back() {
  local got
  if got=$(comes_back "$1" 8); then echo "돌아왔다고 판정함: ${got}"; return 1; fi
  grep -Fx "$1: 강제 종료 뒤 돌아오지 않음" <<<"$got"
}
reports_service_without_restart() {
  start && wait_for 30 all_healthy && docker update --restart=no "$(dc ps -q server)" && fails_to_come_back server
}
# 두 번째 시작부터 healthy가 되지 않음
reports_service_unhealthy_after_kill() {
  start '.services.server.command[2] = "[ ! -e /state/ran ] || touch /state/broken; touch /state/ran; exec sleep 3600" |
    .services.server.healthcheck.test = ["CMD-SHELL", "test -e /state/ran && test ! -e /state/broken"]' &&
    wait_for 30 all_healthy && fails_to_come_back server
}
# 신호가 닿지 않아 계속 healthy인 서비스를 돌아온 것으로 치지 않음
reports_service_that_was_not_killed() {
  start && wait_for 30 all_healthy || return 1
  (
    # shellcheck disable=SC2317  # comes_back이 부름
    sigkill() { :; }
    fails_to_come_back server
  )
}

within_stops_the_whole_command() {
  local rc
  within 2 sh -c "echo \$\$ >'$tmp/parent'; sleep 60 & echo \$! >'$tmp/child'; wait" 2>"$tmp/err"
  rc=$?
  [ "$rc" -eq 124 ] || { echo "종료 코드 $rc"; return 1; }
  grep '^시간 초과(2초)' "$tmp/err" || { cat "$tmp/err"; return 1; }
  ! kill -0 "$(cat "$tmp/child")" 2>/dev/null || { echo "하위 프로세스가 남음"; return 1; }
}
within_keeps_exit_code() {
  within 10 sh -c 'exit 7'
  [ $? -eq 7 ] && within 10 true
}

logs_are_saved() {
  start && wait_for 30 all_healthy && save_logs "$tmp/artifacts" || return 1
  grep -q 'started' "$tmp/artifacts/logs.txt" && grep -q 'server' "$tmp/artifacts/ps.txt" && grep -q '"Status":"running"' "$tmp/artifacts/state.txt"
}

ran=0 failed=0
for t in healthy_project_passes reports_unhealthy_service reports_starting_service reports_missing_healthcheck \
  reports_stopped_service reports_failed_one_shot reports_missing_container lists_only_long_running_services \
  killed_service_comes_back reports_service_without_restart reports_service_unhealthy_after_kill \
  reports_service_that_was_not_killed within_stops_the_whole_command within_keeps_exit_code logs_are_saved; do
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
