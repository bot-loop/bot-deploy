#!/bin/sh
# root로 시작해 볼륨 소유자를 맞추고 postgres로 내려감. 빈 볼륨이면 PG_INIT에 따라 데이터를 만듦
#   allow: 새 DB, standby: 상대 서버에서 복제, restore: 백업에서 복구, deny: 거부
# PG_RESTORE_TARGET(선택): 시점 복구의 목표 시각. 마지막 heartbeat가 목표보다 늦거나
#   PG_RESTORE_MAX_GAP초(기본 120)보다 앞서면 데이터를 버리고 실패함
set -eu
# shellcheck source=compose/postgres/lib.sh
. /usr/local/lib/bot-postgres.sh

root=/var/lib/postgresql
init=$root/data/pgdata.init
# 시점 복구한 인스턴스는 운영 백업 저장소에 WAL을 보내지 않음
no_archive=$root/data/no-archive
wal=$root/wal/pg_wal
sock=/var/run/postgresql

write_hba() {
  # Temporal은 TLS로만 접속함(compose/data.yaml). 나머지 앱 접속은 #24
  case $PG_ROLE in
    temporal) connection=hostssl ;;
    *) connection=host ;;
  esac
  {
    echo 'local all postgres peer'
    for db in $PG_DATABASES; do
      echo "$connection $db $PG_ROLE samenet scram-sha-256"
    done
    [ "$PG_PEER" = none ] || echo 'hostssl replication standby samenet scram-sha-256'
  } >"$1/pg_hba.conf"
  chown postgres:postgres "$1/pg_hba.conf"
}

# serve <데이터 폴더> <postgres 인자>...: 이 셸을 postgres로 바꿈. 뒤에 온 인자가 우선함
serve() {
  dir=$1
  shift
  push="$backrest_bin --config=$conf --stanza=$PG_ROLE --pg1-path=$dir"
  if [ "$PG_PEER" != none ]; then
    set -- -c "primary_conninfo=$peer" -c wal_keep_size=1GB "$@"
  fi
  if [ "$PG_ROLE" = ontology ]; then
    set -- -c pgaudit.role=action_audit "$@"
  fi
  exec setpriv --reuid=postgres --regid=postgres --init-groups postgres -D "$dir" \
    -c ssl=on -c "ssl_cert_file=$run/tls.crt" -c "ssl_key_file=$run/tls.key" \
    -c archive_mode=on -c archive_timeout=60 \
    -c "archive_command=$push archive-push \"%p\"" \
    -c "restore_command=$push archive-get %f \"%p\"" \
    -c 'pgaudit.log=ddl, role' -c 'log_line_prefix=%m [%p] %q%u@%d %r ' \
    "$@"
}

init_new() {
  password=$(secret pg-app-password)
  standby_password=$(secret postgres-replication-password)
  as_postgres mkdir "$init"
  as_postgres initdb -D "$init" --waldir="$wal" --encoding=UTF8 --locale=C \
    --auth-local=peer --auth-host=scram-sha-256
  as_postgres pg_ctl -D "$init" -w -o '-c listen_addresses= -c shared_preload_libraries=pg_stat_statements,pgaudit' start
  export PG_APP_PASSWORD="$password" PG_STANDBY_PASSWORD="$standby_password"
  as_postgres psql -v ON_ERROR_STOP=1 -v role="$PG_ROLE" -d postgres <<'SQL'
\getenv password PG_APP_PASSWORD
\getenv standby PG_STANDBY_PASSWORD
CREATE ROLE :"role" LOGIN PASSWORD :'password';
CREATE ROLE standby LOGIN REPLICATION PASSWORD :'standby';
CREATE SCHEMA ops;
CREATE TABLE ops.heartbeat (one boolean PRIMARY KEY DEFAULT true CHECK (one), at timestamptz NOT NULL);
INSERT INTO ops.heartbeat (at) VALUES (clock_timestamp());
SQL
  unset PG_APP_PASSWORD PG_STANDBY_PASSWORD
  # 이 역할에 GRANT한 표의 쓰기만 객체 감사 대상이 됨(docs/design/postgres.md 「보안」)
  if [ "$PG_ROLE" = ontology ]; then
    as_postgres psql -v ON_ERROR_STOP=1 -d postgres -c 'CREATE ROLE action_audit NOLOGIN'
  fi
  for db in $PG_DATABASES; do
    as_postgres psql -v ON_ERROR_STOP=1 -v role="$PG_ROLE" -v db="$db" -d postgres <<'SQL'
CREATE DATABASE :"db" OWNER :"role";
\connect :"db"
CREATE EXTENSION pg_stat_statements;
CREATE EXTENSION pgaudit;
SQL
  done
  as_postgres pg_ctl -D "$init" -w -m fast stop
}

