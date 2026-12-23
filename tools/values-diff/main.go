// values-diff는 values-company.yaml과 values-local.yaml의 차이를 검사한다.
// 두 파일의 키가 같고, 값이 다른 키는 values-diff-allow.yaml의 values 절에 있고,
// 두 렌더링의 kind·이름 목록이 같아야 한다. 렌더링 내용의 차이는 tests/render-same.sh가 본다.
package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"
)

const (
	companyFile = "values-company.yaml"
	localFile   = "values-local.yaml"
	allowFile   = "values-diff-allow.yaml"
	siteFile    = "tests/fixtures/values/company-site.yaml"
	chartDir    = "charts/bot-platform"
)

// rule은 값이 달라도 되는 키 경로다. 마디는 점으로 나누고 *는 마디 하나와 맞는다.
// 점이 든 키는 이름으로 적을 수 없고 *로만 맞는다.
type rule struct {
	Key string `yaml:"key"`
	Why string `yaml:"why"`
}

func (r rule) matches(path []string) bool {
	return slices.EqualFunc(strings.Split(r.Key, "."), path, func(want, got string) bool {
		return want == "*" || want == got
	})
}

type leaf struct {
	path  []string
	value any
}

// leaves는 문서의 잎 값을 모은다.
func leaves(doc map[string]any) map[string]leaf {
	out := map[string]leaf{}
	for k, v := range doc {
		flatten(v, []string{k}, out)
	}
	return out
}

