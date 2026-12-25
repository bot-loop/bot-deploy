package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"regexp"
	"strconv"

	"go.yaml.in/yaml/v3"
)

const (
	yearDays = 365
	mb       = 1e6
	gb       = 1e9
	// archive_timeout이 60초이고 heartbeat가 1분마다 쓰므로 부하가 없어도 16MiB 세그먼트가 1분에 하나씩 생긴다.
	idleWALPerHour = 60 * 16 << 20
)

type model struct {
	Headroom  float64             `yaml:"headroom"`
	Scenarios map[string]scenario `yaml:"scenarios"`
	WAL       struct {
		MaxSizeBytes float64 `yaml:"maxSizeBytes"`
		PeakFactor   float64 `yaml:"peakFactor"`
	} `yaml:"wal"`
	BackupCompression float64   `yaml:"backupCompression"`
	Clusters          []cluster `yaml:"clusters"`
}

type scenario struct {
	Title       string             `yaml:"title"`
	PerDay      map[string]float64 `yaml:"perDay"`
	BackupDays  int                `yaml:"backupDays"`
	FullEvery   int                `yaml:"fullEveryDays"`
	Differences bool               `yaml:"dailyDifferential"`
}

type cluster struct {
	Name      string   `yaml:"name"`
	Databases []string `yaml:"databases"`
	WALRatio  float64  `yaml:"walRatio"`
	Tables    []table  `yaml:"tables"`
}

// table의 행 하나는 Per 한 건마다 Rows개 생기고 KeepDays 뒤에 지워진다. KeepDays가 0이면 지우는 작업이 없다.
// Name이 *이면 DB 전체를 한 줄로 본다.
type table struct {
	Name       string  `yaml:"name"`
	Per        string  `yaml:"per"`
	Rows       float64 `yaml:"rows"`
	DataBytes  float64 `yaml:"dataBytes"`
	IndexBytes float64 `yaml:"indexBytes"`
	KeepDays   int     `yaml:"keepDays"`
	FixedBytes float64 `yaml:"fixedBytes"`
	Basis      string  `yaml:"basis"`
}

func (t table) rowsPerDay(s scenario) float64 { return s.PerDay[t.Per] * t.Rows }

func (t table) bytesPerDay(s scenario) float64 {
	return t.rowsPerDay(s) * (t.DataBytes + t.IndexBytes)
}

// daysKept는 1년 뒤에 남아 있는 날 수다.
func (t table) daysKept() float64 {
	if t.KeepDays == 0 || t.KeepDays > yearDays {
		return yearDays
	}
	return float64(t.KeepDays)
}

func parseModel(data []byte) (model, error) {
	var m model
	dec := yaml.NewDecoder(bytes.NewReader(data))
	dec.KnownFields(true)
	if err := dec.Decode(&m); err != nil {
		return m, fmt.Errorf("model.yaml: %w", err)
	}
	for _, c := range m.Clusters {
		for _, t := range c.Tables {
			where := "model.yaml: " + c.Name + "." + t.Name
			if t.Basis == "" {
				return m, errors.New(where + ": basis 없음")
			}
			for name, s := range m.Scenarios {
				if _, ok := s.PerDay[t.Per]; !ok && t.Per != "" {
					return m, fmt.Errorf("%s: 규모 %s에 %s의 하루 수가 없음", where, name, t.Per)
				}
			}
			if t.rowsPerDay(scenario{PerDay: map[string]float64{t.Per: 1}})*(t.DataBytes+t.IndexBytes)+t.FixedBytes <= 0 {
				return m, errors.New(where + ": 크기가 0")
			}
		}
	}
	return m, nil
}

// estimate의 크기는 1년 뒤의 값이고 단위는 바이트다.
type estimate struct {
	cluster   cluster
	data      float64
	index     float64
	perDay    float64 // 지우기 전의 하루 증가량
	walPerDay float64
	wal       float64 // 평소 WAL 볼륨에 있는 최대 크기
	backup    float64
}

func (e estimate) total() float64 { return e.data + e.index }

func (m model) estimate(s scenario) []estimate {
	var out []estimate
	for _, c := range m.Clusters {
		e := estimate{cluster: c}
		for _, t := range c.Tables {
			rows := t.rowsPerDay(s) * t.daysKept()
			e.data += rows*t.DataBytes + t.FixedBytes
			e.index += rows * t.IndexBytes
			e.perDay += t.bytesPerDay(s)
		}
		e.walPerDay = e.perDay * c.WALRatio
		// 아카이브가 한 시간 밀린 만큼까지를 평소로 본다.
		e.wal = m.WAL.MaxSizeBytes + max(e.walPerDay/24*m.WAL.PeakFactor, idleWALPerHour)

		// 가장 오래된 복구 시점보다 앞선 기본 백업이 하나 더 남는다.
		fulls := math.Ceil(float64(s.BackupDays)/float64(s.FullEvery)) + 1
		e.backup = fulls * e.total()
		if s.Differences {
			// 차등 백업은 전체 백업 뒤로 바뀐 것을 모두 담는다. 평균은 전체 백업 간격의 절반어치.
			e.backup += float64(s.BackupDays) * float64(s.FullEvery) / 2 * e.perDay
		}
		e.backup = (e.backup + float64(s.BackupDays)*e.walPerDay) * m.BackupCompression
		out = append(out, e)
	}
	return out
}

type volume struct{ data, wal float64 }

