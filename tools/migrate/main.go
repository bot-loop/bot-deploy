// migrate는 서비스 이미지의 migrations/를 DB에 적용함. 계약은 docs/design/tasks/dp-migrate.md
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
)

const usage = `사용법:
  bot-migrate install <폴더>
  bot-migrate up [-dir /migrations]`

// usageError는 잘못된 인자와 빠진 환경 변수. 종료 코드 2
type usageError struct{ text string }

func (e usageError) Error() string { return e.text }

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	os.Exit(run(ctx, os.Args[1:], os.Stderr))
}

func run(ctx context.Context, args []string, stderr io.Writer) int {
	err := command(ctx, args, stderr)
	if err == nil {
		return 0
	}
	fmt.Fprintln(stderr, err)
	if errors.As(err, new(usageError)) {
		return 2
	}
	return 1
}

func command(ctx context.Context, args []string, stderr io.Writer) error {
	if len(args) == 0 {
		return usageError{usage}
	}
	switch args[0] {
	case "install":
		if len(args) != 2 {
			return usageError{usage}
		}
		return install(args[1])
	case "up":
		flags := flag.NewFlagSet("up", flag.ContinueOnError)
		flags.SetOutput(io.Discard)
		dir := flags.String("dir", "/migrations", "")
		if err := flags.Parse(args[1:]); err != nil || flags.NArg() > 0 {
			return usageError{usage}
		}
		c, err := readConfig()
		if err != nil {
			return err
		}
		files, err := load(*dir)
		if err != nil {
			return err
		}
		return up(ctx, c, files, stderr)
	}
	return usageError{usage}
}

// install은 자기 실행 파일을 dir/bot-migrate로 복사함. 실행 중인 파일에는 쓸 수 없어 이름을 바꿔 교체함
func install(dir string) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	src, err := os.Open(self)
	if err != nil {
		return err
	}
	defer src.Close()
	tmp, err := os.CreateTemp(dir, ".bot-migrate-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = io.Copy(tmp, src)
	if err := errors.Join(err, tmp.Chmod(0o555), tmp.Close()); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), filepath.Join(dir, "bot-migrate"))
}
