// restore-check는 원격 백업을 매주 새 인스턴스에 복구해 확인하고 결과를 지표로 냄.
// 설명은 docs/design/postgres.md 「복구 리허설」
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"syscall"
	"time"
)

const usage = `사용법:
  restore-check install <폴더>                       실행 파일을 폴더에 복사함
  restore-check serve [-config <파일>]               매주 정한 시각에 모든 클러스터를 리허설함
  restore-check run [-config <파일>] -cluster <이름> [-at <시각>]
                                                     지금 한 번. -at을 주면 그 시각으로 복구하고 결과를 기록하지 않음`

const defaultConfig = "/etc/restore-check/config.json"

type cluster struct {
	Name      string   `json:"name"`
	Host      string   `json:"host"`      // 운영 DB의 쓰기 주소. 읽기만 함
	Databases []string `json:"databases"` // 복구한 뒤 열어 볼 DB
	Secrets   string   `json:"secrets"`   // password와 ca.crt가 든 폴더
}

type config struct {
	// UTC. 백업이 끝난 뒤
	Weekday  time.Weekday `json:"weekday"`
	Hour     int          `json:"hour"`
	Timeout  duration     `json:"timeout"` // 클러스터 하나의 상한
	Clusters []cluster    `json:"clusters"`
	// 둘 가운데 하나
	Kube  *kubeConfig  `json:"kube"`
	Local *localConfig `json:"local"`
}

type duration struct{ time.Duration }

func (d *duration) UnmarshalText(b []byte) (err error) {
	d.Duration, err = time.ParseDuration(string(b))
	return err
}

func readConfig(path string) (c config, err error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return c, err
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&c); err != nil {
		return c, fmt.Errorf("%s: %w", path, err)
	}
	switch {
	case (c.Kube == nil) == (c.Local == nil):
		return c, fmt.Errorf("%s: kube와 local 가운데 하나만 적음", path)
	case c.Weekday < time.Sunday || c.Weekday > time.Saturday || c.Hour < 0 || c.Hour > 23:
		return c, fmt.Errorf("%s: weekday는 0~6, hour는 0~23", path)
	case c.Timeout.Duration <= 0 || len(c.Clusters) == 0:
		return c, fmt.Errorf("%s: timeout이나 clusters가 없음", path)
	}
	for _, one := range c.Clusters {
		if one.Name == "" || one.Host == "" || one.Secrets == "" || len(one.Databases) == 0 {
			return c, fmt.Errorf("%s: 클러스터 %q에 빈 값이 있음", path, one.Name)
		}
	}
	return c, nil
}

// usageError는 잘못된 인자. 종료 코드 2
type usageError struct{ text string }

func (e usageError) Error() string { return e.text }

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	os.Exit(run(ctx, os.Args[1:], os.Stdout, os.Stderr))
}

func run(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	err := command(ctx, args, stdout, stderr)
	if err == nil {
		return 0
	}
	fmt.Fprintln(stderr, err)
	if errors.As(err, new(usageError)) {
		return 2
	}
	return 1
}

func command(ctx context.Context, args []string, stdout, stderr io.Writer) error {
	if len(args) == 0 {
		return usageError{usage}
	}
	name, args := args[0], args[1:]
	if name == "install" {
		if len(args) != 1 {
			return usageError{usage}
		}
		return install(args[0])
	}
	if name != "serve" && name != "run" {
		return usageError{usage}
	}
	flags := flag.NewFlagSet(name, flag.ContinueOnError)
	flags.SetOutput(stderr)
	path := flags.String("config", defaultConfig, "설정 파일")
	var only, at string
	if name == "run" {
		flags.StringVar(&only, "cluster", "", "클러스터 이름(runtime 등)")
		flags.StringVar(&at, "at", "", "복구할 시각. 예: 2026-12-23T09:41:00+09:00")
	}
	if err := flags.Parse(args); err != nil {
		return usageError{usage}
	}
	if flags.NArg() > 0 {
		return usageError{usage}
	}
	conf, err := readConfig(*path)
	if err != nil {
		return usageError{err.Error()}
	}
	a := &app{conf: conf}
	if conf.Kube != nil {
		k, err := newKube(*conf.Kube)
		if err != nil {
			return err
		}
		a.restorer, a.store, a.publish = k, k, k.publish
	} else {
		l := &local{*conf.Local}
		a.restorer, a.store, a.publish = l, l, l.publish
	}
	if name == "serve" {
		return a.serve(ctx)
	}
	i := slices.IndexFunc(conf.Clusters, func(c cluster) bool { return c.Name == only })
	if i < 0 {
		return usageError{fmt.Sprintf("모르는 클러스터: %q", only)}
	}
	var target *time.Time
	if at != "" {
		t, err := time.Parse(time.RFC3339, at)
		if err != nil || t.After(time.Now()) {
			return usageError{"-at은 시간대가 붙은 지난 시각. 예: 2026-12-23T09:41:00+09:00"}
		}
		target = &t
	}
	return a.once(ctx, conf.Clusters[i], target, stdout)
}

// once는 사람이 실행한 리허설. 결과를 JSON으로 냄
func (a *app) once(ctx context.Context, c cluster, target *time.Time, stdout io.Writer) error {
	var res result
	var err error
	if target == nil {
		res, err = a.record(ctx, c)
	} else {
		res, err = rehearse(ctx, a.restorer, c, target, a.conf.Timeout.Duration)
	}
	if err != nil {
		return err
	}
	enc := json.NewEncoder(stdout)
	enc.SetIndent("", "  ")
	if err := enc.Encode(res); err != nil {
		return err
	}
	if !res.OK {
		return errors.New("리허설 실패")
	}
	return nil
}

// install은 다른 이미지에서 실행할 수 있게 자기 실행 파일을 복사함
func install(dir string) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	in, err := os.Open(self)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.CreateTemp(dir, ".restore-check-")
	if err != nil {
		return err
	}
	defer os.Remove(out.Name())
	_, err = io.Copy(out, in)
	if err = errors.Join(err, out.Chmod(0o555), out.Close()); err != nil {
		return err
	}
	return os.Rename(out.Name(), filepath.Join(dir, "restore-check"))
}

func init() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stderr, nil)))
}
