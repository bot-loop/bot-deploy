# Compose 업그레이드

- 대상: 형태 C(쿠버네티스 없는 서버)와 개인 맥의 봇 서비스, Temporal, Postgres. 쿠버네티스는 [Postgres 업그레이드](postgres-upgrade.md)와 [Temporal 서버 업그레이드](temporal-upgrade.md)
- 형태 C에는 롤링이 없어 컨테이너를 하나씩 교체하고 그동안 그 구성요소가 멈춤
- 모든 단계는 `docs/runbooks/compose-upgrade.sh`로 실행. `docker compose`와 `yq`(mikefarah v4)가 필요하고 배포에 쓰는 계정으로 저장소 루트에서 실행
- 아래 `env`는 배포할 때 주는 env 파일. 사내 서버는 `env/company.env env/company.private.env`, 맥은 `env/local.env`

## 순서

1. 이미지 다이제스트만 바꾸는 PR을 만들고 CI를 통과시켜 병합. 설정 변경은 다른 PR로 나눔
2. 맥에서 아래 해당 절을 리허설한 뒤 사내 서버에서 그 커밋을 체크아웃
3. `tests/compose.sh check env/company.env env/company.private.env`
4. 해당 절의 명령을 실행. 여러 구성요소가 바뀌었으면 `Postgres → Temporal → 봇 서비스` 순서
5. `compose/deploy.sh env/company.env env/company.private.env`. 남은 일회성 서비스를 새 이미지로 맞춤. 이미 교체한 컨테이너는 그대로 둠

`compose/deploy.sh`를 먼저 실행하면 바뀐 컨테이너가 백업 확인 없이 한꺼번에 교체됨. 이미지가 바뀐 커밋에서는 4가 끝난 뒤에만 실행함.

모든 명령이 교체 전에 확인하는 것. 하나라도 어긋나면 컨테이너를 그대로 두고 1로 끝남.

| 확인 | 기준 |
|---|---|
| 지금 컨테이너 | 실행 중이고 healthy |
| 바뀐 내용 | 이미지만. 전 이미지를 넣은 구성의 해시가 지금 컨테이너의 `com.docker.compose.config-hash`와 같아야 함 |
| 백업 | 저장소마다 지금 DB의 완료된 백업이 26시간 안. 「기본 백업 나이」 경보와 같은 값 |
| WAL | `pg-ops check`가 0. 모든 저장소에 WAL이 도착함 |

