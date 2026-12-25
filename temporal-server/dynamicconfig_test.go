package main

import (
	"maps"
	"os"
	"path/filepath"
	"testing"
	"time"

	"go.temporal.io/server/common/config"
	"go.temporal.io/server/common/dynamicconfig"
	"go.temporal.io/server/common/log"
	"go.temporal.io/server/common/metrics"
)

func TestPinnedDynamicConfig(t *testing.T) {
	file := filepath.Join(t.TempDir(), "dynamic.yaml")
	at := time.Now()
	write := func(enabled, other string) {
		t.Helper()
		// 서버는 키의 대소문자를 가리지 않음
		text := "System.DisableStreamingAuthorizer: [{value: " + enabled + "}]\n" +
			"system.enableCrossNamespaceCommands: [{value: " + enabled + "}]\n" +
			"frontend.enableTokenNamespaceEnforcement: [{value: false}]\n" +
			"frontend.exposeAuthorizerErrors: [{value: " + enabled + "}]\n" +
			"frontend.rps: [{value: " + other + "}]\n"
		if err := os.WriteFile(file, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
		at = at.Add(time.Minute)
		if err := os.Chtimes(file, at, at); err != nil {
			t.Fatal(err)
		}
	}
	write("true", "11")
	stopped := make(chan any)
	t.Cleanup(func() { close(stopped) })
	client, err := newDynamicConfig(
		&config.Config{DynamicConfigClient: &dynamicconfig.FileBasedClientConfig{Filepath: file, PollInterval: time.Hour}},
		log.NewNoopLogger(), stopped, metrics.NoopMetricsHandler)
	if err != nil {
		t.Fatal(err)
	}
	pinned, ok := client.(pinnedClient)
	if !ok {
		t.Fatalf("%T: 키를 고정하지 않는 클라이언트", client)
	}

	values := dynamicconfig.NewCollection(client, log.NewNoopLogger())
	for name, got := range map[string]bool{
		"disableStreamingAuthorizer":      !dynamicconfig.DisableStreamingAuthorizer.Get(values)(),
		"enableCrossNamespaceCommands":    !dynamicconfig.EnableCrossNamespaceCommands.Get(values)(),
		"enableTokenNamespaceEnforcement": dynamicconfig.EnableTokenNamespaceEnforcement.Get(values)(),
		"exposeAuthorizerErrors":          !dynamicconfig.ExposeAuthorizerErrors.Get(values)(),
	} {
		if !got {
			t.Errorf("%s: 파일의 값을 씀", name)
		}
	}
	if got := dynamicconfig.FrontendRPS.Get(values)(); got != 11 {
		t.Errorf("고정하지 않은 frontend.rps: %d", got)
	}

	notified := map[dynamicconfig.Key][]dynamicconfig.ConstrainedValue{}
	cancel := pinned.Subscribe(func(changed map[dynamicconfig.Key][]dynamicconfig.ConstrainedValue) { maps.Copy(notified, changed) })
	defer cancel()
	write("false", "12")
	if err := pinned.file.(*dynamicconfig.FileBasedClient).Update(); err != nil {
		t.Fatal(err)
	}
	if v := notified[dynamicconfig.FrontendRPS.Key()]; len(v) != 1 || v[0].Value != 12 {
		t.Errorf("frontend.rps의 변경 알림 %v", v)
	}
	if len(notified) != 1 {
		t.Errorf("고정한 키의 변경도 알림: %v", notified)
	}
}
