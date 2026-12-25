package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/testsuite"
	"google.golang.org/grpc"
)

func TestTargetIsThreeTimesPeak(t *testing.T) {
	if math.Abs(targetActions-625) > 0.001 {
		t.Fatalf("목표가 %.3f. ADR-0005의 가정이면 초당 625 액션", targetActions)
	}
}

func TestExecutionIsThirtyActions(t *testing.T) {
	var suite testsuite.WorkflowTestSuite
	env := suite.NewTestWorkflowEnvironment()
	steps := 0
	env.RegisterActivityWithOptions(func(_ context.Context, in []byte) ([]byte, error) {
		if len(in) != payloadBytes {
			t.Errorf("입력이 %d바이트", len(in))
		}
		steps++
		return payload(), nil
	}, activity.RegisterOptions{Name: stepActivity})
	env.ExecuteWorkflow(botRun, payload())
	if err := env.GetWorkflowError(); err != nil {
		t.Fatal(err)
	}
	if steps+1 != actionsPerExecution {
		t.Fatalf("액션이 %d개", steps+1)
	}
}

// good은 모든 조건을 만족하는 측정이다.
func good() measurement {
	return measurement{
		Start: 100, End: 700, OfferedActions: 656, Actions: 655,
		Started: 15000, Completed: 15000,
		Latencies: []latency{{"기록", "UpdateWorkflowExecution", 400000, 4, 20}},
	}
}

func TestJudge(t *testing.T) {
	for name, tc := range map[string]struct {
		change  func(*measurement)
		cpu     float64
		holds   []string
		verdict string
		reason  string
	}{
		"문턱 아래":        {cpu: 0.5, verdict: keepPostgres},
		"문턱과 같은 값":     {change: func(m *measurement) { m.Actions = targetActions; m.Latencies[0].P99 = 100 }, cpu: 0.7, verdict: keepPostgres},
		"지연 초과":        {change: func(m *measurement) { m.Latencies[0].P99 = 100.1 }, cpu: 0.5, verdict: overLimit, reason: "p99가 100ms를 넘음"},
		"CPU 초과":       {cpu: 0.71, verdict: overLimit, reason: "DB CPU가 70%를 넘음"},
		"3배 미달":        {change: func(m *measurement) { m.Actions = 624 }, cpu: 0.5, verdict: onHold, reason: "3배(초당 625)에 못 미침"},
		"3배 미달에 문턱 초과": {change: func(m *measurement) { m.Actions = 400; m.Latencies[0].P99 = 900 }, cpu: 0.99, verdict: onHold, reason: "못 미침"},
		"짧은 구간":        {change: func(m *measurement) { m.End = 699 }, cpu: 0.5, verdict: onHold, reason: "10m0s보다 짧음"},
		"시작 실패":        {change: func(m *measurement) { m.StartFailures = 1 }, cpu: 0.5, verdict: onHold, reason: "시작 실패 1건"},
		"끝나지 않은 실행":    {change: func(m *measurement) { m.Completed-- }, cpu: 0.5, verdict: onHold, reason: "끝나지 않은 실행 1건"},
		"표본 부족":        {change: func(m *measurement) { m.Latencies[0].Count = 999 }, cpu: 0.5, verdict: onHold, reason: "작업이 없음"},
		"밖에서 준 보류":     {cpu: 0.5, holds: []string{"맥"}, verdict: onHold, reason: "맥"},
	} {
		t.Run(name, func(t *testing.T) {
			m := good()
			if tc.change != nil {
				tc.change(&m)
			}
			verdict, reasons := judge(m, tc.cpu, tc.holds)
			if verdict != tc.verdict || !strings.Contains(strings.Join(reasons, "\n"), tc.reason) {
				t.Fatalf("판정 %q, 이유 %q", verdict, reasons)
			}
			if tc.verdict != keepPostgres && len(reasons) != 1 && name != "3배 미달에 문턱 초과" {
				t.Fatalf("이유가 하나가 아님: %q", reasons)
			}
		})
	}
}

// 표본이 적은 작업이 느려도 판정은 표본이 충분한 작업 가운데 가장 느린 것으로 한다.
func TestWorstLatencyIgnoresRareOperations(t *testing.T) {
	worst, ok := worstLatency([]latency{
		{"기록", "ListClusterMetadata", 3, 500, 1000}, {"기록", "GetWorkflowExecution", 5000, 2, 9},
		{"visibility", "RecordWorkflowExecutionClosed", 5000, 2, 30},
	})
	if !ok || worst.Operation != "RecordWorkflowExecutionClosed" {
		t.Fatalf("%+v %v", worst, ok)
	}
}

// ramp는 5초 간격으로 use(시각)만큼 CPU를 쓴 누적 표본이다.
func ramp(from, to float64, use func(at float64) float64) []cpuSample {
	var out []cpuSample
	total := 50.0
	for at := from; at <= to; at += 5 {
		out = append(out, cpuSample{at, total})
		total += 5 * use(at)
	}
	return out
}

