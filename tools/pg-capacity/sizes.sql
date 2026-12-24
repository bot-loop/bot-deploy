-- 표마다 행 수와 크기를 CSV로 냄. DB마다 한 번씩 읽기 전용으로 실행. 쓰는 법은 docs/measurements/postgres-capacity.md
-- 파티션은 부모 표로 합치고, 데이터에는 TOAST가 들어감. 행 수는 마지막 ANALYZE의 추정값
COPY (
    WITH relation AS (
        SELECT c.oid, coalesce(pg_partition_root(c.oid), c.oid) AS root, greatest(c.reltuples, 0) AS rows
          FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
         WHERE c.relkind = 'r' AND n.nspname <> 'information_schema' AND n.nspname !~ '^pg_'
    )
    SELECT to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS at,
           current_database() AS database,
           (SELECT relname FROM pg_class WHERE oid = root) AS "table",
           sum(rows)::bigint AS rows,
           sum(pg_table_size(oid))::bigint AS data_bytes,
           sum(pg_indexes_size(oid))::bigint AS index_bytes
      FROM relation
     GROUP BY root
     ORDER BY 3
) TO STDOUT WITH (FORMAT csv, HEADER);
