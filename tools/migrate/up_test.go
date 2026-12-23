//go:build integration

package main

import (
	"context"
	"crypto/rand"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

const items = "CREATE TABLE items (id bigint GENERATED ALWAYS AS IDENTITY, note text NOT NULL);"

// testDB는 테스트마다 새로 만드는 DB. 환경 변수는 up이 이 DB를 보게 맞춰 둠
type testDB struct {
	*testing.T
	conn *pgx.Conn
}

// newDB는 tests/migrate.sh가 준 접속 정보(superuser가 아닌 CREATEDB 역할)로 빈 DB를 만듦
func newDB(t *testing.T) testDB {
	t.Helper()
	for _, key := range []string{"PGHOST", "PGPORT", "PGUSER", "PGSSLROOTCERT", "MIGRATE_PASSWORD_FILE"} {
		if os.Getenv(key) == "" {
			t.Fatalf("%s가 비어 있음. tests/migrate.sh로 실행", key)
		}
	}
	t.Setenv("MIGRATE_SERVICE", "example")
	t.Setenv("MIGRATE_RELEASE", "example:v1")
	t.Setenv("PGSSLMODE", "verify-full")
	t.Setenv("PGDATABASE", "postgres")
	d := testDB{T: t}
	admin := d.connect()
	name := "test_" + strings.ToLower(rand.Text())
	d.exec(admin, "CREATE DATABASE "+name)
	t.Cleanup(func() {
		if _, err := admin.Exec(context.Background(), "DROP DATABASE "+name+" WITH (FORCE)"); err != nil {
			t.Error(err)
		}
	})
	t.Setenv("PGDATABASE", name)
	d.conn = d.connect()
	return d
}

func (d testDB) connect() *pgx.Conn {
	d.Helper()
	c, err := readConfig()
	if err != nil {
		d.Fatal(err)
	}
	c.conn.RuntimeParams = map[string]string{"application_name": "test"}
	conn, err := pgx.ConnectConfig(context.Background(), c.conn)
	if err != nil {
		d.Fatal(err)
	}
	d.Cleanup(func() { conn.Close(context.Background()) })
	return conn
}

func (d testDB) exec(conn *pgx.Conn, sql string) {
	d.Helper()
	if _, err := conn.Exec(context.Background(), sql); err != nil {
		d.Fatalf("%s: %v", sql, err)
	}
}

// query는 값 하나를 문자열로 읽음
func (d testDB) query(sql string) string {
	d.Helper()
	var got string
	if err := d.conn.QueryRow(context.Background(), "SELECT ("+sql+")::text").Scan(&got); err != nil {
		d.Fatalf("%s: %v", sql, err)
	}
	return got
}

func (d testDB) expect(sql, want string) {
	d.Helper()
	if got := d.query(sql); got != want {
		d.Errorf("%s: %s, 기대값 %s", sql, got, want)
	}
}

// eventually는 다른 연결의 상태가 될 때까지 기다림
func (d testDB) eventually(sql string) {
	d.Helper()
	for deadline := time.Now().Add(20 * time.Second); d.query(sql) != "true"; time.Sleep(50 * time.Millisecond) {
		if time.Now().After(deadline) {
			d.Fatalf("20초 안에 참이 되지 않음: %s", sql)
		}
	}
}

// applied는 기록된 번호를 쉼표로 이은 것
func (d testDB) applied(want string) {
	d.Helper()
	d.expect("SELECT coalesce(string_agg(version::text, ',' ORDER BY version), '') FROM bot_migrate.history", want)
}

// numbered는 0001부터 번호를 붙인 폴더
func numbered(t *testing.T, sqls ...string) string {
	t.Helper()
	files := map[string]string{}
	for i, sql := range sqls {
		files[fmt.Sprintf("%04d_step.sql", i+1)] = sql
	}
	return writeFiles(t, files)
}

// deploy는 이미지 release의 배포에서 도는 up
func (d testDB) deploy(release, dir string) (int, string) {
	d.Helper()
	d.Setenv("MIGRATE_RELEASE", release)
	return call(context.Background(), "up", "-dir", dir)
}

func (d testDB) succeeds(release, dir string) string {
	d.Helper()
	code, out := d.deploy(release, dir)
	if code != 0 {
		d.Fatalf("%s: 종료 코드 %d\n%s", release, code, out)
	}
	return out
}

func (d testDB) fails(release, dir, want string) string {
	d.Helper()
	code, out := d.deploy(release, dir)
	if code != 1 || !strings.Contains(out, want) {
		d.Fatalf("%s: 종료 코드 %d, 기대하는 말 %q\n%s", release, code, want, out)
	}
	return out
}

func columnExists(name string) string {
	return "SELECT count(*) FROM information_schema.columns WHERE table_name = 'items' AND column_name = '" + name + "'"
}

// background는 up을 따로 돌리고 끝나면 결과를 보냄
type result struct {
	code int
	out  string
}

func background(dir string) <-chan result {
	done := make(chan result, 1)
	go func() {
		code, out := call(context.Background(), "up", "-dir", dir)
		done <- result{code, out}
	}()
	return done
}

func TestUp_FreshDatabaseAppliesAll(t *testing.T) {
	d := newDB(t)
	const broken = "SELECT 1/0;"
	relax := "ALTER TABLE items ALTER COLUMN note DROP NOT NULL;"
	drop := "-- bot-migrate: contract after=0002\nALTER TABLE items DROP COLUMN note;"
	d.fails("v1", numbered(t, items, relax, drop, broken), "0004_step.sql")
	d.applied("1,2,3")
	// 같은 배포를 다시 실행하면 이어서 적용. 축소가 더 있어도 처음 배포로 봄
	more := "-- bot-migrate: contract after=0004\nDROP TABLE items;"
	d.succeeds("v1", numbered(t, items, relax, drop, "COMMENT ON TABLE items IS '쓰지 않음';", more))
	d.applied("1,2,3,4,5")
	d.expect("SELECT count(*) FROM bot_migrate.history WHERE service = 'example' AND release = 'v1' AND length(sha256) = 64", "5")
	d.expect("SELECT to_regclass('items') IS NULL", "true")
}

func TestUp_Idempotent(t *testing.T) {
	d := newDB(t)
	dir := numbered(t, items)
	d.succeeds("v1", dir)
	if out := d.succeeds("v1", dir); !strings.Contains(out, "1개 가운데 0개 적용") {
		t.Errorf("출력 %q", out)
	}
	d.applied("1")
}

func TestUp_ServicesShareDatabase(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t, items))
	t.Setenv("MIGRATE_SERVICE", "other")
	d.succeeds("other:v1", numbered(t, "CREATE TABLE things (id int);"))
	d.expect("SELECT count(DISTINCT service) FROM bot_migrate.history WHERE version = 1", "2")
}

