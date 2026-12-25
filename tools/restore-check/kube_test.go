package main

import (
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

const goodManifest = `
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: {name: runtime-pg, namespace: bot-platform}
spec:
  instances: 1
  bootstrap: {recovery: {source: origin, database: runtime}}
`

// api는 이름으로 넣고 빼는 가짜 API 서버. 리허설 네임스페이스 밖의 요청은 테스트를 실패시킴
type api struct {
	mu      sync.Mutex
	objects map[string]map[string]any
}

func (a *api) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	a.mu.Lock()
	defer a.mu.Unlock()
	reply := func(code int, v any) {
		w.WriteHeader(code)
		_ = json.NewEncoder(w).Encode(v)
	}
	if !strings.Contains(r.URL.Path, "/namespaces/rehearsal/") || r.Header.Get("Authorization") != "Bearer secret-token" {
		reply(http.StatusForbidden, map[string]any{"message": "거부: " + r.URL.Path})
		return
	}
	b, _ := io.ReadAll(r.Body)
	var body map[string]any
	_ = json.Unmarshal(b, &body)
	old, found := a.objects[r.URL.Path]
	switch r.Method {
	case http.MethodPost:
		path := r.URL.Path + "/" + body["metadata"].(map[string]any)["name"].(string)
		if _, exists := a.objects[path]; exists {
			reply(http.StatusConflict, map[string]any{"message": "이미 있음"})
			return
		}
		a.objects[path] = body
		reply(http.StatusCreated, body)
	case http.MethodGet:
		if strings.HasSuffix(r.URL.Path, "/clusters") {
			items := []any{}
			for path, o := range a.objects {
				if strings.HasPrefix(path, r.URL.Path+"/") {
					items = append(items, o)
				}
			}
			reply(http.StatusOK, map[string]any{"items": items})
			return
		}
		if !found {
			reply(http.StatusNotFound, map[string]any{"message": "없음"})
			return
		}
		reply(http.StatusOK, old)
	case http.MethodPut:
		a.objects[r.URL.Path] = body
		reply(http.StatusOK, body)
	case http.MethodPatch:
		if !found {
			reply(http.StatusNotFound, map[string]any{"message": "없음"})
			return
		}
		for k, v := range body["data"].(map[string]any) {
			old["data"].(map[string]any)[k] = v
		}
		reply(http.StatusOK, old)
	case http.MethodDelete:
		if !found {
			reply(http.StatusNotFound, map[string]any{"message": "없음"})
			return
		}
		delete(a.objects, r.URL.Path)
		reply(http.StatusOK, map[string]any{})
	}
}

func write(t *testing.T, path, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}

func fakeKube(t *testing.T) (*kube, *api) {
	t.Helper()
	a := &api{objects: map[string]map[string]any{}}
	server := httptest.NewTLSServer(a)
	t.Cleanup(server.Close)
	dir := t.TempDir()
	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: server.Certificate().Raw})
	write(t, dir+"/account/ca.crt", string(ca))
	write(t, dir+"/account/token", "secret-token\n")
	write(t, dir+"/account/namespace", "bot-platform")
	write(t, dir+"/manifests/runtime.yaml", goodManifest)
	write(t, dir+"/stores/postgres-backup-s3/access-key", "key")
	write(t, dir+"/stores/postgres-backup-s3/..data/access-key", "key")
	k, err := newKube(kubeConfig{Namespace: "rehearsal", Manifests: dir + "/manifests", Stores: dir + "/stores",
		API: server.URL, Account: dir + "/account"})
	if err != nil {
		t.Fatal(err)
	}
	k.poll = time.Millisecond
	return k, a
}

const (
	clusterPath = "/apis/postgresql.cnpg.io/v1/namespaces/rehearsal/clusters/runtime-pg-rehearsal"
	secretPath  = "/api/v1/namespaces/rehearsal/secrets/postgres-backup-s3"
)

func TestKubeRefusesProductionNamespace(t *testing.T) {
	k, _ := fakeKube(t)
	for _, ns := range []string{"bot-platform", ""} {
		conf := k.conf
		conf.Namespace = ns
		if _, err := newKube(conf); err == nil {
			t.Errorf("네임스페이스 %q를 받아들임", ns)
		}
	}
}

