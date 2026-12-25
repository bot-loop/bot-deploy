package main

import (
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"
)

func wants(t *testing.T, got check, status, text string) {
	t.Helper()
	if got.Status != status || !strings.Contains(got.Detail, text) {
		t.Errorf("%+v, 기대 %s %q", got, status, text)
	}
}

func TestCompareRows(t *testing.T) {
	base := map[string]tableRows{"public.t": {tableStat{100, 10}, 90}}
	for _, c := range []struct {
		name     string
		restored map[string]int64
		after    map[string]tableStat
		want     string
	}{
		{"쓰기가 없으면 같아야 함", map[string]int64{"public.t": 90}, map[string]tableStat{"public.t": {100, 10}}, ""},
		{"한 행 모자람", map[string]int64{"public.t": 89}, map[string]tableStat{"public.t": {100, 10}}, "public.t: 89행, 기대 90"},
		{"한 행 많음", map[string]int64{"public.t": 91}, map[string]tableStat{"public.t": {100, 10}}, "public.t: 91행, 기대 90"},
		{"그사이 더한 만큼까지", map[string]int64{"public.t": 95}, map[string]tableStat{"public.t": {105, 10}}, ""},
		{"더한 것보다 많음", map[string]int64{"public.t": 96}, map[string]tableStat{"public.t": {105, 10}}, "96행, 기대 90~95"},
		{"그사이 지운 만큼까지", map[string]int64{"public.t": 87}, map[string]tableStat{"public.t": {100, 13}}, ""},
		{"지운 것보다 적음", map[string]int64{"public.t": 86}, map[string]tableStat{"public.t": {100, 13}}, "86행, 기대 87~90"},
		{"표가 없음", map[string]int64{}, map[string]tableStat{"public.t": {100, 10}}, "public.t: 표가 없음"},
		{"운영에서도 지운 표", map[string]int64{}, map[string]tableStat{}, ""},
		{"통계 초기화", map[string]int64{"public.t": 90}, map[string]tableStat{"public.t": {0, 0}}, "초기화"},
	} {
		got := strings.Join(compareRows(base, c.restored, c.after), "\n")
		if (c.want == "") != (got == "") || !strings.Contains(got, c.want) {
			t.Errorf("%s: %q, 기대 %q", c.name, got, c.want)
		}
	}
}

func TestCheckRows(t *testing.T) {
	want := facts{tables: map[string]tableRows{"public.t": {tableStat{5, 0}, 5}}}
	got := facts{tables: map[string]tableRows{"public.t": {rows: 4}}}
	after := map[string]tableStat{"public.t": {5, 0}}
	wants(t, checkRows(want, got, after, true), statusFail, "4행, 기대 5")
	wants(t, checkRows(want, want, after, true), statusOK, "표 1개, 5행")
	wants(t, checkRows(facts{}, got, nil, false), statusNone, "대조하지 않음")
	wants(t, checkRows(facts{}, facts{}, nil, true), statusNone, "운영에 표가 없음")
}

func TestJudgeShortensLongLists(t *testing.T) {
	problems := slices.Repeat([]string{"x"}, maxDetails+3)
	wants(t, judge("rows", problems, ""), statusFail, " 외 3건")
}

func TestCheckHeartbeat(t *testing.T) {
	started := time.Date(2026, 12, 26, 21, 0, 0, 0, time.UTC)
	wants(t, checkHeartbeat(started.Add(-heartbeatLimit), started, nil), statusOK, "300초 앞")
	wants(t, checkHeartbeat(started.Add(-heartbeatLimit-time.Second), started, nil), statusFail, "상한 300초")

	target := started.Add(-48 * time.Hour)
	wants(t, checkHeartbeat(target.Add(-targetGap), started, &target), statusOK, "목표 시각보다 120초 앞")
	wants(t, checkHeartbeat(target.Add(-targetGap-time.Second), started, &target), statusFail, "상한 120초")
	wants(t, checkHeartbeat(target.Add(time.Second), started, &target), statusFail, "목표 시각 뒤")
}

// newRows는 바르게 이어진 행 n개
func newRows(n int) []chainRow {
	rows := make([]chainRow, n)
	prev := make([]byte, 32)
	for i := range rows {
		r := chainRow{seq: int64(i + 1), kind: "proposal:open_pr", digest: make([]byte, 32), prev: prev}
		r.ref[0], r.digest[0] = byte(i), byte(i)
		r.hash = r.sum()
		rows[i], prev = r, r.hash
	}
	return rows
}

func point(r chainRow) chainPoint { return chainPoint{r.seq, r.hash} }

