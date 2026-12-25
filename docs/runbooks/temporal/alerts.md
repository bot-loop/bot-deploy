# Temporal 경보별 절차

`k`와 `dc`는 [명령 준비](../postgres/README.md#명령-준비). A는 쿠버네티스, C는 Docker Compose. 경보의 조건과 근거는 [지표와 경보](../../design/temporal.md#지표와-경보).

- 세 경보가 함께 울리면 `TemporalServiceMissing`, `TemporalFrontendErrorsHigh`, `TemporalWorkflowTasksNotPolled` 순서로 봄. 서버가 멈추면 워커도 작업을 묻지 못함
- 진행 중인 실행의 기록은 `temporal-pg`에 있음. 서버와 워커가 멈춰도 사라지지 않고, 돌아오면 이어서 돎
- `PostgresPrimaryMissing`이 `temporal-pg`로 함께 울리면 [그 절차](../postgres/primary-missing.md)가 먼저

아래 명령은 `temporal` CLI를 이렇게 부름

```sh
tctl() { k exec deployment/bot-platform-temporal-admintools -- temporal "$@"; }   # A
```

```sh
tctl() { dc run --rm --no-deps -T temporal-namespaces temporal "$@"; }   # C
```

## TemporalServiceMissing

- 조건: 알림의 `service_name`이 5분 동안 지표를 내지 않음. Compose는 한 프로세스라 넷이 함께 울림

### 1. 서비스가 멈췄는지

```sh
k get pod -l app.kubernetes.io/name=temporal -o wide   # A
k logs -l app.kubernetes.io/name=temporal,app.kubernetes.io/component=history --prefix --tail=20 | cut -c1-400
```

```sh
dc ps temporal temporal-pg   # C
dc logs --tail=50 temporal | cut -c1-400
```

- A에서 `component`에는 알림의 `service_name`을 넣음

| 보이는 것 | 할 일 |
|---|---|
| `Pending` | 노드가 모자람. 서비스마다 노드를 나눠 쓰므로 [노드 셋](../../design/temporal.md#노드-하나를-비울-때)이 필요 |
| DB 접속 실패로 재시작 | `temporal-pg`의 상태. 인증서 오류면 [인증서 만료](../postgres/certificate-expiry.md) |
| `sql schema version compatibility check failed` | 서버 버전을 올리고 스키마를 올리지 않음. `bot-platform-temporal-schema` Job의 결과 |
| 파드가 모두 `Running` | 2로 |

### 2. 수집만 끊겼는지

```sh
tctl operator cluster health
k exec prometheus-0 -- promtool query instant http://127.0.0.1:9090 'up{job="temporal"}'   # A
```

```sh
dc exec prometheus promtool query instant http://127.0.0.1:9090 'up{job="temporal"}'   # C
```

- `SERVING`인데 `up`이 0이거나 없으면 봇은 돌고 있음. NetworkPolicy `allow-prometheus`와 `allow-temporal`, 파드의 9090을 봄

### 3. 되살리기

```sh
k rollout restart deployment/bot-platform-temporal-history   # A. 멈춘 서비스의 이름
```

```sh
dc up -d temporal   # C
```

- 지표가 돌아오면 경보가 풀림. 봇 실행은 [아래](#temporalworkflowtasksnotpolled)의 백로그가 줄어드는지로 확인

## TemporalFrontendErrorsHigh

- 조건: 요청의 5%를 넘게 서버 잘못으로 실패. 잘못된 요청과 권한 거부는 세지 않음

### 1. DB부터

`temporal-pg`가 멈추면 모든 요청이 실패함. DB를 멈춘 시험에서 7분 20초 뒤에 울림

```sh
k get cluster temporal-pg   # A
```

```sh
dc ps temporal-pg   # C
```

### 2. 어떤 요청이 실패하는지

```sh
query='topk(5, sum by (operation) (rate(service_errors{service_name="frontend"}[5m])))'
k exec prometheus-0 -- promtool query instant http://127.0.0.1:9090 "$query"   # A
k logs -l app.kubernetes.io/name=temporal,app.kubernetes.io/component=frontend --prefix --tail=200 | grep '"level":"error"' | tail -n 5 | cut -c1-400
```

| 보이는 것 | 할 일 |
|---|---|
| `shard status unknown`, `context deadline exceeded` | DB가 느리거나 끊김. `TemporalPersistenceLatencyHigh`와 `temporal-pg`의 자원 |
| history나 matching에 접속 실패 | 그 서비스의 파드. [위](#temporalservicemissing) |
| 배포 직후 시작 | [되돌림](../../design/tasks/dp-argocd.md#되돌림) |

### 3. 확인

- 오류율이 5% 아래로 내려가면 풀림. 실패한 시작 요청은 부른 쪽이 다시 시도하므로 웹훅으로 시작한 실행이 빠지지 않았는지 봄

## TemporalWorkflowTasksNotPolled

- 조건: 알림의 `taskqueue`에 작업이 남았는데 5분 동안 묻는 워커가 없음. 그 봇 그룹의 새 실행과 진행 중인 실행이 모두 멈춤

### 1. 큐와 워커

```sh
queue=domain-docs-team   # 알림의 taskqueue
tctl task-queue describe -n bot-runtime --task-queue "$queue"
tctl workflow list -n bot-runtime --query "TaskQueue='$queue' AND ExecutionStatus='Running'" --limit 20
```

- `Pollers`가 비었으면 워커가 없음. 그 봇 그룹의 워커 파드나 컨테이너를 봄
- 서버는 5분 동안 쓰지 않은 큐의 백로그를 0으로 냄. 위 명령의 건수가 0이어도 진행 중인 실행이 있으면 해소된 것이 아님

| 보이는 것 | 할 일 |
|---|---|
| 워커가 떠 있지 않음 | 워커의 로그. 되살리면 밀린 작업을 바로 받음 |
| 워커가 떠 있는데 `Pollers`가 빔 | 워커가 다른 큐나 네임스페이스를 봄. 인증서 오류로 frontend에 붙지 못함 |
| 알림에 버전이 있음 | 이전 버전의 워커를 먼저 멈춤. 그 버전에 묶인 실행이 끝날 때까지 이전 버전을 다시 띄움 |
| 봇 그룹을 없앰 | 2로 |

### 2. 없앤 봇 그룹

남은 실행을 취소할지는 사람이 정함. 취소는 워커가 받아야 끝나므로 워커 없이 끝내려면 `terminate`

```sh
tctl workflow terminate -n bot-runtime --workflow-id "$id" --reason "봇 그룹 폐기"
```

- 경보는 서버가 마지막으로 백로그를 낸 때부터 24시간 뒤에 풀림. 그동안은 silence를 둠

```sh
k exec alertmanager-0 -- amtool --alertmanager.url=http://127.0.0.1:9093 silence add \
  alertname=TemporalWorkflowTasksNotPolled "taskqueue=$queue" --duration=24h --author=oncall --comment='봇 그룹 폐기'
```

### 3. 확인

- 워커가 다시 물으면 몇 분 안에 풀림. 시험에서는 워커를 붙이고 2분 뒤에 풀림

## TemporalRequestDenied

- 조건: 최근 5분에 권한 검사가 거부한 요청이 있음. 티켓. 정상 운영에서는 0
- 역할마다 되는 요청은 [권한](../../design/temporal.md#권한)

### 1. 주체와 요청

```sh
k logs -l app.kubernetes.io/name=temporal,app.kubernetes.io/component=frontend --prefix --since=30m --tail=-1 | grep 'Temporal API 요청 거부' | tail -20   # A
```

```sh
dc logs --since 30m temporal | grep 'Temporal API 요청 거부' | tail -20   # C
```

### 2. 이유마다 할 일

| `reason` | 할 일 |
|---|---|
| `unknown_subject` | `subject`가 [인증서 표](../../design/tls.md#인증서)에 있는 이름과 비슷하면 CN을 바꾼 배포를 되돌림. 처음 보는 이름이면 그 인증서를 누가 발급했는지 확인 |
| `unknown_api` | 서버보다 새 SDK이거나 API를 훑는 접속. `subject`의 배포 이력을 봄 |
| `api_not_allowed`, `terminate_policy` | 봇의 코드가 역할 밖의 요청을 보냄. 방금 배포했으면 되돌림. 배포가 없었으면 인증서 키가 새어 나갔을 수 있으므로 인증서를 다시 발급하고 접속한 곳을 찾음 |
| `internal_task_queue`, `internal_workflow` | 봇이 `temporal-sys-`로 시작하는 서버 자신의 큐나 워크플로를 가리킴([규칙](../../design/temporal.md#서버-자신의-큐와-워크플로)). 정상인 봇 코드에는 없는 요청. 위 줄과 같게 하고, 최근에 `Terminated`로 끝난 스케줄 실행이 있는지 Web UI에서 봄 |
| `namespace_not_allowed` | 봇 설정의 네임스페이스가 `bot-runtime`인지 |

- 필요한 요청이면 `temporal-server/authz/policy.go`와 권한 문서를 함께 고치는 PR로 엶. 권한 검사를 끄는 설정은 없음

### 3. 확인

- 거부가 멈추면 5분 안에 풀림
