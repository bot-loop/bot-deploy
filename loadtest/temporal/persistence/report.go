package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"time"
)

// 예상 부하와 문턱은 ADR-0005의 값이다.
const (
	bots             = 300
	executionsPerDay = 200
	averageActions   = float64(bots*executionsPerDay*actionsPerExecution) / (24 * 60 * 60)
	peakActions      = averageActions * 10
	targetActions    = peakActions * 3

	maxP99Millis = 100
	maxCPU       = 0.7

	// 이보다 짧으면 체크포인트와 autovacuum이 측정 구간에 들지 않을 수 있음
	minWindow = 10 * time.Minute
	// 표본이 이보다 적은 작업의 p99는 요청 몇 건이 정하므로 판정에 쓰지 않음
	minSamples = 1000

	cpuSpan = time.Minute
)

const (
	keepPostgres = "Postgres 유지"
	overLimit    = "문턱 초과. DB를 수직 확장해 다시 측정하고, 내려가지 않으면 Cassandra 검토"
	onHold       = "판정 보류"
)

// judge는 문턱을 판정한다. 보류할 이유가 하나라도 있으면 지연과 CPU가 어떻든 보류한다.
func judge(m measurement, cpu float64, holds []string) (string, []string) {
	reasons := append([]string{}, holds...)
	if m.Actions < targetActions {
		reasons = append(reasons, fmt.Sprintf("부하가 초당 %.0f 액션으로 예상 피크의 3배(초당 %.0f)에 못 미침", m.Actions, targetActions))
	}
	if m.window() < minWindow {
		reasons = append(reasons, fmt.Sprintf("측정 구간이 %s보다 짧음", minWindow))
	}
	if m.StartFailures > 0 || m.Completed < m.Started {
		reasons = append(reasons, fmt.Sprintf("시작 실패 %d건, 끝나지 않은 실행 %d건", m.StartFailures, m.Started-m.Completed))
	}
	worst, ok := worstLatency(m.Latencies)
	if !ok {
		reasons = append(reasons, fmt.Sprintf("표본이 %d건 이상인 persistence 작업이 없음", minSamples))
	}
	if len(reasons) > 0 {
		return onHold, reasons
	}
	if worst.P99 > maxP99Millis {
		reasons = append(reasons, fmt.Sprintf("%s의 p99가 %dms를 넘음", worst.Operation, maxP99Millis))
	}
	if cpu > maxCPU {
		reasons = append(reasons, fmt.Sprintf("DB CPU가 %.0f%%를 넘음", maxCPU*100))
	}
	if len(reasons) > 0 {
		return overLimit, reasons
	}
	return keepPostgres, nil
}

func worstLatency(all []latency) (worst latency, ok bool) {
	for _, l := range all {
		if l.Count >= minSamples && (!ok || l.P99 > worst.P99) {
			worst, ok = l, true
		}
	}
	return worst, ok
}

type cpuSample struct{ at, usage float64 }

func readCPU(r io.Reader) ([]cpuSample, error) {
	var out []cpuSample
	lines := bufio.NewScanner(r)
	for lines.Scan() {
		var s cpuSample
		var micros float64
		if _, err := fmt.Sscanf(lines.Text(), "%g %g", &s.at, &micros); err != nil {
			return nil, fmt.Errorf("CPU 표본 %q: %w", lines.Text(), err)
		}
		s.usage = micros / 1e6
		out = append(out, s)
	}
	return out, lines.Err()
}

