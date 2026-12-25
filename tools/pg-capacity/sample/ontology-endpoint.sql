-- ontology DB에 Endpoint 200개를 100시간 동안 수집함. 부르는 쪽: sample/measure.sh
-- 쓰는 순서와 형식은 ontology의 collect/endpoint/sync.go와 properties.go를 따름
\set ON_ERROR_STOP on
SELECT setseed(0.5);

CREATE FUNCTION hour_start(hour integer) RETURNS timestamptz IMMUTABLE LANGUAGE sql
RETURN timestamptz '2026-12-01T00:00:00Z' + hour * interval '1 hour';
-- 시간별 값은 UTC 시각이 키인 객체. 최근 14일이라 모든 시간에 요청이 있으면 키가 336개
CREATE VIEW endpoint_by_hour AS
SELECT service, method, route,
       jsonb_object_agg(to_char(window_start AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), p50_ms) AS p50,
       jsonb_object_agg(to_char(window_start AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), p99_ms) AS p99,
       count(*) FILTER (WHERE p50_ms >= 300) AS slow_hours
  FROM endpoint_window GROUP BY service, method, route;
CREATE PROCEDURE load_windows(first integer, last integer) LANGUAGE sql AS $$
    INSERT INTO endpoint_window AS t
    SELECT 'service-' || n % 20, 'GET', '/api/v1/resource/' || n, hour_start(hour), 1, 1000 * random(), 10 * random(),
           round((random() * 400)::numeric, 3), round((random() * 4000)::numeric, 3)
      FROM generate_series(1, 200) n, generate_series(first, last) hour
        ON CONFLICT (service, method, route, window_start) DO UPDATE SET revision = excluded.revision WHERE t.revision < excluded.revision
$$;
CALL load_windows(-335, 0);
INSERT INTO obj_endpoint (id, source_system, source_version, observed_at, markings, method, route, service, error_rate, req_per_h,
                          p50_ms_by_hour, p99_ms_by_hour, slow_hours_14d)
SELECT 'endpoint:' || service || '/' || method || ' ' || route, 'ops_board', '2026-12-01T01:00:00.000000Z', now(), '{}', method, route, service,
       random(), 1000 * random(), p50, p99, slow_hours
  FROM endpoint_by_hour;
INSERT INTO link_endpoint_of (from_id, to_id, source_version, observed_at)
SELECT id, 'service:' || service, source_version, now() FROM obj_endpoint;

CREATE PROCEDURE load_hour(hour integer) LANGUAGE plpgsql AS $$
BEGIN
    -- 매시간 오는 파일은 48시간 치. 이미 있는 47시간은 잠그기만 함
    CALL load_windows(hour - 47, hour);
    COMMIT;
    -- store.Write가 출처 속성을, 다음 문장이 파생 속성을 고침. 이력 트리거가 두 번 모두 이전 행 전체를 남김
    UPDATE obj_endpoint SET source_version = to_char(hour_start(hour + 1) AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
           observed_at = now(), error_rate = random(), req_per_h = 1000 * random();
    UPDATE link_endpoint_of SET observed_at = now();
    COMMIT;
    DELETE FROM endpoint_window WHERE window_start <= hour_start(hour - 336);
    UPDATE obj_endpoint o SET p50_ms_by_hour = p50, p99_ms_by_hour = p99, slow_hours_14d = slow_hours
      FROM endpoint_by_hour e WHERE o.id = 'endpoint:' || e.service || '/' || e.method || ' ' || e.route;
    COMMIT;
END $$;
SELECT format('CALL load_hour(%s)', hour), 'VACUUM obj_endpoint, link_endpoint_of, endpoint_window' FROM generate_series(1, 100) hour \gexec
-- 이력에 남은 시간별 값이 수집기의 형식과 다르면 멈춤
DO $$ BEGIN
    IF (SELECT count(*) FROM obj_endpoint_history) <> 200 * 100 * 2 OR EXISTS (
        SELECT FROM obj_endpoint_history WHERE (SELECT count(*) FROM jsonb_object_keys(state->'p50_ms_by_hour')) <> 336) THEN
        RAISE 'Endpoint 이력이 시간마다 두 행, 행마다 336시간이 아님';
    END IF;
END $$;
-- 공용 카탈로그는 DB 소유자가 정리할 수 없다는 경고를 숨김
SET client_min_messages = 'error';
VACUUM ANALYZE;
