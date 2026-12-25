// persistence는 Temporal에 봇 실행과 비슷한 부하를 걸고 persistence 지연과 DB CPU로 ADR-0005의 문턱을 판정한다.
// load는 서버와 같은 네트워크의 컨테이너에서 돌고, report는 run.sh가 호스트에서 부른다.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, os.Args[1:], os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string, out io.Writer) error {
	if len(args) == 0 {
		return errors.New("사용법: persistence load|report [플래그]")
	}
	switch args[0] {
	case "load":
		var cfg loadConfig
		fs := flag.NewFlagSet("load", flag.ContinueOnError)
		fs.StringVar(&cfg.address, "address", "", "Temporal frontend 주소")
		fs.StringVar(&cfg.serverName, "server-name", "", "frontend 인증서의 이름")
		fs.StringVar(&cfg.tlsDir, "tls", "", "tls.crt, tls.key, ca.crt가 있는 폴더")
		fs.StringVar(&cfg.metricsURL, "metrics", "", "Temporal 서버의 Prometheus 지표 주소")
		fs.Float64Var(&cfg.actions, "actions", 0, "초당 시작할 액션 수")
		fs.DurationVar(&cfg.warmup, "warmup", 0, "측정 전에 부하만 거는 시간")
		fs.DurationVar(&cfg.window, "window", 0, "측정 시간")
		fs.IntVar(&cfg.shards, "shards", 0, "DB의 history shard 수. 다르면 부하를 걸지 않음. 0이면 확인하지 않음")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		m, err := measure(ctx, cfg)
		if err != nil {
			return err
		}
		return json.NewEncoder(out).Encode(m)
	case "report":
		var holds []string
		fs := flag.NewFlagSet("report", flag.ContinueOnError)
		file := fs.String("measurement", "", "load의 출력")
		cpuFile := fs.String("cpu", "", "한 줄에 <가동 시간 초> <누적 CPU 마이크로초>")
		cpus := fs.Float64("cpus", 0, "DB 컨테이너의 CPU 상한")
		summaryFile := fs.String("summary", "", "판정을 JSON으로 남길 파일")
		fs.Func("hold", "판정을 보류하는 이유. 여러 번 줄 수 있음", func(s string) error {
			holds = append(holds, s)
			return nil
		})
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		return report(out, *file, *cpuFile, *summaryFile, *cpus, holds)
	default:
		return fmt.Errorf("모르는 명령: %s", args[0])
	}
}

// measurement는 측정 구간 하나의 결과다.
type measurement struct {
	// 컨테이너들이 같이 쓰는 커널의 가동 시간(초). CPU 표본과 맞춘다
	Start          float64   `json:"start"`
	End            float64   `json:"end"`
	OfferedActions float64   `json:"offered_actions_per_second"`
	Actions        float64   `json:"actions_per_second"`
	Started        int64     `json:"executions_started"`
	StartFailures  int64     `json:"start_failures"`
	Completed      int64     `json:"executions_completed"`
	Latencies      []latency `json:"latencies"`
	Pools          []pool    `json:"pools_at_end"`
	// DB에 기록된 값. 서버 설정과 다르면 서버는 이 값을 씀
	HistoryShards int32       `json:"history_shards"`
	ShardWaits    []shardWait `json:"shard_waits"`
}

func (m measurement) window() time.Duration {
	return time.Duration((m.End - m.Start) * float64(time.Second))
}

// latency는 persistence 작업 하나의 지연이다.
type latency struct {
	Store     string  `json:"store"`
	Operation string  `json:"operation"`
	Count     float64 `json:"count"`
	P50       float64 `json:"p50_ms"`
	P99       float64 `json:"p99_ms"`
}

// shardWait은 history shard의 잠금 하나를 얻을 때까지 기다린 시간이다.
type shardWait struct {
	Metric string  `json:"metric"`
	Count  float64 `json:"count"`
	P50    float64 `json:"p50_ms"`
	P95    float64 `json:"p95_ms"`
	P99    float64 `json:"p99_ms"`
}

// summary는 다른 도구가 읽는 판정이다. 보류가 아닌데 이유가 있으면 문턱을 넘은 것이다.
type summary struct {
	Held    bool     `json:"held"`
	Reasons []string `json:"reasons"`
	CPU     float64  `json:"db_cpu_busiest"`
}

// pool은 Temporal 서비스 하나가 저장소 하나에 여는 DB 연결 풀이다.
type pool struct {
	Service string  `json:"service"`
	Store   string  `json:"store"`
	InUse   float64 `json:"in_use"`
	Max     float64 `json:"max"`
}