func TestUp_OlderImageAfterRollback(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t, items))
	d.succeeds("v2", numbered(t, items, "ALTER TABLE items ADD COLUMN source text;"))
	if out := d.succeeds("v1", numbered(t, items)); !strings.Contains(out, "이미지보다 앞선 기록 1개") {
		t.Errorf("출력 %q", out)
	}
	d.applied("1,2")
}

func TestUp_PartialFailureKeepsEarlierFiles(t *testing.T) {
	d := newDB(t)
	d.fails("v1", numbered(t, items, "CREATE TABLE half (id int); SELECT 1/0;"),
		"0002_step.sql: ERROR: division by zero (SQLSTATE 22012)")
	d.applied("1")
	d.expect("SELECT to_regclass('half') IS NULL", "true")
}

func TestUp_LockTimeout(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t, items))
	reader := d.connect()
	d.exec(reader, "BEGIN; SELECT count(*) FROM items;")

	next := numbered(t, items, "ALTER TABLE items ADD COLUMN source text;")
	start := time.Now()
	d.fails("v2", next, "canceling statement due to lock timeout (SQLSTATE 55P03)")
	if took := time.Since(start); took < 4*time.Second || took >= 8*time.Second {
		t.Errorf("%v 만에 끝남", took)
	}
	d.applied("1")
	d.expect(columnExists("source"), "0")

	d.exec(reader, "ROLLBACK")
	d.succeeds("v2", next)
	d.expect(columnExists("source"), "1")
}