func TestCPUUse(t *testing.T) {
	// 2코어 가운데 평소 0.5코어, 1분 동안 1.8코어. 측정 구간 밖에서는 2코어를 다 씀
	samples := ramp(0, 900, func(at float64) float64 {
		switch {
		case at < 100 || at >= 700:
			return 2
		case at >= 300 && at < 360:
			return 1.8
		}
		return 0.5
	})
	average, busiest, err := cpuUse(samples, 100, 700, 2)
	if err != nil {
		t.Fatal(err)
	}
	if math.Abs(average-0.315) > 0.001 || math.Abs(busiest-0.9) > 0.001 {
		t.Fatalf("평균 %.3f, 가장 바쁜 1분 %.3f", average, busiest)
	}
}

func TestCPUUseRejectsMissingSamples(t *testing.T) {
	half := func(float64) float64 { return 0.5 }
	gap := append(ramp(100, 300, half), ramp(330, 700, half)...)
	for name, samples := range map[string][]cpuSample{
		"없음": nil, "늦게 시작": ramp(120, 700, half), "일찍 끝남": ramp(100, 680, half), "중간이 빔": gap,
	} {
		if _, _, err := cpuUse(samples, 100, 700, 2); err == nil {
			t.Errorf("%s: 오류가 없음", name)
		}
	}
	if _, _, err := cpuUse(ramp(100, 700, half), 100, 700, 0); err == nil {
		t.Error("CPU 상한 0을 받아들임")
	}
}

func scrapeText(t *testing.T, text string) (snapshot, error) {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Write([]byte(text))
	}))
	defer server.Close()
	return scrape(t.Context(), server.URL)
}

// metrics는 서비스 둘의 같은 작업과 visibility 작업 하나를 낸다.
func metrics(history, frontend string) string {
	head := "# TYPE persistence_latency histogram\n"
	line := func(metric, service, operation, counts string) string {
		var b strings.Builder
		for i, n := range strings.Fields(counts) {
			le := []string{"0.01", "0.1", "0.2", "+Inf"}[i]
			b.WriteString(metric + `_bucket{operation="` + operation + `",service_name="` + service + `",le="` + le + `"} ` + n + "\n")
		}
		return b.String()
	}
	return head + line("persistence_latency", "history", "GetWorkflowExecution", history) +
		"# TYPE visibility_persistence_latency histogram\n" +
		line("visibility_persistence_latency", "frontend", "CountWorkflowExecutions", frontend)
}

func TestLatenciesUseOnlyTheWindow(t *testing.T) {
	// 측정 전의 느린 요청 100건은 빠져야 함
	before, err := scrapeText(t, metrics("0 0 100 100", "5 5 5 5"))
	if err != nil {
		t.Fatal(err)
	}
	after, err := scrapeText(t, metrics("500 1000 1100 1100", "5 5 5 5"))
	if err != nil {
		t.Fatal(err)
	}
	got, err := latencies(before.latency, after.latency)
	if err != nil {
		t.Fatal(err)
	}
	want := latency{"기록", "GetWorkflowExecution", 1000, 10, 98.2}
	if len(got) != 1 || got[0].Operation != want.Operation || got[0].Store != want.Store || got[0].Count != want.Count ||
		math.Abs(got[0].P50-want.P50) > 0.01 || math.Abs(got[0].P99-want.P99) > 0.01 {
		t.Fatalf("%+v", got)
	}
	if _, err := latencies(after.latency, before.latency); err == nil {
		t.Fatal("줄어든 지표를 받아들임")
	}
}

func TestParseSumsServices(t *testing.T) {
	text := "# TYPE visibility_persistence_latency histogram\nvisibility_persistence_latency_bucket{operation=\"x\",le=\"0.1\"} 1\n" +
		"# TYPE persistence_latency histogram\n" +
		"persistence_latency_bucket{operation=\"a\",service_name=\"history\",le=\"0.1\"} 2\n" +
		"persistence_latency_bucket{operation=\"a\",service_name=\"matching\",le=\"0.1\"} 3\n"
	got, err := parse(strings.NewReader(text))
	if err != nil {
		t.Fatal(err)
	}
	if n := got.latency[series{"기록", "a"}][0.1]; n != 5 {
		t.Fatalf("합이 %v", n)
	}
}

func TestParsePools(t *testing.T) {
	got, err := parse(strings.NewReader(metrics("1 1 1 1", "1 1 1 1") +
		"# TYPE persistence_sql_in_use gauge\n" +
		"persistence_sql_in_use{db_kind=\"main\",service_name=\"history\"} 7\n" +
		"persistence_sql_in_use{db_kind=\"visibility\",service_name=\"history\"} 1\n" +
		"# TYPE persistence_sql_max_open_conn gauge\n" +
		"persistence_sql_max_open_conn{db_kind=\"main\",service_name=\"history\"} 10\n"))
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(got.pools, pool{"history", "main", 7, 10}) || !slices.Contains(got.pools, pool{"history", "visibility", 1, 0}) {
		t.Fatalf("%+v", got.pools)
	}
}

// clusterInfo는 DB에 기록된 shard 수만 답하는 서버다.
type clusterInfo struct {
	workflowservice.WorkflowServiceClient
	shards int32
}

