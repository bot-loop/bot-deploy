package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"strings"
	"time"
)

const (
	week        = 7 * 24 * time.Hour
	keepResults = 12
	saveLimit   = 30 * time.Second
)

// state는 클러스터마다 남기는 기록. 다시 떠도 연속 실패 수가 이어져야 함
type state struct {
	Since       time.Time `json:"since"`   // 처음 뜬 때
	Started     time.Time `json:"started"` // 마지막 리허설을 시작한 때. 끝나면 Finished가 이보다 뒤
	Finished    time.Time `json:"finished"`
	LastSuccess time.Time `json:"lastSuccess"`
	Failures    int       `json:"failures"` // 연속 실패
	Results     []result  `json:"results"`  // 최근 것이 앞
}

func (s *state) add(res result) {
	s.Finished = res.Finished
	if res.OK {
		s.Failures, s.LastSuccess = 0, res.Finished
	} else {
		s.Failures++
	}
	s.Results = slices.Insert(s.Results, 0, res)
	s.Results = s.Results[:min(len(s.Results), keepResults)]
}

func (s state) unfinished() bool { return s.Started.After(s.Finished) }

// store는 state를 보관함. 없으면 빈 값
type store interface {
	load(ctx context.Context, name string) (state, error)
	save(ctx context.Context, name string, s state) error
}

type app struct {
	conf     config
	restorer restorer
	store    store
	// publish는 지표를 내보냄
	publish func(text string) error
	standby map[string]bool
}

// slot은 now까지 온 마지막 예정 시각
func slot(now time.Time, day time.Weekday, hour int) time.Time {
	now = now.UTC()
	at := time.Date(now.Year(), now.Month(), now.Day(), hour, 0, 0, 0, time.UTC)
	at = at.AddDate(0, 0, int(day-at.Weekday()))
	if at.After(now) {
		at = at.Add(-week)
	}
	return at
}

// due는 예정 시각이 지났는데 아직 시작하지 않았는지. 멈춰 있던 동안의 예정은 뜨자마자 한 번 실행함
func due(s state, now time.Time, day time.Weekday, hour int) bool {
	last := s.Started
	if last.Before(s.Since) {
		last = s.Since
	}
	return last.Before(slot(now, day, hour))
}

// record는 리허설 하나를 실행하고 결과를 남김
func (a *app) record(ctx context.Context, c cluster) (result, error) {
	s, err := a.store.load(ctx, c.Name)
	if err != nil {
		return result{}, err
	}
	before := s.Started
	// 시작을 남기지 못하면 실행하지 않음. 결과를 쓰지 못한 채 복구를 되풀이할 수 있음
	s.Started = time.Now().UTC()
	if err := a.store.save(ctx, c.Name, s); err != nil {
		return result{}, err
	}
	res, err := rehearse(ctx, a.restorer, c, nil, a.conf.Timeout.Duration)
	// 끝내는 중이어도 기록은 남김
	save, cancel := context.WithTimeout(context.Background(), saveLimit)
	defer cancel()
	if err != nil {
		s.Started = before
		return res, errors.Join(err, a.store.save(save, c.Name, s))
	}
	s.add(res)
	slog.Info("리허설 끝", "result", res)
	return res, a.store.save(save, c.Name, s)
}

func (a *app) serve(ctx context.Context) error {
	a.standby = map[string]bool{}
	if err := a.resume(ctx); err != nil {
		return err
	}
	for {
		for _, c := range a.conf.Clusters {
			if err := a.tick(ctx, c); err != nil && ctx.Err() == nil {
				slog.Error("리허설을 실행하지 못함", "cluster", c.Name+"-pg", "error", err.Error())
			}
			if ctx.Err() != nil {
				return nil
			}
		}
		if err := a.report(ctx); err != nil {
			slog.Error("지표를 내지 못함", "error", err.Error())
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(time.Minute):
		}
	}
}

