# ADR-0004 Postgres 사내 자체 운영

- 상태: 채택(2026-12-22 결정). 운영 형태(아래 셋 중 하나)는 `사람` 이슈에서 확정
- 날짜: 2026-12-22
- 범위: 봇 플랫폼의 Postgres 전부(runtime, ontology, temporal, langfuse). 상세 구성은 `docs/design/postgres.md`

## 맥락

- 봇 플랫폼은 클라우드 관리형 대신 사내 서버에서 직접 운영한다. Postgres도 사내에서 운영한다
- Postgres에는 관문 inbox(수신 보존), 예산 카운터, 승인 1회 실행 표시, 온톨로지 객체와 액션 기록(감사 근거), Temporal 기록이 들어간다. DB 장애가 곧 봇 플랫폼 장애다
- 사내 서버는 쿠버네티스일 수도 있고, 쿠버네티스를 쓰지 않을 만큼 작은 서버 몇 대일 수도 있다. 사내에 이미 운영 중인 공용 Postgres가 있을 수도 있다
- 배포 대상은 셋이다(ADR-0006): 사내 쿠버네티스(Helm), 쿠버네티스 없는 사내 서버(Docker Compose), 개인 맥 로컬

## 결정

### 형태 A: 사내 쿠버네티스 전용 클러스터, CloudNativePG

- CloudNativePG(CNPG) 운영자를 두고 클러스터 넷을 같은 템플릿으로 띄운다: `runtime-pg`, `ontology-pg`, `temporal-pg`(기록·visibility DB 둘), `langfuse-pg`
- 버전: CNPG 1.31(Postgres 15~19 지원), Postgres 18. Postgres 19.0은 2026-11-19에 나와 한 달 됐다. 19는 마이너 두 번 뒤나 6개월 뒤에 업그레이드 절차로 올린다
- 고가용성: 인스턴스 3개(주 1, 대기 2), 노드·영역 안티 어피니티, PodDisruptionBudget
- 동기 복제: `synchronous: {method: any, number: 1, dataDurability: required}`. CNPG 문서는 `required`를 RPO 0으로 적는다. 대기 둘 중 하나만 살아 있어도 쓰기가 계속된다
- 백업: Barman Cloud Plugin으로 원격지 S3 호환 객체 저장소에 기본 백업과 WAL 연속 보관, 시점 복구 35일. 볼륨 스냅샷을 빠른 복구용으로 병행. 내장 `barmanObjectStore`는 1.26부터 지원 중단이고 1.32에서 빠지므로 처음부터 플러그인을 쓴다
- 원격지: 다른 데이터센터 쿠버네티스에 CNPG replica cluster
- 연결 풀: CNPG `Pooler`(PgBouncer 1.26.2 이상, transaction 모드, prepared statement 사용)
- 모니터링: CNPG 내장 exporter(9187)

### 형태 B: 사내 공용 PG

- 다른 팀이 운영하는 공용 Postgres를 받아 쓴다. 아래 조건을 문서로 합의하고, RPO·RTO에 걸리는 조건을 하나라도 받아들이지 않으면 A나 C로 간다
  - Postgres 18 이상, 커밋이 대기 노드 flush 뒤 성공하는 동기 복제
  - 시점 복구 35일, 원격지 백업, 주간 복구 리허설 결과 공유
  - pgAudit(`ddl`, `role`, 액션 기록 표 `write`), 열 단위 `GRANT`와 RLS 사용 허용
  - `hostssl`·`scram-sha-256`, 서비스별 로그인 역할, 클라이언트 `verify-full`
  - 연결 수 상한(우리 PgBouncer 뒤 합계), 확장 모듈(`pgaudit`, `pg_stat_statements`)
  - 지표 공유(복제 지연, 연결, WAL 아카이브 나이, 백업 나이)
  - 장애 연락 체계와 응답 시간, 업그레이드 사전 공지, RPO·RTO 합의
- 연결 풀은 우리 쪽 PgBouncer를 같은 설정으로 둔다

### 형태 C: 쿠버네티스 없는 사내 서버, Docker Compose

- 서버 한 대(최소)나 두 대(권장)에 Postgres 18 컨테이너. 확장 목록(`pgaudit`, `pg_stat_statements`)은 A의 Postgres 이미지와 같게 맞추고 CI에서 비교한다
- 백업: pgBackRest(저장소 둘: 같은 서버 디스크와 원격지 S3 호환 저장소, 비동기 WAL 아카이브, `archive_timeout` 60초, 매일 `verify`). A의 Barman 형식과 다르므로 형태 사이 이전은 `pg_basebackup`이나 논리 덤프로 한다
- 서버 두 대면 둘째 서버에 스트리밍 대기(동기 `ANY 1`). 대기가 하나뿐이라 대기 서버가 멈추면 쓰기도 멈춘다. 런북으로 동기를 풀면 쓰기가 재개되고 그동안은 RPO 0이 아니다. 자동 장애 조치는 두지 않고 런북으로 수동 승격한다. 서버 두 대로 자동 승격을 하면 합의할 셋째 노드가 없어 두 주 노드가 생길 위험이 있다
- 운영 등급 항목: `restart: unless-stopped`, 헬스체크, 데이터·WAL 볼륨 분리, 로그 회전, 비밀값 파일 권한 0600, TLS(서버 인증서는 사내 CA), PgBouncer 컨테이너

### 세 형태 공통

- 스키마 마이그레이션: 배포 전 단계(Helm Job 또는 Compose 일회성 서비스), 전용 역할, `lock_timeout`, 확장 후 축소 순서만
- 서비스별 역할·열 권한, 클라이언트 TLS 검증, pgAudit
- 지표 수집과 경보(같은 경보 규칙 파일), 주간 자동 복구 리허설, 런북, 용량 산정
- 개인 맥 로컬은 C와 같은 Compose 파일을 로컬 값으로 띄운다(ADR-0006)

