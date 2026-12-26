package main

import (
	"bytes"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

const (
	repoRoot = "../.."
	digestA  = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	digestB  = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	image    = "example.com/web:1.0@" + digestA
	webFile  = chartDir + "/templates/web.yaml"
	webCfg   = schemaDir + "/web" + schemaSuffix
)

const deployment = `kind: Deployment
metadata: {name: web}
spec:
  template:
    spec:
      containers:
        - name: web
          image: {{ .Values.image }}
          env:
            - {name: PORT, value: "80"}
            - {name: DB_PASSWORD, valueFrom: {secretKeyRef: {name: db, key: password}}}
`

const compose = `services:
  web:
    image: ` + image + `
    environment: {PORT: "8080", DB_PASSWORD: ""}
`

const webSchema = `{
  "type": "object", "additionalProperties": false,
  "properties": {
    "PORT": {"type": "string", "pattern": "^[0-9]+$"},
    "DB_PASSWORD": {"type": "string", "x-runtime": true}
  }
}`

const webService = "services:\n  - {name: web, image: web, helm: [Deployment/web/web], compose: [web]}\n"

func write(t *testing.T, root, name, body string) {
	t.Helper()
	path := filepath.Join(root, name)
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

// fixture는 컨테이너 하나가 두 대상에서 같은 저장소를 만들고 override의 파일을 덮어쓴다.
func fixture(t *testing.T, override map[string]string) string {
	t.Helper()
	files := map[string]string{
		chartDir + "/Chart.yaml":                  "apiVersion: v2\nname: bot-platform\nversion: 0.0.1\n",
		chartDir + "/values.yaml":                 "image: " + image + "\n",
		webFile:                                   deployment,
		"values-company.yaml":                     "{}\n",
		"values-local.yaml":                       "{}\n",
		"tests/fixtures/values/company-site.yaml": "{}\n",
		"tests/fixtures/compose/company-site.env": "",
		"env/company.env":                         "",
		"env/local.env":                           "",
		composeFile:                               compose,
		versionsFile:                              "images:\n  - {name: web, repository: example.com/web, tag: \"1.0\", digest: " + digestA + "}\n",
		registryFile:                              webService,
		webCfg:                                    webSchema,
	}
	maps.Copy(files, override)
	root := t.TempDir()
	for name, body := range files {
		write(t, root, name, body)
	}
	return root
}

// runLines는 종료 코드와 stderr의 줄을 돌려준다.
func runLines(root string) (int, []string) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"-root", root}, &stdout, &stderr)
	return code, strings.Split(strings.TrimSpace(stderr.String()), "\n")
}

func replace(t *testing.T, text, old, new string) string {
	t.Helper()
	if strings.Count(text, old) != 1 {
		t.Fatalf("%q가 %d번 나옴", old, strings.Count(text, old))
	}
	return strings.Replace(text, old, new, 1)
}