var quantity = regexp.MustCompile(`^([1-9][0-9]*)(Mi|Gi|Ti)$`)

func parseQuantity(s string) (float64, error) {
	match := quantity.FindStringSubmatch(s)
	if match == nil {
		return 0, fmt.Errorf("크기 형식이 아님: %q", s)
	}
	n, err := strconv.ParseFloat(match[1], 64)
	return n * map[string]float64{"Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40}[match[2]], err
}

func readVolumes(path string, m model) (map[string]volume, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var values struct {
		Postgres struct {
			Clusters map[string]struct {
				Storage string `yaml:"storageSize"`
				WAL     string `yaml:"walStorageSize"`
			} `yaml:"clusters"`
		} `yaml:"postgres"`
	}
	if err := yaml.Unmarshal(data, &values); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	out := map[string]volume{}
	for _, c := range m.Clusters {
		sizes := values.Postgres.Clusters[c.Name]
		var v volume
		if v.data, err = parseQuantity(sizes.Storage); err != nil {
			return nil, fmt.Errorf("%s: postgres.clusters.%s.storageSize: %w", path, c.Name, err)
		}
		if v.wal, err = parseQuantity(sizes.WAL); err != nil {
			return nil, fmt.Errorf("%s: postgres.clusters.%s.walStorageSize: %w", path, c.Name, err)
		}
		out[c.Name] = v
	}
	return out, nil
}

// tooSmall은 산정값에 여유 배수를 곱한 것보다 작은 볼륨을 찾는다. volumes가 없으면 보지 않는다.
func tooSmall(m model, estimates []estimate, volumes map[string]volume) []string {
	var out []string
	for _, e := range estimates {
		v, ok := volumes[e.cluster.Name]
		if !ok {
			continue
		}
		if need := e.total() * m.Headroom; v.data < need {
			out = append(out, fmt.Sprintf("%s-pg: 데이터 볼륨 %.0fGB가 산정값의 %g배인 %.0fGB보다 작음", e.cluster.Name, v.data/gb, m.Headroom, need/gb))
		}
		if need := e.wal * m.Headroom; v.wal < need {
			out = append(out, fmt.Sprintf("%s-pg: WAL 볼륨 %.0fGB가 산정값의 %g배인 %.0fGB보다 작음", e.cluster.Name, v.wal/gb, m.Headroom, need/gb))
		}
	}
	return out
}

func writeEstimate(out io.Writer, m model, s scenario, estimates []estimate, volumes map[string]volume) {
	fmt.Fprintln(out, "| 클러스터 | 표 | 하루 행 | 행 크기(데이터+인덱스) | 남는 기간 | 하루 증가 | 1년 뒤 행 | 1년 뒤 크기 | 근거 |")
	fmt.Fprintln(out, "|---|---|---|---|---|---|---|---|---|")
	for _, c := range m.Clusters {
		for _, t := range c.Tables {
			name, keep := "`"+t.Name+"`", "지우지 않음"
			if t.Name == "*" {
				name = "DB 전체"
			}
			if t.KeepDays > 0 {
				keep = fmt.Sprintf("%d일", t.KeepDays)
			}
			if t.Per == "" {
				fmt.Fprintf(out, "| %s-pg | %s | | | | | | %.1fGB | %s |\n", c.Name, name, t.FixedBytes/gb, t.Basis)
				continue
			}
			rows := t.rowsPerDay(s) * t.daysKept()
			fmt.Fprintf(out, "| %s-pg | %s | %.0f | %.0f+%.0fB | %s | %.1fMB | %.1f만 | %.1fGB | %s |\n", c.Name, name, t.rowsPerDay(s),
				t.DataBytes, t.IndexBytes, keep, t.bytesPerDay(s)/mb, rows/1e4, (rows*(t.DataBytes+t.IndexBytes)+t.FixedBytes)/gb, t.Basis)
		}
	}
	fmt.Fprintln(out)

	head, line := "| 클러스터 | 데이터 | 인덱스 | 합계 | 볼륨(%g배) | WAL 하루 | WAL 볼륨(%[1]g배) | 백업 |", "|---|---|---|---|---|---|---|---|"
	if volumes != nil {
		head += " 정한 볼륨 | 정한 WAL 볼륨 | 아카이브가 멈추면 WAL 볼륨이 차는 시간 |"
		line += "---|---|---|"
	}
	fmt.Fprintf(out, head+"\n"+line+"\n", m.Headroom)
	var backup float64
	for _, e := range estimates {
		backup += e.backup
		fmt.Fprintf(out, "| %s-pg | %.1fGB | %.1fGB | %.1fGB | %.0fGB | %.2fGB | %.0fGB | %.0fGB |", e.cluster.Name, e.data/gb, e.index/gb,
			e.total()/gb, e.total()*m.Headroom/gb, e.walPerDay/gb, e.wal*m.Headroom/gb, e.backup/gb)
		if v, ok := volumes[e.cluster.Name]; ok {
			fmt.Fprintf(out, " %.0fGB | %.0fGB | %.0f시간 |", v.data/gb, v.wal/gb, (v.wal-m.WAL.MaxSizeBytes)/max(e.walPerDay/24, idleWALPerHour))
		}
		fmt.Fprintln(out)
	}
	fmt.Fprintf(out, "\n백업 합계 %.0fGB(%d일)\n", backup/gb, s.BackupDays)
}
