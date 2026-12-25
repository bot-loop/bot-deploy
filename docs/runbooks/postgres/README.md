# Postgres 장애 런북

호출을 받으면 알림 제목의 경보 이름을 아래 표에서 찾아 그 절차를 따름. 형태 A는 쿠버네티스의 CloudNativePG, B는 사내 공용 PG, C는 Docker Compose([Postgres 운영 구성](../../design/postgres.md)).

## 호출 경보

호출 등급의 경보마다 절차가 하나씩 있음. `tests/runbooks.sh`가 경보 규칙, 이 표, 런북의 제목을 대조함.

| 경보 | 런북 |
|---|---|
| `PostgresPrimaryMissing` | [주 서버 없음](primary-missing.md#postgresprimarymissing) |
| `PostgresSyncStandbyMissing` | [동기 대기 없음, A](sync-standby-missing.md#postgressyncstandbymissing) |
| `PostgresOnlySyncStandbyMissing` | [동기 대기 없음, C 서버 2대](sync-standby-missing.md#postgresonlysyncstandbymissing) |
| `PostgresWalArchiveStale` | [WAL 아카이브 멈춤](wal-archive-failure.md#postgreswalarchivestale) |
| `PostgresWalArchiveNeverSucceeded` | [WAL 아카이브 성공 없음](wal-archive-failure.md#postgreswalarchiveneversucceeded) |
| `PostgresDiskUsageCritical` | [디스크 가득 참](disk-full.md#postgresdiskusagecritical) |
| `PostgresRestoreCheckFailedRepeatedly` | [복구 리허설 연속 실패](restore-check-failed.md#postgresrestorecheckfailedrepeatedly) |
| `PostgresReplicaClusterStale` | [대기 데이터센터의 지연](../postgres-dr.md#postgresreplicaclusterstale) |
| `PostgresReplicaClusterAgeMissing` | [대기 데이터센터의 지연을 못 잼](../postgres-dr.md#postgresreplicaclusteragemissing) |
| `TemporalCertificateExpired` | [Temporal 인증서 만료](../temporal/certificate-expiry.md#temporalcertificateexpired) |
| `TemporalServiceMissing` | [Temporal 서비스의 지표 없음](../temporal/alerts.md#temporalservicemissing) |
| `TemporalFrontendErrorsHigh` | [Temporal frontend 오류](../temporal/alerts.md#temporalfrontenderrorshigh) |
| `TemporalWorkflowTasksNotPolled` | [워커 없는 봇 그룹](../temporal/alerts.md#temporalworkflowtasksnotpolled) |

## 그 밖의 장애

티켓 등급이거나 경보 없이 알게 되는 것

| 증상 | 런북 | 형태 |
|---|---|---|
| `PostgresReplicationLagHigh`, 복제 슬롯이 WAL을 붙잡음 | [복제 지연](replication-lag.md) | A, C(2대) |
| `PostgresConnectionsHigh`, `remaining connection slots are reserved` | [연결 고갈](connections-exhausted.md) | A, C |
| `PostgresDiskUsageHigh`, `PostgresVolumeFullWithin30Days` | [디스크 가득 참](disk-full.md) | A, C |
| `PostgresRestoreCheckFailed`, `PostgresRestoreCheckStale` | [복구 리허설 실패](restore-check-failed.md) | A, C |
| `CertificateExpiresWithin14Days`, TLS 접속 실패 | [인증서 만료](certificate-expiry.md) | A, C |
| `TemporalCertificateExpiresWithin14Days`, `TemporalCertificateMetricsMissing` | [Temporal 인증서 만료](../temporal/certificate-expiry.md) | A, C |
| `failed calling webhook "mcluster.cnpg.io"`, 조정이 멈춤 | [운영자 장애](operator-down.md) | A |
| 잘못된 쓰기나 마이그레이션 | [시점 복구](../postgres-cnpg-restore.md), C는 [백업 복구](../postgres-compose-restore.md#특정-시각으로-복구) | A, C |
| 서버를 잃음 | [수동 승격](../postgres-manual-promote.md), 1대면 [백업 복구](../postgres-compose-restore.md) | C |
| 데이터센터를 잃음 | [데이터센터 전환](../postgres-dr.md) | A |
| 버전을 올리다 실패 | [업그레이드](../postgres-upgrade.md), C는 [Compose 업그레이드](../compose-upgrade.md), Temporal은 [서버 업그레이드](../temporal-upgrade.md) | A, C |
| 공용 PG의 장애 | [운영 팀 연락과 우리 쪽 확인](shared-pg.md) | B |

정기 리허설과 기록은 [리허설과 장애 기록](rehearsals.md).

## 명령 준비

A의 명령은 아래 함수를 씀. `pg`에는 알림의 `cluster`를 넣음.

```sh
pg=runtime-pg
k() { kubectl -n bot-platform "$@"; }
primary() { k get cluster "$pg" -o jsonpath='{.status.currentPrimary}'; }
sql() { k exec -c postgres "$(primary)" -- psql -X -c "$1"; }
```

C는 `pg`를 같게 두고 아래 함수를 씀. 서버 2대면 `-f compose/postgres/pair.yaml`을 더함([구성](../postgres-manual-promote.md#구성)).

```sh
dc() { docker compose --env-file env/company.env --env-file env/company.private.env -f compose/compose.yaml "$@"; }
csql() { dc exec -T -u postgres "$pg" psql -X -d postgres -c "$1"; }
```

지금 울리는 경보는 Alertmanager에서 봄. 해소됐는지도 여기서 확인

```sh
k exec alertmanager-0 -- amtool --alertmanager.url=http://127.0.0.1:9093 alert query   # A
```

```sh
dc exec alertmanager amtool --alertmanager.url=http://127.0.0.1:9093 alert query   # C
```

## 공통 순서

1. 장애 기록을 열고 시각을 적음. 양식은 [리허설과 장애 기록](rehearsals.md#기록-양식)
2. 여러 경보가 함께 울리면 `PostgresPrimaryMissing`, `PostgresDiskUsageCritical`, 동기 대기 없음, WAL 아카이브 순서로 봄. 앞의 것이 뒤의 원인일 때가 많음
3. A에서는 `kubectl get cluster`의 `STATUS`와 `READY`만 믿지 않음. 대기의 WAL 볼륨이 가득 차 쓰기가 멈췄을 때도 `Cluster in healthy state`, `READY 3`이었음([첫 리허설](rehearsals.md#2026-12-25-형태-a))
4. RPO 0을 포기하거나 데이터를 버리는 단계는 「사람이 정함」으로 적어 둠. 혼자 정하지 않고 승인자를 기록에 남김
5. 손으로 바꾼 `Cluster` 값은 장애가 끝나면 되돌리거나 값 파일에 반영. Argo CD는 다음 병합 때 값 파일의 내용을 다시 적용함
