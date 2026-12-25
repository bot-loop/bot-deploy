package authz

import (
	"maps"
	"slices"
	"strings"
	"testing"

	"go.temporal.io/api/command/v1"
	"go.temporal.io/api/common/v1"
	"go.temporal.io/api/schedule/v1"
	"go.temporal.io/api/taskqueue/v1"
	"go.temporal.io/api/workflow/v1"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/server/api/token/v1"
	"go.temporal.io/server/common/authorization"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protoreflect"
	"google.golang.org/protobuf/reflect/protoregistry"
)

const (
	internalQueue    = "temporal-sys-per-ns-tq"
	internalWorkflow = "temporal-sys-scheduler:daily"
)

// 이름만 적고 요청이 닿지는 않는 자리
var mentions = []protoreflect.FullName{"temporal.api.common.v1.Link", "temporal.api.failure.v1.Failure"}

// fieldPaths는 메시지 안의 문자열 필드까지 가는 길을 모두 돌려준다.
func fieldPaths(m protoreflect.MessageDescriptor, path []protoreflect.FieldDescriptor) (paths [][]protoreflect.FieldDescriptor) {
	for i := range m.Fields().Len() {
		field := m.Fields().Get(i)
		at := append(slices.Clone(path), field)
		next := field.Message()
		switch {
		case field.Kind() == protoreflect.StringKind:
			paths = append(paths, at)
		case next == nil || field.IsMap() || slices.Contains(mentions, next.FullName()):
		// 자기 자신을 품는 메시지
		case slices.ContainsFunc(path, func(f protoreflect.FieldDescriptor) bool { return f.Message() == next }):
		default:
			paths = append(paths, fieldPaths(next, at)...)
		}
	}
	return paths
}

func setField(m protoreflect.Message, path []protoreflect.FieldDescriptor, value string) {
	for _, field := range path[:len(path)-1] {
		if field.IsList() {
			m = m.Mutable(field).List().AppendMutable().Message()
		} else {
			m = m.Mutable(field).Message()
		}
	}
	last := path[len(path)-1]
	if last.IsList() {
		m.Mutable(last).List().Append(protoreflect.ValueOfString(value))
	} else {
		m.Set(last, protoreflect.ValueOfString(value))
	}
}

// 서버를 올려 요청에 새 필드가 생겨도 검사에서 빠지지 않게 디스크립터의 필드를 모두 넣어 봄
func TestInternalRefsAreInspected(t *testing.T) {
	methods := workflowservice.File_temporal_api_workflowservice_v1_service_proto.Services().ByName("WorkflowService").Methods()
	queues, workflows := 0, 0
	for cn, apis := range map[string]apiSet{"bot-dispatcher": dispatcherAPIs, "bot-worker": workerAPIs} {
		for _, api := range slices.Sorted(maps.Keys(apis)) {
			input := methods.ByName(protoreflect.Name(strings.TrimPrefix(api, workflowPrefix))).Input()
			kind, err := protoregistry.GlobalTypes.FindMessageByName(input.FullName())
			if err != nil {
				t.Fatal(err)
			}
			role := grantsOf(cn)[0].Role
			decide := func(request proto.Message, want Reason) {
				t.Helper()
				wantDecision(t, grantsOf(cn), &authorization.CallTarget{APIName: api, Namespace: "bot-runtime", Request: request}, role, want)
			}
			decide(kind.New().Interface(), "")
			for _, path := range fieldPaths(input, nil) {
				last := path[len(path)-1]
				value, want := "", Reason("")
				switch {
				case strings.Contains(string(last.Name()), "task_queue"), last.Parent().FullName() == "temporal.api.taskqueue.v1.TaskQueue":
					value, want = internalQueue, ReasonInternalTaskQueue
					queues++
				case last.Name() == "workflow_id":
					value, want = internalWorkflow, ReasonInternalWorkflow
					workflows++
				default:
					continue
				}
				names := make([]string, len(path))
				for i, field := range path {
					names[i] = string(field.Name())
				}
				t.Run(cn+"/"+strings.TrimPrefix(api, workflowPrefix)+"/"+strings.Join(names, "."), func(t *testing.T) {
					request := kind.New()
					setField(request, path, value)
					wantDecision(t, grantsOf(cn), &authorization.CallTarget{
						APIName: api, Namespace: "bot-runtime", Request: request.Interface(),
					}, role, want)
					// SDK가 워커마다 만드는 제어 큐와 봇의 이름은 허용
					for _, name := range []string{"temporal-sys/worker-commands/bot-runtime/key", "core", "temporal-sy"} {
						request := kind.New()
						setField(request, path, name)
						wantDecision(t, grantsOf(cn), &authorization.CallTarget{
							APIName: api, Namespace: "bot-runtime", Request: request.Interface(),
						}, role, "")
					}
				})
			}
		}
	}
	if queues == 0 || workflows == 0 {
		t.Errorf("찾은 필드가 없음: 큐 %d, 워크플로 %d", queues, workflows)
	}
}

