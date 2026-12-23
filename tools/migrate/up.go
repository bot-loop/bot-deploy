package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgconn/ctxwatch"

	"github.com/bot-loop/bot-deploy/sql/roles"
)

// 환경 변수나 SQL 파일로 바꾸지 못함. 이유는 계약 문서의 「잠금과 시간 상한」
const (
	lockTimeout      = "5s"
	statementTimeout = "30s"
	indexTimeout     = "15min"
	connectTimeout   = 10 * time.Second
	turnTimeout      = 2 * time.Minute

	// DB 안에서 마이그레이션 하나만 돌게 하는 advisory lock 번호
	turnKey = 1651337575
)

var requiredEnv = []string{
	"MIGRATE_SERVICE", "MIGRATE_RELEASE", "MIGRATE_PASSWORD_FILE",
	"PGHOST", "PGPORT", "PGDATABASE", "PGUSER", "PGSSLMODE", "PGSSLROOTCERT",
}

type config struct {
	service, release string
	conn             *pgx.ConnConfig
}

// querier는 *pgx.Conn과 pgx.Tx
type querier interface {
	Exec(ctx context.Context, sql string, args ...any) (pgconn.CommandTag, error)
	Query(ctx context.Context, sql string, args ...any) (pgx.Rows, error)
}

func readConfig() (config, error) {
	c := config{service: os.Getenv("MIGRATE_SERVICE"), release: os.Getenv("MIGRATE_RELEASE")}
	for _, key := range requiredEnv {
		if os.Getenv(key) == "" {
			return c, usageError{key + "가 비어 있음"}
		}
	}
	if mode := os.Getenv("PGSSLMODE"); mode != "verify-full" {
		return c, usageError{"PGSSLMODE는 verify-full만 됨: " + mode}
	}
	password, err := os.ReadFile(os.Getenv("MIGRATE_PASSWORD_FILE"))
	if err != nil {
		return c, err
	}
	conn, err := pgx.ParseConfig("")
	if err != nil {
		return c, usageError{err.Error()}
	}
	conn.Password = strings.TrimRight(string(password), "\n")
	if conn.Password == "" {
		return c, fmt.Errorf("%s: 비밀번호 파일이 비어 있음", os.Getenv("MIGRATE_PASSWORD_FILE"))
	}
	// 접속할 때 주면 세션 기본값이 되어 RESET ALL 뒤에도 남음. PGOPTIONS로 들어온 값은 버림
	conn.RuntimeParams = map[string]string{
		"lock_timeout":      lockTimeout,
		"statement_timeout": statementTimeout,
		"search_path":       "public",
		"application_name":  "bot-migrate/" + c.service,
	}
	// 연결만 끊으면 서버의 문장이 상한까지 계속 돌아 취소 요청을 보냄
	conn.BuildContextWatcherHandler = func(pc *pgconn.PgConn) ctxwatch.Handler {
		return &pgconn.CancelRequestContextWatcherHandler{Conn: pc, DeadlineDelay: 5 * time.Second}
	}
	c.conn = conn
	return c, nil
}

func up(ctx context.Context, c config, files []file, stderr io.Writer) error {
	conn, err := connect(ctx, c.conn)
	if err != nil {
		return err
	}
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		conn.Close(ctx)
	}()
	if err := waitTurn(ctx, conn, turnTimeout); err != nil {
		return err
	}
	pending, ahead, first, err := plan(ctx, conn, c, files)
	if err != nil {
		return err
	}
	var running schema // 지금 도는 서비스가 쓰는 스키마. 처음 배포면 비어 있음
	if !first {
		if running, err = readSchema(ctx, conn); err != nil {
			return err
		}
	}
	if ahead > 0 {
		fmt.Fprintf(stderr, "이미지보다 앞선 기록 %d개\n", ahead)
	}
	for _, f := range pending {
		start := time.Now()
		// 앞 파일이 바꾼 세션 설정을 지움
		if _, err := conn.Exec(ctx, "RESET ALL"); err != nil {
			return err
		}
		if f.index != nil {
			err = applyIndex(ctx, conn, c, f)
		} else {
			err = applyFile(ctx, conn, c, f, running)
		}
		if err != nil {
			return fmt.Errorf("%s: %w", f.name, err)
		}
		fmt.Fprintf(stderr, "%s 적용 %s\n", f.name, time.Since(start).Round(time.Millisecond))
	}
	if err := grant(ctx, conn, c); err != nil {
		return fmt.Errorf("역할 권한: %w", err)
	}
	fmt.Fprintf(stderr, "%s: 파일 %d개 가운데 %d개 적용\n", c.service, len(files), len(pending))
	return nil
}