// keyEscape는 키 안의 점을 Helm --set처럼 \.로 적어 마디를 나누는 점과 구분한다.
var keyEscape = strings.NewReplacer(`\`, `\\`, `.`, `\.`)

func pathKey(path []string) string {
	escaped := make([]string, len(path))
	for i, part := range path {
		escaped[i] = keyEscape.Replace(part)
	}
	return strings.Join(escaped, ".")
}

// flatten은 객체를 끝까지 내려가 점으로 이은 경로별 값을 모은다. 목록은 값 하나로 본다.
// null은 Helm이 기본값 키를 지우는 표시라 없는 키로 본다.
func flatten(value any, path []string, out map[string]leaf) {
	if value == nil {
		return
	}
	if m, ok := value.(map[string]any); ok && len(m) > 0 {
		for k, v := range m {
			flatten(v, append(slices.Clip(path), k), out)
		}
		return
	}
	out[pathKey(path)] = leaf{path, value}
}

func compareValues(company, local map[string]any, rules []rule) []string {
	a, b := leaves(company), leaves(local)
	keys := maps.Clone(a)
	maps.Copy(keys, b)

	var found []string
	for _, key := range slices.Sorted(maps.Keys(keys)) {
		x, inCompany := a[key]
		y, inLocal := b[key]
		switch {
		case !inLocal:
			found = append(found, fmt.Sprintf("한쪽에만 있는 키: %s (%s)", key, companyFile))
		case !inCompany:
			found = append(found, fmt.Sprintf("한쪽에만 있는 키: %s (%s)", key, localFile))
		case !reflect.DeepEqual(x.value, y.value) &&
			!slices.ContainsFunc(rules, func(r rule) bool { return r.matches(x.path) }):
			found = append(found, "허용 목록 밖 차이: "+key)
		}
	}
	return found
}

// decodeAll은 YAML 문서를 모두 읽는다. 빈 문서는 뺀다.
func decodeAll(data []byte) ([]map[string]any, error) {
	dec := yaml.NewDecoder(bytes.NewReader(data))
	var docs []map[string]any
	for {
		var doc map[string]any
		if err := dec.Decode(&doc); errors.Is(err, io.EOF) {
			return docs, nil
		} else if err != nil {
			return nil, err
		}
		if doc != nil {
			docs = append(docs, doc)
		}
	}
}

func readYAML(path string) (map[string]any, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	docs, err := decodeAll(data)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	if len(docs) != 1 {
		return nil, fmt.Errorf("%s: YAML 문서가 %d개. 하나여야 함", path, len(docs))
	}
	return docs[0], nil
}

func readRules(path string) ([]rule, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var file struct {
		Values []rule `yaml:"values"`
	}
	if err := yaml.Unmarshal(data, &file); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	for i, r := range file.Values {
		if r.Key == "" || r.Why == "" {
			return nil, fmt.Errorf("%s: values[%d]에 key와 why가 모두 있어야 함", path, i)
		}
	}
	return file.Values, nil
}

// render는 helm template 결과의 kind/이름별 개수를 돌려준다.
func render(root string, valueFiles ...string) (map[string]int, error) {
	args := []string{"template", "bot-platform", chartDir, "-n", "bot-platform"}
	for _, f := range valueFiles {
		args = append(args, "-f", f)
	}
	var stdout, stderr bytes.Buffer
	cmd := exec.Command("helm", args...)
	cmd.Dir, cmd.Stdout, cmd.Stderr = root, &stdout, &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("helm %s: %w\n%s", strings.Join(args, " "), err, stderr.String())
	}
	docs, err := decodeAll(stdout.Bytes())
	if err != nil {
		return nil, fmt.Errorf("렌더링 결과 읽기: %w", err)
	}
	if len(docs) == 0 {
		return nil, fmt.Errorf("렌더링 결과가 비어 있음: %s", strings.Join(valueFiles, " "))
	}
	resources := map[string]int{}
	for _, doc := range docs {
		kind, _ := doc["kind"].(string)
		meta, _ := doc["metadata"].(map[string]any)
		name, _ := meta["name"].(string)
		if kind == "" || name == "" {
			return nil, fmt.Errorf("kind나 metadata.name이 없는 문서: %v", doc)
		}
		resources[kind+"/"+name]++
	}
	return resources, nil
}

func compareResources(company, local map[string]int) []string {
	keys := maps.Clone(company)
	maps.Copy(keys, local)
	var found []string
	for _, key := range slices.Sorted(maps.Keys(keys)) {
		if company[key] != local[key] {
			found = append(found, fmt.Sprintf("렌더링한 리소스 차이: %s (company %d개, local %d개)", key, company[key], local[key]))
		}
	}
	return found
}

func check(root string) ([]string, error) {
	company, err := readYAML(filepath.Join(root, companyFile))
	if err != nil {
		return nil, err
	}
	local, err := readYAML(filepath.Join(root, localFile))
	if err != nil {
		return nil, err
	}
	rules, err := readRules(filepath.Join(root, allowFile))
	if err != nil {
		return nil, err
	}
	found := compareValues(company, local, rules)
	// 회사 값의 자리표시자는 렌더링이 거부하므로 예시 값 파일을 덧댄다.
	// 렌더링이 실패해도 그때까지 찾은 값 차이는 돌려준다.
	companyResources, err := render(root, companyFile, siteFile)
	if err != nil {
		return found, err
	}
	localResources, err := render(root, localFile)
	if err != nil {
		return found, err
	}
	return append(found, compareResources(companyResources, localResources)...), nil
}

// run은 종료 코드를 돌려준다. 0 통과, 1 차이 발견, 2 검사 실패.
func run(args []string, stdout, stderr io.Writer) int {
	flags := flag.NewFlagSet("values-diff", flag.ContinueOnError)
	flags.SetOutput(stderr)
	root := flags.String("root", ".", "저장소 루트")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if flags.NArg() > 0 {
		fmt.Fprintf(stderr, "values-diff: 알 수 없는 인자: %v\n", flags.Args())
		return 2
	}
	found, err := check(*root)
	for _, line := range found {
		fmt.Fprintln(stderr, line)
	}
	if err != nil {
		fmt.Fprintln(stderr, "values-diff:", err)
		return 2
	}
	if len(found) > 0 {
		fmt.Fprintf(stderr, "values-diff: 차이 %d건\n", len(found))
		return 1
	}
	fmt.Fprintln(stdout, "values-diff: 통과")
	return 0
}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}
