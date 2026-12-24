package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgconn/ctxwatch"
)

const (
	connectTimeout = 10 * time.Second
	superuser      = "postgres"
)

// openDB는 읽기만 하는 세션을 엶
func openDB(ctx context.Context, dsn, password string) (*pgx.Conn, error) {
	conf, err := pgx.ParseConfig(dsn)
	if err != nil {
		return nil, err
	}
	conf.Password = password
	conf.RuntimeParams = map[string]string{
		"application_name":              "restore-check",
		"default_transaction_read_only": "on",
		"search_path":                   "public",
		"timezone":                      "UTC",
		// 행 보안이 걸린 표에서 보이는 행만 세지 않고 오류가 나게 함
		"row_security": "off",
		// 한 트랜잭션 안에서도 통계를 새로 읽음
		"stats_fetch_consistency": "none",
		// 표 이름으로 만든 뷰의 함수가 조회하는 도중에 실행되지 않게 함
		"restrict_nonsystem_relation_kind": "view, foreign-table",
	}
	// 연결만 끊으면 서버가 count(*)를 끝까지 돌림
	conf.BuildContextWatcherHandler = func(pc *pgconn.PgConn) ctxwatch.Handler {
		return &pgconn.CancelRequestContextWatcherHandler{Conn: pc, DeadlineDelay: 5 * time.Second}
	}
	ctx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()
	conn, err := pgx.ConnectConfig(ctx, conf)
	if err != nil {
		return nil, fmt.Errorf("%s DB %s 접속 실패: %s", conf.Host, conf.Database, strings.Join(strings.Fields(err.Error()), " "))
	}
	// DB 소유자가 만든 함수가 superuser로 실행되지 않게 함. 세션 안에서 낮춘 권한은 되돌릴 수 있어 로그인 역할을 봄
	if conf.User != superuser && conn.PgConn().ParameterStatus("is_superuser") != "off" {
		closeDB(conn)
		return nil, fmt.Errorf("%s DB %s: 앱 역할 %s가 superuser라 조회하지 않음", conf.Host, conf.Database, conf.User)
	}
	return conn, nil
}

func closeDB(conn *pgx.Conn) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = conn.Close(ctx) // 읽기만 했으므로 잃는 것이 없음
}

// openProduction은 운영 DB의 쓰기 주소에 접속함. 역할은 DB 소유자이고 세션은 읽기 전용
func openProduction(ctx context.Context, c cluster, db string) (*pgx.Conn, error) {
	password, err := os.ReadFile(c.Secrets + "/password")
	if err != nil {
		return nil, err
	}
	return openDB(ctx, fmt.Sprintf("host=%s port=5432 dbname=%s user=%s sslmode=verify-full sslrootcert=%s/ca.crt",
		c.Host, db, c.Name, c.Secrets), strings.TrimRight(string(password), "\n"))
}

type tableInfo struct {
	name     string
	stat     tableStat
	readable bool
}

// 파티션 표의 행은 파티션에 있음. UNLOGGED 표는 복구하면 비므로 뺌
const tablesQuery = `
SELECT format('%I.%I', n.nspname, c.relname),
       pg_stat_get_tuples_inserted(c.oid), pg_stat_get_tuples_deleted(c.oid),
       has_schema_privilege(n.oid, 'USAGE') AND has_table_privilege(c.oid, 'SELECT')
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE c.relkind = 'r' AND c.relpersistence = 'p'
   AND n.nspname <> 'information_schema' AND n.nspname !~ '^pg_'
 ORDER BY 1`

func readTables(ctx context.Context, conn *pgx.Conn) ([]tableInfo, error) {
	rows, err := conn.Query(ctx, tablesQuery)
	if err != nil {
		return nil, err
	}
	return pgx.CollectRows(rows, func(row pgx.CollectableRow) (t tableInfo, err error) {
		err = row.Scan(&t.name, &t.stat.inserted, &t.stat.deleted, &t.readable)
		return t, err
	})
}

// countTables는 표마다 행을 셈. 통계를 먼저 읽어 세는 동안의 쓰기가 범위에 들어가게 함
func countTables(ctx context.Context, conn *pgx.Conn) (map[string]tableRows, error) {
	tables, err := readTables(ctx, conn)
	if err != nil {
		return nil, err
	}
	found := map[string]tableRows{}
	for _, t := range tables {
		if !t.readable {
			return nil, fmt.Errorf("%s: 읽을 권한이 없음", t.name)
		}
		var n int64
		err := conn.QueryRow(ctx, "SELECT count(*) FROM "+t.name).Scan(&n)
		if isCode(err, "42P01") { // 그사이 지운 표
			continue
		}
		if err != nil {
			return nil, fmt.Errorf("%s: %w", t.name, err)
		}
		found[t.name] = tableRows{t.stat, n}
	}
	return found, nil
}

