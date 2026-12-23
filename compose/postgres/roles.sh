#!/bin/sh
# 로그인 역할을 만들고 비밀번호를 비밀값 파일(role-<역할>)과 맞춤. 배포할 때마다 한 번 돎. 역할 목록은 sql/roles/create/
set -eu
# shellcheck source=compose/postgres/lib.sh
. /usr/local/lib/bot-postgres.sh

# 대기 서버의 역할은 주 서버에서 복제됨
standby=$(as_postgres psql -XAtq -v ON_ERROR_STOP=1 -d postgres -c 'SELECT pg_is_in_recovery()')
if [ "$standby" = t ]; then
  echo "대기 서버라 역할을 만들지 않음"
  exit 0
fi
for file in /run/secrets/role-*; do
  password=$(secret "${file##*/}")
  export "PASSWORD_${file##*/role-}=$password"
done
as_postgres psql -Xq -d postgres -f "/etc/bot-postgres/roles/$PG_ROLE.sql"
echo "$PG_ROLE-pg의 역할을 맞춤"
