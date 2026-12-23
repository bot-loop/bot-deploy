# Compose 서버 2대의 Postgres 수동 승격

- 대상: 형태 C(쿠버네티스 없는 서버), 서버 2대([ADR-0004](../decisions/0004-postgres-자체-운영.md)). 서버 1대는 [백업 복구](postgres-compose-restore.md)
- 자동 장애 조치는 없음. 다수결을 할 셋째 노드가 없어 두 주 서버가 생길 수 있음
- 장애 단위는 서버 하나. 주 서버의 Postgres 하나만 못 쓰게 돼도 네 클러스터를 모두 둘째 서버로 옮김. 앱과 PgBouncer가 같은 서버의 Postgres만 가리키기 때문
- 목표: RPO 0, RTO 30분(호출 응답 포함)

## 구성

```text
서버 A(주)                              서버 B(대기)
runtime-pg ─ postgres-peer ◀─15432─ postgres-peer ─ runtime-pg
앱, PgBouncer ─▶ *-pg-rw(A)            앱과 PgBouncer는 승격할 때까지 띄우지 않음
백업 저장소 1(A의 디스크)               백업 저장소 1(B의 디스크, 승격한 뒤부터)
              └────▶ 백업 저장소 2(원격지 S3 호환) ◀────┘
```

- 두 서버 모두 `compose/compose.yaml`에 `compose/postgres/pair.yaml`을 더해 띄움. 서버마다 `env/company.private.env`에 아래 셋을 적음

| 키 | 값 |
|---|---|
| `PG_REPLICATION_ADDRESS` | 이 서버의 사설 주소. 15432~15435를 엶 |
| `PG_PEER_ADDRESS` | 상대 서버의 사설 주소 |
| `PG_PEER_SOURCE` | 상대 서버가 접속해 오는 주소나 대역. 예: `10.0.0.11/32`. 이 밖의 접속은 `postgres-peer`가 끊음 |

- 비밀값 `postgres-replication`, `postgres-backup-cipher`, `postgres-backup-s3`은 두 서버가 같아야 함. 서버 인증서는 같은 CA로 발급(`compose/tls/certs.sh issue <디렉터리> <CA 인증서> <CA 키>`)
- 아래 명령의 `dc`는 다음을 줄인 것

```sh
dc() {
  docker compose --env-file env/company.env --env-file env/company.private.env \
    -f compose/compose.yaml -f compose/postgres/pair.yaml "$@"
}
pgs='runtime ontology temporal langfuse'
```

