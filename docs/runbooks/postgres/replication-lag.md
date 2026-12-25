# 복제 지연과 복제 슬롯

명령의 `k`, `primary`, `sql`, `dc`, `csql`은 [명령 준비](README.md#명령-준비).

- `PostgresReplicationLagHigh`(티켓): 대기가 5분 넘게 30초 이상 뒤처지거나 WAL을 받지 못함
- 대기 하나만 뒤처졌으면 쓰기는 됨. 하나 더 잃으면 [쓰기가 멈춤](sync-standby-missing.md)

## 확인

```sh
sql 'SELECT application_name, state, sync_state, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)) AS behind, replay_lag FROM pg_stat_replication'
sql 'SELECT slot_name, active, wal_status, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS kept, pg_size_pretty(safe_wal_size) AS safe FROM pg_replication_slots'
```

| 보이는 것 | 뜻과 할 일 |
|---|---|
| `active`가 `f`, `wal_status`가 `reserved`나 `extended` | 대기가 끊김. 돌아오면 슬롯이 붙잡은 WAL로 이어짐. 대기 파드와 노드를 확인 |
| `safe`가 0에 가까움, `wal_status`가 `unreserved` | `max_slot_wal_keep_size`(WAL 볼륨의 절반)를 곧 넘음 |
| `wal_status`가 `lost` | 주 서버가 WAL을 버림. 대기는 원격 저장소에서 WAL을 읽어 따라올 수 있고, 안 되면 새로 만듦 |
| `streaming`인데 `behind`가 늘어남 | 대기의 재생이 느림. 대기의 디스크와 CPU, 긴 조회를 확인 |

대기에서 재생을 막는 조회

```sh
standby=$(k get pod -l "cnpg.io/cluster=$pg,cnpg.io/instanceRole=replica" -o jsonpath='{.items[0].metadata.name}')
k exec -c postgres "$standby" -- psql -X -c "SELECT pid, usename, clock_timestamp() - xact_start AS open_for, left(query, 60) AS query FROM pg_stat_activity WHERE backend_type = 'client backend' ORDER BY xact_start NULLS LAST LIMIT 5"
```

- 슬롯을 손으로 지우지 않음. CNPG가 다시 만들고, 그 사이 대기가 필요한 WAL이 사라질 수 있음

## 대기 새로 만들기

대기의 볼륨을 버리고 주 서버에서 새로 복제함. DB 크기만큼 시간이 걸림

- 지울 인스턴스가 주 서버가 아닌지, 다른 대기가 `streaming`인지 먼저 확인. 남은 대기가 없으면 복제하는 동안 쓰기가 멈춤

```sh
standby=runtime-pg-2
[ "$standby" != "$(primary)" ] && k delete "pvc/$standby" "pvc/$standby-wal" "pod/$standby" --wait=false
k get pod -l "cnpg.io/cluster=$pg" -L cnpg.io/instanceRole -w
sql 'SELECT application_name, state, sync_state FROM pg_stat_replication'
```

## Compose 서버 2대

- 상태는 주 서버에서 `dc exec "$pg-backup" pg-ops status`
- 슬롯을 쓰지 않음. 대기가 `wal_keep_size` 1GB를 넘게 뒤처지면 원격 저장소에서 WAL을 읽음
- 이어지지 않으면 [옛 주 서버를 대기로 되돌리기](../postgres-manual-promote.md#옛-주-서버를-대기로-되돌리기)와 같은 순서로 대기의 볼륨을 비우고 새로 복제
