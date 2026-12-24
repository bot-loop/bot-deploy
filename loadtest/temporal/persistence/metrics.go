package main

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"net/http"
	"slices"
	"time"

	dto "github.com/prometheus/client_model/go"
	"github.com/prometheus/common/expfmt"
	"github.com/prometheus/common/model"
)

// stores는 저장소별 지연 히스토그램 지표다. 단위는 초다.
var stores = map[string]string{
	"persistence_latency":            "기록",
	"visibility_persistence_latency": "visibility",
}

// shardMetrics는 history shard의 잠금 지표다. lock_latency는 메모리 안의 잠금,
// semaphore_latency는 같은 shard의 앞선 DB 쓰기를 기다린 시간이다. 다른 잠금도 같은 이름을 쓰므로 operation으로 고른다.
var shardMetrics = []string{"lock_latency", "semaphore_latency"}

const shardOperation = "ShardInfo"

type series struct{ store, operation string }

// histogram은 상한별 누적 개수다. +Inf의 개수가 전체 개수다.
type histogram map[float64]float64

type histograms map[series]histogram

// snapshot은 한 시점의 지표다.
type snapshot struct {
	latency    histograms
	pools      []pool
	shardWaits map[string]histogram
}

func scrape(ctx context.Context, url string) (snapshot, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return snapshot{}, err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return snapshot{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return snapshot{}, fmt.Errorf("%s: %s", url, resp.Status)
	}
	return parse(resp.Body)
}

// parse는 서비스(frontend, history, matching, worker)별 히스토그램을 작업마다 하나로 합친다.
func parse(r io.Reader) (snapshot, error) {
	parser := expfmt.NewTextParser(model.UTF8Validation)
	families, err := parser.TextToMetricFamilies(r)
	if err != nil {
		return snapshot{}, err
	}
	out := histograms{}
	for metric, store := range stores {
		family := families[metric]
		if family == nil {
			return snapshot{}, fmt.Errorf("지표 %s가 없음", metric)
		}
		if family.GetType() != dto.MetricType_HISTOGRAM {
			return snapshot{}, fmt.Errorf("지표 %s가 히스토그램이 아님", metric)
		}
		for _, m := range family.Metric {
			key := series{store, label(m, "operation")}
			if out[key] == nil {
				out[key] = histogram{}
			}
			out[key].add(m)
			// 단위가 밀리초로 바뀌면 이 경계가 없음. 그대로 두면 모든 지연이 문턱보다 작게 나옴
			if _, ok := out[key][maxP99Millis/1000.0]; !ok {
				return snapshot{}, fmt.Errorf("지표 %s에 %dms 경계가 없음", metric, maxP99Millis)
			}
		}
	}
	return snapshot{out, pools(families), shardHistograms(families)}, nil
}

func shardHistograms(families map[string]*dto.MetricFamily) map[string]histogram {
	out := map[string]histogram{}
	for _, metric := range shardMetrics {
		h := histogram{}
		for _, m := range families[metric].GetMetric() {
			if label(m, "operation") == shardOperation {
				h.add(m)
			}
		}
		if len(h) > 0 {
			out[metric] = h
		}
	}
	return out
}

func (h histogram) add(m *dto.Metric) {
	for _, b := range m.GetHistogram().GetBucket() {
		h[b.GetUpperBound()] += float64(b.GetCumulativeCount())
	}
}

func label(m *dto.Metric, name string) string {
	for _, l := range m.Label {
		if l.GetName() == name {
			return l.GetValue()
		}
	}
	return ""
}

// pools는 서비스와 저장소마다 있는 연결 풀의 사용량이다. 상한 0은 제한 없음이다.
func pools(families map[string]*dto.MetricFamily) []pool {
	limits := map[pool]float64{}
	for _, m := range families["persistence_sql_max_open_conn"].GetMetric() {
		limits[pool{Service: label(m, "service_name"), Store: label(m, "db_kind")}] = m.GetGauge().GetValue()
	}
	var out []pool
	for _, m := range families["persistence_sql_in_use"].GetMetric() {
		p := pool{Service: label(m, "service_name"), Store: label(m, "db_kind")}
		p.InUse, p.Max = m.GetGauge().GetValue(), limits[p]
		out = append(out, p)
	}
	return out
}

// latencies는 두 시점 사이에 끝난 요청의 지연을 작업별로 구한다.
func latencies(before, after histograms) ([]latency, error) {
	var out []latency
	for key, h := range after {
		diff, err := h.since(before[key])
		if err != nil {
			return nil, err
		}
		if count := diff[math.Inf(1)]; count > 0 {
			out = append(out, latency{key.store, key.operation, count, diff.quantile(0.5) * 1000, diff.quantile(0.99) * 1000})
		}
	}
	slices.SortFunc(out, func(a, b latency) int {
		return cmp.Or(cmp.Compare(b.P99, a.P99), cmp.Compare(a.Store, b.Store), cmp.Compare(a.Operation, b.Operation))
	})
	return out, nil
}

// shardWaits는 두 시점 사이에 shard 잠금을 기다린 시간이다.
func shardWaits(before, after map[string]histogram) ([]shardWait, error) {
	var out []shardWait
	for _, metric := range shardMetrics {
		diff, err := after[metric].since(before[metric])
		if err != nil {
			return nil, err
		}
		if count := diff[math.Inf(1)]; count > 0 {
			out = append(out, shardWait{metric, count, diff.quantile(0.5) * 1000, diff.quantile(0.95) * 1000, diff.quantile(0.99) * 1000})
		}
	}
	return out, nil
}

func (h histogram) since(before histogram) (histogram, error) {
	diff := histogram{}
	for bound, n := range h {
		diff[bound] = n - before[bound]
		if diff[bound] < 0 {
			return nil, errors.New("지표가 줄어듦. 측정 중에 Temporal이 다시 시작함")
		}
	}
	return diff, nil
}

// quantile은 Prometheus의 histogram_quantile과 같은 방법으로 구간 안을 직선으로 나눈다.
// 가장 큰 유한 상한을 넘은 값은 그 상한으로 나온다.
func (h histogram) quantile(q float64) float64 {
	bounds := slices.Sorted(maps.Keys(h))
	rank := q * h[math.Inf(1)]
	var low, below float64
	for _, bound := range bounds {
		if h[bound] >= rank {
			if math.IsInf(bound, 1) {
				return low
			}
			return low + (bound-low)*(rank-below)/(h[bound]-below)
		}
		low, below = bound, h[bound]
	}
	return low
}