- 새 이미지가 `UPGRADE_TIMEOUT`(기본 600초) 안에 정상이 되지 않으면 전 이미지의 다이제스트로 컨테이너를 다시 만들고 1로 끝남. 스크립트를 중간에 끊으면 되돌리지 않으므로 `docker compose ps`로 상태를 보고 같은 명령을 다시 실행
- 「다른 설정도 지금 컨테이너와 다름」으로 멈추면 전 커밋에서 `compose/deploy.sh`를 실행해 설정을 맞춘 뒤 다시 실행. 첫 설치에 준 `PG_INIT=allow`나 Docker Compose 자체의 업그레이드로도 해시가 달라짐
- 스크립트가 superuser로 여는 `psql` 접속은 모두 `search_path=pg_catalog`. 앱 역할은 DB 소유자라 `public`에 `format` 같은 이름의 함수를 만들고 DB의 `search_path`도 바꿀 수 있음. 그 함수를 superuser가 부르면 앱 역할이 superuser 권한을 얻음. 손으로 앱 DB에 superuser `psql`을 열 때도 `PGOPTIONS='-c search_path=pg_catalog'`를 줌([규칙](../design/roles.md#superuser로-앱-db에-붙을-때))
- 백업이 오래됐으면 `docker compose ... exec runtime-pg-backup pg-ops backup diff`

## 봇 서비스

```sh
docs/runbooks/compose-upgrade.sh service bot-approval env/company.env env/company.private.env
```

1. `migrate-<서비스>`가 쓰는 Postgres의 백업을 확인
2. 새 이미지의 마이그레이션을 실행. 실패하면 서비스는 전 이미지로 계속 돎
3. 서비스 컨테이너 하나를 다시 만들고 헬스체크를 기다림

- 서비스가 여럿이면 하나가 끝난 뒤 다음 것을 실행. 의존하는 Postgres의 이미지가 같은 커밋에서 바뀌어 있어도 함께 교체하지 않음
- `migrate-<서비스>`가 없는 서비스는 1과 2를 건너뜀
- ClickHouse, OpenSearch처럼 쓰는 볼륨이 있는 구성요소는 거부함. Langfuse는 시작할 때 자기 스키마를 바꾸므로 이 명령을 쓰지 않음. 둘 다 이 문서의 범위 밖

### 되돌리기

```sh
docs/runbooks/compose-upgrade.sh rollback bot-approval env/company.env env/company.private.env
```

- 한 버전 전까지만. [마이그레이션 계약](../design/tasks/dp-migrate.md)이 한 버전 전 서비스가 새 스키마에서 도는 것까지만 보장함. 스키마는 되돌리지 않음
- 전 이미지는 교체에 성공했을 때 `out/compose-upgrade/`에 적음. 되돌리거나 다음 마이그레이션을 시작하면 이 기록을 지우므로 두 번 연달아 되돌릴 수 없음
- 되돌린 뒤 이미지 변경 PR도 되돌림. 그대로 두면 다음 배포가 새 이미지를 다시 올림
- 되돌린 서비스의 다음 이미지에는 축소(contract) 마이그레이션을 넣지 않음. 되돌린 배포의 확장 파일이 이미 적용돼 있어 도구가 축소를 막지 못하는데, 돌고 있는 서비스는 아직 그 열을 씀

## Temporal

```sh
docs/runbooks/compose-upgrade.sh temporal env/company.env env/company.private.env
```

1. PR을 만들기 전에 [릴리스 노트](https://github.com/temporalio/temporal/releases)를 읽음. 경로에 있는 패치 버전의 노트까지. 확인 주기와 PR에서 바꿀 파일은 [Temporal 서버 업그레이드](temporal-upgrade.md#릴리스-추적)
2. 지금 마이너의 최신 패치로 먼저 올림. 그다음 마이너 하나. 두 단계 이상이면 PR과 실행을 나눔
3. `compose/data.yaml`의 `temporal`, `temporal-schema`, `temporal-namespaces`를 같은 버전으로 바꿈. Helm 쪽 값과 `versions.yaml`도 같은 PR
4. 명령을 실행. `temporal-schema`가 두 DB의 스키마를 올린 뒤 서버를 교체하고, 새 `admin-tools`로 네임스페이스를 읽어 서버가 DB까지 답하는지 확인

- 마이너를 건너뛰거나 내리는 변경, 서버와 스키마 도구의 버전이 다른 변경은 거부
- 서버가 하나라 교체하는 동안 워크플로가 멈췄다가 이어짐. 이벤트는 inbox에 남음([ADR-0005](../decisions/0005-temporal-자체-운영.md))
- 되돌리기는 `rollback temporal`. 서버만 한 마이너 전으로 돌리고 스키마는 새 버전으로 둠. 전 이미지가 공식 `temporalio/server`면 [권한 검사](../design/temporal.md#권한)도 없어지므로 원인을 고칠 때까지만 둠. Temporal은 이웃한 마이너 사이의 호환만 보장함([공식 절차](https://docs.temporal.io/self-hosted-guide/upgrade-server))
- `numHistoryShards`는 바꾸지 않음

## Postgres 마이너

클러스터를 하나씩. `langfuse`로 시작하고 `runtime`을 마지막에.

### 서버 1대

```sh
for pg in langfuse temporal ontology runtime; do
  docs/runbooks/compose-upgrade.sh postgres $pg env/company.env env/company.private.env || break
done
```

- 재시작하는 동안 그 클러스터의 쓰기가 끊김
- 서버가 정상이 되면 `<이름>-pg-backup`도 같은 이미지로 바꾸고, 이미지에 든 확장이 더 새로우면 갱신
- 되돌리기: 이미지 변경 PR을 되돌린 커밋에서 같은 명령. 같은 메이저의 마이너끼리는 데이터 형식이 같음

### 서버 2대

A가 주 서버, B가 대기 서버. `dc`와 `pgs`는 [수동 승격 런북](postgres-manual-promote.md#구성)과 같음.

1. A에서 동기 복제를 끔. 켜 둔 채 B를 멈추면 A의 쓰기도 멈추므로 스크립트가 거부함. 다시 켤 때까지 A를 잃으면 RPO는 0이 아님

   ```sh
   for pg in $pgs; do dc exec $pg-pg-backup pg-ops sync-off || break; done
   ```

2. B에서 클러스터마다 `compose-upgrade.sh postgres <이름>`. 새 버전으로 떠서 WAL을 다시 받는 것까지 확인
3. A에서 `sync-on`
4. A에서 클러스터마다 `compose-upgrade.sh postgres <이름>`. B의 버전을 물어보고 새 버전이 아니면 거부함. 재시작하는 동안 쓰기가 끊기고, B까지 커밋되는 것을 확인하고 끝남

- B에서는 5번(`compose/deploy.sh`)을 실행하지 않음
- B는 저장소 1이 비어 있어 원격 저장소의 백업만 확인

## Postgres 메이저

새 버전의 빈 서버를 컨테이너로 하나 더 띄워 논리 복제로 따라잡게 한 뒤, 그 데이터 폴더로 전환함. 접속 주소, 인증서, 비밀번호는 그대로. 옛 데이터 폴더는 전환한 뒤에도 남음.

준비할 것

- 데이터와 WAL 디스크에 지금 DB만큼의 빈 공간. 메모리도 그 클러스터의 `<이름>_PG_MEMORY`만큼 더 씀
- 확장의 호환. [확장 모듈 호환 목록](postgres-upgrade.md#확장-모듈-호환-목록)
- 새 데이터 경로를 적은 전환 env 파일. 예: `env/runtime-major.private.env`. 경로는 절대 경로이고 폴더는 비어 있어야 함

  ```sh
  RUNTIME_PG_DATA=/srv/bot-platform/data/runtime-pg-19
  RUNTIME_PG_WAL=/srv/bot-platform/wal/runtime-pg-19
  ```

1. 복제를 시작함

   ```sh
   docs/runbooks/compose-upgrade.sh major-prepare runtime env/runtime-major.private.env env/company.env env/company.private.env
   ```

   - 옛 서버의 `wal_level`을 `logical`로 바꾸려고 한 번 재시작함. 쓰기가 잠깐 끊기므로 업무 시간을 피함
   - 새 컨테이너 `runtime-pg-next`는 네트워크 없이 옛 서버의 유닉스 소켓으로만 복제를 받음. 역할, 비밀번호, 권한, DB 설정, 스키마를 먼저 옮기고 데이터를 복사함
   - 기본 키가 없는 표, `UNLOGGED` 표, 큰 객체가 있으면 논리 복제로 옮길 수 없어 시작하기 전에 거부함
   - 첫 복사가 `UPGRADE_COPY_TIMEOUT`(기본 4시간)을 넘을 크기면 늘려서 실행
2. 전환할 때까지 마이그레이션과 `compose/deploy.sh`를 실행하지 않음. 스키마가 바뀌면 전환을 거부함. 새 컨테이너가 오래 멈추면 옛 서버에 WAL이 쌓이므로 디스크 사용률을 봄
3. 전환함. 봇 서비스를 멈추지 않아도 됨

   ```sh
   docs/runbooks/compose-upgrade.sh major-switch runtime env/runtime-major.private.env env/company.env env/company.private.env
   ```

   1. 새 서버의 통계를 만듦
   2. 옛 서버에서 앱 역할의 접속을 끊고 새 접속을 막음. 여기서부터 쓰기 중단
   3. 남은 변경이 적용되기를 기다린 뒤 시퀀스 값을 옮기고 구체화 뷰를 채움
   4. 표마다 행 수와 시퀀스 값을 대조. 다르면 접속 제한을 풀고 옛 서버로 계속 돎
   5. 복제를 지우고 새 데이터 폴더로 `runtime-pg`를 띄움. 정상이 되지 않으면 옛 이미지와 옛 폴더로 되돌림. 정상이면 쓰기 중단이 끝남
   6. 백업 저장소에 새 DB로 등록(`stanza-upgrade`)하고 전체 백업을 받음. 이 백업이 끝날 때까지는 새로 쓴 내용을 복구할 수 없음
4. 전환 env 파일의 두 줄을 `env/company.private.env`로 옮기고 `compose/deploy.sh`를 실행. 옮기기 전에 배포하면 새 이미지가 옛 데이터 폴더를 열다가 버전이 달라 시작하지 못함
5. 되돌릴 일이 없다고 정한 뒤 옛 데이터 폴더를 손으로 지움

- 6에서 멈췄으면 원인을 고치고 `major-switch`를 다시 실행. 백업 단계만 다시 돎
- 전환 전에 그만두려면 같은 인자로 `major-abort`. 전환 도중 스크립트가 끊겨 앱의 접속이 막혀 있을 때도 이 명령이 풀어 줌. 끝난 뒤 새 폴더를 비움
- 서버 2대면 전환한 뒤 대기 서버를 새로 복제함([옛 주 서버를 대기로 되돌리기](postgres-manual-promote.md#옛-주-서버를-대기로-되돌리기)의 순서로 B를 비우고 `PG_INIT=standby`). 끝나고 `sync-on`을 할 때까지 서버 장애의 RPO는 0이 아님. 이 단계는 리허설하지 않음

### 전환을 마친 뒤 되돌리기

전환한 뒤에 쓴 내용을 잃음. 스크립트는 이 단계를 하지 않고 아래 절차는 리허설하지 않음.

1. 봇 서비스와 `<이름>-pg-backup`을 멈춤
2. 이미지 변경 PR과 env의 경로를 되돌린 커밋에서 `docker compose ... up -d --no-deps --wait <이름>-pg`
3. 옛 서버에 남은 접속 제한을 풂. DB마다 `ALTER DATABASE <DB> CONNECTION LIMIT -1`
4. 백업 저장소에 옛 DB를 다시 등록(`stanza-upgrade`)하고 `compose/deploy.sh`, `pg-ops backup full`

## 리허설 기록

`tests/compose-upgrade.sh`가 실제 Compose 파일에서 Postgres, 백업, Temporal, 예시 서비스를 골라 띄우고 이 문서의 명령을 실행함. DB는 작은 시험용. 쓰기 공백은 한 줄씩 계속 커밋하는 클라이언트에서 확인된 커밋 사이의 가장 긴 간격.

2026-12-25, GitHub Actions 러너([실행 기록](https://github.com/bot-loop/bot-deploy/actions/runs/51773827831/job/160057306190))

| 대상 | 버전 | 결과 |
|---|---|---|
| 예시 서비스 | v1 → v2 → v1 | 교체, 헬스 실패 때 자동 복귀, 한 버전 되돌리기 확인 |
| Temporal | 1.32.4 → 1.33.0 | 교체 9초. 헬스 실패 때 1.32.4로 복귀 |
| Postgres 마이너, 서버 1대 | 17.11 → 17.12 | 쓰기 공백 0.8초, 확인된 커밋 77건 중 유실 0건 |
| Postgres 마이너, 서버 2대 | 17.11 → 17.12 | 쓰기 공백 5.4초, 확인된 커밋 96건 중 유실 0건 |
| Postgres 메이저, 서버 1대 | 17.12 → 18.7 | 쓰기 공백 3.0초, 확인된 커밋 214건 중 유실 0건. 전환 뒤 전체 백업까지 확인 |
| superuser 접속 | 위 전체 | 앱 역할이 `public`에 만든 `format` 함수가 마이너부터 메이저 전환까지 불리지 않음 |

## 확인 못 한 것

- 개인 맥의 전체 구성과 사내 서버에서의 리허설. 이슈 #29의 완료 조건이라 끝나면 위 표에 더함
- 운영 크기의 첫 복사 시간과 쓰기 중단. 행 수를 세는 시간이 중단에 들어가므로 큰 표가 있으면 미리 `SELECT count(*)`의 시간을 재 둠
- 실제 봇 서비스의 교체. 아직 서비스 이미지가 없어 `tests/fixtures/migrate/`의 예시 서비스로 확인
- 서버 2대에서의 메이저

## 출처

- Temporal 업그레이드와 되돌리기: https://docs.temporal.io/self-hosted-guide/upgrade-server
- 논리 복제의 제한: https://www.postgresql.org/docs/current/logical-replication-restrictions.html
- 논리 복제로 메이저 올리기: https://www.postgresql.org/docs/current/upgrading.html
- `stanza-upgrade`: https://pgbackrest.org/command.html#command-stanza-upgrade