func TestUp_StatementTimeout(t *testing.T) {
	d := newDB(t)
	start := time.Now()
	// 문장마다 세면 어느 것도 30초를 넘지 않음
	d.fails("v1", numbered(t, "SELECT pg_sleep(20); SELECT pg_sleep(20);"),
		"canceling statement due to statement timeout (SQLSTATE 57014)")
	if took := time.Since(start); took < 29*time.Second || took >= 35*time.Second {
		t.Errorf("%v 만에 끝남", took)
	}
	d.applied("")
}

// 파일 안에서 그때의 설정을 읽어 다르면 오류로 끝냄. 앞 파일이 바꾼 search_path도 남지 않아야 함
func TestUp_TimeoutsPerFile(t *testing.T) {
	d := newDB(t)
	const settings = "current_setting('statement_' || 'timeout') || ' ' || current_setting('lock_' || 'timeout') || ' ' || " +
		"current_setting('search_path')"
	d.succeeds("v1", numbered(t,
		items+"INSERT INTO items (note) VALUES ('a');"+
			"CREATE FUNCTION index_limit(text) RETURNS text IMMUTABLE LANGUAGE plpgsql AS $$ BEGIN "+
			"IF current_setting('statement_' || 'timeout') <> '15min' THEN RAISE '상한이 다름'; END IF; RETURN $1; END $$;"+
			"SET search_path = pg_catalog;",
		"-- bot-migrate: no-transaction\nCREATE INDEX CONCURRENTLY IF NOT EXISTS items_note ON items (index_limit(note));",
		"DO $$ BEGIN IF "+settings+" <> '30s 5s public' THEN RAISE '세션 설정이 다름'; END IF; END $$;"))
}

func TestUp_RejectsUndeclaredChange(t *testing.T) {
	for _, tt := range []struct{ sql, want string }{
		{"ALTER TABLE items DROP COLUMN note;", "public.items.note: 열이 사라짐"},
		{"ALTER TABLE items RENAME COLUMN note TO memo;",
			"public.items.memo: 기본값 없는 NOT NULL, public.items.note: 열이 사라짐"},
		{"ALTER TABLE items ALTER COLUMN note TYPE varchar(10);", "public.items.note: 타입 변경"},
		{"ALTER TABLE items ADD COLUMN source text NOT NULL;", "public.items.source: 기본값 없는 NOT NULL"},
		{"DO $$ BEGIN EXECUTE 'DROP TABLE ' || 'items'; END $$;", "public.items: 표가 사라짐"},
	} {
		t.Run(tt.sql, func(t *testing.T) {
			d := newDB(t)
			d.fails("v1", numbered(t, items, tt.sql), "옛 서비스를 깨뜨리는 변경: "+tt.want)
			d.applied("1")
			d.expect(columnExists("note"), "1")
		})
	}
}

func TestUp_AcceptsCompatibleChange(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t,
		"CREATE TABLE events (at date NOT NULL) PARTITION BY RANGE (at);"+
			"CREATE TABLE events_old PARTITION OF events FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');"+items))
	d.succeeds("v2", numbered(t,
		"CREATE TABLE events (at date NOT NULL) PARTITION BY RANGE (at);"+
			"CREATE TABLE events_old PARTITION OF events FOR VALUES FROM ('2026-01-01') TO ('2026-02-01');"+items,
		"DROP TABLE events_old; ALTER TABLE items ADD COLUMN source text NOT NULL DEFAULT 'none';"+
			"ALTER TABLE items ADD COLUMN serial bigint GENERATED ALWAYS AS IDENTITY; ALTER TABLE items ALTER COLUMN note DROP NOT NULL;"))
}

func TestUp_RejectsContractInSameRelease(t *testing.T) {
	d := newDB(t)
	relax := "ALTER TABLE items ALTER COLUMN note DROP NOT NULL;"
	drop := "-- bot-migrate: contract after=0002\nALTER TABLE items DROP COLUMN note;"
	const want = "0003_step.sql: 0002를 앞 배포에서 먼저 적용해야 함"
	d.succeeds("v1", numbered(t, items))
	d.fails("v2", numbered(t, items, relax, drop), want)
	d.applied("1") // 확장 파일도 적용하지 않음

	d.succeeds("v2", numbered(t, items, relax))
	d.fails("v2", numbered(t, items, relax, drop), want)
	d.succeeds("v3", numbered(t, items, relax, drop))
	d.expect(columnExists("note"), "0")
}

