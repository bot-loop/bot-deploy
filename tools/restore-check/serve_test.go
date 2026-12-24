package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"
)

func TestSlot(t *testing.T) {
	for now, want := range map[string]string{
		"2026-12-26T21:00:00Z":      "2026-12-26T21:00:00Z",
		"2026-12-26T20:59:59Z":      "2026-12-19T21:00:00Z",
		"2026-12-27T00:00:00Z":      "2026-12-26T21:00:00Z",
		"2026-12-25T12:00:00Z":      "2026-12-19T21:00:00Z",
		"2026-12-27T05:59:59+09:00": "2026-12-19T21:00:00Z",
		"2026-12-27T06:00:00+09:00": "2026-12-26T21:00:00Z",
	} {
		at, err := time.Parse(time.RFC3339, now)
		if err != nil {
			t.Fatal(err)
		}
		if got := slot(at, time.Saturday, 21).Format(time.RFC3339); got != want {
			t.Errorf("%s: %s, 기대 %s", now, got, want)
		}
	}
}

func TestDue(t *testing.T) {
	saturday := time.Date(2026, 12, 26, 21, 0, 0, 0, time.UTC)
	is := func(s state, now time.Time) bool { return due(s, now, time.Saturday, 21) }
	installed := state{Since: saturday.Add(-time.Hour)}
	if is(installed, saturday.Add(-time.Second)) {
		t.Error("첫 예정 전에 실행함")
	}
	if !is(installed, saturday) {
		t.Error("예정 시각에 실행하지 않음")
	}
	installed.Started = saturday.Add(time.Minute)
	if is(installed, saturday.Add(6*24*time.Hour)) {
		t.Error("같은 주에 두 번 실행함")
	}
	if !is(installed, saturday.Add(9*24*time.Hour)) {
		t.Error("놓친 예정을 실행하지 않음")
	}
}

// fake는 복구를 흉내 냄. open은 늘 실패하므로 리허설은 실패로 끝남
type fake struct {
	restoreErr, saveErr error
	restores, cleans    int
	onRestore           func()
	states              map[string]state
}

func (f *fake) restore(context.Context, string, *time.Time) error {
	f.restores++
	if f.onRestore != nil {
		f.onRestore()
	}
	return f.restoreErr
}
func (f *fake) open(context.Context, string, string) (*pgx.Conn, error) {
	return nil, errors.New("열지 못함")
}
func (f *fake) clean(ctx context.Context, _ string) error { f.cleans++; return ctx.Err() }
func (f *fake) load(_ context.Context, name string) (state, error) {
	return f.states[name], nil
}
func (f *fake) save(ctx context.Context, name string, s state) error {
	if f.saveErr != nil {
		return f.saveErr
	}
	f.states[name] = s
	return ctx.Err()
}

var past = time.Now().Add(-24 * time.Hour)

func TestRehearseCleansUp(t *testing.T) {
	c := cluster{Name: "runtime", Databases: []string{"runtime"}}
	f := &fake{}
	res, err := rehearse(t.Context(), f, c, &past, time.Minute)
	if err != nil || res.OK || !strings.Contains(res.Error, "열지 못함") || f.cleans != 1 {
		t.Errorf("%+v %v, 정리 %d번", res, err, f.cleans)
	}

	f = &fake{restoreErr: errors.New("디스크 부족")}
	if res, err = rehearse(t.Context(), f, c, &past, time.Minute); err != nil || res.OK || !strings.Contains(res.Error, "디스크 부족") || f.cleans != 1 {
		t.Errorf("복구 실패: %+v %v, 정리 %d번", res, err, f.cleans)
	}

	// 다른 리허설이 쓰는 인스턴스는 지우지 않고 실패로도 세지 않음
	f = &fake{restoreErr: errBusy}
	if _, err = rehearse(t.Context(), f, c, &past, time.Minute); !errors.Is(err, errBusy) || f.cleans != 0 {
		t.Errorf("실행 중: %v, 정리 %d번", err, f.cleans)
	}

	// 취소돼도 지움
	ctx, cancel := context.WithCancel(t.Context())
	f = &fake{onRestore: cancel, restoreErr: context.Canceled}
	if _, err = rehearse(ctx, f, c, &past, time.Minute); !errors.Is(err, context.Canceled) || f.cleans != 1 {
		t.Errorf("취소: %v, 정리 %d번", err, f.cleans)
	}
}

func TestRehearseTimeoutIsFailure(t *testing.T) {
	f := &fake{onRestore: func() { time.Sleep(20 * time.Millisecond) }, restoreErr: errors.New("멈춤")}
	res, err := rehearse(t.Context(), f, cluster{Name: "runtime"}, &past, time.Millisecond)
	if err != nil || res.OK || !strings.Contains(res.Error, "1ms 안에 끝나지 않음") {
		t.Errorf("%+v %v", res, err)
	}
}

