-- ontology DB에 봇 실행 20,000건과 제안 20,000건어치의 합성 행을 넣음. 부르는 쪽: sample/measure.sh
-- 이력과 액션 기록의 연쇄는 마이그레이션의 트리거가 만듦. ID마다 권고 잠금을 쥐는 표가 있어 1,000건씩 커밋하고,
-- 갱신으로 죽은 행이 쌓이지 않게 그때마다 VACUUM함(autovacuum이 도는 상태)
\set ON_ERROR_STOP on
SELECT setseed(0.5);

CREATE PROCEDURE load_runs(first integer) LANGUAGE plpgsql AS $$
BEGIN
    -- 봇의 실행 하나와 모델 단계 둘
    INSERT INTO bot_run_span
    SELECT md5(n::text), left(md5(n || '-' || k), 16), CASE k WHEN 1 THEN '' ELSE left(md5(n || '-1'), 16) END, now(), now(),
           CASE k WHEN 1 THEN 'bot-' || n % 300 ELSE '' END, 'example-model-20261201', 'webhook', 'pr-' || gen_random_uuid(),
           'succeeded', 'internal', 'v1.2.3', 0.0123, 12345, 3, 1
      FROM generate_series(first, first + 999) n, generate_series(1, 3) k;
    INSERT INTO obj_bot_run (id, source_system, source_version, observed_at, markings, bot, execution_status, latency_ms,
                             model, prompt_version, task_key, trace_id, trigger)
    SELECT 'bot_run:' || md5(n::text), 'bot-record', now()::text, now(), '{internal}', 'bot:bot-' || n % 300, 'running', 0,
           'example-model-20261201', 'v1.2.3', 'pr-' || gen_random_uuid(), md5(n::text), 'webhook'
      FROM generate_series(first, first + 999) n;
    INSERT INTO link_run_of (from_id, to_id, source_version, observed_at)
    SELECT 'bot_run:' || md5(n::text), 'bot:bot-' || n % 300, now()::text, now() FROM generate_series(first, first + 999) n;
    COMMIT;
    -- 다음 span을 받으면 실행마다 한 번 고침
    UPDATE obj_bot_run SET execution_status = 'succeeded', latency_ms = 12345, cost_usd = 0.0123, verified = 3, unverified = 1
     WHERE id IN (SELECT 'bot_run:' || md5(n::text) FROM generate_series(first, first + 999) n);
    COMMIT;

    -- 제안 하나가 승인, 실행, 결과까지 감. 상태는 pending, approved, executed
    INSERT INTO obj_proposal (id, source_system, source_version, observed_at, markings, action_type, action_type_version, bound_sha,
                              evidence_refs, expires_at, params, reason, requested_by)
    SELECT 'proposal:' || md5('p' || n), 'ontology', '1', now(), '{internal}', 'comment_pr', '1', md5('x' || n) || left(md5('y' || n), 8),
           ARRAY['bot_run:' || md5(n::text)], now() + interval '1 day',
           jsonb_build_object('target', 'pull_request:example/repo#' || n, 'body', (SELECT string_agg(md5(n || '-' || k), ' ') FROM generate_series(1, 30) k)),
           repeat(md5('r' || n), 4), 'bot:bot-' || n % 300
      FROM generate_series(first, first + 999) n;
    INSERT INTO proposal_event (id, proposal, status, actor, occurred_at)
    SELECT 'proposal_event:' || gen_random_uuid(), 'proposal:' || md5('p' || n), 'pending', 'bot:bot-' || n % 300, now()
      FROM generate_series(first, first + 999) n;
    INSERT INTO link_proposed_in (from_id, to_id, source_version, observed_at)
    SELECT 'proposal:' || md5('p' || n), 'bot_run:' || md5(n::text), '1', now() FROM generate_series(first, first + 999) n;
    INSERT INTO link_proposal_targets (from_id, to_id, source_version, observed_at)
    SELECT 'proposal:' || md5('p' || n), 'pull_request:example/repo#' || n, '1', now() FROM generate_series(first, first + 999) n;
    COMMIT;
    INSERT INTO obj_approval (id, source_system, source_version, observed_at, markings, approver, decided_at, decision, proposal, role_at_decision)
    SELECT 'approval:' || gen_random_uuid(), 'ontology', '1', now(), '{internal}', 'person:' || md5('m' || n % 200), now(), 'approve',
           'proposal:' || md5('p' || n), 'maintainer'
      FROM generate_series(first, first + 999) n;
    INSERT INTO link_approval_of (from_id, to_id, source_version, observed_at)
    SELECT id, proposal, '1', now() FROM obj_approval WHERE proposal IN (SELECT 'proposal:' || md5('p' || n) FROM generate_series(first, first + 999) n);
    INSERT INTO proposal_event (id, proposal, status, actor, occurred_at)
    SELECT 'proposal_event:' || gen_random_uuid(), 'proposal:' || md5('p' || n), 'approved', 'person:' || md5('m' || n % 200), now()
      FROM generate_series(first, first + 999) n;
    COMMIT;
    INSERT INTO obj_execution (id, source_system, source_version, observed_at, markings, envelope_nonce, executor_version, external_ref,
                               proposal, readback_ok, result, started_at)
    SELECT 'execution:' || gen_random_uuid(), 'ontology', '1', now(), '{internal}', md5('n' || n), 'v1.2.3',
           'https://example.invalid/pull/' || n || '#issuecomment-' || n, 'proposal:' || md5('p' || n), true, 'success', now()
      FROM generate_series(first, first + 999) n;
    INSERT INTO link_execution_of (from_id, to_id, source_version, observed_at)
    SELECT id, proposal, '1', now() FROM obj_execution WHERE proposal IN (SELECT 'proposal:' || md5('p' || n) FROM generate_series(first, first + 999) n);
    INSERT INTO proposal_event (id, proposal, status, actor, occurred_at)
    SELECT 'proposal_event:' || gen_random_uuid(), 'proposal:' || md5('p' || n), 'executed', 'service:executor', now()
      FROM generate_series(first, first + 999) n;
    INSERT INTO obj_outcome (id, source_system, source_version, observed_at, markings, decided_at, decided_by, kind, subject, value)
    SELECT 'outcome:' || gen_random_uuid(), 'ontology', '1', now(), '{internal}', now(), 'rule', 'accepted',
           'proposal:' || md5('p' || n), '{"accepted": true}'
      FROM generate_series(first, first + 999) n;
    INSERT INTO link_outcome_of (from_id, to_id, source_version, observed_at)
    SELECT id, subject, '1', now() FROM obj_outcome WHERE subject IN (SELECT 'proposal:' || md5('p' || n) FROM generate_series(first, first + 999) n);
    COMMIT;
END $$;
SELECT format('CALL load_runs(%s)', first), 'VACUUM obj_bot_run, obj_proposal' FROM generate_series(1, 19001, 1000) first \gexec
-- 공용 카탈로그는 DB 소유자가 정리할 수 없다는 경고를 숨김
SET client_min_messages = 'error';
VACUUM ANALYZE;
