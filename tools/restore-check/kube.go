package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"time"

	"github.com/jackc/pgx/v5"
	"go.yaml.in/yaml/v3"
)

const (
	resultsMap = "restore-check-results"
	clusterAPI = "postgresql.cnpg.io/v1"
)

// kubeConfig는 쿠버네티스. 운영과 다른 네임스페이스에 CNPG Cluster를 만듦
type kubeConfig struct {
	Namespace string `json:"namespace"`
	Manifests string `json:"manifests"` // <이름>.yaml마다 Cluster 하나
	Stores    string `json:"stores"`    // 백업 저장소의 Secret. <Secret 이름>/<키>
	Listen    string `json:"listen"`    // 지표를 내는 주소
	API       string `json:"api"`
	Account   string `json:"account"` // 서비스 계정 폴더
}

type kube struct {
	conf    kubeConfig
	client  *http.Client
	metrics atomic.Pointer[string]
	poll    time.Duration
	served  bool
}

func newKube(conf kubeConfig) (*kube, error) {
	ca, err := os.ReadFile(filepath.Join(conf.Account, "ca.crt"))
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		return nil, errors.New("API 서버의 CA를 읽지 못함")
	}
	own, err := os.ReadFile(filepath.Join(conf.Account, "namespace"))
	if err != nil {
		return nil, err
	}
	// 정리가 네임스페이스 안의 것을 지우므로 운영과 같으면 시작하지 않음
	if ns := strings.TrimSpace(string(own)); conf.Namespace == "" || conf.Namespace == ns {
		return nil, fmt.Errorf("리허설 네임스페이스 %q가 운영(%s)과 달라야 함", conf.Namespace, ns)
	}
	return &kube{conf: conf, poll: 5 * time.Second, client: &http.Client{
		Timeout:   30 * time.Second,
		Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}},
	}}, nil
}

type statusError struct {
	code int
	text string
}

func (e statusError) Error() string { return fmt.Sprintf("쿠버네티스 API %d: %s", e.code, e.text) }

func isStatus(err error, code int) bool {
	var s statusError
	return errors.As(err, &s) && s.code == code
}

func (k *kube) clusters() string {
	return "/apis/" + clusterAPI + "/namespaces/" + k.conf.Namespace + "/clusters"
}
func (k *kube) core(kind string) string {
	return "/api/v1/namespaces/" + k.conf.Namespace + "/" + kind
}

func (k *kube) call(ctx context.Context, method, path string, body, out any) error {
	var reader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, k.conf.API+path, reader)
	if err != nil {
		return err
	}
	// 토큰은 도는 동안 바뀜
	token, err := os.ReadFile(filepath.Join(k.conf.Account, "token"))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(token)))
	req.Header.Set("Content-Type", "application/json")
	if method == http.MethodPatch {
		req.Header.Set("Content-Type", "application/merge-patch+json")
	}
	res, err := k.client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	b, err := io.ReadAll(res.Body)
	if err != nil {
		return err
	}
	if res.StatusCode >= 300 {
		var status struct {
			Message string `json:"message"`
		}
		_ = json.Unmarshal(b, &status) // 본문이 JSON이 아니면 상태 코드만 남김
		return statusError{res.StatusCode, status.Message}
	}
	if out == nil {
		return nil
	}
	return json.Unmarshal(b, out)
}

// put은 만들고, 있으면 덮어씀. 리허설 네임스페이스에서만 씀
func (k *kube) put(ctx context.Context, kind, name string, object map[string]any) error {
	err := k.call(ctx, http.MethodPost, k.core(kind), object, nil)
	if isStatus(err, http.StatusConflict) {
		return k.call(ctx, http.MethodPut, k.core(kind)+"/"+name, object, nil)
	}
	return err
}

func instance(name string) string { return name + "-pg-rehearsal" }

