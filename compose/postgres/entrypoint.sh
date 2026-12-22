#!/bin/sh
# root로 시작해 볼륨 소유자를 맞추고 postgres로 내려감. 빈 볼륨이면 역할과 DB를 만듦
# PG_ROLE, PG_DATABASES(공백 구분), PG_INIT(allow|deny). 비밀번호는 /run/secrets/pg-app-password
set -eu

root=/var/lib/postgresql
data=$root/data/pgdata
init=$root/data/pgdata.init
wal=$root/wal/pg_wal
sock=/var/run/postgresql

die() {
  echo "postgres: $*" >&2
  exit 1
}
as_postgres() {
  setpriv --reuid=postgres --regid=postgres --init-groups "$@"
}

chown postgres:postgres "$root/data" "$root/wal" "$sock"
chmod 0700 "$root/data" "$root/wal"

if [ ! -s "$data/PG_VERSION" ]; then
  if [ -d "$init" ]; then
    rm -rf "${init:?}" "${wal:?}"
  fi
  [ ! -e "$wal" ] || die "WAL 볼륨에 기록이 있는데 데이터 볼륨이 비어 있음. 디스크 마운트를 확인"
  [ "$PG_INIT" = allow ] || die "데이터 볼륨이 비어 있음. 첫 설치면 PG_INIT=allow로 실행"
  [ -s /run/secrets/pg-app-password ] || die "비밀번호 파일이 비어 있음"

  as_postgres mkdir "$init"
  as_postgres initdb -D "$init" --waldir="$wal" --encoding=UTF8 --locale=C \
    --auth-local=peer --auth-host=scram-sha-256
  for db in $PG_DATABASES; do
    echo "host $db $PG_ROLE samenet scram-sha-256"
  done >>"$init/pg_hba.conf"

  as_postgres pg_ctl -D "$init" -w -o "-c listen_addresses=" start
  PG_APP_PASSWORD=$(cat /run/secrets/pg-app-password)
  export PG_APP_PASSWORD
  as_postgres psql -v ON_ERROR_STOP=1 -v role="$PG_ROLE" -d postgres <<'SQL'
\getenv password PG_APP_PASSWORD
CREATE ROLE :"role" LOGIN PASSWORD :'password';
SQL
  unset PG_APP_PASSWORD
  for db in $PG_DATABASES; do
    as_postgres psql -v ON_ERROR_STOP=1 -v role="$PG_ROLE" -v db="$db" -d postgres <<'SQL'
CREATE DATABASE :"db" OWNER :"role";
\connect :"db"
CREATE EXTENSION pg_stat_statements;
SQL
  done
  as_postgres pg_ctl -D "$init" -w -m fast stop
  mv "$init" "$data"
fi

exec setpriv --reuid=postgres --regid=postgres --init-groups postgres -D "$data" "$@"