func TestKubeManifest(t *testing.T) {
	k, _ := fakeKube(t)
	target, _ := time.Parse(time.RFC3339, "2026-12-23T09:41:00+09:00")
	got, err := k.manifest("runtime", &target)
	if err != nil {
		t.Fatal(err)
	}
	// 매니페스트에 운영의 이름이 적혀 있어도 쓰지 않음
	meta := got["metadata"].(map[string]any)
	if meta["name"] != "runtime-pg-rehearsal" || meta["namespace"] != "rehearsal" {
		t.Errorf("%v", meta)
	}
	b, _ := json.Marshal(got["spec"])
	if !strings.Contains(string(b), `"recoveryTarget":{"targetTime":"2026-12-23T09:41:00+09:00"}`) {
		t.Errorf("목표 시각이 없음: %s", b)
	}
	for name, text := range map[string]string{
		"새 DB":     strings.Replace(goodManifest, "recovery:", "initdb:", 1),
		"다른 종류":    strings.Replace(goodManifest, "kind: Cluster", "kind: Pooler", 1),
		"WAL 보관":   goodManifest + "  plugins: [{name: barman-cloud.cloudnative-pg.io, isWALArchiver: true}]\n",
		"백업":       goodManifest + "  backup: {volumeSnapshot: {}}\n",
		"빈 파일":     "",
		"YAML이 아님": "{",
	} {
		write(t, k.conf.Manifests+"/runtime.yaml", text)
		if _, err := k.manifest("runtime", nil); err == nil {
			t.Errorf("%s: 받아들임", name)
		}
	}
}

func TestKubeRestoreIsExclusive(t *testing.T) {
	k, a := fakeKube(t)
	a.objects[clusterPath] = map[string]any{"metadata": map[string]any{"name": "runtime-pg-rehearsal"}}
	if err := k.restore(t.Context(), "runtime", nil); !errors.Is(err, errBusy) {
		t.Errorf("다른 리허설이 있는데 %v", err)
	}
}

func TestKubeCreatesAndCleans(t *testing.T) {
	k, a := fakeKube(t)
	done := make(chan error, 1)
	go func() { done <- k.restore(t.Context(), "runtime", nil) }()
	var stored map[string]any
	for stored == nil {
		a.mu.Lock()
		stored = a.objects[clusterPath]
		a.mu.Unlock()
		time.Sleep(time.Millisecond)
	}
	a.mu.Lock()
	if data := a.objects[secretPath]["data"].(map[string]any); len(data) != 1 || data["access-key"] != "a2V5" {
		t.Errorf("저장소의 자격 증명 %v", data)
	}
	// 다른 클러스터의 리허설이 자격 증명을 쓰는 중
	other := strings.Replace(clusterPath, "runtime", "ontology", 1)
	a.objects[other] = map[string]any{}
	a.mu.Unlock()
	if err := k.clean(t.Context(), "runtime"); err != nil {
		t.Fatal(err)
	}
	if err := <-done; err == nil || !strings.Contains(err.Error(), "지워짐") {
		t.Errorf("지워진 Cluster를 기다림: %v", err)
	}
	if a.objects[secretPath] == nil {
		t.Error("다른 리허설이 쓰는 자격 증명을 지움")
	}
	if err := k.clean(t.Context(), "ontology"); err != nil || len(a.objects) != 0 {
		t.Errorf("%v, 남은 것 %v", err, a.objects)
	}
	if err := k.clean(t.Context(), "runtime"); err != nil {
		t.Errorf("없는 것을 지움: %v", err)
	}
}

func TestKubeStore(t *testing.T) {
	k, _ := fakeKube(t)
	if s, err := k.load(t.Context(), "runtime"); err != nil || s.Failures != 0 {
		t.Fatalf("없는 기록: %+v %v", s, err)
	}
	for name, failures := range map[string]int{"runtime": 1, "ontology": 2} {
		if err := k.save(t.Context(), name, state{Failures: failures}); err != nil {
			t.Fatal(err)
		}
	}
	for name, failures := range map[string]int{"runtime": 1, "ontology": 2} {
		if s, err := k.load(t.Context(), name); err != nil || s.Failures != failures {
			t.Errorf("%s: %+v %v", name, s, err)
		}
	}
}
