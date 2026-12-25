package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

// 운영 DB의 WAL 하나가 보관되기를 기다리는 시간. archive_timeout 60초와 전송 시간, 경보가 울리는 5분보다 김
const archiveLimit = 10 * time.Minute

var (
	errStandby = errors.New("운영 DB가 대기라 리허설하지 않음")
	errBusy    = errors.New("다른 리허설이 실행 중")
)

// restorer는 원격 백업을 새 인스턴스에 복구함. 운영 인스턴스를 가리킬 인자가 없음
type restorer interface {
	// restore는 새 인스턴스가 접속을 받을 때까지 기다림. 이미 다른 리허설이 있으면 errBusy
	restore(ctx context.Context, name string, target *time.Time) error
	open(ctx context.Context, name, db string) (*pgx.Conn, error)
	// clean은 restore가 만든 것을 지움. 없으면 아무것도 하지 않음
	clean(ctx context.Context, name string) error
}

type result struct {
	Cluster        string     `json:"cluster"`
	OK             bool       `json:"ok"`
	Started        time.Time  `json:"started"`
	Finished       time.Time  `json:"finished"`
	Target         *time.Time `json:"target,omitempty"`
	RestoreSeconds float64    `json:"restoreSeconds,omitempty"`
	SizeBytes      int64      `json:"sizeBytes,omitempty"`
	Checks         []check    `json:"checks,omitempty"`
	Error          string     `json:"error,omitempty"`
}

func (r *result) settle(err error) {
	if err != nil {
		if r.Error != "" {
			r.Error += "; "
		}
		r.Error += err.Error()
	}
	r.OK = r.Error == "" && len(r.Checks) > 0
	for _, c := range r.Checks {
		if c.Status == statusFail {
			r.OK = false
		}
	}
	r.Finished = time.Now().UTC()
}

// rehearse는 클러스터 하나를 복구하고 확인한 뒤 지움. 오류는 리허설을 하지 않았다는 뜻이고 실패는 result에 있음
func rehearse(ctx context.Context, r restorer, c cluster, target *time.Time, limit time.Duration) (result, error) {
	res := result{Cluster: c.Name + "-pg", Started: time.Now().UTC(), Target: target}
	run, cancel := context.WithTimeoutCause(ctx, limit, fmt.Errorf("%s 안에 끝나지 않음", limit))
	defer cancel()

	created := false
	err := func() error {
		var base map[string]facts
		if target == nil {
			var err error
			if base, err = readBaseline(run, c); err != nil {
				return err
			}
		}
		started := time.Now()
		err := r.restore(run, c.Name, target)
		created = !errors.Is(err, errBusy) // 남의 인스턴스는 지우지 않음
		if err != nil {
			return fmt.Errorf("복구 실패: %w", err)
		}
		res.RestoreSeconds = time.Since(started).Round(100 * time.Millisecond).Seconds()
		slog.Info("복구 완료", "cluster", res.Cluster, "seconds", res.RestoreSeconds)
		return inspect(run, r, c, base, target, started, &res)
	}()
	if errors.Is(err, errStandby) || errors.Is(err, errBusy) {
		return res, err
	}
	if run.Err() != nil {
		err = errors.Join(context.Cause(run), err)
	}
	if created {
		err = errors.Join(err, cleanUp(r, c.Name))
	}
	if ctx.Err() != nil { // 프로세스를 끝내는 중
		return res, errors.Join(ctx.Err(), err)
	}
	res.settle(err)
	return res, nil
}

// cleanUp은 부른 쪽이 취소됐어도 끝까지 지움
func cleanUp(r restorer, name string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	if err := r.clean(ctx, name); err != nil {
		return fmt.Errorf("복구한 인스턴스를 지우지 못함: %w", err)
	}
	return nil
}

