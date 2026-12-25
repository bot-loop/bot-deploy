# 인프라 산정

- 날짜: 2026-12-22. 실제 서버 부하 테스트 전의 산정이다. 측정값은 bot-deploy 「실제 서버 부하 테스트로 인프라 산정 검증」 이슈에서 채운다
- 출처 표시: 「측정」은 직접 잰 값, 「공식」은 제품 문서의 수치, 「공개 보고」는 이슈 트래커의 사용자 보고, 「추정」은 이 문서의 가정이다

## 단계별 서버 사양

| 단계 | 봇 / 동시 에이전트 실행 | 최소 | 권장 |
|---|---|---|---|
| 1. 로컬(맥, Compose) | 개발용 / 1~2 | 맥 메모리 18GB 이상, VM에 4 vCPU·10GiB, SSD 여유 60GB | 맥 32GB, VM에 8 vCPU·16GiB, SSD 여유 100GB |
| 2. 단일 서버(Compose) | 수십 / 4~8 | 1대: 16 vCPU, 48GiB, SSD 500GB | 32 vCPU, 96GiB, NVMe 1TB 미러. 같은 사양 2대 |
| 3. 사내 쿠버네티스(고가용성) | 수백 / 16~32 | 워커 4대 × 32 vCPU·96GiB·NVMe 4TB | 워커 6대 × 32 vCPU·96GiB·NVMe 2TB |

- 3단계의 컨트롤 플레인은 별도다. 새로 만들면 3대 × 4 vCPU·8GiB·SSD 100GB를 더한다. 이미 있는 사내 클러스터를 쓰면 더하지 않는다
- 원격지 백업 저장소도 별도다(아래 「백업 저장소」)
- 사양은 구성요소 합계에 여유를 더한 값이다. 3단계는 워커 한 대가 빠져도 나머지에 다 올라가는 대수로 잡았다

## 동시 에이전트 실행 수

메모리를 가장 크게 바꾸는 변수는 봇 수가 아니라 동시에 도는 에이전트 CLI 수다. 봇은 정의라서 하나 늘어도 메모리가 거의 늘지 않는다.

- 동시 실행 = 하루 에이전트 실행 수 × 평균 실행 분 ÷ 업무 시간 분
- 2단계 가정: 봇 30개 × 하루 50회 = 1,500회, 그중 에이전트 5%, 평균 10분, 업무 시간 8시간이면 평균 1.6개. 몰림 3배로 약 5개(추정)
- 3단계 가정: 봇 300개 × 하루 200회 = 60,000회, 그중 에이전트 2%, 평균 10분이면 평균 25개(추정)

에이전트 하나의 메모리

| 자료 | 수치 | 구분 |
|---|---|---|
| Claude Code 대화형 기본 상태 | 약 187MB | 공개 보고 |
| Claude Code 메모리 누수 보고 | 6~7.5GB, 다른 사례 5.9GB에서 OOM | 공개 보고 |
| Codex CLI 하위 에이전트 여러 개 | 약 23MB → 315MB 이상 | 공개 보고 |
| 두 CLI의 설치 요구 사양 | 기계 RAM 4GB 이상(Codex 권장 8GB) | 공식. 프로세스 하나의 사용량이 아님 |
| 비대화 실행(`claude -p`, `codex exec`) 한 건 | 찾지 못함 | 측정 필요 |

- 산정값: 실행 하나에 1 vCPU, 2GiB(추정). CLI 본체에 저장소 빌드·테스트 프로세스를 더한 값이다
- bot-guard 샌드박스에 메모리 상한 2GiB를 걸고 넘으면 그 실행만 종료한다. 누수 보고가 GB 단위라 상한이 없으면 실행 하나가 서버를 멈출 수 있다. 큰 저장소를 빌드하는 봇은 정의에서 상한을 따로 올린다

## 구성요소별 산정

값은 vCPU / GiB다.

### 1단계 로컬