## RPO·RTO

| 장애 | 목표 RPO / RTO | A 근거 | C(서버 2대) | C(서버 1대) |
|---|---|---|---|---|
| Postgres 프로세스·인스턴스 | 0 / 2분 | 동기 복제 `required`, `failoverDelay` 0 자동 승격 | 0 / 컨테이너 재시작 1분 안(같은 서버) | 0 / 재시작 1분 안 |
| 서버(노드) 하나 | 0 / 2분 | 같음 | 0 / 수동 승격 30분(호출 응답 시간 포함). 승격 명령부터 쓰기까지는 CI에서 6초 안 | 마지막 WAL 아카이브 이후(최대 약 1~5분) / 새 서버 준비 + 원격 백업 복구, 데이터 크기에 비례해 수 시간 |
| 장애 영역(랙·전원) | 0 / 5분 | 인스턴스 셋을 서로 다른 영역에. 영역이 셋 미만이면 목표에서 뺌 | 두 서버가 다른 영역일 때만 서버 행과 같음 | 서버 행과 같음 |
| 데이터센터 | 5분 / 4시간 | WAL 원격 보관 + 원격지 replica cluster 승격 | 5분 / 원격 백업 복구 시간(리허설 값) | 같음 |
| 잘못된 쓰기·마이그레이션 | 직전 시각 / 2시간 | 새 클러스터로 시점 복구 후 표 단위로 되돌림 | 별도 컨테이너로 시점 복구 | 같음 |

- 처음 설계의 RPO·RTO는 클라우드 관리형 전제였다. 사내 운영에서는 장애 영역 수, 서버 수, 원격지 존재가 조건이라 형태별 열로 나눴다
- C(서버 1대)는 서버 장애 RPO 0과 RTO 2분을 낼 수 없다. 이 형태를 고르면 운영 목표 표를 이 값으로 낮추고 사람이 승인한다
- B는 같은 목표를 운영 팀과 합의하고, 합의하지 못한 행은 목표에서 빼고 이 ADR에 적는다
- 승격·복구 시간은 문서에 정해진 수치가 없다. 리허설로 잰 값으로 이 표를 갱신한다
- C 리허설(2026-12-23, `tests/compose-pg.sh`, CI 러너 한 대, DB 약 30MB): 서버 2대의 수동 승격은 주 서버 강제 종료부터 쓰기 재개까지 5~6초, 확인된 커밋 유실 0건. 서버 1대의 원격 백업 복구는 빈 볼륨에서 접속을 받기까지 19~20초. 호출 응답, 격리 확인, 새 서버 준비, 운영 크기의 복사 시간이 빠진 값이라 목표 30분과 「수 시간」은 그대로 둔다. 기록은 [수동 승격](../runbooks/postgres-manual-promote.md#리허설-기록)과 [백업 복구](../runbooks/postgres-compose-restore.md#리허설-기록) 런북에 있다

## 대안

| 대안 | 판단 |
|---|---|
| CloudNativePG(A 채택) | 쿠버네티스 API 하나로 고가용성, 동기 복제(RPO 0 명시), 백업 플러그인, Pooler, 지표, in-place 메이저 업그레이드(1.26부터), replica cluster. CNCF Incubating |
| Patroni(쿠버네티스 위 또는 서버 셋 + etcd) | 비교 대안. 장애 조치는 검증된 방식이지만 Patroni 문서는 동기 모드가 모든 상황에서 커밋 내구성을 보장하지 않는다고 적고, 메이저 업그레이드는 Patroni 중지 → `pg_upgrade` → DCS 정리 → 대기 재구축을 손으로 함. 서버가 셋 이상인 C에서 자동 장애 조치가 필요해지면 다시 봄 |
| 클라우드 관리형 | 사내 운영 방침과 맞지 않음 |

## 결과

- 좋아지는 것: 데이터 구성이 매니페스트·Compose 파일로 저장소에 남고 세 대상이 같은 경보 규칙과 리허설 절차를 쓴다
- 치르는 것: A는 운영자 업그레이드, 스토리지 성능, 원격지 구성을 맡는다. B는 운영 팀 일정과 합의에 묶인다. C는 서버 장애에 사람이 승격해야 하고 서버 1대면 RPO·RTO가 크게 나빠진다
- 지켜야 할 것: 데이터 구성 값을 바꾸는 PR은 복구 리허설 결과를 붙인다. 유지보수가 끝난 MinIO 커뮤니티판(저장소 archived, 소스만 배포)은 백업 저장소로 쓰지 않는다

## 출처

- PostgreSQL 버전 정책: https://www.postgresql.org/support/versioning/
- 동기 복제 `ANY`, `synchronous_commit`, `archive_timeout`: https://www.postgresql.org/docs/current/runtime-config-replication.html, https://www.postgresql.org/docs/current/runtime-config-wal.html
- CloudNativePG 1.31: https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/replication.md, https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/backup.md, https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/failover.md, https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/connection_pooling.md, https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/monitoring.md, https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/postgres_upgrades.md, https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/replica_cluster.md, https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/supported_releases.md
- Patroni: https://patroni.github.io/latest/replication_modes.html, https://patroni.github.io/latest/existing_data.html, https://patroni.github.io/latest/dcs_failsafe_mode.html
- pgBackRest: https://pgbackrest.org/user-guide.html, https://github.com/pgbackrest/pgbackrest
- PgBouncer: https://www.pgbouncer.org/config.html, https://github.com/pgbouncer/pgbouncer/blob/master/NEWS.md
- pgAudit: https://github.com/pgaudit/pgaudit
- MinIO 커뮤니티판 상태: https://github.com/minio/minio