// readBaseline은 운영 DB의 지금 값을 읽고, 그 값까지의 WAL이 저장소에 보관되기를 기다림
func readBaseline(ctx context.Context, c cluster) (map[string]facts, error) {
	base := map[string]facts{}
	var segment string
	for i, db := range c.Databases {
		err := func() error {
			conn, err := openProduction(ctx, c, db)
			if err != nil {
				return err
			}
			defer closeDB(conn)
			if i == 0 {
				var standby bool
				if err := conn.QueryRow(ctx, "SELECT pg_is_in_recovery()").Scan(&standby); err != nil {
					return err
				}
				if standby {
					return errStandby
				}
			}
			if base[db], err = readFacts(ctx, conn); err != nil {
				return err
			}
			if i < len(c.Databases)-1 {
				return nil
			}
			if err := conn.QueryRow(ctx, "SELECT pg_walfile_name(pg_current_wal_insert_lsn())").Scan(&segment); err != nil {
				return err
			}
			slog.Info("운영 DB의 기준을 읽음", "cluster", c.Name+"-pg", "wal", segment)
			return waitArchived(ctx, conn, segment, archiveLimit)
		}()
		if err != nil {
			return nil, fmt.Errorf("운영 DB의 기준: %w", err)
		}
	}
	return base, nil
}

func waitArchived(ctx context.Context, conn *pgx.Conn, segment string, limit time.Duration) error {
	ctx, cancel := context.WithTimeoutCause(ctx, limit, fmt.Errorf("WAL %s가 %s 안에 보관되지 않음", segment, limit))
	defer cancel()
	for {
		var done bool
		// 앞 8자는 타임라인. 이력 파일(.history)은 이름이 짧아 뺌
		err := conn.QueryRow(ctx, `SELECT coalesce(last_archived_wal ~ '^[0-9A-F]{24}' AND left(last_archived_wal, 24) >= $1, false)
			FROM pg_stat_archiver`, segment).Scan(&done)
		if ctx.Err() != nil {
			return context.Cause(ctx)
		}
		if err != nil || done {
			return err
		}
		select {
		case <-ctx.Done():
			return context.Cause(ctx)
		case <-time.After(2 * time.Second):
		}
	}
}

// inspect는 복구한 인스턴스를 확인해 res.Checks를 채움. 돌려주는 오류는 확인하지 못했다는 뜻
func inspect(ctx context.Context, r restorer, c cluster, base map[string]facts, target *time.Time, started time.Time, res *result) error {
	conn, err := r.open(ctx, c.Name, "postgres")
	if err != nil {
		return err
	}
	var at time.Time
	err = conn.QueryRow(ctx, "SELECT at FROM ops.heartbeat").Scan(&at)
	closeDB(conn)
	if err != nil {
		return fmt.Errorf("heartbeat: %w", err)
	}
	res.Checks = append(res.Checks, checkHeartbeat(at, started, target))

	for _, db := range c.Databases {
		if err := inspectDB(ctx, r, c, db, base, res); err != nil {
			return fmt.Errorf("복구한 DB %s: %w", db, err)
		}
	}
	return nil
}

func inspectDB(ctx context.Context, r restorer, c cluster, db string, base map[string]facts, res *result) error {
	conn, err := r.open(ctx, c.Name, db)
	if err != nil {
		return err
	}
	defer closeDB(conn)
	var size int64
	if err := conn.QueryRow(ctx, "SELECT pg_database_size(current_database())").Scan(&size); err != nil {
		return err
	}
	res.SizeBytes += size
	got, err := readFacts(ctx, conn)
	if err != nil {
		return err
	}
	var after map[string]tableStat
	want, compared := base[db]
	if compared {
		if after, err = readStats(ctx, c, db); err != nil {
			return fmt.Errorf("운영 DB의 통계: %w", err)
		}
	}
	add := func(found check) {
		found.Name = db + "." + found.Name
		res.Checks = append(res.Checks, found)
	}
	add(checkRows(want, got, after, compared))
	if want.head != nil || got.head != nil {
		if got.head == nil {
			add(check{"action_log", statusFail, "액션 기록 표가 없음"})
		} else {
			found, err := readChain(ctx, conn, want.head)
			if err != nil {
				return fmt.Errorf("액션 기록: %w", err)
			}
			add(found)
		}
	} else if db == "ontology" {
		add(check{"action_log", statusNone, "액션 기록 표가 아직 없음"})
	}
	if found, ok := checkDefinitions(db, want, got); ok {
		add(found)
	}
	if found, ok := checkInbox(db, want, got); ok {
		add(found)
	}
	if c.Name == "temporal" {
		add(checkTemporal(want, got, compared))
	}
	return nil
}

