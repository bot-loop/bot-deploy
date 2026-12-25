# 연결 고갈

명령의 `k`, `primary`, `sql`, `dc`, `csql`은 [명령 준비](README.md#명령-준비).

- `PostgresConnectionsHigh`(티켓): 연결이 `max_connections`(100)의 80%를 2분 넘게 넘음
- 다 차면 앱의 새 접속이 `remaining connection slots are reserved`로 거부됨. superuser 몫이 남아 있어 아래 명령은 됨
- 봇 서비스는 풀을 거치고 상한이 있음([풀 크기](../../design/postgres.md#풀-크기)). 넘치면 풀에서 기다림. Temporal, Langfuse, 마이그레이션은 바로 접속함

## 1. 누가 쓰는지

```sh
sql "SELECT usename, application_name, client_addr, state, count(*), max(clock_timestamp() - state_change) AS longest FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1, 2, 3, 4 ORDER BY 5 DESC LIMIT 15"
sql "SELECT wait_event_type, wait_event, count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1, 2 ORDER BY 3 DESC LIMIT 5"
sql "SELECT pid, usename, application_name, clock_timestamp() - xact_start AS open_for, left(query, 60) AS query FROM pg_stat_activity WHERE state LIKE 'idle in transaction%' ORDER BY xact_start LIMIT 10"
```

| 보이는 것 | 할 일 |
|---|---|
| `SyncRep` 대기가 많음 | 연결이 원인이 아님. [동기 대기 없음](sync-standby-missing.md) |
| `Lock` 대기가 많음 | 잠금을 쥔 트랜잭션을 찾아 끊음. 아래 2의 첫 명령 |
| `idle in transaction`이 오래됨 | 앱이 트랜잭션을 열어 둠. 2 |
| 한 주소의 `idle`이 많음 | 그 앱의 연결 풀 상한이 없거나 누수. 앱을 줄이거나 다시 띄움 |

풀에서 기다리는 클라이언트는 `cl_waiting`과 `maxwait`

```sh
for pod in $(k get pod -l cnpg.io/podRole=pooler -o name); do echo "$pod"; k exec -c pgbouncer "$pod" -- psql -c 'SHOW POOLS'; done
```

## 2. 끊기

끊긴 트랜잭션은 되돌려짐. 마이그레이션이나 백업의 접속이 아닌지 `application_name`을 확인

```sh
sql "SELECT pid, pg_blocking_pids(pid) AS blocked_by, left(query, 60) AS query FROM pg_stat_activity WHERE wait_event_type = 'Lock'"
sql "SELECT pid, pg_terminate_backend(pid) FROM pg_stat_activity WHERE state = 'idle in transaction' AND clock_timestamp() - state_change > interval '5 minutes'"
```

한 역할의 쉬는 연결을 모두 끊음. 누수를 고치지 않으면 다시 참

```sh
sql "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE usename = 'runtime' AND state = 'idle' AND clock_timestamp() - state_change > interval '1 minute'"
```

- `max_connections`를 급히 올리지 않음. Postgres를 다시 띄워야 하고 메모리도 더 씀. 원인이 부하라면 풀의 상한부터 봄

## Compose

`sql` 대신 `csql`로 같은 질의를 씀. 풀은 관리 화면을 열어 두지 않아 로그로 봄

```sh
csql "SELECT usename, application_name, state, count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1, 2, 3 ORDER BY 4 DESC"
dc logs --tail 20 pgbouncer
```

## B

연결 상한은 합의한 150개. 우리 쪽 역할이 쓰는 수는 [공용 PG](shared-pg.md#우리-쪽-확인)의 명령으로 보고 상한은 운영 팀에 물음
