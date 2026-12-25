// monitor는 tests/temporal-monitor.sh가 경보를 울리는 데 쓰는 워커 겸 클라이언트다.
// 큐 하나를 받으며 SDK 지표를 :9090/metrics에 내고, -load를 주면 성공, 실패, 시간 초과로 끝나는 워크플로를 계속 시작한다.
// 지표 설정은 docs/design/temporal.md 「워커가 맞출 것」의 예시이기도 하다.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"flag"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/uber-go/tally/v4"
	"github.com/uber-go/tally/v4/prometheus"
	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/client"
	sdktally "go.temporal.io/sdk/contrib/tally"
	"go.temporal.io/sdk/temporal"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
)

func main() {
	address := flag.String("address", "", "Temporal frontend 주소")
	serverName := flag.String("server-name", "", "frontend 인증서의 이름")
	tlsDir := flag.String("tls", "", "워커의 tls.crt, tls.key, ca.crt가 있는 폴더")
	starterTLS := flag.String("starter-tls", "", "워크플로를 시작하는 쪽의 인증서 폴더")
	namespace := flag.String("namespace", "", "이미 있는 네임스페이스")
	queue := flag.String("queue", "", "이 워커가 받을 큐")
	load := flag.Bool("load", false, "이 큐에 워크플로를 계속 시작")
	abandon := flag.String("abandon", "", "받는 워커 없이 워크플로 3개를 남길 큐")
	flag.Parse()
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, *address, *serverName, *tlsDir, *starterTLS, *namespace, *queue, *abandon, *load); err != nil {
		log.Fatal(err)
	}
}

func run(ctx context.Context, address, serverName, tlsDir, starterTLS, namespace, queue, abandon string, load bool) error {
	tlsConfig, err := loadTLS(tlsDir, serverName)
	if err != nil {
		return err
	}
	metrics, err := metricsHandler("0.0.0.0:9090")
	if err != nil {
		return err
	}
	c, err := client.DialContext(ctx, client.Options{
		HostPort: address, Namespace: namespace, MetricsHandler: metrics,
		ConnectionOptions: client.ConnectionOptions{TLS: tlsConfig},
	})
	if err != nil {
		return err
	}
	defer c.Close()
	// 서버의 역할이 나뉘어 있어 시작은 다른 인증서로 함. SDK 지표는 워커의 것만 냄
	starterConfig, err := loadTLS(starterTLS, serverName)
	if err != nil {
		return err
	}
	starter, err := client.DialContext(ctx, client.Options{
		HostPort: address, Namespace: namespace, ConnectionOptions: client.ConnectionOptions{TLS: starterConfig},
	})
	if err != nil {
		return err
	}
	defer starter.Close()

	w := worker.New(c, queue, worker.Options{})
	w.RegisterWorkflowWithOptions(flow, workflow.RegisterOptions{Name: "flow"})
	w.RegisterActivityWithOptions(work, activity.RegisterOptions{Name: "work"})
	if err := w.Start(); err != nil {
		return err
	}
	defer w.Stop()

	if abandon != "" {
		for range 3 {
			if _, err := starter.ExecuteWorkflow(ctx, client.StartWorkflowOptions{TaskQueue: abandon}, "flow", "ok"); err != nil {
				return err
			}
		}
	}
	every := time.NewTicker(time.Second)
	defer every.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-every.C:
		}
		if !load {
			continue
		}
		for _, kind := range []string{"ok", "fail", "hang"} {
			startCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			options := client.StartWorkflowOptions{TaskQueue: queue, WorkflowExecutionTimeout: 10 * time.Second}
			// 테스트가 DB를 멈추면 시작 요청이 실패함. 그 오류가 경보의 대상이라 계속 보냄
			if _, err := starter.ExecuteWorkflow(startCtx, options, "flow", kind); err != nil {
				log.Printf("시작 실패: %v", err)
			}
			cancel()
		}
	}
}

func flow(ctx workflow.Context, kind string) error {
	if kind == "hang" {
		return workflow.Sleep(ctx, time.Hour)
	}
	ctx = workflow.WithActivityOptions(ctx, workflow.ActivityOptions{
		StartToCloseTimeout: 5 * time.Second, RetryPolicy: &temporal.RetryPolicy{MaximumAttempts: 1},
		// 기본값은 같은 워커가 큐를 거치지 않고 바로 실행해 서버의 스케줄 대기 지표에 남지 않음
		DisableEagerExecution: true,
	})
	return workflow.ExecuteActivity(ctx, "work", kind).Get(ctx, nil)
}

func work(_ context.Context, kind string) error {
	if kind == "fail" {
		return errors.New("테스트가 낸 실패")
	}
	return nil
}

// metricsHandler는 이름을 Prometheus 관례(_total, _seconds)로 맞추고 라벨 값의 -를 그대로 둔다.
// SDK의 PrometheusSanitizeOptions는 -를 _로 바꿔 큐 이름이 봇 그룹 이름과 달라진다.
func metricsHandler(address string) (client.MetricsHandler, error) {
	reporter, err := prometheus.Configuration{ListenAddress: address, TimerType: "histogram"}.NewReporter(
		prometheus.ConfigurationOptions{OnError: func(err error) { log.Printf("지표 등록: %v", err) }})
	if err != nil {
		return nil, err
	}
	sanitize := sdktally.PrometheusSanitizeOptions
	sanitize.ValueCharacters.Characters = []rune{'_', '-'}
	scope, _ := tally.NewRootScope(tally.ScopeOptions{
		CachedReporter: reporter, Separator: prometheus.DefaultSeparator, SanitizeOptions: &sanitize,
	}, time.Second)
	return sdktally.NewMetricsHandler(sdktally.NewPrometheusNamingScope(scope)), nil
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
