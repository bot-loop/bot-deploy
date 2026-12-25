package main

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"log/slog"
	"math"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"go.temporal.io/api/serviceerror"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/log"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
	"google.golang.org/protobuf/types/known/durationpb"
)

const (
	name = "persistence-load"
	// ADR-0005의 가정. 실행 시작 하나와 액티비티 29개
	actionsPerExecution = 30
	// 이벤트 약 100개, 히스토리 100KB라는 산정(docs/design/infra-sizing.md)에 맞춘 액티비티 입력과 출력 크기
	payloadBytes = 1024
	// 부하를 끝낸 뒤 남은 실행을 기다리는 시간
	drain = 2 * time.Minute
)

type loadConfig struct {
	address, serverName, tlsDir, metricsURL string
	actions                                 float64
	warmup, window                          time.Duration
	shards                                  int
}

func (c loadConfig) validate() error {
	for _, v := range []struct{ name, value string }{
		{"-address", c.address}, {"-server-name", c.serverName}, {"-tls", c.tlsDir}, {"-metrics", c.metricsURL},
	} {
		if v.value == "" {
			return fmt.Errorf("%s가 비어 있음", v.name)
		}
	}
	if !(c.actions > 0) || math.IsInf(c.actions, 1) || c.warmup < 0 || c.window <= 0 {
		return errors.New("-actions와 -window는 0보다 커야 함")
	}
	return nil
}

// botRun은 봇 실행 하나를 흉내 낸다. 액티비티를 차례로 돌려 워크플로 태스크도 액티비티마다 하나씩 생긴다.
func botRun(ctx workflow.Context, data []byte) error {
	ctx = workflow.WithActivityOptions(ctx, workflow.ActivityOptions{StartToCloseTimeout: time.Minute})
	for range actionsPerExecution - 1 {
		if err := workflow.ExecuteActivity(ctx, stepActivity, data).Get(ctx, &data); err != nil {
			return err
		}
	}
	return nil
}

const stepActivity = "step"

// payload는 압축되지 않는 바이트다. 운영의 페이로드도 암호문이다.
func payload() []byte {
	b := make([]byte, payloadBytes)
	rand.Read(b)
	return b
}

func measure(ctx context.Context, cfg loadConfig) (measurement, error) {
	var m measurement
	if err := cfg.validate(); err != nil {
		return m, err
	}
	tlsConfig, err := loadTLS(cfg.tlsDir, cfg.serverName)
	if err != nil {
		return m, err
	}
	logger := log.NewStructuredLogger(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelWarn})))
	c, err := client.DialContext(ctx, client.Options{
		HostPort: cfg.address, Namespace: name, Logger: logger,
		ConnectionOptions: client.ConnectionOptions{TLS: tlsConfig},
	})
	if err != nil {
		return m, err
	}
	defer c.Close()
	shards, err := historyShards(ctx, c.WorkflowService(), cfg.shards)
	if err != nil {
		return m, err
	}
	if err := registerNamespace(ctx, c); err != nil {
		return m, err
	}

	var steps atomic.Int64
	w := worker.New(c, name, worker.Options{
		MaxConcurrentWorkflowTaskPollers: 16,
		MaxConcurrentActivityTaskPollers: 16,
		// 켜 두면 액티비티가 matching을 거치지 않아 DB 쓰기가 줄어듦. 봇은 워크플로와 액티비티의 큐가 다를 수 있음
		DisableEagerActivities: true,
	})
	w.RegisterWorkflowWithOptions(botRun, workflow.RegisterOptions{Name: name})
	w.RegisterActivityWithOptions(func(context.Context, []byte) ([]byte, error) {
		steps.Add(1)
		return payload(), nil
	}, activity.RegisterOptions{Name: stepActivity})
	if err := w.Start(); err != nil {
		return m, err
	}
	defer w.Stop()

	var started, failures atomic.Int64
	loadCtx, stopLoad := context.WithCancel(ctx)
	defer stopLoad()
	var starters sync.WaitGroup
	starters.Go(func() {
		tick := time.NewTicker(time.Duration(float64(time.Second) * actionsPerExecution / cfg.actions))
		defer tick.Stop()
		for {
			select {
			case <-loadCtx.Done():
				return
			case <-tick.C:
			}
			// 서버가 느려져도 시작 간격을 유지함. 기다리면 부하가 저절로 줄어 지연이 낮게 재짐
			starters.Go(func() {
				_, err := c.ExecuteWorkflow(ctx, client.StartWorkflowOptions{TaskQueue: name}, name, payload())
				if err != nil {
					if failures.Add(1) == 1 {
						logger.Error("실행을 시작하지 못함", "error", err)
					}
					return
				}
				started.Add(1)
			})
		}
	})

	read := func() (uptime float64, actions int64, s snapshot, err error) {
		if s, err = scrape(ctx, cfg.metricsURL); err != nil {
			return
		}
		uptime, err = readUptime()
		return uptime, started.Load() + steps.Load(), s, err
	}
	if err := sleep(ctx, cfg.warmup); err != nil {
		return m, err
	}
	start, actionsBefore, before, err := read()
	if err != nil {
		return m, err
	}
	if err := sleep(ctx, cfg.window); err != nil {
		return m, err
	}
	end, actionsAfter, after, err := read()
	if err != nil {
		return m, err
	}
	stopLoad()
	starters.Wait()

	m = measurement{
		Start: start, End: end,
		OfferedActions: cfg.actions,
		Actions:        float64(actionsAfter-actionsBefore) / (end - start),
		Started:        started.Load(),
		StartFailures:  failures.Load(),
		Pools:          after.pools,
		HistoryShards:  shards,
	}
	if m.ShardWaits, err = shardWaits(before.shardWaits, after.shardWaits); err != nil {
		return m, err
	}
	if m.Latencies, err = latencies(before.latency, after.latency); err != nil {
		return m, err
	}
	m.Completed, err = completed(ctx, c, m.Started)
	return m, err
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

