package authz

import (
	"context"
	"crypto/x509/pkix"
	"errors"
	"testing"
	"time"

	"go.temporal.io/api/enums/v1"
	"go.temporal.io/api/serviceerror"
	"go.temporal.io/api/workflowservice/v1"
	"go.temporal.io/sdk/activity"
	"go.temporal.io/sdk/client"
	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
	"go.temporal.io/server/common/authorization"
	"go.temporal.io/server/common/config"
	"go.temporal.io/server/common/log"
	"go.temporal.io/server/common/metrics/metricstest"
	"go.temporal.io/server/temporal"
	"go.temporal.io/server/temporaltest"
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

func TestDispatcherAndWorkerRun(t *testing.T) {
	handler := metricstest.NewCaptureHandler()
	capture := handler.StartCapture()
	authorizer := NewAuthorizer(log.NewNoopLogger(), handler)
	server := temporaltest.NewServer(temporaltest.WithT(t), temporaltest.WithBaseServerOptions(
		temporal.WithAuthorizer(authorizer),
		temporal.WithClaimMapper(func(*config.Config) authorization.ClaimMapper { return headerCN{} }),
	))
	ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
	defer cancel()
	as := func(cn string) client.Client {
		return server.NewClientWithOptions(client.Options{Namespace: "bot-runtime", HeadersProvider: asCN(cn)})
	}
	eventually := func(what string, try func() error) {
		t.Helper()
		for {
			err := try()
			if err == nil {
				return
			}
			select {
			case <-ctx.Done():
				t.Fatalf("%s: %v", what, err)
			case <-time.After(200 * time.Millisecond):
			}
		}
	}

	admin := as("temporal-frontend")
	if _, err := admin.WorkflowService().RegisterNamespace(ctx, &workflowservice.RegisterNamespaceRequest{
		Namespace: "bot-runtime", WorkflowExecutionRetentionPeriod: durationpb.New(24 * time.Hour),
	}); err != nil {
		t.Fatal(err)
	}
	operator, dispatcher, bot := as("temporal-web"), as("bot-dispatcher"), as("bot-worker")
	eventually("네임스페이스 준비", func() error {
		_, err := operator.ListWorkflow(ctx, &workflowservice.ListWorkflowExecutionsRequest{Namespace: "bot-runtime"})
		return err
	})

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
	for _, r := range capture.SnapshotMetric(deniedMetric) {
		if r.Value.(int64) != 0 {
			t.Errorf("정상 흐름에서 거부됨: %v", r.Tags)
		}
	}

	var denied *serviceerror.PermissionDenied
	if err := bot.TerminateWorkflow(ctx, "long", "", "test"); !errors.As(err, &denied) || denied.Message != authorization.RequestUnauthorized {
		t.Errorf("워커의 종료: %v", err)
	}
	status := func() enums.WorkflowExecutionStatus {
		d, err := operator.DescribeWorkflowExecution(ctx, "long", "")
		if err != nil {
			t.Fatal(err)
		}
		return d.GetWorkflowExecutionInfo().GetStatus()
	}
	if got := status(); got != enums.WORKFLOW_EXECUTION_STATUS_RUNNING {
		t.Errorf("워커가 종료를 요청한 실행 %s", got)
	}
	if err := operator.TerminateWorkflow(ctx, "long", "", "test"); err != nil {
		t.Fatal(err)
	}
	if got := status(); got != enums.WORKFLOW_EXECUTION_STATUS_TERMINATED {
		t.Errorf("운영자가 종료한 실행 %s", got)
	}
}
