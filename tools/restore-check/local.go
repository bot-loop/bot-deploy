package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5"
)

// localConfig는 Compose. 이 컨테이너 안에 임시 Postgres를 띄움
type localConfig struct {
	Command     string `json:"command"`     // 복구 스크립트(tools/restore-check/postgres.sh)
	Socket      string `json:"socket"`      // 임시 Postgres의 유닉스 소켓 폴더. TCP는 열지 않음
	State       string `json:"state"`       // 결과를 두는 폴더
	MetricsFile string `json:"metricsFile"` // node-exporter가 읽는 파일
}

type local struct{ conf localConfig }

func (l *local) script(ctx context.Context, args ...string) error {
	cmd := exec.CommandContext(ctx, l.conf.Command, args...)
	cmd.Stdout, cmd.Stderr = os.Stderr, os.Stderr
	// 취소하면 pgbackrest 같은 자식까지 멈춤
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM) }
	cmd.WaitDelay = 30 * time.Second
	if err := cmd.Run(); err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() == 75 {
			return errBusy
		}
		return fmt.Errorf("%s %s: %w", filepath.Base(l.conf.Command), args[0], err)
	}
	return nil
}

func (l *local) restore(ctx context.Context, name string, target *time.Time) error {
	at := ""
	if target != nil {
		at = target.UTC().Format("2006-01-02 15:04:05.999999") + "+00"
	}
	return l.script(ctx, "restore", name, at)
}

// open은 스크립트가 쓴 접속 규칙으로 소켓의 peer 인증을 거침.
// 앱 DB에는 그 클러스터의 앱 역할로 접속함. superuser는 앱 역할이 읽지 못하는 ops.heartbeat에만 씀
func (l *local) open(ctx context.Context, name, db string) (*pgx.Conn, error) {
	user := name
	if db == "postgres" {
		user = superuser
	}
	return openDB(ctx, fmt.Sprintf("host=%s dbname=%s user=%s", l.conf.Socket, db, user), "")
}

func (l *local) clean(ctx context.Context, name string) error { return l.script(ctx, "clean", name) }

func (l *local) load(_ context.Context, name string) (s state, err error) {
	b, err := os.ReadFile(filepath.Join(l.conf.State, name+".json"))
	if errors.Is(err, fs.ErrNotExist) {
		return s, nil
	}
	if err != nil {
		return s, err
	}
	if err := json.Unmarshal(b, &s); err != nil {
		return s, fmt.Errorf("%s 결과 파일: %w", name, err)
	}
	return s, nil
}

func (l *local) save(_ context.Context, name string, s state) error {
	b, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	return replaceFile(filepath.Join(l.conf.State, name+".json"), b)
}

func (l *local) publish(text string) error { return replaceFile(l.conf.MetricsFile, []byte(text)) }

// replaceFile은 읽는 쪽이 쓰다 만 파일을 보지 않게 이름만 바꿈
func replaceFile(path string, b []byte) error {
	next := path + ".new"
	if err := os.WriteFile(next, b, 0o644); err != nil {
		return err
	}
	return os.Rename(next, path)
}
