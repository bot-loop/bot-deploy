# Postgres 운영 구성

결정은 ADR-0004에 있다. 형태 A는 사내 쿠버네티스의 CloudNativePG 전용 클러스터, B는 사내 공용 PG, C는 쿠버네티스 없는 서버의 Docker Compose다. 쿠버네티스를 쓸 수 있으면 A를 추천하고, 서버가 1~2대면 C를 쓴다.

## 데이터베이스 나눔

| 클러스터 | 담는 것 | 나눈 이유 |
|---|---|---|
| `runtime-pg` | inbox, 소비자 커서, 예산 카운터, bot-approval 상태 | 이벤트 수신이 여기에 걸림. 다른 부하와 섞지 않음 |
| `ontology-pg` | 객체·링크·이력, 액션 기록, 아웃박스 | 감사 근거. 보관 13개월 |
| `temporal-pg` | `temporal`, `temporal_visibility` 두 DB | 쓰기가 가장 많음 |
| `langfuse-pg` | Langfuse 메타데이터 | 제품 버전에 묶인 스키마 |

- C에서는 컨테이너 넷이 서버의 CPU·메모리·디스크를 나눠 쓴다. 컨테이너별 자원 상한을 걸고 `runtime-pg`의 WAL 볼륨을 따로 둔다
- Postgres 18로 시작한다. 19는 2026-11-19에 나왔고 마이너 두 번 뒤나 6개월 뒤에 올린다

## 고가용성과 동기 복제

| 항목 | A 쿠버네티스 | C 서버 2대 | C 서버 1대 |
|---|---|---|---|
| 인스턴스 | 3(주 1, 대기 2) | 2(주 1, 대기 1) | 1 |
| 동기 복제 | `method: any`, `number: 1`, `dataDurability: required` | `ANY 1`(대기 하나) | 없음 |
| 대기 하나가 멈출 때 | 쓰기 계속 | 쓰기 멈춤. 런북으로 동기 해제하면 재개되고 그동안 RPO 0이 아님 | 해당 없음 |
| 주 서버 장애 | 자동 승격 | 사람이 옛 주 서버를 격리한 뒤 승격 | 새 서버에 원격 백업 복구 |
| 배치 | 노드·영역 안티 어피니티, PodDisruptionBudget | 두 서버를 다른 랙·전원에 | 디스크 미러 |

- `synchronous_commit`은 `on`. 커밋이 대기 디스크에 flush된 뒤 성공을 돌려준다
- C 서버 2대에서 자동 승격은 두지 않는다. 다수결을 할 셋째 노드가 없어 두 주 서버가 생길 수 있다
- 서버 3대 이상인데 쿠버네티스가 없으면 k3s + A, 또는 Patroni + etcd 3노드를 검토한다

### Compose 서버 2대

- 구성과 절차는 [수동 승격 런북](../runbooks/postgres-manual-promote.md). `compose/postgres/pair.yaml`을 더한 Compose 프로젝트를 서버마다 하나씩 띄움
- Postgres는 `internal` 네트워크에만 있고 상대 서버와는 `postgres-peer`(HAProxy, TCP)로만 만남. 여는 포트는 사설 주소의 15432~15435이고 상대 서버의 주소가 아니면 끊음
- 복제 접속은 `hostssl`과 `verify-full`. 인증서에 이미 있는 이름 `<클러스터>-pg-r`로 상대 서버를 부름
- 복제 슬롯을 쓰지 않음. 대기가 오래 멈춰도 주 서버의 WAL 볼륨이 차지 않게 하려는 것이고, 뒤처진 대기는 `wal_keep_size` 1GB를 넘으면 원격 저장소에서 WAL을 읽음
- 동기 설정은 `ALTER SYSTEM`으로 켜고 끔(`pg-ops sync-on`, `sync-off`). 시작 인자로 주면 재시작 없이 끌 수 없음
- 승격 스크립트는 옛 주 서버의 주소를 `--isolated`로 받고, 복제가 이어지거나 옛 주 서버가 응답하거나 응답을 확인할 길이 없으면 멈춤

### CloudNativePG 클러스터 값

`charts/bot-platform/templates/postgres/cluster.yaml`의 고정값.