// historyShards는 DB에 기록된 shard 수를 돌려주고 want와 다르면 오류를 낸다.
// 서버는 설정이 DB와 달라도 경고만 남기고 DB의 값으로 떠서 다른 shard 수를 잰 결과가 됨.
func historyShards(ctx context.Context, service workflowservice.WorkflowServiceClient, want int) (int32, error) {
	info, err := service.GetClusterInfo(ctx, &workflowservice.GetClusterInfoRequest{})
	if err != nil {
		return 0, fmt.Errorf("shard 수 조회: %w", err)
	}
	got := info.GetHistoryShardCount()
	if want != 0 && int(got) != want {
		return 0, fmt.Errorf("DB의 history shard 수가 %d. %d와 다른 DB라 부하를 걸지 않음", got, want)
	}
	return got, nil
}

// registerNamespace는 네임스페이스를 만들고 서버의 캐시에 나타날 때까지 기다린다.
func registerNamespace(ctx context.Context, c client.Client) error {
	_, err := c.WorkflowService().RegisterNamespace(ctx, &workflowservice.RegisterNamespaceRequest{
		Namespace: name, WorkflowExecutionRetentionPeriod: durationpb.New(24 * time.Hour),
	})
	if err != nil {
		return fmt.Errorf("네임스페이스 등록: %w", err)
	}
	deadline := time.Now().Add(time.Minute)
	for {
		_, err := c.CountWorkflow(ctx, &workflowservice.CountWorkflowExecutionsRequest{Namespace: name})
		var notFound *serviceerror.NamespaceNotFound
		if !errors.As(err, &notFound) || time.Now().After(deadline) {
			return err
		}
		if err := sleep(ctx, time.Second); err != nil {
			return err
		}
	}
}

// completed는 시작한 실행이 모두 끝나기를 기다리고 visibility에서 센 수를 돌려준다.
// 과부하 뒤에는 조회도 실패한다. 측정값을 버리지 않게 시간이 다 되면 마지막으로 센 수를 돌려주고 판정에 맡긴다.
func completed(ctx context.Context, c client.Client, want int64) (int64, error) {
	deadline := time.Now().Add(drain)
	var count int64
	for {
		resp, err := c.CountWorkflow(ctx, &workflowservice.CountWorkflowExecutionsRequest{
			Namespace: name, Query: "ExecutionStatus = 'Completed'",
		})
		if err == nil {
			count = resp.GetCount()
		}
		if count >= want {
			return count, nil
		}
		if time.Now().After(deadline) {
			if err != nil {
				fmt.Fprintln(os.Stderr, "끝난 실행을 세지 못함:", err)
			}
			return count, nil
		}
		if err := sleep(ctx, time.Second); err != nil {
			return 0, err
		}
	}
}

func readUptime() (float64, error) {
	b, err := os.ReadFile("/proc/uptime")
	if err != nil {
		return 0, err
	}
	first, _, _ := strings.Cut(string(b), " ")
	return strconv.ParseFloat(first, 64)
}

func sleep(ctx context.Context, d time.Duration) error {
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(d):
		return nil
	}
}