func TestRunFindsMismatch(t *testing.T) {
	const both = " (company, local)"
	envFrom := "          envFrom: [{configMapRef: {name: x}}]\n          env:\n"
	sidecar := "      initContainers:\n        - {name: init, image: " + image + "}\n      containers:\n"
	only := func(on string) string {
		return replace(t, webSchema, `"^[0-9]+$"`, `"^[0-9]+$", "x-only": "`+on+`", "x-why": "이유"`)
	}
	for _, tc := range []struct {
		name     string
		override map[string]string
		want     []string
	}{
		{"통과", nil, nil},
		{"Compose만 다른 다이제스트", map[string]string{composeFile: replace(t, compose, digestA, digestB)},
			[]string{`web: Compose web 이미지 다름: "example.com/web:1.0@` + digestB + `", versions.yaml은 "` + image + `"` + both}},
		{"Compose만 다른 태그", map[string]string{composeFile: replace(t, compose, ":1.0@", ":1.1@")},
			[]string{`web: Compose web 이미지 다름: "example.com/web:1.1@` + digestA + `", versions.yaml은 "` + image + `"` + both}},
		{"Helm만 다른 다이제스트, 한 대상의 값", map[string]string{"values-local.yaml": "image: example.com/web:1.0@" + digestB + "\n"},
			[]string{`web: Helm Deployment/web/web 이미지 다름: "example.com/web:1.0@` + digestB + `", versions.yaml은 "` + image + `" (local)`}},
		{"Compose에만 있는 키", map[string]string{composeFile: replace(t, compose, "{PORT:", "{EXTRA: x, PORT:")},
			[]string{"web: Compose web 스키마에 없는 환경 변수: EXTRA" + both}},
		{"Helm에만 있는 키", map[string]string{webFile: replace(t, deployment, "env:\n", "env:\n            - {name: EXTRA, value: x}\n")},
			[]string{"web: Helm Deployment/web/web 스키마에 없는 환경 변수: EXTRA" + both}},
		{"Compose에 없는 키", map[string]string{composeFile: replace(t, compose, `PORT: "8080", `, "")},
			[]string{"web: Compose web 환경 변수 없음: PORT" + both}},
		{"Helm에 없는 키", map[string]string{webFile: replace(t, deployment, "            - {name: PORT, value: \"80\"}\n", "")},
			[]string{"web: Helm Deployment/web/web 환경 변수 없음: PORT" + both}},
		{"값을 주지 않아 전달되지 않는 키", map[string]string{composeFile: replace(t, compose, `PORT: "8080"`, "PORT: null")},
			[]string{"web: Compose web 환경 변수 없음: PORT" + both}},
		{"한쪽에만 있어야 하는 키", map[string]string{webCfg: only("compose")},
			[]string{"web: Helm Deployment/web/web Compose에만 있어야 하는 환경 변수: PORT" + both}},
		{"한쪽 전용으로 적은 키", map[string]string{webCfg: only("compose"),
			webFile: replace(t, deployment, "            - {name: PORT, value: \"80\"}\n", "")}, nil},
		{"한쪽 전용인데 그쪽에도 없는 키", map[string]string{webCfg: only("compose"),
			webFile:     replace(t, deployment, "            - {name: PORT, value: \"80\"}\n", ""),
			composeFile: replace(t, compose, `PORT: "8080", `, "")},
			[]string{"web: Compose web 환경 변수 없음: PORT" + both}},
		{"형식이 다른 값", map[string]string{composeFile: replace(t, compose, `"8080"`, "http")},
			[]string{"web: Compose web 형식이 다른 환경 변수: PORT" + both}},
		{"Compose에 적은 비밀값", map[string]string{composeFile: replace(t, compose, `""`, "hunter2")},
			[]string{"web: Compose web 시작할 때 정해지는 값이 정의에 적혀 있음: DB_PASSWORD" + both}},
		{"Helm에 적은 비밀값", map[string]string{webFile: replace(t, deployment, "valueFrom: {secretKeyRef: {name: db, key: password}}", "value: hunter2")},
			[]string{"web: Helm Deployment/web/web 시작할 때 정해지는 값이 정의에 적혀 있음: DB_PASSWORD" + both}},
		{"envFrom", map[string]string{webFile: replace(t, deployment, "          env:\n", envFrom)},
			[]string{"web: Helm Deployment/web/web envFrom은 키를 알 수 없어 쓰지 않음" + both}},
		{"등록하지 않은 Helm 컨테이너", map[string]string{webFile: replace(t, deployment, "      containers:\n", sidecar)},
			[]string{"Helm: " + registryFile + "에 없는 컨테이너: Deployment/web/init" + both}},
		{"등록하지 않은 Compose 서비스", map[string]string{composeFile: compose + "  debug: {image: " + image + ", profiles: [debug]}\n"},
			[]string{"Compose: " + registryFile + "에 없는 컨테이너: debug" + both}},
		{"등록했는데 없는 서비스", map[string]string{registryFile: replace(t, webService, "compose: [web]", "compose: [web, api]")},
			[]string{"web: Compose api 없음" + both}},
		{"이슈가 만들 예정인 서비스", map[string]string{registryFile: replace(t, webService, "compose: [web]", "compose: [web, api], pending: {compose: 7}")}, nil},
		{"이미 있는데 남은 pending", map[string]string{registryFile: replace(t, webService, "compose: [web]", "compose: [web], pending: {compose: 7}")},
			[]string{"web: Compose 정의가 모두 있음. " + registryFile + "에서 pending(#7)을 지울 것" + both}},
		{"pending이어도 있는 컨테이너는 비교", map[string]string{
			registryFile: replace(t, webService, "compose: [web]", "compose: [web, api], pending: {compose: 7}"),
			composeFile:  replace(t, compose, `PORT: "8080", `, "")},
			[]string{"web: Compose web 환경 변수 없음: PORT" + both}},
		{"두 번 등록", map[string]string{registryFile: webService + "single:\n  - {compose: web, image: web, why: 이유}\n"},
			[]string{"Compose: " + registryFile + "에 2번 등록한 컨테이너: web" + both}},
		{"한 대상에만 있는 컨테이너의 이미지", map[string]string{
			registryFile: webService + "single:\n  - {compose: job, image: web, why: 이유}\n",
			composeFile:  compose + "  job: {image: \"example.com/web:1.0@" + digestB + "\"}\n"},
			[]string{`single: Compose job 이미지 다름: "example.com/web:1.0@` + digestB + `", versions.yaml은 "` + image + `"` + both}},
		{"한 대상에만 있다고 적었는데 없는 컨테이너", map[string]string{registryFile: webService + "single:\n  - {helm: Job/x/x, image: web, why: 이유}\n"},
			[]string{"single: Helm Job/x/x 없음" + both}},
		{"스키마 없는 서비스와 서비스 없는 스키마", map[string]string{registryFile: replace(t, webService, "name: web", "name: api")},
			[]string{"api: 스키마 없음: config/api.schema.json", "web: " + registryFile + "의 services에 없는 스키마"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			code, lines := runLines(fixture(t, tc.override))
			want, wantCode := []string{""}, 0
			if tc.want != nil {
				want, wantCode = append(slices.Clone(tc.want), fmt.Sprintf("deploy-consistency: 불일치 %d건", len(tc.want))), 1
			}
			if code != wantCode || !slices.Equal(lines, want) {
				t.Fatalf("종료 코드 %d(want %d)\n got %q\nwant %q", code, wantCode, lines, want)
			}
		})
	}
}

