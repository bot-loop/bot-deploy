package main

import (
	"fmt"
	"maps"
	"path"
	"slices"
	"strings"
)

var sideNames = map[side]string{helmSide: "Helm", composeSide: "Compose"}

func compareSchemaFiles(reg registry, schemas map[string]schema) []string {
	var found []string
	registered := map[string]bool{}
	for _, s := range reg.Services {
		registered[s.Name] = true
		if schemas[s.Name] == nil {
			found = append(found, fmt.Sprintf("%s: 스키마 없음: %s/%s%s", s.Name, schemaDir, s.Name, schemaSuffix))
		}
	}
	for _, name := range slices.Sorted(maps.Keys(schemas)) {
		if !registered[name] {
			found = append(found, fmt.Sprintf("%s: %s의 services에 없는 스키마", name, registryFile))
		}
	}
	return found
}

// claims는 목록에 등록한 컨테이너를 센다. 등록하지 않았거나 두 번 등록한 것을 찾는 데 쓴다.
type claims map[side]map[string]int

func (c claims) match(units map[side][]unit, on side, pattern string) []unit {
	var matched []unit
	for _, u := range units[on] {
		if ok, _ := path.Match(pattern, u.id); ok {
			matched = append(matched, u)
			c[on][u.id]++
		}
	}
	return matched
}

func compare(reg registry, images map[string]string, schemas map[string]schema, units map[side][]unit) []string {
	var found []string
	seen := claims{helmSide: {}, composeSide: {}}
	for _, s := range reg.Services {
		for _, on := range sides {
			report := func(format string, args ...any) {
				found = append(found, s.Name+": "+sideNames[on]+" "+fmt.Sprintf(format, args...))
			}
			var missing []string
			extensionsDiffer := false
			for _, pattern := range s.patterns(on) {
				matched := seen.match(units, on, pattern)
				if len(matched) == 0 {
					missing = append(missing, pattern)
				}
				for _, u := range matched {
					if want := images[s.Image]; u.image != want {
						report("%s 이미지 다름: %q, versions.yaml은 %q", u.id, u.image, want)
					}
					if sch, ok := schemas[s.Name]; ok {
						for _, line := range compareEnv(sch, on, u) {
							report("%s %s", u.id, line)
						}
					}
					if s.Extensions != nil && !slices.Equal(u.preload, slices.Sorted(slices.Values(s.Extensions.Names))) {
						extensionsDiffer = true
						if s.Extensions.Pending[on] == 0 {
							report("%s 불러오는 확장이 다름: [%s], 기대값 [%s]", u.id,
								strings.Join(u.preload, " "), strings.Join(s.Extensions.Names, " "))
						}
					}
				}
			}
			issue := s.Pending[on]
			if issue == 0 {
				for _, pattern := range missing {
					report("%s 없음", pattern)
				}
			}
			if issue != 0 && len(missing) == 0 {
				report("정의가 모두 있음. %s에서 pending(#%d)을 지울 것", registryFile, issue)
			}
			if s.Extensions != nil && s.Extensions.Pending[on] != 0 && len(missing) == 0 && !extensionsDiffer {
				report("확장이 같음. %s에서 extensions.pending(#%d)을 지울 것", registryFile, s.Extensions.Pending[on])
			}
		}
	}
	for _, s := range reg.Single {
		on, pattern := s.where()
		matched := seen.match(units, on, pattern)
		if len(matched) == 0 {
			found = append(found, fmt.Sprintf("single: %s %s 없음", sideNames[on], pattern))
		}
		for _, u := range matched {
			if want := images[s.Image]; u.image != want {
				found = append(found, fmt.Sprintf("single: %s %s 이미지 다름: %q, versions.yaml은 %q", sideNames[on], u.id, u.image, want))
			}
		}
	}
	for _, on := range sides {
		for _, u := range units[on] {
			switch n := seen[on][u.id]; {
			case n == 0:
				found = append(found, fmt.Sprintf("%s: %s에 없는 컨테이너: %s", sideNames[on], registryFile, u.id))
			case n > 1:
				found = append(found, fmt.Sprintf("%s: %s에 %d번 등록한 컨테이너: %s", sideNames[on], registryFile, n, u.id))
			}
		}
	}
	return found
}

// compareEnv는 컨테이너의 환경 변수 키 집합과 값의 형식을 스키마와 비교한다. 비밀값일 수 있어 값은 출력하지 않는다.
func compareEnv(sch schema, on side, u unit) []string {
	var found []string
	if u.envFrom {
		found = append(found, "envFrom은 키를 알 수 없어 쓰지 않음")
	}
	keys := map[string]bool{}
	for key := range u.env {
		keys[key] = true
	}
	for key := range sch {
		keys[key] = true
	}
	for _, key := range slices.Sorted(maps.Keys(keys)) {
		p, known := sch[key]
		value, present := u.env[key]
		wanted := known && (p.Only == "" || p.Only == on)
		switch {
		case !present && wanted:
			found = append(found, "환경 변수 없음: "+key)
		case !present:
		case !known:
			found = append(found, "스키마에 없는 환경 변수: "+key)
		case !wanted:
			found = append(found, fmt.Sprintf("%s에만 있어야 하는 환경 변수: %s", sideNames[p.Only], key))
		case value.injected:
		case p.Runtime && (on == helmSide || value.text != ""):
			found = append(found, "시작할 때 정해지는 값이 정의에 적혀 있음: "+key)
		case !p.Runtime && !p.accepts(value.text):
			found = append(found, "형식이 다른 환경 변수: "+key)
		}
	}
	return found
}
