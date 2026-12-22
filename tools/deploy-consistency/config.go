package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"
)

const (
	versionsFile = "versions.yaml"
	registryFile = "tools/deploy-consistency/services.yaml"
	schemaDir    = "config"
	schemaSuffix = ".schema.json"
)

type side string

const (
	helmSide    side = "helm"
	composeSide side = "compose"
)

var sides = []side{helmSide, composeSide}

// pending은 아직 정의가 없는 쪽과 그것을 만드는 이슈 번호다.
type pending map[side]int

type extensions struct {
	Names   []string `yaml:"names"`
	Pending pending  `yaml:"pending"`
}

type service struct {
	Name       string      `yaml:"name"`
	Image      string      `yaml:"image"`
	Helm       []string    `yaml:"helm"`
	Compose    []string    `yaml:"compose"`
	Pending    pending     `yaml:"pending"`
	Extensions *extensions `yaml:"extensions"`
}

func (s service) patterns(on side) []string {
	if on == helmSide {
		return s.Helm
	}
	return s.Compose
}

// single은 한 대상에만 있는 컨테이너다.
type single struct {
	Helm    string `yaml:"helm"`
	Compose string `yaml:"compose"`
	Image   string `yaml:"image"`
	Why     string `yaml:"why"`
}

func (s single) where() (side, string) {
	if s.Helm != "" {
		return helmSide, s.Helm
	}
	return composeSide, s.Compose
}

type registry struct {
	Services []service `yaml:"services"`
	Single   []single  `yaml:"single"`
}

// readImages는 versions.yaml의 이미지를 이름별 repository:tag@digest로 읽는다.
func readImages(root string) (map[string]string, error) {
	type image struct{ Name, Repository, Tag, Digest string }
	var file struct {
		Images        []image `yaml:"images"`
		ComposeImages []image `yaml:"composeImages"`
	}
	data, err := os.ReadFile(filepath.Join(root, versionsFile))
	if err != nil {
		return nil, err
	}
	if err := yaml.Unmarshal(data, &file); err != nil {
		return nil, fmt.Errorf("%s: %w", versionsFile, err)
	}
	images := map[string]string{}
	for _, i := range slices.Concat(file.Images, file.ComposeImages) {
		if i.Name == "" || i.Repository == "" || i.Tag == "" || i.Digest == "" {
			return nil, fmt.Errorf("%s: 빈 항목이 있는 이미지: %+v", versionsFile, i)
		}
		if _, ok := images[i.Name]; ok {
			return nil, fmt.Errorf("%s: 이름이 겹치는 이미지: %s", versionsFile, i.Name)
		}
		images[i.Name] = i.Repository + ":" + i.Tag + "@" + i.Digest
	}
	return images, nil
}

func checkPending(p pending) error {
	for on, issue := range p {
		if !slices.Contains(sides, on) || issue <= 0 {
			return fmt.Errorf("pending은 helm이나 compose와 이슈 번호: %s: %d", on, issue)
		}
	}
	return nil
}

func (s service) validate(images map[string]string) error {
	if s.Name == "" || len(s.Helm) == 0 || len(s.Compose) == 0 {
		return fmt.Errorf("name, helm, compose가 모두 있어야 함")
	}
	if images[s.Image] == "" {
		return fmt.Errorf("%s에 없는 이미지 이름: %q", versionsFile, s.Image)
	}
	for _, p := range slices.Concat(s.Helm, s.Compose) {
		if _, err := path.Match(p, ""); err != nil {
			return fmt.Errorf("%s: %w", p, err)
		}
	}
	if s.Extensions != nil {
		if len(s.Extensions.Names) == 0 {
			return fmt.Errorf("extensions.names가 비어 있음")
		}
		if err := checkPending(s.Extensions.Pending); err != nil {
			return err
		}
	}
	return checkPending(s.Pending)
}

func (s single) validate(images map[string]string) error {
	if (s.Helm == "") == (s.Compose == "") || s.Why == "" {
		return fmt.Errorf("helm과 compose 가운데 하나와 why가 있어야 함")
	}
	if images[s.Image] == "" {
		return fmt.Errorf("%s에 없는 이미지 이름: %q", versionsFile, s.Image)
	}
	_, pattern := s.where()
	if _, err := path.Match(pattern, ""); err != nil {
		return fmt.Errorf("%s: %w", pattern, err)
	}
	return nil
}

