-- 로그인하지 않는 역할 하나를 만들고 login이 SET ROLE로만 쓰게 함. 부르는 쪽이 role과 login을 정함
SELECT format('CREATE ROLE %I', :'role') WHERE to_regrole(:'role') IS NULL \gexec
ALTER ROLE :"role" NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT :"role" TO :"login" WITH INHERIT FALSE, SET TRUE;
