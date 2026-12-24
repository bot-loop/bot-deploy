# Temporal persistence 부하 테스트

- 날짜: 2026-12-24. 도구와 판정 방법을 정하고 개인 맥에서 동작만 확인
- 문턱 판정: 보류. 사내 서버에서 재지 않음(#30)
- 결정: [ADR-0005](../decisions/0005-temporal-자체-운영.md)의 persistence 절
- 도구: `loadtest/temporal/persistence/run.sh`

## DB 구성

| | 쿠버네티스(A) | Compose(C) |
|---|---|---|
| 전용 클러스터 | CNPG `temporal-pg`(`charts/bot-platform/templates/postgres/cluster.yaml`) | `temporal-pg` 컨테이너(`compose/postgres.yaml`) |
| 기록 DB | `temporal` | `temporal` |
| visibility DB | `temporal_visibility`(CNPG `Database`) | `temporal_visibility`(`PG_DATABASES`) |

- `values.schema.json`이 저장소 이름(`default`, `visibility`)과 DB 이름을 고정함. 두 저장소를 한 DB로 합치는 값은 렌더링에서 거부됨
- 부하를 건 뒤 `run.sh`가 두 DB에 각자의 표만 있고 실행 기록이 제자리에 있는지 확인함

## 부하

| 항목 | 값 | 근거 |
|---|---|---|
| 평균 | 초당 20.8 액션 | 봇 300개 × 하루 200회 × 실행당 30액션(ADR-0005) |
| 예상 피크 | 초당 208 액션 | 평균의 10배(ADR-0005) |
| 목표 | 초당 625 액션 이상 | 예상 피크의 3배. 도구는 5% 높은 656을 검 |
| 실행 하나 | 시작 1개와 차례로 도는 액티비티 29개 | 실행당 30액션 |
| 페이로드 | 입력과 출력 각각 압축되지 않는 1KiB | 히스토리 약 100KB라는 [산정](../design/infra-sizing.md)에 맞춤. 운영의 페이로드도 암호문 |
| 시간 | 준비 2분, 측정 10분 | 체크포인트와 autovacuum이 측정에 들어가게 함 |

- 서버가 느려져도 시작 간격을 유지함. 응답을 기다렸다가 보내면 부하가 줄어 지연이 낮게 재짐
- 액티비티를 워크플로 태스크 응답에 실어 보내는 SDK 기능(eager)은 끔. 켜면 DB 쓰기가 줄어듦
- 액티비티는 일을 하지 않고 바로 끝남. 하트비트, 시그널, 타이머, 재시도, Continue-As-New는 넣지 않음

## 판정

판정은 도구가 함. 아래 순서로 보고 먼저 맞는 것을 씀

| 판정 | 조건 |
|---|---|
| 판정 보류 | 처리한 부하가 초당 625 액션 미만, 측정 10분 미만, 시작 실패나 끝나지 않은 실행이 있음, 표본 1,000건 이상인 작업이 없음, 스모크, 리눅스 서버가 아님, `--data`가 없음 |
| 문턱 초과 | p99 100ms 초과 또는 DB CPU 70% 초과 |
| Postgres 유지 | 나머지 |

- p99는 서버 지표 `persistence_latency`와 `visibility_persistence_latency`를 작업별로 나눠 구하고 가장 느린 작업의 값을 씀. 전체를 합치면 횟수가 많은 조회가 느린 쓰기를 가림. 표본이 1,000건보다 적은 작업은 뺌
- 이 지표에는 Temporal이 DB 연결을 기다린 시간도 들어감
- DB CPU는 `temporal-pg` 컨테이너의 사용량을 CPU 상한으로 나눈 값이고 가장 바쁜 1분의 평균을 씀
- 3배에 못 미치면 지연과 CPU가 문턱을 넘었어도 보류함. 부하 도구나 Temporal 서버가 막힌 것인지 DB가 막힌 것인지 그 결과로는 가릴 수 없음
- 문턱을 넘으면 `--env`로 DB의 CPU, 메모리, `shared_buffers`를 올려 다시 잼. 그래도 내려가지 않으면 Cassandra 검토로 넘김

## 사내 서버에서 측정

```sh
mkdir /<temporal-pg가 쓸 디스크>/loadtest
loadtest/temporal/persistence/run.sh --data /<temporal-pg가 쓸 디스크>/loadtest
loadtest/temporal/persistence/run.sh --data <폴더> --env bigger.env   # 수직 확장 뒤 다시 측정. TEMPORAL_PG_CPUS=4처럼 적음
```

- `docker`, `go`, `yq`, `openssl`과 인터넷에서 받은 이미지, Go 모듈이 필요함
- `compose/`의 정의를 새 Compose 프로젝트로 띄움. 이미 도는 서비스와 그 DB는 건드리지 않지만 같은 서버의 CPU와 디스크를 나눠 쓰므로 비어 있는 서버에서 잼
- CPU와 메모리는 `env/company.env`의 `TEMPORAL_*` 값
- 결과는 `out/temporal-persistence/<시각>/`의 `report.md`. 이 문서의 「결과」에 표를 옮기고 판정을 고침. 서버 주소와 이름은 적지 않음

3배에 못 미쳐 보류되면 확인할 것

- `report.md`의 「다 찬 연결 풀」. Compose의 연결 상한은 서비스와 저장소마다 10개이고 Postgres의 `max_connections`는 100
- `metrics.txt`의 `service_errors_resource_exhausted`. `resource_exhausted_cause`가 `RpsLimit`이면 frontend의 네임스페이스 한도(기본 초당 2,400 요청)에 걸린 것
- Temporal 컨테이너의 CPU와 메모리 상한(`TEMPORAL_CPUS`, `TEMPORAL_MEMORY`)

## 결과

### 사내 서버

아직 없음

### 개인 맥(도구 확인)

2026-12-24, 4코어·5.8GiB 리눅스 VM. 다른 빌드와 테스트가 함께 돌아 맥의 부하 평균이 40대였음. 문턱 판정에 쓰지 않음

| | 스모크 | 전체 실행 |
|---|---|---|
| 건 부하, 시간 | 초당 30 액션, 30초 | 초당 656 액션, 10분 |
| 처리한 부하 | 초당 29.8 액션 | 초당 15.0 액션 |
| 실행 | 시작 40, 완료 40 | 시작 8,718, 완료 233, 시작 실패 5,109 |
| 가장 느린 작업의 p99 | 78.8ms(`UpdateWorkflowExecution`) | 19초(`CreateWorkflowExecution`) |
| DB CPU, 가장 바쁜 1분 | 46.3%(1코어, 30초 평균) | 55.8%(2코어) |
| 다 찬 연결 풀 | 없음 | history의 기록 저장소 10/10 |
| 판정 | 보류 | 보류. 3배에 못 미치고 끝나지 않은 실행이 있음 |

- 전체 실행은 서버가 부하를 따라가지 못해도 결과가 남고 보류로 끝나는지 본 것
- DB CPU에 여유가 있는데 연결 풀이 먼저 찼음. 디스크와 CPU를 나눠 쓴 상태라 원인은 가리지 못함. 사내 서버에서도 풀이 먼저 차는지 봐야 함

## 남은 것

- 사내 서버에서 본 측정과 문턱 판정
- 쿠버네티스(A)의 측정. 도구는 Compose 구성만 띄움. CNPG는 동기 복제로 커밋마다 대기 서버를 기다리므로 Compose의 결과를 그대로 쓸 수 없음
- Helm은 Temporal의 연결 상한(`maxConns`)을 두지 않아 부하가 커지면 `max_connections` 100을 넘을 수 있음. 사내 값은 파드 12개가 저장소 둘에 붙으므로 Compose의 10개를 그대로 쓰면 최대 240개임. 상한과 `max_connections`를 #32에서 함께 정해야 함
