#!/usr/bin/env bash
# 비상 접속 역할을 시간을 정해 발급하고, 시간이 지나거나 중단하면 회수함(docs/design/roles.md)
# 발급한 역할은 DB 소유자의 권한을 갖고 모든 문장이 서버 로그에 남음
# 사용법:
#   emergency.sh issue --database <DB> --minutes <1~240> --by <요청자> --approved-by <승인자> --out <파일> -- <psql 명령>
#   emergency.sh revoke --database <DB> <역할> -- <psql 명령>
# psql 명령은 superuser로 접속하는 것. 예: kubectl exec -i runtime-pg-1 -c postgres -- psql
set -euo pipefail

max_minutes=240

usage() { sed -n '4,7s/^# \{0,1\}//p' "$0" >&2; exit 2; }
reject() { echo "$*" >&2; exit 2; }

[ $# -gt 0 ] || usage
action=$1
shift
case $action in issue | revoke) ;; *) usage ;; esac

database='' minutes='' by='' approver='' out='' role=''
while [ $# -gt 0 ] && [ "$1" != -- ]; do
  case $1 in
    --database | --minutes | --by | --approved-by | --out)
      [ $# -ge 2 ] || usage
      case $1 in
        --database) database=$2 ;;
        --minutes) minutes=$2 ;;
        --by) by=$2 ;;
        --approved-by) approver=$2 ;;
        --out) out=$2 ;;
      esac
      shift 2
      ;;
    -*) usage ;;
    *) role=$1; shift ;;
  esac
done
[ $# -ge 2 ] || usage
shift
psql=("$@")

# 아래 값은 SQL에 그대로 들어가므로 글자를 제한함
[[ $database =~ ^[a-z][a-z0-9_]*$ ]] || reject "--database 형식이 다름: $database"

# superuser_sql: 표준 입력의 SQL을 대상 DB에서 실행. 비밀번호가 로그에 남지 않고 동기 대기가 없어도 멈추지 않게 함
# 앱 역할이 public에 만든 함수를 부르지 않게 search_path를 가장 먼저 정함. 이 앞에 함수를 부르는 문장을 두지 않음
superuser_sql() {
  { printf '%s\n' 'SET search_path = pg_catalog;' "SET log_statement = 'none';" "SET log_min_error_statement = 'panic';" \
      'SET log_min_duration_statement = -1;' "SET synchronous_commit = 'local';"
    cat; } | "${psql[@]}" -XAtq -v ON_ERROR_STOP=1 -d "$database" -f -
}

# revoke [먼저 실행할 SQL]
revoke() {
  superuser_sql <<SQL
${1:-}
ALTER ROLE $role NOLOGIN;
SELECT count(pg_terminate_backend(pid, 5000)) FROM pg_stat_activity WHERE usename = '$role' \g /dev/null
SELECT format('REASSIGN OWNED BY $role TO %I', pg_get_userbyid(datdba)) FROM pg_database WHERE datname = current_database() \gexec
DROP OWNED BY $role;
DROP ROLE $role;
DO \$\$ BEGIN RAISE LOG '비상 접속 회수: $role'; END \$\$;
SQL
}

if [ "$action" = revoke ]; then
  [[ $role =~ ^emergency_[a-z0-9]+$ ]] || reject "비상 접속 역할이 아님: $role"
  revoke
  echo "회수함: $role" >&2
  exit 0
fi

[ -z "$role" ] || usage
if ! [[ $minutes =~ ^[1-9][0-9]{0,2}$ ]] || [ "$minutes" -gt "$max_minutes" ]; then
  reject "--minutes는 1에서 $max_minutes까지: $minutes"
fi
name='^[A-Za-z0-9][A-Za-z0-9._-]*$'
[[ $by =~ $name ]] || reject "--by 형식이 다름: $by"
[[ $approver =~ $name ]] || reject "--approved-by 형식이 다름: $approver"
if [ "$(tr '[:upper:]' '[:lower:]' <<<"$by")" = "$(tr '[:upper:]' '[:lower:]' <<<"$approver")" ]; then
  reject "요청자와 승인자가 같음: $by"
fi
[ -n "$out" ] || usage
[ ! -e "$out" ] || reject "이미 있는 파일: $out"

role=emergency_$(openssl rand -hex 4)
password=$(openssl rand -hex 24)

finish() {
  local rc=$?
  trap - EXIT
  trap '' HUP INT TERM
  if [ -n "${timer:-}" ]; then kill "$timer" 2>/dev/null || true; fi
  rm -f "$out"
  # 발급이 커밋됐는지 모르고 끝날 수도 있어 역할이 있을 때만 거둠
  if revoke "SELECT to_regrole('$role') IS NULL AS missing \gset
\if :missing
\quit
\endif"; then
    echo "회수함: $role" >&2
  else
    echo "회수하지 못함: $role. emergency.sh revoke로 다시 회수" >&2
    rc=1
  fi
  exit "$rc"
}

(umask 077 && set -C && printf '%s\n' "$password" >"$out")
# 발급하는 도중에 중단해도 회수하도록 먼저 걺
trap finish EXIT
trap 'exit 130' HUP INT TERM
# 한 트랜잭션이라 실패하면 역할이 남지 않음
expires=$(superuser_sql <<SQL
BEGIN;
CREATE ROLE $role LOGIN INHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '$password';
-- superuser만 바꿀 수 있는 설정이라 발급받은 사람이 끄지 못함
ALTER ROLE $role SET log_statement = 'all';
ALTER ROLE $role SET log_min_error_statement = 'error';
SELECT format('ALTER ROLE $role VALID UNTIL %L', now() + interval '$minutes minutes') \gexec
-- SET을 빼지 않으면 SET ROLE로 소유자가 되어 소유자의 비밀번호를 바꿀 수 있고, 회수한 뒤에도 그 비밀번호로 접속함
SELECT format('GRANT %I TO $role WITH SET FALSE', pg_get_userbyid(datdba)) FROM pg_database WHERE datname = current_database() \gexec
DO \$\$ BEGIN RAISE LOG '비상 접속 발급: $role, 요청 $by, 승인 $approver, $minutes분'; END \$\$;
COMMIT;
SELECT rolvaliduntil FROM pg_roles WHERE rolname = '$role';
SQL
) || { echo "발급하지 못함" >&2; exit 1; }

echo "발급함: $role, DB $database, 만료 $expires. 비밀번호는 $out" >&2
echo "이 명령이 끝나면 접속도 끊김. 일을 마치면 Ctrl-C" >&2
# 신호를 바로 처리하려고 wait로 기다림
sleep $((minutes * 60)) &
timer=$!
wait "$timer"