// manifest는 차트가 만든 Cluster를 읽음. 저장소에 쓰는 설정이 있거나 복구가 아니면 거부함
func (k *kube) manifest(name string, target *time.Time) (map[string]any, error) {
	path := filepath.Join(k.conf.Manifests, name+".yaml")
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var doc struct {
		APIVersion string         `yaml:"apiVersion"`
		Kind       string         `yaml:"kind"`
		Spec       map[string]any `yaml:"spec"`
	}
	if err := yaml.Unmarshal(b, &doc); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	bootstrap, _ := doc.Spec["bootstrap"].(map[string]any)
	recovery, _ := bootstrap["recovery"].(map[string]any)
	switch {
	case doc.APIVersion != clusterAPI || doc.Kind != "Cluster" || recovery == nil:
		return nil, fmt.Errorf("%s: 백업에서 복구하는 Cluster가 아님", path)
	case doc.Spec["plugins"] != nil || doc.Spec["backup"] != nil:
		return nil, fmt.Errorf("%s: 운영의 백업 저장소에 쓰는 설정이 있음", path)
	}
	if target != nil {
		recovery["recoveryTarget"] = map[string]any{"targetTime": target.Format(time.RFC3339Nano)}
	}
	return map[string]any{
		"apiVersion": doc.APIVersion, "kind": doc.Kind, "spec": doc.Spec,
		"metadata": map[string]any{"name": instance(name), "namespace": k.conf.Namespace},
	}, nil
}

func (k *kube) restore(ctx context.Context, name string, target *time.Time) error {
	object, err := k.manifest(name, target)
	if err != nil {
		return err
	}
	if err := k.copyStores(ctx); err != nil {
		return err
	}
	err = k.call(ctx, http.MethodPost, k.clusters(), object, nil)
	if isStatus(err, http.StatusConflict) {
		return errBusy
	}
	if err != nil {
		return err
	}
	phase := ""
	for {
		var got struct {
			Status struct {
				Phase      string `json:"phase"`
				Conditions []struct{ Type, Status string }
			} `json:"status"`
		}
		err := k.call(ctx, http.MethodGet, k.clusters()+"/"+instance(name), nil, &got)
		switch {
		case ctx.Err() != nil:
			return fmt.Errorf("마지막 상태 %q", phase)
		case isStatus(err, http.StatusNotFound):
			return errors.New("복구하는 중에 Cluster가 지워짐")
		case err != nil: // API 서버가 잠시 응답하지 않아도 복구는 이어짐
			slog.Warn("Cluster 상태를 읽지 못함", "error", err.Error())
		}
		if got.Status.Phase != "" && got.Status.Phase != phase {
			phase = got.Status.Phase
			slog.Info("복구 중", "cluster", instance(name), "phase", phase)
		}
		for _, c := range got.Status.Conditions {
			if c.Type == "Ready" && c.Status == "True" {
				return k.waitOpen(ctx, name)
			}
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("마지막 상태 %q", phase)
		case <-time.After(k.poll):
		}
	}
}

// waitOpen은 운영자가 새 비밀번호를 넣을 때까지 접속을 되풀이함
func (k *kube) waitOpen(ctx context.Context, name string) error {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	for {
		conn, err := k.open(ctx, name, "postgres")
		if err == nil {
			closeDB(conn)
			return nil
		}
		select {
		case <-ctx.Done():
			return err
		case <-time.After(k.poll):
		}
	}
}

// copyStores는 이 파드에 붙은 저장소 자격 증명을 리허설 네임스페이스에 둠. 끝나면 clean이 지움
func (k *kube) copyStores(ctx context.Context) error {
	dirs, err := os.ReadDir(k.conf.Stores)
	if err != nil {
		return err
	}
	for _, dir := range dirs {
		data := map[string]any{}
		files, err := os.ReadDir(filepath.Join(k.conf.Stores, dir.Name()))
		if err != nil {
			return err
		}
		for _, f := range files {
			if strings.HasPrefix(f.Name(), ".") { // kubelet이 만드는 ..data
				continue
			}
			b, err := os.ReadFile(filepath.Join(k.conf.Stores, dir.Name(), f.Name()))
			if err != nil {
				return err
			}
			data[f.Name()] = base64.StdEncoding.EncodeToString(b)
		}
		if err := k.put(ctx, "secrets", dir.Name(), map[string]any{
			"apiVersion": "v1", "kind": "Secret", "data": data,
			"metadata": map[string]any{"name": dir.Name()},
		}); err != nil {
			return fmt.Errorf("Secret %s: %w", dir.Name(), err)
		}
	}
	return nil
}

func (k *kube) secret(ctx context.Context, name, key string) (string, error) {
	var got struct {
		Data map[string][]byte `json:"data"`
	}
	if err := k.call(ctx, http.MethodGet, k.core("secrets")+"/"+name, nil, &got); err != nil {
		return "", fmt.Errorf("Secret %s: %w", name, err)
	}
	if len(got.Data[key]) == 0 {
		return "", fmt.Errorf("Secret %s에 %s가 없음", name, key)
	}
	return string(got.Data[key]), nil
}

