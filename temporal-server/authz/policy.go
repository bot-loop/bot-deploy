// Package authz는 클라이언트 인증서의 주체마다 부를 수 있는 Temporal API를 정한다.
// 결정과 이유는 docs/design/tasks/dp-tp-authz.md, 권한 표는 docs/design/temporal.md.
package authz

import (
	"slices"

	"go.temporal.io/api/operatorservice/v1"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/server/api/adminservice/v1"
	"go.temporal.io/server/common/authorization"
	"google.golang.org/grpc"
	"google.golang.org/grpc/health/grpc_health_v1"
)

type Role string

const (
	RoleDispatcher Role = "dispatcher"
	RoleWorker     Role = "worker"
	RoleOperator   Role = "operator"
	RoleAdmin      Role = "admin"
	RoleSystem     Role = "system"
	// 모르는 주체의 거부를 기록할 때만 쓰는 이름
	roleUnknown Role = "unknown"
)

// Grant는 역할과 그 역할이 닿는 네임스페이스. Namespaces가 비면 모든 네임스페이스
type Grant struct {
	Role       Role
	Namespaces []string
}

type Reason string

const (
	ReasonUnknownSubject  Reason = "unknown_subject"
	ReasonUnknownAPI      Reason = "unknown_api"
	ReasonAPINotAllowed   Reason = "api_not_allowed"
	ReasonNamespace       Reason = "namespace_not_allowed"
	ReasonTerminatePolicy Reason = "terminate_policy"
	// 서버 자신의 큐와 워크플로를 가리키는 요청. 가리키는 곳을 읽지 못한 요청은 뒤의 이유로 거부함
	ReasonInternalTaskQueue Reason = "internal_task_queue"
	ReasonInternalWorkflow  Reason = "internal_workflow"
)

// 판정 순서. 뒤에 있을수록 더 많은 검사를 통과한 거부
var reasons = []Reason{
	ReasonUnknownSubject, ReasonUnknownAPI, ReasonAPINotAllowed, ReasonNamespace, ReasonTerminatePolicy,
	ReasonInternalTaskQueue, ReasonInternalWorkflow,
}

// 인증서의 CN마다 가진 권한. 설정으로 바꾸는 길을 두지 않음
var subjects = map[string][]Grant{
	"bot-dispatcher": {{Role: RoleDispatcher, Namespaces: []string{"bot-runtime"}}},
	"bot-worker":     {{Role: RoleWorker, Namespaces: []string{"bot-runtime"}}},
	"temporal-web":   {{Role: RoleOperator}},
	// admin-tools와 네임스페이스 작업이 frontend의 인증서를 함께 씀
	"temporal-frontend": {{Role: RoleAdmin}},
	// 서버 자신의 시스템 워커
	"temporal-worker": {{Role: RoleSystem}},
}

const (
	workflowPrefix = "/temporal.api.workflowservice.v1.WorkflowService/"
	operatorPrefix = "/temporal.api.operatorservice.v1.OperatorService/"

	terminateAPI = workflowservice.WorkflowService_TerminateWorkflowExecution_FullMethodName
)

type apiSet map[string]struct{}

func (s apiSet) has(api string) bool {
	_, ok := s[api]
	return ok
}

// 아는 주체 모두에게 허용. 네임스페이스가 없는 요청
var commonAPIs = union(
	apiSet{grpc_health_v1.Health_Check_FullMethodName: {}},
	workflowAPIs("GetSystemInfo"),
)

var dispatcherAPIs = workflowAPIs(
	"StartWorkflowExecution", "RequestCancelWorkflowExecution", "ListWorkflowExecutions", "GetWorkflowExecutionHistory",
	"CreateSchedule", "DescribeSchedule", "UpdateSchedule", "ListSchedules", "DeleteSchedule",
	// 큐 dispatcher의 활동 워커
	"DescribeNamespace", "PollActivityTaskQueue", "RecordActivityTaskHeartbeat", "RespondActivityTaskCompleted",
	"RespondActivityTaskFailed", "RespondActivityTaskCanceled", "RecordWorkerHeartbeat", "ShutdownWorker",
)

var workerAPIs = workflowAPIs(
	"PollWorkflowTaskQueue", "RespondWorkflowTaskCompleted", "RespondWorkflowTaskFailed", "RespondQueryTaskCompleted",
	"ResetStickyTaskQueue", "GetWorkflowExecutionHistory",
	"PollActivityTaskQueue", "RecordActivityTaskHeartbeat", "RespondActivityTaskCompleted", "RespondActivityTaskFailed",
	"RespondActivityTaskCanceled",
	"DescribeNamespace", "RecordWorkerHeartbeat", "ShutdownWorker",
)

