# shellcheck shell=bash
# 앱 역할이 DB 소유자의 권한만으로 심는 public.format. superuser가 부르면 횟수를 세고 앱 역할을 superuser로 올림
# 부르는 파일이 superuser_sql <SQL>(앱 DB에서 search_path를 정하지 않고 실행)과 is <기대값> <실제 값>을 둠

# plant_format <앱 역할이자 DB> <인자 형식>...: 형식이 정확히 맞는 호출은 pg_catalog.format보다 이 함수가 먼저 불림
plant_format() {
  local db=$1 args
  shift
  # 시퀀스는 되돌린 트랜잭션에서도 남음
  superuser_sql "SET ROLE $db; CREATE SEQUENCE public.superuser_calls;
    ALTER DATABASE $db SET search_path = public, pg_catalog" || return 1
  for args in "$@"; do
    superuser_sql "SET ROLE $db;
      CREATE FUNCTION public.format($args) RETURNS text LANGUAGE plpgsql AS \$f\$
      BEGIN
        IF (SELECT rolsuper FROM pg_catalog.pg_roles WHERE rolname = current_user) THEN
          PERFORM pg_catalog.nextval('public.superuser_calls');
          ALTER ROLE $db SUPERUSER;
        END IF;
        RETURN 'SELECT 1';
      END \$f\$" || return 1
  done
  # search_path를 정하지 않은 superuser 세션은 이 함수를 부름. 이 확인이 없으면 심지 못했을 때도 통과함
  superuser_sql "SELECT format('%I', 'x'::name)" >/dev/null &&
    is 'true 1' "$(planted_format_state "$db")" &&
    superuser_sql "ALTER ROLE $db NOSUPERUSER; ALTER SEQUENCE public.superuser_calls RESTART" &&
    planted_format_is_not_called "$db"
}
# 「앱 역할이 superuser인지, superuser가 부른 횟수」
planted_format_state() {
  superuser_sql "SELECT rolsuper || ' ' || (SELECT coalesce(last_value, 0) FROM pg_sequences WHERE sequencename = 'superuser_calls')
    FROM pg_roles WHERE rolname = '$1'"
}
planted_format_is_not_called() { is 'false 0' "$(planted_format_state "$1")"; }
