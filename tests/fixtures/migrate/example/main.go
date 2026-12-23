// example은 마이그레이션 테스트의 예시 서비스. 이미지에 든 /insert.sql을 0.2초마다 실행함
package main

import (
	"context"
	"log"
	"os"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
)

func main() {
	if err := run(context.Background(), len(os.Args) > 1 && os.Args[1] == "health"); err != nil {
		log.Fatal(err)
	}
}

func run(ctx context.Context, health bool) error {
	insert, err := os.ReadFile("/insert.sql")
	if err != nil {
		return err
	}
	password, err := os.ReadFile("/run/secrets/example-password")
	if err != nil {
		return err
	}
	conf, err := pgx.ParseConfig("")
	if err != nil {
		return err
	}
	conf.Password = strings.TrimRight(string(password), "\n")
	conn, err := pgx.ConnectConfig(ctx, conf)
	if err != nil {
		return err
	}
	defer conn.Close(ctx)
	if health {
		// 커밋하지 않아 행이 남지 않음
		_, err := conn.Exec(ctx, "BEGIN; "+string(insert))
		return err
	}
	for range time.Tick(200 * time.Millisecond) {
		if _, err := conn.Exec(ctx, string(insert)); err != nil {
			return err
		}
	}
	return nil
}
