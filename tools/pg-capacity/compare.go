package main

import (
	"encoding/csv"
	"fmt"
	"io"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"
)

// 14일보다 짧으면 요일 차이와 처음 채우는 데이터가 증가량을 좌우한다. 디스크 경보(alerts/capacity.yaml)와 같은 기준이다.
const minCompare = 14 * 24 * time.Hour

type size struct{ rows, bytes float64 }

type key struct{ database, table string }

type snapshot struct {
	at     map[string]time.Time // DB마다 잰 시각
	tables map[key]size
}

// readSizes는 sizes.sql의 출력을 읽는다. DB마다 받은 CSV를 이어 붙인 파일도 받는다.
func readSizes(path string) (snapshot, error) {
	s := snapshot{at: map[string]time.Time{}, tables: map[key]size{}}
	file, err := os.Open(path)
	if err != nil {
		return s, err
	}
	defer file.Close()
	records, err := csv.NewReader(file).ReadAll()
	if err != nil {
		return s, fmt.Errorf("%s: %w", path, err)
	}
	header := []string{"at", "database", "table", "rows", "data_bytes", "index_bytes"}
	if len(records) == 0 || !slices.Equal(records[0], header) {
		return s, fmt.Errorf("%s: 첫 줄이 %s가 아님", path, strings.Join(header, ","))
	}
	for i, r := range records {
		if slices.Equal(r, header) {
			continue
		}
		at, err := time.Parse(time.RFC3339, r[0])
		if err != nil {
			return s, fmt.Errorf("%s: %d번째 기록: %w", path, i+1, err)
		}
		var n [3]float64
		for j := range n {
			if n[j], err = strconv.ParseFloat(r[3+j], 64); err != nil {
				return s, fmt.Errorf("%s: %d번째 기록: %w", path, i+1, err)
			}
		}
		k := key{r[1], r[2]}
		if _, ok := s.tables[k]; ok {
			return s, fmt.Errorf("%s: %s.%s가 두 번 나옴. 한 번 잰 결과만 넣음", path, k.database, k.table)
		}
		s.at[k.database] = at
		s.tables[k] = size{rows: n[0], bytes: n[1] + n[2]}
	}
	return s, nil
}

type comparison struct {
	cluster, table string
	days           float64
	estimated      size // 하루 증가량
	actual         size
	year           float64 // 실제 증가량이 이어질 때 1년 뒤의 크기
	unplanned      bool    // model.yaml에 없는 표를 모은 줄
}

// compare는 두 시점의 크기로 하루 증가량을 구해 산정과 나란히 놓는다.
// 보관 기간이 지난 행을 지우기 시작하면 두 크기의 차이가 증가량이 아니므로, 그 표는 남은 크기를 보관 기간으로 나눈다.
func (m model) compare(s scenario, before, after snapshot) ([]comparison, error) {
	var out []comparison
	for _, c := range m.Clusters {
		var days float64
		for _, db := range c.Databases {
			end, ok := after.at[db]
			if !ok {
				continue
			}
			start, ok := before.at[db]
			if !ok {
				return nil, fmt.Errorf("앞 CSV에 %s DB가 없음", db)
			}
			span := end.Sub(start)
			if span < minCompare {
				return nil, fmt.Errorf("%s: 두 시점의 간격이 %.1f일. 14일 미만 자료로는 비교하지 않음", db, span.Hours()/24)
			}
			days = span.Hours() / 24
		}
		if days == 0 {
			continue
		}

		grown, now := map[string]size{}, map[string]size{}
		rest := comparison{cluster: c.Name, days: days, unplanned: true}
		for k, a := range after.tables {
			if !slices.Contains(c.Databases, k.database) {
				continue
			}
			name := k.table
			if !slices.ContainsFunc(c.Tables, func(t table) bool { return t.Name == name }) {
				name = "*"
			}
			b := before.tables[k]
			diff := size{(a.rows - b.rows) / days, (a.bytes - b.bytes) / days}
			if name == "*" && !slices.ContainsFunc(c.Tables, func(t table) bool { return t.Name == "*" }) {
				rest.actual.rows += diff.rows
				rest.actual.bytes += diff.bytes
				rest.year += a.bytes + diff.bytes*(yearDays-days)
				continue
			}
			grown[name] = size{grown[name].rows + diff.rows, grown[name].bytes + diff.bytes}
			now[name] = size{now[name].rows + a.rows, now[name].bytes + a.bytes}
		}
		for _, t := range c.Tables {
			row := comparison{cluster: c.Name, table: t.Name, days: days, actual: grown[t.Name],
				estimated: size{t.rowsPerDay(s), t.bytesPerDay(s)}}
			if _, ok := now[t.Name]; !ok {
				return nil, fmt.Errorf("뒤 CSV의 %s에 %s 표가 없음", strings.Join(c.Databases, ", "), t.Name)
			}
			if t.KeepDays > 0 && days > float64(t.KeepDays) {
				row.actual = size{now[t.Name].rows / float64(t.KeepDays), now[t.Name].bytes / float64(t.KeepDays)}
			}
			row.year = t.FixedBytes + row.actual.bytes*t.daysKept()
			if t.Per == "" {
				row.year = now[t.Name].bytes + row.actual.bytes*(yearDays-days)
			}
			out = append(out, row)
		}
		if !slices.ContainsFunc(c.Tables, func(t table) bool { return t.Name == "*" }) {
			out = append(out, rest)
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("뒤 CSV에 model.yaml의 DB가 하나도 없음")
	}
	return out, nil
}

func writeComparison(out io.Writer, rows []comparison) {
	fmt.Fprintln(out, "| 클러스터 | 표 | 기간 | 하루 행(산정) | 하루 행(실제) | 하루 증가(산정) | 하루 증가(실제) | 실제/산정 | 이 속도의 1년 뒤 크기 |")
	fmt.Fprintln(out, "|---|---|---|---|---|---|---|---|---|")
	for _, r := range rows {
		name, ratio := "`"+r.table+"`", "산정에 없음"
		switch {
		case r.unplanned:
			name = "나머지 표"
		case r.table == "*":
			name = "DB 전체"
		}
		if r.estimated.bytes > 0 {
			ratio = fmt.Sprintf("%.2f", r.actual.bytes/r.estimated.bytes)
		}
		fmt.Fprintf(out, "| %s-pg | %s | %.0f일 | %.0f | %.0f | %.1fMB | %.1fMB | %s | %.1fGB |\n", r.cluster, name, r.days,
			r.estimated.rows, r.actual.rows, r.estimated.bytes/mb, r.actual.bytes/mb, ratio, r.year/gb)
	}
}
