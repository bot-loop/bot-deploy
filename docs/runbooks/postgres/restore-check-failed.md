# 복구 리허설 실패

명령의 `k`, `dc`는 [명령 준비](README.md#명령-준비). 리허설이 보는 것은 [복구 리허설](../../design/postgres.md#복구-리허설).

## PostgresRestoreCheckFailedRepeatedly

- 조건: 매주 도는 리허설이 두 번 이상 이어서 실패. 운영은 정상이지만 백업으로 복구하지 못할 수 있음
- 첫 실패(`PostgresRestoreCheckFailed`)와 리허설이 돌지 않음(`PostgresRestoreCheckStale`)은 티켓이고 같은 절차

### 1. 실패한 확인

A

```sh
kubectl -n bot-platform-restore-check get configmap restore-check-results -o jsonpath="{.data.${pg%-pg}}" |
  yq -p=json '{"failures": .failures, "last": .results[0]}'
k logs deployment/restore-check --tail=50
```

C

```sh
dc exec restore-check cat /var/lib/bot-metrics/restore-check.prom
dc logs --tail 50 restore-check
```

| 실패한 항목 | 뜻과 할 일 |
|---|---|
| 확인에 가기 전에 실패 | 백업이나 WAL을 읽지 못함. [WAL 아카이브](wal-archive-failure.md), 저장소의 자격 증명, 리허설 볼륨의 크기 |
| `heartbeat` | 복구한 시점이 5분 넘게 앞섬. WAL이 늦게 도착하거나 빠짐 |
| `<DB>.rows` | 표의 행 수가 다름. 운영에서 `TRUNCATE`를 했으면 정상. 아니면 백업이 빠진 것 |
| `ontology.action_log` | 감사 기록의 해시가 맞지 않음. 운영 DB에서 고쳤는지 먼저 확인하고 [시점 복구](../postgres-cnpg-restore.md)를 하기 전에 그대로 보존 |
| `ontology.definitions`, `*.schema` | 마이그레이션이 복구한 DB에 없음 |

### 2. 새 백업으로 다시

백업이 의심되면 새 기본 백업을 받고 리허설을 손으로 돌림. 운영 DB는 읽기만 함

A

```sh
kubectl create -f - <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {generateName: $pg-manual-, namespace: bot-platform}
spec: {cluster: {name: $pg}, method: plugin, pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}}
YAML
k get backup --sort-by=.metadata.creationTimestamp | tail -n 3
k exec deployment/restore-check -- /restore-check run -cluster "${pg%-pg}"
```

C

```sh
dc exec "$pg-backup" pg-ops backup full
dc exec -u postgres restore-check /opt/restore-check/restore-check run -cluster "${pg%-pg}"
```

- 리허설은 운영 DB의 WAL이 보관되기를 기다린 뒤 복구함. 빈 DB로도 5분 걸린 적이 있음
- `"ok": true`로 끝나면 연속 실패 수가 0이 되고 경보가 풀림
- 새 백업으로도 실패하면 지금 복구할 수 있는 백업이 없는 것으로 봄. 옛 백업을 지우지 않도록 보관 기간 정리를 멈추고 데이터 담당자를 부름
