package authz

import (
	"context"
	"crypto/x509/pkix"
	"errors"
	"testing"
	"time"

	"go.temporal.io/api/command/v1"
	"go.temporal.io/api/common/v1"
	"go.temporal.io/api/enums/v1"
	"go.temporal.io/api/schedule/v1"
	"go.temporal.io/api/serviceerror"
	"go.temporal.io/api/taskqueue/v1"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/converter"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
	schedulespb "go.temporal.io/server/api/schedule/v1"
	"go.temporal.io/server/common/authorization"
	"go.temporal.io/server/common/config"
	"go.temporal.io/server/common/log"
	"go.temporal.io/server/common/metrics/metricstest"
	"go.temporal.io/server/temporal"
	"go.temporal.io/server/temporaltest"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/durationpb"
)

// headerCN은 인증서 대신 authorization 헤더의 값을 CN으로 넘긴다. 헤더가 없는 접속은 서버 자신의 시스템 워커.
// 실제 mTLS는 tests/temporal-authz.sh가 확인함
type headerCN struct{}

func (headerCN) AuthInfoRequired() bool { return false }
func (headerCN) GetClaims(info *authorization.AuthInfo) (*authorization.Claims, error) {
	cn := info.AuthToken
	if cn == "" {
		cn = "temporal-worker"
	}
	return NewClaimMapper().GetClaims(&authorization.AuthInfo{TLSSubject: &pkix.Name{CommonName: cn}})
}

type asCN string

func (cn asCN) GetHeaders(context.Context) (map[string]string, error) {
	return map[string]string{"authorization": string(cn)}, nil
}

type testServer struct {
	ctx                                    context.Context
	denied                                 func() []*metricstest.CapturedRecording
	admin, operator, dispatcher, bot, self client.Client
}

func startServer(t *testing.T) *testServer {
	t.Helper()
	handler := metricstest.NewCaptureHandler()
	capture := handler.StartCapture()
	authorizer := NewAuthorizer(log.NewNoopLogger(), handler)
	server := temporaltest.NewServer(temporaltest.WithT(t), temporaltest.WithBaseServerOptions(
		temporal.WithAuthorizer(authorizer),
		temporal.WithClaimMapper(func(*config.Config) authorization.ClaimMapper { return headerCN{} }),
	))
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
	t.Cleanup(cancel)
	as := func(cn string) client.Client {
		return server.NewClientWithOptions(client.Options{Namespace: "bot-runtime", HeadersProvider: asCN(cn)})
	}
	s := &testServer{
		ctx:   ctx,
		admin: as("temporal-frontend"), operator: as("temporal-web"), dispatcher: as("bot-dispatcher"),
		bot: as("bot-worker"), self: as("temporal-worker"),
	}
	s.denied = func() (denied []*metricstest.CapturedRecording) {
		for _, r := range capture.SnapshotMetric(deniedMetric) {
			if r.Value.(int64) != 0 {
				denied = append(denied, r)
			}
		}
		return denied
	}
	if _, err := s.admin.WorkflowService().RegisterNamespace(ctx, &workflowservice.RegisterNamespaceRequest{
		Namespace: "bot-runtime", WorkflowExecutionRetentionPeriod: durationpb.New(24 * time.Hour),
	}); err != nil {
		t.Fatal(err)
	}
	s.eventually(t, "네임스페이스 준비", func() error {
		_, err := s.operator.ListWorkflow(ctx, &workflowservice.ListWorkflowExecutionsRequest{Namespace: "bot-runtime"})
		return err
	})
	return s
}

func (s *testServer) eventually(t *testing.T, what string, try func() error) {
	t.Helper()
	for {
		err := try()
		if err == nil {
			return
		}
		select {
		case <-s.ctx.Done():
			t.Fatalf("%s: %v", what, err)
		case <-time.After(200 * time.Millisecond):
		}
	}
}

func (s *testServer) status(t *testing.T, id, run string) enums.WorkflowExecutionStatus {
	t.Helper()
	d, err := s.operator.DescribeWorkflowExecution(s.ctx, id, run)
	if err != nil {
		t.Fatal(err)
	}
	return d.GetWorkflowExecutionInfo().GetStatus()
}

func isDenied(err error) bool {
	var denied *serviceerror.PermissionDenied
	return errors.As(err, &denied) && denied.Message == authorization.RequestUnauthorized
}

