package main

import (
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5/pgproto3"
)

// server는 소켓에서 접속을 받는 가짜 Postgres. 접속 인자를 넘겨주고, 조회에는 relkind 한 줄로 답함
type server struct {
	super   string // is_superuser로 알릴 값
	kind    string // 비면 행이 없음
	startup chan map[string]string
}

func startServer(t *testing.T, s *server) *local {
	t.Helper()
	// t.TempDir은 소켓 경로의 길이 상한을 넘음
	dir, err := os.MkdirTemp("", "rc")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	l, err := net.Listen("unix", filepath.Join(dir, ".s.PGSQL.5432"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	s.startup = make(chan map[string]string, 1)
	go func() {
		for {
			conn, err := l.Accept()
			if err != nil {
				return
			}
			go s.talk(conn)
		}
	}()
	return &local{localConfig{Socket: dir}}
}

func (s *server) talk(conn net.Conn) {
	defer conn.Close()
	b := pgproto3.NewBackend(conn, conn)
	first, err := b.ReceiveStartupMessage()
	if err != nil {
		return
	}
	startup, ok := first.(*pgproto3.StartupMessage)
	if !ok {
		return
	}
	s.startup <- startup.Parameters
	b.Send(&pgproto3.AuthenticationOk{})
	b.Send(&pgproto3.ParameterStatus{Name: "is_superuser", Value: s.super})
	b.Send(&pgproto3.BackendKeyData{ProcessID: 1, SecretKey: []byte{0, 0, 0, 1}})
	b.Send(&pgproto3.ReadyForQuery{TxStatus: 'I'})
	const text = 25
	for b.Flush() == nil {
		msg, err := b.Receive()
		if err != nil {
			return
		}
		switch msg.(type) {
		case *pgproto3.Parse:
			b.Send(&pgproto3.ParseComplete{})
		case *pgproto3.Describe:
			b.Send(&pgproto3.ParameterDescription{ParameterOIDs: []uint32{text}})
			b.Send(&pgproto3.RowDescription{Fields: []pgproto3.FieldDescription{{Name: []byte("relkind"), DataTypeOID: text, DataTypeSize: -1, TypeModifier: -1}}})
		case *pgproto3.Bind:
			b.Send(&pgproto3.BindComplete{})
		case *pgproto3.Execute:
			if s.kind != "" {
				b.Send(&pgproto3.DataRow{Values: [][]byte{[]byte(s.kind)}})
			}
			b.Send(&pgproto3.CommandComplete{CommandTag: []byte("SELECT 1")})
		case *pgproto3.Sync:
			b.Send(&pgproto3.ReadyForQuery{TxStatus: 'I'})
		case *pgproto3.Terminate:
			return
		}
	}
}

func TestLocalOpensAppDatabaseAsAppRole(t *testing.T) {
	for _, c := range []struct{ cluster, db, super, user string }{
		{"runtime", "runtime", "off", "runtime"},
		{"temporal", "temporal_visibility", "off", "temporal"},
		{"runtime", "postgres", "on", "postgres"},
	} {
		s := &server{super: c.super}
		conn, err := startServer(t, s).open(t.Context(), c.cluster, c.db)
		if err != nil {
			t.Fatalf("%s: %v", c.db, err)
		}
		closeDB(conn)
		got := <-s.startup
		if got["user"] != c.user || got["database"] != c.db {
			t.Errorf("%s의 %s에 %s로 %s에 접속함", c.cluster, c.db, got["user"], got["database"])
		}
		if got["restrict_nonsystem_relation_kind"] != "view, foreign-table" || got["default_transaction_read_only"] != "on" {
			t.Errorf("세션 설정: %v", got)
		}
	}
}

// 서버가 값을 알리지 않아도 거부함
func TestOpenRefusesSuperuserAppRole(t *testing.T) {
	for _, super := range []string{"on", ""} {
		conn, err := startServer(t, &server{super: super}).open(t.Context(), "runtime", "runtime")
		if err == nil {
			closeDB(conn)
			t.Fatalf("is_superuser=%q인 앱 역할로 접속함", super)
		}
		if !strings.Contains(err.Error(), "superuser라 조회하지 않음") {
			t.Fatal(err)
		}
	}
}

func TestExistsAcceptsOnlyTables(t *testing.T) {
	for _, c := range []struct {
		kind       string
		found, bad bool
	}{
		{"r", true, false}, {"p", true, false}, {"", false, false},
		{"v", false, true}, {"m", false, true}, {"f", false, true},
	} {
		conn, err := startServer(t, &server{super: "off", kind: c.kind}).open(t.Context(), "runtime", "runtime")
		if err != nil {
			t.Fatal(err)
		}
		found, err := exists(t.Context(), conn, "public.inbox")
		closeDB(conn)
		if found != c.found || (err != nil) != c.bad {
			t.Errorf("relkind %q: %v, %v", c.kind, found, err)
		}
		if c.bad && !strings.Contains(err.Error(), "public.inbox: 일반 표가 아님") {
			t.Error(err)
		}
	}
}
