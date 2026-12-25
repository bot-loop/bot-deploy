// flow는 tests/temporal.sh가 Temporal의 진행을 재는 워커 겸 클라이언트다.
// 쉬지 않는 워크플로 넷과 1초마다 새로 시작하는 짧은 워크플로를 돌리고
// 표준 출력에 <시각 ms> <흐름> ok|fail <설명>을 한 줄씩 남긴다.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/log"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
)

const (
	queue       = "flow"
	steadyFlows = 4
	// 짧은 워크플로의 흐름 이름
	runs = "runs"
)

func main() {
	address := flag.String("address", "", "Temporal frontend 주소")
	serverName := flag.String("server-name", "", "frontend 인증서의 이름")
	tlsDir := flag.String("tls", "", "tls.crt, tls.key, ca.crt가 있는 폴더")
	namespace := flag.String("namespace", "", "이미 있는 네임스페이스")
	length := flag.Duration("for", 0, "이 시간 뒤에 끝냄. 0이면 신호를 받을 때까지")
	flag.Parse()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if *length > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, *length)
		defer cancel()
	}
	if err := run(ctx, *address, *serverName, *tlsDir, *namespace); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context, address, serverName, tlsDir, namespace string) error {
	tlsConfig, err := loadTLS(tlsDir, serverName)
	if err != nil {
		return err
	}
	c, err := client.DialContext(ctx, client.Options{
		HostPort: address, Namespace: namespace, ConnectionOptions: client.ConnectionOptions{TLS: tlsConfig},
		// SDK의 기본 로거는 표준 출력에 써서 기록과 섞임
		Logger: log.NewStructuredLogger(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelWarn}))),
	})
	if err != nil {
		return err
	}
	defer c.Close()

	w := worker.New(c, queue, worker.Options{})
	w.RegisterWorkflow(steady)
	w.RegisterWorkflow(short)
	w.RegisterActivityWithOptions(tick, activity.RegisterOptions{Name: "tick"})
	if err := w.Start(); err != nil {
		return err
	}
	defer w.Stop()

	for i := range steadyFlows {
		id := fmt.Sprintf("steady-%d", i+1)
		if _, err := c.ExecuteWorkflow(ctx, client.StartWorkflowOptions{ID: id, TaskQueue: queue}, steady, id); err != nil {
			return fmt.Errorf("%s 시작: %w", id, err)
		}
	}
	var started sync.WaitGroup
	defer started.Wait()
	every := time.NewTicker(time.Second)
	defer every.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-every.C:
		}
		started.Go(func() {
			// 시작한 것은 끝까지 봄. 신호를 받은 뒤에도 기다림
			runCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Minute)
			defer cancel()
			begin := time.Now()
			handle, err := c.ExecuteWorkflow(runCtx, client.StartWorkflowOptions{TaskQueue: queue}, short)
			if err == nil {
				err = handle.Get(runCtx, nil)
			}
			if err != nil {
				record(runs, "fail", err.Error())
				return
			}
			record(runs, "ok", time.Since(begin).Round(time.Millisecond).String())
		})
	}
}

// steady는 액티비티와 타이머를 번갈아 돌리고 히스토리가 길어지기 전에 새 실행으로 넘긴다.
func steady(ctx workflow.Context, id string) error {
	ctx = withTimeout(ctx)
	for range 100 {
		if err := workflow.ExecuteActivity(ctx, "tick", id).Get(ctx, nil); err != nil {
			return err
		}
		if err := workflow.Sleep(ctx, 200*time.Millisecond); err != nil {
			return err
		}
	}
	return workflow.NewContinueAsNewError(ctx, steady, id)
}

func short(ctx workflow.Context) error {
	ctx = withTimeout(ctx)
	for range 3 {
		if err := workflow.ExecuteActivity(ctx, "tick", "").Get(ctx, nil); err != nil {
			return err
		}
	}
	return nil
}

func withTimeout(ctx workflow.Context) workflow.Context {
	return workflow.WithActivityOptions(ctx, workflow.ActivityOptions{StartToCloseTimeout: 10 * time.Second})
}

func tick(_ context.Context, flow string) error {
	if flow != "" {
		record(flow, "ok", "")
	}
	return nil
}

func record(flow, result, detail string) {
	fmt.Printf("%d %s %s %s\n", time.Now().UnixMilli(), flow, result, detail)
}

func loadTLS(dir, serverName string) (*tls.Config, error) {
	cert, err := tls.LoadX509KeyPair(filepath.Join(dir, "tls.crt"), filepath.Join(dir, "tls.key"))
	if err != nil {
		return nil, err
	}
	ca, err := os.ReadFile(filepath.Join(dir, "ca.crt"))
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		return nil, errors.New("ca.crt에 인증서가 없음")
	}
	return &tls.Config{Certificates: []tls.Certificate{cert}, RootCAs: pool, ServerName: serverName}, nil
}
