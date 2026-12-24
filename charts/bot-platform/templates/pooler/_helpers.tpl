{{- /* postInitSQL의 조각. 풀이 비밀번호를 조회하는 역할과 함수. 구문은 CNPG가 자동 통합에서 실행하는 것과 같음
  https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/connection_pooling.md#sql-instructions */ -}}
{{- define "bot-platform.pooler.auth-sql" -}}
- CREATE ROLE cnpg_pooler_pgbouncer WITH LOGIN
- GRANT CONNECT ON DATABASE postgres TO cnpg_pooler_pgbouncer
- >-
  CREATE FUNCTION public.user_search(uname text) RETURNS TABLE (usename name, passwd text)
  LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp
  AS 'SELECT usename, passwd FROM pg_catalog.pg_shadow WHERE usename=$1;'
- REVOKE ALL ON FUNCTION public.user_search(text) FROM PUBLIC
- GRANT EXECUTE ON FUNCTION public.user_search(text) TO cnpg_pooler_pgbouncer
{{- end -}}
