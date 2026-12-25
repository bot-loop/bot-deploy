# 동기 대기 없음

명령의 `k`, `primary`, `sql`은 [명령 준비](README.md#명령-준비).

## PostgresSyncStandbyMissing

- 조건: A에서 동기 대기가 5분 동안 하나도 없음. 커밋이 끝나지 않고 기다림. 읽기와 heartbeat는 됨
- 영향: 앱의 연결이 커밋에서 멈춘 채 쌓임. [연결 고갈](connections-exhausted.md)이 곧 따라옴

### 1. 확인

```sh
sql "SELECT count(*) AS waiting, max(clock_timestamp() - state_change) AS longest FROM pg_stat_activity WHERE wait_event = 'SyncRep'"
sql 'SELECT application_name, state, sync_state FROM pg_stat_replication'
k get pod -l "cnpg.io/cluster=$pg,cnpg.io/podRole=instance" -L cnpg.io/instanceRole -o wide
kubectl get nodes
for pod in $(k get pod -l "cnpg.io/cluster=$pg,cnpg.io/podRole=instance" -o name); do
  echo "$pod"; k exec -c postgres "$pod" -- df -h /var/lib/postgresql/wal
done
```

| 보이는 것 | 할 일 |
|---|---|
| 대기의 WAL 볼륨이 100% | [디스크 가득 참](disk-full.md). 파드는 `Running`이고 `READY`도 3이라 `df`를 봐야 앎 |
| 대기가 있는 노드가 `NotReady` | 노드를 되살림 |
| 대기 파드가 `1/2`이고 `cnpg.io/fencedInstances` 주석이 있음 | 아래 명령으로 정지를 풂. 누가 왜 멈췄는지 먼저 확인 |
| 대기는 떠 있는데 `pg_stat_replication`에 없음 | 대기의 `k logs <파드> -c postgres`. 이어지지 않으면 [대기 새로 만들기](replication-lag.md#대기-새로-만들기) |

```sh
k get cluster "$pg" -o jsonpath='{.metadata.annotations}{"\n"}'
k annotate cluster "$pg" cnpg.io/fencedInstances-
```

- 대기 하나만 돌아와도 멈춰 있던 커밋이 끝남

### 2. 동기 대기 요구를 풂(사람이 정함)

대기를 바로 살리지 못할 때만. 쓰기는 이어지지만 그동안 주 서버를 잃으면 응답한 커밋을 잃음

```sh
k patch cluster "$pg" --type=merge -p '{"spec":{"postgresql":{"synchronous":{"dataDurability":"preferred"}}}}'
sql 'SHOW synchronous_standby_names'
```

- 결과가 비면 풀린 것. 기다리던 커밋도 함께 끝남
- `preferred`는 대기가 돌아오면 다시 기다림. 되돌리기 전까지는 대기가 끊길 때마다 기다리지 않음

### 되돌리기

대기가 둘 다 `streaming`인 것을 본 뒤

```sh
sql 'SELECT application_name, state, sync_state FROM pg_stat_replication'
k patch cluster "$pg" --type=merge -p '{"spec":{"postgresql":{"synchronous":{"dataDurability":"required","failoverQuorum":true}}}}'
sql 'SHOW synchronous_standby_names'
```

- `required`로 돌아오면 목록에 인스턴스 이름 셋이 모두 나옴. `preferred`에서는 붙어 있는 대기만 나옴

## PostgresOnlySyncStandbyMissing

- 조건: C 서버 2대에서 하나뿐인 대기가 1분 동안 없음. 동기 복제가 켜져 있으면 쓰기가 멈춘 상태
- 절차: [수동 승격 런북의 「동기 대기 없음」](../postgres-manual-promote.md#동기-대기-없음). 대기 서버를 살리거나 `pg-ops sync-off`
- `sync-off`를 한 뒤에도 `sync-on`을 할 때까지 경보가 남음. 되돌리는 것을 잊지 않게 둔 것
- `sync-on`이 `스트리밍 중인 대기가 없음`으로 실패하면 [복제 지연](replication-lag.md#compose-서버-2대)
