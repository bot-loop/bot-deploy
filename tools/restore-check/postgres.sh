#!/usr/bin/env bash
# Compose의 복구 리허설. Postgres 이미지로 띄운 restore-check 컨테이너 안에서 임시 Postgres를 복구하고 지움
#   serve                    root로 시작해 비밀값을 postgres만 읽는 tmpfs에 풀고 restore-check serve로 바뀜
#   restore <이름> [시각]    원격 저장소의 백업을 빈 폴더에 복구하고 접속을 받을 때까지 기다림. 다른 리허설이 있으면 75
#   clean <이름>             복구한 Postgres를 멈추고 데이터를 지움
# 운영의 데이터 볼륨과 소켓은 이 컨테이너에 붙이지 않음
set -euo pipefail
# shellcheck source=compose/postgres/lib.sh
. /usr/local/lib/bot-postgres.sh

root=/var/lib/restore-check
dir=$root/data
sock=/run/restore-check/socket
clusters="runtime ontology temporal langfuse"

# use <이름>: lib.sh의 설정 자리를 클러스터마다 나눔
use() {
  case " $clusters " in *" $1 "*) ;; *) die "모르는 클러스터: $1" ;; esac
  PG_ROLE=$1
  run=/run/restore-check/$1
  conf=$run/pgbackrest.conf
}

serve() {
  local name
  # 컨테이너가 강제로 멈춘 뒤 남은 파일. 적힌 PID를 새 컨테이너의 다른 프로세스가 쓰면 clean이 그 프로세스를 멈춤
  rm -f "$dir/postmaster.pid"
  install -d -o postgres -g postgres -m 0700 /run/restore-check "$sock" "$root" "$root/results"
  for name in $clusters; do
    use "$name"
    write_backup_conf
    install -o postgres -g postgres -m 0400 "/run/secrets/$name-pg-app-password" "$run/password"
    install -o postgres -g postgres -m 0400 "/run/secrets/$name-pg-server-tls-ca" "$run/ca.crt"
  done
  # 지표 폴더는 백업 컨테이너와 함께 씀
  install -d -o postgres -g postgres -m 0755 /var/lib/bot-metrics
  exec setpriv --reuid=postgres --regid=postgres --init-groups /opt/restore-check/restore-check serve
}

restore() {
  local target=${2:-} repo args=()
  use "$1"
  # 이 폴더가 있으면 다른 리허설이 쓰는 중
  mkdir "$dir" 2>/dev/null || { [ -d "$dir" ] && exit 75; die "데이터 폴더를 만들지 못함"; }
  chmod 0700 "$dir"
  # 서버와 함께 사라지는 저장소 1은 원격 저장소가 없는 개인 맥에서만 씀
  repo=$(repos)
  repo=${repo##* }
  [ -z "$target" ] || args=(--type=time "--target=$target" --target-action=promote)
  echo "restore-check: $PG_ROLE 저장소 $repo에서 복구. 목표 ${target:-최신}"
  backrest --repo="$repo" --pg1-path="$dir" "${args[@]}" restore

  # 백업에 든 접속 규칙과 동기 복제 설정을 쓰지 않음.
  # 앱 DB에 superuser로 들어가면 DB 소유자가 만든 함수가 그 권한으로 실행되므로 앱 역할만 받음
  printf '%s\n' 'local postgres postgres peer' "local all $PG_ROLE peer map=restore-check" >"$dir/pg_hba.conf"
  echo "restore-check postgres $PG_ROLE" >"$dir/pg_ident.conf"
  # hot_standby를 끄면 복구가 끝난 뒤에만 접속을 받고, 운영보다 작은 max_connections로도 복구됨
  cat >>"$dir/postgresql.auto.conf" <<CONF
listen_addresses = ''
hba_file = '$dir/pg_hba.conf'
ident_file = '$dir/pg_ident.conf'
unix_socket_directories = '$sock'
archive_mode = off
restore_command = '$backrest_bin --config=$conf --stanza=$PG_ROLE --repo=$repo --pg1-path=$dir archive-get %f "%p"'
hot_standby = off
synchronous_standby_names = ''
primary_conninfo = ''
shared_preload_libraries = ''
max_connections = 20
shared_buffers = 128MB
ssl = off
CONF
  # 상한은 부른 쪽이 둠
  pg_ctl -D "$dir" -w -t 604800 -l "$root/postgres.log" start >/dev/null || died
  # hot_standby를 끄면 pg_ctl은 WAL을 다시 적용하기 시작한 때 돌아옴
  until pg_isready -q -h "$sock"; do
    pg_ctl -D "$dir" status >/dev/null || died
    sleep 1
  done
}

died() {
  tail -n 30 "$root/postgres.log" >&2
  die "복구가 끝나기 전에 Postgres가 종료됨"
}

clean() {
  use "$1"
  [ -d "$dir" ] || return 0
  if [ -s "$dir/postmaster.pid" ]; then
    pg_ctl -D "$dir" -w -t 60 -m immediate stop >/dev/null || [ ! -s "$dir/postmaster.pid" ]
  fi
  rm -rf "${dir:?}" "$root/postgres.log"
}

cmd=${1:-}
[ $# -eq 0 ] || shift
case $cmd in
  serve) serve ;;
  restore | clean)
    [ -n "${1:-}" ] || die "클러스터 이름이 없음"
    "$cmd" "$@"
    ;;
  *) die "사용법: restore-check-pg serve|restore|clean" ;;
esac
