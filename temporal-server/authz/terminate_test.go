package authz

import (
	"testing"

	"go.temporal.io/api/command/v1"
	"go.temporal.io/api/enums/v1"
	"go.temporal.io/api/schedule/v1"
	"go.temporal.io/api/workflow/v1"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/server/common/authorization"
)

func child(policy enums.WorkflowIdReusePolicy) *command.Command {
	return &command.Command{
		CommandType: enums.COMMAND_TYPE_START_CHILD_WORKFLOW_EXECUTION,
		Attributes: &command.Command_StartChildWorkflowExecutionCommandAttributes{
			StartChildWorkflowExecutionCommandAttributes: &command.StartChildWorkflowExecutionCommandAttributes{WorkflowIdReusePolicy: policy},
		},
	}
}

func startAction(policy enums.WorkflowIdReusePolicy) *schedule.ScheduleAction {
	return &schedule.ScheduleAction{Action: &schedule.ScheduleAction_StartWorkflow{
		StartWorkflow: &workflow.NewWorkflowExecutionInfo{WorkflowIdReusePolicy: policy},
	}}
}

func TestTerminatePolicyDenied(t *testing.T) {
	const (
		replace   = enums.WORKFLOW_ID_REUSE_POLICY_TERMINATE_IF_RUNNING
		duplicate = enums.WORKFLOW_ID_REUSE_POLICY_ALLOW_DUPLICATE
		terminate = enums.SCHEDULE_OVERLAP_POLICY_TERMINATE_OTHER
		skip      = enums.SCHEDULE_OVERLAP_POLICY_SKIP
	)
	overlap := func(p enums.ScheduleOverlapPolicy) *schedule.Schedule {
		return &schedule.Schedule{Policies: &schedule.SchedulePolicies{OverlapPolicy: p}, Action: startAction(duplicate)}
	}
	for _, tc := range []struct {
		name, api, cn string
		request       any
		want          Reason
	}{
		{"시작: 옵션 없음", "StartWorkflowExecution", "bot-dispatcher", &workflowservice.StartWorkflowExecutionRequest{
			WorkflowIdReusePolicy:    enums.WORKFLOW_ID_REUSE_POLICY_REJECT_DUPLICATE,
			WorkflowIdConflictPolicy: enums.WORKFLOW_ID_CONFLICT_POLICY_USE_EXISTING,
		}, ""},
		{"시작: 재사용 정책", "StartWorkflowExecution", "bot-dispatcher",
			&workflowservice.StartWorkflowExecutionRequest{WorkflowIdReusePolicy: replace}, ReasonTerminatePolicy},
		{"시작: 충돌 정책", "StartWorkflowExecution", "bot-dispatcher", &workflowservice.StartWorkflowExecutionRequest{
			WorkflowIdConflictPolicy: enums.WORKFLOW_ID_CONFLICT_POLICY_TERMINATE_EXISTING,
		}, ReasonTerminatePolicy},
		{"시작: 요청 없음", "StartWorkflowExecution", "bot-dispatcher", nil, ReasonTerminatePolicy},
		{"시작: 빈 포인터", "StartWorkflowExecution", "bot-dispatcher", (*workflowservice.StartWorkflowExecutionRequest)(nil), ReasonTerminatePolicy},
		{"시작: 다른 타입", "StartWorkflowExecution", "bot-dispatcher", &workflowservice.ListSchedulesRequest{}, ReasonTerminatePolicy},

		{"스케줄 생성: 옵션 없음", "CreateSchedule", "bot-dispatcher", &workflowservice.CreateScheduleRequest{
			Schedule: overlap(skip),
			InitialPatch: &schedule.SchedulePatch{
				TriggerImmediately: &schedule.TriggerImmediatelyRequest{OverlapPolicy: skip},
				BackfillRequest:    []*schedule.BackfillRequest{{OverlapPolicy: skip}},
			},
		}, ""},
		{"스케줄 생성: 겹침 정책", "CreateSchedule", "bot-dispatcher", &workflowservice.CreateScheduleRequest{Schedule: overlap(terminate)}, ReasonTerminatePolicy},
		{"스케줄 생성: 시작 액션", "CreateSchedule", "bot-dispatcher", &workflowservice.CreateScheduleRequest{
			Schedule: &schedule.Schedule{Action: startAction(replace)},
		}, ReasonTerminatePolicy},
		{"스케줄 생성: 바로 실행", "CreateSchedule", "bot-dispatcher", &workflowservice.CreateScheduleRequest{
			InitialPatch: &schedule.SchedulePatch{TriggerImmediately: &schedule.TriggerImmediatelyRequest{OverlapPolicy: terminate}},
		}, ReasonTerminatePolicy},
		{"스케줄 생성: 두 번째 백필", "CreateSchedule", "bot-dispatcher", &workflowservice.CreateScheduleRequest{
			InitialPatch: &schedule.SchedulePatch{BackfillRequest: []*schedule.BackfillRequest{{OverlapPolicy: skip}, {OverlapPolicy: terminate}}},
		}, ReasonTerminatePolicy},
		{"스케줄 생성: 요청 없음", "CreateSchedule", "bot-dispatcher", nil, ReasonTerminatePolicy},
		{"스케줄 생성: 빈 포인터", "CreateSchedule", "bot-dispatcher", (*workflowservice.CreateScheduleRequest)(nil), ReasonTerminatePolicy},

		{"스케줄 변경: 옵션 없음", "UpdateSchedule", "bot-dispatcher", &workflowservice.UpdateScheduleRequest{Schedule: overlap(skip)}, ""},
		{"스케줄 변경: 겹침 정책", "UpdateSchedule", "bot-dispatcher", &workflowservice.UpdateScheduleRequest{Schedule: overlap(terminate)}, ReasonTerminatePolicy},
		{"스케줄 변경: 시작 액션", "UpdateSchedule", "bot-dispatcher", &workflowservice.UpdateScheduleRequest{
			Schedule: &schedule.Schedule{Action: startAction(replace)},
		}, ReasonTerminatePolicy},
		{"스케줄 변경: 다른 타입", "UpdateSchedule", "bot-dispatcher", &workflowservice.CreateScheduleRequest{}, ReasonTerminatePolicy},
		{"스케줄 변경: 빈 포인터", "UpdateSchedule", "bot-dispatcher", (*workflowservice.UpdateScheduleRequest)(nil), ReasonTerminatePolicy},

		{"작업 완료: 옵션 없음", "RespondWorkflowTaskCompleted", "bot-worker", &workflowservice.RespondWorkflowTaskCompletedRequest{
			Commands: []*command.Command{{CommandType: enums.COMMAND_TYPE_COMPLETE_WORKFLOW_EXECUTION}, child(duplicate)},
		}, ""},
		{"작업 완료: 여러 명령 가운데 하나", "RespondWorkflowTaskCompleted", "bot-worker", &workflowservice.RespondWorkflowTaskCompletedRequest{
			Commands: []*command.Command{child(duplicate), child(replace), {CommandType: enums.COMMAND_TYPE_START_TIMER}},
		}, ReasonTerminatePolicy},
		{"작업 완료: 요청 없음", "RespondWorkflowTaskCompleted", "bot-worker", nil, ReasonTerminatePolicy},
		{"작업 완료: 빈 포인터", "RespondWorkflowTaskCompleted", "bot-worker", (*workflowservice.RespondWorkflowTaskCompletedRequest)(nil), ReasonTerminatePolicy},

		{"종료 권한이 있는 역할", "UpdateSchedule", "temporal-frontend", &workflowservice.UpdateScheduleRequest{Schedule: overlap(terminate)}, ""},
		{"서버 자신", "StartWorkflowExecution", "temporal-worker", &workflowservice.StartWorkflowExecutionRequest{WorkflowIdReusePolicy: replace}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			grants := grantsOf(tc.cn)
			wantDecision(t, grants, &authorization.CallTarget{
				APIName: workflowPrefix + tc.api, Namespace: "bot-runtime", Request: tc.request,
			}, grants[0].Role, tc.want)
		})
	}
}