func connect(ctx context.Context, conf *pgx.ConnConfig) (*pgx.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, connectTimeout)
	defer cancel()
	conn, err := pgx.ConnectConfig(ctx, conf)
	if err != nil {
		// pgx는 시도한 주소마다 줄을 나눔
		return nil, fmt.Errorf("%s:%d 역할 %s 접속 실패: %s",
			conf.Host, conf.Port, conf.User, strings.Join(strings.Fields(err.Error()), " "))
	}
	return conn, nil
}

// waitTurn은 같은 DB의 다른 마이그레이션이 끝나기를 기다림. pg_advisory_lock으로 기다리면
// 그 문장의 스냅숏을 CREATE INDEX CONCURRENTLY가 기다려 교착이 됨
func waitTurn(ctx context.Context, conn *pgx.Conn, limit time.Duration) error {
	for deadline := time.Now().Add(limit); ; {
		var got bool
		if err := conn.QueryRow(ctx, "SELECT pg_try_advisory_lock($1)", turnKey).Scan(&got); err != nil {
			return err
		}
		if got {
			return nil
		}
		if time.Now().After(deadline) {
			return errors.New("다른 마이그레이션이 끝나지 않음")
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Second):
		}
	}
}

const createHistory = `
CREATE SCHEMA IF NOT EXISTS bot_migrate;
CREATE TABLE IF NOT EXISTS bot_migrate.history (
    service    text        NOT NULL,
    version    integer     NOT NULL,
    name       text        NOT NULL,
    sha256     text        NOT NULL,
    release    text        NOT NULL,
    applied_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (service, version)
)`

// plan은 적용한 파일이 그대로인지, 축소 파일의 after가 앞 배포에서 적용됐는지 확인하고
// 남은 파일, 이미지에 없는 기록의 수, 이 서비스가 처음 배포되는 DB인지를 돌려줌
func plan(ctx context.Context, conn *pgx.Conn, c config, files []file) (pending []file, ahead int, first bool, err error) {
	if _, err := conn.Exec(ctx, createHistory); err != nil {
		return nil, 0, false, err
	}
	rows, err := conn.Query(ctx,
		"SELECT version, name, sha256, release FROM bot_migrate.history WHERE service = $1 ORDER BY version", c.service)
	if err != nil {
		return nil, 0, false, err
	}
	releases := map[int]string{}
	first = true
	var version int
	var name, sum, release string
	_, err = pgx.ForEachRow(rows, []any{&version, &name, &sum, &release}, func() error {
		releases[version] = release
		if release != c.release {
			first = false
		}
		if version > len(files) {
			ahead++
			return nil
		}
		f := files[version-1]
		if name != f.name {
			return fmt.Errorf("적용된 파일이 바뀜: %s의 이름이 %s", name, f.name)
		}
		if sum != f.sum {
			return fmt.Errorf("적용된 파일이 바뀜: %s 기록 %.12s, 이미지 %.12s", name, sum, f.sum)
		}
		return nil
	})
	if err != nil {
		return nil, 0, false, err
	}

	for _, f := range files {
		if _, ok := releases[f.version]; ok {
			continue
		}
		pending = append(pending, f)
		if f.after == 0 || first {
			continue
		}
		if release, ok := releases[f.after]; !ok || release == c.release {
			return nil, 0, false, fmt.Errorf("%s: %04d를 앞 배포에서 먼저 적용해야 함", f.name, f.after)
		}
	}
	return pending, ahead, first, nil
}

// applyFile은 파일 하나를 한 트랜잭션에서 적용함. 옛 서비스를 깨뜨리는 차이가 있으면 롤백
func applyFile(ctx context.Context, conn *pgx.Conn, c config, f file, running schema) error {
	return pgx.BeginFunc(ctx, conn, func(tx pgx.Tx) error {
		before, err := readSchema(ctx, tx)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, wrap(f)); err != nil {
			return err
		}
		after, err := readSchema(ctx, tx)
		if err != nil {
			return err
		}
		if err := allowed(f, running, before, after); err != nil {
			return err
		}
		return record(ctx, tx, c, f)
	})
}

