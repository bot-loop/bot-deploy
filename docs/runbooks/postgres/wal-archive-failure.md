# WAL 아카이브 실패

명령의 `k`, `primary`, `sql`, `dc`, `csql`은 [명령 준비](README.md#명령-준비).

- 원격지에 WAL이 가지 않는 동안 데이터센터를 잃으면 그 구간을 잃음. 쓰기는 계속됨
- 보내지 못한 WAL이 `pg_wal`에 쌓임. 볼륨이 차면 쓰기도 멈추므로 남은 시간을 먼저 봄
- WAL 파일이나 `archive_status`의 파일을 지우면 안 됨. 지운 시점부터 시점 복구가 끊김

## PostgresWalArchiveStale

- 조건: 마지막 아카이브가 5분을 넘김. 원격지 RPO 5분을 지키지 못하는 중

### 1. 남은 시간

```sh
k exec -c postgres "$(primary)" -- df -h /var/lib/postgresql/wal
sql 'SELECT last_archived_wal, last_archived_time, last_failed_wal, last_failed_time, failed_count FROM pg_stat_archiver'
```

- 80%를 넘었으면 원인을 찾는 동안 [볼륨부터 늘림](disk-full.md)

### 2. 원인

```sh
k get cluster "$pg" -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].message}{"\n"}'
k logs "$(primary)" -c plugin-barman-cloud --tail=300 | grep '"logger":"barman-cloud-wal-archive"' | tail -n 5 | cut -c1-400
k get objectstore postgres-backup -o jsonpath='{.spec.configuration.endpointURL}{"\n"}'
```

| 보이는 것 | 할 일 |
|---|---|
| 접속 실패, 시간 초과 | 저장소가 응답하는지 운영하는 팀에 확인. 저장소 주소가 바뀌었으면 `postgres.backup.endpointCIDRs`도 |
| 인증서 검증 실패 | 저장소의 CA가 바뀜. `endpointCASecret` |
| `AccessDenied`, `InvalidAccessKeyId` | `postgres-backup-s3`의 키가 만료되거나 바뀜 |
| `Expected empty archive` | [아래](#postgreswalarchiveneversucceeded) |
| 용량 초과 | 버킷의 할당량. 보관 기간을 줄이기 전에 시점 복구 범위 35일을 다시 정함 |

### 3. 확인

저장소가 돌아오면 밀린 WAL을 스스로 보냄. 1분 안에 이어지지 않으면 2로 돌아감

```sh
k wait "cluster/$pg" --for=condition=ContinuousArchiving --timeout=180s
sql 'SELECT pg_switch_wal()'
sql 'SELECT last_archived_wal, last_archived_time FROM pg_stat_archiver'
```

- 장애 기록에 아카이브가 멈춘 구간을 적음. 그 구간에도 WAL은 빠짐없이 올라감

## PostgresWalArchiveNeverSucceeded

- 조건: 주 서버가 5분 동안 WAL을 하나도 보내지 못함. 승격했거나 새로 만든 주 서버
- 위의 1, 2를 그대로 하고 아래를 더 봄

| 보이는 것 | 할 일 |
|---|---|
| `Expected empty archive` | 클러스터를 새로 만들었는데 보관 폴더에 옛 아카이브가 있음. 옛 것을 지우지 말고 빈 버킷이나 새 폴더를 씀 |
| 승격하기 전부터 아카이브가 멈춰 있었음 | 저장소 문제가 이어진 것. 위의 2 |
| 오류가 없고 WAL도 안 바뀜 | heartbeat가 멈춤. `k get deployment "$pg-heartbeat"` |

## Compose

```sh
dc exec "$pg-backup" pg-ops health
dc exec "$pg-backup" pg-ops check
dc ps backup-relay
dc logs --tail 20 backup-relay
```

- `check`는 두 저장소에 WAL이 도착하는지 끝까지 확인함. 0으로 끝나면 복구된 것
- 저장소 1(같은 서버의 디스크)과 2(원격지) 가운데 어느 쪽이 실패했는지 `check`의 출력에 나옴
- 중계기가 멈췄으면 `dc up -d --wait backup-relay`. 떠 있는데 실패하면 원격 저장소, 인증서, `postgres-backup-s3`의 키
