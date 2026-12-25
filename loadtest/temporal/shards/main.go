// shards는 history shard 수만 바꿔 잰 persistence 부하 테스트의 결과를 나란히 놓고 shard 수를 고른다.
// 인자는 <shard 수>=<결과 폴더>이고 run.sh가 부른다.
package main

import (
	"cmp"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
)

const (
	// Temporal의 튜닝 글이 shard 잠금에 제시한 상한
	maxWaitMillis = 5
	// 표본이 이보다 적으면 p95를 기다림 수십 건이 정하므로 고르지 않음
	minSamples = 1000

	onHold = "판정 보류"
)

// waits는 견줄 지표와 표에 적을 이름이다.
var waits = []struct{ metric, title string }{
	{"lock_latency", "shard 잠금 대기"},
	{"semaphore_latency", "shard DB 쓰기 차례 대기"},
}

// run은 shard 수 하나의 결과다. measurement.json과 summary.json에서 쓰는 것만 읽는다.
type run struct {
	shards int

	Start         float64 `json:"start"`
	End           float64 `json:"end"`
	Actions       float64 `json:"actions_per_second"`
	HistoryShards int     `json:"history_shards"`
	Waits         []wait  `json:"shard_waits"`
	Latencies     []struct {
		Operation string  `json:"operation"`
		Count     float64 `json:"count"`
		P99       float64 `json:"p99_ms"`
	} `json:"latencies"`

	Held    bool     `json:"held"`
	Reasons []string `json:"reasons"`
	CPU     float64  `json:"db_cpu_busiest"`
}

type wait struct {
	Metric string  `json:"metric"`
	Count  float64 `json:"count"`
	P50    float64 `json:"p50_ms"`
	P95    float64 `json:"p95_ms"`
	P99    float64 `json:"p99_ms"`
}

func main() {
	if err := compare(os.Stdout, os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func load(arg string) (run, error) {
	var r run
	count, dir, _ := strings.Cut(arg, "=")
	var err error
	if r.shards, err = strconv.Atoi(count); err != nil || r.shards <= 0 || dir == "" {
		return r, fmt.Errorf("<shard 수>=<결과 폴더>가 아님: %s", arg)
	}
	for _, name := range []string{"measurement.json", "summary.json"} {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			return r, err
		}
		if err := json.Unmarshal(b, &r); err != nil {
			return r, fmt.Errorf("%s: %w", name, err)
		}
	}
	if r.HistoryShards != r.shards {
		return r, fmt.Errorf("%d개로 잰 결과가 아님. DB의 shard 수가 %d", r.shards, r.HistoryShards)
	}
	if !(r.End > r.Start) {
		return r, fmt.Errorf("%s: 측정 구간이 없음", dir)
	}
	return r, nil
}

func (r run) wait(metric string) wait {
	for _, w := range r.Waits {
		if w.Metric == metric {
			return w
		}
	}
	return wait{Metric: metric}
}

// holds는 이 결과로 shard 수를 고를 수 없는 이유다.
func (r run) holds() []string {
	var out []string
	if r.Held {
		out = append(out, r.Reasons...)
	}
	for _, w := range waits {
		if n := r.wait(w.metric).Count; n < minSamples {
			out = append(out, fmt.Sprintf("%s의 표본이 %.0f건으로 %d건보다 적음", w.title, n, minSamples))
		}
	}
	return out
}

// misses는 이 shard 수가 맞지 않는 이유다.
func (r run) misses() []string {
	out := slices.Clone(r.Reasons)
	for _, w := range waits {
		if p95 := r.wait(w.metric).P95; p95 > maxWaitMillis {
			out = append(out, fmt.Sprintf("%s의 p95가 %.1fms로 %dms를 넘음", w.title, p95, maxWaitMillis))
		}
	}
	return out
}

func reasons(runs []run, of func(run) []string) []string {
	var out []string
	for _, r := range runs {
		for _, reason := range of(r) {
			out = append(out, fmt.Sprintf("%d: %s", r.shards, reason))
		}
	}
	return out
}

// choose는 기준을 모두 맞추는 가장 작은 shard 수를 고른다. shard가 많으면 쉬는 동안에도 DB 호출이 는다.
// 결과 하나라도 보류면 비교할 수 없으므로 고르지 않는다. runs는 shard 수가 작은 것부터 있어야 한다.
func choose(runs []run) (string, []string) {
	if held := reasons(runs, run.holds); len(held) > 0 {
		return onHold, held
	}
	for i, r := range runs {
		if len(r.misses()) == 0 {
			return fmt.Sprintf("shard %d", r.shards), reasons(runs[:i], run.misses)
		}
	}
	return onHold, append([]string{"기준을 맞추는 shard 수가 없음"}, reasons(runs, run.misses)...)
}

func compare(out io.Writer, args []string) error {
	var runs []run
	for _, arg := range args {
		r, err := load(arg)
		if err != nil {
			return err
		}
		if slices.ContainsFunc(runs, func(other run) bool { return other.shards == r.shards }) {
			return fmt.Errorf("shard 수 %d가 두 번 있음", r.shards)
		}
		runs = append(runs, r)
	}
	if len(runs) < 2 {
		return errors.New("shard 수가 다른 결과가 둘 이상 필요함")
	}
	slices.SortFunc(runs, func(a, b run) int { return cmp.Compare(a.shards, b.shards) })

	verdict, why := choose(runs)
	fmt.Fprintf(out, "판정: %s\n\n", verdict)
	for _, r := range why {
		fmt.Fprintf(out, "- %s\n", r)
	}
	if len(why) > 0 {
		fmt.Fprintln(out)
	}

	const byPersistence = "persistence 문턱 판정"
	row := func(name string, value func(run) string, limit string) {
		fmt.Fprintf(out, "| %s |", name)
		for _, r := range runs {
			fmt.Fprintf(out, " %s |", value(r))
		}
		fmt.Fprintf(out, " %s |\n", limit)
	}
	row("history shard 수", func(r run) string { return strconv.Itoa(r.shards) }, "기준")
	fmt.Fprintf(out, "|---|%s---|\n", strings.Repeat("---|", len(runs)))
	for _, w := range waits {
		row(w.title+" p50 / p95 / p99", func(r run) string {
			got := r.wait(w.metric)
			return fmt.Sprintf("%.2f / %.2f / %.2fms", got.P50, got.P95, got.P99)
		}, fmt.Sprintf("p95 %dms 이하", maxWaitMillis))
		row(w.title+" 표본", func(r run) string { return fmt.Sprintf("%.0f", r.wait(w.metric).Count) }, fmt.Sprintf("%d 이상", minSamples))
	}
	row("처리한 부하", func(r run) string { return fmt.Sprintf("초당 %.1f 액션", r.Actions) }, byPersistence)
	row("가장 느린 persistence 작업의 p99", slowest, byPersistence)
	row("DB CPU, 가장 바쁜 1분", func(r run) string { return fmt.Sprintf("%.1f%%", r.CPU*100) }, byPersistence)
	row("persistence 호출", func(r run) string {
		var n float64
		for _, l := range r.Latencies {
			n += l.Count
		}
		return fmt.Sprintf("초당 %.0f", n/(r.End-r.Start))
	}, "")
	return nil
}

func slowest(r run) string {
	p99, operation := 0.0, "표본 부족"
	for _, l := range r.Latencies {
		if l.Count >= minSamples && l.P99 >= p99 {
			p99, operation = l.P99, l.Operation
		}
	}
	return fmt.Sprintf("%.1fms(%s)", p99, operation)
}