func TestUp_RejectsDropOfRequiredColumn(t *testing.T) {
	const want = "지금 서비스가 쓰는 열 삭제: public.items.note"
	drop := "-- bot-migrate: contract after=0001\nALTER TABLE items DROP COLUMN note;"

	t.Run("처음 배포", func(t *testing.T) {
		d := newDB(t)
		d.fails("v1", numbered(t, items, drop), want)
		d.applied("1")
		d.expect(columnExists("note"), "1")
	})
	// NOT NULL을 푸는 파일이 같은 배포에 있는데 after는 더 앞 파일을 가리킴
	t.Run("같은 배포에서 NOT NULL 해제", func(t *testing.T) {
		d := newDB(t)
		d.succeeds("v1", numbered(t, items))
		d.fails("v2", numbered(t, items, "ALTER TABLE items ALTER COLUMN note DROP NOT NULL;", drop), want)
		d.applied("1,2")
		d.expect(columnExists("note"), "1")
	})
}

func TestUp_RejectsChangedFile(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t, items))
	d.fails("v2", numbered(t, items+" ", "CREATE TABLE later (id int);"), "적용된 파일이 바뀜: 0001_step.sql 기록 ")
	d.applied("1")
	d.expect("SELECT to_regclass('later') IS NULL", "true")
}

func TestUp_RejectsRenamedFile(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t, items))
	d.fails("v2", writeFiles(t, map[string]string{"0001_other.sql": items}),
		"적용된 파일이 바뀜: 0001_step.sql의 이름이 0001_other.sql")
}

func TestUp_RejectsCommitInFile(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t, items))
	d.fails("v2", numbered(t, items, "ALTER TABLE items DROP COLUMN note; COMMIT;"),
		"EXECUTE of transaction commands is not implemented")
	d.expect(columnExists("note"), "1")
}

func TestUp_ConcurrentRunsSerialize(t *testing.T) {
	d := newDB(t)
	dir := numbered(t, items+"SELECT pg_sleep(2);")
	first := background(dir)
	d.eventually("SELECT count(*) = 1 FROM pg_stat_activity WHERE datname = current_database() AND wait_event = 'PgSleep'")
	second := background(dir)
	a, b := <-first, <-second
	if a.code != 0 || b.code != 0 {
		t.Fatalf("종료 코드 %d, %d\n%s%s", a.code, b.code, a.out, b.out)
	}
	if !strings.Contains(b.out, "1개 가운데 0개 적용") {
		t.Errorf("둘째 실행 출력 %q", b.out)
	}
	d.applied("1")
}

func TestUp_WaiterDoesNotBlockConcurrentIndex(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t, items))
	writer := d.connect()
	d.exec(writer, "BEGIN; INSERT INTO items (note) VALUES ('a');")

	t.Setenv("MIGRATE_RELEASE", "v2")
	dir := numbered(t, items,
		"-- bot-migrate: no-transaction\nCREATE INDEX CONCURRENTLY IF NOT EXISTS items_note ON items (note);")
	first := background(dir)
	d.eventually("SELECT count(*) = 1 FROM pg_stat_activity WHERE datname = current_database() " +
		"AND wait_event_type = 'Lock' AND query LIKE '%CREATE INDEX%'")
	second := background(dir)
	d.eventually("SELECT count(*) = 1 FROM pg_stat_activity WHERE datname = current_database() " +
		"AND application_name LIKE 'bot-migrate/%' AND query LIKE '%advisory_lock%'")
	d.exec(writer, "COMMIT")

	for _, done := range []<-chan result{first, second} {
		if r := <-done; r.code != 0 {
			t.Errorf("종료 코드 %d\n%s", r.code, r.out)
		}
	}
	d.expect("SELECT indisvalid FROM pg_index WHERE indexrelid = 'items_note'::regclass", "true")
}

