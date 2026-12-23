package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeFiles(t *testing.T, files map[string]string) string {
	t.Helper()
	dir := t.TempDir()
	for name, content := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func rejectsLoad(t *testing.T, want string, files map[string]string) {
	t.Helper()
	_, err := load(writeFiles(t, files))
	if err == nil || !strings.Contains(err.Error(), want) {
		t.Errorf("%v: 오류 %v, 기대하는 말 %q", files, err, want)
	}
}

func TestLoad_ReadsDirectives(t *testing.T) {
	files, err := load(writeFiles(t, map[string]string{
		"0001_items.sql":    "-- 설명\nCREATE TABLE items (id int);\n",
		"0002_index.sql":    "-- bot-migrate: no-transaction\nCREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS Items_Id\n  ON app.Items (id);\n",
		"0003_no_index.sql": "\n-- bot-migrate: no-transaction\ndrop index concurrently if exists app.items_id;\n",
		"0004_drop.sql":     "-- 설명\r\n-- bot-migrate: contract after=0001\r\nDROP TABLE items;\r\n",
	}))
	if err != nil {
		t.Fatal(err)
	}
	if len(files) != 4 {
		t.Fatalf("파일 %d개", len(files))
	}
	if f := files[0]; f.version != 1 || f.after != 0 || f.index != nil {
		t.Errorf("0001: %+v", f)
	}
	if f := files[1]; f.index == nil || *f.index != (indexFile{"app.items", "items_id"}) {
		t.Errorf("0002: %+v", f.index)
	}
	if f := files[2]; f.index == nil || *f.index != (indexFile{}) {
		t.Errorf("0003: %+v", f.index)
	}
	if f := files[3]; f.after != 1 || f.index != nil {
		t.Errorf("0004: %+v", f)
	}
}

func TestLoad_RejectsEmptyDir(t *testing.T) {
	rejectsLoad(t, "마이그레이션 파일이 없음", nil)
}

func TestLoad_RejectsBadName(t *testing.T) {
	for _, name := range []string{"1_a.sql", "0001-a.sql", "0001_A.sql", "0001_a.SQL", "0001_a.sql.bak", "README.md"} {
		rejectsLoad(t, "파일 이름이 NNNN_이름.sql이 아님", map[string]string{name: "SELECT 1"})
	}
}

func TestLoad_RejectsGap(t *testing.T) {
	const want = "번호가 이어지지 않음"
	rejectsLoad(t, want, map[string]string{"0002_a.sql": "SELECT 1"})
	rejectsLoad(t, want, map[string]string{"0001_a.sql": "SELECT 1", "0003_b.sql": "SELECT 1"})
	rejectsLoad(t, want, map[string]string{"0001_a.sql": "SELECT 1", "0001_b.sql": "SELECT 1"})
}

// second는 둘째 파일이 든 폴더
func second(sql string) map[string]string {
	return map[string]string{"0001_a.sql": "SELECT 1", "0002_b.sql": sql}
}

func TestLoad_RejectsUnknownDirective(t *testing.T) {
	for _, line := range []string{
		"-- bot-migrate: contract",
		"-- bot-migrate: contract after=1",
		"-- bot-migrate: no-transactions",
		"--bot-migrate: contract after=0001",
		"-- Bot-Migrate contract after=0001",
	} {
		rejectsLoad(t, "모르는 지시문", second(line+"\nSELECT 1"))
	}
	rejectsLoad(t, "지시문이 둘 이상임",
		second("-- bot-migrate: contract after=0001\n-- bot-migrate: no-transaction\nSELECT 1"))
}

func TestLoad_RejectsBadAfter(t *testing.T) {
	for _, after := range []string{"0000", "0002", "0003"} {
		rejectsLoad(t, "자기보다 앞 번호가 아님", second("-- bot-migrate: contract after="+after+"\nSELECT 1"))
	}
}

func TestLoad_RejectsTimeoutSetting(t *testing.T) {
	for _, sql := range []string{
		"SET lock_timeout = 0;",
		"set local Statement_Timeout to '1h';",
		"SELECT 1;\nSELECT set_config('lock_timeout', '0', false);",
	} {
		rejectsLoad(t, "시간 상한을 바꿀 수 없음", map[string]string{"0001_a.sql": sql})
	}
}

func TestLoad_RejectsOtherNoTransaction(t *testing.T) {
	for _, sql := range []string{
		"",
		"DROP TABLE a;",
		"CREATE INDEX a_id ON a (id);",
		"CREATE INDEX CONCURRENTLY a_id ON a (id);",
		"CREATE INDEX CONCURRENTLY IF NOT EXISTS ON a (id);",
		"DROP INDEX CONCURRENTLY a_id;",
		"DROP INDEX CONCURRENTLY IF EXISTS a_id; DROP TABLE a;",
	} {
		rejectsLoad(t, "no-transaction 파일은", second("-- bot-migrate: no-transaction\n"+sql))
	}
}
