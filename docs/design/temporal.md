# Temporal 구성

쿠버네티스는 네 서비스를 나눠 띄우고 Compose는 한 프로세스에 모두 띄움. 서버 이미지, shard 수, 네임스페이스, 저장소는 같음. 이슈 #32. 직접 운영하기로 한 이유와 버전 정책은 [ADR-0005](../decisions/0005-temporal-자체-운영.md).

| | 사내 쿠버네티스 | 로컬 쿠버네티스 | Compose(사내·로컬) |
|---|---|---|---|
| frontend, history, matching, worker | 파드 각 3개 | 파드 각 1개 | 컨테이너 1개에 넷 모두 |
| Web UI | 파드 2개 | 파드 1개 | 컨테이너 1개 |
| 스키마 | Job | Job | 일회성 서비스 `temporal-schema` |
| 네임스페이스 | Job | Job | 일회성 서비스 `temporal-namespaces` |
| `temporal-pg` | 3인스턴스, `max_connections` 300 | 1인스턴스, 300 | 1인스턴스, 100 |

- 서버 이미지는 공식 이미지에 [주체별 권한 검사](#권한)를 넣은 `ghcr.io/bot-loop/temporal-server`, 스키마와 CLI는 `temporalio/admin-tools`. 다른 서버 이미지는 `templates/temporal/validate.yaml`이 렌더링에서 거부함. 시작할 때 스키마를 함께 만드는 개발용 `auto-setup` 이미지도 어느 자리에서나 거부함
- `numHistoryShards`는 512. 만든 뒤 바꿀 수 없어 `values.schema.json`이 다른 값을 거부함. 서버는 설정과 DB에 기록된 값이 다르면 DB의 값을 씀

## 노드 하나를 비울 때

- 다섯 구성요소(네 서비스와 web)마다 PodDisruptionBudget `maxUnavailable: 1`. 노드를 비우거나 노드 그룹을 교체할 때 서비스마다 한 파드씩만 나감
  - `minAvailable`은 쓰지 않음. 로컬은 파드가 하나라 `minAvailable: 1`이면 노드를 비울 수 없음
  - 노드가 갑자기 죽는 것은 PDB가 막지 못함. 그때는 아래 분산이 피해를 서비스당 한 파드로 줄임
- 노드 분산은 `kubernetes.io/hostname` 기준 `maxSkew: 1`, `DoNotSchedule`. 노드가 셋이면 서비스마다 한 노드에 하나씩 뜸
- `nodeTaintsPolicy: Honor`로 파드가 갈 수 없는 노드를 계산에서 뺌. 비운 노드에 자동으로 붙는 `unschedulable` 테인트도 여기에 들어감. 기본값 `Ignore`면 그 노드를 파드 0개로 세어, 내보낸 파드가 남은 노드에 뜨지 못함
  - 대가: 노드를 되돌린 뒤에도 파드 둘이 한 노드에 남음. 점검이 끝나면 `kubectl -n bot-platform rollout restart deployment -l app.kubernetes.io/name=temporal`로 다시 나눔

### 노드 비우기 측정

`tests/temporal.sh kind`가 PR마다 CI에서 잼. 워커 노드 하나를 `kubectl drain`으로 비우는 동안 쉬지 않는 워크플로 넷과 1초마다 새로 시작하는 짧은 워크플로를 돌리고 흐름마다 완료 사이의 가장 긴 공백을 잼. 공백이나 새 워크플로의 지연이 60초를 넘거나 끝나지 않은 실행이 하나라도 있으면 테스트가 실패함.

2026-12-25의 [실행](https://github.com/bot-loop/bot-deploy/actions/runs/51713108612). 쉬지 않는 워크플로 칸은 넷 가운데 가장 긴 값.

| 비운 노드 | 비우는 데 | 쉬지 않는 워크플로의 공백 | 새 워크플로의 완료 사이 공백 | 새 워크플로의 가장 긴 지연 | 다시 보낸 시작 요청 |
|---|---|---|---|---|---|
| `temporal-pg` 대기 서버가 있는 노드 | 4.0초 | 11.5초 | 4.0초 | 3.1초 | 0번 |
| `temporal-pg` 주 서버가 있는 노드 | 23.8초 | 18.6초 | 17.9초 | 17.0초 | 3번 |

- 시작한 새 워크플로 167건이 모두 끝남. 앞선 실행 둘([1](https://github.com/bot-loop/bot-deploy/actions/runs/51708365540), [2](https://github.com/bot-loop/bot-deploy/actions/runs/51710522570))의 가장 긴 공백은 대기 노드 13.3초와 5.7초, 주 노드 24.4초
- 주 서버가 있는 노드를 비우면 CNPG가 주 서버를 옮기는 동안 Temporal도 쓰지 못함. 진행하던 워크플로는 저절로 이어지지만 새 시작 요청은 SDK의 제한 시간 10초를 넘겨 `context deadline exceeded`로 실패할 수 있음. 위 두 번째 실행에서 7건이 실패함
  - 부르는 쪽은 정한 워크플로 ID와 `REJECT_DUPLICATE`로 다시 보내야 함. 앞 요청이 이미 시작했으면 같은 실행을 돌려받음. 시험 클라이언트가 이 방식임
- 조건: GitHub Actions 러너의 kind, 쿠버네티스 1.37.0, 워커 3대, 사내 레플리카 수에 자원과 디스크만 줄임. 실제 부하와 사내 스토리지에서는 달라짐
- 서비스마다 파드 둘을 잇달아 축출하면 두 번째는 PDB가 거부하는 것도 같은 테스트가 확인

## 자원

사내 값은 [값 계약](tasks/dp-values.md)의 표. web, admin-tools, 스키마와 네임스페이스 Job은 두 대상이 같아 `charts/bot-platform/values.yaml`에 둠.

- 모든 컨테이너에 CPU·메모리 요청과 메모리 상한이 있음. 없으면 `tests/temporal.sh`가 실패함
- 쿠버네티스에는 CPU 상한을 두지 않음. 다른 구성요소와 같은 [값 계약](tasks/dp-values.md)의 규칙. 상한에 걸린 파드는 노드의 CPU가 남아도 느려짐
- 요청량은 부하로 잰 값이 아닌 [인프라 산정](infra-sizing.md)의 추정. 사내 서버에서 부하 테스트를 돌린 뒤 고침

## DB 연결

Temporal은 [연결 풀](postgres.md#연결-풀)을 거치지 않고 `temporal-pg`에 바로 붙음. 파드마다 두 저장소에 따로 풀을 엶.

| | 파드 | 파드당 연결(기록 + 조회) | 최대 | `max_connections` |
|---|---|---|---|---|
| 사내 쿠버네티스 | 12 | 10 + 5 | 180 | 300 |
| 사내, 배포하는 동안(서비스마다 하나씩 더) | 16 | 10 + 5 | 240 | 300 |
| Compose | 네 서비스를 한 프로세스에 | 서비스마다 10 + 10 | 80 | 100 |

- 상한이 없으면 부하가 커질 때 연결을 다 써서 `too many clients already`가 남([Temporal 구성 시제품](tasks/dp-compose.md#temporal))
- 남는 60개는 스키마 작업, 관리 접속, 지표 수집, 백업의 몫. `tests/temporal.sh`가 레플리카 수나 상한을 바꿔도 20개 넘게 남는지 계산함
- 이미 떠 있는 클러스터에서 `max_connections`를 바꾸면 CNPG가 인스턴스를 차례로 재시작함
- 10과 5는 계산값. 사내 부하에서 커넥션 대기가 보이면 `loadtest/temporal/persistence/`로 다시 정함

## 네임스페이스

| 네임스페이스 | 닫힌 실행 보관 | 쓰는 곳 |
|---|---|---|
| `bot-runtime` | 30일 | 봇 런타임 |
| `ontology` | 30일 | 온톨로지 서비스 |

- 배포할 때마다 작업이 돌지만 없는 네임스페이스만 만들고 있는 것은 그대로 둠. 손으로 바꾼 보관 기간이 배포로 되돌아가지 않음
- 보관 기간을 바꾸려면 `values.yaml`과 `compose/data.yaml`을 함께 고친 뒤 `temporal operator namespace update -n <이름> --retention <기간>`을 직접 실행함. 줄이면 지난 실행은 다시 볼 수 없음
- 더할 때도 두 파일을 함께 고침. 목록이 다르면 `tests/temporal.sh`가 실패함

## mTLS

이슈 #33. 인증서의 이름과 발급은 [TLS 인증서](tls.md).

| 구간 | 포트 | 서버가 내는 인증서 | 접속하는 쪽이 내는 인증서 | 두 인증서의 CA |
|---|---|---|---|---|
| 클라이언트 → frontend | 7233, 7243 | `temporal-frontend-tls` | `bot-dispatcher-tls`, `bot-worker-tls`, `temporal-web-tls`. admin-tools와 네임스페이스 작업은 `temporal-frontend-tls`, Temporal의 worker 서비스는 `temporal-worker-tls` | 공통 CA |
| 서비스 사이의 gRPC | 7234, 7235 | `temporal-internode-tls` | `temporal-internode-tls` | internode 전용 CA |
| 멤버십 | 6933, 6934, 6935, 6939 | `temporal-internode-tls` | `temporal-internode-tls` | internode 전용 CA |

- 표의 포트는 모두 클라이언트 인증서를 요구함. 인증서가 없거나 다른 CA가 서명했으면 TLS 악수에서 끊음. 값 파일로 끄는 길은 `values.schema.json`이 막음
- 전용 CA가 서명하는 인증서는 `temporal-internode-tls` 하나. 봇과 Web UI의 인증서로 history와 matching에 직접 접속하면 TLS 악수에서 끊김. 그 접속이 되면 frontend에서 하는 [권한 검사](#권한)를 거치지 않음
  - 쿠버네티스는 차트가 만든 자체 서명 CA `temporal-internode-ca`(5년)와 같은 이름의 `Issuer`. `tls.clusterIssuer`를 쓰지 않음. Compose는 `certs.sh`가 만드는 `<디렉터리>/temporal-internode-ca.crt`와 `.key`. 사내 CA를 줘도 internode는 이 CA가 서명함
  - 어느 인증서가 전용 CA를 쓰는지는 `values.yaml`의 `tls.certificates.<이름>.ca`가 정하고, 스키마가 `temporal-internode-tls`에만 허용함
- Temporal의 worker 서비스는 공통 CA가 서명한 `temporal-worker-tls`(CN `temporal-worker`)로 frontend에 접속함(`global.tls.systemWorker`). history가 frontend를 부를 때도 같은 인증서를 씀
  - frontend의 `clientCaFiles`에 internode CA를 더하는 안은 쓰지 않음. frontend가 믿는 CA가 둘이 되고, 서비스 사이의 인증서가 frontend에도 통함
  - CN `temporal-worker`는 역할 `system`([권한](#권한))
- 멤버십 포트는 Temporal의 기본값이 평문. 동적 설정 `system.enableRingpopTLS`로 켬. 시작할 때만 읽고, 켠 파드와 끈 파드는 서로 접속하지 못함. 평문으로 이미 떠 있는 클러스터에 적용할 때는 서버를 모두 멈춘 뒤 띄워야 함
- 쿠버네티스와 Compose가 같은 설정을 씀. 다른 것은 발급하는 쪽뿐

### 인증서 교체

| | 쿠버네티스 | Compose |
|---|---|---|
| 발급 | cert-manager가 만료 30일 전에 | `compose/tls/certs.sh issue <디렉터리>`가 남은 기간 30일 미만인 것을. 서버의 cron이나 systemd 타이머로 하루 한 번 root가 실행 |
| 서버가 보는 파일 | kubelet이 Secret 볼륨을 갱신. 1분 남짓 | 같은 파일에 덮어써 바로 보임 |
| 서버 | 5분마다 다시 읽음(`refreshInterval`) | 같음 |

- 새 접속부터 새 인증서를 쓰고 이미 맺은 접속은 끊지 않음. 서버를 다시 시작하지 않음
- 파일을 바꾸는 도중에 읽어 키와 인증서가 어긋나면 쓰던 것을 그대로 쓰고 다음 간격에 다시 읽음
- `refreshInterval`이 없으면 서버는 시작할 때 읽은 인증서를 만료될 때까지 씀. 스키마가 빈 값과 `0`을 거부함
- Web UI는 접속할 때마다 인증서 파일을 확인함(ui 2.61.0 소스 확인)
- 디스패처와 워커는 접속할 때마다 파일을 읽어야 함. Go의 `tls.Config`에 `Certificates` 대신 `GetClientCertificate`를 씀. 시작할 때 한 번만 읽으면 맺은 접속은 이어지지만 만료 뒤의 재접속이 실패함
- 서버가 접속하는 쪽으로 쓰는 CA 목록은 시작할 때만 읽음(server 1.33.0 소스 확인). 키가 다른 CA로 바꾸면 재시작이 필요하고, 옛 CA와 새 CA를 함께 믿는 기간을 두는 구성은 없어 그동안 접속이 끊김

| CA | 쿠버네티스 | Compose |
|---|---|---|
| 공통 | 발급자가 정함 | 새 CA와 키를 주고 `certs.sh issue`. internode 인증서는 그대로 |
| internode 전용 | cert-manager가 만료 180일 전에 같은 키로 갱신. 옛 CA를 읽어 둔 서버도 새 CA가 서명한 인증서를 검증하므로 접속이 이어짐. 180일 안에 서버를 한 번 다시 띄움 | 만료(5년) 전에 `temporal-internode-ca.crt`와 `.key`를 지우고 `certs.sh issue`, `temporal` 재시작 |

### 만료 경보

| 경보 | 조건 | 등급 | 대상 |
|---|---|---|---|
| `TemporalCertificateExpiresWithin14Days` | 서버가 읽어 둔 인증서나 CA의 만료까지 14일 미만, 1시간 | 티켓 | 둘 다 |
| `TemporalCertificateExpired` | 만료된 것이 있음, 1분 | 호출 | 둘 다 |
| `TemporalCertificateMetricsMissing` | 만료 지표 없음, 15분 | 티켓 | 둘 다 |
| `CertificateExpiresWithin14Days` | cert-manager가 아는 모든 인증서와 internode 전용 CA, 1시간 | 티켓 | 쿠버네티스 |

- 앞의 셋은 서버의 지표 `certificates_expiring`, `certificates_expired`를 봄. 서버는 internode, frontend, worker 인증서와 두 CA를 셈. 발급은 됐는데 서버가 읽지 못한 경우도 걸림. 규칙은 `alerts/temporal-tls.yaml`, 받은 뒤의 절차는 [런북](../runbooks/temporal/certificate-expiry.md)
- 클라이언트 인증서는 서버의 지표에 없음. 쿠버네티스는 네 번째 규칙이 봄. Compose는 `certs.sh issue`가 서버 인증서와 함께 발급하므로 그 실행이 멈추면 앞의 셋이 울림
- cert-manager는 네임스페이스 `cert-manager`에 같은 이름으로 설치한 것을 읽음(`charts/cert-manager-values.yaml`)

### 교체 측정

`tests/temporal-mtls.sh`로 잼(2026-12-25, [CI 실행](https://github.com/bot-loop/bot-deploy/actions/runs/51764965799)). 1초마다 진행하는 워크플로 넷과 1초마다 새로 시작하는 워크플로를 돌리는 채로 internode, frontend, worker, 클라이언트 인증서를 모두 바꿈.

| 환경 | 잰 시간 | 가장 긴 공백 | 새 워크플로의 완료 사이 | 실패 | 서버 재시작 |
|---|---|---|---|---|---|
| kind, 서버 파드 12개, 첫 교체 | 67초 | 1.8초 | 2.5초 | 0 | 0 |
| 같음, 두 번째 교체. 직전에 internode 전용 CA를 갱신 | 72초 | 1.3초 | 1.4초 | 0 | 0 |
| Compose, 서버 1개 | 24초 | 1.1초 | 1.2초 | 0 | 0 |

- 다시 읽는 간격은 시험에서만 3초. 새 인증서를 읽기까지의 시간만 달라지고 읽은 뒤의 동작은 같음
- 교체 뒤 history, matching, worker 파드를 하나씩 지워도 새 파드가 새 인증서로 들어오고 워크플로가 이어짐
- kind의 Postgres는 CNPG가 아니라 파드 하나. 서버의 레플리카와 mTLS 설정은 사내 값 그대로

### 남는 위험

- 공통 CA가 다른 곳에 같은 CN을 서명하면 그 주체의 권한을 얻음. 사내 CA를 쓸 때 [권한](#권한) 표의 CN은 이 플랫폼에만 발급하게 해야 함
- internode 포트는 CA만 봄. `temporal-internode-tls`의 키나 전용 CA의 키를 읽은 쪽은 history와 matching에 직접 접속할 수 있음. CA 키는 쿠버네티스에서는 네임스페이스의 Secret `temporal-internode-ca`, Compose에서는 인증서 디렉터리의 `temporal-internode-ca.key`에 있음
- cert-manager가 internode 전용 CA를 갱신한 뒤 180일 동안 서버를 한 번도 다시 띄우지 않으면 서비스 사이의 새 접속이 실패함. 만료 지표는 파일에서 다시 읽은 CA를 세므로 이 상태를 알리지 못함
- Codec Server는 frontend에 접속하지 않아 인증서를 만들지 않음([bot-runtime의 구현](https://github.com/bot-loop/bot-runtime/blob/main/cmd/codec-server/main.go) 확인). 접속이 생기면 `tls.certificates`에 더함

## 권한

이슈 #34. frontend가 클라이언트 인증서의 CN으로 역할을 정하고, 아래 표에 없는 요청은 모두 거부함. 결정과 이유는 [계약](tasks/dp-tp-authz.md), 코드는 `temporal-server/authz`.

- 표는 서버 이미지 안에 있음. 바꾸려면 코드, 이 절, 이미지를 한 PR에서 고침. 코드와 이 절이 다르면 `TestPolicyMatchesDocument`가 실패함
- 권한 검사를 끄거나 다른 것으로 바꾸는 설정(`TEMPORAL_ALLOW_NO_AUTH`, `global.authorization`, `internal-frontend`, frontend의 클라이언트 인증 해제)이 있으면 서버가 시작하지 않음. 값 파일로 주면 렌더링에서 먼저 거부함
- 재시작 없이 검사를 비껴가게 하는 동적 설정 네 개는 파일에 적어도 서버가 기본값을 씀([목록](tasks/dp-tp-authz.md#동적-설정))

### 주체

| CN | 역할 | 네임스페이스 | 쓰는 곳 |
|---|---|---|---|
| `bot-dispatcher` | `dispatcher` | `bot-runtime` | 디스패처. 실행 시작, 취소, 스케줄 |
| `bot-worker` | `worker` | `bot-runtime` | 워커와 발행기. 작업 폴링과 응답 |
| `temporal-web` | `operator` | 모두 | Web UI. 조회와 종료 |
| `temporal-frontend` | `admin` | 모두 | admin-tools 파드, 네임스페이스 작업, 런북의 CLI |
| `temporal-worker` | `system` | 모두 | 서버 자신의 시스템 워커 |

- Codec Server는 frontend에 접속하지 않아 주체가 없음
- 주체를 더하는 순서는 [계약](tasks/dp-tp-authz.md#주체를-더할-때). 서버를 먼저, 새 서비스를 나중에 배포함

### 역할별 API

앞에 서비스를 적지 않은 이름은 `temporal.api.workflowservice.v1.WorkflowService`의 메서드.

#### 공통

아는 주체 모두에게 허용

- 상태와 버전: `/grpc.health.v1.Health/Check`, `GetSystemInfo`

#### dispatcher

- 실행: `StartWorkflowExecution`, `RequestCancelWorkflowExecution`, `ListWorkflowExecutions`, `GetWorkflowExecutionHistory`
- 스케줄: `CreateSchedule`, `DescribeSchedule`, `UpdateSchedule`, `ListSchedules`, `DeleteSchedule`
- 큐 `dispatcher`의 활동 워커: `DescribeNamespace`, `PollActivityTaskQueue`, `RecordActivityTaskHeartbeat`, `RespondActivityTaskCompleted`, `RespondActivityTaskFailed`, `RespondActivityTaskCanceled`, `RecordWorkerHeartbeat`, `ShutdownWorker`

#### worker

- 워크플로 작업: `PollWorkflowTaskQueue`, `RespondWorkflowTaskCompleted`, `RespondWorkflowTaskFailed`, `RespondQueryTaskCompleted`, `ResetStickyTaskQueue`, `GetWorkflowExecutionHistory`
- 활동 작업: `PollActivityTaskQueue`, `RecordActivityTaskHeartbeat`, `RespondActivityTaskCompleted`, `RespondActivityTaskFailed`, `RespondActivityTaskCanceled`
- 워커 상태: `DescribeNamespace`, `RecordWorkerHeartbeat`, `ShutdownWorker`
- 없는 것: 시작, 종료, 취소, 신호, 조회 목록, 작업 토큰 없이 응답하는 `*ById`

#### operator

- 종료와 취소: `TerminateWorkflowExecution`, `RequestCancelWorkflowExecution`
- 실행 조회: `DescribeWorkflowExecution`, `GetWorkflowExecutionHistory`, `GetWorkflowExecutionHistoryReverse`, `ListWorkflowExecutions`, `ListOpenWorkflowExecutions`, `ListClosedWorkflowExecutions`, `ListArchivedWorkflowExecutions`, `ScanWorkflowExecutions`, `CountWorkflowExecutions`, `QueryWorkflow`, `PollWorkflowExecutionUpdate`, `PollWorkflowExecutionTimeSkipping`
- 활동과 Nexus 작업 조회: `CountActivityExecutions`, `DescribeActivityExecution`, `ListActivityExecutions`, `PollActivityExecution`, `CountNexusOperationExecutions`, `DescribeNexusOperationExecution`, `ListNexusOperationExecutions`, `PollNexusOperationExecution`
- 스케줄과 일괄 작업 조회: `DescribeSchedule`, `ListSchedules`, `CountSchedules`, `ListScheduleMatchingTimes`, `DescribeBatchOperation`, `ListBatchOperations`
- 큐와 워커 조회: `DescribeTaskQueue`, `ListTaskQueuePartitions`, `ListWorkers`, `CountWorkers`, `DescribeWorker`, `FetchWorkerConfig`, `GetWorkerBuildIdCompatibility`, `GetWorkerVersioningRules`, `GetWorkerTaskReachability`, `DescribeDeployment`, `ListDeployments`, `GetDeploymentReachability`, `GetCurrentDeployment`, `DescribeWorkerDeployment`, `DescribeWorkerDeploymentVersion`, `ListWorkerDeployments`
- 클러스터 조회: `DescribeNamespace`, `ListNamespaces`, `GetClusterInfo`, `GetSearchAttributes`, `DescribeWorkflowRule`, `ListWorkflowRules`
- OperatorService: `ListSearchAttributes`, `ListClusters`, `ListNexusEndpoints`, `GetNexusEndpoint`
- 없는 것: 시작, 신호, 리셋, 삭제, 일괄 작업, 스케줄 변경. UI의 해당 버튼은 권한 오류를 냄

#### admin

`operator`의 전부와 아래

- 네임스페이스: `RegisterNamespace`, `UpdateNamespace`
- 실행 복구: `SignalWorkflowExecution`, `ResetWorkflowExecution`, `DeleteWorkflowExecution`, `StartBatchOperation`, `StopBatchOperation`, `PauseWorkflowExecution`, `UnpauseWorkflowExecution`, `UpdateWorkflowExecutionOptions`, `PauseActivity`, `UnpauseActivity`, `ResetActivity`, `UpdateActivityOptions`
- 스케줄: `PatchSchedule`, `UpdateSchedule`, `DeleteSchedule`
- 워커 배치 버전: `SetWorkerDeploymentCurrentVersion`, `SetWorkerDeploymentRampingVersion`, `DeleteWorkerDeployment`, `DeleteWorkerDeploymentVersion`
- 큐: `UpdateTaskQueueConfig`
- OperatorService: `DeleteNamespace`, `AddSearchAttributes`, `RemoveSearchAttributes`
- 없는 것: AdminService 전부. `tdbg`가 필요해지면 그 메서드를 표에 더하는 PR을 만듦

#### system

frontend의 API 전부. 이 역할만 부를 수 있는 API의 이름은 `temporal-server/authz/testdata/system-only.txt`에 있음. 서버를 올려 새 API가 생기면 이 파일이나 위 목록에 넣기 전까지 `TestEveryAPIIsClassified`가 실패함

### 종료를 일으키는 옵션

종료 API가 없는 `dispatcher`와 `worker`는 다른 실행을 종료하는 옵션도 쓸 수 없음. 아래 값이 든 요청은 통째로 거부함.

| 요청 | 거부하는 값 |
|---|---|
| 실행 시작 | `workflow_id_reuse_policy = TERMINATE_IF_RUNNING`, `workflow_id_conflict_policy = TERMINATE_EXISTING` |
| 스케줄 생성과 변경 | `overlap_policy = TERMINATE_OTHER`, 시작할 실행의 `workflow_id_reuse_policy = TERMINATE_IF_RUNNING` |
| 워크플로 작업 완료 | 자식 워크플로의 `workflow_id_reuse_policy = TERMINATE_IF_RUNNING` |

- 워크플로 코드가 이 옵션을 쓰면 그 작업의 응답이 거부되고 부모 실행은 재시도를 되풀이함. 코드를 고쳐 배포해야 풀림
- 부모가 끝날 때 자기 자식을 종료하는 `parent_close_policy`는 막지 않음

### 서버 자신의 큐와 워크플로

스케줄은 서버 자신의 워크플로 `temporal-sys-scheduler:<스케줄 ID>`가 `bot-runtime`의 큐 `temporal-sys-per-ns-tq`에서 돌림. 이 워크플로에 보내는 `patch`, `update` 신호는 스케줄 변경과 같아, 막지 않으면 종료 권한 없이 돌던 실행을 종료할 수 있음. `temporal-sys-`로 시작하는 이름을 아래처럼 거부함.

| 보는 것 | 자리 | 거부하는 역할 | 이유 |
|---|---|---|---|
| 큐 이름. sticky 큐의 `normal_name`도 봄 | 폴링, 워커 종료와 하트비트, 실행 시작(완료 콜백 포함), 스케줄 생성과 변경, 워크플로 작업 완료의 활동·자식·이어하기 명령과 sticky 속성, 조회 작업의 토큰 | `system`이 아닌 모두 | `internal_task_queue` |
| 대상 워크플로 ID | 실행 시작과 취소, 기록 조회, `ResetStickyTaskQueue`, 스케줄이 시작할 실행, 워크플로 작업 완료의 신호·취소·자식 시작 명령, 작업 토큰 | `dispatcher`, `worker` | `internal_workflow` |

- 작업 토큰은 서명이 없어 부르는 쪽이 만들 수 있음. 안에 적힌 워크플로 ID를 봄
- 기록 조회를 막는 이유는 시스템 워커의 sticky 큐 이름. 서버는 그 이름만 맞으면 `normal_name`이 달라도 스케줄의 작업을 줌
- Nexus 엔드포인트 `__temporal_system`을 부르는 명령은 거부함. 서버가 대신 신호를 보내는 기능이고 대상이 직렬화된 입력 안에 있음. 서버의 기본 설정에서는 꺼져 있음
- 요청이나 토큰을 읽지 못하면 `internal_workflow`로 거부함
- 봇 워크플로 사이의 신호와 취소, 디스패처의 스케줄 API는 그대로 됨

### 거부 기록

- 부르는 쪽은 `PermissionDenied`와 `Request unauthorized.`만 받음. 스트림 요청은 서버 1.33.0이 코드를 바꾸지 않아 `Unknown`에 같은 문구. 이유는 서버에만 남음
- 지표 `authz_denied_requests`: 라벨 `role`, `reason`. 이유는 `unknown_subject`, `unknown_api`, `api_not_allowed`, `namespace_not_allowed`, `terminate_policy`, `internal_task_queue`, `internal_workflow`
- 로그: Warn `Temporal API 요청 거부`에 `subject`, `role`, `api`, `namespace`, `reason`. 요청 본문은 남기지 않음. 초당 10줄까지이고 넘친 거부도 지표에는 들어감
- 경보 `TemporalRequestDenied`가 한 건이라도 울림. 볼 곳은 [절차](../runbooks/temporal/alerts.md#temporalrequestdenied)

### 서버 이미지

- 태그는 `<Temporal 버전>-<temporal-server/의 트리 해시 앞 12자>`. 브랜치에 push하면 `.github/workflows/temporal-server-image.yml`이 발행하고 실행 요약에 다이제스트를 남김. 다음 커밋에서 `versions.yaml`, `charts/bot-platform/values.yaml`, `compose/data.yaml`에 적음
- 배포가 믿는 것은 다이제스트. `tests/temporal-authz.sh`가 이미지 안의 실행 파일을 소스에서 다시 빌드한 것과 비교함
- 패키지를 공개로 바꾸기 전에는 `docker login ghcr.io`를 한 곳에서만 받을 수 있음. 사내 클러스터에는 그 뒤에 배포함

### 권한의 남는 위험

- `temporal-frontend` 인증서는 서버 인증서와 `admin` 주체를 겸함. frontend 파드의 키가 새면 `admin` 권한도 샘
- `temporal-worker` 인증서는 `system` 권한. 서버 파드와 시험용 스택 밖에 두지 않음
- 워커는 워크플로 명령으로 같은 네임스페이스의 다른 봇 실행에 취소와 신호를 보낼 수 있음. 스케줄 워크플로로 가는 신호는 [거부함](#서버-자신의-큐와-워크플로). 허용하면 스케줄이 돌리던 실행의 종료로 이어짐
- 봇의 큐는 나누지 않음. 워커 인증서로 `bot-runtime`에 있는 봇의 큐를 모두 폴링하고, 다른 봇 실행의 작업 토큰을 만들어 응답할 수 있음
- 시스템 워커의 sticky 큐는 이름이 `<호스트>:<UUID>`라 이름으로 가리지 못함. 그 이름을 아는 워커는 스케줄의 작업을 가져가 늦출 수 있음. 가져간 작업에 응답하는 것은 거부됨. 이름이 적힌 스케줄의 기록은 볼 수 없지만, `admin`이 만든 일괄 작업은 워크플로 ID가 `temporal-sys-`로 시작하지 않아 그 ID를 알면 기록에서 읽을 수 있음

## Web UI

사내 SSO를 아직 붙이지 않아 바깥에서 들어오는 길을 모두 닫음.

- 쿠버네티스는 `web.ingress.enabled: true`와 `ClusterIP` 밖의 Service를 스키마가 거부하고 NetworkPolicy도 UI의 8080을 열지 않음. Compose는 포트를 내지 않고 프록시 경로도 없음
- 볼 일이 있으면 `kubectl port-forward`를 씀. 클러스터 권한이 있는 사람만 가능함
- SSO를 붙이려면 필요한 것
  - UI에서 IdP로 나가는 경로. UI는 시작할 때 IdP의 설정을 읽지 못하면 종료하므로 경로보다 먼저 켤 수 없음(ui 2.61.0 소스 확인)
  - 사람이 쓰는 화면의 인바운드 경로. 지금 있는 것은 웹훅 전용([웹훅 인바운드](ingress.md))
  - 사람별 권한. 지금은 UI에 닿는 사람이 모두 `temporal-web`의 역할 `operator`를 씀([권한](#권한))

## 지표와 경보

수집, 평가, 알림은 [Postgres와 같은 Prometheus와 Alertmanager](postgres.md#모니터링과-경보)를 씀. 이슈 #36.

| 경보 | 조건 | 등급 | 규칙 |
|---|---|---|---|
| 서비스 지표 없음 | frontend, history, matching, worker 가운데 하나라도 5분 동안 지표를 내지 않음 | 호출 | `TemporalServiceMissing` |
| frontend 오류율 | 5분 요청의 5%를 넘고 5건 이상인 상태가 5분 | 호출 | `TemporalFrontendErrorsHigh` |
| 워크플로 작업을 받는 워커 없음 | 작업이 남은 큐에 5분 동안 묻는 워커가 없는 상태가 5분 | 호출 | `TemporalWorkflowTasksNotPolled` |
| 활동 작업을 받는 워커 없음 | 같음. 긴 활동이 동시 실행 자리를 모두 채운 워커도 묻지 않아 등급을 낮춤 | 티켓 | `TemporalActivityTasksNotPolled` |
| 큐 백로그 | 워커가 묻는데도 가장 오래된 작업이 5분을 넘긴 상태가 5분 | 티켓 | `TemporalTaskQueueBacklogOld` |
| persistence 지연 | 저장소별 p99 100ms 초과 10분. [ADR-0005](../decisions/0005-temporal-자체-운영.md)의 문턱 | 티켓 | `TemporalPersistenceLatencyHigh` |
| shard 잠금 대기 | 메모리 잠금이나 DB 쓰기 차례 대기의 p95 5ms 초과 15분. [shard 수를 고르는 기준](../measurements/temporal-shards.md)과 같음 | 티켓 | `TemporalShardWaitHigh` |
| 권한 없는 요청 | 5분 안에 거부가 한 건이라도 있음 | 티켓 | `TemporalRequestDenied` |
| 워크플로 실패율 | 큐별로 최근 1시간에 끝난 실행의 20%를 넘고 3건 이상 실패(시간 초과 포함) | 티켓 | `TemporalWorkflowFailuresHigh` |

- ADR-0005에서 온 두 기준 말고는 시작값. 첫 달 운영 기록으로 고침
- 규칙은 `alerts/temporal.yaml`, 테스트는 `alerts/tests/temporal_test.yaml`. 경보마다 울리는 경우와 울리지 않는 경우를 봄
- frontend 오류에는 서버 잘못만 들어감. 잘못된 요청, 권한 거부, 네임스페이스별 요청 상한은 빠짐(서버 1.33.0 소스 확인)
- 실패율은 Prometheus의 `increase`로 세므로 워크플로 종류마다 첫 실패 한 건은 빠질 수 있음

### 큐와 봇 그룹

- 봇이 쓰는 큐의 이름이 곧 봇 그룹 이름: `core`, `agent`, `domain-<팀>`, `external-<봇>`([bot-runtime의 규칙](https://github.com/bot-loop/bot-runtime/blob/main/docs/design/tasks/rt-queues.md#이름-규칙)). 이 큐의 기록 규칙에는 라벨 `bot_group`이 붙고 경보 문구와 대시보드가 이 이름을 씀. `dispatcher`, `record`와 Temporal 내부 큐는 `taskqueue`만 있음
- 서버는 기본 설정에서 라벨 값의 `-`를 `_`로 바꿈. `domain-docs-team`이 `domain_docs_team`이 되므로 `metrics.prometheus.sanitizeOptions`로 `-`를 그대로 두게 함. 값은 `values.yaml`과 `compose/data.yaml`이 같음
- 서버는 5분 동안 쓰지 않은 큐를 메모리에서 내리고 백로그 지표를 0으로 냄(서버 1.33.0 소스와 실행으로 확인). 워커가 없는 큐는 작업이 남아 있어도 0이 되므로 기록 규칙 `temporal:task_queue:unpolled_backlog`가 마지막 값을 워커가 다시 물을 때까지 이어 감
  - 내려간 파티션의 작업은 빠지므로 경보의 건수는 「이상」으로 읽음
  - 남은 실행을 모두 취소하고 큐를 없앴으면 서버가 마지막으로 값을 낸 때부터 24시간 뒤에 풀림. 그 전에는 Alertmanager에서 silence를 둠
  - 큐가 내려간 뒤 Prometheus가 3분 넘게 멈추면 이어 가던 값을 잃음. 다음 작업이 들어오면 다시 잡음
- 워커는 자기가 처리한 워크플로의 활동을 자리가 있으면 큐를 거치지 않고 바로 실행함(SDK 기본값). 이 활동은 서버의 백로그와 스케줄 대기에 남지 않고 SDK 지표에만 남음
- 워커 버전마다 따로 봄. 새 버전이 받고 있어도 이전 버전에 묶인 실행이 남으면 울림. 라벨 `worker_version`은 `<배포 이름>_<빌드 id>`
- 새 버전을 띄우고 현재 버전으로 정하지 않으면 워커는 묻지만 작업을 받지 못함. 큐 백로그 경보로 드러남

### 지표 수집

| | 쿠버네티스 | Compose |
|---|---|---|
| 서버 | 라벨 `app.kubernetes.io/name: temporal`인 파드의 9090 | `temporal-metrics` 네트워크의 `bot-platform-temporal-frontend:9090` |
| 워커의 SDK | 라벨 `bot-platform/metrics: temporal-sdk`인 파드의 9090 | 같은 네트워크에서 별칭 `temporal-sdk`를 쓰는 컨테이너의 9090 |

- 규칙이 읽는 지표만 저장함. 서버 하나가 큐 몇 개로도 시계열 약 1만 9천 개를 내고 큐마다 늘어남. 새 지표를 규칙에 쓰면 두 수집 설정의 목록에도 더함. 빠지면 `tests/temporal-monitor.sh static`이 실패함
- `temporal-metrics`를 `monitor`와 나눈 이유: 워커는 신뢰할 수 없는 입력을 읽는데 `monitor`에는 인증 없는 Alertmanager와 Postgres exporter가 있음. Prometheus는 두 네트워크에 모두 붙음
- Prometheus의 조회 API는 인증이 없어 워커가 닿지 못하게 막음. 닿으면 Postgres 지표를 읽고 무거운 조회로 경보를 멈출 수 있음
  - Compose는 `--web.listen-address=127.0.0.1:9090`으로 컨테이너 안에서 오는 접속만 받음
  - 쿠버네티스는 NetworkPolicy가 Prometheus에서 워커로 가는 방향만 열고 Prometheus로 들어오는 접속은 모두 막음
- 사람은 Prometheus 컨테이너 안에서 `promtool`로 조회함. 쿠버네티스에서 화면이 필요하면 `kubectl port-forward`를 씀

  ```sh
  docker compose --env-file env/company.env --env-file env/company.private.env -f compose/compose.yaml \
    exec prometheus promtool query instant http://127.0.0.1:9090 'up{job="temporal"}'
  kubectl -n bot-platform exec prometheus-0 -- promtool query instant http://127.0.0.1:9090 'up{job="temporal"}'
  ```

- 대기 데이터센터에는 Temporal이 없어 규칙과 수집 설정을 두지 않음. 서버 2대 구성의 대기 서버에서는 `temporal-pg`가 대기인 동안 지표 없음 경보를 내지 않음

### 워커가 맞출 것

bot-runtime의 워커는 아직 지표를 내지 않아 SDK 패널은 비어 있음. 서비스를 더하는 PR이 아래를 맞춤.

1. `client.Options.MetricsHandler`에 `go.temporal.io/sdk/contrib/tally`의 핸들러를 넣고 `0.0.0.0:9090/metrics`에 냄
2. 이름은 `NewPrometheusNamingScope`로 맞춤(`_total`, `_seconds`)
3. SDK의 `PrometheusSanitizeOptions`에서 값에 `-`를 허용함. 그대로 쓰면 큐 이름이 서버 지표와 달라짐
4. 쿠버네티스는 위 라벨과 `containerPort: 9090`, Compose는 `networks`에 `temporal-metrics: {aliases: [temporal-sdk]}`

예시는 `tests/fixtures/temporal/monitor/main.go`의 `metricsHandler`. CI가 이 워커의 지표를 실제로 수집함.

### 대시보드

`dashboards/temporal/temporal.json`. 봇 그룹과 네임스페이스로 골라 백로그, 가장 오래 기다린 작업, 스케줄 대기, 활동 실패, 실패율을 봄. 이 저장소는 Grafana를 띄우지 않음. 쿠버네티스에서는 ConfigMap `bot-platform-temporal-dashboard`에 `grafana_dashboard: "1"` 라벨을 붙여 두고, 다른 곳에서는 파일을 Grafana에 가져옴.

### 발화 기록

`tests/temporal-monitor.sh live`가 PR마다 CI의 Compose에서 경보를 울림. 2026-12-25의 [실행](https://github.com/bot-loop/bot-deploy/actions/runs/51730398718)

| 경보 | 한 일 | 결과 |
|---|---|---|
| `TemporalWorkflowTasksNotPolled` | 워커 없는 `domain-docs-team` 큐에 실행 3개를 둠 | 큐에 넣고 7분 안에 울림. 큐가 내려가 백로그가 1로 줄어도 유지. 워커를 붙이고 2분 뒤 풀림 |
| `TemporalWorkflowFailuresHigh` | `core` 큐의 실행 셋 가운데 둘이 실패하거나 시간 초과 | 울림 |
| `TemporalFrontendErrorsHigh` | `temporal-pg`를 멈춤 | 7분 20초 뒤 울림 |
| `TemporalServiceMissing` | Temporal 서버를 멈춤 | 네 서비스 모두 5분 16초 안에 울림 |

- 나머지 넷(`TemporalPersistenceLatencyHigh`, `TemporalShardWaitHigh`, `TemporalActivityTasksNotPolled`, `TemporalTaskQueueBacklogOld`)은 규칙 테스트에서만 울려 봄
- 호출 등급 경보의 절차는 [런북](../runbooks/temporal/alerts.md)

## 버전 올리기

이슈 #37. 절차와 릴리스 추적은 [업그레이드 런북](../runbooks/temporal-upgrade.md), Compose는 [Compose 업그레이드](../runbooks/compose-upgrade.md#temporal).

- 스키마 Job이 성공한 뒤 네 서비스를 하나씩 바꿈. 마이너를 건너뛰는 변경과 스키마 갱신 실패는 서버를 바꾸기 전에 멈춤
- 스크립트를 거치지 않은 이미지 변경을 막는 정책은 없음. [Postgres](../runbooks/postgres-upgrade.md#이미지를-바꾸는-순서)와 다른 점

## 확인하지 못한 것

- 사내 클러스터의 노드 비우기와 노드 그룹 교체. 위 측정은 kind 한 대 안의 노드 넷
- 실제 부하에서 연결 상한과 자원 요청이 맞는지
- 봇 워커의 SDK 지표. 위 확인은 테스트용 워커로 함
- 경보 임계값이 사내 부하에 맞는지, Grafana 화면
- 사내 SSO 로그인
