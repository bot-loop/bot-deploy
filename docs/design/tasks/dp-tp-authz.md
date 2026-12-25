# Temporal Authorizer와 ClaimMapper 계약

- 작업: `dp.tp-authz` (#34). 구현은 `dp.tp-authz.impl`
- 근거: [ADR-0005](../../decisions/0005-temporal-자체-운영.md), [Temporal 배포](../temporal.md), [TLS 인증서](../tls.md)
- 버전: Temporal 서버 1.33.0, Helm 차트 1.10.0, Go 1.27.5
- 확인 표시
  - 「소스 확인」: [서버 v1.33.0 소스](https://github.com/temporalio/temporal/tree/v1.33.0)를 읽은 결과
  - 「시제품 확인」: 2026-12-25에 저장소 밖 사본에서 돌려 본 결과. 서버는 `temporaltest`로 한 프로세스에 띄웠고 주체는 인증서 대신 헤더로 넘김. 렌더링은 Helm 4.3.1. 컨테이너와 mTLS 접속은 돌려 보지 못함

## 목표

- 클라이언트 인증서의 주체마다 부를 수 있는 API를 정하고 나머지는 모두 거부
- 워커 인증서로는 다른 실행을 종료하지 못함. 종료 API와 종료를 일으키는 옵션을 함께 막음
- 거부를 지표, 로그, 경보로 남김
- 공식 서버 이미지의 noopAuthorizer로 되돌아가는 설정 경로가 없음. noopAuthorizer는 모든 API 요청을 허용함([Temporal 문서](https://docs.temporal.io/self-hosted-guide/security))

## 범위 밖

| 항목 | 맡는 곳 |
|---|---|
| Web UI 로그인과 사람별 권한 | SSO를 붙이는 작업. 이 계약에서 UI는 주체 하나 |
| Codec Server의 인증 | #35. frontend에 접속하지 않아 여기서는 주체가 아님 |
| 서버 버전 업그레이드 | #37. 새 API가 생기면 이 계약의 분류 테스트가 실패함 |
| Web과 설정 파일 경로를 `additionalEnv`로 바꾸는 우회 | #98, #99 |
| `ontology` 네임스페이스에서 도는 서비스의 인증서와 역할 | 그 서비스를 더하는 PR. 「주체를 더할 때」 |
| 승인 결과를 신호로 보내는 `bot-approval`의 역할 | 그 서비스를 더하는 PR |
| internode 포트(history, matching)의 권한 | 전용 CA로 막음(#33). Authorizer는 frontend에서만 돎 |

## 결정

### 별도 Go 모듈로 서버를 빌드

- `temporal-server/`에 자체 `go.mod`를 둠. 서버의 의존성이 저장소의 다른 도구로 번지지 않고, #37이 이 모듈의 버전만 올리면 됨
- `main`은 [공식 `cmd/server`](https://github.com/temporalio/temporal/blob/v1.33.0/cmd/server/main.go)의 `start`를 따르고 `temporal.WithAuthorizer`와 `temporal.WithClaimMapper`를 항상 넘김. 설정의 `authorizer` 값으로 고르는 코드(`GetAuthorizerFromConfig`)를 부르지 않음
- 주체와 권한 표는 코드에 둠. 환경 변수, 설정 파일, 동적 설정으로 바꾸는 길을 두지 않음. 표를 바꾸려면 PR과 새 이미지가 필요

### 모르는 주체도 ClaimMapper에서 오류를 내지 않음

- ClaimMapper가 오류를 내면 서버는 요청을 거부하지만 Authorizer를 부르지 않아 거부 지표가 늘지 않음(소스 확인, [interceptor.go](https://github.com/temporalio/temporal/blob/v1.33.0/common/authorization/interceptor.go))
- 모르는 CN은 역할이 없는 `Claims`로 돌려주고 Authorizer가 거부. 모든 거부가 한곳을 지나 지표와 로그가 빠지지 않음

### 허용 목록은 메서드 이름으로 적음

- 서버의 [메서드별 접근 등급 표](https://github.com/temporalio/temporal/blob/v1.33.0/common/api/metadata.go)에서 자동으로 만들지 않음. 업그레이드로 새 메서드가 생기면 조용히 허용되기 때문
- 「아는 API」는 frontend에 등록되는 gRPC 서비스의 디스크립터로 판정. 1.33.0 기준 WorkflowService 123개, OperatorService 15개, AdminService 단항 48개와 스트리밍 1개, `Health/Check`(시제품 확인)
- 디스크립터에 없는 이름은 `system`도 부르지 못함. gRPC 리플렉션과 `Health/Watch`, NexusService가 여기에 듦. 이 저장소의 서비스는 셋 다 쓰지 않음

### 종료를 일으키는 옵션도 종료로 봄

- 워커가 자식 워크플로를 `TERMINATE_IF_RUNNING`으로 시작하면 같은 ID로 돌던 다른 실행이 종료됨. `TerminateWorkflowExecution`을 거치지 않아 메서드 이름만으로는 막지 못함(시제품 확인)
- 종료 권한이 없는 역할의 요청 본문에서 이 옵션을 찾아 거부. 아래 「종료 옵션 검사」

## 공개 인터페이스와 형식

### 주체와 역할

주체는 frontend가 검증한 클라이언트 인증서의 CN. CN은 `tls.certificates.<이름>.dnsNames`의 첫 값과 같고 두 배포 대상이 같음([TLS 인증서](../tls.md)).

| CN | 역할 | 네임스페이스 | 쓰는 곳 |
|---|---|---|---|
| `bot-dispatcher` | `dispatcher` | `bot-runtime` | 디스패처. 실행 시작, 취소, 스케줄 |
| `bot-worker` | `worker` | `bot-runtime` | 워커와 발행기. 작업 폴링과 응답 |
| `temporal-web` | `operator` | 모두 | Web UI. 조회와 종료 |
| `temporal-frontend` | `admin` | 모두 | admin-tools 파드, 네임스페이스 작업, 런북의 CLI |
| `temporal-worker` | `system` | 모두 | 서버 자신의 시스템 워커 |

- CN은 대소문자까지 그대로 비교. 와일드카드와 접두사 비교 없음
- `authorization` 헤더와 JWT는 읽지 않음. 인증서가 없는 접속은 TLS에서 끊기고, 그래도 Authorizer까지 오면 모르는 주체로 거부
- `temporal-internode`는 전용 CA가 서명해 frontend의 TLS에서 끊김. 표에 넣지 않음

### Go 패키지

`temporal-server/authz`:

```go
type Role string // dispatcher, worker, operator, admin, system

// Namespaces가 비면 모든 네임스페이스
type Grant struct {
	Role       Role
	Namespaces []string
}

type Reason string

const (
	ReasonUnknownSubject    Reason = "unknown_subject"
	ReasonUnknownAPI        Reason = "unknown_api"
	ReasonAPINotAllowed     Reason = "api_not_allowed"
	ReasonNamespace         Reason = "namespace_not_allowed"
	ReasonTerminatePolicy   Reason = "terminate_policy"
	ReasonInternalTaskQueue Reason = "internal_task_queue"
	ReasonInternalWorkflow  Reason = "internal_workflow"
)

// 허용이면 빈 Reason. 부수 효과 없음
func Decide(grants []Grant, target *authorization.CallTarget) (Role, Reason)

func NewClaimMapper() authorization.ClaimMapper
func NewAuthorizer(logger log.Logger, metrics metrics.Handler) authorization.Authorizer
```

- `Claims.Subject`는 CN, `Claims.Extensions`는 `[]Grant`. 서버의 `Claims.System`과 `Claims.Namespaces`는 비워 둠. 기본 Authorizer로 바뀌어도 권한이 생기지 않음
- 판정 순서: 주체 → 아는 API → 역할의 허용 목록 → 네임스페이스 → 종료 옵션 → 내부 큐 → 내부 워크플로. 처음 걸린 이유 하나를 돌려줌
- 주체에 `Grant`가 여럿이면 하나라도 허용하면 허용. 모두 거부면 판정 순서에서 가장 뒤까지 간 `Grant`의 역할과 이유를 돌려줌
- 허용 결과의 `Principal`: `system`은 `{Type: "temporal", Name: "internal"}`, 나머지는 `{Type: "mtls", Name: <CN>}`. 서버가 앞의 값으로 자기 요청인지 판단하므로 바꾸면 안 됨(소스 확인, `frontend/validators.go`와 `matching/workers/registry_impl.go`)
- 네임스페이스가 정해진 역할이 네임스페이스가 빈 요청을 보내면 공통 API가 아닌 한 거부

### 권한 표

메서드 이름 앞의 서비스는 `/temporal.api.workflowservice.v1.WorkflowService/`. 다른 서비스는 앞에 적음.

공통(아는 주체 모두): `/grpc.health.v1.Health/Check`, `GetSystemInfo`

`dispatcher`

- 실행: `StartWorkflowExecution`, `RequestCancelWorkflowExecution`, `ListWorkflowExecutions`, `GetWorkflowExecutionHistory`
- 스케줄: `CreateSchedule`, `DescribeSchedule`, `UpdateSchedule`, `ListSchedules`, `DeleteSchedule`
- 큐 `dispatcher`의 활동 워커: `DescribeNamespace`, `PollActivityTaskQueue`, `RecordActivityTaskHeartbeat`, `RespondActivityTaskCompleted`, `RespondActivityTaskFailed`, `RespondActivityTaskCanceled`, `RecordWorkerHeartbeat`, `ShutdownWorker`

`worker`

- 워크플로 작업: `PollWorkflowTaskQueue`, `RespondWorkflowTaskCompleted`, `RespondWorkflowTaskFailed`, `RespondQueryTaskCompleted`, `ResetStickyTaskQueue`, `GetWorkflowExecutionHistory`
- 활동 작업: `PollActivityTaskQueue`, `RecordActivityTaskHeartbeat`, `RespondActivityTaskCompleted`, `RespondActivityTaskFailed`, `RespondActivityTaskCanceled`
- 워커 상태: `DescribeNamespace`, `RecordWorkerHeartbeat`, `ShutdownWorker`
- 없는 것: 시작, 종료, 취소, 신호, 조회 목록, 작업 토큰 없이 응답하는 `*ById`

`operator`

- 종료와 취소: `TerminateWorkflowExecution`, `RequestCancelWorkflowExecution`
- 실행 조회: `DescribeWorkflowExecution`, `GetWorkflowExecutionHistory`, `GetWorkflowExecutionHistoryReverse`, `ListWorkflowExecutions`, `ListOpenWorkflowExecutions`, `ListClosedWorkflowExecutions`, `ListArchivedWorkflowExecutions`, `ScanWorkflowExecutions`, `CountWorkflowExecutions`, `QueryWorkflow`, `PollWorkflowExecutionUpdate`, `PollWorkflowExecutionTimeSkipping`
- 활동과 Nexus 작업 조회: `CountActivityExecutions`, `DescribeActivityExecution`, `ListActivityExecutions`, `PollActivityExecution`, `CountNexusOperationExecutions`, `DescribeNexusOperationExecution`, `ListNexusOperationExecutions`, `PollNexusOperationExecution`
- 스케줄과 일괄 작업 조회: `DescribeSchedule`, `ListSchedules`, `CountSchedules`, `ListScheduleMatchingTimes`, `DescribeBatchOperation`, `ListBatchOperations`
- 큐와 워커 조회: `DescribeTaskQueue`, `ListTaskQueuePartitions`, `ListWorkers`, `CountWorkers`, `DescribeWorker`, `FetchWorkerConfig`, `GetWorkerBuildIdCompatibility`, `GetWorkerVersioningRules`, `GetWorkerTaskReachability`, `DescribeDeployment`, `ListDeployments`, `GetDeploymentReachability`, `GetCurrentDeployment`, `DescribeWorkerDeployment`, `DescribeWorkerDeploymentVersion`, `ListWorkerDeployments`
- 클러스터 조회: `DescribeNamespace`, `ListNamespaces`, `GetClusterInfo`, `GetSearchAttributes`, `DescribeWorkflowRule`, `ListWorkflowRules`
- `/temporal.api.operatorservice.v1.OperatorService/`: `ListSearchAttributes`, `ListClusters`, `ListNexusEndpoints`, `GetNexusEndpoint`
- 없는 것: 시작, 신호, 리셋, 삭제, 일괄 작업, 스케줄 변경. UI의 해당 버튼은 권한 오류를 냄

`admin`: `operator`의 전부와 아래

- 네임스페이스: `RegisterNamespace`, `UpdateNamespace`
- 실행 복구: `SignalWorkflowExecution`, `ResetWorkflowExecution`, `DeleteWorkflowExecution`, `StartBatchOperation`, `StopBatchOperation`, `PauseWorkflowExecution`, `UnpauseWorkflowExecution`, `UpdateWorkflowExecutionOptions`, `PauseActivity`, `UnpauseActivity`, `ResetActivity`, `UpdateActivityOptions`
- 스케줄: `PatchSchedule`, `UpdateSchedule`, `DeleteSchedule`
- 워커 배치 버전: `SetWorkerDeploymentCurrentVersion`, `SetWorkerDeploymentRampingVersion`, `DeleteWorkerDeployment`, `DeleteWorkerDeploymentVersion`
- 큐: `UpdateTaskQueueConfig`
- `/temporal.api.operatorservice.v1.OperatorService/`: `DeleteNamespace`, `AddSearchAttributes`, `RemoveSearchAttributes`
- 없는 것: AdminService 전부. `tdbg`가 필요해지면 그 메서드를 표에 더하는 PR을 만듦

`system`: 아는 API 전부

- 여기에 없는 메서드는 `temporal-server/authz/testdata/system-only.txt`에 이름을 한 줄씩 적음. 목록 어디에도 없는 메서드가 있으면 `TestEveryAPIIsClassified`가 실패

### 종료 옵션 검사

역할의 허용 목록에 `TerminateWorkflowExecution`이 없으면 요청 본문을 봄. 하나라도 있으면 `terminate_policy`로 거부.

| 요청 | 거부하는 값 |
|---|---|
| `StartWorkflowExecution` | `workflow_id_reuse_policy = TERMINATE_IF_RUNNING`, `workflow_id_conflict_policy = TERMINATE_EXISTING` |
| `CreateSchedule`, `UpdateSchedule` | `policies.overlap_policy = TERMINATE_OTHER`, 시작 액션의 `workflow_id_reuse_policy = TERMINATE_IF_RUNNING` |
| `CreateSchedule`의 `initial_patch` | `trigger_immediately`와 `backfill_request`마다 `overlap_policy = TERMINATE_OTHER` |
| `RespondWorkflowTaskCompleted` | `StartChildWorkflowExecution` 명령의 `workflow_id_reuse_policy = TERMINATE_IF_RUNNING` |

- 이 네 메서드에서 `CallTarget.Request`가 nil이거나 다른 타입이면 검사하지 못한 것이므로 같은 이유로 거부
- 부모가 끝날 때 자기 자식을 종료하는 `parent_close_policy`는 막지 않음

### 내부 큐와 내부 워크플로 검사

- 스케줄은 `bot-runtime` 안에서 서버 자신의 워크플로 `temporal-sys-scheduler:<스케줄 ID>`로 돎. 워커가 이 워크플로에 `patch`나 `update` 신호를 보내면 `TERMINATE_OTHER`로 스케줄의 실행을 종료할 수 있었음(`temporaltest`에서 확인)
- 거부하는 이름, 자리, 역할은 [Temporal 배포](../temporal.md#서버-자신의-큐와-워크플로)의 표
- 스케줄 워크플로의 기록에는 시스템 워커의 sticky 큐 이름이 있음. 워커가 그 이름과 `normal_name: core`로 폴링하면 스케줄의 작업을 받았음(`temporaltest`에서 확인). 그래서 기록 조회와 작업 토큰도 봄
- `system`이 아닌 역할의 요청이 nil이거나 다른 타입이거나 토큰을 읽지 못하면 거부

### 실행 파일

- `temporal-server start`. 플래그와 환경 변수는 공식 `start`와 같고 `--allow-no-auth`만 없음. 공식 이미지의 엔트리포인트를 그대로 씀
- `render-config`와 `validate-dynamic-config`도 공식과 같게 둠
- 시작할 때 `authorizer=mtls subjects=5` 한 줄을 Info로 남김

### 이미지

- 이름 `ghcr.io/bot-loop/temporal-server`, 태그 `1.33.0-<트리 해시 앞 12자>`. 트리 해시는 `git rev-parse HEAD:temporal-server`. squash 병합 뒤에도 같은 소스면 값이 같음
- `temporal-server/Dockerfile`은 다이제스트로 고정한 공식 `temporalio/server:1.33.0` 위에 `/usr/local/bin/temporal-server`만 덮어씀. 사용자(UID 1000)와 엔트리포인트는 공식 이미지의 값([Dockerfile](https://github.com/temporalio/temporal/blob/v1.33.0/docker/targets/server.Dockerfile)). 라벨 `org.opencontainers.image.source`로 이 저장소에 연결
- 빌드: `CGO_ENABLED=0 go build -trimpath -buildvcs=false -tags disable_grpc_modules -ldflags='-s -w'`, linux의 amd64와 arm64. 공식 `main`을 이 옵션으로 빌드하면 폴더와 빌드 캐시가 달라도 해시가 같음(시제품 확인, 같은 기계)
- 발행은 새 워크플로 `.github/workflows/temporal-server-image.yml`
  - `temporal-server/**`가 바뀐 브랜치의 push에서 돎. 포크 PR에서는 돌지 않음. 권한은 `contents: read`, `packages: write`
  - 같은 태그가 이미 있으면 덮어쓰지 않고 끝냄
  - 다이제스트를 실행 요약에 남김
- 같은 PR의 다음 커밋에서 그 태그와 다이제스트를 `versions.yaml`, `charts/bot-platform/values.yaml`, `compose/data.yaml`에 적음
- 브랜치에서 누구나 발행할 수 있으므로 배포가 믿는 것은 태그가 아닌 고정된 다이제스트. `image_matches_source`가 이미지 안의 실행 파일을 소스에서 다시 빌드한 것과 비교

### 거부 기록

지표 `authz_denied_requests`(카운터)

| 라벨 | 값 |
|---|---|
| `role` | `dispatcher`, `worker`, `operator`, `admin`, `system`, `unknown` |
| `reason` | `Reason`의 일곱 값 |

- 라벨에 CN, API, 네임스페이스를 넣지 않음. 접속하는 쪽이 정하는 값이라 시계열이 끝없이 늘 수 있음. 자세한 것은 로그에서 봄
- 시작할 때 모든 조합을 0으로 한 번 기록. 첫 거부도 `increase`에 잡힘. 0으로 기록한 카운터가 기본 설정(tally)에서 그대로 나옴(시제품 확인). opentelemetry로 바꾸면 이름에 `_total`이 붙음
- 서버 지표와 같은 9090에서 나오도록 `metrics.MetricsHandlerFromConfig`로 만든 핸들러 하나를 Authorizer와 `temporal.WithCustomMetricsHandler`에 함께 넘김
- 서버가 원래 내는 `service_errors_unauthorized`도 함께 늘어남. 이유가 없어 경보에는 쓰지 않음

로그: Warn 한 줄. 메시지 `Temporal API 요청 거부`, 필드 `subject`, `role`, `api`, `namespace`, `reason`

- 요청 본문과 헤더는 남기지 않음. `subject`는 128자까지
- `log.NewThrottledLogger`로 초당 10줄까지. 넘친 거부도 지표에는 모두 들어감

경보 `TemporalRequestDenied`(티켓)

- 조건: `sum by (role, reason) (increase(authz_denied_requests[5m])) > 0`
- 역할이나 이유를 묻지 않고 한 건이라도 울림. 정상 운영에서는 0이어야 함
- 티켓 등급이라 `tests/runbooks.sh`가 요구하는 런북은 없음. `docs/runbooks/temporal/alerts.md`에 로그 찾는 명령과 판단 기준을 짧게 적음

### 주체를 더할 때

같은 PR에서 세 곳을 고침.

1. `tls.certificates`에 클라이언트 인증서와 CN
2. `temporal-server/authz`의 주체 표와, 필요하면 역할의 허용 목록
3. 새 이미지의 태그와 다이제스트, [Temporal 배포](../temporal.md)의 권한 표

- 배포 순서는 서버 먼저, 새 서비스 나중. 반대면 새 서비스가 거부됨
- 한 서비스가 시작과 폴링을 모두 하면 `Grant` 둘을 줌. 역할을 넓히지 않음

## 오류 종류와 실패 때 동작

### 요청

| 상황 | 클라이언트가 받는 것 | 이유 |
|---|---|---|
| 클라이언트 인증서 없음, 다른 CA | TLS 악수 실패 | Authorizer에 오지 않음 |
| 표에 없는 CN | `PermissionDenied`, `Request unauthorized.` | `unknown_subject` |
| 디스크립터에 없는 API | 같음. 등록되지 않은 단항 메서드는 gRPC가 먼저 `Unimplemented`로 끊음 | `unknown_api` |
| 역할에 없는 API | 같음 | `api_not_allowed` |
| 다른 네임스페이스 | 같음 | `namespace_not_allowed` |
| 종료 옵션 | 같음 | `terminate_policy` |
| `temporal-sys-`로 시작하는 큐 | 같음 | `internal_task_queue` |
| `temporal-sys-`로 시작하는 워크플로 ID, 읽지 못한 요청 | 같음 | `internal_workflow` |

- `authorization.Result.Reason`은 비워 둠. 채우면 서버가 오류 문구에 붙여 권한 표를 알려 주게 됨
- `Authorize`는 오류를 돌려주지 않음. 판정하지 못하는 경우는 모두 거부
- SDK는 `Dial`에서 `GetSystemInfo`를 부르므로 모르는 주체의 프로세스는 시작할 때 실패(시제품 확인)
- 워커가 종료 옵션이 든 워크플로 작업을 응답하면 그 작업만 거부됨. 대상 실행은 계속 돌고(시제품 확인), 부모 실행은 진행하지 못한 채 작업 시간 초과 뒤 재시도를 되풀이함. 워크플로 코드를 고쳐 배포해야 풀림

### 서버 시작

아래 가운데 하나면 이유를 표준 오류에 쓰고 종료 코드 1. 요청을 받기 전에 멈춤.

| 조건 | 막는 것 |
|---|---|
| `TEMPORAL_ALLOW_NO_AUTH`가 있고 거짓 값이 아님 | 인증 없이 띄우려는 설정이 조용히 무시되는 것 |
| `--allow-no-auth` | 같음. 모르는 플래그 오류 |
| `global.authorization`의 `authorizer`나 `claimMapper`가 비어 있지 않음 | 설정이 적용된다고 오해하는 것 |
| 설정이나 `--service`에 `internal-frontend`가 있음 | 이 서비스는 넘겨준 ClaimMapper를 무시하고 모든 접속에 시스템 관리자 권한을 줌([temporal/fx.go](https://github.com/temporalio/temporal/blob/v1.33.0/temporal/fx.go), 소스 확인) |
| `global.tls.frontend.server.requireClientAuth`가 `false`이거나 클라이언트 CA가 비어 있음 | 주체를 알 수 없는 접속 |
| `global.tls.frontend.hostOverrides`가 비어 있지 않음 | 호스트 이름별로 클라이언트 인증을 끄는 것 |

### 동적 설정

- 재시작 없이 바뀌므로 시작 검사로 막지 못함. 파일 클라이언트를 감싼 `dynamicconfig.Client`를 `temporal.WithDynamicConfigClient`로 넘기고, 아래 키는 파일에 무엇이 있든 값이 없는 것으로 돌려줌. 서버는 [기본값](https://github.com/temporalio/temporal/blob/v1.33.0/common/dynamicconfig/constants.go)을 씀
- 변경 알림(`Subscribe`)은 이 키를 뺀 채 그대로 전달. 빠뜨리면 다른 키가 늦게 반영됨

| 키 | 기본값 | 바뀌면 |
|---|---|---|
| `system.disableStreamingAuthorizer` | `false` | 스트리밍 API가 Authorizer를 거치지 않음 |
| `system.enableCrossNamespaceCommands` | `false` | 워커의 명령이 다른 네임스페이스에 닿음 |
| `frontend.enableTokenNamespaceEnforcement` | `true` | 작업 토큰의 네임스페이스와 요청의 네임스페이스가 달라도 받음 |
| `frontend.exposeAuthorizerErrors` | `false` | Authorizer의 오류 문구가 밖으로 나감 |

### 배포 설정

`helm template`과 `helm lint` 단계에서 거부. 서버 시작 검사와 별도로 PR에서 먼저 드러나게 함.

| 값 | 막는 곳 |
|---|---|
| `temporal.server.image.repository`와 `temporal.server.<서비스>.image.repository`가 `ghcr.io/bot-loop/temporal-server`가 아님 | `templates/temporal/validate.yaml`. `values.schema.json`의 `image` 정의는 다른 이미지와 함께 쓰므로 여기서 봄 |
| `temporal.server.config.authorization` | `values.schema.json`에서 `false` |
| `temporal.server.internal-frontend.enabled`가 `false`가 아님 | `values.schema.json`에서 `const: false` |
| `temporal.server.dynamicConfig`의 위 네 키 | `values.schema.json`에서 `false` |

- 이 값들은 지금 모두 렌더링됨. 규칙을 넣으면 정상 값은 그대로 렌더링되고 이 값들은 거부됨(시제품 확인. 동적 설정은 `system.disableStreamingAuthorizer`로 봄)
- Compose에는 스키마가 없음. `static_compose_cannot_bypass`가 `compose/data.yaml`의 이미지, 서버 설정, 동적 설정, 환경 변수를 봄

## 파일별 변경

### 새 파일

| 파일 | 내용 |
|---|---|
| `temporal-server/go.mod`, `go.sum` | `go 1.27.5`, `go.temporal.io/server v1.33.0` |
| `temporal-server/main.go`, `main_test.go` | `start`, 시작 검사와 그 테스트 |
| `temporal-server/dynamicconfig.go`, `dynamicconfig_test.go` | 고정한 키를 가리는 클라이언트 |
| `temporal-server/authz/policy.go` | 주체 표, 역할별 허용 목록, `Decide` |
| `temporal-server/authz/terminate.go` | 종료 옵션 검사 |
| `temporal-server/authz/internal.go` | 내부 큐와 내부 워크플로 검사 |
| `temporal-server/authz/authz.go` | ClaimMapper, Authorizer, 지표와 로그 |
| `temporal-server/authz/*_test.go`, `testdata/system-only.txt` | 아래 테스트 |
| `temporal-server/Dockerfile` | 공식 이미지에 실행 파일을 덮어씀 |
| `.github/workflows/temporal-server-image.yml` | 발행 |
| `tests/temporal-authz.sh` | 이미지, 차트, Compose 확인 |
| `tests/fixtures/temporal/authz/main.go` | 인증서 폴더와 부를 요청을 받아 gRPC 상태를 출력. 저장소 루트 모듈에 둠 |

### 배포 설정

| 파일 | 변경 |
|---|---|
| `charts/bot-platform/values.yaml` | `temporal.server.image` |
| `charts/bot-platform/values.schema.json` | 위 「배포 설정」의 세 항목 |
| `charts/bot-platform/templates/temporal/validate.yaml` | 서버 이미지 저장소 검사. auto-setup 검사는 `admintools`와 `web`에 필요하므로 남김 |
| `compose/data.yaml` | `temporal`의 이미지와 「Authorizer가 없는 서버 이미지」 주석. 이미지만 바꾸면 `bot-platform.config` 해시는 그대로 |
| `versions.yaml` | 이미지 `server`의 저장소, 태그, 다이제스트. `platform.temporal`은 `1.33.0` 그대로 |
| `alerts/temporal.yaml` | `TemporalRequestDenied` |
| `charts/bot-platform/templates/pg-monitor/_prometheus.yaml.tpl`, `compose/monitor/prometheus.yaml` | 수집 목록에 `authz_denied_requests`. 두 목록이 같아야 함. Prometheus 설정이 바뀌므로 Compose의 `bot-platform.config` 해시도 확인 |

- `values-company.yaml`, `values-local.yaml`, `values-diff-allow.yaml`은 바꾸지 않음. 이미지와 권한은 두 환경이 같음
- `secrets.schema.yaml`과 `config/temporal.schema.json`은 바꾸지 않음. 새 비밀 값과 환경 변수가 없음
- `tools/deploy-consistency/services.yaml`은 이미지 이름 `server`를 그대로 써서 바꾸지 않음

### 기대값이 달라지는 기존 테스트

| 파일 | 지금 | 바꿀 것 |
|---|---|---|
| `tests/schema.sh` | `versions_match_rendered_images`가 서버 태그와 `platform.temporal`이 같다고 봄. 이미지를 `temporalio` 문자열로 고름 | 서버 태그는 `<platform.temporal>-<12자리 16진수>`. 정규식에 `bot-loop/temporal-server` |
| `tests/temporal.sh` | `compose_runs_all_services_in_one`이 `docker.io/temporalio/server:`로 서버를 찾음. 흐름 클라이언트가 `temporal-web-tls` 하나로 시작과 폴링 | 새 접두사. 워커는 `bot-worker-tls`, 시작은 `bot-dispatcher-tls`(Compose와 kind 모두) |
| `tests/temporal-mtls.sh` | 흐름과 CLI(네임스페이스 생성·삭제 포함)가 `bot-worker-tls` | 흐름은 위와 같이 둘. CLI는 `temporal-frontend-tls` |
| `tests/temporal-monitor.sh` | 픽스처가 `temporal-web-tls` 하나 | 위와 같이 둘. `metrics_are_exported`는 0인 지표로 통과 |
| `tests/fixtures/temporal/flow/main.go`, `tests/fixtures/temporal/monitor/main.go` | 클라이언트 하나가 워커와 시작을 겸함 | 플래그 `-starter-tls`를 더해 시작, 결과 대기, 취소를 두 번째 클라이언트로 |
| `alerts/tests/temporal_test.yaml` | | `TemporalRequestDenied`가 울리는 경우와 울리지 않는 경우. 빠지면 `every_alert_has_both_cases`가 실패 |
| `tests/render-same.sh` | 스키마 거부 사례 목록 | 새로 막는 값 |
| `tests/local.sh` | `doctor` 출력에서 `docker.io/temporalio/server:`를 찾음(297행) | 새 접두사 |
| `loadtest/temporal/persistence/run.sh`, `load.go` | `temporal-web-tls`로 네임스페이스 등록, 시작, 폴링을 모두 함 | 시험용 스택 안에서만 `temporal-worker-tls`. `shards/run.sh`는 이 스크립트를 부르므로 함께 바뀜 |

- `ci/compose/smoke.sh`(`temporal-web-tls`로 클러스터 상태 조회)와 `ci/kind/smoke.sh`(admintools)는 바꾸지 않음. 쓰는 API가 `operator`와 `admin`의 목록에 있음
- `tests/pg-security.sh`는 이미지 이름과 주체를 보지 않아 바꾸지 않음. 새 이미지를 받을 권한은 필요
- `tests/egress-components.sh`는 노드가 이미지를 직접 받던 방식이라, 비공개 패키지인 서버 이미지만 호스트에서 받아 `local/preload.sh`로 노드에 넣음

### CI 워크플로

| 파일 | 변경 |
|---|---|
| `.github/workflows/ci.yml` | 잡 `temporal-authz`: `go test -race ./...`(작업 폴더 `temporal-server`), `shellcheck -x`, `tests/temporal-authz.sh`. 권한과 로그인은 아래 줄과 같음 |
| 같은 파일의 `temporal`, `temporal-mtls`, `temporal-monitor`, `temporal-persistence`, `temporal-shards`, `pg-security`, `egress-components` | 잡 권한 `contents: read`, `packages: read`와 `docker login ghcr.io` |
| `compose-smoke.yml`, `kind-smoke.yml`, `local.yml` | 같음 |

- 패키지는 처음 발행하면 비공개([GitHub 문서](https://docs.github.com/en/packages/learn-github-packages/configuring-a-packages-access-control-and-visibility)). 저장소에 연결된 패키지는 그 저장소의 워크플로가 `GITHUB_TOKEN`으로 받을 수 있음([GitHub 문서](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry))
- 공개로 바꾸는 일은 조직 관리자가 패키지 설정 화면에서 한 번 함. 그 전까지 로컬 개발자와 사내 클러스터는 로그인 없이 받지 못하고 포크 PR의 위 잡은 실패할 수 있음. 공개로 바꾼 뒤 로그인 단계를 지움

### 문서

| 파일 | 변경 |
|---|---|
| `docs/design/temporal.md` | 권한 표 절 추가. 「서버는 Authorizer 없이 뜸」, 이미지 설명, 「mTLS」의 #34 문구, 「남는 위험」의 「역할을 아직 나누지 않음」, 경보 표, 「Web UI」의 Authorizer 문구 |
| `docs/design/tls.md` | 인증서 표에 역할. CN을 바꾸면 권한이 사라진다는 문구 |
| `docs/design/tasks/dp-umbrella.md`, `docs/design/tasks/dp-compose.md` | 서버 이미지 이름과 「Authorizer가 없다는 경고」 문구 |
| `docs/runbooks/temporal/alerts.md` | `TemporalRequestDenied` 확인 방법 |
| `README.md` | `temporal-server/`의 상태, 테스트 목록, 「Temporal에 Authorizer가 없어」 문구 |

- ADR-0005의 역할 목록에는 Codec Server가 있음. frontend에 접속하지 않아 주체를 두지 않는다는 것을 `docs/design/temporal.md`에 적음. ADR의 결정은 그대로

### 다른 작업과 겹치는 파일

| 파일 | 나누는 법 |
|---|---|
| `charts/bot-platform/values.schema.json`, `tests/render-same.sh` | #98은 `web`, #99는 `additionalEnv`, 이 작업은 위 「배포 설정」. 서로의 규칙을 고치지 않음 |
| `versions.yaml`, `values.yaml`, `compose/data.yaml`의 서버 이미지 | 이 작업이 이름과 태그 형식을 정함. #37은 그 뒤 `temporal-server/go.mod`, Dockerfile의 base, `platform.temporal`을 함께 올림 |
| `alerts/temporal.yaml`, 수집 목록 | 이 작업은 경보와 지표 하나만 더함. 기존 규칙은 그대로 |

## 테스트

### 안전장치마다 빼면 실패해야 하는 테스트

Go 테스트는 `temporal-server/`, 나머지는 `tests/temporal-authz.sh`의 함수.

| 안전장치 | 빼는 것 | 실패해야 하는 테스트 |
|---|---|---|
| 모르는 주체 거부 | `Decide`의 주체 검사, 또는 모르는 CN에 기본 역할을 줌 | `TestUnknownSubjectDenied`, `compose_unknown_subject_is_denied` |
| 모르는 API 거부 | 디스크립터 검사 | `TestUnknownAPIDenied`, `compose_unknown_api_is_denied` |
| 워커의 종료 요청 거부 | `worker` 목록에 `TerminateWorkflowExecution`을 더함 | `TestWorkerCannotTerminate`, `compose_worker_cannot_terminate` |
| 종료 옵션 거부 | 종료 옵션 검사, 또는 표의 한 줄 | `TestTerminatePolicyDenied`, `compose_child_policy_cannot_terminate` |
| 내부 큐와 내부 워크플로 거부 | 큐나 ID 검사, 또는 한 필드 | `TestInternalRefsAreInspected`, `TestInternalAccessDenied`, `TestScheduleCannotBeHijacked`, `compose_internal_access_is_denied` |
| 네임스페이스 제한 | 네임스페이스 검사 | `TestOtherNamespaceDenied`, `compose_other_namespace_is_denied` |
| 역할별 최소 권한 | 허용 목록에 메서드를 더하거나 뺌 | `TestPolicyMatchesDocument` |
| 새 API의 기본 거부 | `system-only.txt`의 한 줄 | `TestEveryAPIIsClassified` |
| 인증 없는 시작 거부 | 시작 검사의 한 줄 | `TestStartRefuses`의 해당 사례, `image_refuses_to_start_without_auth` |
| 동적 설정 고정 | 감싼 클라이언트, 또는 키 하나 | `TestPinnedDynamicConfig` |
| 거부 기록 | 카운터나 로그 | `TestDenialIsRecorded`, `compose_denial_is_recorded` |
| 이미지 고정 | `validate.yaml`의 저장소 검사, `compose/data.yaml`의 이미지 | `static_other_server_image_is_rejected`, `static_compose_cannot_bypass` |
| 설정 우회 거부 | 스키마의 해당 줄 | `static_bypass_values_are_rejected` |
| 이미지와 소스 일치 | `temporal-server/`만 고치고 태그를 두거나, 다른 소스로 발행 | `image_matches_source` |

- `TestPolicyMatchesDocument`는 `docs/design/temporal.md`의 권한 표와 코드의 허용 목록을 비교. 코드만 넓히는 변경이 문서 검토를 거치게 함

### Go 테스트가 보는 것

| 테스트 | 내용 |
|---|---|
| `TestUnknownSubjectDenied` | 빈 CN, 없는 CN, 대소문자가 다른 CN, `bot-worker.example`, nil `Claims`, 형식이 다른 `Extensions` |
| `TestUnknownAPIDenied` | 모든 역할(`system` 포함)로 없는 메서드, 없는 서비스, 리플렉션, `Health/Watch` |
| `TestWorkerCannotTerminate` | 종료, 취소, 삭제, 리셋, 일괄 작업, 시작, 신호 |
| `TestTerminatePolicyDenied` | 종료 옵션 표의 모든 칸, 여러 명령 가운데 하나만 해당하는 경우, nil과 다른 타입의 요청. 옵션이 없으면 허용 |
| `TestInternalRefsAreInspected` | `dispatcher`와 `worker`의 모든 API에서 디스크립터에 있는 큐 이름과 워크플로 ID 필드마다 내부 이름을 넣으면 거부, 봇의 이름이면 허용. 서버를 올려 새 필드가 생기면 실패함 |
| `TestInternalAccessDenied` | 지어낸 토큰, 읽지 못한 요청, Nexus 시스템 엔드포인트, 역할별 허용 |
| `TestScheduleCannotBeHijacked` | `temporaltest` 서버에서 워커의 `patch`·`update` 신호, 내부 큐 폴링, 기록 조회가 거부되고 스케줄의 실행은 `Running`. 시스템 워커의 폴링과 봇 사이의 신호는 됨 |
| `TestOtherNamespaceDenied` | 다른 네임스페이스와 빈 네임스페이스. `operator`는 허용 |
| `TestDispatcherAndWorkerRun` | `temporaltest` 서버에 이 Authorizer를 넣고 시작, 폴링, 버전 지정 배치, 스케줄이 끝까지 돎 |
| `TestSystemPrincipal` | `system`의 `Principal` |
| `TestDenialIsRecorded` | 카운터의 라벨, 로그 필드, 요청 본문이 로그에 없음, 시작 직후 모든 조합이 0 |
| `TestStartRefuses` | 시작 검사 표의 모든 줄과 저장소의 정상 설정 |
| `TestPinnedDynamicConfig` | 고정한 키를 파일에 넣어도 기본값, 다른 키의 변경 알림은 전달 |
| `TestEveryAPIIsClassified` | 디스크립터의 메서드가 허용 목록이나 `system-only.txt`에 있음. 두 곳 모두에 있거나 디스크립터에 없는 이름도 실패 |

### `tests/temporal-authz.sh`가 보는 것

인자 없이 부르면 전부, `static`은 컨테이너가 필요 없는 것만.

- `static_*`: 위 표의 세 함수. 거부될 값마다 종료 코드와 오류 문구를 함께 봄
- `image_matches_source`: 태그의 트리 해시와 현재 `temporal-server/`의 해시, amd64와 arm64 실행 파일의 sha256. 도구 사슬은 `go.mod`의 버전으로 맞춤
- `image_refuses_to_start_without_auth`: 고정한 이미지를 `TEMPORAL_ALLOW_NO_AUTH=true`, `authorizer: default`로 각각 띄워 종료 코드 1과 이유
- `compose_*`: 전용 프로젝트 이름으로 `temporal-pg`와 Temporal을 띄우고 실제 mTLS로 접속
  - `compose_worker_cannot_terminate`: 디스패처 인증서로 시작한 실행을 워커 인증서로 종료. `PermissionDenied`이고 실행은 `Running`
  - `compose_operator_can_terminate`: 같은 실행을 `temporal-web` 인증서로 종료하면 `Terminated`. 앞 테스트가 서버 고장으로 통과하는 것을 막음
  - `compose_child_policy_cannot_terminate`: 워커의 자식 워크플로가 `TERMINATE_IF_RUNNING`을 써도 대상이 `Running`
  - `compose_internal_access_is_denied`: 워커의 워크플로가 스케줄 워크플로에 보내는 신호와 내부 큐 폴링이 `PermissionDenied`. 다른 봇 실행으로 가는 신호는 됨
  - `compose_unknown_subject_is_denied`: 스택의 CA로 CN `stranger` 인증서를 만들어 접속. TLS는 통과하고 요청은 `PermissionDenied`
  - `compose_unknown_api_is_denied`: 워커 인증서로 gRPC 리플렉션 스트림을 열면 거부. 서버 1.33.0은 스트림의 거부를 `Unknown`과 `Request unauthorized.`로 냄
  - `compose_other_namespace_is_denied`: 워커 인증서로 `ontology`를 폴링
  - `compose_denial_is_recorded`: 앞의 거부가 지표와 로그에 있음
  - `compose_streaming_stays_authorized`: 동적 설정 파일에 `system.disableStreamingAuthorizer: true`를 넣고 다시 띄워도 리플렉션이 거부됨
- 컨테이너를 쓰는 구간은 공용 잠금 규칙을 따름. 건너뛴 테스트가 있으면 실패로 끝냄

## 검증 명령

```sh
helm lint charts/bot-platform
cd temporal-server && go test -race ./... && ../tests/temporal-authz.sh
```

구현 PR은 영향을 받는 기존 테스트도 돌림.

```sh
tests/schema.sh
tests/render-same.sh
tests/temporal.sh
tests/temporal-mtls.sh
tests/temporal-monitor.sh
git ls-files -z '*.md' | xargs -0 tests/doc-links.sh
```

## 배포와 되돌리기

- 서버를 바꾸기 전에 워커와 디스패처가 각자의 인증서를 쓰는지 먼저 확인. 한 인증서를 나눠 쓰던 프로세스는 새 서버에서 거부됨
- DB 스키마와 서버 버전이 같아 이미지만 바뀜. 진행 중인 실행은 그대로 이어짐
- 문제가 생기면 이전 `temporal-server` 이미지로 되돌리거나 권한 표를 고친 이미지를 배포. 공식 이미지로 되돌리는 값은 렌더링에서 거부됨
- 사내 배포 금지는 구현 PR이 병합되고 패키지를 받을 수 있게 된 뒤 풀림

## 남는 위험

- 공통 CA가 다른 곳에 같은 CN을 서명하면 그 권한을 얻음. 사내 CA를 쓸 때 이 CN들의 발급을 제한해야 함
- `temporal-frontend` 인증서는 서버 인증서와 `admin` 주체를 겸함. frontend 파드의 키가 새면 `admin` 권한도 샘
- `temporal-worker` 인증서는 `system` 권한. 네 서버 파드와 시험용 스택 밖에 두지 않음
- 워커는 워크플로 명령으로 같은 네임스페이스의 다른 봇 실행에 취소와 신호를 보낼 수 있음. 이 명령을 쓰는 워크플로가 정상이라 막지 않음. 서버 자신의 워크플로로 가는 것은 거부
- 봇의 큐는 나누지 않음. 워커 인증서로 `bot-runtime`에 있는 봇의 큐를 모두 폴링할 수 있음
- 시스템 워커의 sticky 큐 이름을 다른 길로 알아낸 워커는 스케줄의 작업을 가져가 늦출 수 있음([자세히](../temporal.md#권한의-남는-위험))
- Web UI에 로그인이 없어 UI에 닿는 사람은 모두 `operator`. 접속은 지금처럼 port-forward로만

## 구현하면서 확인한 것

- 실제 mTLS 접속에서의 판정: `tests/temporal-authz.sh`의 거부 이유 일곱 가지와, `tests/temporal.sh`·`tests/temporal-mtls.sh`의 정상 흐름
- Web UI 2.61.0: 네임스페이스, 실행 목록과 상세, 스케줄, 일괄 작업, 큐, 워커, 활동, 보관, Nexus 화면을 여는 동안 `temporal-web`의 거부 0건. 진행 중인 실행의 이벤트 기록 화면은 요청까지만 보고 그려진 화면은 보지 못함. UI의 실행 시작 요청은 `api_not_allowed`로 거부됨(Compose, 2026-12-25)
- `temporal operator cluster describe`: `temporal-frontend`와 `temporal-web` 인증서로 성공
- macOS와 Linux에서 빌드한 실행 파일의 sha256이 amd64, arm64 모두 같음
- 저장소에 연결된 패키지는 이 저장소의 워크플로가 `GITHUB_TOKEN`의 `packages: read`로 받음