| 구성요소 | 최소 | 권장 | 근거 |
|---|---|---|---|
| Langfuse 한 벌 | 1 / 3 | 2 / 4 | 측정: 유휴 합계 약 2.2GiB |
| Postgres(runtime, ontology, temporal) | 0.5 / 0.75 | 1 / 1.5 | 추정 |
| Temporal 서버(한 프로세스) | 0.5 / 0.75 | 1 / 1 | 추정. 공식 수치 없음 |
| OpenSearch | 0.5 / 1.5 | 1 / 2 | 기본 힙 1GB(공식). 최소는 힙을 768MB로 줄인 값(추정) |
| OTel Collector | 0.1 / 0.25 | 0.2 / 0.5 | 추정 |
| 봇 서비스(관문, 디스패처, 워커, 게시기, 온톨로지, 승인) | 0.3 / 0.4 | 0.5 / 0.75 | 측정: Go 디스패처 유휴 7.3MB. SDK와 OTel을 더해 프로세스당 50~100MB(추정) |
| bot-guard | 0.1 / 0.05 | 0.1 / 0.1 | 추정(Rust 상주 프로세스) |
| 에이전트 | 1 / 2(1개) | 2 / 4(2개) | 추정 |
| 합계 | 4.0 / 8.7 | 7.8 / 13.9 | |

Langfuse v4 유휴 측정값(맥 한 대, `docker stats`, 2026-12-22)

| web | worker | ClickHouse | MinIO | Redis | Postgres | ai-gateway | 합계 |
|---|---|---|---|---|---|---|---|
| 527MiB | 421MiB | 1.19GiB | 72MiB | 8MiB | 27MiB | 2MiB | 약 2.2GiB |

- 유휴 값이라 trace가 들어올 때는 더 쓴다. MinIO 커뮤니티판은 유지보수가 끝나 배포 구성에서는 Langfuse가 공식 지원하는 SeaweedFS로 바꾼다

### 2단계 단일 서버

| 구성요소 | 최소 | 권장 | 근거 |
|---|---|---|---|
| Langfuse 한 벌 | 4 / 16 | 11 / 25.5 | 최소는 공식 테스트용 VM 사양, 권장은 구성요소별 공식 최소치 합(web 2/4, worker 2/4, Postgres 2/4, Redis 1/1.5, ClickHouse 2/8, 객체 저장소 2/4) |
| Postgres(runtime, ontology, temporal) | 2 / 4 | 4 / 8 | 추정. `shared_buffers`는 메모리의 25%에서 시작(공식) |
| Temporal 서버(한 프로세스) | 1 / 2 | 2 / 4 | 추정 |
| OpenSearch | 1 / 4 | 2 / 8 | 힙은 메모리의 절반(공식) |
| OTel Collector | 0.5 / 0.5 | 1 / 1 | 추정 |
| 봇 서비스와 PgBouncer | 1 / 2 | 2 / 4 | 추정 |
| bot-guard | 0.5 / 0.5 | 0.5 / 0.5 | 추정 |
| 운영체제, Docker, 지표 수집 | 1 / 2 | 2 / 4 | 추정 |
| 소계 | 11 / 31 | 24.5 / 55 | |
| 에이전트 | 4 / 8(4개) | 8 / 16(8개) | 추정 |
| 합계 | 15 / 39 | 32.5 / 71 | |

- 권장 합계는 32.5 vCPU로 서버의 32를 조금 넘는다. 모든 구성요소가 동시에 상한까지 쓰는 경우가 드물어 그대로 둔다
- Langfuse 문서는 Docker Compose를 로컬과 테스트용 VM 한 대에 쓰는 방식으로 적고, 고가용성·확장·백업이 없다고 밝힌다. 이 단계에서는 백업을 우리가 붙이고, Langfuse가 멈춰도 봇 실행은 계속되게 OTel Collector가 디스크 큐에 쌓아 두게 한다

### 3단계 쿠버네티스

| 구성요소 | 최소(파드 수 × 크기) | 권장 | 근거 |
|---|---|---|---|
| Langfuse web, worker | 각 2 × 2/4 | 각 2 × 2/4 | 공식 최소치 |
| ClickHouse | 3 × 2/8 | 3 × 4/16 | 공식: 최소 8GiB, 큰 배포 16GiB 이상 |
| Redis | 2 × 1/1.5 | 2 × 1/1.5 | 공식 최소치 |
| langfuse-pg | 3 × 2/4 | 3 × 2/4 | 공식 최소치 |
| runtime-pg | 3 × 2/4 | 3 × 2/8 | 추정 |
| ontology-pg, temporal-pg | 각 3 × 2/4 | 각 3 × 4/16 | 추정 |
| Postgres 백업 사이드카 | 12 × 0.5/1 | 12 × 0.5/1 | 추정. Postgres 파드마다 하나 |
| Temporal 네 서비스 한 벌 | 3 × 3.5/7 | 3 × 7/12 | 추정. 공식 차트는 자원 기본값을 비워 둠. history 4코어·6GiB는 커뮤니티 답변 |
| OpenSearch | 3 × 2/8 | 3 × 4/16 | 추정 |
| OTel Collector | 2 × 1/2 | 3 × 1/2 | 추정 |
| 봇 서비스 8종 | 16 × 0.25/0.5 | 24 × 0.5/1 | 추정 |
| bot-guard | 2 × 0.5/0.5 | 3 × 0.5/0.5 | 추정 |
| 운영자, 지표 수집, 배포 도구 | 2 / 4 | 4 / 8 | 추정 |
| 소계 | 71.5 / 165 | 117.5 / 334.5 | |
| 에이전트 | 16 / 32(16개) | 32 / 64(32개) | 추정 |
| 합계 | 87.5 / 197 | 149.5 / 398.5 | |