func TestRunRejectsBrokenInput(t *testing.T) {
	for _, tc := range []struct {
		name, file, body, stderr string
	}{
		{"Helm 렌더링 실패", webFile, `{{ fail "boom" }}`, "boom"},
		{"Compose 렌더링 실패", composeFile, "services: {web: {image: \"${MISSING:?}\"}}\n", "MISSING"},
		{"versions.yaml에 없는 이미지 이름", registryFile, strings.Replace(webService, "image: web", "image: api", 1), "없는 이미지 이름"},
		{"모르는 항목", registryFile, strings.Replace(webService, "compose:", "composed:", 1), "composed"},
		{"한쪽만 적은 서비스", registryFile, strings.Replace(webService, ", compose: [web]", "", 1), "모두 있어야 함"},
		{"빈 목록", registryFile, "services: []\n", "비어 있음"},
		{"이름이 겹치는 서비스", registryFile, webService + strings.TrimPrefix(webService, "services:\n"), "이름이 겹치는 서비스"},
		{"이슈 번호 없는 pending", registryFile, strings.Replace(webService, "[web]}", "[web], pending: {compose: 0}}", 1), "이슈 번호"},
		{"대상이 아닌 pending", registryFile, strings.Replace(webService, "[web]}", "[web], pending: {kind: 7}}", 1), "이슈 번호"},
		{"이유 없는 single", registryFile, webService + "single:\n  - {compose: job, image: web}\n", "why"},
		{"다이제스트 없는 이미지", versionsFile, "images: [{name: web, repository: example.com/web, tag: \"1.0\"}]\n", "빈 항목"},
		{"이름이 겹치는 이미지", versionsFile, "images: &i [{name: web, repository: r, tag: t, digest: d}]\ncomposeImages: *i\n", "이름이 겹치는 이미지"},
		{"모르는 스키마 키워드", webCfg, strings.Replace(webSchema, `"pattern"`, `"patern"`, 1), "patern"},
		{"키를 더 받는 스키마", webCfg, strings.Replace(webSchema, "false", "true", 1), "additionalProperties"},
		{"properties 없는 스키마", webCfg, `{"type": "object", "additionalProperties": false}`, "properties"},
		{"문자열이 아닌 키", webCfg, strings.Replace(webSchema, `"PORT": {"type": "string"`, `"PORT": {"type": "integer"`, 1), "PORT: type"},
		{"형식 없는 키", webCfg, strings.Replace(webSchema, `, "pattern": "^[0-9]+$"`, "", 1), "PORT: pattern"},
		{"이유 없는 한쪽 전용 키", webCfg, strings.Replace(webSchema, `"^[0-9]+$"`, `"x", "x-only": "helm"`, 1), "x-why"},
		{"대상이 아닌 한쪽 전용 키", webCfg, strings.Replace(webSchema, `"^[0-9]+$"`, `"x", "x-only": "kind", "x-why": "x"`, 1), "x-only"},
		{"잘못된 정규식", webCfg, strings.Replace(webSchema, `"^[0-9]+$"`, `"("`, 1), "PORT"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			code, lines := runLines(fixture(t, map[string]string{tc.file: tc.body}))
			if text := strings.Join(lines, "\n"); code != 2 || !strings.Contains(text, tc.stderr) {
				t.Fatalf("종료 코드 %d(want 2)\nstderr: %s", code, text)
			}
		})
	}
	if code := run([]string{"extra"}, &bytes.Buffer{}, &bytes.Buffer{}); code != 2 {
		t.Errorf("알 수 없는 인자: 종료 코드 %d", code)
	}
}