func readRegistry(root string, images map[string]string) (registry, error) {
	var reg registry
	data, err := os.ReadFile(filepath.Join(root, registryFile))
	if err != nil {
		return reg, err
	}
	dec := yaml.NewDecoder(bytes.NewReader(data))
	dec.KnownFields(true)
	if err := dec.Decode(&reg); err != nil {
		return reg, fmt.Errorf("%s: %w", registryFile, err)
	}
	if len(reg.Services) == 0 {
		return reg, fmt.Errorf("%s: services가 비어 있음", registryFile)
	}
	names := map[string]bool{}
	for i, s := range reg.Services {
		if err := s.validate(images); err != nil {
			return reg, fmt.Errorf("%s: services[%d] %s: %w", registryFile, i, s.Name, err)
		}
		if names[s.Name] {
			return reg, fmt.Errorf("%s: 이름이 겹치는 서비스: %s", registryFile, s.Name)
		}
		names[s.Name] = true
	}
	for i, s := range reg.Single {
		if err := s.validate(images); err != nil {
			return reg, fmt.Errorf("%s: single[%d]: %w", registryFile, i, err)
		}
	}
	return reg, nil
}

// property는 환경 변수 하나의 형식이다. 환경 변수의 값은 늘 문자열이다.
type property struct {
	Type    string   `json:"type"`
	Pattern string   `json:"pattern"`
	Enum    []string `json:"enum"`
	// Only는 한 대상에만 있는 키의 대상이다. 이유를 Why에 적는다.
	Only side   `json:"x-only"`
	Why  string `json:"x-why"`
	// Runtime은 비밀값이나 파드 주소처럼 시작할 때 정해지는 값이다.
	// Helm은 valueFrom으로, Compose는 빈 값으로 두고 시작 명령에서 채운다.
	Runtime bool `json:"x-runtime"`

	pattern *regexp.Regexp
}

type schema map[string]property

func (p *property) validate() error {
	if p.Type != "string" {
		return fmt.Errorf("type은 string이어야 함")
	}
	if formatted := p.Pattern != "" || len(p.Enum) > 0; formatted == p.Runtime {
		return fmt.Errorf("pattern이나 enum, x-runtime 가운데 하나로 형식을 적어야 함")
	}
	if p.Only != "" && !slices.Contains(sides, p.Only) {
		return fmt.Errorf("x-only는 helm이나 compose: %q", p.Only)
	}
	if (p.Only == "") != (p.Why == "") {
		return fmt.Errorf("x-only와 x-why는 함께 적어야 함")
	}
	var err error
	p.pattern, err = regexp.Compile(p.Pattern)
	return err
}

func (p property) accepts(value string) bool {
	return p.pattern.MatchString(value) && (len(p.Enum) == 0 || slices.Contains(p.Enum, value))
}

// parseSchema는 검사기가 쓰는 키워드만 받는다. 모르는 키워드를 넘기면 적어 둔 규칙이 적용되지 않는다.
func parseSchema(data []byte) (schema, error) {
	var file struct {
		Schema               string `json:"$schema"`
		Title                string `json:"title"`
		Type                 string `json:"type"`
		AdditionalProperties *bool  `json:"additionalProperties"`
		Properties           schema `json:"properties"`
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&file); err != nil {
		return nil, err
	}
	if file.Type != "object" || file.AdditionalProperties == nil || *file.AdditionalProperties || file.Properties == nil {
		return nil, fmt.Errorf("type은 object, additionalProperties는 false이고 properties가 있어야 함")
	}
	for _, key := range slices.Sorted(maps.Keys(file.Properties)) {
		p := file.Properties[key]
		if err := p.validate(); err != nil {
			return nil, fmt.Errorf("%s: %w", key, err)
		}
		file.Properties[key] = p
	}
	return file.Properties, nil
}

func readSchemas(root string) (map[string]schema, error) {
	paths, err := filepath.Glob(filepath.Join(root, schemaDir, "*"+schemaSuffix))
	if err != nil {
		return nil, err
	}
	schemas := map[string]schema{}
	for _, file := range paths {
		data, err := os.ReadFile(file)
		if err != nil {
			return nil, err
		}
		name := strings.TrimSuffix(filepath.Base(file), schemaSuffix)
		if schemas[name], err = parseSchema(data); err != nil {
			return nil, fmt.Errorf("%s: %w", file, err)
		}
	}
	return schemas, nil
}