func TestDispatcherAndWorkerRun(t *testing.T) {
	s := startServer(t)
	ctx, admin, operator, dispatcher, bot := s.ctx, s.admin, s.operator, s.dispatcher, s.bot
	eventually := func(what string, try func() error) { t.Helper(); s.eventually(t, what, try) }

	// 워커의 워크플로가 디스패처의 활동을 부름. 두 프로세스가 하는 일과 같음
	run := func(ctx workflow.Context) (string, error) {
		var got string
		ctx = workflow.WithActivityOptions(ctx, workflow.ActivityOptions{TaskQueue: "dispatcher", StartToCloseTimeout: 10 * time.Second})
		err := workflow.ExecuteActivity(ctx, "record").Get(ctx, &got)
		return got, err
	}
	wait := func(ctx workflow.Context) error { return workflow.Sleep(ctx, time.Hour) }
	version := worker.WorkerDeploymentVersion{DeploymentName: "core", BuildID: "v1"}
	versioned := worker.New(bot, "core", worker.Options{DeploymentOptions: worker.DeploymentOptions{
		UseVersioning: true, Version: version, DefaultVersioningBehavior: workflow.VersioningBehaviorPinned,
	}})
	versioned.RegisterWorkflowWithOptions(run, workflow.RegisterOptions{Name: "run"})
	versioned.RegisterWorkflowWithOptions(wait, workflow.RegisterOptions{Name: "wait"})
	activities := worker.New(dispatcher, "dispatcher", worker.Options{DisableWorkflowWorker: true})
	activities.RegisterActivityWithOptions(func(context.Context) (string, error) { return "ok", nil }, activity.RegisterOptions{Name: "record"})
	for _, w := range []worker.Worker{versioned, activities} {
		if err := w.Start(); err != nil {
			t.Fatal(err)
		}
		defer w.Stop()
	}
	eventually("버전 지정", func() error {
		_, err := admin.WorkerDeploymentClient().GetHandle("core").SetCurrentVersion(ctx,
			client.WorkerDeploymentSetCurrentVersionOptions{BuildID: "v1"})
		return err
	})

	options := func(id string) client.StartWorkflowOptions {
		return client.StartWorkflowOptions{ID: id, TaskQueue: "core"}
	}
	handle, err := dispatcher.ExecuteWorkflow(ctx, options("once"), "run")
	if err != nil {
		t.Fatal(err)
	}
	var got string
	if err := handle.Get(ctx, &got); err != nil || got != "ok" {
		t.Fatalf("결과 %q, %v", got, err)
	}

	scheduled, err := dispatcher.ScheduleClient().Create(ctx, client.ScheduleOptions{
		ID: "daily", TriggerImmediately: true,
		Spec:   client.ScheduleSpec{Intervals: []client.ScheduleIntervalSpec{{Every: 24 * time.Hour}}},
		Action: &client.ScheduleWorkflowAction{ID: "scheduled", Workflow: "run", TaskQueue: "core"},
	})
	if err != nil {
		t.Fatal(err)
	}
	eventually("스케줄이 시작한 실행의 완료", func() error {
		list, err := dispatcher.ListWorkflow(ctx, &workflowservice.ListWorkflowExecutionsRequest{
			Namespace: "bot-runtime", Query: `WorkflowId STARTS_WITH "scheduled" AND ExecutionStatus = "Completed"`,
		})
		if err == nil && len(list.GetExecutions()) == 0 {
			err = errors.New("없음")
		}
		return err
	})
	if err := scheduled.Update(ctx, client.ScheduleUpdateOptions{
		DoUpdate: func(in client.ScheduleUpdateInput) (*client.ScheduleUpdate, error) {
			return &client.ScheduleUpdate{Schedule: &in.Description.Schedule}, nil
		},
	}); err != nil {
		t.Fatal(err)
	}
	if err := scheduled.Delete(ctx); err != nil {
		t.Fatal(err)
	}

	if _, err := dispatcher.ExecuteWorkflow(ctx, options("long"), "wait"); err != nil {
		t.Fatal(err)
	}
	// 여기까지는 정상 흐름. 거부가 하나라도 있으면 운영에서 경보가 울림
	for _, r := range s.denied() {
		t.Errorf("정상 흐름에서 거부됨: %v", r.Tags)
	}

	if err := bot.TerminateWorkflow(ctx, "long", "", "test"); !isDenied(err) {
		t.Errorf("워커의 종료: %v", err)
	}
	if got := s.status(t, "long", ""); got != enums.WORKFLOW_EXECUTION_STATUS_RUNNING {
		t.Errorf("워커가 종료를 요청한 실행 %s", got)
	}
	if err := operator.TerminateWorkflow(ctx, "long", "", "test"); err != nil {
		t.Fatal(err)
	}
	if got := s.status(t, "long", ""); got != enums.WORKFLOW_EXECUTION_STATUS_TERMINATED {
		t.Errorf("운영자가 종료한 실행 %s", got)
	}
}