// cpuUse는 측정 구간의 평균과, 가장 바빴던 1분의 평균을 상한에 대한 비율로 구한다.
func cpuUse(samples []cpuSample, start, end, cpus float64) (average, busiest float64, err error) {
	if !(cpus > 0) {
		return 0, 0, errors.New("CPU 상한이 없음")
	}
	const slack = 15 // 표본 간격의 세 배
	var in []cpuSample
	for _, s := range samples {
		if s.at >= start && s.at <= end {
			in = append(in, s)
		}
	}
	if len(in) < 2 || in[0].at-start > slack || end-in[len(in)-1].at > slack {
		return 0, 0, errors.New("CPU 표본이 측정 구간을 덮지 않음")
	}
	rate := func(a, b cpuSample) float64 { return (b.usage - a.usage) / (b.at - a.at) / cpus }
	average = rate(in[0], in[len(in)-1])
	busiest = average
	first := 0
	for i := 1; i < len(in); i++ {
		if in[i].at-in[i-1].at > slack {
			return 0, 0, errors.New("CPU 표본이 중간에 끊김")
		}
		for first+1 < i && in[i].at-in[first+1].at >= cpuSpan.Seconds() {
			first++
		}
		if in[i].at-in[first].at >= cpuSpan.Seconds() {
			busiest = max(busiest, rate(in[first], in[i]))
		}
	}
	return average, busiest, nil
}

func report(out io.Writer, measurementFile, cpuFile, summaryFile string, cpus float64, holds []string) error {
	b, err := os.ReadFile(measurementFile)
	if err != nil {
		return err
	}
	var m measurement
	if err := json.Unmarshal(b, &m); err != nil {
		return fmt.Errorf("%s: %w", measurementFile, err)
	}
	f, err := os.Open(cpuFile)
	if err != nil {
		return err
	}
	defer f.Close()
	samples, err := readCPU(f)
	if err != nil {
		return err
	}
	average, busiest, err := cpuUse(samples, m.Start, m.End, cpus)
	if err != nil {
		return err
	}

	verdict, reasons := judge(m, busiest, holds)
	if summaryFile != "" {
		b, err := json.Marshal(summary{Held: verdict == onHold, Reasons: reasons, CPU: busiest})
		if err != nil {
			return err
		}
		if err := os.WriteFile(summaryFile, b, 0o644); err != nil {
			return err
		}
	}
	fmt.Fprintf(out, "판정: %s\n\n", verdict)
	for _, r := range reasons {
		fmt.Fprintf(out, "- %s\n", r)
	}
	if len(reasons) > 0 {
		fmt.Fprintln(out)
	}
	fmt.Fprintf(out, "| 항목 | 값 | 기준 |\n|---|---|---|\n")
	fmt.Fprintf(out, "| 처리한 부하 | 초당 %.1f 액션(건 부하 %.1f) | %.0f 이상 |\n", m.Actions, m.OfferedActions, targetActions)
	fmt.Fprintf(out, "| 측정 구간 | %s | %s 이상 |\n", m.window().Round(time.Second), minWindow)
	fmt.Fprintf(out, "| 실행 | 시작 %d, 완료 %d, 시작 실패 %d | 모두 완료 |\n", m.Started, m.Completed, m.StartFailures)
	if worst, ok := worstLatency(m.Latencies); ok {
		fmt.Fprintf(out, "| 가장 느린 작업의 p99 | %.1fms(%s) | %dms 이하 |\n", worst.P99, worst.Operation, maxP99Millis)
	}
	fmt.Fprintf(out, "| DB CPU, 가장 바쁜 1분 | %.1f%%(상한 %g코어) | %.0f%% 이하 |\n", busiest*100, cpus, maxCPU*100)
	fmt.Fprintf(out, "| DB CPU, 구간 평균 | %.1f%% | |\n", average*100)
	for _, p := range m.Pools {
		if p.Max > 0 && p.InUse >= p.Max {
			fmt.Fprintf(out, "| 구간 끝에 다 찬 연결 풀 | %s의 %s %.0f/%.0f | |\n", p.Service, p.Store, p.InUse, p.Max)
		}
	}
	fmt.Fprintf(out, "\n| 저장소 | 작업 | 횟수 | p50(ms) | p99(ms) |\n|---|---|---|---|---|\n")
	for _, l := range m.Latencies {
		fmt.Fprintf(out, "| %s | %s | %.0f | %.1f | %.1f |\n", l.Store, l.Operation, l.Count, l.P50, l.P99)
	}
	return nil
}
