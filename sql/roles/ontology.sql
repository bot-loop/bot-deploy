-- ontology DB의 접속과 스키마 권한. DB 소유자가 실행함(docs/design/roles.md)
-- 표와 열의 GRANT는 ontology 저장소의 마이그레이션이 가짐
REVOKE ALL ON DATABASE ontology FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE ontology TO ontology_analyst, ontology_api, ontology_derive, ontology_sync;
GRANT USAGE ON SCHEMA public TO ontology_analyst, ontology_api, ontology_derive, ontology_sync,
    ontology_sync_alert, ontology_sync_botdef, ontology_sync_botrun, ontology_sync_catalog, ontology_sync_deploy,
    ontology_sync_doc, ontology_sync_doc_extract, ontology_sync_github, ontology_sync_idp, ontology_sync_incident,
    ontology_sync_issue, ontology_sync_ops_board, ontology_sync_slack;

-- 액션 기록은 추가만 함. 마이그레이션이 권한을 줬어도 거둠. 표에서 거두면 열 권한도 함께 사라짐
-- 상태를 옮기고 연쇄를 잇는 트리거와 erase_action()은 표 소유자의 권한으로 돌아 영향을 받지 않음
-- action_audit에 준 권한은 pgAudit이 그 표의 쓰기를 기록하는 기준. 로그인하는 역할은 이 권한을 쓰지 못함
DO $$
DECLARE
    service_roles text := (SELECT string_agg(quote_ident(rolname), ', ') FROM pg_roles WHERE rolname LIKE 'ontology\_%');
    journal regclass;
BEGIN
    FOR journal IN
        SELECT oid::regclass FROM pg_class
         WHERE relnamespace = 'public'::regnamespace
           AND relname IN ('obj_proposal', 'obj_approval', 'obj_execution', 'obj_outcome', 'proposal_event',
                           'action_ref', 'action_log', 'action_log_head')
    LOOP
        EXECUTE format('REVOKE UPDATE, DELETE, TRUNCATE ON %s FROM PUBLIC, %s', journal, service_roles);
        EXECUTE format('GRANT INSERT, UPDATE, DELETE ON %s TO action_audit', journal);
    END LOOP;
END $$;