init_standby() {
  [ "$PG_PEER" != none ] || die "상대 서버가 없음. compose/postgres/pair.yaml을 함께 줌"
  as_postgres pg_basebackup -d "$peer" -D "$init" --waldir="$wal" -X stream -c fast --no-password
  as_postgres touch "$init/standby.signal"
}

init_restore() {
  target=${PG_RESTORE_TARGET:-}
  gap=${PG_RESTORE_MAX_GAP:-120}
  as_postgres mkdir "$init"
  if [ -n "$target" ]; then
    # 시간대가 없으면 서버 설정에 따라 다른 시각이 됨
    echo "$target" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?[+-][0-9]{2}(:[0-9]{2})?$' ||
      die "PG_RESTORE_TARGET 형식: 2026-01-31 09:00:00+09"
    touch "$no_archive"
    as_postgres "$backrest_bin" --config="$conf" --stanza="$PG_ROLE" --pg1-path="$init" \
      --link-map=pg_wal="$wal" --type=time --target="$target" --target-action=promote restore
    set -- "$@" -c archive_mode=off
  else
    as_postgres "$backrest_bin" --config="$conf" --stanza="$PG_ROLE" --pg1-path="$init" \
      --link-map=pg_wal="$wal" restore
  fi
  # 복구한 서버에는 대기가 없음. 동기 설정이 남으면 모든 쓰기가 멈춤
  echo "synchronous_standby_names = ''" >>"$init/postgresql.auto.conf"
  write_hba "$init"

  (serve "$init" "$@" -c listen_addresses=) &
  pid=$!
  until [ "$(as_postgres psql -XAtq -d postgres -c 'SELECT pg_is_in_recovery()' 2>/dev/null)" = f ]; do
    # CAP_KILL이 없어 kill -0은 다른 사용자의 프로세스에 쓸 수 없음
    [ -d "/proc/$pid" ] || die "복구가 끝나기 전에 Postgres가 종료됨. 위 로그를 확인"
    sleep 1
  done
  found=$(as_postgres psql -XAtq -v ON_ERROR_STOP=1 -v target="${target:-now}" -v gap="$gap" -d postgres <<'SQL'
SELECT CASE WHEN at > :'target'::timestamptz THEN 'late'
            WHEN :'target'::timestamptz - at > make_interval(secs => :'gap'::int) THEN 'early'
            ELSE 'ok' END || ' ' || at
FROM ops.heartbeat;
SQL
  ) || found='error'
  if [ -n "$target" ] && [ "${found%% *}" != ok ]; then
    as_postgres pg_ctl -D "$init" -w -m immediate stop
    die "복구한 시각이 목표와 다름. 목표 ${target}, 마지막 heartbeat ${found#* }"
  fi
  echo "postgres: 복구 완료. 목표 ${target:-최신}, 마지막 heartbeat ${found#* }"
  as_postgres pg_ctl -D "$init" -w -m fast stop
}

chown postgres:postgres "$root/data" "$root/wal" "$sock" /var/lib/pgbackrest
chmod 0700 "$root/data" "$root/wal" /var/lib/pgbackrest
rm -f "$sock"/.s.PGSQL.*
write_backup_conf
install -o postgres -g postgres -m 0600 /run/secrets/pg-tls-crt "$run/tls.crt"
install -o postgres -g postgres -m 0600 /run/secrets/pg-tls-key "$run/tls.key"
install -o postgres -g postgres -m 0600 /run/secrets/pg-tls-ca "$run/ca.crt"
if [ "$PG_PEER" != none ]; then
  peer="host=$PG_ROLE-pg-r port=$(peer_port) user=standby passfile=$run/pgpass sslmode=verify-full"
  peer="$peer sslrootcert=$run/ca.crt application_name=standby connect_timeout=10"
  password=$(secret postgres-replication-password | sed 's/[\\:]/\\&/g')
  (umask 077 && printf '*:*:*:standby:%s\n' "$password" >"$run/pgpass")
  chown postgres:postgres "$run/pgpass"
fi

if [ ! -s "$data/PG_VERSION" ]; then
  if [ -d "$init" ]; then
    rm -rf "${init:?}" "${wal:?}"
  fi
  [ ! -e "$wal" ] || die "WAL 볼륨에 기록이 있는데 데이터 볼륨이 비어 있음. 디스크 마운트를 확인"
  rm -f "$no_archive"
  case $PG_INIT in
    allow) init_new ;;
    standby) init_standby ;;
    restore) init_restore "$@" ;;
    *) die "데이터 볼륨이 비어 있음. 첫 설치면 PG_INIT=allow로 실행" ;;
  esac
  mv "$init" "$data"
fi

write_hba "$data"
[ ! -e "$no_archive" ] || set -- "$@" -c archive_mode=off
serve "$data" "$@"
