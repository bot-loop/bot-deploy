# Postgres 첫해 용량

- 산정: 2026-12-25. 행 크기는 합성 데이터로 잰 값이고 하루 건수는 [인프라 산정](../design/infra-sizing.md)의 추정
- 첫 달 비교: 아직 없음. 운영을 시작한 뒤 채움(#27)
- 입력: `tools/pg-capacity/model.yaml`. 아래 표는 도구의 출력이고, 다르면 `go test ./tools/pg-capacity/...`가 실패함

## 결과

- 3단계의 1년 뒤 크기는 넷을 합쳐 약 647GB. 가장 큰 것은 ontology 418GB와 Temporal 히스토리 185GB
- ontology의 71%인 297GB가 `obj_endpoint_history` 표 하나. Endpoint 하나에 한 시간 약 17KB가 쌓임([Endpoint 이력](#endpoint-이력))
- `runtime-pg` 100Gi와 `ontology-pg` 400Gi가 산정값의 3배에 못 미쳐 120Gi와 1200Gi로 올림. 2단계는 100GB로 모자라 200GB에서 시작
- 백업은 35일에 약 12.4TB. 매일 받는 기본 백업이 그중 11.6TB
- WAL 아카이브가 멈추면 `langfuse-pg`의 WAL 볼륨은 부하가 없어도 약 10시간이면 참. `archive_timeout` 60초마다 16MiB 세그먼트가 하나씩 생겨 한 시간에 1GB가 쌓임. 5분 뒤 호출 경보가 나므로 복구에 쓸 수 있는 시간이 이만큼임

## 3단계(쿠버네티스)

```sh
go run ./tools/pg-capacity estimate kubernetes values-company.yaml   # 볼륨이 산정값의 3배보다 작으면 실패
```

| 클러스터 | 표 | 하루 행 | 행 크기(데이터+인덱스) | 남는 기간 | 하루 증가 | 1년 뒤 행 | 1년 뒤 크기 | 근거 |
|---|---|---|---|---|---|---|---|---|
| runtime-pg | `inbox` | 100000 | 5775+32B | 31일 | 580.7MB | 310.0만 | 18.0GB | 측정 |
| runtime-pg | `inbox_dedupe` | 100000 | 87+93B | 30일 | 18.0MB | 300.0만 | 0.5GB | 측정 |
| runtime-pg | `budget_run` | 60000 | 84+79B | 지우지 않음 | 9.8MB | 2190.0만 | 3.6GB | 측정 |
| runtime-pg | `budget_call` | 120000 | 188+150B | 지우지 않음 | 40.6MB | 4380.0만 | 14.8GB | 측정 |
| runtime-pg | `claim_object` | 60000 | 190+133B | 37일 | 19.4MB | 222.0만 | 0.7GB | 측정 |
| ontology-pg | `obj_bot_run` | 60000 | 392+109B | 427일 | 30.1MB | 2190.0만 | 11.0GB | 측정 |
| ontology-pg | `obj_bot_run_history` | 60000 | 748+104B | 427일 | 51.1MB | 2190.0만 | 18.7GB | 측정 |
| ontology-pg | `bot_run_span` | 180000 | 253+112B | 지우지 않음 | 65.7MB | 6570.0만 | 24.0GB | 측정 |
| ontology-pg | `link_run_of` | 60000 | 136+112B | 지우지 않음 | 14.9MB | 2190.0만 | 5.4GB | 측정 |
| ontology-pg | `obj_endpoint_history` | 96000 | 8356+125B | 427일 | 814.2MB | 3504.0만 | 297.2GB | 측정 |
| ontology-pg | `endpoint_window` | 48000 | 118+125B | 14일 | 11.7MB | 67.2만 | 0.2GB | 측정 |
| ontology-pg | `obj_proposal` | 12000 | 1887+96B | 지우지 않음 | 23.8MB | 438.0만 | 8.7GB | 측정 |
| ontology-pg | `obj_proposal_history` | 24000 | 2050+102B | 427일 | 51.6MB | 876.0만 | 18.9GB | 측정 |
| ontology-pg | `proposal_event` | 36000 | 175+144B | 지우지 않음 | 11.5MB | 1314.0만 | 4.2GB | 측정 |
| ontology-pg | `obj_approval` | 12000 | 275+89B | 지우지 않음 | 4.4MB | 438.0만 | 1.6GB | 측정 |
| ontology-pg | `obj_execution` | 12000 | 311+92B | 지우지 않음 | 4.8MB | 438.0만 | 1.8GB | 측정 |
| ontology-pg | `obj_outcome` | 12000 | 243+92B | 지우지 않음 | 4.0MB | 438.0만 | 1.5GB | 측정 |
| ontology-pg | `action_log` | 84000 | 178+23B | 지우지 않음 | 16.9MB | 3066.0만 | 6.2GB | 측정 |
| ontology-pg | `action_ref` | 84000 | 184+155B | 지우지 않음 | 28.5MB | 3066.0만 | 10.4GB | 측정 |
| ontology-pg | `link_proposed_in` | 12000 | 143+241B | 지우지 않음 | 4.6MB | 438.0만 | 1.7GB | 측정 |
| ontology-pg | `link_proposal_targets` | 12000 | 132+222B | 지우지 않음 | 4.2MB | 438.0만 | 1.6GB | 측정 |
| ontology-pg | `link_approval_of` | 12000 | 143+244B | 지우지 않음 | 4.6MB | 438.0만 | 1.7GB | 측정 |
| ontology-pg | `link_execution_of` | 12000 | 143+258B | 지우지 않음 | 4.8MB | 438.0만 | 1.8GB | 측정 |
| ontology-pg | `link_outcome_of` | 12000 | 143+246B | 지우지 않음 | 4.7MB | 438.0만 | 1.7GB | 측정 |
| temporal-pg | DB 전체 | 60000 | 100000+3000B | 30일 | 6180.0MB | 180.0만 | 185.4GB | 추정 |
| langfuse-pg | DB 전체 | | | | | | 5.0GB | 추정 |

| 클러스터 | 데이터 | 인덱스 | 합계 | 볼륨(3배) | WAL 하루 | WAL 볼륨(3배) | 백업 | 정한 볼륨 | 정한 WAL 볼륨 | 아카이브가 멈추면 WAL 볼륨이 차는 시간 |
|---|---|---|---|---|---|---|---|---|---|---|
| runtime-pg | 28.7GB | 9.0GB | 37.6GB | 113GB | 1.47GB | 6GB | 703GB | 129GB | 21GB | 20시간 |
| ontology-pg | 383.8GB | 34.1GB | 417.9GB | 1254GB | 5.09GB | 10GB | 7611GB | 1288GB | 21GB | 20시간 |
| temporal-pg | 180.0GB | 5.4GB | 185.4GB | 556GB | 37.08GB | 50GB | 3986GB | 644GB | 54GB | 34시간 |
| langfuse-pg | 5.0GB | 0.0GB | 5.0GB | 15GB | 0.00GB | 6GB | 90GB | 54GB | 11GB | 10시간 |

백업 합계 12390GB(35일)

## 2단계(단일 서버)

```sh
go run ./tools/pg-capacity estimate compose
```

| 클러스터 | 표 | 하루 행 | 행 크기(데이터+인덱스) | 남는 기간 | 하루 증가 | 1년 뒤 행 | 1년 뒤 크기 | 근거 |
|---|---|---|---|---|---|---|---|---|
| runtime-pg | `inbox` | 5000 | 5775+32B | 31일 | 29.0MB | 15.5만 | 0.9GB | 측정 |
| runtime-pg | `inbox_dedupe` | 5000 | 87+93B | 30일 | 0.9MB | 15.0만 | 0.0GB | 측정 |
| runtime-pg | `budget_run` | 1500 | 84+79B | 지우지 않음 | 0.2MB | 54.8만 | 0.1GB | 측정 |
| runtime-pg | `budget_call` | 3000 | 188+150B | 지우지 않음 | 1.0MB | 109.5만 | 0.4GB | 측정 |
| runtime-pg | `claim_object` | 1500 | 190+133B | 37일 | 0.5MB | 5.5만 | 0.0GB | 측정 |
| ontology-pg | `obj_bot_run` | 1500 | 392+109B | 427일 | 0.8MB | 54.8만 | 0.3GB | 측정 |
| ontology-pg | `obj_bot_run_history` | 1500 | 748+104B | 427일 | 1.3MB | 54.8만 | 0.5GB | 측정 |
| ontology-pg | `bot_run_span` | 4500 | 253+112B | 지우지 않음 | 1.6MB | 164.2만 | 0.6GB | 측정 |
| ontology-pg | `link_run_of` | 1500 | 136+112B | 지우지 않음 | 0.4MB | 54.8만 | 0.1GB | 측정 |
| ontology-pg | `obj_endpoint_history` | 9600 | 8356+125B | 427일 | 81.4MB | 350.4만 | 29.7GB | 측정 |
| ontology-pg | `endpoint_window` | 4800 | 118+125B | 14일 | 1.2MB | 6.7만 | 0.0GB | 측정 |
| ontology-pg | `obj_proposal` | 300 | 1887+96B | 지우지 않음 | 0.6MB | 10.9만 | 0.2GB | 측정 |
| ontology-pg | `obj_proposal_history` | 600 | 2050+102B | 427일 | 1.3MB | 21.9만 | 0.5GB | 측정 |
| ontology-pg | `proposal_event` | 900 | 175+144B | 지우지 않음 | 0.3MB | 32.9만 | 0.1GB | 측정 |
| ontology-pg | `obj_approval` | 300 | 275+89B | 지우지 않음 | 0.1MB | 10.9만 | 0.0GB | 측정 |
| ontology-pg | `obj_execution` | 300 | 311+92B | 지우지 않음 | 0.1MB | 10.9만 | 0.0GB | 측정 |
| ontology-pg | `obj_outcome` | 300 | 243+92B | 지우지 않음 | 0.1MB | 10.9만 | 0.0GB | 측정 |
| ontology-pg | `action_log` | 2100 | 178+23B | 지우지 않음 | 0.4MB | 76.7만 | 0.2GB | 측정 |
| ontology-pg | `action_ref` | 2100 | 184+155B | 지우지 않음 | 0.7MB | 76.7만 | 0.3GB | 측정 |
| ontology-pg | `link_proposed_in` | 300 | 143+241B | 지우지 않음 | 0.1MB | 10.9만 | 0.0GB | 측정 |
| ontology-pg | `link_proposal_targets` | 300 | 132+222B | 지우지 않음 | 0.1MB | 10.9만 | 0.0GB | 측정 |
| ontology-pg | `link_approval_of` | 300 | 143+244B | 지우지 않음 | 0.1MB | 10.9만 | 0.0GB | 측정 |
| ontology-pg | `link_execution_of` | 300 | 143+258B | 지우지 않음 | 0.1MB | 10.9만 | 0.0GB | 측정 |
| ontology-pg | `link_outcome_of` | 300 | 143+246B | 지우지 않음 | 0.1MB | 10.9만 | 0.0GB | 측정 |
| temporal-pg | DB 전체 | 1500 | 100000+3000B | 30일 | 154.5MB | 4.5만 | 4.6GB | 추정 |
| langfuse-pg | DB 전체 | | | | | | 5.0GB | 추정 |

| 클러스터 | 데이터 | 인덱스 | 합계 | 볼륨(3배) | WAL 하루 | WAL 볼륨(3배) | 백업 |
|---|---|---|---|---|---|---|---|
| runtime-pg | 1.2GB | 0.2GB | 1.4GB | 4GB | 0.07GB | 6GB | 7GB |
| ontology-pg | 31.6GB | 1.2GB | 32.7GB | 98GB | 0.40GB | 6GB | 111GB |
| temporal-pg | 4.5GB | 0.1GB | 4.6GB | 14GB | 0.93GB | 6GB | 40GB |
| langfuse-pg | 5.0GB | 0.0GB | 5.0GB | 15GB | 0.00GB | 6GB | 15GB |

백업 합계 173GB(35일)

네 클러스터의 데이터 볼륨을 산정값의 3배로 잡으면 약 131GB, WAL 볼륨까지 약 155GB. 합쳐서 [200GB로 시작](../design/postgres.md#용량)함

## 계산

| 항목 | 방법 |
|---|---|
| 데이터, 인덱스 | 하루 행 × 행 크기 × 남는 날 수(최대 365일). 데이터에는 TOAST가 들어감 |
| 볼륨 | 산정값의 3배. 표가 부푸는 것, 추정이 빗나가는 것, 볼륨을 늘릴 시간의 여유 |
| WAL 하루 | 늘어난 바이트 × WAL 배율. `runtime` 2.2, `ontology` 4.4는 잰 값(1.10, 2.21)에 체크포인트 뒤 페이지를 통째로 적는 몫 2(추정)를 곱함. `ontology`는 실행·제안이 1.63, Endpoint가 2.21이라 큰 쪽을 씀. 나머지 둘의 6은 추정 |
| WAL 볼륨 | `max_wal_size` 1GB + 가장 바쁜 한 시간의 WAL(하루 평균의 10배, 최소 1GB)의 3배 |
| 백업 | 기본 백업과 35일 치 WAL이 절반으로 압축된다고 봄(추정). 3단계는 매일 전체 36벌, 2단계는 주 1회 전체 6벌과 매일 차등 |

하루 건수의 가정(모두 추정)

| 단위 | 3단계 | 2단계 | 근거 |
|---|---|---|---|
| 이벤트 | 100,000 | 5,000 | 인프라 산정의 inbox 월 12GB, 0.6GB를 이벤트당 4KB로 나눔 |
| 실행 | 60,000 | 1,500 | 인프라 산정의 봇 수 × 하루 실행 |
| 제안 | 12,000 | 300 | 실행 다섯에 하나. 제안마다 승인, 실행, 결과까지 간다고 봄 |
| Endpoint 수 × 24시간 | 48,000 | 4,800 | Endpoint 2,000개(ops-board가 한 시간 창에 내보내는 상한)와 200개를 한 시간마다 수집. 모든 시간에 요청이 있다고 봄 |

- 실행 하나에 모델 호출 2번, 큰 값 객체 1개, `BotRun` 갱신 1번으로 봄
- `Commit`, `PullRequest`, 조직처럼 첫해 수십만 행 이하인 표와 하루 수천 행 이하인 표는 뺌. 비교할 때 「나머지 표」로 나옴
- Temporal의 실행당 103KB, Langfuse DB의 5GB는 추정. Temporal 페이로드를 암호화하면 압축이 거의 되지 않아 백업이 산정보다 커질 수 있음

### Endpoint 이력

- `obj_endpoint`에는 최근 14일의 시간별 p50, p99가 UTC 시각을 키로 한 336개씩 들어 있음
- 수집기는 한 시간에 두 번(출처 속성, 파생 속성) 고치고, 이력 트리거가 그때마다 이전 행 전체를 남김. 한 행이 8,481B라 Endpoint 하나에 한 시간 16,962B
- ontology의 [Endpoint 수집 문서](https://github.com/bot-loop/ontology/blob/d3f8557/docs/design/collector-endpoint.md#크기)가 수집기를 실제로 돌려 잰 값도 한 시간 약 16KB, 2,000개면 13개월에 약 300GB
- 시간별 값을 이력에서 뺄지는 정해지지 않음. 실제 Endpoint 수를 확인한 뒤 정하기로 되어 있어(bot-loop/ontology#39) 지금은 모두 남는다고 보고 산정함
- 만든 볼륨은 줄일 수 없으므로 사내 클러스터를 만들기 전에 정해지면 행 크기를 다시 재고 `ontology`의 1200Gi를 낮춤

지우는 작업이 없어 1년 내내 느는 표

- `runtime`: `budget_run`, `budget_call`. 첫해 18GB
- `ontology`: `bot_run_span`, `link_run_of` 29GB와 액션 기록 43GB. 액션 기록은 13개월이 지나면 지우기로 정했으나 지우는 작업은 아직 없음
- 2년째에도 같은 속도로 늘므로 보관 기간을 정하지 않으면 두 해 뒤 볼륨을 다시 잡아야 함

## 행 크기 측정

```sh
tools/pg-capacity/sample/measure.sh <bot-runtime 폴더> <ontology 폴더> <결과 폴더>   # docker, yq 필요
```

- 두 저장소의 실제 마이그레이션으로 표를 만들고 이벤트, 실행, 제안을 20,000건씩, Endpoint 200개의 수집을 100시간어치 넣은 뒤 표 크기를 행 수로 나눔
- 측정: 2026-12-25, Postgres 18.7(`versions.yaml`의 이미지), bot-runtime `61f8533`, ontology `d3f8557`
- 값은 압축되지 않는 16진수가 대부분이라 실제보다 크게 재짐. 실제 이벤트 본문과 제안의 크기는 첫 달 비교에서 확인

## 증가 추세 경보

`PostgresVolumeFullWithin30Days`(티켓, `alerts/capacity.yaml`): 최근 14일의 증가 속도가 이어질 때 30일 안에 가득 차는 볼륨

- 예상일은 `지금 남은 공간 ÷ 14일 동안의 사용량 기울기`. 볼륨을 늘리면 늘린 공간으로 바로 다시 계산됨
- 자료가 14일에 못 미치거나, 그 14일의 표본이 90%보다 적으면 예측하지 않음. 새로 만든 볼륨과 다시 만든 인스턴스는 14일 뒤부터 봄. 그동안은 사용률 80%, 90% 경보만 있음
- 줄어들거나 그대로인 볼륨에는 예상일이 없음
- Prometheus가 14일 치를 갖고 있어야 함. 보관은 30일이나 8GB까지이고, 8GB가 먼저 차서 14일보다 짧아지면 이 경보는 울리지 않음
- 확인: Prometheus에서 `pg:volume:days_until_full`(볼륨마다 남은 일수), `pg:volume:used_bytes`

경보가 울리면 아래 비교로 어느 표가 산정보다 빨리 느는지 보고, 보관 기간을 줄이거나 볼륨을 늘림

## 첫 달 비교

운영을 시작한 날과 14일 이상 지난 날에 표 크기를 잼. 간격이 14일보다 짧으면 도구가 거부함

```sh
# 쿠버네티스. DB마다 한 번. temporal-pg는 temporal과 temporal_visibility, 나머지는 클러스터와 같은 이름의 DB 하나
kubectl -n bot-platform exec -i -c postgres <주 서버 파드> -- env PGOPTIONS='-c search_path=pg_catalog' psql -XqAt -d <DB> < tools/pg-capacity/sizes.sql >> day0.csv
# Compose
docker exec -i -u postgres -e PGOPTIONS='-c search_path=pg_catalog' <Postgres 컨테이너> psql -XqAt -d <DB> < tools/pg-capacity/sizes.sql >> day0.csv

go run ./tools/pg-capacity compare kubernetes day0.csv day30.csv
```

- 읽기만 함. 행 수는 마지막 `ANALYZE`의 추정값이고 크기는 그 시각의 실제 값
- 첫 번째는 설치한 날에 잼. 나중에 시작하면 보관 기간이 지난 행이 지워지는 만큼 증가량이 작게 나옴
- 간격이 표의 보관 기간보다 길면 증가량 대신 남은 크기를 보관 기간으로 나눔
- 실제가 산정의 2배를 넘는 표는 `model.yaml`의 하루 건수나 행 크기를 고치고 이 문서의 표를 다시 붙임

### 결과

아직 없음. 운영 30일째에 `compare`의 출력을 여기에 붙이고 하루 건수(이벤트, 실행, 제안)와 함께 적음