// Compose는 셸 변수를 env 파일보다 먼저 쓴다. 남은 변수가 불일치를 가리면 안 된다.
func TestRenderIgnoresShellVariables(t *testing.T) {
	t.Setenv("WEB_IMAGE", image)
	root := fixture(t, map[string]string{
		composeFile:       replace(t, compose, "image: "+image, "image: ${WEB_IMAGE:?}"),
		"env/local.env":   "WEB_IMAGE=example.com/web:1.0@" + digestB + "\n",
		"env/company.env": "WEB_IMAGE=" + image + "\n",
	})
	code, lines := runLines(root)
	if code != 1 || len(lines) != 2 || !strings.Contains(lines[0], digestB) || !strings.HasSuffix(lines[0], "(local)") {
		t.Fatalf("종료 코드 %d\n%q", code, lines)
	}
}

func TestHelmUnits(t *testing.T) {
	units, err := helmUnits([]byte(`kind: Cluster
metadata: {name: runtime-pg}
spec:
  imageName: pg:18
  env: [{name: TZ, value: UTC}]
  postgresql:
    shared_preload_libraries: [timescaledb]
    parameters: {pgaudit.log: ddl, pgaudit.log_catalog: "off", max_connections: "100"}
---
kind: ClickHouseCluster
metadata: {name: ch}
spec: {containerTemplate: {image: {repository: ch, tag: "26"}}}
---
kind: CronJob
metadata: {name: cj}
spec: {jobTemplate: {spec: {template: {spec: {initContainers: [{name: a, image: a:1}], containers: [{name: b, image: b:1}]}}}}}
---
kind: CustomResourceDefinition
metadata: {name: crd}
spec: {image: x}
---
kind: Pod
metadata: {name: t, annotations: {helm.sh/hook: test}}
spec: {containers: [{name: t, image: t:1}]}
`))
	if err != nil {
		t.Fatal(err)
	}
	var got []string
	for _, u := range units {
		got = append(got, u.id+" "+u.image+" "+strings.Join(u.preload, ","))
	}
	want := []string{"Cluster/runtime-pg pg:18 pgaudit,timescaledb", "ClickHouseCluster/ch ch:26 ",
		"CronJob/cj/b b:1 ", "CronJob/cj/a a:1 "}
	if !slices.Equal(got, want) {
		t.Fatalf("got %q, want %q", got, want)
	}
	if units[0].env["TZ"].text != "UTC" {
		t.Errorf("Cluster의 env를 읽지 않음: %v", units[0].env)
	}
}

