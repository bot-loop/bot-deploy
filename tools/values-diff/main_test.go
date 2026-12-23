package main

import (
	"bytes"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

const repoRoot = "../.."

func values(t *testing.T, text string) map[string]any {
	t.Helper()
	docs, err := decodeAll([]byte(text))
	if err != nil || len(docs) != 1 {
		t.Fatalf("YAML: %v, 문서 %d개", err, len(docs))
	}
	return docs[0]
}

func TestCompareValues(t *testing.T) {
	rules := []rule{{Key: "svc.*.replicas", Why: "레플리카"}, {Key: "hosts", Why: "도메인"}}
	for _, tc := range []struct {
		name, company, local string
		want                 []string
	}{
		{"허용한 차이와 같은 값", "{svc: {a: {replicas: 3}}, hosts: [x], n: 1}", "{svc: {a: {replicas: 1}}, hosts: [], n: 1}", nil},
		{"허용 밖 차이", "{svc: {a: {shards: 4}}}", "{svc: {a: {shards: 8}}}",
			[]string{"허용 목록 밖 차이: svc.a.shards"}},
		{"*는 마디 하나", "{svc: {a: {b: {replicas: 3}}}}", "{svc: {a: {b: {replicas: 1}}}}",
			[]string{"허용 목록 밖 차이: svc.a.b.replicas"}},
		{"규칙보다 깊은 키", "{hosts: {a: x}}", "{hosts: {a: y}}", []string{"허용 목록 밖 차이: hosts.a"}},
		{"타입만 다름", "{n: 1}", `{n: "1"}`, []string{"허용 목록 밖 차이: n"}},
		{"company에만 있는 키", "{svc: {a: {replicas: 3}}}", "{}",
			[]string{"한쪽에만 있는 키: svc.a.replicas (values-company.yaml)"}},
		{"local에만 있는 키", "{n: 1}", "{n: 1, hosts: [x]}",
			[]string{"한쪽에만 있는 키: hosts (values-local.yaml)"}},
		{"값이 같은 빈 객체도 한쪽에만 있으면 보고", "{n: 1, m: {}}", "{n: 1}",
			[]string{"한쪽에만 있는 키: m (values-company.yaml)"}},
		{"null은 없는 키", "{hosts: null}", "{hosts: [x]}",
			[]string{"한쪽에만 있는 키: hosts (values-local.yaml)"}},
		{"점이 든 키와 중첩 키는 다른 키", `{"a.b": 1}`, "{a: {b: 1}}", []string{
			"한쪽에만 있는 키: a.b (values-local.yaml)",
			`한쪽에만 있는 키: a\.b (values-company.yaml)`}},
		{"역슬래시로 끝나는 키도 점이 든 키와 다른 키", `{'a\': {b: 1}}`, `{"a.b": 1}`, []string{
			`한쪽에만 있는 키: a\.b (values-local.yaml)`,
			`한쪽에만 있는 키: a\\.b (values-company.yaml)`}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := compareValues(values(t, tc.company), values(t, tc.local), rules)
			if !slices.Equal(got, tc.want) {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
}

// fixture는 values의 extra가 참이면 ConfigMap을 하나 더 만드는 차트를 둔 저장소를 만든다.
func fixture(t *testing.T, override map[string]string) string {
	t.Helper()
	files := map[string]string{
		chartDir + "/Chart.yaml":  "apiVersion: v2\nname: bot-platform\nversion: 0.0.1\n",
		chartDir + "/values.yaml": "extra: false\n",
		chartDir + "/templates/cm.yaml": `apiVersion: v1
kind: ConfigMap
metadata:
  name: base
{{- if .Values.extra }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: extra
{{- end }}
`,
		companyFile: "replicas: 3\nextra: false\n",
		localFile:   "replicas: 1\nextra: false\n",
		siteFile:    "{}\n",
		allowFile:   "schemaVersion: 1\nvalues:\n  - {key: replicas, why: 레플리카 수}\n",
	}
	for name, body := range override {
		files[name] = body
	}
	root := t.TempDir()
	for name, body := range files {
		path := filepath.Join(root, name)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return root
}

func TestRun(t *testing.T) {
	for _, tc := range []struct {
		name     string
		override map[string]string
		code     int
		stderr   string
	}{
		{"통과", nil, 0, ""},
		{"허용 밖 차이", map[string]string{localFile: "replicas: 1\nextra: false\nshards: 8\n",
			companyFile: "replicas: 3\nextra: false\nshards: 4\n"}, 1, "허용 목록 밖 차이: shards"},
		{"한쪽에만 있는 키", map[string]string{localFile: "replicas: 1\n"}, 1, "한쪽에만 있는 키: extra"},
		{"한쪽에만 있는 리소스", map[string]string{companyFile: "replicas: 3\nextra: true\n",
			allowFile: "values:\n  - {key: replicas, why: a}\n  - {key: extra, why: b}\n"},
			1, "렌더링한 리소스 차이: ConfigMap/extra (company 1개, local 0개)"},
		{"예시 값 파일을 회사 값 뒤에 덧댐", map[string]string{siteFile: "extra: true\n"},
			1, "렌더링한 리소스 차이: ConfigMap/extra"},
		{"values 절이 없으면 모두 거부", map[string]string{allowFile: "schemaVersion: 1\n"},
			1, "허용 목록 밖 차이: replicas"},
		{"이유 없는 규칙", map[string]string{allowFile: "values:\n  - {key: replicas}\n"}, 2, "key와 why"},
		{"문서가 둘인 값 파일", map[string]string{localFile: "replicas: 1\n---\nextra: false\n"}, 2, "하나여야 함"},
		{"렌더링이 실패해도 값 차이를 보고", map[string]string{companyFile: "replicas: 3\nextra: false\nshards: 4\n",
			localFile: "replicas: 1\nextra: false\nshards: 8\n", chartDir + "/templates/cm.yaml": `{{ fail "boom" }}`},
			2, "허용 목록 밖 차이: shards"},
		{"렌더링 실패", map[string]string{chartDir + "/templates/cm.yaml": `{{ fail "boom" }}`}, 2, "boom"},
		{"빈 렌더링", map[string]string{chartDir + "/templates/cm.yaml": ""}, 2, "렌더링 결과가 비어 있음"},
		{"kind 없는 문서", map[string]string{chartDir + "/templates/cm.yaml": "apiVersion: v1\nmetadata:\n  name: base\n"},
			2, "kind나 metadata.name이 없는 문서"},
		{"metadata.name 없는 문서", map[string]string{chartDir + "/templates/cm.yaml": "apiVersion: v1\nkind: ConfigMap\nmetadata: {}\n"},
			2, "kind나 metadata.name이 없는 문서"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var stdout, stderr bytes.Buffer
			code := run([]string{"-root", fixture(t, tc.override)}, &stdout, &stderr)
			if code != tc.code || !strings.Contains(stderr.String(), tc.stderr) {
				t.Fatalf("종료 코드 %d(want %d)\nstderr: %s", code, tc.code, &stderr)
			}
		})
	}
}

func repoRules(t *testing.T) []rule {
	t.Helper()
	rules, err := readRules(filepath.Join(repoRoot, allowFile))
	if err != nil {
		t.Fatal(err)
	}
	return rules
}

// go run은 종료 코드 2를 1로 바꾼다. CI는 README의 종료 코드가 보이도록 빌드한 실행 파일을 돌린다.
func TestWorkflowRunsBuiltBinary(t *testing.T) {
	data, err := os.ReadFile(filepath.Join(repoRoot, ".github/workflows/values-diff.yml"))
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(data), "go run ./tools/values-diff") {
		t.Error("검사를 go run으로 실행함")
	}
	if !strings.Contains(string(data), `go build -o "$RUNNER_TEMP/values-diff" ./tools/values-diff`) ||
		!strings.Contains(string(data), `run: '"$RUNNER_TEMP/values-diff"'`) {
		t.Error("빌드한 실행 파일을 돌리는 단계가 없음")
	}
}

// shard 수는 만든 뒤 바꿀 수 없어 두 환경이 같아야 한다(ADR-0005).
func TestRepoAllowListExcludesShardCount(t *testing.T) {
	path := strings.Split("temporal.server.config.persistence.numHistoryShards", ".")
	for _, r := range repoRules(t) {
		if r.matches(path) {
			t.Errorf("shard 수를 허용하는 규칙: %s", r.Key)
		}
	}
}

func TestRepoAllowRulesAllUsed(t *testing.T) {
	read := func(name string) map[string]leaf {
		doc, err := readYAML(filepath.Join(repoRoot, name))
		if err != nil {
			t.Fatal(err)
		}
		return leaves(doc)
	}
	company, local := read(companyFile), read(localFile)
	for _, r := range repoRules(t) {
		used := false
		for key, l := range company {
			other, ok := local[key]
			used = used || ok && r.matches(l.path) && !reflect.DeepEqual(l.value, other.value)
		}
		if !used {
			t.Errorf("맞는 차이가 없는 규칙: %s", r.Key)
		}
	}
}