- 새 버전 배포는 주 서버에서만 `compose/deploy.sh env/company.env env/company.private.env`. 마이그레이션이 성공한 뒤 서비스를 바꾸고, `PG_PEER_ADDRESS`가 있으면 `pair.yaml`을 스스로 더함. 대기 서버에서는 실행하지 않음([마이그레이션 계약](../design/tasks/dp-migrate.md#compose))

## 처음 만들기

1. 두 서버에서 `tests/compose.sh check --pair env/company.env env/company.private.env`
2. A에서 `PG_INIT=allow dc up -d --wait`
3. B에서 Postgres와 백업, 중계기만 띄움. 빈 볼륨이면 A에서 복제해 옴

   ```sh
   PG_INIT=standby dc up -d --wait postgres-peer runtime-pg-backup ontology-pg-backup temporal-pg-backup langfuse-pg-backup
   ```

4. A에서 동기 복제를 켬. 켜기 전에는 비동기이고 「동기 대기 없음」 경보가 남음

   ```sh
   for pg in $pgs; do dc exec $pg-pg-backup pg-ops sync-on || break; done
   ```

## 승격

### 1. 옛 주 서버 격리

- A가 응답하지 않는 것은 격리가 아님. 네트워크만 끊겼으면 A는 계속 쓰기를 받을 수 있음
- 다음 가운데 하나를 직접 확인. 화면이나 명령 결과를 장애 기록에 남김
  - 전원을 끔: 서버 관리 콘솔(IPMI 등)에서 전원 상태가 꺼짐
  - 접속할 수 있으면 A에서 `dc down`. `restart: unless-stopped`라서 컨테이너를 내리지 않고 재부팅하면 다시 뜸
  - 둘 다 안 되면 네트워크 팀이 A의 스위치 포트를 차단. 앱과 웹훅이 A로 가는 길도 막혀야 함
- 동기 복제가 켜져 있었으면 A는 대기 없이 커밋을 끝내지 못해 A에서만 성공한 쓰기가 생기지 않음. `sync-off` 상태였으면 이 보호가 없음

### 2. 승격

B에서 실행. `--isolated`에는 1에서 격리를 확인한 서버의 주소(`PG_PEER_ADDRESS`와 같은 값)를 적음

```sh
for pg in $pgs; do dc exec $pg-pg-backup pg-ops promote --isolated 10.0.0.10 || break; done
```

- 스크립트가 멈추는 경우

| 문구 | 뜻과 할 일 |
|---|---|
| `옛 주 서버의 격리를 확인한 뒤 --isolated ...` | 주소를 주지 않았거나 설정과 다름. 1을 다시 확인 |
| `옛 주 서버가 WAL을 보내고 있음` | A가 살아 있고 복제 중. 승격하지 않음 |
| `옛 주 서버가 응답함` | 복제는 끊겼지만 A의 Postgres가 접속을 받음. 1로 돌아감 |
| `postgres-peer에 접속하지 못해 ...` | A의 상태를 확인할 길이 없음. `dc up -d postgres-peer` 뒤 다시 실행 |
| `승격했지만 쓰기가 되지 않음` | `dc exec <이름>-pg-backup pg-ops status`로 `sync_names`와 역할을 확인 |

- 검사를 통과한 것은 B에서 A가 보이지 않는다는 뜻일 뿐임. 격리 확인은 사람이 함
- 중간에 멈추면 이미 승격한 클러스터는 그대로 두고 원인을 고친 뒤 남은 것만 다시 실행. 되돌리지 않음

### 3. PgBouncer 대상 변경과 앱 기동

- PgBouncer와 앱은 같은 서버의 `<이름>-pg-rw`를 부름. B에서 나머지 서비스를 띄우면 대상이 B의 새 주 서버가 됨

```sh
dc up -d --wait
dc exec pgbouncer sh -c 'PGPASSWORD="$(cat /run/secrets/runtime-pg-app-password)" psql -h 127.0.0.1 -p 6432 -U runtime -d runtime -c "SELECT pg_is_in_recovery()"'   # f
```

- `PROXY_BIND_ADDRESS`는 B의 주소. 웹훅 도메인과 UI 도메인의 DNS를 B로 바꿈
- OpenSearch, ClickHouse, SeaweedFS의 데이터는 B로 복제되지 않아 빈 상태로 시작함

### 4. 확인

- `dc exec runtime-pg-backup pg-ops status`: `standby`는 `f`, `heartbeat`가 1분 안
- 승격한 뒤 1~2분 안에 B의 백업 컨테이너가 저장소를 준비하고 전체 백업을 시작함. `pg-ops check`가 0으로 끝나면 WAL이 두 저장소에 도착함
- 「동기 대기 없음」 경보는 A가 대기로 돌아올 때까지 남음. 그동안 B를 잃으면 RPO는 0이 아니라 WAL 아카이브 간격(약 1~5분)

## 옛 주 서버를 대기로 되돌리기

A의 데이터는 버리고 B에서 새로 복제함. A에만 남은 커밋이 있을 수 있으면(`sync-off` 상태로 돌던 때) 지우기 전에 볼륨을 복사해 둠

```sh
# A에서. 서비스가 자동으로 뜨지 않게 먼저 내림
dc down
# RUNTIME_PG_DATA, RUNTIME_PG_WAL 등 8개 경로의 내용을 비운 뒤
PG_INIT=standby dc up -d --wait postgres-peer runtime-pg-backup ontology-pg-backup temporal-pg-backup langfuse-pg-backup
# B에서
for pg in $pgs; do dc exec $pg-pg-backup pg-ops sync-on || break; done
```

A를 다시 주 서버로 쓰려면 B를 격리하고 같은 절차로 승격함. 급하지 않으면 그대로 둠

## 동기 대기 없음

대기가 하나뿐이라 B가 멈추면 A의 쓰기도 멈춤. 1분 넘게 이어지면 `경보 <클러스터>: 동기 대기 없음`이 남고 백업 컨테이너가 unhealthy가 됨

1. B를 먼저 살림. `dc ps`, `dc logs runtime-pg`, `postgres-peer`의 상태를 확인. B가 돌아오면 쓰기는 저절로 이어짐
2. B를 바로 못 살리면 A에서 동기를 끔. 멈춰 있던 쓰기가 끝나고, 다시 켤 때까지 서버 장애의 RPO는 0이 아님

   ```sh
   for pg in $pgs; do dc exec $pg-pg-backup pg-ops sync-off || break; done
   ```

3. B가 돌아온 뒤 A에서 `sync-on`. 스트리밍 중인 대기가 없으면 켜지 않고 실패함

- B가 멈춘 동안의 WAL은 A에 1GB(`wal_keep_size`)까지 남고, 더 뒤처지면 B가 원격 저장소에서 읽음. 그래도 이어지지 않으면 위 「옛 주 서버를 대기로 되돌리기」처럼 새로 복제
- 동기를 끄면 되돌릴 때까지 경보가 남음. 잊지 않게 일부러 둔 것임

## 정기 점검과 업그레이드

- B를 멈추는 작업은 `sync-off` → 작업 → `sync-on` 순서. 끄지 않으면 작업하는 동안 쓰기가 멈춤
- 마이너 업그레이드는 B 먼저([Postgres 구성](../design/postgres.md#업그레이드))

## 리허설 기록

| 날짜 | 환경 | 결과 |
|---|---|---|
| 2026-12-23 | GitHub Actions 러너 한 대에 Compose 프로젝트 둘, `runtime-pg`만, 30MB 안팎의 DB. 실행 셋([1](https://github.com/bot-loop/bot-deploy/actions/runs/51189449475), [2](https://github.com/bot-loop/bot-deploy/actions/runs/51191401527), [3](https://github.com/bot-loop/bot-deploy/actions/runs/51194375439)) | 주 서버 강제 종료부터 승격한 서버에 쓰기까지 6초, 5초, 6초. 응답한 커밋 170건, 253건, 168건 가운데 유실 0건 |

- `tests/compose-pg.sh`가 PR마다 같은 절차를 돌림. 호출 응답, 전원 차단, DNS 변경 시간은 들어 있지 않음
- 사내 서버 두 대에서는 아직 해 보지 못함. 첫 리허설에서 전체 시간을 재고 이 표와 ADR-0004에 적음