func (c clusterInfo) GetClusterInfo(context.Context, *workflowservice.GetClusterInfoRequest, ...grpc.CallOption) (*workflowservice.GetClusterInfoResponse, error) {
	return &workflowservice.GetClusterInfoResponse{HistoryShardCount: c.shards}, nil
}

func TestHistoryShardsRejectsOtherDatabase(t *testing.T) {
	db := clusterInfo{shards: 512}
	for _, want := range []int{0, 512} {
		if got, err := historyShards(t.Context(), db, want); err != nil || got != 512 {
			t.Errorf("%d: %d, %v", want, got, err)
		}
	}
	if _, err := historyShards(t.Context(), db, 1024); err == nil || !strings.Contains(err.Error(), "DB의 history shard 수가 512") {
		t.Errorf("1024: %v", err)
	}
}

func TestShardWaits(t *testing.T) {
	read := func(high, low, other string) map[string]histogram {
		line := func(metric, labels, counts string) (out string) {
			for i, n := range strings.Fields(counts) {
				out += fmt.Sprintf("%s_bucket{%s,le=\"%s\"} %s\n", metric, labels, []string{"0.005", "0.01", "+Inf"}[i], n)
			}
			return out
		}
		got, err := parse(strings.NewReader(metrics("1 1 1 1", "1 1 1 1") + "# TYPE semaphore_latency histogram\n" +
			line("semaphore_latency", `operation="ShardInfo",priority="1"`, high) +
			line("semaphore_latency", `operation="ShardInfo",priority="2"`, low) +
			"# TYPE lock_latency histogram\n" + line("lock_latency", `operation="Other"`, other)))
		if err != nil {
			t.Fatal(err)
		}
		return got.shardWaits
	}
	before, after := read("0 9 9", "0 0 0", "0 0 0"), read("90 99 99", "0 10 10", "0 0 50")
	got, err := shardWaits(before, after)
	if err != nil {
		t.Fatal(err)
	}
	// 측정 전의 9건과 shard가 아닌 잠금은 빠지고 우선순위 둘은 합침
	if len(got) != 1 || got[0].Metric != "semaphore_latency" || got[0].Count != 100 ||
		math.Abs(got[0].P50-50.0/18) > 0.01 || math.Abs(got[0].P95-7.5) > 0.01 || math.Abs(got[0].P99-9.5) > 0.01 {
		t.Fatalf("%+v", got)
	}
	if _, err := shardWaits(after, before); err == nil {
		t.Fatal("줄어든 지표를 받아들임")
	}
}

func TestParseRejectsMilliseconds(t *testing.T) {
	text := strings.NewReplacer(`"0.01"`, `"10"`, `"0.1"`, `"100"`, `"0.2"`, `"200"`).Replace(metrics("1 1 1 1", "1 1 1 1"))
	if _, err := parse(strings.NewReader(text)); err == nil || !strings.Contains(err.Error(), "100ms 경계가 없음") {
		t.Fatal(err)
	}
}

func TestParseRejectsMissingMetric(t *testing.T) {
	if _, err := parse(strings.NewReader("# TYPE other counter\nother 1\n")); err == nil {
		t.Fatal("지표가 없는데 오류가 없음")
	}
}

func TestQuantileAboveLastBound(t *testing.T) {
	h := histogram{100: 10, 200: 20, math.Inf(1): 100}
	if got := h.quantile(0.99); got != 200 {
		t.Fatalf("%v", got)
	}
}

func TestReport(t *testing.T) {
	dir := t.TempDir()
	m := good()
	m.Actions = 300
	m.Pools = []pool{{"history", "main", 10, 10}, {"matching", "main", 9, 10}, {"worker", "main", 5, 0}}
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	measurementFile, cpuFile := filepath.Join(dir, "m.json"), filepath.Join(dir, "cpu.txt")
	var cpu strings.Builder
	for at := 90; at <= 710; at += 5 {
		// 2코어의 25%
		fmt.Fprintf(&cpu, "%d.25 %d\n", at, at*500000)
	}
	if err := os.WriteFile(measurementFile, b, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cpuFile, []byte(cpu.String()), 0o600); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	err = run(t.Context(), []string{"report", "-measurement", measurementFile, "-cpu", cpuFile, "-cpus", "2", "-hold", "맥에서 실행",
		"-summary", filepath.Join(dir, "summary.json")}, &out)
	if err != nil {
		t.Fatal(err)
	}
	b, err = os.ReadFile(filepath.Join(dir, "summary.json"))
	if err != nil {
		t.Fatal(err)
	}
	var got summary
	if err := json.Unmarshal(b, &got); err != nil || !got.Held || len(got.Reasons) != 2 || math.Abs(got.CPU-0.25) > 0.001 {
		t.Errorf("%s: %v", b, err)
	}
	for _, want := range []string{"판정: 판정 보류\n", "- 맥에서 실행\n", "못 미침", "| 25.0%(상한 2코어) |", "| 기록 | UpdateWorkflowExecution | 400000 | 4.0 | 20.0 |",
		"| 구간 끝에 다 찬 연결 풀 | history의 main 10/10 | |\n\n"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("없음: %q\n%s", want, out.String())
		}
	}
}