var operatorAPIs = union(
	workflowAPIs(
		"TerminateWorkflowExecution", "RequestCancelWorkflowExecution",
		"DescribeWorkflowExecution", "GetWorkflowExecutionHistory", "GetWorkflowExecutionHistoryReverse",
		"ListWorkflowExecutions", "ListOpenWorkflowExecutions", "ListClosedWorkflowExecutions",
		"ListArchivedWorkflowExecutions", "ScanWorkflowExecutions", "CountWorkflowExecutions", "QueryWorkflow",
		"PollWorkflowExecutionUpdate", "PollWorkflowExecutionTimeSkipping",
		"CountActivityExecutions", "DescribeActivityExecution", "ListActivityExecutions", "PollActivityExecution",
		"CountNexusOperationExecutions", "DescribeNexusOperationExecution", "ListNexusOperationExecutions",
		"PollNexusOperationExecution",
		"DescribeSchedule", "ListSchedules", "CountSchedules", "ListScheduleMatchingTimes", "DescribeBatchOperation",
		"ListBatchOperations",
		"DescribeTaskQueue", "ListTaskQueuePartitions", "ListWorkers", "CountWorkers", "DescribeWorker", "FetchWorkerConfig",
		"GetWorkerBuildIdCompatibility", "GetWorkerVersioningRules", "GetWorkerTaskReachability", "DescribeDeployment",
		"ListDeployments", "GetDeploymentReachability", "GetCurrentDeployment", "DescribeWorkerDeployment",
		"DescribeWorkerDeploymentVersion", "ListWorkerDeployments",
		"DescribeNamespace", "ListNamespaces", "GetClusterInfo", "GetSearchAttributes", "DescribeWorkflowRule",
		"ListWorkflowRules",
	),
	operatorServiceAPIs("ListSearchAttributes", "ListClusters", "ListNexusEndpoints", "GetNexusEndpoint"),
)

var adminAPIs = union(
	operatorAPIs,
	workflowAPIs(
		"RegisterNamespace", "UpdateNamespace",
		"SignalWorkflowExecution", "ResetWorkflowExecution", "DeleteWorkflowExecution", "StartBatchOperation",
		"StopBatchOperation", "PauseWorkflowExecution", "UnpauseWorkflowExecution", "UpdateWorkflowExecutionOptions",
		"PauseActivity", "UnpauseActivity", "ResetActivity", "UpdateActivityOptions",
		"PatchSchedule", "UpdateSchedule", "DeleteSchedule",
		"SetWorkerDeploymentCurrentVersion", "SetWorkerDeploymentRampingVersion", "DeleteWorkerDeployment",
		"DeleteWorkerDeploymentVersion",
		"UpdateTaskQueueConfig",
	),
	operatorServiceAPIs("DeleteNamespace", "AddSearchAttributes", "RemoveSearchAttributes"),
)

// frontend에 등록되는 서비스의 메서드. Health/Watch와 gRPC 리플렉션은 쓰지 않아 뺌
var knownAPIs = union(
	apiSet{grpc_health_v1.Health_Check_FullMethodName: {}},
	methodsOf(workflowservice.WorkflowService_ServiceDesc),
	methodsOf(operatorservice.OperatorService_ServiceDesc),
	methodsOf(adminservice.AdminService_ServiceDesc),
)

// 공통 API를 뺀 역할별 허용 목록
var roleAPIs = map[Role]apiSet{
	RoleDispatcher: dispatcherAPIs,
	RoleWorker:     workerAPIs,
	RoleOperator:   operatorAPIs,
	RoleAdmin:      adminAPIs,
	RoleSystem:     knownAPIs,
}

func workflowAPIs(names ...string) apiSet        { return named(workflowPrefix, names) }
func operatorServiceAPIs(names ...string) apiSet { return named(operatorPrefix, names) }

func named(prefix string, names []string) apiSet {
	set := make(apiSet, len(names))
	for _, name := range names {
		set[prefix+name] = struct{}{}
	}
	return set
}

func methodsOf(desc grpc.ServiceDesc) apiSet {
	set := apiSet{}
	for _, m := range desc.Methods {
		set["/"+desc.ServiceName+"/"+m.MethodName] = struct{}{}
	}
	for _, s := range desc.Streams {
		set["/"+desc.ServiceName+"/"+s.StreamName] = struct{}{}
	}
	return set
}

func union(sets ...apiSet) apiSet {
	all := apiSet{}
	for _, set := range sets {
		for api := range set {
			all[api] = struct{}{}
		}
	}
	return all
}

// Subjects는 권한을 가진 주체의 수
func Subjects() int { return len(subjects) }

// Decide는 허용이면 빈 Reason을 돌려준다. 부수 효과 없음.
// Grant 하나라도 허용하면 허용. 모두 거부면 판정 순서에서 가장 뒤까지 간 Grant의 역할과 이유를 돌려준다.
func Decide(grants []Grant, target *authorization.CallTarget) (Role, Reason) {
	if len(grants) == 0 {
		return roleUnknown, ReasonUnknownSubject
	}
	role, reason := grants[0].Role, Reason("")
	for _, grant := range grants {
		got := decideOne(grant, target)
		if got == "" {
			return grant.Role, ""
		}
		if slices.Index(reasons, got) > slices.Index(reasons, reason) {
			role, reason = grant.Role, got
		}
	}
	return role, reason
}

func decideOne(grant Grant, target *authorization.CallTarget) Reason {
	if target == nil || !knownAPIs.has(target.APIName) {
		return ReasonUnknownAPI
	}
	apis, ok := roleAPIs[grant.Role]
	if !ok {
		return ReasonAPINotAllowed
	}
	if commonAPIs.has(target.APIName) {
		return ""
	}
	if !apis.has(target.APIName) {
		return ReasonAPINotAllowed
	}
	if len(grant.Namespaces) > 0 && !slices.Contains(grant.Namespaces, target.Namespace) {
		return ReasonNamespace
	}
	if grant.Role == RoleSystem {
		return ""
	}
	terminates := apis.has(terminateAPI)
	if !terminates && mayTerminate(target) {
		return ReasonTerminatePolicy
	}
	return reachesInternal(target, terminates)
}
