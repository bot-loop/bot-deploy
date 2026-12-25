package authz

import (
	"context"
	"crypto/x509/pkix"
	"fmt"
	"maps"
	"strings"
	"testing"

	"go.temporal.io/api/common/v1"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/server/common/authorization"
	"go.temporal.io/server/common/log"
	"go.temporal.io/server/common/metrics"
	"go.temporal.io/server/common/metrics/metricstest"
	"go.uber.org/zap"
	"go.uber.org/zap/zapcore"
	"go.uber.org/zap/zaptest/observer"
)

func claimsOf(t *testing.T, cn string) *authorization.Claims {
	t.Helper()
	claims, err := NewClaimMapper().GetClaims(&authorization.AuthInfo{TLSSubject: &pkix.Name{CommonName: cn}})
	if err != nil {
		t.Fatal(err)
	}
	return claims
}

func authorize(t *testing.T, a authorization.Authorizer, claims *authorization.Claims, target *authorization.CallTarget) authorization.Result {
	t.Helper()
	result, err := a.Authorize(context.Background(), claims, target)
	if err != nil {
		t.Fatalf("오류를 돌려줌: %v", err)
	}
	return result
}

func TestUnknownSubjectDenied(t *testing.T) {
	a := NewAuthorizer(log.NewNoopLogger(), metrics.NoopMetricsHandler)
	target := &authorization.CallTarget{APIName: workflowPrefix + "GetSystemInfo"}
	claims := map[string]*authorization.Claims{
		"nil Claims":          nil,
		"형식이 다른 Extensions":   {Subject: "bot-worker", Extensions: "worker"},
		"서버 표준 권한만 있는 Claims": {Subject: "bot-worker", System: authorization.RoleAdmin},
	}
	for _, cn := range []string{"", "stranger", "Bot-worker", "BOT-WORKER", "bot-worker.example", "bot-worker ", "bot-", "temporal-internode"} {
		claims[fmt.Sprintf("CN %q", cn)] = claimsOf(t, cn)
	}
	// 인증서 없이 토큰만 보낸 접속
	tokenOnly, err := NewClaimMapper().GetClaims(&authorization.AuthInfo{AuthToken: "Bearer bot-worker"})
	if err != nil {
		t.Fatal(err)
	}
	claims["토큰만"] = tokenOnly
	for name, c := range claims {
		result := authorize(t, a, c, target)
		if result.Decision != authorization.DecisionDeny || result.Principal != nil || result.Reason != "" {
			t.Errorf("%s: %+v", name, result)
		}
		var grants []Grant
		if c != nil {
			grants, _ = c.Extensions.([]Grant)
		}
		if role, reason := Decide(grants, target); role != roleUnknown || reason != ReasonUnknownSubject {
			t.Errorf("%s: 역할 %s, 이유 %s", name, role, reason)
		}
	}
	for cn := range subjects {
		if result := authorize(t, a, claimsOf(t, cn), target); result.Decision != authorization.DecisionAllow {
			t.Errorf("아는 주체 %s를 거부함", cn)
		}
	}
}

// 기본 Authorizer로 바뀌어도 권한이 생기지 않음
func TestClaimsCarryNoServerRoles(t *testing.T) {
	for cn := range subjects {
		claims := claimsOf(t, cn)
		if claims.System != authorization.RoleUndefined || claims.Namespaces != nil || claims.Subject != cn {
			t.Errorf("%s: %+v", cn, claims)
		}
	}
}

func TestSystemPrincipal(t *testing.T) {
	a := NewAuthorizer(log.NewNoopLogger(), metrics.NoopMetricsHandler)
	target := &authorization.CallTarget{APIName: workflowPrefix + "GetSystemInfo"}
	for cn, want := range map[string]*common.Principal{
		"temporal-worker":   {Type: "temporal", Name: "internal"},
		"temporal-frontend": {Type: "mtls", Name: "temporal-frontend"},
		"bot-worker":        {Type: "mtls", Name: "bot-worker"},
	} {
		if got := authorize(t, a, claimsOf(t, cn), target).Principal; !got.Equal(want) {
			t.Errorf("%s: %v", cn, got)
		}
	}
}