- 워커 한 대가 빠지고 노드마다 시스템 몫(0.5 vCPU, 1GiB 추정)을 뺀 가용량: 최소 94.5 vCPU·285GiB, 권장 157.5 vCPU·475GiB. 권장 구성의 사용률은 CPU 95%, 메모리 84%
- 합계의 대부분은 3중 복제한 데이터 구성요소다. 봇 서비스는 권장 기준 12 vCPU·24GiB다
- 공용 PG를 받아 쓰거나(ADR-0004 형태 B) 사내에 관측 스택이 이미 있으면 그 행을 뺀다

## 디스크와 월 데이터 증가량

모두 추정이다. 실행 한 건당 Temporal 히스토리 100KB(이벤트 약 100개 × 1KB, 큰 값은 claim-check), Langfuse는 ClickHouse 50KB와 객체 저장소 200KB로 가정했다. Langfuse trace 하나의 저장 크기는 공식 수치를 찾지 못했다.

| 데이터 | 1단계(하루 50회) | 2단계(하루 1,500회) | 3단계(하루 60,000회) | 보관 |
|---|---|---|---|---|
| Temporal 히스토리 | 0.15GB/월 | 4.5GB/월 | 180GB/월 | 30일. 이후 크기가 유지됨 |
| Langfuse ClickHouse | 0.1GB/월 | 2.3GB/월 | 90GB/월 | 90일 |
| Langfuse 객체 저장소 | 0.3GB/월 | 9GB/월 | 360GB/월 | 90일 |
| inbox(이벤트당 4KB) | 0.02GB/월 | 0.6GB/월 | 12GB/월 | 30일 |
| 온톨로지 BotRun(건당 2KB) | 0.01GB/월 | 0.1GB/월 | 3.6GB/월 | 13개월 |
| 온톨로지 Endpoint 이력(Endpoint 하나에 한 시간 17KB) | 봇 실행 수와 무관 | 2.4GB/월(200개) | 24GB/월(2,000개) | 13개월 |
| 감사 로그(액션 기록 + pgAudit) | 0.01GB 미만 | 0.3GB/월 | 6.6GB/월 | DB 13개월, WORM 5년 |

