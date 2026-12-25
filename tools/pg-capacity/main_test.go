package main

import (
	"bytes"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// 손으로 계산할 수 있는 값만 둔 산정 입력
const testModel = `
headroom: 3
scenarios:
  small: {title: 작은 규모, perDay: {event: 1000000}, backupDays: 35, fullEveryDays: 1}
  weekly: {title: 주간 백업, perDay: {event: 1000000}, backupDays: 35, fullEveryDays: 7, dailyDifferential: true}
wal: {maxSizeBytes: 1000000000, peakFactor: 10}
backupCompression: 0.5
clusters:
  - name: runtime
    databases: [runtime]
    walRatio: 2
    tables:
      - {name: inbox, per: event, rows: 1, dataBytes: 3000, indexBytes: 1000, keepDays: 30, basis: 테스트}
      - {name: ledger, per: event, rows: 2, dataBytes: 400, indexBytes: 100, basis: 테스트}
  - name: temporal
    databases: [temporal, temporal_visibility]
    walRatio: 1
    tables:
      - {name: "*", per: event, rows: 1, dataBytes: 1000, keepDays: 30, fixedBytes: 5000000000, basis: 테스트}
`

func mustModel(t *testing.T, text string) model {
	t.Helper()
	m, err := parseModel([]byte(text))
	if err != nil {
		t.Fatal(err)
	}
	return m
}

func near(t *testing.T, what string, got, want float64) {
	t.Helper()
	if math.Abs(got-want) > math.Abs(want)*1e-9 {
		t.Errorf("%s = %g, 기대값 %g", what, got, want)
	}
}

func write(t *testing.T, text string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestEstimate(t *testing.T) {
	m := mustModel(t, testModel)
	e := m.estimate(m.Scenarios["small"])

	// inbox는 30일 치, ledger는 지우지 않으므로 365일 치
	near(t, "runtime 데이터", e[0].data, 30*3e9+365*0.8e9)
	near(t, "runtime 인덱스", e[0].index, 30*1e9+365*0.2e9)
	near(t, "runtime 하루 증가", e[0].perDay, 5e9)
	near(t, "runtime 하루 WAL", e[0].walPerDay, 10e9)
	near(t, "runtime WAL 볼륨", e[0].wal, 1e9+10e9/24*10)
	// 매일 전체 백업 36벌과 WAL 35일을 절반으로 압축
	near(t, "runtime 백업", e[0].backup, (36*485e9+35*10e9)/2)

	near(t, "temporal 합계", e[1].total(), 5e9+30*1e9)
	// 부하가 작으면 1분마다 바뀌는 16MiB 세그먼트가 WAL 볼륨을 정함
	near(t, "temporal WAL 볼륨", e[1].wal, 1e9+60*16*1024*1024)

	// 주 1회 전체 백업 6벌, 차등 백업 35벌은 평균 3.5일 치
	weekly := m.estimate(m.Scenarios["weekly"])
	near(t, "주간 백업", weekly[0].backup, (6*485e9+35*3.5*5e9+35*10e9)/2)
}

func TestParseModel_Rejects(t *testing.T) {
	for name, change := range map[string][2]string{
		"근거 없음":       {"keepDays: 30, basis: 테스트}\n      - {name: ledger", "keepDays: 30}\n      - {name: ledger"},
		"하루 수가 없는 단위": {"per: event, rows: 2", "per: run, rows: 2"},
		"크기 0":        {"dataBytes: 400, indexBytes: 100", "dataBytes: 0"},
		"모르는 키":       {"keepDays: 30, basis: 테스트}\n      - {name: ledger", "retention: 30, basis: 테스트}\n      - {name: ledger"},
	} {
		t.Run(name, func(t *testing.T) {
			if !strings.Contains(testModel, change[0]) {
				t.Fatal("바꿀 문장이 없음")
			}
			if _, err := parseModel([]byte(strings.Replace(testModel, change[0], change[1], 1))); err == nil {
				t.Error("거부하지 않음")
			}
		})
	}
}

func TestTooSmall(t *testing.T) {
	m := mustModel(t, testModel)
	e := m.estimate(m.Scenarios["small"])
	enough := map[string]volume{
		"runtime":  {data: 3 * e[0].total(), wal: 3 * e[0].wal},
		"temporal": {data: 3 * e[1].total(), wal: 3 * e[1].wal},
	}
	if got := tooSmall(m, e, enough); len(got) != 0 {
		t.Errorf("딱 3배인 볼륨을 거부함: %v", got)
	}
	enough["runtime"] = volume{data: 3*e[0].total() - 1, wal: 3 * e[0].wal}
	enough["temporal"] = volume{data: 3 * e[1].total(), wal: 3*e[1].wal - 1}
	got := strings.Join(tooSmall(m, e, enough), "\n")
	if !strings.Contains(got, "runtime-pg: 데이터 볼륨") || !strings.Contains(got, "temporal-pg: WAL 볼륨") || strings.Count(got, "\n") != 1 {
		t.Errorf("작은 볼륨 둘을 알리지 않음: %q", got)
	}
}

func TestReadVolumes(t *testing.T) {
	m := mustModel(t, testModel)
	values := `postgres: {clusters: {runtime: {storageSize: 2Ti, walStorageSize: 20Gi}, temporal: {storageSize: 512Mi, walStorageSize: 1Gi}}}`
	got, err := readVolumes(write(t, values), m)
	if err != nil {
		t.Fatal(err)
	}
	near(t, "2Ti", got["runtime"].data, 2*1024*1024*1024*1024)
	near(t, "20Gi", got["runtime"].wal, 20*1024*1024*1024)
	near(t, "512Mi", got["temporal"].data, 512*1024*1024)
	for _, bad := range []string{
		strings.Replace(values, "2Ti", "2T", 1),
		strings.Replace(values, "walStorageSize: 1Gi", "other: 1Gi", 1),
		`postgres: {clusters: {runtime: {storageSize: 2Ti, walStorageSize: 20Gi}}}`,
	} {
		if _, err := readVolumes(write(t, bad), m); err == nil {
			t.Errorf("거부하지 않음: %s", bad)
		}
	}
}

const header = "at,database,table,rows,data_bytes,index_bytes\n"

func sizes(t *testing.T, rows ...string) snapshot {
	t.Helper()
	s, err := readSizes(write(t, header+strings.Join(rows, "\n")+"\n"))
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func TestCompare(t *testing.T) {
	m := mustModel(t, testModel)
	before := sizes(t,
		"2027-01-01T00:00:00Z,runtime,inbox,0,0,8192",
		"2027-01-01T00:00:00Z,runtime,ledger,1000,400000,100000",
		"2027-01-01T00:00:00Z,runtime,other,0,0,0",
		"2027-01-01T00:00:00Z,temporal,history_node,0,1000000000,0",
		"2027-01-01T00:00:00Z,temporal_visibility,executions_visibility,0,0,0")
	after := sizes(t,
		"2027-01-15T00:00:00Z,runtime,inbox,14000000,28000000000,8192",
		"2027-01-15T00:00:00Z,runtime,ledger,28001000,11200400000,2800100000",
		"2027-01-15T00:00:00Z,runtime,other,14,1400000000,0",
		"2027-01-15T00:00:00Z,temporal,history_node,1400,15000000000,0",
		"2027-01-15T00:00:00Z,temporal_visibility,executions_visibility,1400,14000000000,0")
	rows, err := m.compare(m.Scenarios["small"], before, after)
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 4 {
		t.Fatalf("줄 %d개, 기대값 4: %+v", len(rows), rows)
	}
	near(t, "inbox 하루 행", rows[0].actual.rows, 1e6)
	near(t, "inbox 하루 증가", rows[0].actual.bytes, 2e9)
	near(t, "inbox 산정", rows[0].estimated.bytes, 4e9)
	near(t, "inbox 1년 뒤는 30일 치", rows[0].year, 60e9)
	near(t, "ledger 하루 증가", rows[1].actual.bytes, 1e9)
	near(t, "ledger 1년 뒤", rows[1].year, 365e9)
	if !rows[2].unplanned {
		t.Error("산정에 없는 표를 따로 보이지 않음")
	}
	near(t, "산정에 없는 표의 하루 증가", rows[2].actual.bytes, 1e8)
	near(t, "산정에 없는 표의 1년 뒤", rows[2].year, 1.4e9+1e8*351)
	// 두 DB를 합침
	near(t, "temporal 하루 증가", rows[3].actual.bytes, 2e9)
	near(t, "temporal 1년 뒤", rows[3].year, 5e9+60e9)

	var out bytes.Buffer
	writeComparison(&out, rows)
	for _, want := range []string{
		"| runtime-pg | `inbox` | 14일 | 1000000 | 1000000 | 4000.0MB | 2000.0MB | 0.50 | 60.0GB |",
		"| runtime-pg | 나머지 표 | 14일 | 0 | 1 | 0.0MB | 100.0MB | 산정에 없음 | 36.5GB |",
		"| temporal-pg | DB 전체 |",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("출력에 없음: %s\n%s", want, out.String())
		}
	}
}

func TestCompare_AfterRetentionUsesRemainingSize(t *testing.T) {
	m := mustModel(t, testModel)
	rows, err := m.compare(m.Scenarios["small"],
		sizes(t, "2027-01-01T00:00:00Z,runtime,inbox,0,0,0", "2027-01-01T00:00:00Z,runtime,ledger,0,0,0"),
		sizes(t, "2027-03-02T00:00:00Z,runtime,inbox,30000000,90000000000,0", "2027-03-02T00:00:00Z,runtime,ledger,1,1,0"))
	if err != nil {
		t.Fatal(err)
	}
	// 60일 동안 30일 치만 남았으므로 60으로 나누면 절반으로 나옴
	near(t, "inbox 하루 증가", rows[0].actual.bytes, 3e9)
}

func TestCompare_Rejects(t *testing.T) {
	m := mustModel(t, testModel)
	full := func(at string) []string {
		return []string{at + ",runtime,inbox,1,1,1", at + ",runtime,ledger,1,1,1"}
	}
	start := full("2027-01-01T00:00:00Z")
	for name, c := range map[string]struct {
		before, after []string
		want          string
	}{
		"14일에서 1초 모자람": {start, full("2027-01-14T23:59:59Z"), "14일 미만"},
		"순서가 바뀜":       {full("2027-02-01T00:00:00Z"), start, "14일 미만"},
		"앞에 DB가 없음":    {[]string{"2027-01-01T00:00:00Z,temporal,a,1,1,1"}, full("2027-02-01T00:00:00Z"), "앞 CSV에 runtime"},
		"산정한 표가 없음":    {start, full("2027-02-01T00:00:00Z")[:1], "ledger 표가 없음"},
		"아는 DB가 없음":    {start, []string{"2027-02-01T00:00:00Z,other,a,1,1,1"}, "하나도 없음"},
	} {
		t.Run(name, func(t *testing.T) {
			_, err := m.compare(m.Scenarios["small"], sizes(t, c.before...), sizes(t, c.after...))
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("오류 %v, 기대값 %q", err, c.want)
			}
		})
	}
	if _, err := m.compare(m.Scenarios["small"], sizes(t, start...), sizes(t, full("2027-01-15T00:00:00Z")...)); err != nil {
		t.Errorf("딱 14일을 거부함: %v", err)
	}
}

func TestReadSizes(t *testing.T) {
	row := "2027-01-01T00:00:00Z,runtime,inbox,1,2,3\n"
	s, err := readSizes(write(t, header+row+header+strings.Replace(row, "runtime", "ontology", 1)))
	if err != nil || len(s.tables) != 2 {
		t.Errorf("이어 붙인 CSV를 읽지 못함: %v, %v", s.tables, err)
	}
	for name, text := range map[string]string{
		"빈 파일":      "",
		"머리줄 없음":    row,
		"같은 표가 두 번": header + row + row,
		"숫자가 아님":    header + strings.Replace(row, ",2,", ",x,", 1),
		"시각이 아님":    header + strings.Replace(row, "T00:00:00Z", "", 1),
	} {
		if _, err := readSizes(write(t, text)); err == nil {
			t.Errorf("%s: 거부하지 않음", name)
		}
	}
}

func TestRun_Usage(t *testing.T) {
	for _, args := range [][]string{nil, {"estimate"}, {"estimate", "없는-규모"}, {"compare", "kubernetes", "a"}, {"other", "kubernetes"},
		{"estimate", "kubernetes", "a", "b"}, {"estimate", "kubernetes", "없는-파일"}} {
		if _, err := run(args, &bytes.Buffer{}); err == nil {
			t.Errorf("거부하지 않음: %v", args)
		}
	}
}

// 사내 볼륨은 3단계 산정값의 3배 이상
func TestCompanyVolumesHoldThreeTimesEstimate(t *testing.T) {
	small, err := run([]string{"estimate", "kubernetes", "../../values-company.yaml"}, &bytes.Buffer{})
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range small {
		t.Error(s)
	}
	if m := mustModel(t, string(modelYAML)); m.Headroom != 3 {
		t.Errorf("여유 배수 %g, 기대값 3", m.Headroom)
	}
}

// 문서의 표는 도구의 출력 그대로
func TestDocumentHasCurrentTables(t *testing.T) {
	doc, err := os.ReadFile("../../docs/measurements/postgres-capacity.md")
	if err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{{"estimate", "kubernetes", "../../values-company.yaml"}, {"estimate", "compose"}} {
		var out bytes.Buffer
		if _, err := run(args, &out); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(doc), out.String()) {
			t.Errorf("문서의 표가 pg-capacity %s의 출력과 다름. 다시 붙여 넣음\n%s", strings.Join(args, " "), out.String())
		}
	}
}