// open은 CNPG가 복구한 인스턴스에 새로 만든 비밀번호와 CA로 접속함. 운영의 비밀번호는 통하지 않음
func (k *kube) open(ctx context.Context, name, db string) (*pgx.Conn, error) {
	password, err := k.secret(ctx, instance(name)+"-app", "password")
	if err != nil {
		return nil, err
	}
	ca, err := k.secret(ctx, instance(name)+"-ca", "ca.crt")
	if err != nil {
		return nil, err
	}
	file, err := os.CreateTemp("", "restore-check-ca-")
	if err != nil {
		return nil, err
	}
	defer os.Remove(file.Name())
	if _, err := file.WriteString(ca); err != nil {
		return nil, errors.Join(err, file.Close())
	}
	if err := file.Close(); err != nil {
		return nil, err
	}
	return openDB(ctx, fmt.Sprintf("host=%s-rw.%s.svc port=5432 dbname=%s user=%s sslmode=verify-full sslrootcert=%s",
		instance(name), k.conf.Namespace, db, name, file.Name()), password)
}

// clean은 Cluster와 볼륨이 다 지워질 때까지 기다림. 다음 클러스터가 같은 디스크를 쓰기 때문
func (k *kube) clean(ctx context.Context, name string) error {
	err := k.call(ctx, http.MethodDelete, k.clusters()+"/"+instance(name),
		map[string]any{"apiVersion": "v1", "kind": "DeleteOptions", "propagationPolicy": "Foreground"}, nil)
	for err == nil {
		select {
		case <-ctx.Done():
			return fmt.Errorf("%s가 지워지지 않음", instance(name))
		case <-time.After(k.poll):
		}
		err = k.call(ctx, http.MethodGet, k.clusters()+"/"+instance(name), nil, nil)
	}
	if !isStatus(err, http.StatusNotFound) {
		return err
	}
	// 사람이 다른 클러스터를 따로 리허설하는 중이면 그쪽이 자격 증명을 씀
	var left struct{ Items []struct{} }
	if err := k.call(ctx, http.MethodGet, k.clusters(), nil, &left); err != nil || len(left.Items) > 0 {
		return err
	}
	dirs, err := os.ReadDir(k.conf.Stores)
	if err != nil {
		return err
	}
	for _, dir := range dirs {
		if err := k.call(ctx, http.MethodDelete, k.core("secrets")+"/"+dir.Name(), nil, nil); err != nil && !isStatus(err, http.StatusNotFound) {
			return err
		}
	}
	return nil
}

func (k *kube) load(ctx context.Context, name string) (s state, err error) {
	var got struct {
		Data map[string]string `json:"data"`
	}
	err = k.call(ctx, http.MethodGet, k.core("configmaps")+"/"+resultsMap, nil, &got)
	if isStatus(err, http.StatusNotFound) || err == nil && got.Data[name] == "" {
		return s, nil
	}
	if err != nil {
		return s, err
	}
	if err := json.Unmarshal([]byte(got.Data[name]), &s); err != nil {
		return s, fmt.Errorf("%s의 %s: %w", resultsMap, name, err)
	}
	return s, nil
}

func (k *kube) save(ctx context.Context, name string, s state) error {
	b, err := json.Marshal(s)
	if err != nil {
		return err
	}
	object := map[string]any{"data": map[string]any{name: string(b)}}
	err = k.call(ctx, http.MethodPatch, k.core("configmaps")+"/"+resultsMap, object, nil)
	if !isStatus(err, http.StatusNotFound) {
		return err
	}
	object["apiVersion"], object["kind"] = "v1", "ConfigMap"
	object["metadata"] = map[string]any{"name": resultsMap}
	return k.call(ctx, http.MethodPost, k.core("configmaps"), object, nil)
}

// publish는 /metrics가 돌려줄 글을 바꿈. 처음 부를 때 서버를 띄움
func (k *kube) publish(text string) error {
	k.metrics.Store(&text)
	if k.served {
		return nil
	}
	k.served = true
	mux := http.NewServeMux()
	mux.HandleFunc("GET /metrics", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4")
		_, _ = io.WriteString(w, *k.metrics.Load())
	})
	server := &http.Server{Addr: k.conf.Listen, Handler: mux, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		slog.Error("지표 서버가 멈춤", "error", server.ListenAndServe().Error())
		os.Exit(1)
	}()
	return nil
}