- 3단계 인스턴스당 볼륨: temporal-pg 600GB, ontology-pg 1,200GB, runtime-pg 120GB, langfuse-pg 50GB, ClickHouse 800GB, OpenSearch 100GB. 합계 2,870GB가 세 벌이라 약 8.6TB. 매주 [복구 리허설](postgres.md#복구-리허설)이 도는 동안 가장 큰 ontology-pg 하나만큼 1.2TB가 더 필요하다. 최소 사양은 워커 한 대가 빠져도 담기게 NVMe를 4TB로 둔다. Postgres 볼륨은 [표별 산정](../measurements/postgres-capacity.md)의 3배
- 디스크 종류: Postgres WAL과 etcd는 SSD 이상이어야 한다. HDD와 네트워크 파일 시스템에는 두지 않는다
- IOPS: 3단계 액션은 평균 초당 21건, 피크 10배면 초당 약 210건이다. 액션 하나에 DB 커밋 5번을 가정하면 초당 약 1,000 커밋이라 temporal-pg 볼륨에 3,000 IOPS와 fsync p99 10ms 아래를 요구한다(추정). 2단계는 500 IOPS면 된다(추정). etcd는 순차 50 IOPS 이상, 부하가 크면 500 IOPS(공식)

### 백업 저장소

| 단계 | 용량 | 구성 |
|---|---|---|
| 1 | 5GB | 맥 디스크. 원격 백업 없음 |
| 2 | 200GB | 원격지 S3 호환 저장소. 전체 주 1회 + 차등 매일 + WAL 35일 |
| 3 | 약 12.4TB(기본 백업 매일) | 원격지 S3 호환 저장소. [표별 산정](../measurements/postgres-capacity.md): DB 약 647GB가 절반으로 압축된다고 보고 기본 백업 한 벌 323GB, WAL 35일 약 760GB |

- 3단계에서 기본 백업을 매일 받으면 복구 때 재생할 WAL이 줄고 용량이 주 1회(약 2.7TB)의 네 배 반쯤 든다. 매일로 시작하고 복구 리허설 시간을 본 뒤 정한다
- Langfuse 객체 저장소(3단계 90일 약 1.1TB)는 사내 S3 호환 저장소에 둔다. 백업 용량에는 넣지 않았다

## 쿠버네티스 자체 오버헤드

| 항목 | 수치 | 구분 |
|---|---|---|
| kubeadm 노드 | 노드마다 RAM 2GB 이상, 컨트롤 플레인 2 CPU 이상 | 공식 최소치 |
| kubeadm 컨트롤 플레인 파드 CPU 요청 | apiserver 0.25, controller-manager 0.2, scheduler 0.1, etcd 0.1(메모리 100Mi) | 공식 소스 기본값. etcd 외 메모리 요청 없음 |
| etcd | 보통 2~4코어, 8GB | 공식 권장 |
| k3s 서버 / 에이전트 | 2코어·2GB / 1코어·512MB | 공식 최소치 |
| k3s 서버 한 대(워크로드 없음) | 코어의 5%, 메모리 약 1.45GB | 공식 프로파일링 |
| k3s 에이전트 노드 | 코어의 3%, 275MB | 공식 프로파일링 |
| kind | Docker VM 메모리 최소 6GB, 권장 8GB | 공식(노드 이미지를 빌드할 때 기준). 노드 컨테이너 실측은 찾지 못함 |
| CNI | Flannel, kindnet 각각 0.1 CPU·50Mi. Calico는 0.25 CPU, 메모리 요청 없음 | 공식 매니페스트의 요청값 |
| kubelet·런타임 예약 | 파드 밀도에 따라 정함. 고정 권장치 없음 | 공식 |
| CloudNativePG 운영자 | 0.1 CPU·100Mi 요청, 200Mi 상한 | 공식 차트의 주석 예시. 기본값은 비어 있음 |
| cert-manager, 지표 에이전트, 배포 도구 | 합쳐서 0.5~1GiB | 추정 |

단계별로 본 몫

| 구성 | 오버헤드 | 전체 대비 |
|---|---|---|
| 맥 VM 10GiB에 kind | 약 2~2.5GiB(추정: 제어부 1.5 + 운영자·cert-manager 0.5~1) | 20~25% |
| 48GiB 서버 한 대에 k3s | 약 2~2.5GiB(제어부 1.45GB 공식 + 운영자 추정) | 약 5% |
| 48GiB 서버 규모에 kubeadm 고가용성 컨트롤 플레인 | 3대 × 4 vCPU·8GiB = 12 vCPU·24GiB | 서버 메모리의 절반 |
| 3단계 권장(워커 576GiB) | 컨트롤 플레인 24GiB + 노드당 1GiB = 30GiB | 약 5% |

- 메모리 오버헤드가 결정을 가르는 곳은 맥과 작은 VM이다. 48GiB 서버에 k3s 한 대를 얹는 메모리 몫은 5% 안팎이라, 이 규모에서 Compose를 고르는 이유는 메모리보다 운영 부담이다. 서버 한 대에서는 쿠버네티스를 얹어도 서버 장애를 견디지 못하고, 운영자·CNI·인증서·클러스터 업그레이드가 추가로 생긴다

## Compose와 쿠버네티스 선택 기준

| 기준 | Compose | 쿠버네티스 |
|---|---|---|
| 서버 대수 | 1~2대 | 3대 이상. 장애 영역 셋이면 고가용성 목표까지 |
| 봇 수 | 100개 이하 | 100개 넘음 |
| 동시 에이전트 실행 | 8개 이하 | 16개 이상, 또는 서버 한 대의 메모리 70%를 넘음 |
| 하루 실행 수 | 5,000회 이하 | 20,000회 이상 |
| 서버 장애 때 허용 중단 | 30분(2대 수동 승격)~수 시간(1대) | 2분 |
| 배포 중단 | 짧은 계획 중단을 받아들임 | 무중단 롤링이 필요 |
| 운영 인력 | 쿠버네티스 담당 없음 | 클러스터를 운영하는 팀이 있음 |

- 숫자는 이 문서의 추정 부하로 정한 시작값이다. 부하 테스트 뒤 갱신한다
- 우선순위는 허용 중단 시간, 서버 대수, 동시 에이전트 수 순이다. 허용 중단이 2분이면 봇이 10개여도 쿠버네티스(서버 3대 이상)가 필요하고, 서버가 한 대면 봇이 많아도 쿠버네티스로 얻는 가용성이 없다
- 두 기준 사이(동시 에이전트 9~15개, 하루 5,000~20,000회)는 Compose 서버를 키우거나 에이전트 워커만 둘째 서버로 뺀다. 워커는 Temporal task queue로 일을 받으므로 서버를 나눠도 설정 구조가 같다
- 서버가 3대인데 사내 쿠버네티스가 없으면 kubeadm보다 오버헤드가 작은 k3s 3대(내장 etcd)를 검토한다. 같은 Helm 차트를 쓴다

다음 단계로 옮기는 신호

| 지금 | 신호(2주 연속) | 옮기는 곳 |
|---|---|---|
| 로컬 | 다른 사람이 쓰기 시작함, 또는 24시간 떠 있어야 하는 봇이 생김 | 2단계 |
| 2단계 | 메모리 70% 또는 CPU 60%를 업무 시간에 넘음, 동시 에이전트 8개 초과로 큐 대기 p95 1분 넘음, 서버 장애 허용 시간이 30분보다 짧아짐, Temporal persistence 지연 p99 100ms 초과 | 서버를 키움 → 에이전트 워커 분리 → 3단계 |

## 출처

- Claude Code 요구 사양과 메모리 보고: https://code.claude.com/docs/en/setup, https://github.com/anthropics/claude-code/issues/94559, https://github.com/anthropics/claude-code/issues/67433, https://github.com/anthropics/claude-code/issues/54572
- Codex CLI: https://github.com/openai/codex/blob/main/docs/install.md, https://github.com/openai/codex/issues/23260
- Langfuse 구성요소 최소 사양과 Compose 범위: https://langfuse.com/self-hosting/configuration/scaling, https://langfuse.com/self-hosting/deployment/docker-compose, https://langfuse.com/self-hosting/deployment/infrastructure/blobstorage
- ClickHouse: https://clickhouse.com/docs/guides/sizing-and-hardware-recommendations
- Temporal 소규모 배포, 차트 기본값, 커뮤니티 수치: https://docs.temporal.io/self-hosted-guide/small-deployment, https://github.com/temporalio/helm-charts/blob/main/charts/temporal/values.yaml, https://community.temporal.io/t/recommendation-for-k8s-cluster-currently-using-default-values/9916/4
- OpenSearch: https://docs.opensearch.org/latest/install-and-configure/install-opensearch/index/, https://docs.opensearch.org/latest/install-and-configure/install-opensearch/docker/
- OTel Collector 확장: https://opentelemetry.io/docs/collector/scaling/
- CloudNativePG 자원: https://github.com/cloudnative-pg/cloudnative-pg/blob/main/docs/src/resource_management.md, https://github.com/cloudnative-pg/charts/blob/main/charts/cloudnative-pg/values.yaml
- kubeadm: https://kubernetes.io/docs/setup/production-environment/tools/kubeadm/install-kubeadm/, https://github.com/kubernetes/kubernetes/blob/master/cmd/kubeadm/app/phases/controlplane/manifests.go
- etcd: https://etcd.io/docs/v3.5/op-guide/hardware/
- k3s: https://docs.k3s.io/installation/requirements, https://docs.k3s.io/reference/resource-profiling
- kind: https://kind.sigs.k8s.io/docs/user/quick-start/, https://github.com/kubernetes-sigs/kind/blob/main/pkg/build/nodeimage/const_cni.go
- CNI와 kubelet 예약: https://github.com/flannel-io/flannel/blob/master/Documentation/kube-flannel.yml, https://github.com/projectcalico/calico/blob/master/manifests/calico.yaml, https://kubernetes.io/docs/tasks/administer-cluster/reserve-compute-resources/
