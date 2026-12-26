# 디스크 가득 참

명령의 `k`, `primary`, `sql`, `dc`, `csql`은 [명령 준비](README.md#명령-준비).

## PostgresDiskUsageCritical

- 조건: 볼륨 사용률이 90%를 1분 넘게 넘음. 알림의 `volume`이 `-wal`(C는 `wal`)로 끝나면 WAL 볼륨, 아니면 데이터 볼륨. `cluster`가 `postgres-backup`이면 C의 백업 저장소
- 80%의 `PostgresDiskUsageHigh`와 30일 안에 찬다고 예측한 `PostgresVolumeFullWithin30Days`(둘 다 티켓)도 같은 절차. 값을 정할 때는 [용량 산정](../../design/postgres.md#용량)도 확인
- `pg_wal`의 파일을 손으로 지우면 안 됨. Postgres가 다시 뜨지 못할 수 있음

### 1. 무엇이 찼는지

```sh
for pod in $(k get pod -l "cnpg.io/cluster=$pg,cnpg.io/podRole=instance" -o name); do
  echo "$pod"; k exec -c postgres "$pod" -- df -h /var/lib/postgresql/data /var/lib/postgresql/wal
done
sql 'SELECT last_archived_time, last_failed_time, failed_count FROM pg_stat_archiver'
sql 'SELECT slot_name, active, wal_status, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS kept FROM pg_replication_slots'
sql 'SELECT datname, pg_size_pretty(pg_database_size(oid)) AS size FROM pg_database ORDER BY pg_database_size(oid) DESC'
```

| 찬 볼륨 | 원인 | 할 일 |
|---|---|---|
| WAL | 아카이브가 실패 중 | 90% 아래면 [아카이브](wal-archive-failure.md)부터. 넘었으면 2를 먼저 |
| WAL | 끊긴 대기의 슬롯이 붙잡음 | 대기를 살림([복제 지연](replication-lag.md)). WAL 볼륨의 절반을 넘으면 Postgres가 슬롯을 버림 |
| WAL | 둘 다 아님 | 쓰기가 몰림. 2 |
| 데이터 | 표가 커짐 | 2. 큰 표는 `k exec -c postgres "$(primary)" -- env PGOPTIONS='-c search_path=pg_catalog' psql -X -d <DB> -c '\dt+ public.*'` |

- 대기의 WAL 볼륨도 함께 참. 대기가 먼저 가득 차면 커밋이 멈추고 [동기 대기 없음](sync-standby-missing.md)이 울림. 이때 `kubectl get cluster`는 정상으로 보임

### 2. 볼륨 늘리기

대기까지 가득 찬 뒤에는 저장소를 되살려도 풀리지 않음. 대기는 WAL을 더 받지 못하고, 주 서버는 대기가 필요한 WAL을 지우지 못함. 볼륨을 늘려야 이어짐

```sh
kubectl get storageclass -o custom-columns='NAME:.metadata.name,EXPAND:.allowVolumeExpansion'
k get pvc -l "cnpg.io/cluster=$pg" -o custom-columns='NAME:.metadata.name,CLASS:.spec.storageClassName,REQUEST:.spec.resources.requests.storage,CAPACITY:.status.capacity.storage'
```

`EXPAND`가 `true`여야 함. WAL 볼륨은 `walStorage`, 데이터 볼륨은 `storage`. 크기는 지금의 두 배로 시작

```sh
k patch cluster "$pg" --type=merge -p '{"spec":{"walStorage":{"size":"2Gi"}}}'
k get events --field-selector involvedObject.kind=PersistentVolumeClaim --sort-by=.lastTimestamp | tail -n 5
```

- `CAPACITY`가 `REQUEST`와 같아지면 끝. 파드를 다시 띄우지 않아도 됨
- 볼륨은 다시 줄일 수 없음. 값 파일의 `postgres.clusters.<이름>.walStorageSize`나 `storageSize`를 바로 같은 값으로 고침. 고치지 않으면 다음 동기화가 옛 크기를 적용하려다 실패함
- `EXPAND`가 `false`면 운영자가 크기를 바꾸지 못함. 스토리지 팀에 확장을 요청하고, 기다리는 동안 쓰기가 많은 서비스를 멈춤

### 3. 확인

```sh
for pod in $(k get pod -l "cnpg.io/cluster=$pg,cnpg.io/podRole=instance" -o name); do
  k exec -c postgres "$pod" -- df -h /var/lib/postgresql/wal
done
sql 'SELECT application_name, state, sync_state FROM pg_stat_replication'
sql "SELECT count(*) AS waiting FROM pg_stat_activity WHERE wait_event = 'SyncRep'"
```

- 대기 둘이 `streaming`이고 `waiting`이 0이면 쓰기가 이어진 것. 쌓인 WAL은 아카이브된 뒤 체크포인트마다 줄어듦

## Compose

```sh
dc exec "$pg" df -h /var/lib/postgresql/data /var/lib/postgresql/wal /var/lib/pgbackrest
dc exec "$pg-backup" pg-ops health
csql 'SELECT last_archived_time, last_failed_time, failed_count FROM pg_stat_archiver'
```

- WAL: `pg-ops health`가 아카이브 문제를 알리면 [아카이브](wal-archive-failure.md#compose)
- 백업 저장소: 보관 기간(`POSTGRES_BACKUP_RETENTION_DAYS`)이 지난 백업은 다음 백업이 끝날 때 지워짐. 손으로 지우지 않음
- 볼륨은 서버의 경로라 서버에서 LVM이나 파티션을 늘림. 컨테이너는 다시 띄우지 않아도 됨. 가득 차서 Postgres가 멈췄으면 늘린 뒤 `dc up -d --wait "$pg"`
