package main

import (
	"crypto/sha256"
	"encoding/binary"
	"fmt"
	"slices"
	"strings"
	"time"
)

const (
	statusOK   = "ok"
	statusFail = "fail"
	statusNone = "none" // 운영에도 대상이 없어 볼 것이 없음

	// 복구한 heartbeat가 복구를 시작한 때보다 이만큼 넘게 오래되면 실패. 데이터센터 장애의 RPO와 같음
	heartbeatLimit = 5 * time.Minute
	// 시점 복구에서 목표와 heartbeat의 차이. compose/postgres/entrypoint.sh의 PG_RESTORE_MAX_GAP과 같음
	targetGap = 2 * time.Minute

	maxDetails = 10
)

type check struct {
	Name   string `json:"name"`
	Status string `json:"status"`
	Detail string `json:"detail"`
}

// judge는 문제가 있으면 문제를, 없으면 요약을 적음
func judge(name string, problems []string, summary string) check {
	if len(problems) == 0 {
		return check{name, statusOK, summary}
	}
	shown := problems[:min(len(problems), maxDetails)]
	text := strings.Join(shown, ", ")
	if rest := len(problems) - len(shown); rest > 0 {
		text += fmt.Sprintf(" 외 %d건", rest)
	}
	return check{name, statusFail, text}
}

// tableStat은 표가 만들어진 뒤 더해지고 지워진 행의 누적 수. 롤백한 것도 셈
type tableStat struct{ inserted, deleted int64 }

type tableRows struct {
	tableStat
	rows int64
}

// compareRows는 복구한 행 수가 기준 뒤에 운영 DB가 바뀐 만큼의 범위 안인지 봄.
// base는 복구한 시점보다 앞, after는 뒤에 읽은 값이라 그 사이의 행 수는 이 범위를 벗어날 수 없음
func compareRows(base map[string]tableRows, restored map[string]int64, after map[string]tableStat) []string {
	var problems []string
	for name, was := range base {
		now, alive := after[name]
		got, found := restored[name]
		switch {
		case !alive: // 그동안 운영에서 지운 표. 지난 파티션
		case !found:
			problems = append(problems, name+": 표가 없음")
		case now.inserted < was.inserted || now.deleted < was.deleted:
			problems = append(problems, name+": 운영 DB의 통계가 초기화돼 대조하지 못함")
		default:
			low := was.rows - (now.deleted - was.deleted)
			high := was.rows + (now.inserted - was.inserted)
			if got < low || got > high {
				problems = append(problems, fmt.Sprintf("%s: %d행, 기대 %s", name, got, span(max(low, 0), high)))
			}
		}
	}
	slices.Sort(problems)
	return problems
}

func span(low, high int64) string {
	if low == high {
		return fmt.Sprint(low)
	}
	return fmt.Sprintf("%d~%d", low, high)
}

// checkHeartbeat는 복구된 마지막 heartbeat가 복구 시작이나 목표 시각에 가까운지 봄
func checkHeartbeat(at, started time.Time, target *time.Time) check {
	var problems []string
	from, limit, base := started, heartbeatLimit, "복구 시작"
	if target != nil {
		from, limit, base = *target, targetGap, "목표 시각"
		if at.After(from) {
			problems = append(problems, "목표 시각 뒤의 heartbeat가 있음")
		}
	}
	gap := from.Sub(at)
	summary := fmt.Sprintf("%s, %s보다 %d초 앞", at.UTC().Format(time.RFC3339), base, int(gap.Seconds()))
	if gap > limit {
		problems = append(problems, fmt.Sprintf("%s. 상한 %d초", summary, int(limit.Seconds())))
	}
	return judge("heartbeat", problems, summary)
}

// chainRow는 ontology의 action_log 한 행. 해시의 형식은 그 저장소의 action_log_hash()와 같음
type chainRow struct {
	seq                int64
	ref                [16]byte
	kind               string
	digest, prev, hash []byte
}

func (r chainRow) sum() []byte {
	b := []byte("bot-loop/action-log/v1\x00")
	b = binary.BigEndian.AppendUint64(b, uint64(r.seq))
	b = append(b, r.prev...)
	b = append(b, r.ref[:]...)
	b = append(b, r.digest...)
	sum := sha256.Sum256(append(b, r.kind...))
	return sum[:]
}

// chainPoint는 연쇄의 한 자리
type chainPoint struct {
	seq  int64
	hash []byte
}

func (p chainPoint) equal(o chainPoint) bool { return p.seq == o.seq && slices.Equal(p.hash, o.hash) }

// chain은 연쇄를 처음부터 한 행씩 검사함. anchor는 복구 전에 운영 DB에서 읽은 머리.
// 뒤를 잘라 내고 머리까지 맞춰 두면 연쇄만으로는 알 수 없어 anchor와 대조함
type chain struct {
	last     chainPoint
	anchor   *chainPoint
	met      bool
	problems []string
}

func newChain(anchor *chainPoint) *chain {
	c := &chain{last: chainPoint{hash: make([]byte, sha256.Size)}, anchor: anchor}
	c.meet()
	return c
}

func (c *chain) meet() {
	if c.anchor == nil || c.anchor.seq != c.last.seq {
		return
	}
	c.met = true
	if !c.anchor.equal(c.last) {
		c.problems = append(c.problems, fmt.Sprintf("%d번: 운영 DB의 해시와 다름", c.last.seq))
	}
}

func (c *chain) add(r chainRow) {
	switch {
	case r.seq != c.last.seq+1:
		c.problems = append(c.problems, fmt.Sprintf("%d번: 앞 행이 %d번", r.seq, c.last.seq))
	case !slices.Equal(r.prev, c.last.hash):
		c.problems = append(c.problems, fmt.Sprintf("%d번: 앞 행의 해시와 다름", r.seq))
	}
	if !slices.Equal(r.hash, r.sum()) {
		c.problems = append(c.problems, fmt.Sprintf("%d번: 내용으로 계산한 해시와 다름", r.seq))
	}
	c.last = chainPoint{r.seq, r.hash}
	c.meet()
}

func (c *chain) finish(head chainPoint) check {
	if !head.equal(c.last) {
		c.problems = append(c.problems, fmt.Sprintf("머리가 %d번인데 마지막 행은 %d번", head.seq, c.last.seq))
	}
	if c.anchor != nil && !c.met {
		c.problems = append(c.problems, fmt.Sprintf("운영 DB에 있던 %d번이 없음", c.anchor.seq))
	}
	return judge("action_log", c.problems, fmt.Sprintf("해시 연쇄 %d행", c.last.seq))
}
