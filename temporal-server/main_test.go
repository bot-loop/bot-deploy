package main

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"go.temporal.io/server/common/config"
	"go.temporal.io/server/temporal"
	"gopkg.in/yaml.v3"
)

// repositoryConfig는 compose/data.yaml이 서버에 주는 설정 파일을 만든다. Helm의 렌더링 결과와 같은 구조
func repositoryConfig(t *testing.T) string {
	t.Helper()
	content, err := os.ReadFile("../compose/data.yaml")
	if err != nil {
		t.Fatal(err)
	}
	var compose struct {
		Configs map[string]struct{ Content string }
	}
	if err := yaml.Unmarshal(content, &compose); err != nil {
		t.Fatal(err)
	}
	text := compose.Configs["temporal-config"].Content
	if text == "" {
		t.Fatal("compose/data.yaml에 temporal-config가 없음")
	}
	file := filepath.Join(t.TempDir(), "config.yaml")
	if err := os.WriteFile(file, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
	return file
}

func clearServerEnv(t *testing.T) {
	t.Helper()
	for _, flag := range buildCLI().Flags {
		if f, ok := flag.(interface{ GetEnvVars() []string }); ok {
			for _, name := range f.GetEnvVars() {
				unsetenv(t, name)
			}
		}
	}
	unsetenv(t, "TEMPORAL_SERVICES")
	unsetenv(t, config.EnvKeyAllowNoAuth)
}

func unsetenv(t *testing.T, name string) {
	t.Helper()
	t.Setenv(name, "")
	if err := os.Unsetenv(name); err != nil {
		t.Fatal(err)
	}
}

func TestStartRefuses(t *testing.T) {
	clearServerEnv(t)
	file := repositoryConfig(t)
	load := func(t *testing.T) *config.Config {
		cfg, err := config.Load(config.WithConfigFile(file))
		if err != nil {
			t.Fatal(err)
		}
		return cfg
	}
	for _, allowed := range []string{"", "false", "0"} {
		if err := checkStart(load(t), temporal.DefaultServices, allowed); err != nil {
			t.Errorf("저장소의 설정, TEMPORAL_ALLOW_NO_AUTH=%q: %v", allowed, err)
		}
	}
	for _, tc := range []struct {
		name, want  string
		allowNoAuth string
		services    []string
		change      func(*config.Config)
	}{
		{name: "인증 없이", allowNoAuth: "true", want: "TEMPORAL_ALLOW_NO_AUTH"},
		{name: "뜻을 알 수 없는 값", allowNoAuth: "yes", want: "TEMPORAL_ALLOW_NO_AUTH"},
		{name: "authorizer", want: "global.authorization", change: func(c *config.Config) { c.Global.Authorization.Authorizer = "default" }},
		{name: "claimMapper", want: "global.authorization", change: func(c *config.Config) { c.Global.Authorization.ClaimMapper = "default" }},
		{name: "설정의 internal-frontend", want: "internal-frontend", change: func(c *config.Config) {
			c.Services["internal-frontend"] = config.Service{}
		}},
		{name: "--service의 internal-frontend", want: "internal-frontend", services: []string{"frontend", "internal-frontend"}},
		{name: "클라이언트 인증 끔", want: "requireClientAuth", change: func(c *config.Config) {
			c.Global.TLS.Frontend.Server.RequireClientAuth = false
		}},
		{name: "클라이언트 CA 없음", want: "clientCaFiles", change: func(c *config.Config) {
			c.Global.TLS.Frontend.Server.ClientCAFiles = nil
		}},
		{name: "빈 클라이언트 CA", want: "clientCaFiles", change: func(c *config.Config) {
			c.Global.TLS.Frontend.Server.ClientCAFiles = []string{""}
		}},
		{name: "평문 frontend", want: "인증서와 키가 없음", change: func(c *config.Config) {
			c.Global.TLS.Frontend.Server.KeyFile = ""
		}},
		{name: "호스트별 설정", want: "hostOverrides", change: func(c *config.Config) {
			c.Global.TLS.Frontend.PerHostOverrides = map[string]config.ServerTLS{"other": {}}
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			cfg := load(t)
			if tc.change != nil {
				tc.change(cfg)
			}
			services := tc.services
			if services == nil {
				services = temporal.DefaultServices
			}
			err := checkStart(cfg, services, tc.allowNoAuth)
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Errorf("오류 %v, 기대값 %q", err, tc.want)
			}
		})
	}

	// 실제 start가 위 검사를 부르는지. 검사가 없으면 DB 접속까지 가서 다른 오류가 남
	run := func(args ...string) error {
		app := buildCLI()
		app.Writer, app.ErrWriter = io.Discard, io.Discard
		return app.Run(append([]string{"temporal-server"}, args...))
	}
	for _, args := range [][]string{
		{"--allow-no-auth", "--config-file", file, "start"},
		{"--config-file", file, "start", "--allow-no-auth"},
	} {
		if err := run(args...); err == nil || !strings.Contains(err.Error(), "flag provided but not defined: -allow-no-auth") {
			t.Errorf("%v: %v", args, err)
		}
	}
	if err := run("--config-file", file, "start", "--service", "internal-frontend"); err == nil || !strings.Contains(err.Error(), "internal-frontend") {
		t.Errorf("start --service internal-frontend: %v", err)
	}
	if err := run("--config-file", file, "start", "--services", "frontend,internal-frontend"); err == nil || !strings.Contains(err.Error(), "internal-frontend") {
		t.Errorf("start --services: %v", err)
	}
	t.Setenv(config.EnvKeyAllowNoAuth, "true")
	if err := run("--config-file", file, "start"); err == nil || !strings.Contains(err.Error(), config.EnvKeyAllowNoAuth) {
		t.Errorf("%s=true start: %v", config.EnvKeyAllowNoAuth, err)
	}
}
