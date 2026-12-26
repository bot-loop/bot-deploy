#!/usr/bin/env bash
# Postgres 하나의 백업, 감시, 승격. <이름>-pg-backup 컨테이너의 pg-ops
#   run                        heartbeat·경보·백업 반복. 컨테이너의 주 프로세스
#   health                     풀리지 않은 경보가 있으면 1. 헬스체크
#   status                     역할, 복제 상태, 백업 목록
#   check                      pgbackrest check. 두 저장소에 WAL이 도착하는지 확인
#   backup <full|diff>         두 저장소에 백업하고 검증
#   sync-on | sync-off         동기 복제를 켜거나 끔(주 서버)
#   promote --isolated <주소>  대기를 주 서버로 승격. 주소는 격리를 확인한 옛 주 서버
set -euo pipefail
# shellcheck source=compose/postgres/lib.sh
. /usr/local/lib/bot-postgres.sh
state=$run/state
# node-exporter가 읽는 폴더
metrics=/var/lib/bot-metrics

if [ "$(id -u)" = 0 ]; then
  if [ "${1:-}" = run ]; then
    write_backup_conf
    install -d -o postgres -g postgres -m 0755 "$metrics"
  fi
  exec setpriv --reuid=postgres --regid=postgres --init-groups "$0" "$@"
fi

sql() { PGCONNECT_TIMEOUT=5 psql -XAtq -v ON_ERROR_STOP=1 -d postgres "$@"; }
is_standby() { [ "$(sql -c 'SELECT pg_is_in_recovery()')" = t ]; }

# problem <항목> <문구>: 문구가 비면 해소. 바뀔 때만 로그에 한 줄
problem() {
  local file=$state/problem.$1
  if [ -n "$2" ]; then
    [ -e "$file" ] || echo "경보 $PG_ROLE: $2"
    printf '%s\n' "$2" >"$state/new.$1"
    mv "$state/new.$1" "$file"
  elif [ -e "$file" ]; then
    echo "해소 $PG_ROLE: $(cat "$file")"
    rm -f "$file"
  fi
}

# lasting <항목> <초> <문구>: 문구가 그 시간 동안 이어질 때만 경보
lasting() {
  local since=$state/since.$1 now
  now=$(date +%s)
  if [ -z "$3" ]; then
    rm -f "$since"
    problem "$1" ''
    return
  fi
  [ -e "$since" ] || echo "$now" >"$since"
  if [ $((now - $(cat "$since"))) -ge "$2" ]; then problem "$1" "$3"; fi
}

# heartbeat는 조용한 시간에도 WAL을 만들고 복구 시각의 기준이 됨. 동기 대기가 없어도 멈추지 않게 로컬까지만 기다림
primary_tick() {
  sql -F' ' <<'SQL'
SET synchronous_commit = local;
UPDATE ops.heartbeat SET at = clock_timestamp();
SELECT (SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND sync_state IN ('sync', 'quorum')),
  extract(epoch FROM clock_timestamp() - greatest(last_archived_time, pg_postmaster_start_time()))::int
FROM pg_stat_archiver;
SQL
}

# postgres_exporter가 접속하는 역할. pg_monitor에만 속하고 비밀번호가 없음. 어긋난 것만 고치므로 평소에는 쓰지 않음
# 초기화한 뒤에 더한 역할이라 여기서 맞춤. 옛 데이터 폴더, 복구한 서버, 승격한 대기에도 적용되고 대기에는 복제됨
exporter_role() {
  sql <<'SQL'
SET synchronous_commit = local;
SELECT 'CREATE ROLE postgres_exporter LOGIN' WHERE to_regrole('postgres_exporter') IS NULL \gexec
SELECT 'ALTER ROLE postgres_exporter LOGIN INHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD NULL'
FROM pg_authid WHERE rolname = 'postgres_exporter' AND (NOT rolcanlogin OR NOT rolinherit OR rolsuper OR rolcreatedb
  OR rolcreaterole OR rolreplication OR rolbypassrls OR rolpassword IS NOT NULL) \gexec
SELECT format('REVOKE %s FROM postgres_exporter GRANTED BY %s CASCADE', roleid::regrole, grantor::regrole)
FROM pg_auth_members WHERE member = 'postgres_exporter'::regrole
  AND (roleid <> 'pg_monitor'::regrole OR admin_option OR set_option OR NOT inherit_option) \gexec
SELECT 'GRANT pg_monitor TO postgres_exporter WITH INHERIT TRUE, SET FALSE'
WHERE NOT EXISTS (SELECT FROM pg_auth_members WHERE member = 'postgres_exporter'::regrole) \gexec
SQL
}