// 스케줄은 서버 자신의 워크플로로 돎. 그 워크플로와 큐에 봇이 닿으면 종료 권한 없이 실행을 종료할 수 있음
func TestScheduleCannotBeHijacked(t *testing.T) {
	s := startServer(t)
	ctx := s.ctx
	const scheduler = "temporal-sys-scheduler:daily"
	if _, err := s.dispatcher.ScheduleClient().Create(ctx, client.ScheduleOptions{
		ID: "daily", TriggerImmediately: true,
		Spec:   client.ScheduleSpec{Intervals: []client.ScheduleIntervalSpec{{Every: 24 * time.Hour}}},
		Action: &client.ScheduleWorkflowAction{ID: "scheduled", Workflow: "wait", TaskQueue: "idle"},
	}); err != nil {
		t.Fatal(err)
	}
	var running *common.WorkflowExecution
	s.eventually(t, "스케줄이 시작한 실행", func() error {
		list, err := s.dispatcher.ListWorkflow(ctx, &workflowservice.ListWorkflowExecutionsRequest{
			Namespace: "bot-runtime", Query: `WorkflowId STARTS_WITH "scheduled" AND ExecutionStatus = "Running"`,
		})
		if err != nil {
			return err
		}
		if len(list.GetExecutions()) == 0 {
			return errors.New("없음")
		}
		running = list.GetExecutions()[0].GetExecution()
		return nil
	})
	if got := s.status(t, scheduler, ""); got != enums.WORKFLOW_EXECUTION_STATUS_RUNNING {
		t.Fatalf("스케줄 워크플로 %s", got)
	}

	// SDK는 거부된 응답을 재시도로 가리므로 API를 직접 부름
	for id, queue := range map[string]string{"sender": "sender", "peer": "peer"} {
		if _, err := s.dispatcher.ExecuteWorkflow(ctx, client.StartWorkflowOptions{ID: id, TaskQueue: queue}, "raw"); err != nil {
			t.Fatal(err)
		}
	}
	task, err := s.bot.WorkflowService().PollWorkflowTaskQueue(ctx, &workflowservice.PollWorkflowTaskQueueRequest{
		Namespace: "bot-runtime", TaskQueue: &taskqueue.TaskQueue{Name: "sender"},
	})
	if err != nil {
		t.Fatal(err)
	}
	signal := func(id, name string, input proto.Message) error {
		payloads, err := converter.GetDefaultDataConverter().ToPayloads(input)
		if err != nil {
			t.Fatal(err)
		}
		_, err = s.bot.WorkflowService().RespondWorkflowTaskCompleted(ctx, &workflowservice.RespondWorkflowTaskCompletedRequest{
			Namespace: "bot-runtime", TaskToken: task.GetTaskToken(),
			Commands: []*command.Command{{
				CommandType: enums.COMMAND_TYPE_SIGNAL_EXTERNAL_WORKFLOW_EXECUTION,
				Attributes: &command.Command_SignalExternalWorkflowExecutionCommandAttributes{
					SignalExternalWorkflowExecutionCommandAttributes: &command.SignalExternalWorkflowExecutionCommandAttributes{
						Namespace: "bot-runtime", Execution: &common.WorkflowExecution{WorkflowId: id}, SignalName: name, Input: payloads,
					},
				},
			}},
		})
		return err
	}
	const terminate = enums.SCHEDULE_OVERLAP_POLICY_TERMINATE_OTHER
	described, err := s.operator.WorkflowService().DescribeSchedule(ctx, &workflowservice.DescribeScheduleRequest{
		Namespace: "bot-runtime", ScheduleId: "daily",
	})
	if err != nil {
		t.Fatal(err)
	}
	changed := described.GetSchedule()
	changed.Policies.OverlapPolicy = terminate
	changed.Spec = &schedule.ScheduleSpec{Interval: []*schedule.IntervalSpec{{Interval: durationpb.New(2 * time.Second)}}}
	for name, input := range map[string]proto.Message{
		"patch":  &schedule.SchedulePatch{TriggerImmediately: &schedule.TriggerImmediatelyRequest{OverlapPolicy: terminate}},
		"update": &schedulespb.FullUpdateRequest{Schedule: changed},
	} {
		if err := signal(scheduler, name, input); !isDenied(err) {
			t.Fatalf("스케줄에 보낸 %s 신호: %v", name, err)
		}
	}

	// 거부하지 않으면 작업이 올 때까지 기다리므로 짧게 끊음
	short := func(call func(context.Context) error) error {
		ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
		defer cancel()
		return call(ctx)
	}
	polls := func(c client.Client, queue *taskqueue.TaskQueue) map[string]error {
		return map[string]error{
			"워크플로": short(func(ctx context.Context) error {
				_, err := c.WorkflowService().PollWorkflowTaskQueue(ctx, &workflowservice.PollWorkflowTaskQueueRequest{Namespace: "bot-runtime", TaskQueue: queue})
				return err
			}),
			"활동": short(func(ctx context.Context) error {
				_, err := c.WorkflowService().PollActivityTaskQueue(ctx, &workflowservice.PollActivityTaskQueueRequest{Namespace: "bot-runtime", TaskQueue: queue})
				return err
			}),
		}
	}
	internal := &taskqueue.TaskQueue{Name: "temporal-sys-per-ns-tq"}
	sticky := &taskqueue.TaskQueue{Name: "sticky", Kind: enums.TASK_QUEUE_KIND_STICKY, NormalName: "temporal-sys-per-ns-tq"}
	for name, c := range map[string]client.Client{"bot-worker": s.bot, "bot-dispatcher": s.dispatcher} {
		for _, queue := range []*taskqueue.TaskQueue{internal, sticky} {
			for kind, err := range polls(c, queue) {
				if !isDenied(err) {
					t.Errorf("%s의 %s 폴링(%v): %v", name, kind, queue, err)
				}
			}
		}
		// 기록에 시스템 워커의 sticky 큐 이름이 있음
		if _, err := c.WorkflowService().GetWorkflowExecutionHistory(ctx, &workflowservice.GetWorkflowExecutionHistoryRequest{
			Namespace: "bot-runtime", Execution: &common.WorkflowExecution{WorkflowId: scheduler},
		}); !isDenied(err) {
			t.Errorf("%s의 스케줄 기록 조회: %v", name, err)
		}
	}
	if err := s.dispatcher.CancelWorkflow(ctx, scheduler, ""); !isDenied(err) {
		t.Errorf("디스패처의 스케줄 워크플로 취소: %v", err)
	}
	if _, err := s.dispatcher.ExecuteWorkflow(ctx, client.StartWorkflowOptions{ID: "temporal-sys-scheduler:other", TaskQueue: "idle"}, "wait"); !isDenied(err) {
		t.Errorf("디스패처가 스케줄 워크플로의 ID로 시작: %v", err)
	}
	for kind, err := range polls(s.self, internal) {
		if isDenied(err) {
			t.Errorf("서버 자신의 %s 폴링: %v", kind, err)
		}
	}

	// 다른 봇 워크플로로 보내는 신호는 닿음
	if err := signal("peer", "hello", &common.WorkflowExecution{}); err != nil {
		t.Fatal(err)
	}
	s.eventually(t, "peer가 받은 신호", func() error {
		history := s.bot.GetWorkflowHistory(ctx, "peer", "", false, enums.HISTORY_EVENT_FILTER_TYPE_ALL_EVENT)
		for history.HasNext() {
			event, err := history.Next()
			if err != nil {
				return err
			}
			if event.GetWorkflowExecutionSignaledEventAttributes().GetSignalName() == "hello" {
				return nil
			}
		}
		return errors.New("없음")
	})
	if got := s.status(t, running.GetWorkflowId(), running.GetRunId()); got != enums.WORKFLOW_EXECUTION_STATUS_RUNNING {
		t.Errorf("스케줄이 시작한 실행 %s", got)
	}
}
