// Package roles는 마이그레이션 뒤에 DB 소유자가 실행할 권한 SQL. 계약은 docs/design/roles.md
package roles

import (
	"embed"
	"errors"
	"io/fs"
)

//go:embed *.sql services/*.sql
var files embed.FS

// Grants는 DB와 서비스에 정해 둔 권한 SQL. 정하지 않은 쪽은 빠짐
func Grants(database, service string) ([]string, error) {
	var sqls []string
	for _, name := range []string{database + ".sql", "services/" + service + ".sql"} {
		sql, err := files.ReadFile(name)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		sqls = append(sqls, string(sql))
	}
	return sqls, nil
}
