package main

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

type file struct {
	version int
	name    string
	sql     string
	sum     string
	after   int        // 축소 파일이 가리키는 확장 파일의 번호. 0이면 확장 파일
	index   *indexFile // no-transaction 파일만
}

// indexFile은 만들 인덱스. 지우는 파일이면 두 값이 비어 있음
type indexFile struct{ table, name string }

var (
	fileName      = regexp.MustCompile(`^([0-9]{4})_[a-z0-9_]+\.sql$`)
	directive     = regexp.MustCompile(`(?i)^--\s*bot-migrate\b`)
	contractLine  = regexp.MustCompile(`^-- bot-migrate: contract after=([0-9]{4})$`)
	timeoutName   = regexp.MustCompile(`(?i)(lock|statement)_timeout`)
	createIndex   = regexp.MustCompile(`(?is)^CREATE\s+(?:UNIQUE\s+)?INDEX\s+CONCURRENTLY\s+IF\s+NOT\s+EXISTS\s+([a-z_][a-z0-9_]*)\s+ON\s+([a-z_][a-z0-9_]*(?:\.[a-z_][a-z0-9_]*)?)[\s(]`)
	dropIndex     = regexp.MustCompile(`(?is)^DROP\s+INDEX\s+CONCURRENTLY\s+IF\s+EXISTS\s+[a-z_][a-z0-9_.]*\s*;?\s*$`)
	noTransaction = "-- bot-migrate: no-transaction"
)

// load는 폴더를 읽어 이름, 번호, 지시문을 검사함. DB에 접속하지 않음
func load(dir string) ([]file, error) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil, err
	}
	if len(entries) == 0 {
		return nil, fmt.Errorf("%s: 마이그레이션 파일이 없음", dir)
	}
	var files []file
	for i, entry := range entries {
		m := fileName.FindStringSubmatch(entry.Name())
		if m == nil {
			return nil, fmt.Errorf("%s: 파일 이름이 NNNN_이름.sql이 아님", entry.Name())
		}
		version, err := strconv.Atoi(m[1])
		if err != nil {
			return nil, err
		}
		if version != i+1 {
			return nil, fmt.Errorf("%s: 번호가 이어지지 않음. 기대값 %04d", entry.Name(), i+1)
		}
		content, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		if err != nil {
			return nil, err
		}
		f, err := parse(version, entry.Name(), string(content))
		if err != nil {
			return nil, fmt.Errorf("%s: %w", entry.Name(), err)
		}
		files = append(files, f)
	}
	return files, nil
}

func parse(version int, name, sql string) (file, error) {
	sum := sha256.Sum256([]byte(sql))
	f := file{version: version, name: name, sql: sql, sum: hex.EncodeToString(sum[:])}
	if timeoutName.MatchString(sql) {
		return f, fmt.Errorf("시간 상한을 바꿀 수 없음")
	}

	found, body := header(sql)
	if len(found) > 1 {
		return f, fmt.Errorf("지시문이 둘 이상임")
	}
	if len(found) == 0 {
		return f, nil
	}
	if found[0] == noTransaction {
		if m := createIndex.FindStringSubmatch(body); m != nil {
			f.index = &indexFile{table: strings.ToLower(m[2]), name: strings.ToLower(m[1])}
			return f, nil
		}
		if dropIndex.MatchString(body) {
			f.index = &indexFile{}
			return f, nil
		}
		return f, fmt.Errorf("no-transaction 파일은 CREATE INDEX CONCURRENTLY IF NOT EXISTS나 DROP INDEX CONCURRENTLY IF EXISTS 하나만 씀")
	}
	m := contractLine.FindStringSubmatch(found[0])
	if m == nil {
		return f, fmt.Errorf("모르는 지시문: %s", found[0])
	}
	after, err := strconv.Atoi(m[1])
	if err != nil {
		return f, err
	}
	if after < 1 || after >= version {
		return f, fmt.Errorf("after=%s: 자기보다 앞 번호가 아님", m[1])
	}
	f.after = after
	return f, nil
}

// header는 첫 SQL보다 앞의 주석 줄에서 지시문을 찾고 나머지 SQL을 돌려줌
func header(sql string) (found []string, body string) {
	for sql != "" {
		line, rest, _ := strings.Cut(sql, "\n")
		line = strings.TrimSpace(line)
		if line != "" && !strings.HasPrefix(line, "--") {
			break
		}
		if directive.MatchString(line) {
			found = append(found, line)
		}
		sql = rest
	}
	return found, strings.TrimSpace(sql)
}