# metric <이름> <값> [라벨]: postgres_exporter에 없는 값을 write_metrics의 입력으로 냄
metric() { printf 'bot_platform_pg_%s{cluster="%s-pg",instance="%s-pg"%s} %s\n' "$1" "$PG_ROLE" "$PG_ROLE" "${3:+,$3}" "$2"; }

# 읽는 쪽이 쓰다 만 파일을 보지 않게 이름만 바꿈. 규칙은 ops_timestamp가 2분을 넘으면 나머지도 버림
write_metrics() {
  local new=$metrics/$PG_ROLE-pg.new text=
  if ! { cat && metric ops_timestamp_seconds "$(date +%s)"; } >"$new" || ! mv "$new" "$metrics/$PG_ROLE-pg.prom"; then
    text='지표 파일을 쓰지 못함'
  fi
  lasting metrics 60 "$text"
}

primary_metrics() {
  local repo
  metric sync_standbys "$1"
  metric sync_required "$([ "$PG_PEER" = none ] && echo 0 || echo 1)"
  for repo in $(repos); do
    [ ! -e "$state/known.$repo" ] || metric last_backup_timestamp_seconds "$(cat "$state/known.$repo")" "repo=\"$repo\""
  done
}

tick() {
  local standby receiving row sync archive_age text repo age
  if ! standby=$(sql -c 'SELECT pg_is_in_recovery()'); then
    lasting db 60 'Postgres에 접속하지 못함'
    return
  fi
  lasting db 60 ''
  if [ "$standby" = t ]; then
    text=
    receiving=$(sql -c "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'") || receiving=0
    [ "$receiving" = 1 ] || text='주 서버에서 WAL을 받지 못함'
    metric wal_receiver_up "$receiving" | write_metrics
    lasting receive 60 "$text"
    for text in exporter sync archive backup1 backup2; do lasting "$text" 0 ''; done
    return
  fi
  lasting receive 0 ''
  row=$(primary_tick) || { lasting db 60 'heartbeat를 쓰지 못함'; return; }
  read -r sync archive_age <<<"$row"
  primary_metrics "$sync" | write_metrics
  text=
  exporter_role || text='지표 수집 역할을 맞추지 못함'
  lasting exporter 60 "$text"
  text=
  # 서버 2대에서는 쓰기가 멈추므로 1분(docs/design/postgres.md)
  if [ "$PG_PEER" != none ] && [ "$sync" = 0 ]; then text='동기 대기 없음'; fi
  lasting sync 60 "$text"
  text=
  [ "$archive_age" -le 300 ] || text="WAL 아카이브가 ${archive_age}초 전에 멈춤"
  lasting archive 0 "$text"
  for repo in $(repos); do
    text=
    age=$(($(date +%s) - $(cat "$state/last.$repo" 2>/dev/null || cat "$state/started")))
    [ "$age" -le $((26 * 3600)) ] || text="저장소 $repo의 마지막 백업이 26시간을 넘음"
    lasting "backup$repo" 0 "$text"
  done
}

watch() {
  while :; do
    tick
    date +%s >"$state/tick"
    sleep 20
  done
}

# attempt <항목> <문구> <명령>...: 실패를 경보로 남기고 실패로 끝남
attempt() {
  local name=$1 text=$2
  shift 2
  if "$@"; then
    problem "$name" ''
  else
    problem "$name" "$text"
    return 1
  fi
}