func marshal(t *testing.T, m interface{ Marshal() ([]byte, error) }) []byte {
	t.Helper()
	raw, err := m.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func nexusCommand(endpoint string) *workflowservice.RespondWorkflowTaskCompletedRequest {
	return &workflowservice.RespondWorkflowTaskCompletedRequest{Commands: []*command.Command{{}, {
		Attributes: &command.Command_ScheduleNexusOperationCommandAttributes{
			ScheduleNexusOperationCommandAttributes: &command.ScheduleNexusOperationCommandAttributes{Endpoint: endpoint},
		},
	}}}
}

func TestInternalAccessDenied(t *testing.T) {
	forged := marshal(t, &token.Task{WorkflowId: internalWorkflow})
	own := marshal(t, &token.Task{WorkflowId: "bot"})
	broken := []byte("\xff")
	poll := func(name, normal string) *workflowservice.PollWorkflowTaskQueueRequest {
		return &workflowservice.PollWorkflowTaskQueueRequest{TaskQueue: &taskqueue.TaskQueue{Name: name, NormalName: normal}}
	}
	action := func(id, queue string) *schedule.Schedule {
		return &schedule.Schedule{Action: &schedule.ScheduleAction{Action: &schedule.ScheduleAction_StartWorkflow{
			StartWorkflow: &workflow.NewWorkflowExecutionInfo{WorkflowId: id, TaskQueue: &taskqueue.TaskQueue{Name: queue}},
		}}}
	}
	cancel := &workflowservice.RequestCancelWorkflowExecutionRequest{WorkflowExecution: &common.WorkflowExecution{WorkflowId: internalWorkflow}}
	history := &workflowservice.GetWorkflowExecutionHistoryRequest{Execution: &common.WorkflowExecution{WorkflowId: internalWorkflow}}
	for _, tc := range []struct {
		name, api, cn string
		request       any
		want          Reason
	}{
		{"워커 배치 버전의 내부 큐", "PollWorkflowTaskQueue", "bot-worker", poll("temporal-sys-worker-controller-per-ns-tq", ""), ReasonInternalTaskQueue},
		{"봇의 sticky 큐", "PollWorkflowTaskQueue", "bot-worker", poll("host:1", "core"), ""},

		{"봇의 작업 완료", "RespondWorkflowTaskCompleted", "bot-worker", &workflowservice.RespondWorkflowTaskCompletedRequest{TaskToken: own}, ""},
		{"지어낸 토큰: 작업 완료", "RespondWorkflowTaskCompleted", "bot-worker", &workflowservice.RespondWorkflowTaskCompletedRequest{TaskToken: forged}, ReasonInternalWorkflow},
		{"지어낸 토큰: 작업 실패", "RespondWorkflowTaskFailed", "bot-worker", &workflowservice.RespondWorkflowTaskFailedRequest{TaskToken: forged}, ReasonInternalWorkflow},
		{"지어낸 토큰: 활동 하트비트", "RecordActivityTaskHeartbeat", "bot-dispatcher", &workflowservice.RecordActivityTaskHeartbeatRequest{TaskToken: forged}, ReasonInternalWorkflow},
		{"지어낸 토큰: 활동 완료", "RespondActivityTaskCompleted", "bot-dispatcher", &workflowservice.RespondActivityTaskCompletedRequest{TaskToken: forged}, ReasonInternalWorkflow},
		{"지어낸 토큰: 활동 실패", "RespondActivityTaskFailed", "bot-worker", &workflowservice.RespondActivityTaskFailedRequest{TaskToken: forged}, ReasonInternalWorkflow},
		{"지어낸 토큰: 활동 취소", "RespondActivityTaskCanceled", "bot-worker", &workflowservice.RespondActivityTaskCanceledRequest{TaskToken: forged}, ReasonInternalWorkflow},
		{"지어낸 토큰: 조회 응답", "RespondQueryTaskCompleted", "bot-worker", &workflowservice.RespondQueryTaskCompletedRequest{
			TaskToken: marshal(t, &token.QueryTask{TaskQueue: internalQueue}),
		}, ReasonInternalTaskQueue},
		{"읽지 못한 토큰: 활동 완료", "RespondActivityTaskCompleted", "bot-worker", &workflowservice.RespondActivityTaskCompletedRequest{TaskToken: broken}, ReasonInternalWorkflow},
		{"읽지 못한 토큰: 조회 응답", "RespondQueryTaskCompleted", "bot-worker", &workflowservice.RespondQueryTaskCompletedRequest{TaskToken: broken}, ReasonInternalWorkflow},

		{"서버가 대신 보내는 신호", "RespondWorkflowTaskCompleted", "bot-worker", nexusCommand("__temporal_system"), ReasonInternalWorkflow},
		{"다른 Nexus 엔드포인트", "RespondWorkflowTaskCompleted", "bot-worker", nexusCommand("other"), ""},

		{"운영자의 취소", "RequestCancelWorkflowExecution", "temporal-web", cancel, ""},
		{"운영자의 기록 조회", "GetWorkflowExecutionHistory", "temporal-web", history, ""},
		{"관리자의 스케줄 변경", "UpdateSchedule", "temporal-frontend", &workflowservice.UpdateScheduleRequest{Schedule: action("bot", "core")}, ""},
		{"관리자의 스케줄 변경: 내부 큐", "UpdateSchedule", "temporal-frontend", &workflowservice.UpdateScheduleRequest{Schedule: action("bot", internalQueue)}, ReasonInternalTaskQueue},
		{"서버 자신의 폴링", "PollWorkflowTaskQueue", "temporal-worker", poll(internalQueue, ""), ""},
		{"서버 자신의 작업 완료", "RespondWorkflowTaskCompleted", "temporal-worker", &workflowservice.RespondWorkflowTaskCompletedRequest{TaskToken: forged}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			grants := grantsOf(tc.cn)
			wantDecision(t, grants, &authorization.CallTarget{
				APIName: workflowPrefix + tc.api, Namespace: "bot-runtime", Request: tc.request,
			}, grants[0].Role, tc.want)
		})
	}
	for api := range inspectors {
		var empty *workflowservice.PollWorkflowTaskQueueRequest
		for _, request := range []any{nil, empty, &workflowservice.ListSchedulesRequest{}} {
			if got := reachesInternal(&authorization.CallTarget{APIName: api, Request: request}, false); got != ReasonInternalWorkflow {
				t.Errorf("%s: 읽지 못한 요청 %T의 이유 %q", api, request, got)
			}
		}
	}
}