// 확인을 하나도 하지 못한 결과를 성공으로 세지 않음
func TestSettle(t *testing.T) {
	var none result
	none.settle(nil)
	failed := result{Checks: []check{{"rows", statusFail, ""}, {"heartbeat", statusOK, ""}}}
	failed.settle(nil)
	passed := result{Checks: []check{{"rows", statusOK, ""}, {"inbox", statusNone, ""}}}
	passed.settle(nil)
	if none.OK || failed.OK || !passed.OK {
		t.Errorf("없음 %v, 실패 %v, 통과 %v", none.OK, failed.OK, passed.OK)
	}
}

func newApp(t *testing.T, f *fake) *app {
	t.Helper()
	if f.states == nil {
		f.states = map[string]state{}
	}
	dir := t.TempDir() // password가 없어 운영 DB의 기준을 읽는 데서 실패함
	return &app{
		conf:     config{Timeout: duration{time.Minute}, Clusters: []cluster{{Name: "runtime", Databases: []string{"runtime"}, Secrets: dir}}},
		restorer: f, store: f, publish: func(string) error { return nil }, standby: map[string]bool{},
	}
}

func TestRecordCountsConsecutiveFailures(t *testing.T) {
	f := &fake{}
	a := newApp(t, f)
	for want := 1; want <= 2; want++ {
		if _, err := a.record(t.Context(), a.conf.Clusters[0]); err != nil {
			t.Fatal(err)
		}
		if s := f.states["runtime"]; s.Failures != want || s.unfinished() {
			t.Errorf("연속 실패 %d, 기대 %d: %+v", s.Failures, want, s)
		}
	}
	s := f.states["runtime"]
	s.add(result{OK: true, Finished: time.Now()})
	if s.Failures != 0 || s.LastSuccess.IsZero() {
		t.Errorf("성공했는데 연속 실패 %d", s.Failures)
	}
}

func TestRecordNeedsToSaveFirst(t *testing.T) {
	f := &fake{saveErr: errors.New("저장 실패")}
	a := newApp(t, f)
	if _, err := a.record(t.Context(), a.conf.Clusters[0]); err == nil || f.restores != 0 {
		t.Errorf("시작을 남기지 못했는데 복구함: %v, %d번", err, f.restores)
	}
}

// 결과 없이 죽은 리허설은 실패로 세고, 남은 인스턴스를 지움
func TestResume(t *testing.T) {
	now := time.Now()
	f := &fake{states: map[string]state{"runtime": {Since: now.Add(-week), Started: now, Finished: now.Add(-week), Failures: 1}}}
	a := newApp(t, f)
	if err := a.resume(t.Context()); err != nil {
		t.Fatal(err)
	}
	if s := f.states["runtime"]; s.Failures != 2 || s.unfinished() || f.cleans != 1 || !strings.Contains(s.Results[0].Error, "멈춤") {
		t.Errorf("%+v, 정리 %d번", s, f.cleans)
	}
	if err := a.resume(t.Context()); err != nil || f.states["runtime"].Failures != 2 {
		t.Errorf("한 번 센 실패를 다시 셈: %v %+v", err, f.states["runtime"])
	}

	f = &fake{}
	if err := newApp(t, f).resume(t.Context()); err != nil || f.states["runtime"].Since.IsZero() || f.states["runtime"].Failures != 0 {
		t.Errorf("처음 뜸: %v %+v", err, f.states["runtime"])
	}
}

func TestKeepsRecentResults(t *testing.T) {
	var s state
	for i := range keepResults + 3 {
		s.add(result{SizeBytes: int64(i)})
	}
	if len(s.Results) != keepResults || s.Results[0].SizeBytes != keepResults+2 {
		t.Errorf("%d개, 첫 결과 %d", len(s.Results), s.Results[0].SizeBytes)
	}
}

func TestMetrics(t *testing.T) {
	at := time.Unix(1_800_000_000, 0)
	got := metrics(map[string]state{
		"runtime-pg": {Since: at.Add(-week), Finished: at, Failures: 2, Results: []result{
			{RestoreSeconds: 1}, {OK: true, RestoreSeconds: 61.5, SizeBytes: 31_000_000}}},
		"ontology-pg": {Since: at.Add(-time.Hour)},
	})
	for _, line := range []string{
		`bot_platform_restore_check_consecutive_failures{cluster="ontology-pg"} 0`,
		`bot_platform_restore_check_consecutive_failures{cluster="runtime-pg"} 2`,
		`bot_platform_restore_check_last_run_timestamp_seconds{cluster="ontology-pg"} 1799996400`,
		`bot_platform_restore_check_last_run_timestamp_seconds{cluster="runtime-pg"} 1800000000`,
		`bot_platform_restore_check_duration_seconds{cluster="runtime-pg"} 61.5`,
		`bot_platform_restore_check_size_bytes{cluster="runtime-pg"} 31000000`,
	} {
		if !strings.Contains(got, "\n"+line+"\n") {
			t.Errorf("없음: %s\n%s", line, got)
		}
	}
	if strings.Contains(got, `duration_seconds{cluster="ontology-pg"}`) {
		t.Error("성공한 적이 없는데 복구 시간이 있음")
	}
}