func TestChain(t *testing.T) {
	good := newRows(5)
	run := func(rows []chainRow, head chainPoint, anchor *chainPoint) check {
		c := newChain(anchor)
		for _, r := range rows {
			c.add(r)
		}
		return c.finish(head)
	}
	anchor := point(good[2])
	wants(t, run(good, point(good[4]), &anchor), statusOK, "해시 연쇄 5행")
	zero := chainPoint{hash: make([]byte, 32)}
	wants(t, run(nil, zero, &zero), statusOK, "0행")

	edited := slices.Clone(good)
	edited[1].kind = "erase"
	wants(t, run(edited, point(good[4]), nil), statusFail, "2번: 내용으로 계산한 해시와 다름")

	// 해시까지 다시 계산해 넣어도 다음 행과 이어지지 않음
	edited[1].hash = edited[1].sum()
	got := run(edited, point(good[4]), nil)
	wants(t, got, statusFail, "3번: 앞 행의 해시와 다름")
	if strings.Contains(got.Detail, "계산한") {
		t.Errorf("다시 계산한 해시인데 %s", got.Detail)
	}

	wants(t, run(slices.Delete(slices.Clone(good), 1, 2), point(good[4]), nil), statusFail, "3번: 앞 행이 1번")
	wants(t, run(good[:4], point(good[4]), nil), statusFail, "머리가 5번인데 마지막 행은 4번")
	// 뒤를 자르고 머리까지 맞춤
	late := point(good[4])
	wants(t, run(good[:4], point(good[3]), &late), statusFail, "운영 DB에 있던 5번이 없음")
	// 처음부터 다시 만든 연쇄
	other := chainPoint{3, make([]byte, 32)}
	wants(t, run(good, point(good[4]), &other), statusFail, "3번: 운영 DB의 해시와 다름")
}

// testdata/ontology.sql의 action_log_hash(1, <0 32개>, <0x11 16개>, <0 32개>, 'proposal:open_pr')를 Postgres 18에서 계산한 값
func TestChainRowSumMatchesDatabase(t *testing.T) {
	r := chainRow{seq: 1, kind: "proposal:open_pr", digest: make([]byte, 32), prev: make([]byte, 32)}
	for i := range r.ref {
		r.ref[i] = 0x11
	}
	const databaseSum = "14bbd71222a735acdca778e3e6811d0d19779313c075a480c6ce54f0dabd5a50"
	if got := fmt.Sprintf("%x", r.sum()); got != databaseSum {
		t.Errorf("해시 %s, DB는 %s", got, databaseSum)
	}
}

func TestCheckDefinitions(t *testing.T) {
	one, two := "ontology 0001_a.sql aa", "ontology 0002_b.sql bb"
	got, _ := checkDefinitions("ontology", facts{definitions: []string{one}}, facts{definitions: []string{one, two}})
	wants(t, got, statusOK, "마이그레이션 2개, 마지막 ontology 0002_b.sql")
	got, _ = checkDefinitions("ontology", facts{definitions: []string{one, two}}, facts{definitions: []string{one, two + "x"}})
	wants(t, got, statusFail, "ontology 0002_b.sql가 없거나 내용이 다름")
	got, shown := checkDefinitions("ontology", facts{}, facts{})
	wants(t, got, statusNone, "없음")
	if _, other := checkDefinitions("langfuse", facts{}, facts{}); !shown || other {
		t.Error("온톨로지에서만 없음을 적음")
	}
}

func TestCheckInbox(t *testing.T) {
	early := time.Date(2026, 12, 26, 20, 0, 0, 0, time.UTC)
	late := early.Add(time.Second)
	at := func(v *time.Time) facts { return facts{hasInbox: true, inbox: v} }
	for _, c := range []struct {
		want, got    facts
		status, text string
	}{
		{at(&early), at(&late), statusOK, "20:00:01"},
		{at(&early), at(&early), statusOK, "20:00:00"},
		{at(&late), at(&early), statusFail, "운영은 2026-12-26T20:00:01Z"},
		{at(&late), at(nil), statusFail, "받은 이벤트가 없음"},
		{at(&late), facts{}, statusFail, "받은 이벤트가 없음"},
		{at(nil), at(nil), statusNone, "받은 이벤트가 없음"},
		{facts{}, facts{}, statusNone, "표가 아직 없음"},
	} {
		got, _ := checkInbox("runtime", c.want, c.got)
		wants(t, got, c.status, c.text)
	}
}

func TestCheckTemporal(t *testing.T) {
	v := func(s string) facts { return facts{schema: s} }
	wants(t, checkTemporal(v("1.19"), v("1.19"), true), statusOK, "1.19")
	wants(t, checkTemporal(v("1.19"), v("1.18"), true), statusFail, "1.18")
	wants(t, checkTemporal(v("1.19"), v(""), true), statusFail, "없음")
	wants(t, checkTemporal(v(""), v(""), true), statusNone, "DB는 열렸고")
	wants(t, checkTemporal(v(""), v(""), false), statusFail, "없음")
	wants(t, checkTemporal(v(""), v("1.19"), false), statusOK, "1.19")
}
