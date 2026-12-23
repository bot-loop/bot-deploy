-- 로그인 역할 하나를 만들고 비밀번호를 맞춤. 부르는 쪽이 role을 정하고 비밀번호는 환경 변수 PASSWORD_<역할>로 줌
\set variable PASSWORD_ :role
-- 환경 변수가 없으면 앞 역할의 값이 남으므로 먼저 지움. 그러면 아래 ALTER가 문법 오류로 멈춤
\unset password
\getenv password :variable
SELECT format('CREATE ROLE %I', :'role') WHERE to_regrole(:'role') IS NULL \gexec
ALTER ROLE :"role" LOGIN INHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'password';