func TestUp_GivesUpWaiting(t *testing.T) {
	d := newDB(t)
	holder, waiter := d.connect(), d.connect()
	if err := waitTurn(context.Background(), holder, 0); err != nil {
		t.Fatal(err)
	}
	if err := waitTurn(context.Background(), waiter, time.Second); err == nil ||
		err.Error() != "다른 마이그레이션이 끝나지 않음" {
		t.Errorf("오류 %v", err)
	}
}

func TestUp_RebuildsInvalidIndex(t *testing.T) {
	d := newDB(t)
	d.succeeds("v1", numbered(t, items))
	writer := d.connect()
	d.exec(writer, "BEGIN; INSERT INTO items (note) VALUES ('a');")

	next := numbered(t, items,
		"-- bot-migrate: no-transaction\nCREATE INDEX CONCURRENTLY IF NOT EXISTS items_note ON items (note);")
	d.fails("v2", next, "canceling statement due to lock timeout (SQLSTATE 55P03)")
	d.applied("1")
	const valid = "SELECT indisvalid FROM pg_index WHERE indexrelid = 'items_note'::regclass"
	d.expect(valid, "false")

	d.exec(writer, "COMMIT")
	d.succeeds("v2", next)
	d.applied("1,2")
	d.expect(valid, "true")
}

func TestUp_RejectsIndexOnOtherTable(t *testing.T) {
	d := newDB(t)
	d.fails("v1", numbered(t, items+"CREATE TABLE other (id int); CREATE INDEX taken ON other (id);",
		"-- bot-migrate: no-transaction\nCREATE INDEX CONCURRENTLY IF NOT EXISTS taken ON items (note);"),
		"items에 유효한 인덱스 taken가 없음")
	d.applied("1")
}

func TestUp_IndexFileTakesOneStatement(t *testing.T) {
	d := newDB(t)
	d.fails("v1", numbered(t, items,
		"-- bot-migrate: no-transaction\nCREATE INDEX CONCURRENTLY IF NOT EXISTS items_note ON items (note); DROP TABLE items;"),
		"cannot insert multiple commands into a prepared statement")
	d.expect(columnExists("note"), "1")
}

func TestUp_CancelStopsServerStatement(t *testing.T) {
	d := newDB(t)
	cmd := process("up", "-dir", numbered(t, "SELECT pg_sleep(25);"))
	var out strings.Builder
	cmd.Stderr = &out
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	const sleeping = "FROM pg_stat_activity WHERE datname = current_database() AND wait_event = 'PgSleep'"
	d.eventually("SELECT count(*) = 1 " + sleeping)
	if err := cmd.Process.Signal(syscall.SIGTERM); err != nil {
		t.Fatal(err)
	}
	cmd.Wait()
	if code := cmd.ProcessState.ExitCode(); code != 1 {
		t.Errorf("종료 코드 %d", code)
	}
	if !strings.Contains(out.String(), "canceling statement due to user request (SQLSTATE 57014)") {
		t.Errorf("출력 %q", out.String())
	}
	d.expect("SELECT count(*) "+sleeping, "0")
	d.applied("")
}

func TestUp_ErrorHidesPasswordAndDetail(t *testing.T) {
	d := newDB(t)
	out := d.fails("v1", numbered(t, items+"CREATE UNIQUE INDEX items_note ON items (note);",
		"INSERT INTO items (note) VALUES ('row-value'), ('row-value');"), "(SQLSTATE 23505)")
	if strings.Contains(out, "row-value") || strings.Contains(out, "INSERT") {
		t.Errorf("행의 값이나 SQL이 출력됨: %q", out)
	}

	wrong := filepath.Join(t.TempDir(), "password")
	if err := os.WriteFile(wrong, []byte("wrong-secret"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MIGRATE_PASSWORD_FILE", wrong)
	out = d.fails("v1", numbered(t, items), "역할 "+os.Getenv("PGUSER")+" 접속 실패")
	if strings.Contains(out, "wrong-secret") || strings.Count(out, "\n") != 1 {
		t.Errorf("출력 %q", out)
	}
}
