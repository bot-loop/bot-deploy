package authz

import (
	"strings"

	"go.temporal.io/api/common/v1"
	"go.temporal.io/api/taskqueue/v1"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/server/common/authorization"
	"go.temporal.io/server/common/nexus"
	"go.temporal.io/server/common/primitives"
	"go.temporal.io/server/common/tasktoken"
	"google.golang.org/protobuf/proto"
)

// 스케줄과 워커 배치 버전을 돌리는 서버 자신의 워크플로 ID가 이 말로 시작함
const internalWorkflowPrefix = "temporal-sys-"

// refs는 요청이 가리키는 큐와 워크플로 ID.
type refs struct {
	queues, workflows []string
	// 본문을 읽을 수 없어 무엇을 가리키는지 모름
	opaque bool
}

func (r *refs) queue(q *taskqueue.TaskQueue) {
	r.queues = append(r.queues, q.GetName(), q.GetNormalName())
}

// token은 서명이 없어 부르는 쪽이 만들 수 있으므로 받은 작업의 것인지 믿지 않고 안의 ID를 봄
func (r *refs) token(raw []byte) {
	token, err := tasktoken.NewSerializer().Deserialize(raw)
	r.opaque = r.opaque || err != nil
	r.workflows = append(r.workflows, token.GetWorkflowId())
}

func (r *refs) callbacks(callbacks []*common.Callback) {
	for _, callback := range callbacks {
		r.queues = append(r.queues, callback.GetNexusHandler().GetTaskQueueName())
	}
}

// inspectors에 없는 API는 큐나 대상 실행을 받지 않음.
// 디스패처와 워커의 API에서 빠진 필드가 있으면 TestInternalRefsAreInspected가 실패함
var inspectors = map[string]func(any) refs{
	workflowservice.WorkflowService_PollWorkflowTaskQueue_FullMethodName: inspect(func(req *workflowservice.PollWorkflowTaskQueueRequest, r *refs) {
		r.queue(req.GetTaskQueue())
		r.queues = append(r.queues, req.GetWorkerControlTaskQueue())
	}),
	workflowservice.WorkflowService_PollActivityTaskQueue_FullMethodName: inspect(func(req *workflowservice.PollActivityTaskQueueRequest, r *refs) {
		r.queue(req.GetTaskQueue())
		r.queues = append(r.queues, req.GetWorkerControlTaskQueue())
	}),
	workflowservice.WorkflowService_RespondWorkflowTaskCompleted_FullMethodName: inspect(inspectCommands),
	workflowservice.WorkflowService_RespondWorkflowTaskFailed_FullMethodName: inspect(func(req *workflowservice.RespondWorkflowTaskFailedRequest, r *refs) {
		r.token(req.GetTaskToken())
	}),
	workflowservice.WorkflowService_RespondQueryTaskCompleted_FullMethodName: inspect(func(req *workflowservice.RespondQueryTaskCompletedRequest, r *refs) {
		token, err := tasktoken.NewSerializer().DeserializeQueryTaskToken(req.GetTaskToken())
		r.opaque = err != nil
		r.queues = append(r.queues, token.GetTaskQueue())
	}),
	workflowservice.WorkflowService_RecordActivityTaskHeartbeat_FullMethodName: inspect(func(req *workflowservice.RecordActivityTaskHeartbeatRequest, r *refs) {
		r.token(req.GetTaskToken())
	}),
	workflowservice.WorkflowService_RespondActivityTaskCompleted_FullMethodName: inspect(func(req *workflowservice.RespondActivityTaskCompletedRequest, r *refs) {
		r.token(req.GetTaskToken())
	}),
	workflowservice.WorkflowService_RespondActivityTaskFailed_FullMethodName: inspect(func(req *workflowservice.RespondActivityTaskFailedRequest, r *refs) {
		r.token(req.GetTaskToken())
	}),
	workflowservice.WorkflowService_RespondActivityTaskCanceled_FullMethodName: inspect(func(req *workflowservice.RespondActivityTaskCanceledRequest, r *refs) {
		r.token(req.GetTaskToken())
	}),
	workflowservice.WorkflowService_RecordWorkerHeartbeat_FullMethodName: inspect(func(req *workflowservice.RecordWorkerHeartbeatRequest, r *refs) {
		for _, heartbeat := range req.GetWorkerHeartbeat() {
			r.queues = append(r.queues, heartbeat.GetTaskQueue())
		}
	}),
	workflowservice.WorkflowService_ShutdownWorker_FullMethodName: inspect(func(req *workflowservice.ShutdownWorkerRequest, r *refs) {
		r.queues = append(r.queues, req.GetTaskQueue(), req.GetStickyTaskQueue(), req.GetWorkerHeartbeat().GetTaskQueue())
	}),
	workflowservice.WorkflowService_ResetStickyTaskQueue_FullMethodName: inspect(func(req *workflowservice.ResetStickyTaskQueueRequest, r *refs) {
		r.workflows = append(r.workflows, req.GetExecution().GetWorkflowId())
	}),
	// 기록에 시스템 워커의 sticky 큐 이름이 있음. 서버는 그 이름만 맞으면 normal_name이 달라도 작업을 줌
	workflowservice.WorkflowService_GetWorkflowExecutionHistory_FullMethodName: inspect(func(req *workflowservice.GetWorkflowExecutionHistoryRequest, r *refs) {
		r.workflows = append(r.workflows, req.GetExecution().GetWorkflowId())
	}),
	workflowservice.WorkflowService_StartWorkflowExecution_FullMethodName: inspect(func(req *workflowservice.StartWorkflowExecutionRequest, r *refs) {
		r.queue(req.GetTaskQueue())
		r.workflows = append(r.workflows, req.GetWorkflowId())
		r.callbacks(req.GetCompletionCallbacks())
	}),
	workflowservice.WorkflowService_RequestCancelWorkflowExecution_FullMethodName: inspect(func(req *workflowservice.RequestCancelWorkflowExecutionRequest, r *refs) {
		r.workflows = append(r.workflows, req.GetWorkflowExecution().GetWorkflowId())
	}),
	workflowservice.WorkflowService_CreateSchedule_FullMethodName: inspect(func(req *workflowservice.CreateScheduleRequest, r *refs) {
		start := req.GetSchedule().GetAction().GetStartWorkflow()
		r.queue(start.GetTaskQueue())
		r.workflows = append(r.workflows, start.GetWorkflowId())
	}),
	workflowservice.WorkflowService_UpdateSchedule_FullMethodName: inspect(func(req *workflowservice.UpdateScheduleRequest, r *refs) {
		start := req.GetSchedule().GetAction().GetStartWorkflow()
		r.queue(start.GetTaskQueue())
		r.workflows = append(r.workflows, start.GetWorkflowId())
	}),
}

