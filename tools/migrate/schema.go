package main

import (
	"context"
	"slices"
	"strings"

	"github.com/jackc/pgx/v5"
)

type column struct {
	typ      string
	required bool // 기본값 없는 NOT NULL
}

type table struct {
	partition bool
	columns   map[string]column
}

type schema map[string]table

// change는 한 버전 전 서비스를 깨뜨리는 차이
type change struct {
	table, column, kind string
}

func (c change) String() string {
	if c.column == "" {
		return c.table + ": " + c.kind
	}
	return c.table + "." + c.column + ": " + c.kind
}

const (
	tableGone   = "표가 사라짐"
	columnGone  = "열이 사라짐"
	typeChanged = "타입 변경"
	nowRequired = "기본값 없는 NOT NULL"
)

const schemaQuery = `
SELECT n.nspname || '.' || c.relname, coalesce(a.attname, ''),
       coalesce(format_type(a.atttypid, a.atttypmod), ''),
       coalesce(a.attnotnull AND NOT a.atthasdef AND a.attidentity = '', false),
       c.relispartition
  FROM pg_class c
  JOIN pg_namespace n ON n.oid = c.relnamespace
  LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
 WHERE c.relkind IN ('r', 'p') AND c.relpersistence <> 't'
   AND n.nspname <> 'information_schema' AND n.nspname !~ '^pg_' AND n.nspname <> 'bot_migrate'`

func readSchema(ctx context.Context, db querier) (schema, error) {
	rows, err := db.Query(ctx, schemaQuery)
	if err != nil {
		return nil, err
	}
	s := schema{}
	var name, col string
	var c column
	var partition bool
	_, err = pgx.ForEachRow(rows, []any{&name, &col, &c.typ, &c.required, &partition}, func() error {
		if _, ok := s[name]; !ok {
			s[name] = table{partition: partition, columns: map[string]column{}}
		}
		if col != "" {
			s[name].columns[col] = c
		}
		return nil
	})
	return s, err
}

// breaking은 before의 서비스를 깨뜨리는 차이를 표·열 이름순으로 돌려줌
func breaking(before, after schema) []change {
	var found []change
	for name, old := range before {
		now, ok := after[name]
		if !ok {
			if !old.partition {
				found = append(found, change{name, "", tableGone})
			}
			continue
		}
		for col, was := range old.columns {
			is, ok := now.columns[col]
			switch {
			case !ok:
				found = append(found, change{name, col, columnGone})
			case is.typ != was.typ:
				found = append(found, change{name, col, typeChanged})
			}
		}
		for col, is := range now.columns {
			if is.required && !old.columns[col].required {
				found = append(found, change{name, col, nowRequired})
			}
		}
	}
	slices.SortFunc(found, func(a, b change) int { return strings.Compare(a.String(), b.String()) })
	return found
}
