-- ontology-pg의 로그인 역할과 출처별 쓰기 역할. 실행 방법은 runtime.sql과 같음
\set ON_ERROR_STOP on
\ir session.sql
-- DB 소유자. 마이그레이션만 씀
\set role ontology
\ir login.sql
\set role ontology_analyst
\ir login.sql
\set role ontology_api
\ir login.sql
\set role ontology_derive
\ir login.sql
\set role ontology_sync
\ir login.sql

-- pgAudit의 객체 감사 기준(pgaudit.role). 권한만 받고 아무도 이 역할이 되지 못함
SELECT 'CREATE ROLE action_audit' WHERE to_regrole('action_audit') IS NULL \gexec
ALTER ROLE action_audit NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;

-- 수집기는 출처마다 SET LOCAL ROLE로 하나를 골라 씀. 출처 목록은 ontology 저장소의 docs/design/domain-ontology.md
\set login ontology_sync
\set role ontology_sync_alert
\ir member.sql
\set role ontology_sync_botdef
\ir member.sql
\set role ontology_sync_botrun
\ir member.sql
\set role ontology_sync_catalog
\ir member.sql
\set role ontology_sync_deploy
\ir member.sql
\set role ontology_sync_doc
\ir member.sql
\set role ontology_sync_doc_extract
\ir member.sql
\set role ontology_sync_github
\ir member.sql
\set role ontology_sync_idp
\ir member.sql
\set role ontology_sync_incident
\ir member.sql
\set role ontology_sync_issue
\ir member.sql
\set role ontology_sync_ops_board
\ir member.sql
\set role ontology_sync_slack
\ir member.sql
