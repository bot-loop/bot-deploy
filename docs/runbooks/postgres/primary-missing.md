# 주 서버 없음

명령의 `k`, `primary`, `sql`, `dc`, `csql`은 [명령 준비](README.md#명령-준비).

## PostgresPrimaryMissing

- 조건: 쓰기를 받는 인스턴스가 1분 동안 보이지 않음. 쓰기가 멈춘 상태로 봄
- 목표: A는 자동 장애 조치로 2분. 이 경보가 울리고 2분이 더 지나도 남아 있으면 자동 장애 조치가 실패한 것
- C 서버 2대: 주 서버를 살릴 수 없으면 [수동 승격](../postgres-manual-promote.md#승격). 서버 1대: 아래 [Compose](#compose)

### 1. 어디서 멈췄는지 확인

```sh
k get cluster "$pg" -o jsonpath='{.status.phase}: {.status.phaseReason}{"\n"}'
kubectl get nodes
k get pod -l "cnpg.io/cluster=$pg,cnpg.io/podRole=instance" -L cnpg.io/instanceRole -o wide
k get pod -l 'app.kubernetes.io/name in (cloudnative-pg, plugin-barman-cloud)' -o wide
```

| 보이는 것 | 할 일 |
|---|---|
| 상태가 `... error while interacting with plugins` | [2](#2-운영자와-플러그인-되살리기). 백업 플러그인에 닿지 못하면 운영자는 장애 조치도 하지 않음 |
| 운영자 파드가 없거나 준비되지 않음 | [2](#2-운영자와-플러그인-되살리기) |
| 노드 둘 이상이 `NotReady` | 2를 한 뒤 [3](#3-정족수-부족) |
| 인스턴스 파드가 다시 뜨기를 되풀이함 | `k logs <파드> -c postgres --previous`. `No space left on device`면 [디스크 가득 참](disk-full.md) |

- `NotReady` 노드의 파드는 5분 가까이 `Running`으로 보임. 노드 상태와 함께 읽음

### 2. 운영자와 플러그인 되살리기

`NotReady` 노드에 걸린 운영자와 플러그인 파드를 지워 살아 있는 노드에 다시 띄움. 데이터가 없는 파드라 강제로 지워도 됨. Postgres 파드에는 이 명령을 쓰지 않음

```sh
for node in $(kubectl get nodes --no-headers | awk '$2 ~ /^NotReady/ {print $1}'); do
  k delete pod -l 'app.kubernetes.io/name in (cloudnative-pg, plugin-barman-cloud)' \
    --field-selector "spec.nodeName=$node" --grace-period=0 --force
done
k get pod -l app.kubernetes.io/name=plugin-barman-cloud -o wide
```

플러그인 파드 하나가 준비되면 운영자를 다시 띄움. 그대로 두면 재시도 간격이 늘어나 있어 몇 분을 더 기다림

```sh
k delete pod -l app.kubernetes.io/name=cloudnative-pg
```

- 노드가 모자라면 둘째 파드는 `Pending`으로 남음. 하나만 떠도 됨
- 남은 대기에 정족수가 있으면 여기서 승격이 끝남. 주 서버가 바뀌었는지 `primary`로 확인

### 3. 정족수 부족

주 서버와 대기 하나를 함께 잃으면 운영자는 승격하지 않음. 응답한 커밋이 잃어버린 대기에만 있을 수 있기 때문

```sh
k logs -l app.kubernetes.io/name=cloudnative-pg --tail=400 | grep -i 'quorum\|failover' | tail -n 5
k get failoverquorum "$pg" -o jsonpath='{.status}{"\n"}'
```

- `Strong consistency check failed. Preventing failover.`가 정족수 부족
- 노드부터 되살림. 옛 주 서버나 잃은 대기 가운데 하나만 돌아와도 자동으로 이어지고 커밋을 잃지 않음

### 4. 남은 대기를 강제로 승격(사람이 정함)

노드가 RTO 안에 돌아오지 않을 때만. 응답한 커밋을 잃을 수 있음

1. 남은 대기가 어디까지 받았는지 확인하고 기록. `standby`에는 살아 있는 노드의 인스턴스 이름

   ```sh
   standby=runtime-pg-3
   k exec -c postgres "$standby" -- psql -X -c 'SELECT pg_is_in_recovery(), pg_last_wal_receive_lsn(), pg_last_xact_replay_timestamp()'
   ```

2. 잃은 노드 둘을 격리. 전원을 끄거나 네트워크 팀이 스위치 포트를 차단. 두 노드가 서로 통신하면 옛 주 서버가 옛 대기와 함께 커밋을 계속 받을 수 있음
3. 정족수 확인과 동기 대기 요구를 끔. 대기가 하나도 없어 끄지 않으면 승격한 뒤에도 쓰기가 멈춤

   ```sh
   k patch cluster "$pg" --type=merge -p '{"spec":{"postgresql":{"synchronous":{"dataDurability":"preferred","failoverQuorum":false}}}}'
   k get cluster "$pg" -w -o custom-columns='PRIMARY:.status.currentPrimary,TARGET:.status.targetPrimary,PHASE:.status.phase'
   ```

4. `PRIMARY`가 바뀌면 [확인](#5-확인). 노드를 되살려 대기가 붙으면 [동기 대기 요구를 되돌림](sync-standby-missing.md#되돌리기). 그때까지 서버 장애의 RPO는 0이 아님

- 옛 인스턴스는 돌아오면 운영자가 새 주 서버에 맞춰 대기로 붙임. 붙지 못하면 [대기 새로 만들기](replication-lag.md#대기-새로-만들기)
- 노드가 돌아오지 않으면 그 노드의 볼륨을 쓰는 대기는 `Pending`으로 남음. 같은 절차로 새로 만듦

### 5. 확인

```sh
sql 'SELECT pg_is_in_recovery(), clock_timestamp() - at AS heartbeat_age FROM ops.heartbeat'
sql 'SELECT application_name, state, sync_state FROM pg_stat_replication'
```

- `pg_is_in_recovery`가 `f`이고 `heartbeat_age`가 1분 안이면 앱의 접속 경로로 쓰기가 됨. heartbeat 파드가 잃은 노드에 있었으면 다른 노드에 다시 뜰 때까지 5분쯤 늦음
- 경보가 풀렸는지 확인. 승격한 주 서버의 첫 WAL 아카이브가 늦으면 [WAL 아카이브 성공 없음](wal-archive-failure.md#postgreswalarchiveneversucceeded)이 이어서 울릴 수 있음

## Compose

서버 1대이거나, 서버는 살아 있고 Postgres만 멈췄을 때

```sh
dc ps -a "$pg" "$pg-backup"
dc logs --tail 50 "$pg"
dc up -d --wait "$pg"
csql 'SELECT pg_is_in_recovery(), clock_timestamp() - at AS heartbeat_age FROM ops.heartbeat'
```

- `데이터 볼륨이 비어 있음`이면 디스크가 붙지 않은 것. `PG_INIT`을 주지 않고 마운트부터 확인
- 로그에 `No space left on device`면 [디스크 가득 참](disk-full.md)
- 볼륨이 깨졌거나 서버를 잃었으면 [백업 복구](../postgres-compose-restore.md)
