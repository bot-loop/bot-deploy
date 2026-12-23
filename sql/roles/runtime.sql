-- runtime DB의 접속과 스키마 권한. DB 소유자가 실행함(docs/design/roles.md)
REVOKE ALL ON DATABASE runtime FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE runtime TO bot_approval, bot_runtime;
GRANT USAGE ON SCHEMA public TO bot_approval, bot_runtime;