| 값 | 설정 | 이유 |
|---|---|---|
| `failoverDelay` | 0 | 주 서버 이상을 감지하면 바로 승격. 서버 장애 RTO 2분 |
| `switchoverDelay` | 120 | 옛 주 서버의 fast shutdown 제한. 기본값 3600은 주 서버 없는 시간이 RTO를 넘길 수 있음 |
| `stopDelay` | 120 | 파드 종료 유예. 기본값 1800 대신 `switchoverDelay`와 같은 값 |
| `failoverQuorum` | `true`(3인스턴스) | 대기 하나만 보일 때는 그 대기에 확인된 커밋이 다 있는지 알 수 없어 승격하지 않음 |
| 노드 안티 어피니티 | required | 노드 하나에 인스턴스 하나 |
| 영역 안티 어피니티 | preferred | 영역이 셋 미만이어도 배치됨 |
| PodDisruptionBudget | 3인스턴스만 | 1인스턴스에 걸면 노드 drain이 막힘 |
| `max_connections` | `temporal-pg`만 300 | Temporal이 풀을 거치지 않음([DB 연결](temporal.md#db-연결)) |

- `failoverQuorum`의 대가: 주 서버와 대기 하나가 함께 죽으면 남은 대기로 자동 승격하지 않음. CNPG의 판정식은 `R + W > N`(승격할 수 있는 동기 대기 수 + 1 > 2)이라 대기 둘이 모두 준비 상태여야 승격함. 대기 하나를 점검하는 동안 주 서버가 죽어도 같음
  - 이때 쓰기는 주 서버나 다른 대기가 돌아올 때까지 멈추고 RTO 2분을 지키지 못함. 남은 대기를 올리면 확인된 커밋을 잃을 수 있어 사람이 판단함. 절차는 [주 서버 없음 런북](../runbooks/postgres/primary-missing.md)에 둠
- CNPG 운영자 둘은 `topologySpreadConstraints`로 서로 다른 노드에 둠. 주 서버의 노드에 운영자가 모두 있으면 그 노드가 죽을 때 승격을 지시할 운영자가 없음
- 운영자가 Barman 플러그인에 닿지 못하면 조정 전체가 멈춰 장애 조치도 하지 않음. 플러그인을 2개로 두어도 두 파드의 노드를 함께 잃으면 다른 노드에 다시 뜰 때까지 승격이 늦음. [첫 리허설](../runbooks/postgres/rehearsals.md#2026-12-25-형태-a)에서 확인
- `switchoverDelay` 안에 종료 체크포인트가 끝나지 않으면 immediate shutdown으로 넘어가고, 새 주 서버에 도달하지 못한 WAL은 잃을 수 있음
- `temporal_visibility`는 CNPG `Database` 리소스로 만듦

### 장애 조치 측정

`tests/cnpg-failover.sh`가 PR마다 CI에서 잼. 아래는 2026-12-23의 실행 다섯 번([1](https://github.com/bot-loop/bot-deploy/actions/runs/51158667620), [2](https://github.com/bot-loop/bot-deploy/actions/runs/51160128042), [3](https://github.com/bot-loop/bot-deploy/actions/runs/51161718438), [4](https://github.com/bot-loop/bot-deploy/actions/runs/51163318784), [5](https://github.com/bot-loop/bot-deploy/actions/runs/51167449903)).

| 장애 | 승격(초) | 쓰기 재개(초) | 확인된 커밋 유실 |
|---|---|---|---|
| 주 파드 삭제(`--grace-period=1`) | 17.9, 14.0, 13.7, 14.1, 15.3 | 21.6, 17.1, 16.7, 16.6, 17.1 | 0건(대조 45, 183, 187, 210, 169건) |
| 주 노드 차단(들어오고 나가는 통신 전부) | 65.8, 73.5, 95.0, 100.2, 66.3 | 73.2, 79.0, 103.7, 109.0, 72.9 | 0건(대조 348, 566, 488, 594, 645건) |

- 조건: GitHub Actions 러너의 kind, 쿠버네티스 1.37.0, 워커 3대, `runtime-pg` 3인스턴스, 인스턴스당 메모리 상한 512Mi, 빈 DB에 작은 `INSERT`를 넷이 반복. 시각은 장애를 넣은 때부터
- 노드 차단의 쓰기 재개는 RTO 2분 안이지만 가장 느린 실행의 여유가 11초
  - 4번 실행의 이벤트: 53초에 노드 `NotReady`, 83초에 장애 조치 시작, 100초에 승격
  - 53초는 쿠버네티스의 `--node-monitor-grace-period`(1.32부터 기본 50초). 사내 클러스터가 이 값을 늘렸으면 RTO 2분을 넘을 수 있음
  - 그 뒤 30초는 끊긴 주 서버의 상태를 묻는 운영자 요청의 타임아웃으로 추정. CNPG 1.31.0 소스에 30초로 고정돼 있고 요청 시점에 따라 0~30초가 더해짐
  - 5번 실행에서는 리더였던 운영자가 주 서버와 같은 노드에서 끊겨 18초에 다른 운영자가 리더가 됐고, `NotReady`(45초) 뒤 4초 만에 장애 조치를 시작함
  - 마지막 17초에는 새 주 서버가 lease를 넘겨받는 대기(`leaseDurationSeconds` 15초)가 들어감
- 대기 둘을 멈추면 `INSERT`가 끝나지 않고 기다리는 것도 같은 테스트가 확인
- 사내 스토리지와 운영 크기의 DB에서는 재지 않음. 분기 리허설에서 잼

## 백업과 시점 복구

| 항목 | A | C |
|---|---|---|
| 도구 | Barman Cloud Plugin + 볼륨 스냅샷 | pgBackRest 저장소 둘(같은 서버의 다른 디스크, 원격지 S3 호환) |
| 기본 백업 | 매일 | 주 1회 전체, 매일 차등 |
| WAL | 원격지 연속 보관 | 비동기 아카이브로 두 저장소에 |
| 시점 복구 범위 | 35일 | 35일 |
| 암호화 | 저장소 서버 측 암호화와 TLS | 저장소 암호화와 TLS |
| 검증 | 주간 복구 리허설 | 매일 `verify`, 주간 복구 리허설 |

- `archive_timeout`은 60초다. 쓰기가 전혀 없으면 WAL 세그먼트가 바뀌지 않으므로 클러스터마다 1분에 한 번 이상 heartbeat 행을 쓴다(A와 C 모두 20초마다 `postgres` DB의 `ops.heartbeat`). 아카이브 나이 경보가 조용한 시간에 잘못 울리지 않게 하고, 복구한 시각을 이 행으로 확인한다
- A와 C의 백업 형식은 서로 읽지 못한다. C에서 A로 옮길 때는 논리 복제나 `pg_dump`를 쓴다
- 액션 기록은 매일 논리 덤프를 Object Lock(compliance 모드) 저장소에 5년 둔다. 제품은 Object Lock 지원을 확인하고 고른다(Ceph RGW는 S3 API 문서에 GOVERNANCE·COMPLIANCE 모드가 있음). MinIO 커뮤니티판은 유지보수가 끝나 쓰지 않는다

### CloudNativePG 백업

`charts/bot-platform/templates/pg-backup/`과 `templates/postgres/cluster.yaml`의 `plugins`, `backup`.

| 항목 | 설정 | 이유 |
|---|---|---|
| 저장 위치 | `s3://<버킷>/barman/<클러스터>-<메이저 버전>` | `ObjectStore` 하나를 네 클러스터가 함께 씀. 메이저를 올리면 타임라인이 1로 돌아가 폴더를 나눔 |
| 기본 백업 | 매일 UTC 17~20시에 클러스터마다 한 시간씩, 만들자마자 한 번 | C와 같은 시각 |
| 볼륨 스냅샷 | 같은 시각의 30분. 완료된 것 셋을 남기고 매일 22:30에 지움 | CNPG는 스냅샷의 보관 기간을 관리하지 않음 |
| 압축 | WAL과 기본 백업 모두 `zstd` | 플러그인 문서의 측정에서 `gzip`은 395MB 백업에 116초 |
| 보관 기간 | 사내 35일, 로컬 7일 | 백업이 끝날 때 플러그인이 지움 |
| 사이드카 자원 | 사내는 요청과 상한이 같음 | 다르면 Postgres 파드가 Guaranteed 등급을 잃음 |

- 저장소 쪽에서 준비할 것: 버킷의 서버 측 암호화, 버전 관리와 Object Lock. 플러그인이 만료된 백업을 지우므로 잠금 기간은 보관 기간보다 길지 않게 둠. 액션 기록의 5년 보관은 다른 버킷
- 저장소 주소는 `postgres.backup.endpointCIDRs`에 적은 대역만 열림. 비우면 Postgres 파드는 클러스터 밖으로 나가지 못함. 저장소가 사내 CA의 인증서를 쓰면 그 CA가 든 Secret 이름을 `endpointCASecret`에 적음
- 로컬은 클러스터 안의 SeaweedFS에 백업함. 같은 기기라 지키는 것은 없고 같은 경로를 실행해 보는 용도. 버킷 하나만 쓰는 계정을 `local/secrets.sh k8s`가 만듦
- `heartbeat`는 클러스터마다 Deployment 하나. 전용 역할 `heartbeat`로 `verify-full` 접속하고 `ops.heartbeat`의 `at` 열 `UPDATE`만 받음([역할](roles.md#역할)). DB 소유자는 [복구 리허설](#복구-리허설)이 시각을 읽는 `SELECT`만 받음. `synchronous_commit=local`이라 동기 대기가 없어도 WAL을 만듦
- 표와 권한은 클러스터를 처음 만들 때 `postInitSQL`이 만듦. 이미 있는 클러스터에는 적용되지 않음
- 역할 `heartbeat`가 들어오기 전에 만든 클러스터는 차트를 올리기 전에 권한을 한 번 줌. 빠뜨리면 heartbeat가 `permission denied`로 멈추고 아카이브 나이 경보가 울림

  ```sh
  for pg in runtime ontology temporal langfuse; do
    kubectl -n bot-platform exec -i -c postgres "$(kubectl -n bot-platform get cluster $pg-pg -o jsonpath='{.status.currentPrimary}')" -- \
      psql -X -v ON_ERROR_STOP=1 -d postgres <<'SQL'
  CREATE ROLE heartbeat;
  GRANT CONNECT ON DATABASE postgres TO heartbeat;
  GRANT USAGE ON SCHEMA ops TO heartbeat;
  GRANT UPDATE (at) ON ops.heartbeat TO heartbeat;
  SQL
  done
  ```

  올린 뒤 heartbeat가 다시 움직이면 같은 방법으로 클러스터마다 `REVOKE UPDATE ON ops.heartbeat FROM <runtime 등 DB 소유자>`를 실행
- 사내 클러스터에는 `VolumeSnapshot` CRD가 CNPG 운영자보다 먼저 있어야 함. 없으면 웹훅이 스냅샷 예약을 거부해 2단계 설치가 실패. 나중에 넣었으면 운영자를 재시작
- `volumeSnapshotClass`가 `none`이면 스냅샷 예약을 멈춰 두고 방식을 `plugin`으로 적음. 웹훅은 멈춘 예약의 `volumeSnapshot`도 거부함
- 스냅샷 정리는 `Backup`을 지우고 `VolumeSnapshot`은 소유 관계로 함께 지워짐. `VolumeSnapshotClass`의 `deletionPolicy`가 `Delete`여야 디스크의 스냅샷도 지워짐
- 저장소가 오래 멈추면 WAL 볼륨이 차고 쓰기가 멈춤. C와 같이 WAL을 버리지 않고 경보로 먼저 알림

- 아카이브와 기본 백업의 경보는 [모니터링과 경보](#모니터링과-경보)의 표에 있음
- 실패 횟수(`failed_count`)로는 경보를 걸지 않음. 저장소가 응답하지 않으면 업로드가 재시도를 마칠 때까지 실패로 세지 않음. 저장소를 멈춘 측정에서 나이는 304초에 5분을 넘었고 실패 횟수는 357초에 처음 늘었음. 저장소를 다시 띄우고 31초 뒤 아카이브가 이어짐([CI 실행](https://github.com/bot-loop/bot-deploy/actions/runs/51238386232))
- 지표는 CNPG 내장 exporter의 `cnpg_pg_stat_archiver_*`. 기본 백업 나이는 플러그인의 `barman_cloud_cloudnative_pg_io_last_available_backup_timestamp`
- 절차는 [시점 복구 런북](../runbooks/postgres-cnpg-restore.md)

### 원격지 replica cluster

형태 A에서 데이터센터 장애 RTO를 데이터 크기와 떼어 놓는 구성. 값은 `postgres.replica`, 템플릿은 `charts/bot-platform/templates/pg-replica/`. `postgres.replica.peer`가 비어 있으면 아무것도 만들지 않음.

| 항목 | 설정 | 이유 |
|---|---|---|
| 토폴로지 | CNPG 분산 토폴로지. 두 데이터센터가 같은 이름의 `Cluster` 넷을 띄우고 `replica.primary`가 가리키는 쪽만 쓰기를 받음 | 계획된 전환에서 옛 주 데이터센터를 다시 만들지 않음. 앱의 접속 이름도 같음 |
| 복제 경로 | 상대 데이터센터의 백업 저장소에서 WAL 파일을 읽음. 스트리밍 접속 없음 | 데이터센터 사이에 Postgres 포트를 열지 않음. 지연은 `archive_timeout` 60초 안팎 |
| 저장소 | 데이터센터마다 자기 버킷에 쓰고 상대 버킷(`peerStore`)은 읽기만 함 | 같은 경로에 두 클러스터가 쓰면 아카이브가 섞임 |
| 대기의 백업 | 대기도 자기 버킷에 WAL과 기본 백업을 남김 | 승격한 직후부터 시점 복구가 됨 |
| 대기의 구성요소 | `workloads.enabled: false`로 Postgres, 운영자, 지표 수집만 | Temporal과 Langfuse는 읽기 전용 DB에서 뜨지 못함. Langfuse를 확인하는 `obs-daily`도 함께 끔 |
| heartbeat, 마이그레이션 Job | 대기에서는 0개 | DB가 읽기 전용 |

- 저장소의 위치: 주 데이터센터를 잃어도 읽을 수 있는 곳이어야 함. 데이터센터마다 상대 쪽이나 제3의 위치에 둠
- 승격 조건: 대기였던 `Cluster`가 쓰기를 받게 되는 변경은 `ValidatingAdmissionPolicy`가 막음. 상대의 강등 토큰(`promotionToken`)이 있거나, 주석 `bot-platform/isolated`가 지금의 주 데이터센터 이름과 같아야 통과. `helm`, Argo CD, `kubectl` 모두 API 서버에서 걸림
  - `replica` 절을 지우거나 `self`를 바꿔도 CNPG는 승격으로 처리하므로 같은 규칙에 걸림
  - 주석은 사람이 격리를 확인했다는 기록일 뿐임. 주 데이터센터가 실제로 멈췄는지는 API 서버가 알 수 없음. WAL이 더 오지 않는지는 `docs/runbooks/postgres-dr-check.sh`가 확인
  - `Cluster`를 지우고 새로 만드는 것은 막지 못함. 이때는 버킷에 옛 아카이브가 있어 CNPG가 WAL 보관을 거부함
  - 대기의 값에 `isolated`나 `promotionTokens`가 남아 있으면 렌더링이 실패. 앞선 전환의 확인으로 다음 승격이 통과하지 않게 하려는 것
- 지연 지표: `cnpg_pg_heartbeat_age_seconds`. 대기가 마지막으로 재생한 heartbeat의 나이이고, 그때 전환하면 잃는 구간과 같음. CNPG 기본 지표 `cnpg_pg_replication_lag`는 다시 뜬 대기가 WAL을 하나도 재생하지 못할 때 0이라 쓰지 않음(기본 질의의 `GREATEST(0, NULL)`)
  - 이 표를 읽는 권한은 클러스터를 처음 만들 때 `postInitSQL`이 줌. 전부터 있던 클러스터에는 런북의 구문을 한 번 실행

| 경보(`bot-platform-postgres-replica-alerts`, 대기에만) | 조건 |
|---|---|
| `PostgresReplicaClusterStale` | 가장 앞선 인스턴스의 나이가 5분을 넘김 |
| `PostgresReplicaClusterAgeMissing` | 나이 지표가 5분 동안 없음 |

- 쿠버네티스 1.30 이상이 필요함(`ValidatingAdmissionPolicy`의 `v1`)
- `Pooler`와 서비스별 역할이 쓰는 역할과 Secret은 두 데이터센터에 같게 있어야 함
- 절차와 리허설 기록은 [데이터센터 전환 런북](../runbooks/postgres-dr.md)

### Compose의 pgBackRest

- Postgres마다 백업 컨테이너 `<이름>-pg-backup` 하나. 같은 Postgres 이미지에서 `compose/postgres/ops.sh`를 돌림. 데이터 볼륨은 읽기 전용으로 붙임
- Postgres 이미지에는 pgBackRest가 없음. 이미지를 새로 만들면 Helm과 다른 이미지가 되고 올릴 레지스트리와 갱신 절차가 필요해, Percona의 pgBackRest 이미지(다이제스트 고정)에서 실행 파일과 `libssh2`만 볼륨으로 넘김(`pgbackrest-files`)
- 백업 시각은 UTC 17~20시에 클러스터마다 한 시간씩. 매일 차등, 6일 넘게 전체 백업이 없으면 전체. 놓치면 컨테이너가 뜬 뒤 바로 받음. 백업이 끝날 때마다 그 저장소를 `verify`
- `pgbackrest check`는 시작할 때와 하루 한 번. 실패하면 경보를 남기고 1분마다 다시 확인
- 원격 저장소로는 `backup-relay`(HAProxy)만 나감. 저장소의 인증서를 시스템 CA와 플랫폼 CA로 검증. Postgres에서 중계기까지는 호스트 안 `internal` 네트워크의 평문이고, 내용은 `aes-256-cbc`로 암호화된 뒤임
- `archive-push-queue-max`를 두지 않음. 원격 저장소가 오래 멈추면 WAL 볼륨이 차고 결국 쓰기가 멈추지만, WAL을 버리면 그 시점부터 복구할 수 없음. 아카이브 나이 경보(5분)로 먼저 알림
- 로컬은 `POSTGRES_BACKUP_ENDPOINT_URL=none`으로 저장소 1만 씀. 같은 기기에 원격지를 흉내 내도 지키는 것이 없음. 사내 값이 `none`이면 `tests/compose.sh check`가 거부
- 백업 컨테이너도 아래 조건을 스스로 보고 로그(`경보 <클러스터>: <문구>`)와 unhealthy 상태로 남김. 담당자에게 알리는 것은 [Prometheus와 Alertmanager](#모니터링과-경보)

| 경보 문구 | 조건 |
|---|---|
| `동기 대기 없음` | 서버 2대 구성의 주 서버에서 1분 |
| `주 서버에서 WAL을 받지 못함` | 대기에서 1분 |
| `WAL 아카이브가 N초 전에 멈춤` | 5분 초과 |
| `저장소 N의 마지막 백업이 26시간을 넘음` | 저장소마다 |
| `저장소 N의 백업이나 검증 실패`, `pgbackrest check 실패`, `백업 저장소를 준비하지 못함` | 바로 |
| `Postgres에 접속하지 못함`, `지표 파일을 쓰지 못함` | 1분 |

### 복구 리허설

| 주기 | 내용 | 확인 |
|---|---|---|
| 매주 자동 | 원격지 백업을 별도 인스턴스에 최신 시점으로 복구 | 걸린 시간, DB 크기, 아래 확인 항목 |
| 분기 | 임의 시각 시점 복구, 주 서버 장애 조치 | 승격 시간, 확인된 커밋 유실 0건 |
| 반기 | 데이터센터 장애 전환 | 잃은 구간, 전환 시간 |

- 매주 토요일 21시(UTC)에 `tools/restore-check`가 클러스터 넷을 하나씩 복구하고 확인한 뒤 지움. 백업(17~20시)이 끝난 뒤이고, 하나씩 하므로 여분 디스크는 가장 큰 DB 하나만큼
- 이미지를 아직 발행하지 않아 두 대상 모두 꺼져 있음. 켜는 순서는 [이미지 고정](#리허설-이미지-고정)
- 순서: 운영 DB의 기준을 읽음 → 그 시점의 WAL이 보관될 때까지 기다림 → 복구 → 확인 → 삭제
- 결과는 최근 12번을 남김. 연속 실패 수는 도구가 다시 떠도 이어지고, 도중에 죽은 리허설도 실패로 셈

| 확인 항목 | 실패 조건 |
|---|---|
| `heartbeat` | 복구한 `ops.heartbeat`의 시각이 복구를 시작한 때보다 5분 넘게 앞섬(RPO). 시점 복구는 목표보다 2분 넘게 앞서거나 목표보다 뒤 |
| `<DB>.rows` | 표별 행 수가 기준을 벗어남. 기준을 읽은 뒤 운영에서 더하고 지운 만큼은 허용. `TRUNCATE`는 통계에 남지 않아 실패로 나옴 |
| `ontology.action_log` | 액션 기록의 번호, 앞 행의 해시, 내용으로 계산한 해시, 머리, 운영 DB에서 읽어 둔 해시 가운데 하나라도 다름 |
| `ontology.definitions` 등 | 운영에 적용된 마이그레이션(`bot_migrate.history`)이 복구한 DB에 없거나 내용이 다름 |
| `runtime.inbox` | 가장 최근에 받은 이벤트가 기준보다 앞섬 |
| `temporal.schema`, `temporal_visibility.schema` | DB가 열리지 않거나 스키마 버전이 운영과 다름 |

- 표가 아직 없는 항목은 `none`으로 남기고 실패로 세지 않음. 확인이 하나도 없으면 실패
- 시점 복구에서는 운영의 지금 상태와 비교할 수 없어 행 수를 적기만 함

| | A | C |
|---|---|---|
| 도는 곳 | `Deployment/restore-check` | `restore-check` 컨테이너(Postgres 이미지) |
| 복구하는 곳 | 네임스페이스 `<네임스페이스>-restore-check`의 `<클러스터>-rehearsal` | 컨테이너 안의 임시 Postgres. 데이터는 `RESTORE_CHECK_DATA` 볼륨 |
| 읽는 백업 | 운영과 같은 원격 버킷 | 저장소 2. 원격 저장소가 없는 개인 맥은 저장소 1 |
| 결과 | `ConfigMap/restore-check-results` | 볼륨의 `results/` |
| 지표 | `:8080/metrics` | textfile(`pg-metrics` 볼륨) |

- 운영을 덮지 못하게 한 것
  - 복구할 곳을 고르는 인자와 설정이 없음. 이름은 도구가 붙임
  - 운영 DB에는 읽기 전용 세션으로만 접속
  - A: 서비스 계정의 권한이 리허설 네임스페이스에만 있음. 그 네임스페이스가 도구의 네임스페이스와 같으면 시작하지 않음. 복구한 `Cluster`에 WAL 보관과 백업 설정이 있으면 거부
  - C: 운영의 데이터 볼륨과 소켓을 붙이지 않음. 복구한 Postgres는 `archive_mode = off`이고 TCP를 열지 않음
- 복구한 데이터가 도구의 권한을 얻지 못하게 한 것. 컨테이너에 클러스터 넷의 비밀번호와 백업 저장소 키가 있고, 앱 DB의 뷰와 함수는 DB 소유자가 만들 수 있음
  - 앱 DB에는 그 클러스터의 앱 역할로만 접속. 앱 역할이 superuser면 실패
  - C: superuser 접속은 `postgres` DB의 `ops.heartbeat` 조회에만 씀. 임시 Postgres의 `pg_hba.conf`가 앱 DB의 superuser 접속을 거부
  - 이름을 정해 두고 읽는 표(`public.inbox`, `public.action_log`, `public.action_log_head`, `public.schema_version`, `bot_migrate.history`)가 일반 표나 파티션 표가 아니면 실패
  - 세션에 `restrict_nonsystem_relation_kind = 'view, foreign-table'`
- B는 운영 팀이 복구한 DB의 결과를 받음. 같은 확인을 이 도구로 돌리는 연결은 복구한 인스턴스의 접속 방법이 정해진 뒤 만듦

#### 분기 리허설

시점 복구. 결과는 화면에만 나오고 주간 기록과 경보에는 들어가지 않음

```sh
# A
kubectl -n bot-platform exec deployment/restore-check -- /restore-check run -cluster runtime -at 2026-12-23T09:41:00+09:00
# C
docker compose exec -u postgres restore-check /opt/restore-check/restore-check run -cluster runtime -at 2026-12-23T09:41:00+09:00
```

- 목표는 가장 오래된 기본 백업보다 뒤, 마지막으로 보관한 WAL보다 앞
- 주 서버 장애 조치는 사람이 지켜보며 함
  - A: 업무 시간 밖에 `kubectl -n bot-platform delete pod <주 서버 파드> --force`. 새 주 서버가 뜬 시각과 쓰기가 다시 되는 시각을 적음. 자동 테스트는 `tests/cnpg-failover.sh`
  - C 서버 2대: [수동 승격 런북](../runbooks/postgres-manual-promote.md)
- 분기마다 돌아가며 하는 장애와 기록 양식은 [리허설과 장애 기록](../runbooks/postgres/rehearsals.md)
- 결과는 [`docs/measurements/restore-check.md`](../measurements/restore-check.md)에 한 줄씩 더함

#### 리허설 이미지 고정

`tools/restore-check`가 main에 들어가면 `restore-check-image` 워크플로가 이미지를 발행하고 다이제스트를 실행 요약에 적음. 그 다이제스트로 PR 하나를 더 엶

1. GHCR 패키지를 공개로 바꿈. 조직 관리자가 화면에서 한 번
2. `charts/bot-platform/values.yaml`의 `postgres.restoreCheck.image.tag`에 `git-<커밋>@sha256:<다이제스트>`
3. `compose/restore-check.yaml`의 `restore-check-files` 이미지를 같은 값으로 바꾸고 `compose/compose.yaml`의 `include`에 이 파일을 넣음
4. `versions.yaml`의 `images`에 `restore-check`
5. `values-diff-allow.yaml`의 `rendered`에 리허설용 매니페스트와 저장소 주소. `tests/render-same.sh`가 알려 줌
6. `tests/cnpg-*.sh`처럼 `kubectl apply -n`으로 렌더링 전체를 넣는 테스트에서 리허설 네임스페이스의 리소스를 뺌
7. 사내 서버는 `env/company.private.env`에 `RESTORE_CHECK_DATA`. 가장 큰 DB가 들어갈 디스크의 경로

## RPO·RTO 달성 여부

| 장애 | A | C 서버 2대 | C 서버 1대 |
|---|---|---|---|
| 프로세스 | 0 / 2분. 달성 가능 | 0 / 1분. 컨테이너 재시작 | 0 / 1분 |
| 서버 하나 | 0 / 2분. 리허설로 승격 시간 확인 필요 | 0 / 30분. 호출 응답과 수동 승격 | 약 1~5분 / 수 시간. 새 서버 준비가 대부분 |
| 데이터센터 | 5분 / 4시간. [원격지 replica cluster](#원격지-replica-cluster)가 있어야 함. 사내 리허설 전 | 5분 / 복구 리허설 값 | 같음 |
| 잘못된 쓰기 | 직전 시각 / 2시간 | 직전 시각 / 2시간 | 같음 |

- RPO 5분의 근거: 아카이브 간격 60초 + 전송 시간이고, 아카이브 나이 5분에 호출 경보가 울린다. 원격지 회선이 WAL 생성량을 따라가야 한다. 3단계 추정 WAL은 하루 약 44GB(평균 초당 4Mbit)다
- RTO 2시간의 근거: 1년 뒤 네 클러스터를 합친 647GB를 차례로 초당 200MB로 복구하면 약 54분이고 WAL 재생과 확인을 더한다(추정). 저장소가 초당 50MB면 복사만 약 3시간 40분이라 달성하지 못한다. 복구 속도를 리허설에서 잰다
- B는 이 표의 A 열을 운영 팀과 합의한다

## 연결 풀

A는 CNPG `Pooler`(`charts/bot-platform/templates/pooler/`), B와 C는 같은 설정의 PgBouncer 컨테이너(`compose/pgbouncer.yaml`). 두 파일의 값이 같은지와 상한의 합계는 `tests/pool.sh render`가 대조함.

- PgBouncer 1.26.2 이상. 그 아래 버전에 transaction 모드 관련 CVE가 있음
- 봇 서비스만 거침. 마이그레이션과 heartbeat는 `<클러스터>-pg-rw`, Temporal과 Langfuse는 자기 연결 풀로 Postgres에 바로 접속함. DB 소유자(`runtime`, `ontology`)의 접속은 풀이 거부함

### 접속 주소

| 풀 | A(포트 5432) | C(포트 6432) | 가는 곳 |
|---|---|---|---|
| runtime 쓰기 | `runtime-pooler-rw`, DB `runtime` | `pgbouncer`, DB `runtime` | 주 서버 |
| ontology 쓰기 | `ontology-pooler-rw`, DB `ontology` | `pgbouncer`, DB `ontology` | 주 서버 |
| ontology 읽기 | `ontology-pooler-ro`, DB `ontology` | `pgbouncer`, DB `ontology_ro` | A는 대기, C는 주 서버 |

- 인증서는 `pgbouncer-tls`이고 클라이언트는 `verify-full`로 접속함. 평문은 풀이 거부함
- 인스턴스가 1개인 클러스터(로컬)는 대기가 없어 읽기 풀이 주 서버를 봄(`type: r`). 이때는 쓰기도 됨
- C의 읽기 풀은 새 서버 연결마다 `default_transaction_read_only`를 켜 쓰기를 거부함. 클라이언트가 `SET`으로 풀 수 있으므로 권한은 역할로 막음
- 읽기 풀의 값은 주 서버보다 늦을 수 있음. 방금 쓴 값을 바로 읽어야 하면 쓰기 풀을 씀
- 대기 데이터센터의 풀은 파드 0개. 승격하면 값 파일의 개수로 돌아옴

### 비밀번호 확인

- 풀은 역할 `cnpg_pooler_pgbouncer`로 `postgres` DB의 함수 `public.user_search`를 불러 접속한 역할의 비밀번호 해시를 읽음. C는 이 대신 비밀값으로 만든 사용자 목록을 씀
- `user_search`는 superuser 권한으로 도는 `SECURITY DEFINER` 함수이고, Postgres는 새 함수의 실행 권한을 `PUBLIC`에 줌. 만든 바로 뒤에 `PUBLIC`에서 회수하고 `cnpg_pooler_pgbouncer`에만 줌. 구문이나 순서가 달라지거나 다른 역할에 권한을 주면 `tests/pool.sh render`가 실패하고, 서비스 역할이 불렀을 때의 거부는 `tests/pool.sh kind`가 확인함
- CNPG가 역할, 함수, 인증서를 만드는 자동 통합은 쓰지 않음. 자동 통합은 클라이언트 CA의 키가 필요하고, 다른 곳에서 발급한 인증서를 `<클러스터>-pooler` Secret에 넣으면 CNPG가 역할을 만들지 않음(1.31.0, kind에서 `role "cnpg_pooler_pgbouncer" does not exist`)
- 역할과 함수는 클러스터를 처음 만들 때 `postInitSQL`이 만듦. 이미 있는 클러스터에는 적용되지 않으므로 `templates/pooler/_helpers.tpl`의 구문을 주 서버의 `postgres` DB에서 superuser로 한 번 실행

### 풀 크기

| 풀 | 서버 연결 상한(파드 합계) | 사내 파드 2개일 때 파드당 | 역할 하나의 몫 |
|---|---|---|---|
| runtime 쓰기 | 20 | 10 | 절반 |
| ontology 쓰기 | 10 | 5 | 절반(홀수는 올림) |
| ontology 읽기 | 20 | 10 | 절반 |

- 값은 `postgres.pooler.serverConnections`. 템플릿이 파드 수로 나눠 `max_db_connections`에, 그 절반을 `default_pool_size`에 넣음. `default_pool_size`만 쓰면 (역할, DB)마다 따로 세서 역할이 늘 때 합계도 늘어남
- 위쪽 한계는 Postgres의 `max_connections` 100. 풀을 다시 배포하는 동안 파드가 2개에서 3개가 되므로 상한도 1.5배. ontology 주 서버는 최대 15개, runtime 주 서버는 30개를 쓰고 나머지가 마이그레이션, 복제, 백업, 지표 수집, 비상 접속의 몫. 로컬은 파드가 1개라 배포하는 동안 2배가 되고 읽기 풀도 주 서버를 봐 ontology 주 서버가 최대 60개
- 스키마가 한 풀의 상한을 60으로 막음. 파드 2개일 때 1.5배가 90이라 100 안에 남음. 파드가 1개일 때와 두 풀을 함께 올릴 때의 합은 검사하지 않음
- 필요한 연결 수는 초당 트랜잭션 수 × 트랜잭션 하나의 시간. 상한 10은 10ms짜리 트랜잭션 초당 1,000건에 해당하는 계산값. 봇 서비스가 아직 없어 실제 트래픽으로는 재지 않았고 20, 10, 20은 추정한 시작값
- 상한을 바꾸는 근거는 `cnpg_pgbouncer_pools_cl_waiting`(기다리는 클라이언트)과 `cnpg_pgbouncer_pools_maxwait`(가장 오래 기다린 초). 0보다 큰 상태가 이어지면 느린 쿼리를 먼저 찾고 그다음 상한을 올림. 차트의 Prometheus는 아직 풀의 지표(파드 포트 9127)를 모으지 않음
- 상한을 넘은 요청은 오류 없이 기다리고 `query_wait_timeout` 120초가 지나면 끊김
- 주 서버에 접속하지 못하는 동안은 기다리지 않음. 접속에 한 번 실패하면 다음 재시도(`server_login_retry` 1초)까지 온 요청을 `server login has been failing`으로 바로 거부함

### 서비스가 지킬 것

- prepared statement는 드라이버의 프로토콜 기능으로 씀(`max_prepared_statements` 200). SQL의 `PREPARE`, 세션 단위 `SET`, advisory lock, `LISTEN`은 transaction 모드에서 다음 트랜잭션에 남지 않음
- 접속이 끊기거나 거부되면 간격을 두고 다시 접속하고, 커밋 응답을 받지 못한 쓰기는 멱등 키로 다시 보냄
- 끊긴 노드를 빨리 알아채도록 접속 제한 시간 5초, `keepalives_idle=5`, `keepalives_interval=2`, `keepalives_count=3`, `tcp_user_timeout=10000`(libpq 이름). 아래 측정이 이 값을 씀

### 풀을 거친 장애 조치 측정

`tests/pool.sh kind`가 PR마다 CI에서 잼.

- 조건: GitHub Actions 러너의 kind, 쿠버네티스 1.37.0, 워커 3대, `ontology-pg` 3인스턴스, 풀마다 파드 2개, 빈 DB. 차트의 NetworkPolicy 적용
- 부하: 접속을 유지한 채 0.1초마다 요청하는 흐름 여덟(쓰기 풀 넷, 읽기 풀 넷). 실패하면 0.2초 뒤에 다시 접속
- 재연결 시간은 장애를 넣은 뒤 한 흐름에서 성공과 성공 사이의 가장 긴 간격. 실패 요청 수는 오류로 끝난 요청이나 접속 시도의 수
- 아래는 2026-12-24의 실행 두 번([1](https://github.com/bot-loop/bot-deploy/actions/runs/51499222324), [2](https://github.com/bot-loop/bot-deploy/actions/runs/51506286591))

| 장애 | 실행 | 승격(초) | 쓰기 풀 재연결(초) | 쓰기 풀 실패 요청 | 읽기 풀 재연결(초) | 읽기 풀 실패 요청 | 확인된 커밋 유실 |
|---|---|---|---|---|---|---|---|
| 주 노드 차단 | 1 | 74.9 | 82.2~82.3 | 530건 | 0.1~0.2 | 0건 | 0건(대조 539건) |
| 주 노드 차단 | 2 | 103.3 | 112.6~112.7 | 680건 | 0.1~16.2 | 5건 | 0건(대조 539건) |
| 주 파드 삭제(`--grace-period=1`) | 1 | 6.7 | 13.4~13.5 | 44건 | 0.1~0.3 | 0건 | 0건(누적 대조 1557건) |
| 주 파드 삭제(`--grace-period=1`) | 2 | 20.8 | 27.3~27.4 | 47건 | 0.1~0.2 | 0건 | 0건(누적 대조 1616건) |

- 실패의 대부분은 풀이 바로 거부한 접속 시도라 건수는 재시도 간격 0.2초에 따라 달라짐. 흐름 하나로는 노드 차단에 약 130건에서 170건
- 노드 차단의 공백은 대부분 승격까지의 시간이고 승격 뒤 7~9초가 더 걸림. 풀을 거치지 않은 [장애 조치 측정](#장애-조치-측정)처럼 실행마다 달라짐
- 2번 실행의 쓰기 공백은 RTO 2분까지 여유가 7초. 테스트는 2분을 넘으면 실패함
- 2번 실행에서는 차단한 노드에 읽기 풀의 파드도 있었음. 그 파드에 붙은 접속은 시간 초과 뒤 다른 파드로 다시 접속하느라 10.9~16.2초 끊김
- 사내 스토리지와 운영 크기의 DB에서는 재지 않음

## 모니터링과 경보

| 경보 | 조건 | 등급 | 규칙 |
|---|---|---|---|
| 주 서버 없음 | 1분 | 호출 | `PostgresPrimaryMissing` |
| 동기 대기 없음(A) | 5분 | 호출 | `PostgresSyncStandbyMissing` |
| 동기 대기 없음(C 2대) | 1분. 대기가 하나라 쓰기가 바로 멈춤 | 호출 | `PostgresOnlySyncStandbyMissing` |
| WAL 아카이브 나이 | 5분 초과 | 호출 | `PostgresWalArchiveStale` |
| WAL 아카이브 성공 없음 | 5분. 이때 나이 지표는 `-1`이라 위 규칙에 걸리지 않음 | 호출 | `PostgresWalArchiveNeverSucceeded` |
| 디스크 사용률 | 80%를 5분 넘게 / 90%를 1분 넘게 | 티켓 / 호출 | `PostgresDiskUsageHigh` / `PostgresDiskUsageCritical` |
| 복제 지연 | 30초를 5분 넘게, 또는 대기가 5분 동안 WAL을 받지 못함 | 티켓 | `PostgresReplicationLagHigh` |
| 대기 데이터센터의 지연 | 5분 초과, 지표 없음 5분 | 호출 | `PostgresReplicaCluster*`([원격지 replica cluster](#원격지-replica-cluster)) |
| 연결 사용률 | 80%를 2분 넘게 | 티켓 | `PostgresConnectionsHigh` |
| 기본 백업 나이 | 26시간 초과. C는 저장소마다 | 티켓 | `PostgresBaseBackupStale` |
| 기본 백업 없음 | 한 번도 없는 채 1시간 | 티켓 | `PostgresBaseBackupNeverSucceeded` |
| 트랜잭션 ID 나이 | 10억 초과 | 티켓 | `PostgresTransactionIdAgeHigh` |
| 지표 없음 | 위 규칙이 읽는 지표가 15분 동안 없음 | 티켓 | `PostgresMetricsMissing` |
| 복구 리허설 | 실패 1회 / 연속 2회 | 티켓 / 호출 | `PostgresRestoreCheckFailed` / `PostgresRestoreCheckFailedRepeatedly` |
| 복구 리허설이 돌지 않음 | 마지막 리허설이 8일 넘게 지남 | 티켓 | `PostgresRestoreCheckStale` |
| 디스크 가득 참 예상 | 14일 추세로 30일 안. 자료가 14일에 못 미치면 예측하지 않음 | 티켓 | `PostgresVolumeFullWithin30Days`([산정과 비교](../measurements/postgres-capacity.md#증가-추세-경보)) |

- 호출 등급의 경보마다 [런북](../runbooks/postgres/README.md#호출-경보)에 절차가 하나씩 있다. 호출 경보를 더하거나 이름을 바꾸면 런북도 같이 고친다. `tests/runbooks.sh`가 대조한다
- 임계값은 시작값이다. 첫 달 운영 기록으로 고친다
- 규칙은 `alerts/postgres.yaml`과 `alerts/capacity.yaml`(증가 추세), 테스트는 `alerts/tests/`. 경보마다 울리는 경우와 울리지 않는 경우를 임계값의 양쪽에서 본다
- 차트는 자기 폴더 밖의 파일을 읽지 못해 `charts/bot-platform/alerts/`에 `alerts/`의 파일을 가리키는 심볼릭 링크를 둔다. Helm은 렌더링할 때 링크를 따라갔다고 INFO 줄을 남긴다

### 수집

| 항목 | A(Helm) | C(Compose) |
|---|---|---|
| Postgres 지표 | CNPG 인스턴스에 든 exporter(9187) | `<이름>-pg-exporter`(postgres_exporter). 유닉스 소켓에 역할 `postgres_exporter`로 접속 |
| 볼륨 사용률 | kubelet의 `kubelet_volume_stats_*` | `node-exporter`. 데이터, WAL, 백업 볼륨을 읽기 전용으로 붙임 |
| 기본 백업 시각 | Barman 플러그인 | 백업 컨테이너가 쓴 파일을 `node-exporter`가 읽음 |
| 동기 대기 수 | `cnpg_collector_sync_replicas` | 위와 같음. postgres_exporter의 `pg_stat_replication_*`에는 `sync_state`가 없음 |
| Temporal의 인증서 만료([만료 경보](temporal.md#만료-경보)) | 서버 파드의 9090, cert-manager의 9402 | `temporal`의 9090 |
| 저장과 평가 | Prometheus 하나. 15초마다 수집, 30일이나 8GB까지 보관 | 같음 |
| 알림 | Alertmanager 하나 | 같음. 설정은 `alerts/alertmanager.yaml` 한 파일 |

- 지표 이름이 달라 기록 규칙 `pg:*`로 공통 이름을 만들고 경보와 대시보드는 `pg:*`만 읽는다. 새 exporter를 붙이면 기록 규칙에 이름만 더한다
- 공통 라벨은 `cluster`(`runtime-pg` 등 넷)와 `instance`(파드나 컨테이너). 있어야 할 클러스터의 이름을 규칙에 적어 두어 지표가 통째로 사라져도 울린다
- 주 서버 없음은 쓰기를 받는 인스턴스가 보이지 않고 WAL을 받는 대기도 없을 때다. 서버 2대 구성에서는 서버마다 자기 Postgres만 수집하므로 주 서버가 죽으면 대기 서버의 Alertmanager가 알린다. 대기 데이터센터에는 적용하지 않는다
- 복제 지연 지표는 받은 WAL을 모두 재생했으면 연결이 끊긴 대기에서도 0이라 수신 상태를 함께 본다
- 백업 컨테이너의 지표 파일은 컨테이너가 멈춰도 남는다. 2분 안에 쓴 파일만 보고, 오래되면 지표 없음 경보로 넘어간다
- exporter의 권한: A는 CNPG가 만든 `pg_monitor` 역할. C는 `pg_monitor`에만 속한 로그인 역할 `postgres_exporter`. superuser가 아니고 비밀번호가 없다. 컨테이너는 `monitor` 네트워크에만 있고 바깥 경로가 없다
- C의 exporter 접속
  - 컨테이너의 uid는 9187. `pg_ident.conf`와 `pg_hba.conf`가 이 uid를 `postgres` DB의 `postgres_exporter`로만 받아들이고, 다른 역할이나 DB를 대면 거부한다. 두 파일은 시작할 때마다 `compose/postgres/entrypoint.sh`가 다시 쓴다
  - `peer` 인증은 uid를 Postgres 컨테이너의 `/etc/passwd`에서 이름으로 바꾸므로 엔트리포인트가 사용자 `postgres_exporter`를 더한다. uid를 바꾸면 `compose/pg-exporter.yaml`과 함께 고친다
  - 역할은 주 서버의 백업 컨테이너(`pg-ops`)가 20초마다 확인해 없으면 만들고 속성이나 멤버십이 다르면 되돌린다. 이미 초기화된 데이터 폴더, 백업에서 복구한 서버, 승격한 대기에도 적용된다. 1분 넘게 맞추지 못하면 `pg-ops health`가 실패한다
  - 대기에는 복제로 전달된다. 이 역할이 없던 버전에서 올릴 때 대기 서버를 먼저 배포하면 주 서버를 배포할 때까지 대기의 exporter는 접속하지 못한다. 15분이 넘으면 대기 서버의 Alertmanager가 `PostgresMetricsMissing`을 보낸다
  - `options`의 읽기 전용과 시간 제한은 세션에서 풀 수 있어 실수를 막는 용도다
- C의 `prometheus`, `alertmanager`는 인증이 없어 `monitor` 네트워크(`internal`)에 따로 둔다. A는 `NetworkPolicy`가 Prometheus에서 오는 접속만 연다. 화면은 `kubectl port-forward`나 `docker compose exec`로 본다
- kubelet의 인증서는 클러스터 CA로 검증한다. kubelet이 스스로 서명한 인증서를 쓰는 클러스터에서는 볼륨 지표가 들어오지 않고 지표 없음 경보가 난다. kubelet에 `serverTLSBootstrap: true`를 켜고 CSR을 승인해 고친다. 개인 맥의 kind는 이 설정이 없고 `hostPath` 볼륨의 사용률도 없어 늘 이 경보가 난다
- kubelet을 읽는 권한은 `nodes/metrics`까지. `nodes/proxy`는 명령 실행까지 열려 주지 않는다
- B는 운영 팀이 주는 지표를 받는 방식이 정해지지 않았다. postgres_exporter로 주면 연결, 트랜잭션 ID, 복제 지연, 아카이브 규칙을 그대로 쓴다

### 알림

- 받는 곳은 [일일 작업](obs.md#일일-작업)과 같은 Slack 웹훅(`OBS_ALERT_WEBHOOK_URL`)이고 `egress-obs` 프록시로 나간다. 값이 `none`이면 보내지 않고 Alertmanager에만 남는다
- 호출은 1시간, 티켓은 24시간마다 다시 보낸다. 제목 앞에 `[호출]`, `[티켓]`, `[해소]`가 붙는다. 전화로 부르는 서비스는 정해지지 않아 호출도 같은 채널로 간다
- 디스크 90% 경보가 울리면 같은 볼륨의 80% 경보를, 주 서버 없음이 울리면 같은 클러스터의 지표 없음을 보내지 않는다
- Prometheus나 Alertmanager가 멈추면 알릴 곳이 없다. 클러스터나 서버 밖에서 보는 감시는 아직 없다

### 대시보드

- `charts/bot-platform/templates/pg-monitor/_dashboard.json.tpl`. 이 저장소는 Grafana를 띄우지 않는다. A에서는 ConfigMap `bot-platform-postgres-dashboard`에 `grafana_dashboard: "1"` 라벨을 붙여 두고, 다른 곳에서는 파일을 Grafana에 가져온다

## 보안

- 연결: `hostssl`만 허용, `scram-sha-256`, 클라이언트 `sslmode=verify-full`. 두 대상의 네 클러스터 모두 평문을 거부함. Temporal도 `verify-full`로 접속. 인증서 유효 90일, 만료 14일 전 경보
- 역할: 서비스마다 로그인 역할 하나, 객체·열 단위 `GRANT`. DDL은 마이그레이션 역할만. 마이그레이션 역할은 DB 소유자(`runtime`, `ontology`)이고 superuser가 아니며 서비스는 이 역할로 접속하지 않는다([마이그레이션 계약](tasks/dp-migrate.md)). 액션 기록 표는 어떤 서비스 역할에도 `UPDATE`, `DELETE`를 주지 않는다. 역할 목록과 권한은 [역할과 비상 접속](roles.md)
- 감사: pgAudit `pgaudit.log = 'ddl, role'`, 액션 기록 표는 객체 감사. 로그는 DB 서버 밖으로 보내 13개월 보관한다([감사 로그](#감사-로그))
- 비상 접속: 시간 제한 역할을 두 사람 승인으로 발급하고 세션을 기록한다([절차](roles.md#비상-접속))
- 비밀값: A는 Secret, C는 권한 0600 파일을 읽기 전용으로 붙인다

### CloudNativePG의 인증서와 접속 규칙

템플릿은 `charts/bot-platform/templates/pg-security/`, `Cluster`에 붙는 값은 그 폴더의 `_helpers.tpl`.

| 값 | Secret | 발급자 |
|---|---|---|
| `serverTLSSecret`, `serverCASecret` | `<클러스터>-pg-server-tls` | `tls.clusterIssuer` |
| `replicationTLSSecret`, `clientCASecret` | `<클러스터>-pg-replication-tls`(CN `streaming_replica`) | 클러스터마다 따로 둔 `<클러스터>-pg-client-ca` |
| `Pooler`의 `serverTLSSecret` | `runtime-pg-pooler`, `ontology-pg-pooler`(CN `cnpg_pooler_pgbouncer`) | 같은 `<클러스터>-pg-client-ca` |

- 복제용 CA를 플랫폼 CA와 나눔. Postgres는 `clientCASecret`의 CA가 서명한 CN만 보고 복제를 허용하므로, 플랫폼 CA를 넣으면 다른 용도로 발급한 `CN=streaming_replica` 인증서로 데이터 전체를 복제할 수 있음
- CA 키는 `<클러스터>-pg-client-ca`에만 있고 `Cluster`는 이 Secret을 읽지 않음. 그래서 CNPG가 클라이언트 인증서를 대신 발급하는 기능(`kubectl cnpg certificate`, `DatabaseRole`의 `clientCertificate`, `Pooler`의 자동 인증서)은 쓸 수 없음. `Pooler`의 인증서는 `templates/pooler/certificates.yaml`이 이 CA의 `Issuer`로 발급
- CA는 5년, 갱신해도 키가 같아 옛 CA로 발급한 복제 인증서가 그대로 통함. CA 키를 바꾸려면 `<클러스터>-pg-client-ca` Secret을 지우고 복제 인증서를 다시 발급. 그동안 복제가 끊길 수 있음
- CNPG는 사용자 규칙 뒤에 `host all all all scram-sha-256`을 붙임. `pg_hba`의 마지막 `host all all all reject`가 없으면 평문 접속이 통과
- Langfuse(Prisma)는 TLS로 접속하지만 서버 인증서를 검증하지 않음(기본값 `sslmode=prefer`)

### 감사 로그

- 비밀번호: 역할과 사용자 매핑 구문은 pgAudit이 `password` 뒤를 `<REDACTED>`로 바꿈. 접속 문자열을 받는 `CREATE SUBSCRIPTION` 같은 구문은 가리지 않으므로 비밀번호를 구문에 적지 않음
- 액션 기록 표: `ontology`의 로그인할 수 없는 역할 `action_audit`이 `pgaudit.role`. `sql/roles/ontology.sql`이 배포마다 액션 기록 표 다섯과 연쇄 표 셋에 `INSERT`, `UPDATE`, `DELETE`를 이 역할에 주고, pgAudit은 그 표의 쓰기를 누가 했든 남김. `TRUNCATE`는 객체 감사 대상이 아니고 서비스 역할에는 권한이 없음. 서비스가 기록을 더할 때 `SECURITY DEFINER` 트리거가 연쇄 표와 `obj_proposal.status`에 쓴 것은 남지 않고 서비스의 `INSERT`만 남음(Postgres 18.7에서 확인). 소유자가 연쇄 표에 쓴 것은 남음

- 수집: 노드마다 `pg-audit` 파드(OpenTelemetry Collector)가 `/var/log/pods`에서 Postgres 로그의 pgAudit 기록만 골라 OpenSearch의 월별 색인 `pg-audit-YYYY.MM`(UTC)에 넣음
- 보관: 월별 색인을 만든 지 428일 뒤 삭제. 월말 기록도 13개월(최대 397일)을 채우도록 31일을 더함
- OpenSearch가 멈추면 읽기를 멈추고 기다렸다가 이어서 보냄. 읽은 위치는 노드의 `/var/lib/<네임스페이스>/pg-audit`에 저장. 다시 보낼 때 같은 기록이 두 번 들어갈 수 있음
- 유실되는 경우: 전송이 밀린 동안 노드가 사라지거나, 파드가 지워지거나, kubelet이 로그 파일을 압축·삭제할 때(기본 10MiB 다섯 개)
- `/var/log/pods`를 `hostPath`로 붙이고 root로 읽으므로 Pod Security `restricted`나 `baseline`을 강제하는 네임스페이스에서는 뜨지 않음. 권한은 모두 버리고 루트 파일 시스템은 읽기 전용
- OpenSearch의 `admin`으로 씀. 이 비밀번호를 아는 사람은 감사 기록을 지울 수 있음. 쓰기만 하는 계정과 지울 수 없는 사본은 아직 없음
- 대기 데이터센터에는 OpenSearch가 없어 `pg-audit`도 없음. 승격해 `workloads`를 켜면 노드에 남은 로그부터 보냄. OpenSearch는 데이터센터 사이에 복제하지 않으므로 데이터센터를 잃으면 그곳의 감사 기록도 잃음

Compose에서 다른 점

- `pg-audit` 컨테이너 하나가 `/var/lib/docker/containers`에서 이름이 `-pg`로 끝나는 서비스의 기록만 골라 보냄. 보내는 설정, 색인, 보관 정책은 Helm과 같은 파일이거나 같은 값(`tests/pg-security.sh`가 대조)
- 공식 이미지의 텍스트 로그를 CNPG의 JSON 기록과 같은 필드(`record.audit.*`)로 나눔. `logging_pod`에는 서비스 이름. 나누지 못한 기록은 원문을 `unparsed`에 담아 보냄
- 읽은 위치는 `PG_AUDIT_DATA`에 저장. 컨테이너를 다시 만들면 Docker가 옛 로그를 지우므로 그때까지 보내지 못한 기록은 사라짐
- 같은 서버의 모든 컨테이너 로그를 root로 읽을 수 있음(읽기 전용). Docker의 데이터 폴더를 옮겼거나 rootless로 띄운 서버에서는 경로를 바꿔야 함
- 처음 뜰 때 그 로그를 모두 한 번 읽으므로, 로그 회전이 없는 다른 컨테이너가 있으면 첫 기록이 늦게 도착
- 한 서버에 같은 Compose 프로젝트를 둘 띄우면 서로의 감사 기록까지 보냄

## 업그레이드

| 대상 | A | C |
|---|---|---|
| 마이너(분기마다, 보안 수정은 바로) | 이미지 변경, 대기부터 롤링, 스위치오버 | 대기 서버 먼저. 1대면 재시작 동안 중단 |
| 메이저(지원 종료 1년 전까지) | `pg_upgrade --link` in-place(중단 있음) 또는 새 클러스터로 논리 복제 뒤 전환 | 새 컨테이너로 논리 복제 뒤 전환 |

- 순서: 로컬 리허설 → 백업 확인 → 확장 호환 확인 → 업그레이드 → 통계 갱신 → 질의 지연 비교
- `--link` 방식은 새 버전으로 쓰기 시작하면 옛 데이터 디렉터리로 돌아갈 수 없다. 되돌리기는 직전 백업 복구다
- A의 절차와 클러스터별 방식, 리허설 기록은 [업그레이드 런북](../runbooks/postgres-upgrade.md)에 있다. 네 클러스터 모두 in-place로 올린다
- C의 절차와 리허설 기록은 [Compose 업그레이드 런북](../runbooks/compose-upgrade.md)에 있다. `docs/runbooks/compose-upgrade.sh`가 백업을 확인한 뒤 클러스터를 하나씩 올리고, 정상이 되지 않으면 전 이미지로 되돌린다
- A의 이미지는 `docs/runbooks/postgres-upgrade.sh`로만 바꾼다. 26시간 안의 원격 백업이 없으면 스크립트가 멈추고, 스크립트를 거치지 않은 변경은 `templates/postgres/image-guard.yaml`의 정책이 거부한다. Argo CD가 버전 PR을 병합하자마자 백업 확인 없이 네 클러스터를 올리는 것을 막는다
- A의 in-place 쓰기 중단은 `pg_upgrade`에 첫 대기 인스턴스를 새로 복제하는 시간을 더한 값이다. `dataDurability: required`라 대기가 하나 생길 때까지 커밋이 끝나지 않는다

## 용량

- 규모별 부하 가정은 `docs/design/infra-sizing.md`, 표별 행 크기와 첫해 산정표는 [Postgres 첫해 용량](../measurements/postgres-capacity.md)에 있다
- 볼륨은 산정값의 3배로 잡고 WAL 볼륨을 나눈다. `values-company.yaml`의 볼륨이 이보다 작으면 `go test ./tools/pg-capacity/...`가 실패한다
- 3단계 인스턴스당 볼륨: `temporal-pg` 600GB, `ontology-pg` 1,200GB, `runtime-pg` 120GB, `langfuse-pg` 50GB. 2단계는 합쳐서 200GB로 시작한다
- 복제 슬롯이 WAL을 무한히 붙잡지 않게 `max_slot_wal_keep_size`를 WAL 볼륨의 절반으로 둔다

## 사내 공용 PG 요구 조건

운영 팀에 보내 항목마다 수락·거부를 받는 표다(형태 B).

| 항목 | 요구 |
|---|---|
| 버전 | Postgres 18 이상, 마이너는 분기 안에 반영, 업그레이드 2주 전 공지 |
| 복제 | 커밋이 대기 디스크 flush 뒤 성공하는 동기 복제 |
| 복구 | 시점 복구 35일, 원격지 백업, 주간 복구 리허설 결과 공유 |
| 감사 | pgAudit `ddl`·`role`, 액션 기록 표 객체 감사, 로그 13개월 |
| 권한 | 서비스별 로그인 역할, 열 단위 `GRANT`, RLS, 마이그레이션 역할의 DDL |
| 연결 | TLS, `scram-sha-256`, 연결 150개(PgBouncer 합계와 Temporal) |
| 확장 | `pgaudit`, `pg_stat_statements` |
| 분리 | Temporal DB는 다른 업무와 다른 인스턴스. 쓰기 부하가 큼 |
| 지표 | 복제 지연, 연결, WAL 아카이브 나이, 백업 나이 조회 |
| 연락 | 24시간 호출 경로, 응답 15분, 장애 보고서 공유 |
| 목표 | 서버 장애 RPO 0·RTO 2분, 데이터센터 장애 RPO 5분·RTO 4시간 |

## 장애 런북 목록

경보 이름으로 찾을 때는 [런북 색인](../runbooks/postgres/README.md).

| 런북 | 해당 형태 |
|---|---|
| [자동 장애 조치 실패, 주 서버 없음](../runbooks/postgres/primary-missing.md) | A, C(1대) |
| [수동 승격과 옛 주 서버 격리](../runbooks/postgres-manual-promote.md) | C(2대) |
| [서버 교체 후 원격 백업 복구](../runbooks/postgres-compose-restore.md) | C(1대) |
| [동기 대기 없음, 동기 해제와 복원](../runbooks/postgres/sync-standby-missing.md) | A, C(2대) |
| [복제 지연과 복제 슬롯 WAL 적체](../runbooks/postgres/replication-lag.md) | A, C(2대) |
| [WAL 아카이브 실패](../runbooks/postgres/wal-archive-failure.md) | A, C |
| [디스크 가득 참](../runbooks/postgres/disk-full.md) | A, C |
| [연결 고갈](../runbooks/postgres/connections-exhausted.md) | A, B, C |
| [잘못된 쓰기와 시점 복구](../runbooks/postgres-cnpg-restore.md) | A. B, C는 따로 |
| [데이터센터 전환](../runbooks/postgres-dr.md) | A. C는 따로 |
| [인증서 만료](../runbooks/postgres/certificate-expiry.md) | A, C. B는 [우리 쪽 확인](../runbooks/postgres/shared-pg.md)만 |
| [Postgres와 CNPG 업그레이드](../runbooks/postgres-upgrade.md) | A |
| [Compose 업그레이드](../runbooks/compose-upgrade.md) | C |
| [CNPG 운영자 장애](../runbooks/postgres/operator-down.md) | A |
| [복구 리허설 실패](../runbooks/postgres/restore-check-failed.md) | A, C |
| [리허설 일정과 기록](../runbooks/postgres/rehearsals.md) | A, B, C |
| [운영 팀 연락과 우리 쪽 확인](../runbooks/postgres/shared-pg.md) | B |

## 출처

- PostgreSQL: https://www.postgresql.org/support/versioning/, https://www.postgresql.org/docs/current/runtime-config-replication.html, https://www.postgresql.org/docs/current/runtime-config-wal.html
- CloudNativePG: https://github.com/cloudnative-pg/cloudnative-pg/tree/release-1.31/docs/src
- Barman Cloud Plugin: https://github.com/cloudnative-pg/plugin-barman-cloud/tree/v0.16.0/web/docs
- CNPG replica cluster와 분산 토폴로지: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/replica_cluster.md
- ValidatingAdmissionPolicy: https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/
- CNPG 볼륨 스냅샷: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/appendixes/backup_volumesnapshot.md
- pgBackRest: https://pgbackrest.org/user-guide.html, https://pgbackrest.org/configuration.html
- HAProxy: https://docs.haproxy.org/3.4/configuration.html
- CNPG 장애 조치 정족수 판정: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/internal/controller/replicas_quorum.go
- CNPG 인스턴스 상태 요청의 타임아웃: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/pkg/management/postgres/webserver/client/remote/instance.go
- PgBouncer: https://www.pgbouncer.org/config.html, https://github.com/pgbouncer/pgbouncer/blob/master/NEWS.md
- 수집: https://github.com/prometheus/node_exporter, https://kubernetes.io/docs/reference/access-authn-authz/kubelet-authn-authz/, https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/#kubelet-serving-certs
- postgres_exporter와 경보 예시: https://github.com/prometheus-community/postgres_exporter, https://samber.github.io/awesome-prometheus-alerts/rules#postgresql
- pgAudit: https://github.com/pgaudit/pgaudit
- Ceph RGW Object Lock: https://docs.ceph.com/en/latest/radosgw/s3/bucketops/, https://docs.ceph.com/en/latest/radosgw/s3/objectops/