func isCode(err error, code string) bool {
	var pg *pgconn.PgError
	return errors.As(err, &pg) && pg.Code == code
}

// facts는 DB 하나에서 읽은 것. 표가 없으면 nil이나 빈 값
type facts struct {
	tables      map[string]tableRows
	definitions []string    // 적용한 마이그레이션
	head        *chainPoint // 액션 기록의 머리
	inbox       *time.Time  // 마지막으로 받은 이벤트
	hasInbox    bool
	schema      string // Temporal 스키마 버전
}

// exists는 일반 표와 파티션 표만 인정함. 같은 이름의 뷰나 외부 표를 읽으면 DB 소유자가 만든 함수가 실행됨
func exists(ctx context.Context, conn *pgx.Conn, table string) (bool, error) {
	var kind string
	err := conn.QueryRow(ctx, "SELECT relkind::text FROM pg_catalog.pg_class WHERE oid = to_regclass($1)", table).Scan(&kind)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return false, nil
	case err != nil:
		return false, fmt.Errorf("%s: %w", table, err)
	case kind != "r" && kind != "p":
		return false, fmt.Errorf("%s: 일반 표가 아님(relkind %s)", table, kind)
	}
	return true, nil
}

func readFacts(ctx context.Context, conn *pgx.Conn) (f facts, err error) {
	if f.tables, err = countTables(ctx, conn); err != nil {
		return f, err
	}
	optional := func(table, query string, scan func(pgx.Rows) error) error {
		found, err := exists(ctx, conn, table)
		if err != nil || !found {
			return err
		}
		rows, err := conn.Query(ctx, query)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			if err := scan(rows); err != nil {
				return err
			}
		}
		return rows.Err()
	}
	return f, errors.Join(
		// 온톨로지와 런타임의 표는 정의에서 만든 마이그레이션으로 바뀌므로 적용 기록이 정의 버전임
		optional("bot_migrate.history",
			"SELECT service || ' ' || name || ' ' || sha256 FROM bot_migrate.history ORDER BY service, version",
			func(rows pgx.Rows) error {
				var s string
				err := rows.Scan(&s)
				f.definitions = append(f.definitions, s)
				return err
			}),
		optional("public.action_log_head", "SELECT seq, hash FROM action_log_head", func(rows pgx.Rows) error {
			f.head = &chainPoint{}
			return rows.Scan(&f.head.seq, &f.head.hash)
		}),
		optional("public.inbox", "SELECT max(received_at) FROM inbox", func(rows pgx.Rows) error {
			f.hasInbox = true
			return rows.Scan(&f.inbox)
		}),
		optional("public.schema_version", "SELECT curr_version FROM schema_version WHERE db_name = current_database()",
			func(rows pgx.Rows) error { return rows.Scan(&f.schema) }),
	)
}

// readChain은 action_log를 한 행씩 읽으며 검사함. 머리와 행이 같은 스냅숏이어야 해서 한 트랜잭션에서 읽음
func readChain(ctx context.Context, conn *pgx.Conn, anchor *chainPoint) (check, error) {
	var result check
	if found, err := exists(ctx, conn, "public.action_log"); err != nil || !found {
		return check{"action_log", statusFail, "액션 기록 표가 없음"}, err
	}
	err := pgx.BeginTxFunc(ctx, conn, pgx.TxOptions{IsoLevel: pgx.RepeatableRead, AccessMode: pgx.ReadOnly}, func(tx pgx.Tx) error {
		var head chainPoint
		if err := tx.QueryRow(ctx, "SELECT seq, hash FROM action_log_head").Scan(&head.seq, &head.hash); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, "SELECT seq, ref, kind, digest, prev_hash, hash FROM action_log ORDER BY seq")
		if err != nil {
			return err
		}
		defer rows.Close()
		c := newChain(anchor)
		for rows.Next() {
			var r chainRow
			if err := rows.Scan(&r.seq, &r.ref, &r.kind, &r.digest, &r.prev, &r.hash); err != nil {
				return err
			}
			c.add(r)
		}
		result = c.finish(head)
		return rows.Err()
	})
	return result, err
}

// missing은 want에 있고 got에 없는 것
func missing(want, got []string) []string {
	return slices.DeleteFunc(slices.Clone(want), func(s string) bool { return slices.Contains(got, s) })
}
