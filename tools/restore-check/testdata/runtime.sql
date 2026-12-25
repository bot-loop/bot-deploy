-- bot-runtime 저장소의 migrations/0001_inbox.sql과 같은 모양의 파티션 표
CREATE TABLE inbox (id bigint GENERATED ALWAYS AS IDENTITY, received_at timestamptz NOT NULL, body jsonb) PARTITION BY RANGE (received_at);
CREATE TABLE inbox_old PARTITION OF inbox FOR VALUES FROM (MINVALUE) TO ('2020-01-01');
CREATE TABLE inbox_now PARTITION OF inbox FOR VALUES FROM ('2020-01-01') TO (MAXVALUE);
INSERT INTO inbox (received_at, body) SELECT now() - i * interval '1 second', '{}' FROM generate_series(1, 300) i;
-- 복구하면 비는 표. 대조에서 빠져야 함
CREATE UNLOGGED TABLE scratch AS SELECT generate_series(1, 10) AS id;