func inspectCommands(req *workflowservice.RespondWorkflowTaskCompletedRequest, r *refs) {
	r.token(req.GetTaskToken())
	r.queue(req.GetStickyAttributes().GetWorkerTaskQueue())
	r.queues = append(r.queues, req.GetWorkerControlTaskQueue())
	// mayTerminate처럼 명령의 종류 대신 속성을 봄
	for _, command := range req.GetCommands() {
		child := command.GetStartChildWorkflowExecutionCommandAttributes()
		r.queue(child.GetTaskQueue())
		r.queue(command.GetScheduleActivityTaskCommandAttributes().GetTaskQueue())
		r.queue(command.GetContinueAsNewWorkflowExecutionCommandAttributes().GetTaskQueue())
		r.workflows = append(r.workflows, child.GetWorkflowId(),
			command.GetSignalExternalWorkflowExecutionCommandAttributes().GetExecution().GetWorkflowId(),
			command.GetRequestCancelExternalWorkflowExecutionCommandAttributes().GetWorkflowId())
		// 서버가 대신 신호와 시작을 보내는 자리. 대상이 직렬화된 입력 안에 있음
		if command.GetScheduleNexusOperationCommandAttributes().GetEndpoint() == nexus.SystemEndpoint {
			r.opaque = true
		}
	}
}

func inspect[T interface {
	comparable
	proto.Message
}](collect func(T, *refs)) func(any) refs {
	return func(request any) refs {
		var none T
		var r refs
		if req, ok := request.(T); !ok || req == none {
			r.opaque = true
		} else {
			collect(req, &r)
		}
		return r
	}
}

// reachesInternal은 요청이 서버 자신의 큐나 워크플로를 가리키면 그 이유를 돌려준다.
// 스케줄 워크플로에 보내는 신호는 스케줄 변경과 같아 돌던 실행을 종료할 수 있음.
// mayTarget은 종료 권한이 있는 역할. 서버의 워크플로를 조회하고 취소할 수 있지만 큐는 쓰지 못함
func reachesInternal(target *authorization.CallTarget, mayTarget bool) Reason {
	look, ok := inspectors[target.APIName]
	if !ok {
		return ""
	}
	r := look(target.Request)
	for _, name := range r.queues {
		if primitives.IsInternalTaskQueue(name) {
			return ReasonInternalTaskQueue
		}
	}
	if r.opaque {
		return ReasonInternalWorkflow
	}
	if mayTarget {
		return ""
	}
	for _, id := range r.workflows {
		if strings.HasPrefix(id, internalWorkflowPrefix) {
			return ReasonInternalWorkflow
		}
	}
	return ""
}