# last_backups <저장소>: 마지막 전체 백업과 마지막 백업이 끝난 시각. 없으면 0
last_backups() {
  local info
  info=$(backrest --log-level-console=off --output=json info)
  sql -F' ' -v info="$info" -v repo="$1" <<'SQL'
SELECT coalesce(max((b->'timestamp'->>'stop')::bigint) FILTER (WHERE b->>'type' = 'full'), 0),
  coalesce(max((b->'timestamp'->>'stop')::bigint), 0)
FROM json_array_elements(:'info'::json) s, json_array_elements(s->'backup') b
WHERE b->'database'->>'repo-key' = :'repo' AND NOT coalesce((b->>'error')::boolean, false);
SQL
}

# known <저장소> <시각>: 저장소에서 확인한 마지막 백업. 밀린 백업을 받는 동안에도 지표에 나옴
known() {
  echo "$2" >"$state/new.known.$1"
  mv "$state/new.known.$1" "$state/known.$1"
}

backup() {
  backrest --repo="$1" --type="$2" backup && backrest --repo="$1" verify
}

# maintain_repo <저장소>: 매일 PG_BACKUP_HOUR시(UTC)에 차등, 주 1회 전체. 놓친 백업은 바로 받음
maintain_repo() {
  local repo=$1 now slot row full last type=diff
  now=$(date +%s)
  slot=$((now / 86400 * 86400 + PG_BACKUP_HOUR * 3600))
  [ "$slot" -le "$now" ] || slot=$((slot - 86400))
  if [ ! -e "$state/last.$repo" ] || [ "$(cat "$state/last.$repo")" -lt "$slot" ]; then
    row=$(last_backups "$repo") || return 1
    read -r full last <<<"$row"
    known "$repo" "$last"
    if [ "$last" -lt "$slot" ]; then
      [ "$full" -ge $((slot - 6 * 86400)) ] || type=full
      backup "$repo" "$type" || return 1
      last=$(date +%s)
    fi
    echo "$last" >"$state/last.$repo"
    known "$repo" "$last"
  fi
}

maintain() {
  local repo now
  now=$(date +%s)
  if [ ! -e "$state/stanza" ]; then
    if attempt stanza '백업 저장소를 준비하지 못함(stanza-create)' backrest stanza-create; then touch "$state/stanza"; fi
  fi
  if [ ! -e "$state/checked" ] || [ $((now - $(cat "$state/checked"))) -ge 86400 ]; then
    if attempt check 'pgbackrest check 실패' backrest check; then echo "$now" >"$state/checked"; fi
  fi
  for repo in $(repos); do
    attempt "run$repo" "저장소 $repo의 백업이나 검증 실패" maintain_repo "$repo" || continue
  done
}

maintain_loop() {
  local standby
  while :; do
    if standby=$(sql -c 'SELECT pg_is_in_recovery()') && [ "$standby" = f ]; then maintain; fi
    sleep 60
  done
}

run() {
  rm -rf "${state:?}"
  mkdir -p "$state"
  date +%s >"$state/started"
  [ "$(repos)" != 1 ] || echo "주의 $PG_ROLE: 원격 저장소가 없음. 이 서버를 잃으면 백업도 잃음"
  watch &
  maintain_loop &
  # 둘 가운데 하나라도 끝나면 컨테이너를 다시 시작함
  wait -n
  die "감시나 백업 반복이 끝남"
}

health() {
  local bad=0 file
  if [ ! -e "$state/tick" ] || [ $(($(date +%s) - $(cat "$state/tick"))) -gt 180 ]; then
    echo '감시가 멈춤'
    bad=1
  fi
  for file in "$state"/problem.*; do
    [ -e "$file" ] || continue
    cat "$file"
    bad=1
  done
  return "$bad"
}

status() {
  sql -x -c "SELECT pg_is_in_recovery() AS standby, current_setting('synchronous_standby_names') AS sync_names,
    (SELECT at FROM ops.heartbeat) AS heartbeat"
  sql -x -c 'SELECT application_name, state, sync_state, replay_lag FROM pg_stat_replication'
  sql -x -c 'SELECT status, latest_end_lsn, latest_end_time FROM pg_stat_wal_receiver'
  backrest --log-level-console=off info
}