// resume은 앞 프로세스가 남긴 인스턴스를 지우고, 결과 없이 죽은 리허설을 실패로 셈
func (a *app) resume(ctx context.Context) error {
	for _, c := range a.conf.Clusters {
		if err := a.restorer.clean(ctx, c.Name); err != nil {
			return fmt.Errorf("%s: %w", c.Name, err)
		}
		s, err := a.store.load(ctx, c.Name)
		if err != nil {
			return err
		}
		changed := false
		if s.Since.IsZero() {
			s.Since, changed = time.Now().UTC(), true
		}
		if s.unfinished() {
			res := result{Cluster: c.Name + "-pg", Started: s.Started}
			res.settle(errors.New("끝나기 전에 프로세스가 멈춤"))
			s.add(res)
			changed = true
			slog.Error("리허설 실패", "result", res)
		}
		if changed {
			if err := a.store.save(ctx, c.Name, s); err != nil {
				return err
			}
		}
	}
	return a.report(ctx)
}

func (a *app) tick(ctx context.Context, c cluster) error {
	s, err := a.store.load(ctx, c.Name)
	if err != nil || !due(s, time.Now(), a.conf.Weekday, a.conf.Hour) {
		return err
	}
	_, err = a.record(ctx, c)
	if errors.Is(err, errStandby) {
		if !a.standby[c.Name] {
			slog.Info(errStandby.Error(), "cluster", c.Name+"-pg")
		}
		a.standby[c.Name] = true
		return nil
	}
	a.standby[c.Name] = false
	if errors.Is(err, errBusy) {
		return nil
	}
	return err
}

func (a *app) report(ctx context.Context) error {
	states := map[string]state{}
	for _, c := range a.conf.Clusters {
		if a.standby[c.Name] {
			continue
		}
		s, err := a.store.load(ctx, c.Name)
		if err != nil {
			return err
		}
		states[c.Name+"-pg"] = s
	}
	return a.publish(metrics(states))
}

// metrics는 Prometheus 텍스트 형식. 라벨 cluster는 다른 Postgres 지표와 같음
func metrics(states map[string]state) string {
	names := make([]string, 0, len(states))
	for name := range states {
		names = append(names, name)
	}
	slices.Sort(names)
	var b strings.Builder
	gauge := func(name, help string, value func(state) (float64, bool)) {
		fmt.Fprintf(&b, "# HELP bot_platform_restore_check_%s %s\n# TYPE bot_platform_restore_check_%[1]s gauge\n", name, help)
		for _, c := range names {
			if v, ok := value(states[c]); ok {
				fmt.Fprintf(&b, "bot_platform_restore_check_%s{cluster=%q} %.15g\n", name, c, v)
			}
		}
	}
	latest := func(s state) (result, bool) {
		i := slices.IndexFunc(s.Results, func(r result) bool { return r.OK })
		if i < 0 {
			return result{}, false
		}
		return s.Results[i], true
	}
	gauge("consecutive_failures", "연속으로 실패한 리허설 수", func(s state) (float64, bool) { return float64(s.Failures), true })
	gauge("last_run_timestamp_seconds", "마지막 리허설이 끝난 때. 아직 없으면 처음 뜬 때", func(s state) (float64, bool) {
		if s.Finished.IsZero() {
			return float64(s.Since.Unix()), true
		}
		return float64(s.Finished.Unix()), true
	})
	gauge("duration_seconds", "마지막으로 성공한 리허설에서 복구한 인스턴스가 접속을 받기까지 걸린 시간", func(s state) (float64, bool) {
		r, ok := latest(s)
		return r.RestoreSeconds, ok
	})
	gauge("size_bytes", "마지막으로 성공한 리허설에서 복구한 DB의 크기", func(s state) (float64, bool) {
		r, ok := latest(s)
		return float64(r.SizeBytes), ok
	})
	return b.String()
}