func TestLocalStore(t *testing.T) {
	l := &local{localConfig{State: t.TempDir()}}
	if s, err := l.load(t.Context(), "runtime"); err != nil || !s.Since.IsZero() {
		t.Fatalf("없는 기록: %+v %v", s, err)
	}
	if err := l.save(t.Context(), "runtime", state{Failures: 2}); err != nil {
		t.Fatal(err)
	}
	if s, err := l.load(t.Context(), "runtime"); err != nil || s.Failures != 2 {
		t.Errorf("%+v %v", s, err)
	}
	if err := os.WriteFile(filepath.Join(l.conf.State, "runtime.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := l.load(t.Context(), "runtime"); err == nil {
		t.Error("깨진 기록을 빈 값으로 읽음")
	}
}

func TestLocalScript(t *testing.T) {
	script := filepath.Join(t.TempDir(), "restore")
	body := "#!/bin/sh\n[ \"$1/$2/$3\" != 'restore/runtime/2026-12-23 00:41:00+00' ] || exit 0\n[ \"$2\" != busy ] || exit 75\nexit 1\n"
	if err := os.WriteFile(script, []byte(body), 0o700); err != nil {
		t.Fatal(err)
	}
	l := &local{localConfig{Command: script}}
	target, _ := time.Parse(time.RFC3339, "2026-12-23T09:41:00+09:00")
	if err := l.restore(t.Context(), "runtime", &target); err != nil {
		t.Error(err)
	}
	if err := l.restore(t.Context(), "busy", nil); !errors.Is(err, errBusy) {
		t.Errorf("75: %v", err)
	}
	if err := l.restore(t.Context(), "runtime", nil); err == nil || errors.Is(err, errBusy) {
		t.Errorf("1: %v", err)
	}
}

func TestReadConfig(t *testing.T) {
	good, err := readConfig("compose.json")
	if err != nil || len(good.Clusters) != 4 || good.Timeout.Duration != 4*time.Hour {
		t.Fatalf("%+v %v", good, err)
	}
	raw, err := os.ReadFile("compose.json")
	if err != nil {
		t.Fatal(err)
	}
	for name, change := range map[string]func(map[string]any){
		"둘 다 없음":  func(m map[string]any) { delete(m, "local") },
		"둘 다 있음":  func(m map[string]any) { m["kube"] = map[string]any{} },
		"요일":      func(m map[string]any) { m["weekday"] = 7 },
		"시각":      func(m map[string]any) { m["hour"] = 24 },
		"상한 없음":   func(m map[string]any) { delete(m, "timeout") },
		"모르는 키":   func(m map[string]any) { m["production"] = true },
		"클러스터 없음": func(m map[string]any) { m["clusters"] = []any{} },
		"DB 없음":   func(m map[string]any) { delete(m["clusters"].([]any)[0].(map[string]any), "databases") },
	} {
		var m map[string]any
		if err := json.Unmarshal(raw, &m); err != nil {
			t.Fatal(err)
		}
		change(m)
		b, _ := json.Marshal(m)
		path := filepath.Join(t.TempDir(), "config.json")
		if err := os.WriteFile(path, b, 0o600); err != nil {
			t.Fatal(err)
		}
		if _, err := readConfig(path); err == nil {
			t.Errorf("%s: 받아들임", name)
		}
	}
}

func TestCommandRejectsBadArguments(t *testing.T) {
	for _, args := range [][]string{
		{}, {"restore"}, {"install"}, {"serve", "extra"}, {"serve", "-cluster", "runtime"}, {"run", "-config", "없음"},
		{"run", "-config", "compose.json"}, {"run", "-config", "compose.json", "-cluster", "runtime-pg"},
		{"run", "-config", "compose.json", "-cluster", "runtime", "-at", "2026-12-23 09:41:00"},
		{"run", "-config", "compose.json", "-cluster", "runtime", "-at", "2999-01-01T00:00:00Z"},
		// 복구할 곳을 고르는 인자는 없음
		{"run", "-config", "compose.json", "-cluster", "runtime", "-to", "runtime-pg"},
	} {
		var out, errs strings.Builder
		if code := run(t.Context(), args, &out, &errs); code != 2 {
			t.Errorf("%q: 종료 코드 %d, %s", args, code, errs.String())
		}
	}
}

func TestInstall(t *testing.T) {
	dir := t.TempDir()
	if err := install(dir); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 || entries[0].Name() != "restore-check" {
		t.Fatalf("%v %v", entries, err)
	}
	if info, _ := entries[0].Info(); info.Mode().Perm() != 0o555 {
		t.Errorf("권한 %v", info.Mode())
	}
}