func TestDenialIsRecorded(t *testing.T) {
	handler := metricstest.NewCaptureHandler()
	capture := handler.StartCapture()
	core, logs := observer.New(zapcore.DebugLevel)
	a := NewAuthorizer(log.NewZapLogger(zap.New(core)), handler)

	type labels struct{ role, reason string }
	counts := map[labels]int64{}
	read := func() {
		clear(counts)
		for _, r := range capture.SnapshotMetric(deniedMetric) {
			if len(r.Tags) != 2 {
				t.Errorf("라벨 %v", r.Tags)
			}
			counts[labels{r.Tags["role"], r.Tags["reason"]}] += r.Value.(int64)
		}
	}
	read()
	want := map[labels]int64{}
	for _, role := range []string{"dispatcher", "worker", "operator", "admin", "system", "unknown"} {
		for _, reason := range []string{
			"unknown_subject", "unknown_api", "api_not_allowed", "namespace_not_allowed", "terminate_policy",
			"internal_task_queue", "internal_workflow",
		} {
			want[labels{role, reason}] = 0
		}
	}
	if !maps.Equal(counts, want) {
		t.Fatalf("시작 직후의 지표 %v", counts)
	}

	const secret = "본문에만-있는-값"
	authorize(t, a, claimsOf(t, "bot-worker"), &authorization.CallTarget{
		APIName: terminateAPI, Namespace: "bot-runtime",
		Request: &workflowservice.TerminateWorkflowExecutionRequest{Namespace: "bot-runtime", Reason: secret, Identity: secret},
	})
	// 허용한 요청은 기록하지 않음
	authorize(t, a, claimsOf(t, "temporal-web"), &authorization.CallTarget{APIName: terminateAPI, Namespace: "bot-runtime"})
	read()
	want[labels{"worker", "api_not_allowed"}] = 1
	if !maps.Equal(counts, want) {
		t.Errorf("거부 하나 뒤의 지표 %v", counts)
	}
	entries := logs.All()
	if len(entries) != 1 {
		t.Fatalf("로그 %d줄", len(entries))
	}
	if entries[0].Level != zapcore.WarnLevel || entries[0].Message != "Temporal API 요청 거부" {
		t.Errorf("%s %q", entries[0].Level, entries[0].Message)
	}
	fields := entries[0].ContextMap()
	// 서버의 로거가 부른 자리를 붙임
	delete(fields, "logging-call-at")
	wantFields := map[string]any{
		"subject": "bot-worker", "role": "worker", "api": terminateAPI, "namespace": "bot-runtime", "reason": "api_not_allowed",
	}
	if !maps.Equal(fields, wantFields) {
		t.Errorf("로그 필드 %v", fields)
	}
	if strings.Contains(fmt.Sprint(entries), secret) {
		t.Error("요청 본문이 로그에 있음")
	}

	// 넘친 로그도 지표에는 모두 들어감
	long := strings.Repeat("가", 1000)
	for range 200 {
		authorize(t, a, claimsOf(t, long), &authorization.CallTarget{APIName: "/" + long, Namespace: long})
	}
	read()
	if got := counts[labels{"unknown", "unknown_subject"}]; got != 200 {
		t.Errorf("거부 200건 뒤의 지표 %d", got)
	}
	if n := logs.Len(); n < 2 || n > 50 {
		t.Errorf("거부 201건의 로그 %d줄", n)
	}
	last := logs.All()[logs.Len()-1].ContextMap()
	for _, key := range []string{"subject", "api", "namespace"} {
		if n := len([]rune(last[key].(string))); n != maxLoggedRunes {
			t.Errorf("%s 길이 %d", key, n)
		}
	}
	authorize(t, a, nil, nil)
}
