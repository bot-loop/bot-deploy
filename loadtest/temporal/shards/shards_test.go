package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// good은 모든 기준을 맞춘 결과다.
func good(shards int) map[string]any {
	return map[string]any{
		"start": 100, "end": 700, "actions_per_second": 655, "history_shards": shards,
		"shard_waits": []map[string]any{
			{"metric": "lock_latency", "count": 1000, "p50_ms": 0.5, "p95_ms": 1, "p99_ms": 2},
			{"metric": "semaphore_latency", "count": 1000, "p50_ms": 0.5, "p95_ms": 5, "p99_ms": 9},
		},
		"latencies": []map[string]any{
			{"operation": "UpdateWorkflowExecution", "count": 5000, "p99_ms": 20},
			{"operation": "Rare", "count": 999, "p99_ms": 900},
		},
		"held": false, "reasons": nil, "db_cpu_busiest": 0.42,
	}
}

func slow(metric int) func(map[string]any) {
	return func(m map[string]any) { m["shard_waits"].([]map[string]any)[metric]["p95_ms"] = 5.1 }
}

// save는 결과 폴더를 만들고 도구의 인자를 돌려준다. 도구가 두 파일을 한 구조체로 읽으므로 내용이 같아도 된다.
func save(t *testing.T, shards int, change func(map[string]any)) string {
	t.Helper()
	m := good(shards)
	if change != nil {
		change(m)
	}
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	for _, name := range []string{"measurement.json", "summary.json"} {
		if err := os.WriteFile(filepath.Join(dir, name), b, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return strconv.Itoa(shards) + "=" + dir
}

func TestChoose(t *testing.T) {
	held := func(m map[string]any) { m["held"], m["reasons"] = true, []string{"맥에서 실행"} }
	over := func(m map[string]any) { m["reasons"] = []string{"DB CPU가 70%를 넘음"} }
	few := func(m map[string]any) { m["shard_waits"].([]map[string]any)[0]["count"] = 999 }
	none := func(m map[string]any) { m["shard_waits"] = nil }
	for name, tc := range map[string]struct {
		small, large    func(map[string]any)
		verdict, reason string
	}{
		"둘 다 맞으면 작은 쪽":   {verdict: "shard 512"},
		"1024만 느림":       {large: slow(1), verdict: "shard 512"},
		"512의 잠금이 느림":    {small: slow(0), verdict: "shard 1024", reason: "512: shard 잠금 대기의 p95가 5.1ms로 5ms를 넘음"},
		"512의 쓰기 차례가 느림": {small: slow(1), verdict: "shard 1024", reason: "512: shard DB 쓰기 차례 대기의 p95"},
		"512가 DB 문턱을 넘음": {small: over, verdict: "shard 1024", reason: "512: DB CPU가 70%를 넘음"},
		"둘 다 느림":         {small: slow(0), large: slow(0), verdict: onHold, reason: "맞추는 shard 수가 없음"},
		"512가 보류":        {small: held, verdict: onHold, reason: "512: 맥에서 실행"},
		"1024가 보류":       {large: held, verdict: onHold, reason: "1024: 맥에서 실행"},
		"표본 부족":          {large: few, verdict: onHold, reason: "1024: shard 잠금 대기의 표본이 999건"},
		"지표 없음":          {small: none, verdict: onHold, reason: "512: shard DB 쓰기 차례 대기의 표본이 0건"},
	} {
		t.Run(name, func(t *testing.T) {
			var out bytes.Buffer
			// 인자의 순서와 관계없이 작은 쪽부터 봄
			if err := compare(&out, []string{save(t, 1024, tc.large), save(t, 512, tc.small)}); err != nil {
				t.Fatal(err)
			}
			got := out.String()
			if !strings.HasPrefix(got, "판정: "+tc.verdict+"\n\n") || !strings.Contains(got, tc.reason) {
				t.Fatal(got)
			}
			if tc.reason == "" && strings.Contains(got, "\n- ") {
				t.Fatalf("이유가 있음\n%s", got)
			}
		})
	}
}

func TestTable(t *testing.T) {
	var out bytes.Buffer
	if err := compare(&out, []string{save(t, 512, nil), save(t, 1024, slow(1))}); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"\n\n| history shard 수 | 512 | 1024 | 기준 |\n|---|---|---|---|\n",
		"| shard DB 쓰기 차례 대기 p50 / p95 / p99 | 0.50 / 5.00 / 9.00ms | 0.50 / 5.10 / 9.00ms | p95 5ms 이하 |\n",
		"| 가장 느린 persistence 작업의 p99 | 20.0ms(UpdateWorkflowExecution) |",
		"| DB CPU, 가장 바쁜 1분 | 42.0% |",
		"| persistence 호출 | 초당 10 |",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("없음: %q\n%s", want, out.String())
		}
	}
}

func TestCompareRejects(t *testing.T) {
	ok := save(t, 512, nil)
	otherDB := save(t, 1024, func(m map[string]any) { m["history_shards"] = 512 })
	noWindow := save(t, 1024, func(m map[string]any) { m["end"] = 100 })
	for name, tc := range map[string]struct {
		args []string
		want string
	}{
		"DB의 shard 수가 다름": {[]string{ok, otherDB}, "DB의 shard 수가 512"},
		"하나뿐":             {[]string{ok}, "둘 이상 필요함"},
		"같은 shard 수":      {[]string{ok, save(t, 512, nil)}, "두 번 있음"},
		"형식":              {[]string{ok, "1024"}, "가 아님: 1024"},
		"없는 결과":           {[]string{ok, "1024=" + t.TempDir()}, "measurement.json"},
		"구간 없음":           {[]string{ok, noWindow}, "측정 구간이 없음"},
	} {
		if err := compare(new(bytes.Buffer), tc.args); err == nil || !strings.Contains(err.Error(), tc.want) {
			t.Errorf("%s: %v", name, err)
		}
	}
}
