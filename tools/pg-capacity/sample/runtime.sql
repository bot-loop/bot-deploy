-- runtime DB에 이벤트 20,000건과 실행 20,000건어치의 합성 행을 넣음. 부르는 쪽: sample/measure.sh
-- 값은 압축되지 않는 16진수가 대부분이라 실제 본문보다 크게 재짐
\set ON_ERROR_STOP on
SELECT inbox_add_partition((now() AT TIME ZONE 'UTC')::date);

-- 본문 약 4KB. 이벤트당 4KB는 docs/design/infra-sizing.md의 가정
INSERT INTO inbox (received_at, state, source, app, dedupe_key, tenant, type, body_role, body_origin, traceparent, body)
SELECT now(), 'stored', 'github', 'review-bot', gen_random_uuid()::text, 'example-tenant', 'pull_request.synchronize', 'data', 'external',
       '00-' || md5(n::text) || '-' || left(md5('s' || n), 16) || '-01',
       (SELECT jsonb_object_agg('payload_field_' || k, md5(n || '-' || k) || md5(k || '-' || n)) FROM generate_series(1, 48) k)
  FROM generate_series(1, 20000) n;
INSERT INTO inbox_dedupe (source, dedupe_key, received_at) SELECT source, dedupe_key, received_at FROM inbox;

INSERT INTO budget_run (bot_id, run_id, day)
SELECT 'bot-' || n % 300, 'run-' || md5(n::text), current_date FROM generate_series(1, 20000) n;
-- 호출은 예약한 뒤 사용량으로 고치므로 행마다 UPDATE 한 번. autovacuum이 도는 상태처럼 1,000건마다 VACUUM함
CREATE PROCEDURE load_calls(part integer) LANGUAGE sql AS $$
    INSERT INTO budget_call (bot_id, run_id, call_id, day, provider, model, tokens, cost_nano)
    SELECT bot_id, run_id, 'call-' || md5(run_id || k), day, 'anthropic', 'example-model-20261201', 100000, 100000000
      FROM budget_run, generate_series(1, 2) k
     WHERE abs(hashtext(run_id)) % 40 = part;
    UPDATE budget_call SET tokens = 12345, cost_nano = 45678901, settled = true WHERE NOT settled;
$$;
SELECT format('CALL load_calls(%s)', part), 'VACUUM budget_call' FROM generate_series(0, 39) part \gexec

INSERT INTO claim_object (key, namespace, workflow_id)
SELECT 'claim/' || md5('a' || n) || md5('b' || n), 'bot-platform', 'bot-' || n % 300 || '/' || gen_random_uuid()
  FROM generate_series(1, 20000) n;
-- 공용 카탈로그는 DB 소유자가 정리할 수 없다는 경고를 숨김
SET client_min_messages = 'error';
VACUUM ANALYZE;
