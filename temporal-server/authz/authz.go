package authz

import (
	"context"

	"go.temporal.io/api/common/v1"
	"go.temporal.io/server/common/authorization"
	"go.temporal.io/server/common/log"
	"go.temporal.io/server/common/log/tag"
	"go.temporal.io/server/common/metrics"
)

const (
	deniedMetric = "authz_denied_requests"
	authType     = "mtls"
	// 거부 로그의 초당 상한. 넘친 거부도 지표에는 들어감
	deniedLogsPerSecond = 10
	// 부르는 쪽이 정하는 값이 로그 한 줄에서 차지하는 글자 수
	maxLoggedRunes = 128
)

type claimMapper struct{}

// NewClaimMapper는 검증된 클라이언트 인증서의 CN을 권한으로 바꾼다.
// 모르는 CN도 오류 없이 권한이 없는 Claims로 돌려주어 모든 거부가 Authorizer의 기록을 지나게 한다.
func NewClaimMapper() authorization.ClaimMapper { return claimMapper{} }

// GetClaims는 서버의 System과 Namespaces를 비워 둔다. 기본 Authorizer로 바뀌어도 권한이 생기지 않음
func (claimMapper) GetClaims(info *authorization.AuthInfo) (*authorization.Claims, error) {
	claims := &authorization.Claims{AuthType: authType}
	if info != nil && info.TLSSubject != nil {
		claims.Subject = info.TLSSubject.CommonName
		claims.Extensions = subjects[claims.Subject]
	}
	return claims, nil
}

type authorizer struct {
	logger  log.Logger
	metrics metrics.Handler
}

func NewAuthorizer(logger log.Logger, handler metrics.Handler) authorization.Authorizer {
	a := &authorizer{
		logger:  log.NewThrottledLogger(logger, func() float64 { return deniedLogsPerSecond }),
		metrics: handler,
	}
	// 0이 없으면 첫 거부가 increase에 잡히지 않음
	for _, role := range []Role{RoleDispatcher, RoleWorker, RoleOperator, RoleAdmin, RoleSystem, roleUnknown} {
		for _, reason := range reasons {
			a.count(role, reason, 0)
		}
	}
	return a
}

// Authorize는 오류를 돌려주지 않고, 거부한 이유를 부른 쪽에 알리지 않는다.
func (a *authorizer) Authorize(
	_ context.Context, claims *authorization.Claims, target *authorization.CallTarget,
) (authorization.Result, error) {
	var subject string
	var grants []Grant
	if claims != nil {
		subject = claims.Subject
		grants, _ = claims.Extensions.([]Grant)
	}
	role, reason := Decide(grants, target)
	if reason == "" {
		return authorization.Result{Decision: authorization.DecisionAllow, Principal: principal(role, subject)}, nil
	}
	a.count(role, reason, 1)
	if target == nil {
		target = &authorization.CallTarget{}
	}
	a.logger.Warn("Temporal API 요청 거부",
		tag.String("subject", truncate(subject)),
		tag.String("role", string(role)),
		tag.String("api", truncate(target.APIName)),
		tag.String("namespace", truncate(target.Namespace)),
		tag.String("reason", string(reason)))
	return authorization.Result{Decision: authorization.DecisionDeny}, nil
}

func (a *authorizer) count(role Role, reason Reason, n int64) {
	a.metrics.Counter(deniedMetric).Record(n,
		metrics.StringTag("role", string(role)), metrics.StringTag("reason", string(reason)))
}

// 서버는 이 값으로 자기가 보낸 요청인지 판단함
func principal(role Role, subject string) *common.Principal {
	if role == RoleSystem {
		return &common.Principal{Type: authorization.InternalPrincipalType, Name: authorization.InternalPrincipalName}
	}
	return &common.Principal{Type: authType, Name: subject}
}

func truncate(s string) string {
	n := 0
	for i := range s {
		if n == maxLoggedRunes {
			return s[:i]
		}
		n++
	}
	return s
}
