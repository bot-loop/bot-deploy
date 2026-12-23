package main

import (
	"context"
	"encoding/pem"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// 테스트 실행 파일을 도구로 실행하면 신호 처리와 install까지 실제 프로세스로 확인할 수 있음
func TestMain(m *testing.M) {
	if os.Getenv("BOT_MIGRATE_TEST_MAIN") != "" {
		main()
	}
	os.Exit(m.Run())
}

func process(args ...string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], args...)
	cmd.Env = append(os.Environ(), "BOT_MIGRATE_TEST_MAIN=1")
	return cmd
}

// call은 명령을 실행하고 종료 코드와 로그를 돌려줌
func call(ctx context.Context, args ...string) (int, string) {
	var out strings.Builder
	return run(ctx, args, &out), out.String()
}

func setEnv(t *testing.T) {
	t.Helper()
	password := filepath.Join(t.TempDir(), "password")
	if err := os.WriteFile(password, []byte("pw-file-value\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewTLSServer(nil)
	server.Close()
	ca := filepath.Join(t.TempDir(), "ca.crt")
	cert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})
	if err := os.WriteFile(ca, cert, 0o600); err != nil {
		t.Fatal(err)
	}
	for key, value := range map[string]string{
		"MIGRATE_SERVICE": "example", "MIGRATE_RELEASE": "example:v1", "MIGRATE_PASSWORD_FILE": password,
		"PGHOST": "db.example", "PGPORT": "5432", "PGDATABASE": "runtime", "PGUSER": "runtime",
		"PGSSLMODE": "verify-full", "PGSSLROOTCERT": ca,
	} {
		t.Setenv(key, value)
	}
}

func TestRun_RejectsBadArguments(t *testing.T) {
	for _, args := range [][]string{
		nil, {"down"}, {"install"}, {"install", "a", "b"}, {"up", "extra"}, {"up", "-lock", "0"},
	} {
		if code, out := call(t.Context(), args...); code != 2 || !strings.Contains(out, "사용법") {
			t.Errorf("%q: 종료 코드 %d, 출력 %q", args, code, out)
		}
	}
}

func TestUp_RequiresEnvironment(t *testing.T) {
	setEnv(t)
	if len(requiredEnv) != 9 {
		t.Fatalf("환경 변수 %d개", len(requiredEnv))
	}
	for _, key := range requiredEnv {
		t.Run(key, func(t *testing.T) {
			t.Setenv(key, "")
			if code, out := call(t.Context(), "up"); code != 2 || out != key+"가 비어 있음\n" {
				t.Errorf("종료 코드 %d, 출력 %q", code, out)
			}
		})
	}
}

func TestUp_RejectsUnverifiedTLS(t *testing.T) {
	setEnv(t)
	for _, mode := range []string{"disable", "allow", "prefer", "require", "verify-ca"} {
		t.Run(mode, func(t *testing.T) {
			t.Setenv("PGSSLMODE", mode)
			if code, out := call(t.Context(), "up"); code != 2 || out != "PGSSLMODE는 verify-full만 됨: "+mode+"\n" {
				t.Errorf("종료 코드 %d, 출력 %q", code, out)
			}
		})
	}
}

func TestReadConfig_IgnoresOtherSettings(t *testing.T) {
	setEnv(t)
	t.Setenv("PGPASSWORD", "pw-env-value")
	t.Setenv("PGOPTIONS", "-c lock_timeout=0")
	c, err := readConfig()
	if err != nil {
		t.Fatal(err)
	}
	if c.conn.Password != "pw-file-value" {
		t.Error("비밀번호 파일의 값이 아님")
	}
	if _, ok := c.conn.RuntimeParams["options"]; ok || c.conn.RuntimeParams["lock_timeout"] != "5s" {
		t.Errorf("세션 설정 %v", c.conn.RuntimeParams)
	}
}

func TestReadConfig_RejectsEmptyPassword(t *testing.T) {
	setEnv(t)
	t.Setenv("PGPASSWORD", "pw-env-value")
	if err := os.WriteFile(os.Getenv("MIGRATE_PASSWORD_FILE"), []byte("\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := readConfig(); err == nil || !strings.Contains(err.Error(), "비밀번호 파일이 비어 있음") {
		t.Errorf("오류 %v", err)
	}
}

func TestInstall_ReplacesRunningBinary(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "bot-migrate")
	sleep, err := exec.LookPath("sleep")
	if err != nil {
		t.Fatal(err)
	}
	content, err := os.ReadFile(sleep)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(target, content, 0o555); err != nil {
		t.Fatal(err)
	}
	running := exec.Command(target, "60")
	if err := running.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		running.Process.Kill()
		running.Wait()
	}()

	if out, err := process("install", dir).CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	got, err := os.ReadFile(target)
	if err != nil {
		t.Fatal(err)
	}
	want, err := os.ReadFile(os.Args[0])
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(want) {
		t.Error("실행 파일이 바뀌지 않음")
	}
	info, err := os.Stat(target)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode() != 0o555 {
		t.Errorf("권한 %v", info.Mode())
	}
	if entries, err := os.ReadDir(dir); err != nil || len(entries) != 1 {
		t.Errorf("폴더에 남은 파일 %v, 오류 %v", entries, err)
	}
}
