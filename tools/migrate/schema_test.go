package main

import (
	"slices"
	"testing"
)

func TestBreaking(t *testing.T) {
	base := func() schema {
		return schema{
			"public.items": {columns: map[string]column{
				"id":   {typ: "bigint", required: true},
				"note": {typ: "text"},
			}},
			"public.items_202612": {partition: true, columns: map[string]column{"id": {typ: "bigint"}}},
		}
	}
	for _, tt := range []struct {
		name   string
		change func(schema)
		want   []string
	}{
		{"변경 없음", func(schema) {}, nil},
		{"표 이름 변경", func(s schema) {
			s["public.things"] = s["public.items"]
			delete(s, "public.items")
		}, []string{"public.items: 표가 사라짐"}},
		{"열 이름 변경", func(s schema) {
			c := s["public.items"].columns
			c["memo"] = c["note"]
			delete(c, "note")
		}, []string{"public.items.note: 열이 사라짐"}},
		{"타입 변경", func(s schema) {
			s["public.items"].columns["note"] = column{typ: "character varying(10)"}
		}, []string{"public.items.note: 타입 변경"}},
		{"기본값 없는 NOT NULL 열 추가", func(s schema) {
			s["public.items"].columns["source"] = column{typ: "text", required: true}
		}, []string{"public.items.source: 기본값 없는 NOT NULL"}},
		{"있던 열을 NOT NULL로 변경", func(s schema) {
			s["public.items"].columns["note"] = column{typ: "text", required: true}
		}, []string{"public.items.note: 기본값 없는 NOT NULL"}},
		{"둘 이상이면 이름순", func(s schema) {
			delete(s["public.items"].columns, "note")
			delete(s["public.items"].columns, "id")
		}, []string{"public.items.id: 열이 사라짐", "public.items.note: 열이 사라짐"}},
		{"파티션 삭제", func(s schema) { delete(s, "public.items_202612") }, nil},
		{"null을 받는 열 추가", func(s schema) {
			s["public.items"].columns["source"] = column{typ: "text"}
		}, nil},
		{"NOT NULL 해제", func(s schema) {
			s["public.items"].columns["id"] = column{typ: "bigint"}
		}, nil},
		{"새 표의 NOT NULL 열", func(s schema) {
			s["public.new"] = table{columns: map[string]column{"id": {typ: "bigint", required: true}}}
		}, nil},
	} {
		after := base()
		tt.change(after)
		var got []string
		for _, c := range breaking(base(), after) {
			got = append(got, c.String())
		}
		if !slices.Equal(got, tt.want) {
			t.Errorf("%s: %q, 기대값 %q", tt.name, got, tt.want)
		}
	}
}
