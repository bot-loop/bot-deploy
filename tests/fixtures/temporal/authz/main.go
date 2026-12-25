// authz는 tests/temporal-authz.sh가 인증서 하나로 Temporal에 요청을 보내고 받은 gRPC 상태를 출력하는 도구다.
// SDK는 접속할 때 다른 요청을 먼저 보내고 거부를 재시도로 가리므로 API를 직접 부른다.
//
//	authz [플래그] system-info|poll|reflection
//	authz [플래그] start|terminate|status|child|signal <워크플로 ID>
//
// status는 실행의 상태를 출력한다.
// child는 큐의 워크플로 작업을 받아 <워크플로 ID>를 자식으로 시작하는 명령으로 답한다.
// 첫 줄은 실행 중인 것을 종료하는 옵션을 쓴 응답, 둘째 줄은 옵션이 없는 응답의 상태다.
// signal은 큐의 워크플로 작업을 받아 스케줄 daily의 워크플로와 <워크플로 ID>에 차례로 신호를 보내는 명령으로 답한다.
package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"go.temporal.io/api/command/v1"
	"go.temporal.io/api/common/v1"
	"go.temporal.io/api/enums/v1"
	"go.temporal.io/api/taskqueue/v1"
	"go.temporal.io/api/workflowservice/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/reflection/grpc_reflection_v1"
	"google.golang.org/grpc/status"
)

// 요청의 신원과 워크플로 타입
const name = "authz"

func main() {
	address := flag.String("address", "", "Temporal frontend 주소")
	serverName := flag.String("server-name", "", "frontend 인증서의 이름")
	tlsDir := flag.String("tls", "", "tls.crt, tls.key, ca.crt가 있는 폴더")
	namespace := flag.String("namespace", "", "요청에 적을 네임스페이스")
	queue := flag.String("queue", "authz", "작업 큐")
	flag.Parse()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if err := run(ctx, *address, *serverName, *tlsDir, *namespace, *queue, flag.Arg(0), flag.Arg(1)); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(ctx context.Context, address, serverName, tlsDir, namespace, queue, request, id string) error {
	tlsConfig, err := loadTLS(tlsDir, serverName)
	if err != nil {
		return err
	}
	conn, err := grpc.NewClient(address, grpc.WithTransportCredentials(credentials.NewTLS(tlsConfig)))
	if err != nil {
		return err
	}
	defer conn.Close()
	c := workflowservice.NewWorkflowServiceClient(conn)
	execution := &common.WorkflowExecution{WorkflowId: id}
	taskQueue := &taskqueue.TaskQueue{Name: queue, Kind: enums.TASK_QUEUE_KIND_NORMAL}

	switch request {
	case "system-info":
		_, err = c.GetSystemInfo(ctx, &workflowservice.GetSystemInfoRequest{})
	case "poll":
		_, err = c.PollWorkflowTaskQueue(ctx, &workflowservice.PollWorkflowTaskQueueRequest{
			Namespace: namespace, TaskQueue: taskQueue, Identity: name,
		})
	case "reflection":
		err = reflect(ctx, conn)
	case "start":
		_, err = c.StartWorkflowExecution(ctx, &workflowservice.StartWorkflowExecutionRequest{
			Namespace: namespace, WorkflowId: id, RequestId: id, Identity: name,
			WorkflowType: &common.WorkflowType{Name: name}, TaskQueue: taskQueue,
		})
	case "terminate":
		_, err = c.TerminateWorkflowExecution(ctx, &workflowservice.TerminateWorkflowExecutionRequest{
			Namespace: namespace, WorkflowExecution: execution, Reason: name,
		})
	case "status":
		got, err := c.DescribeWorkflowExecution(ctx, &workflowservice.DescribeWorkflowExecutionRequest{
			Namespace: namespace, Execution: execution,
		})
		if err != nil {
			return err
		}
		fmt.Println(got.GetWorkflowExecutionInfo().GetStatus())
		return nil
	case "child":
		return answer(ctx, c, namespace, taskQueue, id,
			child(namespace, taskQueue, id, enums.WORKFLOW_ID_REUSE_POLICY_TERMINATE_IF_RUNNING),
			child(namespace, taskQueue, id, enums.WORKFLOW_ID_REUSE_POLICY_ALLOW_DUPLICATE))
	case "signal":
		return answer(ctx, c, namespace, taskQueue, id, signal(namespace, "temporal-sys-scheduler:daily"), signal(namespace, id))
	default:
		return fmt.Errorf("모르는 요청: %q", request)
	}
	report(err)
	return nil
}

func report(err error) {
	fmt.Println(status.Code(err))
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
	}
}