sync_on() {
  ! is_standby || die "대기에서는 켤 수 없음"
  [ "$(sql -c "SELECT count(*) FROM pg_stat_replication WHERE application_name = 'standby' AND state = 'streaming'")" != 0 ] ||
    die "스트리밍 중인 대기가 없음. 지금 켜면 모든 쓰기가 멈춤"
  sql -c "ALTER SYSTEM SET synchronous_standby_names = 'ANY 1 (standby)'"
  sql -c 'SELECT pg_reload_conf()' >/dev/null
  local n
  for n in $(seq 30); do
    if [ "$(sql -c "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'quorum'")" != 0 ]; then
      echo "동기 복제 켜짐: $PG_ROLE"
      return
    fi
    sleep 1
  done
  die "설정은 바꿨지만 ${n}초 안에 동기 대기가 생기지 않음"
}

sync_off() {
  ! is_standby || die "대기에서는 끌 수 없음"
  sql -c 'ALTER SYSTEM RESET synchronous_standby_names'
  sql -c 'SELECT pg_reload_conf()' >/dev/null
  echo "동기 복제 꺼짐: $PG_ROLE. 다시 켤 때까지 서버 장애의 RPO는 0이 아님"
}

promote() {
  local host=$PG_ROLE-pg-r port rc=0
  [ "$PG_PEER" != none ] || die "상대 서버가 없는 구성"
  [ "${1:-} ${2:-}" = "--isolated $PG_PEER" ] ||
    die "승격 중단: 옛 주 서버의 격리를 확인한 뒤 --isolated <옛 주 서버 주소>를 줌"
  is_standby || die "이미 주 서버임"
  [ "$(sql -c "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'")" = 0 ] ||
    die "승격 중단: 옛 주 서버가 WAL을 보내고 있음"
  port=$(peer_port)
  # 중계기가 죽어 있으면 살아 있는 주 서버도 응답하지 않는 것으로 보임
  timeout 5 bash -c ": </dev/tcp/$host/$port" 2>/dev/null ||
    die "승격 중단: postgres-peer에 접속하지 못해 옛 주 서버의 상태를 볼 수 없음"
  pg_isready -q -t 5 -h "$host" -p "$port" || rc=$?
  [ "$rc" = 2 ] || die "승격 중단: 옛 주 서버가 응답함"

  # 옛 주 서버에서 복사한 동기 설정이 남으면 승격한 뒤 모든 쓰기가 멈춤
  sql -c 'ALTER SYSTEM RESET synchronous_standby_names'
  sql -c 'SELECT pg_reload_conf()' >/dev/null
  echo "마지막으로 받은 WAL $(sql -c 'SELECT pg_last_wal_receive_lsn()'), 마지막 커밋 $(sql -c 'SELECT pg_last_xact_replay_timestamp()')"
  [ "$(sql -c 'SELECT pg_promote(true, 300)')" = t ] || die "300초 안에 승격하지 못함"
  timeout 30 psql -XAtq -v ON_ERROR_STOP=1 -d postgres -c 'UPDATE ops.heartbeat SET at = clock_timestamp()' ||
    die "승격했지만 쓰기가 되지 않음"
  echo "승격 완료: $PG_ROLE"
}

cmd=${1:-}
[ $# -eq 0 ] || shift
case $cmd in
  run | health | status) "$cmd" ;;
  check) backrest check ;;
  backup)
    case ${1:-} in full | diff) ;; *) die "사용법: pg-ops backup <full|diff>" ;; esac
    for repo in $(repos); do backup "$repo" "$1"; done
    ;;
  sync-on) sync_on ;;
  sync-off) sync_off ;;
  promote) promote "$@" ;;
  *) die "사용법: pg-ops run|health|status|check|backup|sync-on|sync-off|promote" ;;
esac