// wrap은 파일을 DO 하나로 감쌈. 파일 안의 COMMIT을 서버가 거부하고 statement_timeout이 파일 전체에 걸림
func wrap(f file) string {
	tag := f.sum[:16]
	return fmt.Sprintf("DO $d%s$ BEGIN EXECUTE $m%s$%s$m%s$; END $d%s$", tag, tag, f.sql, tag, tag)
}

func allowed(f file, running, before, after schema) error {
	found := breaking(before, after)
	if f.after == 0 {
		if len(found) == 0 {
			return nil
		}
		lines := make([]string, len(found))
		for i, c := range found {
			lines[i] = c.String()
		}
		return fmt.Errorf("옛 서비스를 깨뜨리는 변경: %s", strings.Join(lines, ", "))
	}
	// 같은 배포의 앞 파일이 NOT NULL을 풀었어도 도는 서비스는 아직 값을 넣고 있음
	for _, c := range found {
		if c.kind == columnGone &&
			(before[c.table].columns[c.column].required || running[c.table].columns[c.column].required) {
			return fmt.Errorf("지금 서비스가 쓰는 열 삭제: %s.%s", c.table, c.column)
		}
	}
	return nil
}

// applyIndex는 트랜잭션 안에서 돌지 못하는 인덱스 문장 하나를 실행함
func applyIndex(ctx context.Context, conn *pgx.Conn, c config, f file) error {
	if _, err := conn.Exec(ctx, "SET statement_timeout = '"+indexTimeout+"'"); err != nil {
		return err
	}
	creates := f.index.name != ""
	if creates {
		// 앞 실행이 잠금 상한에 걸리면 무효 인덱스가 남고 IF NOT EXISTS가 그것을 있는 것으로 봄
		name, valid, err := findIndex(ctx, conn, f.index)
		if err != nil {
			return err
		}
		if name != "" && !valid {
			if _, err := conn.Exec(ctx, "DROP INDEX CONCURRENTLY "+name); err != nil {
				return err
			}
		}
	}
	// 확장 프로토콜은 문장을 하나만 받음
	if res := conn.PgConn().ExecParams(ctx, f.sql, nil, nil, nil, nil).Read(); res.Err != nil {
		return res.Err
	}
	if creates {
		_, valid, err := findIndex(ctx, conn, f.index)
		if err != nil {
			return err
		}
		if !valid {
			return fmt.Errorf("%s에 유효한 인덱스 %s가 없음", f.index.table, f.index.name)
		}
	}
	return record(ctx, conn, c, f)
}

// findIndex는 인덱스의 전체 이름과 유효한지를 돌려줌. 없으면 빈 문자열
func findIndex(ctx context.Context, conn *pgx.Conn, index *indexFile) (name string, valid bool, err error) {
	err = conn.QueryRow(ctx, `
SELECT format('%I.%I', n.nspname, c.relname), i.indisvalid
  FROM pg_index i
  JOIN pg_class c ON c.oid = i.indexrelid
  JOIN pg_namespace n ON n.oid = c.relnamespace
 WHERE i.indrelid = to_regclass($1) AND c.relname = $2`, index.table, index.name).Scan(&name, &valid)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", false, nil
	}
	return name, valid, err
}

// grant는 서비스 역할의 권한을 정해 둔 상태로 맞춤. 파일을 적용하지 않은 실행에서도 돎
func grant(ctx context.Context, conn *pgx.Conn, c config) error {
	sqls, err := roles.Grants(c.conn.Database, c.service)
	if err != nil {
		return err
	}
	if _, err := conn.Exec(ctx, "RESET ALL"); err != nil {
		return err
	}
	return pgx.BeginFunc(ctx, conn, func(tx pgx.Tx) error {
		for _, sql := range sqls {
			if _, err := tx.Exec(ctx, sql); err != nil {
				return err
			}
		}
		return nil
	})
}

func record(ctx context.Context, db querier, c config, f file) error {
	_, err := db.Exec(ctx,
		"INSERT INTO bot_migrate.history (service, version, name, sha256, release) VALUES ($1, $2, $3, $4, $5)",
		c.service, f.version, f.name, f.sum, c.release)
	return err
}
