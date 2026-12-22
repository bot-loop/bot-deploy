package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"
)

const (
	chartDir    = "charts/bot-platform"
	composeFile = "compose/compose.yaml"
)

// envValue는 환경 변수 하나다. injected는 valueFrom처럼 렌더링 결과에 값이 없다는 표시다.
type envValue struct {
	text     string
	injected bool
}

// unit은 렌더링 결과의 컨테이너 하나다. 운영자가 컨테이너를 만드는 리소스는 이미지를 적은 곳 하나를 unit으로 본다.
type unit struct {
	id      string
	image   string
	env     map[string]envValue
	envFrom bool
	preload []string
}

// output은 셸 변수를 비우고 명령을 실행한다. Compose는 셸 변수를 env 파일보다 먼저 쓴다.
func output(root, name string, args ...string) ([]byte, error) {
	var stdout, stderr bytes.Buffer
	cmd := exec.Command(name, args...)
	cmd.Env = []string{"PATH=" + os.Getenv("PATH"), "HOME=" + os.Getenv("HOME")}
	cmd.Dir, cmd.Stdout, cmd.Stderr = root, &stdout, &stderr
	if err := cmd.Run(); err != nil {
		return nil, fmt.Errorf("%s %s: %w\n%s", name, strings.Join(args, " "), err, stderr.String())
	}
	return stdout.Bytes(), nil
}

func renderHelm(root string, valueFiles []string) ([]unit, error) {
	args := []string{"template", "bot-platform", chartDir, "-n", "bot-platform"}
	for _, f := range valueFiles {
		args = append(args, "-f", f)
	}
	data, err := output(root, "helm", args...)
	if err != nil {
		return nil, err
	}
	units, err := helmUnits(data)
	if err != nil {
		return nil, fmt.Errorf("helm template 결과 읽기: %w", err)
	}
	return units, nil
}

func helmUnits(data []byte) ([]unit, error) {
	dec := yaml.NewDecoder(bytes.NewReader(data))
	var units []unit
	for {
		var doc struct {
			Kind     string
			Metadata struct {
				Name        string
				Annotations map[string]string
			}
			Rest map[string]any `yaml:",inline"`
		}
		if err := dec.Decode(&doc); errors.Is(err, io.EOF) {
			return units, nil
		} else if err != nil {
			return nil, err
		}
		// CRD의 image는 스키마 정의이고, test 훅은 helm test로만 실행된다.
		if doc.Kind == "CustomResourceDefinition" || doc.Metadata.Annotations["helm.sh/hook"] == "test" {
			continue
		}
		units = appendUnits(units, doc.Rest, doc.Kind+"/"+doc.Metadata.Name)
	}
}

// appendUnits는 문서를 끝까지 내려가 이미지가 적힌 객체를 모은다. kind 목록을 두지 않아 새 리소스도 빠지지 않는다.
func appendUnits(units []unit, node any, id string) []unit {
	switch n := node.(type) {
	case map[string]any:
		if image := imageOf(n); image != "" {
			u := unit{id: id, image: image, env: helmEnv(n["env"]), envFrom: n["envFrom"] != nil, preload: clusterPreload(n)}
			if name, ok := n["name"].(string); ok {
				u.id += "/" + name
			}
			units = append(units, u)
		}
		for _, key := range slices.Sorted(maps.Keys(n)) {
			units = appendUnits(units, n[key], id)
		}
	case []any:
		for _, item := range n {
			units = appendUnits(units, item, id)
		}
	}
	return units
}

// imageOf는 컨테이너의 image, CNPG의 imageName, ClickHouse 운영자의 image.{repository,tag}를 읽는다.
func imageOf(n map[string]any) string {
	if name, ok := n["imageName"].(string); ok {
		return name
	}
	switch image := n["image"].(type) {
	case string:
		return image
	case map[string]any:
		if image["repository"] != nil {
			return fmt.Sprintf("%v:%v", image["repository"], image["tag"])
		}
	}
	return ""
}

func helmEnv(node any) map[string]envValue {
	env := map[string]envValue{}
	items, _ := node.([]any)
	for _, item := range items {
		entry, _ := item.(map[string]any)
		v := envValue{injected: entry["valueFrom"] != nil}
		if entry["value"] != nil {
			v.text = fmt.Sprint(entry["value"])
		}
		env[fmt.Sprint(entry["name"])] = v
	}
	return env
}

// CNPG는 이 접두사의 설정 값이 있으면 확장을 shared_preload_libraries에 스스로 더한다.
// https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/pkg/postgres/configuration.go
var managedExtensions = []string{"pgaudit", "pg_stat_statements", "auto_explain", "pg_failover_slots"}

func clusterPreload(spec map[string]any) []string {
	pg, _ := spec["postgresql"].(map[string]any)
	var names []string
	libraries, _ := pg["shared_preload_libraries"].([]any)
	for _, l := range libraries {
		names = append(names, fmt.Sprint(l))
	}
	parameters, _ := pg["parameters"].(map[string]any)
	for key := range parameters {
		if prefix, _, ok := strings.Cut(key, "."); ok && slices.Contains(managedExtensions, prefix) {
			names = append(names, prefix)
		}
	}
	slices.Sort(names)
	return slices.Compact(names)
}

func renderCompose(root string, envFiles []string) ([]unit, error) {
	// profile이 붙은 서비스는 --profile이 없으면 결과에서 빠진다.
	args := []string{"compose", "--profile", "*"}
	for _, f := range envFiles {
		args = append(args, "--env-file", f)
	}
	data, err := output(root, "docker", append(args, "-f", composeFile, "config", "--format", "json")...)
	if err != nil {
		return nil, err
	}
	units, err := composeUnits(data)
	if err != nil {
		return nil, fmt.Errorf("docker compose config 결과 읽기: %w", err)
	}
	return units, nil
}

func composeUnits(data []byte) ([]unit, error) {
	var project struct {
		Services map[string]struct {
			Image       string
			Environment map[string]*string
			Command     []string
		}
	}
	if err := json.Unmarshal(data, &project); err != nil {
		return nil, err
	}
	var units []unit
	for _, name := range slices.Sorted(maps.Keys(project.Services)) {
		s := project.Services[name]
		u := unit{id: name, image: s.Image, env: map[string]envValue{}, preload: commandPreload(s.Command)}
		for key, value := range s.Environment {
			// null은 셸에 같은 이름이 없으면 컨테이너에 전달되지 않는 키다.
			if value != nil {
				u.env[key] = envValue{text: *value}
			}
		}
		units = append(units, u)
	}
	return units, nil
}

var preloadArg = regexp.MustCompile(`^(?:-c|--)?\s*shared_preload_libraries=(.*)$`)

// commandPreload는 postgres 인자의 shared_preload_libraries를 읽는다. 여러 번 주면 마지막 값이 쓰인다.
func commandPreload(command []string) []string {
	var names []string
	for _, arg := range command {
		if m := preloadArg.FindStringSubmatch(arg); m != nil {
			names = nil
			for name := range strings.SplitSeq(m[1], ",") {
				if name = strings.TrimSpace(name); name != "" {
					names = append(names, name)
				}
			}
		}
	}
	slices.Sort(names)
	return slices.Compact(names)
}
