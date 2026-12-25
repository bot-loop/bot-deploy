-- ontology 저장소의 migrations/0004_action_log.sql에서 연쇄에 필요한 것만 옮김. 해시의 형식이 바뀌면 함께 고침
CREATE TABLE action_log (
    seq bigint PRIMARY KEY,
    ref uuid NOT NULL,
    kind text NOT NULL,
    digest bytea NOT NULL,
    prev_hash bytea NOT NULL,
    hash bytea NOT NULL
);
CREATE TABLE action_log_head (
    only_row boolean PRIMARY KEY DEFAULT true CHECK (only_row),
    seq bigint NOT NULL,
    hash bytea NOT NULL
);
INSERT INTO action_log_head (seq, hash) VALUES (0, decode(repeat('00', 32), 'hex'));

CREATE FUNCTION action_log_hash(seq bigint, prev_hash bytea, ref uuid, digest bytea, kind text) RETURNS bytea
LANGUAGE sql IMMUTABLE
RETURN sha256('bot-loop/action-log/v1\000'::bytea || int8send(seq) || prev_hash || uuid_send(ref) || digest || convert_to(kind, 'UTF8'));

CREATE FUNCTION extend_action_log(ref uuid, kind text, digest bytea) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_column
DECLARE
    link record;
BEGIN
    UPDATE public.action_log_head h
       SET seq = h.seq + 1, hash = public.action_log_hash(h.seq + 1, h.hash, $1, $3, $2)
    RETURNING new.seq, old.hash AS prev_hash, new.hash INTO STRICT link;
    INSERT INTO public.action_log (seq, ref, kind, digest, prev_hash, hash)
    VALUES (link.seq, $1, $2, $3, link.prev_hash, link.hash);
END $$;

SELECT extend_action_log(gen_random_uuid(), 'proposal:open_pr', sha256(i::text::bytea)) FROM generate_series(1, 200) i;

CREATE SCHEMA bot_migrate;
CREATE TABLE bot_migrate.history (service text, version integer, name text, sha256 text);
INSERT INTO bot_migrate.history VALUES ('ontology', 1, '0001_objects.sql', repeat('a', 64)), ('ontology', 2, '0002_history.sql', repeat('b', 64));
