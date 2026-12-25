// flow는 tests/temporal.sh가 Temporal의 진행을 재는 워커 겸 클라이언트다.
// 서버의 역할이 나뉘어 있어 워커와 시작하는 쪽이 다른 인증서로 접속한다.
// 쉬지 않는 워크플로 넷과 1초마다 새로 시작하는 짧은 워크플로를 돌리고
// 표준 출력에 <시각 ms> <흐름> start|ok|retry|fail <설명>을 한 줄씩 남긴다.
// runs의 ok는 설명에 첫 시작 요청부터 완료까지 걸린 ms를 적는다.
// -across를 주면 신호 finish를 받을 때까지 도는 워크플로 across도 하나 시작한다. 업그레이드를 걸치는 실행을 보는 데 쓴다.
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
	"strconv"
	"sync"
	"syscall"
	"time"

	"go.temporal.io/api/enums/v1"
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
	// 신호를 받아야 끝나는 워크플로의 ID이자 흐름 이름
	acrossID = "across"
)

func main() {
	address := flag.String("address", "", "Temporal frontend 주소")
	serverName := flag.String("server-name", "", "frontend 인증서의 이름")
	tlsDir := flag.String("tls", "", "워커의 tls.crt, tls.key, ca.crt가 있는 폴더")
	starterTLS := flag.String("starter-tls", "", "워크플로를 시작하고 기다리는 쪽의 인증서 폴더")
	namespace := flag.String("namespace", "", "이미 있는 네임스페이스")
	length := flag.Duration("for", 0, "이 시간 뒤에 끝냄. 0이면 신호를 받을 때까지")
	withAcross := flag.Bool("across", false, "신호 finish를 받을 때까지 도는 워크플로를 하나 더 시작함")
	flag.Parse()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if *length > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, *length)
		defer cancel()
	}
	if err := run(ctx, *address, *serverName, *tlsDir, *starterTLS, *namespace, *withAcross); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context, address, serverName, tlsDir, starterTLS, namespace string, withAcross bool) error {
	bot, err := dial(ctx, address, serverName, tlsDir, namespace)
	if err != nil {
		return err
	}
	defer bot.Close()
	starter, err := dial(ctx, address, serverName, starterTLS, namespace)
	if err != nil {
		return err
	}
	defer starter.Close()

	w := worker.New(bot, queue, worker.Options{})
	w.RegisterWorkflow(steady)
	w.RegisterWorkflow(short)
	w.RegisterWorkflow(across)
	w.RegisterActivityWithOptions(tick, activity.RegisterOptions{Name: "tick"})
	if err := w.Start(); err != nil {
		return err
	}
	defer w.Stop()

	for i := range steadyFlows {
		id := fmt.Sprintf("steady-%d", i+1)
		if _, err := starter.ExecuteWorkflow(ctx, client.StartWorkflowOptions{ID: id, TaskQueue: queue}, steady, id); err != nil {
			return fmt.Errorf("%s 시작: %w", id, err)
		}
	}
	if withAcross {
		if _, err := starter.ExecuteWorkflow(ctx, client.StartWorkflowOptions{ID: acrossID, TaskQueue: queue}, across); err != nil {
			return fmt.Errorf("%s 시작: %w", acrossID, err)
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
			record(runs, "start", "")
			if err := startAndWait(runCtx, starter, fmt.Sprintf("short-%d", begin.UnixNano())); err != nil {
				record(runs, "fail", err.Error())
				return
			}
			record(runs, "ok", strconv.FormatInt(time.Since(begin).Milliseconds(), 10))
		})
	}
}

// startAndWait는 시작 요청이 실패하면 같은 ID로 다시 보낸다. 앞 요청이 이미 시작했으면 그 실행을 이어 기다린다.
func startAndWait(ctx context.Context, c client.Client, id string) error {
	options := client.StartWorkflowOptions{
		ID: id, TaskQueue: queue, WorkflowIDReusePolicy: enums.WORKFLOW_ID_REUSE_POLICY_REJECT_DUPLICATE,
	}
	for {
		handle, err := c.ExecuteWorkflow(ctx, options, short)
		if err == nil {
			return handle.Get(ctx, nil)
		}
		if ctx.Err() != nil {
			return err
		}
		record(runs, "retry", err.Error())
		time.Sleep(time.Second)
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

// across는 신호를 받을 때까지 1초마다 액티비티를 돌리고 돌린 횟수를 결과로 낸다.
func across(ctx workflow.Context) (int, error) {
	ctx = withTimeout(ctx)
	finish := workflow.GetSignalChannel(ctx, "finish")
	for n := 1; ; n++ {
		if err := workflow.ExecuteActivity(ctx, "tick", acrossID).Get(ctx, nil); err != nil {
			return n, err
		}
		if signaled, _ := finish.ReceiveWithTimeout(ctx, time.Second, nil); signaled {
			return n, nil
		}
	}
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

func dial(ctx context.Context, address, serverName, tlsDir, namespace string) (client.Client, error) {
	tlsConfig, err := loadTLS(tlsDir, serverName)
	if err != nil {
		return nil, err
	}
	return client.DialContext(ctx, client.Options{
		HostPort: address, Namespace: namespace, ConnectionOptions: client.ConnectionOptions{TLS: tlsConfig},
		// SDK의 기본 로거는 표준 출력에 써서 기록과 섞임
		Logger: log.NewStructuredLogger(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelWarn}))),
	})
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