func reflect(ctx context.Context, conn *grpc.ClientConn) error {
	stream, err := grpc_reflection_v1.NewServerReflectionClient(conn).ServerReflectionInfo(ctx)
	if err != nil {
		return err
	}
	// 서버가 먼저 거부했으면 Send는 EOF만 냄. 상태는 Recv에 있음
	_ = stream.Send(&grpc_reflection_v1.ServerReflectionRequest{
		MessageRequest: &grpc_reflection_v1.ServerReflectionRequest_ListServices{},
	})
	_, err = stream.Recv()
	return err
}

func child(namespace string, queue *taskqueue.TaskQueue, id string, policy enums.WorkflowIdReusePolicy) *command.Command {
	return &command.Command{
		CommandType: enums.COMMAND_TYPE_START_CHILD_WORKFLOW_EXECUTION,
		Attributes: &command.Command_StartChildWorkflowExecutionCommandAttributes{
			StartChildWorkflowExecutionCommandAttributes: &command.StartChildWorkflowExecutionCommandAttributes{
				Namespace: namespace, WorkflowId: id, WorkflowIdReusePolicy: policy,
				WorkflowType: &common.WorkflowType{Name: name}, TaskQueue: queue,
			},
		},
	}
}

func signal(namespace, id string) *command.Command {
	return &command.Command{
		CommandType: enums.COMMAND_TYPE_SIGNAL_EXTERNAL_WORKFLOW_EXECUTION,
		Attributes: &command.Command_SignalExternalWorkflowExecutionCommandAttributes{
			SignalExternalWorkflowExecutionCommandAttributes: &command.SignalExternalWorkflowExecutionCommandAttributes{
				Namespace: namespace, Execution: &common.WorkflowExecution{WorkflowId: id}, SignalName: "patch",
			},
		},
	}
}

// answer는 작업 하나를 받아 명령마다 한 번씩 답하고 받은 상태를 출력한다. 받아들여진 뒤에는 작업이 없으므로 그런 명령은 마지막에 둠
func answer(ctx context.Context, c workflowservice.WorkflowServiceClient, namespace string, queue *taskqueue.TaskQueue, id string, commands ...*command.Command) error {
	task, err := c.PollWorkflowTaskQueue(ctx, &workflowservice.PollWorkflowTaskQueueRequest{
		Namespace: namespace, Identity: name, TaskQueue: queue,
	})
	if err != nil {
		return err
	}
	if len(task.GetTaskToken()) == 0 {
		return errors.New("받은 워크플로 작업이 없음")
	}
	if task.GetWorkflowExecution().GetWorkflowId() == id {
		return errors.New("대상 자신의 작업을 받음")
	}
	for _, cmd := range commands {
		_, err := c.RespondWorkflowTaskCompleted(ctx, &workflowservice.RespondWorkflowTaskCompletedRequest{
			Namespace: namespace, TaskToken: task.GetTaskToken(), Identity: name, Commands: []*command.Command{cmd},
		})
		report(err)
	}
	return nil
}

func loadTLS(dir, serverName string) (*tls.Config, error) {
	cert, err := tls.LoadX509KeyPair(filepath.Join(dir, "tls.crt"), filepath.Join(dir, "tls.key"))
	if err != nil {
		return nil, err
	}
	ca, err := os.ReadFile(filepath.Join(dir, "ca.crt"))
	if err != nil {
		return nil, err
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(ca) {
		return nil, errors.New("ca.crt에 인증서가 없음")
	}
	return &tls.Config{Certificates: []tls.Certificate{cert}, RootCAs: pool, ServerName: serverName}, nil
}