func readStats(ctx context.Context, c cluster, db string) (map[string]tableStat, error) {
	conn, err := openProduction(ctx, c, db)
	if err != nil {
		return nil, err
	}
	defer closeDB(conn)
	tables, err := readTables(ctx, conn)
	found := map[string]tableStat{}
	for _, t := range tables {
		found[t.name] = t.stat
	}
	return found, err
}

func checkRows(want, got facts, after map[string]tableStat, compared bool) check {
	var total int64
	restored := map[string]int64{}
	for name, t := range got.tables {
		restored[name] = t.rows
		total += t.rows
	}
	summary := fmt.Sprintf("표 %d개, %d행", len(restored), total)
	switch {
	case !compared:
		return check{"rows", statusNone, summary + ". 시점 복구라 운영과 대조하지 않음"}
	case len(want.tables) == 0:
		return check{"rows", statusNone, "운영에 표가 없음"}
	}
	return judge("rows", compareRows(want.tables, restored, after), summary)
}

func checkDefinitions(db string, want, got facts) (check, bool) {
	if len(want.definitions)+len(got.definitions) == 0 {
		return check{"definitions", statusNone, "적용한 마이그레이션이 없음"}, db == "ontology"
	}
	var problems []string
	for _, line := range missing(want.definitions, got.definitions) {
		problems = append(problems, strings.Join(strings.Fields(line)[:2], " ")+"가 없거나 내용이 다름")
	}
	last := ""
	if n := len(got.definitions); n > 0 {
		last = ", 마지막 " + strings.Join(strings.Fields(got.definitions[n-1])[:2], " ")
	}
	return judge("definitions", problems, fmt.Sprintf("마이그레이션 %d개%s", len(got.definitions), last)), true
}

func checkInbox(db string, want, got facts) (check, bool) {
	switch {
	case !want.hasInbox && !got.hasInbox:
		return check{"inbox", statusNone, "inbox 표가 아직 없음"}, db == "runtime"
	case want.inbox == nil && got.inbox == nil:
		return check{"inbox", statusNone, "받은 이벤트가 없음"}, true
	case got.inbox == nil:
		return check{"inbox", statusFail, "받은 이벤트가 없음. 운영의 마지막은 " + stamp(want.inbox)}, true
	case want.inbox != nil && got.inbox.Before(*want.inbox):
		return check{"inbox", statusFail, fmt.Sprintf("마지막 이벤트 %s, 운영은 %s", stamp(got.inbox), stamp(want.inbox))}, true
	}
	return check{"inbox", statusOK, "마지막 이벤트 " + stamp(got.inbox)}, true
}

func stamp(t *time.Time) string { return t.UTC().Format(time.RFC3339) }

func checkTemporal(want, got facts, compared bool) check {
	switch {
	case got.schema == "" && (want.schema != "" || !compared):
		return check{"schema", statusFail, "Temporal 스키마가 없음"}
	case got.schema == "":
		return check{"schema", statusNone, "DB는 열렸고 Temporal 스키마는 아직 없음"}
	case compared && got.schema != want.schema:
		return check{"schema", statusFail, fmt.Sprintf("Temporal 스키마 %s, 운영은 %q", got.schema, want.schema)}
	}
	return check{"schema", statusOK, "Temporal 스키마 " + got.schema}
}