func TestCommandPreload(t *testing.T) {
	for _, tc := range []struct {
		command []string
		want    string
	}{
		{[]string{"-cshared_preload_libraries=pgaudit, pg_stat_statements"}, "pg_stat_statements pgaudit"},
		{[]string{"postgres", "-c", "shared_preload_libraries=pgaudit"}, "pgaudit"},
		{[]string{"--shared_preload_libraries=a", "-cshared_preload_libraries=b"}, "b"},
		{[]string{"-cshared_preload_libraries=a", "-cshared_preload_libraries="}, ""},
		{[]string{"-cmax_connections=100"}, ""},
	} {
		if got := strings.Join(commandPreload(tc.command), " "); got != tc.want {
			t.Errorf("%q: got %q, want %q", tc.command, got, tc.want)
		}
	}
}

func TestCompareExtensions(t *testing.T) {
	names := []string{"pg_stat_statements", "pgaudit"}
	for _, tc := range []struct {
		name    string
		preload []string
		pending pending
		want    []string
	}{
		{"같음", []string{"pg_stat_statements", "pgaudit"}, nil, nil},
		{"모자람", []string{"pgaudit"}, nil,
			[]string{"postgres: Helm Cluster/a-pg 불러오는 확장이 다름: [pgaudit], 기대값 [pg_stat_statements pgaudit]"}},
		{"더 있음", []string{"auto_explain", "pg_stat_statements", "pgaudit"}, nil,
			[]string{"postgres: Helm Cluster/a-pg 불러오는 확장이 다름: [auto_explain pg_stat_statements pgaudit], 기대값 [pg_stat_statements pgaudit]"}},
		{"만들 예정", nil, pending{helmSide: 21}, nil},
		{"이미 같은데 남은 pending", []string{"pg_stat_statements", "pgaudit"}, pending{helmSide: 21},
			[]string{"postgres: Helm 확장이 같음. " + registryFile + "에서 extensions.pending(#21)을 지울 것"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			reg := registry{Services: []service{{Name: "postgres", Image: "pg", Helm: []string{"Cluster/a-pg"},
				Compose: []string{"a-pg"}, Extensions: &extensions{Names: names, Pending: tc.pending}}}}
			got := compare(reg, map[string]string{"pg": "pg:18"}, nil, map[side][]unit{
				helmSide:    {{id: "Cluster/a-pg", image: "pg:18", preload: tc.preload}},
				composeSide: {{id: "a-pg", image: "pg:18", preload: names}},
			})
			if !slices.Equal(got, tc.want) {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}
}

// 이슈 #15의 완료 조건. 저장소의 한쪽 정의만 고친 사본이 실패하는지 본다.
func TestRepoRejectsOneSidedChange(t *testing.T) {
	images, err := readImages(repoRoot)
	if err != nil {
		t.Fatal(err)
	}
	_, uiTag, _ := strings.Cut(images["ui"], ":")
	otherTag, _, _ := strings.Cut(uiTag, "@")
	otherTag += "@" + digestB
	const uiPort = "      TEMPORAL_TLS_CA: /etc/temporal/tls/ca.crt\n"
	for _, tc := range []struct {
		name, file, old, new, want string
	}{
		{"그대로", versionsFile, "schemaVersion: 1", "schemaVersion: 1", ""},
		{"Compose 다이제스트", "compose/data.yaml", uiTag, otherTag, "temporal-ui: Compose temporal-ui 이미지 다름"},
		{"Helm 다이제스트", chartDir + "/values.yaml", uiTag, otherTag, "temporal-ui: Helm Deployment/bot-platform-temporal-web/temporal-web 이미지 다름"},
		{"Compose에 더한 키", "compose/data.yaml", uiPort, uiPort + "      TEMPORAL_CORS_ORIGINS: x\n",
			"temporal-ui: Compose temporal-ui 스키마에 없는 환경 변수: TEMPORAL_CORS_ORIGINS"},
		{"Compose에서 뺀 키", "compose/data.yaml", uiPort, "", "temporal-ui: Compose temporal-ui 환경 변수 없음: TEMPORAL_TLS_CA"},
		{"Helm에 더한 키", chartDir + "/values.yaml", "  extraEnvs:\n", "  extraEnvs:\n    - {name: EXTRA, value: x}\n",
			"opensearch: Helm StatefulSet/opensearch-cluster-master/opensearch 스키마에 없는 환경 변수: EXTRA"},
		{"Compose Postgres 확장", "compose/postgres.yaml", "${RUNTIME_PG_SHARED_BUFFERS:?}\n      - -cshared_preload_libraries=pg_stat_statements,pgaudit",
			"${RUNTIME_PG_SHARED_BUFFERS:?}\n      - -cshared_preload_libraries=pgaudit", "postgres: Compose runtime-pg 불러오는 확장이 다름"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			root := t.TempDir()
			for _, dir := range []string{chartDir, "alerts", "compose", "dashboards", "env", schemaDir, "tests/fixtures"} {
				if err := os.CopyFS(filepath.Join(root, dir), os.DirFS(filepath.Join(repoRoot, dir))); err != nil {
					t.Fatal(err)
				}
			}
			for _, name := range []string{versionsFile, registryFile, "values-company.yaml", "values-local.yaml", tc.file} {
				body, err := os.ReadFile(filepath.Join(repoRoot, name))
				if err != nil {
					t.Fatal(err)
				}
				text := string(body)
				if name == tc.file {
					text = replace(t, text, tc.old, tc.new)
				}
				write(t, root, name, text)
			}
			code, lines := runLines(root)
			if tc.want == "" {
				if code != 0 {
					t.Fatalf("종료 코드 %d\n%s", code, strings.Join(lines, "\n"))
				}
				return
			}
			if code != 1 || len(lines) != 2 || !strings.HasPrefix(lines[0], tc.want) {
				t.Fatalf("종료 코드 %d, want %q\n%s", code, tc.want, strings.Join(lines, "\n"))
			}
		})
	}
}

// go run은 종료 코드 2를 1로 바꾼다. CI는 README의 종료 코드가 보이도록 빌드한 실행 파일을 돌린다.
func TestWorkflowRunsBuiltBinary(t *testing.T) {
	data, err := os.ReadFile(filepath.Join(repoRoot, ".github/workflows/consistency.yml"))
	if err != nil {
		t.Fatal(err)
	}
	var workflow struct {
		Jobs map[string]struct {
			Steps []struct{ Run string }
		}
	}
	if err := yaml.Unmarshal(data, &workflow); err != nil {
		t.Fatal(err)
	}
	goRun := regexp.MustCompile(`\bgo\s+run\b`)
	var runs []string
	for _, step := range workflow.Jobs["consistency"].Steps {
		if goRun.MatchString(step.Run) {
			t.Errorf("go run으로 실행하는 단계: %s", step.Run)
		}
		runs = append(runs, step.Run)
	}
	build := slices.Index(runs, `go build -o "$RUNNER_TEMP/deploy-consistency" ./tools/deploy-consistency`)
	exec := slices.Index(runs, `"$RUNNER_TEMP/deploy-consistency"`)
	if build < 0 || exec < build {
		t.Errorf("실행 파일을 빌드한 뒤 돌리는 단계가 없음(빌드 %d, 실행 %d)", build, exec)
	}
}
