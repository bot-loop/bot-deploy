-- ontology 저장소의 표 가운데 권한 확인에 쓰는 것
CREATE TABLE service (id text PRIMARY KEY, name text, owner text);
GRANT SELECT ON service TO ontology_api, ontology_analyst;
GRANT SELECT, INSERT (id, name), UPDATE (name) ON service TO ontology_sync_github;

CREATE TABLE proposal (id int, note text);
CREATE TABLE proposal_event (id int, note text);
CREATE TABLE approval (id int, note text);
CREATE TABLE execution (id int, note text);
CREATE TABLE outcome (id int, note text);
GRANT SELECT, INSERT ON proposal, proposal_event, approval, execution, outcome TO ontology_api;
-- 실수로 준 권한. sql/roles가 거둬야 함
GRANT UPDATE, DELETE, TRUNCATE ON proposal, proposal_event, approval, execution, outcome TO ontology_api;
GRANT SELECT, UPDATE (note) ON execution TO ontology_sync_github;
GRANT DELETE ON outcome TO PUBLIC;
