-- runtime-pg의 로그인 역할. superuser의 psql로 실행하고 여러 번 실행해도 결과가 같음(docs/design/roles.md)
-- 쿠버네티스에서는 templates/postgres/roles.yaml이 같은 역할을 만듦
\set ON_ERROR_STOP on
\ir session.sql
-- DB 소유자. 마이그레이션만 씀
\set role runtime
\ir login.sql
\set role bot_approval
\ir login.sql
\set role bot_runtime
\ir login.sql
