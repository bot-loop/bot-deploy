# Temporal history shard 수 부하 테스트

- 날짜: 2026-12-25. 도구와 판정 방법을 정하고 CI 러너에서 한 번 비교함
- shard 수: 512(기본값). 판정은 보류. 사내 서버에서 재지 않아 확정 전(#31)
- 결정: [ADR-0005](../decisions/0005-temporal-자체-운영.md)의 부록
- 도구: `loadtest/temporal/shards/run.sh`

## 재는 것

부하, 준비 시간, 측정 시간은 [persistence 부하 테스트](temporal-persistence.md#부하)와 같음. shard 수만 512와 1024로 바꾸고 DB를 매번 새로 만듦

봇이 3배인 900개로 늘었을 때의 예상 피크는 초당 625 액션. persistence 부하 테스트의 목표와 같아 부하를 따로 만들지 않음

shard에서 기다린 시간은 서버 지표 둘로 봄

| 이름 | 지표(`operation="ShardInfo"`) | 뜻 |
|---|---|---|
| shard 잠금 대기 | `lock_latency` | shard의 메모리 상태를 지키는 잠금을 얻기까지 |
| shard DB 쓰기 차례 대기 | `semaphore_latency` | 같은 shard의 앞선 DB 쓰기가 끝나기까지. 한 shard는 한 번에 하나만 씀(`history.shardIOConcurrency` 기본값 1) |

- 서버 1.33.0은 DB에 쓰는 동안 둘째 지표의 잠금을 쥠. Temporal의 튜닝 글은 `lock_latency`만 적으므로 그 글대로만 보면 DB 쓰기를 기다린 시간이 빠짐

## 판정

| 판정 | 조건 |
|---|---|
| 판정 보류 | 어느 한쪽이라도 [persistence 판정](temporal-persistence.md#판정)이 보류이거나 두 지표의 표본이 1,000건 미만. 두 값 모두 기준을 못 맞춘 때도 보류 |
| shard 512 | 512가 persistence 문턱 아래이고 두 지표의 p95가 5ms 이하 |
| shard 1024 | 512는 기준을 못 맞추고 1024는 맞춤 |

- 5ms는 Temporal의 [튜닝 글](https://temporal.io/blog/scaling-temporal-the-basics)이 shard 잠금에 제시한 상한. 그 글도 p95로 봄
- 둘 다 맞으면 512. shard마다 소유권 갱신과 큐 진행 기록이 있어 shard가 많을수록 쉬는 동안의 DB 호출도 늘어남([운영 체크리스트](https://docs.temporal.io/self-hosted-guide/production-checklist))
- 1024가 나오면 `charts/bot-platform/values.yaml`, `values.schema.json`, `compose/data.yaml`을 같은 PR에서 바꿈. 이미 만든 클러스터가 있으면 새 클러스터 이전 계획이 먼저임

## shard 수가 다른 DB

- 서버는 설정한 shard 수가 DB에 기록된 값과 달라도 뜸. 경고만 남기고 DB의 값을 씀. 설정을 1024로 바꿔도 512로 만든 DB는 계속 512임
- 부하 도구는 `GetClusterInfo`로 DB에 기록된 값을 읽고 요청한 값과 다르면 부하를 걸지 않음. 스모크가 512로 만든 DB에 1024로 설정한 서버를 붙여 거부하는지 확인함
- 배포에서는 `values.schema.json`이 512만 받고 `tests/compose.sh`가 Compose의 값을 차트와 대조함. 이미 있던 DB에 다른 값이 기록된 경우는 막지 못함. 처음 띄운 뒤 아래 명령에 줄이 나오면 DB의 값이 다른 것

```sh
docker compose -p <프로젝트> logs temporal | grep persistence.numHistoryShards
kubectl logs -n bot-platform -l app.kubernetes.io/name=temporal --all-containers --prefix --tail=-1 | grep persistence.numHistoryShards
```

## 사내 서버에서 측정

```sh
mkdir /<temporal-pg가 쓸 디스크>/loadtest
loadtest/temporal/shards/run.sh --data /<temporal-pg가 쓸 디스크>/loadtest
```

- 필요한 도구, 비어 있는 서버에서 재는 이유, 부하를 못 따라갈 때 볼 것은 [persistence 문서](temporal-persistence.md#사내-서버에서-측정)와 같음
- 걸리는 시간은 준비와 측정만 24분
- 결과는 `out/temporal-shards/<시각>/report.md`. 아래 「결과」와 ADR-0005 부록에 표를 옮김. 서버 주소와 이름은 적지 않음

## 결과

### 사내 서버

아직 없음

### CI 러너(도구 확인)

2026-12-25, GitHub 호스팅 러너 4코어. 부하 도구와 서버와 DB가 한 기계를 나눠 씀. shard 수를 고르는 데 쓰지 않음

전체 실행: 초당 656 액션, 준비 2분, 측정 10분. `TEMPORAL_*`은 `env/company.env`의 값(서버와 DB 각각 2코어)

| history shard 수 | 512 | 1024 | 기준 |
|---|---|---|---|
| shard 잠금 대기 p50 / p95 / p99 | 0.50 / 0.95 / 0.99ms | 0.50 / 0.95 / 0.99ms | p95 5ms 이하 |
| shard 잠금 대기 표본 | 1,983,501 | 1,994,987 | 1,000 이상 |
| shard DB 쓰기 차례 대기 p50 / p95 / p99 | 0.54 / 41.17 / 190.80ms | 0.52 / 0.99 / 108.99ms | p95 5ms 이하 |
| shard DB 쓰기 차례 대기 표본 | 242,077 | 230,541 | 1,000 이상 |
| 처리한 부하 | 초당 115.2 액션 | 초당 110.0 액션 | 초당 625 액션 이상 |
| 실행 | 시작 15,752, 완료 2,732 | 시작 15,751, 완료 2,698 | 모두 완료 |
| 가장 느린 persistence 작업의 p99 | 2,003.6ms(`GetWorkflowExecution`) | 1,985.7ms(`GetWorkflowExecution`) | 100ms 이하 |
| `UpdateWorkflowExecution` p50 | 67.5ms | 72.7ms | |
| DB CPU, 가장 바쁜 1분 | 60.9% | 60.2% | 70% 이하 |
| 다 찬 연결 풀 | history의 기록 저장소 10/10 | history의 기록 저장소 10/10 | |
| persistence 호출 | 초당 1,143 | 초당 1,141 | |

- 판정: 보류. 두 값 모두 목표 부하의 5분의 1도 처리하지 못했고 `--data`를 주지 않음
- 지표의 가장 작은 구간이 1ms라 0.50 / 0.95 / 0.99ms는 거의 모두 1ms 안에 끝났다는 뜻. 그 안의 차이는 보이지 않음
- 메모리 잠금은 두 값 모두 기다리지 않음. 차이는 DB 쓰기 차례에서만 나옴. `lock_latency`만 봤다면 두 값이 같게 보임
- 512의 쓰기 차례 대기 p95는 기준 5ms를 넘고 1024는 넘지 않음. 처리한 부하는 1024가 더 많지 않아, 이 러너에서 부하를 막은 것은 shard 수가 아님
- DB 쓰기 하나가 p50 67ms 이상 걸린 상태의 값. 쓰기가 느릴수록 같은 shard의 다음 쓰기가 오래 기다리므로, 쓰기가 빠른 서버에서도 512가 5ms를 넘을지는 이 결과로 알 수 없음
- 값마다 한 번씩 잰 결과라 실행 사이의 흔들림은 모름

스모크(초당 30 액션, 30초)에서는 두 값 모두 부하를 다 처리하고 대기 p95가 1ms 아래. persistence 호출은 512가 초당 313, 1024가 초당 398로 1024가 27% 많음. 부하가 작을 때 shard마다 드는 호출이 드러난 것

## 남은 것

- 사내 서버에서 본 측정과 shard 수 확정
- 쿠버네티스(A)의 측정. CNPG는 커밋마다 대기 서버를 기다려 한 shard의 DB 쓰기가 길어지고 차례 대기도 늘 수 있음. 도구는 Compose 구성만 띄움
- 이미 있던 DB의 shard 수가 설정과 다를 때의 경보. 서버 경고 로그나 `numshards_gauge`의 합으로 볼 수 있어 #36에서 다룰 일
