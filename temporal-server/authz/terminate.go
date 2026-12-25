package authz

import (
	"go.temporal.io/api/enums/v1"
	"go.temporal.io/api/schedule/v1"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/server/common/authorization"
)

// mayTerminate는 종료 API를 거치지 않고 돌던 실행을 종료하는 옵션이 요청에 있는지 본다.
// 봐야 하는 메서드인데 요청이 없거나 타입이 다르면 검사하지 못한 것이므로 있는 것으로 본다.
func mayTerminate(target *authorization.CallTarget) bool {
	switch target.APIName {
	case workflowservice.WorkflowService_StartWorkflowExecution_FullMethodName:
		req, ok := target.Request.(*workflowservice.StartWorkflowExecutionRequest)
		return !ok || req == nil ||
			replacesRunning(req.GetWorkflowIdReusePolicy()) ||
			req.GetWorkflowIdConflictPolicy() == enums.WORKFLOW_ID_CONFLICT_POLICY_TERMINATE_EXISTING
	case workflowservice.WorkflowService_CreateSchedule_FullMethodName:
		req, ok := target.Request.(*workflowservice.CreateScheduleRequest)
		return !ok || req == nil || scheduleTerminates(req.GetSchedule()) || patchTerminates(req.GetInitialPatch())
	case workflowservice.WorkflowService_UpdateSchedule_FullMethodName:
		req, ok := target.Request.(*workflowservice.UpdateScheduleRequest)
		return !ok || req == nil || scheduleTerminates(req.GetSchedule())
	case workflowservice.WorkflowService_RespondWorkflowTaskCompleted_FullMethodName:
		req, ok := target.Request.(*workflowservice.RespondWorkflowTaskCompletedRequest)
		if !ok || req == nil {
			return true
		}
		// 명령의 종류 대신 속성을 봄. 종류를 잘못 적은 요청도 거부함
		for _, command := range req.GetCommands() {
			if replacesRunning(command.GetStartChildWorkflowExecutionCommandAttributes().GetWorkflowIdReusePolicy()) {
				return true
			}
		}
	}
	return false
}

func replacesRunning(policy enums.WorkflowIdReusePolicy) bool {
	return policy == enums.WORKFLOW_ID_REUSE_POLICY_TERMINATE_IF_RUNNING
}

func terminatesOther(policy enums.ScheduleOverlapPolicy) bool {
	return policy == enums.SCHEDULE_OVERLAP_POLICY_TERMINATE_OTHER
}

func scheduleTerminates(s *schedule.Schedule) bool {
	return terminatesOther(s.GetPolicies().GetOverlapPolicy()) ||
		replacesRunning(s.GetAction().GetStartWorkflow().GetWorkflowIdReusePolicy())
}

func patchTerminates(patch *schedule.SchedulePatch) bool {
	if terminatesOther(patch.GetTriggerImmediately().GetOverlapPolicy()) {
		return true
	}
	for _, backfill := range patch.GetBackfillRequest() {
		if terminatesOther(backfill.GetOverlapPolicy()) {
			return true
		}
	}
	return false
}
