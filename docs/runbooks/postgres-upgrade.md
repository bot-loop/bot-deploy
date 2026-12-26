# CloudNativePG 업그레이드

- 대상: 형태 A의 네 클러스터와 CNPG 운영자. Compose(형태 C)는 [Compose 업그레이드](compose-upgrade.md)
- 주기: 마이너는 분기마다, 보안 수정은 바로. 메이저는 지원 종료 1년 전까지
- 저장소 루트에서 실행. `kubectl`, `yq`(mikefarah v4), `bash`가 필요
- 순서: 로컬 리허설(`tests/cnpg-upgrade.sh`) → 사내 스테이징 → 운영. 운영에서는 `langfuse-pg`로 시작하고 `runtime-pg`를 마지막에

## 이미지를 바꾸는 순서

`Cluster`의 `imageName`이 바뀌면 운영자가 바로 업그레이드를 시작함. Argo CD의 데이터 Application은 자동 동기화라 버전 PR을 먼저 병합하면 네 클러스터가 백업 확인 없이 함께 올라감. 그래서 클러스터를 먼저 올리고 PR을 나중에 병합함.

1. 버전 PR을 만듦. `values.yaml`의 `postgres.image`, `compose/postgres.yaml`, `versions.yaml`의 `postgresql`과 `platform.postgres`. CI와 리뷰를 통과시키고 병합하지 않음
2. PR의 브랜치에서 이미지 주소를 읽음

   ```sh
   IMAGE=$(yq '.images[] | select(.name == "postgresql") | .repository + ":" + .tag + "@" + .digest' versions.yaml)
   ```

3. 클러스터를 하나씩 `docs/runbooks/postgres-upgrade.sh`로 올림. 아래 마이너, 메이저 절
4. 넷이 모두 끝나면 PR을 병합. 이미 같은 값이라 동기화가 클러스터를 다시 바꾸지 않음

- 차트의 `ValidatingAdmissionPolicy`가 스크립트를 거치지 않은 이미지 변경을 거부함. 병합을 먼저 했거나, 올리는 동안 다른 PR의 동기화가 옛 이미지를 적용하려 하면 동기화가 실패하고 클러스터는 그대로임
- 앱 DB에 superuser로 붙는 `psql`은 스크립트와 아래 명령 모두 `search_path=pg_catalog`([이유](../design/roles.md#superuser로-앱-db에-붙을-때)). 앱의 표는 스키마를 적음
- 같은 PR에 Postgres 설정(`postgresql.parameters`)이나 WAL 볼륨 크기 변경을 넣지 않음. `primaryUpdateMethod: switchover`에서는 운영자가 이미지와 설정을 함께 바꾸는 것을 거부함

`start`는 아래 가운데 하나라도 아니면 아무것도 바꾸지 않고 멈춤.

| 확인 | 기준 |
|---|---|
| 원격 기본 백업 | 지금 쓰는 보관 폴더에 완료된 것이 있고 26시간 안. 「기본 백업 나이」 경보와 같은 값 |
| WAL 아카이브 | `ContinuousArchiving`이 `True` |
| 인스턴스 | 모두 준비되고 지금 이미지로 떠 있음 |
| 버전 | 같은 메이저이거나 더 높은 메이저. 대기 데이터센터의 클러스터는 같은 메이저만 |
| 전 상태 기록 | 모든 DB의 표와 확장을 읽음. 한 DB라도 실패하면 멈춤 |

행 수는 표와 구체화 뷰를 셈. 채우지 않은 구체화 뷰(`WITH NO DATA`)는 읽으면 오류가 나고 행도 없어 빼며, 전에 채워져 있던 것이 비면 「없어진 표」로 실패함.

## 마이너

서비스를 멈추지 않음. 대기 인스턴스를 하나씩 새 이미지로 바꾼 뒤 스위치오버하고 옛 주 서버를 마지막에 바꿈. 스위치오버하는 동안 쓰기가 끊기므로 업무 시간을 피함.

```sh
docs/runbooks/postgres-upgrade.sh backup langfuse-pg     # 최근 백업이 26시간 안이면 생략
docs/runbooks/postgres-upgrade.sh start langfuse-pg "$IMAGE" langfuse-pg.record
docs/runbooks/postgres-upgrade.sh finish langfuse-pg langfuse-pg.record
```

- `finish`는 이미지에 든 확장이 더 새로우면 갱신하고, 표마다 행 수가 줄지 않았는지와 확장이 이미지의 버전과 같은지 대조함
- 보관 기간이 지난 행을 지우는 작업이 그 사이에 돌면 행 수가 줄어 실패할 수 있음. 어느 표인지 보고 판단
- 되돌리기: 이전 이미지로 `start`부터 다시. 같은 메이저의 마이너끼리는 데이터 형식이 같음

## 메이저 방식 선택

| | in-place(`pg_upgrade --link`) | 새 클러스터로 논리 복제 |
|---|---|---|
| 쓰기 중단 | `pg_upgrade` + 첫 대기 인스턴스를 새로 복제하는 시간. 뒤쪽은 DB 크기에 비례 | 남은 변경 적용과 시퀀스 복사. DB 크기와 무관 |
| 리허설의 쓰기 중단 | 87초. 새 주 서버 접속까지 45초, 첫 동기 대기까지 65초 | 3초 |
| 되돌리기 | 새 버전이 쓰기 시작하면 직전 백업에서 복구 | 전환하기 전까지는 옛 클러스터가 그대로 |
| 디스크 | 지금 볼륨 안에서 | 한 벌 더 |
| 옮기지 않는 것 | 없음 | DDL, 시퀀스 값, 구체화 뷰의 내용, 큰 객체, 로그인 역할과 `GRANT`, 앱 비밀번호 |
| 전환 뒤 | 이름과 접속 정보가 그대로 | 클러스터 이름이 `<클러스터>-next`가 되어 접속 대상, 인증서, 백업 예약, 네트워크 정책을 함께 바꿔야 함 |

첫 대기를 기다리는 이유: 동기 복제가 `dataDurability: required`라 대기가 하나도 없으면 커밋이 끝나지 않음. CNPG는 메이저를 올린 뒤 대기의 볼륨을 지우고 새로 복제함.

| 클러스터 | 방식 | 3단계 볼륨 | 첫 대기를 복제하는 시간(초당 200MB, 추정) |
|---|---|---|---|
| `langfuse-pg` | in-place | 50GB | 4분 |
| `runtime-pg` | in-place | 120GB | 10분 |
| `ontology-pg` | in-place | 1,200GB | 102분 |
| `temporal-pg` | in-place | 600GB | 51분 |

- 시간은 볼륨이 가득 찼을 때의 값. `ontology-pg`의 1년 뒤 산정값 418GB면 33분
- 넷 다 in-place. 2단계는 네 클러스터를 합쳐 200GB라 가장 길어도 17분이고, 이름이 바뀌지 않아 차트와 서비스를 고칠 것이 없음
- 올리기 전에 스테이징에서 복제 속도를 재고 위 시간을 다시 계산. 허용된 중단 시간을 넘는 클러스터만 논리 복제로 바꿈
- 대기 데이터센터에서 시작한 클러스터는 `initdb` 설정이 없어 아래 논리 복제 파일을 쓸 수 없음. `temporal-pg`는 DB가 둘이라 역시 그대로 쓸 수 없음. 논리 복제가 필요해지면 DB마다 발행과 구독을 만드는 작업이 먼저임

## 메이저: in-place

**`--link`는 새 데이터 디렉터리가 옛 파일을 하드 링크로 함께 쓰는 방식이라, 새 버전이 시작된 뒤에는 옛 디렉터리로 돌아갈 수 없음.** 그 뒤의 되돌리기는 직전 백업 복구뿐이고, 업그레이드 뒤에 쓴 내용은 잃음.

1. 아래 확장 표에서 새 메이저의 버전과 올리는 방법을 확인. 표에 없는 확장을 쓰면 먼저 더함
2. 백업을 새로 받음

   ```sh
   docs/runbooks/postgres-upgrade.sh backup runtime-pg
   ```

3. 그 클러스터에 쓰는 서비스를 모두 0으로 줄임. 마이그레이션 Job과 비상 접속도 없어야 함. 행 수를 똑같이 맞춰 보므로 쓰는 서비스가 남으면 `finish`가 실패함. `<클러스터>-heartbeat`는 행을 고치기만 해서 그대로 둠

   ```sh
   kubectl -n bot-platform exec -c postgres <주 서버 파드> -- psql -c \
     "SELECT usename, application_name, count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1, 2"
   ```

4. 올림. 전 상태를 기록하고 WAL을 저장소까지 보낸 뒤 이미지와 보관 폴더(`<클러스터>-<메이저>`)를 함께 바꿈. 모든 인스턴스가 새 버전으로 준비되면 끝남

   ```sh
   docs/runbooks/postgres-upgrade.sh start runtime-pg "$IMAGE" runtime-pg.record
   ```

5. 확장을 갱신하고 없는 통계를 만든 뒤 전후를 대조. 실패하면 서비스를 켜지 않고 원인을 봄

   ```sh
   docs/runbooks/postgres-upgrade.sh finish runtime-pg runtime-pg.record
   ```

6. 서비스를 다시 켬
7. 새 기본 백업을 바로 받음. 옛 메이저의 백업으로는 업그레이드 뒤의 시점으로 복구할 수 없어, 이 백업이 끝날 때까지는 새로 쓴 내용을 되살릴 수 없음

   ```sh
   docs/runbooks/postgres-upgrade.sh backup runtime-pg
   ```

8. 통계를 모두 갱신하고 자주 쓰는 질의의 지연을 전과 비교

   ```sh
   kubectl -n bot-platform exec -c postgres <주 서버 파드> -- vacuumdb --all --analyze-only
   ```

- `backup`이 끝났는데 `start`가 백업이 없다고 멈추면 `backup`을 다시 실행. 플러그인은 다른 클러스터의 백업과 겹쳐 상태 갱신이 충돌하면 기록을 건너뜀(0.16.0 소스에서 확인)
- 표를 세는 시간도 쓰기 중단에 들어감. 큰 표가 있으면 스테이징에서 `record`의 시간을 재 둠
- `runtime-pg`가 멈춘 동안의 웹훅은 저장되지 않음. GitHub는 실패한 전송을 자동으로 다시 보내지 않으므로 끝난 뒤 저장소의 웹훅 전송 기록에서 다시 보냄
- 보관 폴더를 메이저마다 나누는 이유: `pg_upgrade`는 타임라인을 1로 되돌림. 같은 폴더에 이어 쓰면 옛 WAL을 덮어쓸 수 있음
- 이전 메이저의 폴더는 저절로 지워지지 않음. 플러그인의 보관 정책은 지금 쓰는 폴더에만 적용됨. 되돌릴 일이 없다고 정하고 `retentionPolicy`(7일)가 지나면 저장소에서 `barman/<클러스터>-<이전 메이저>`를 손으로 지움
- 이전 메이저의 `Backup` 객체는 업그레이드 직후 플러그인이 쿠버네티스에서 지움. 저장소의 백업은 남아 있고 복구에는 객체가 필요 없음

### `pg_upgrade`가 실패했을 때

`start`가 Job의 로그를 보여 주고 멈춤. 새 버전이 아직 시작하지 않았으므로 이전 이미지로 돌아갈 수 있음.

```sh
docs/runbooks/postgres-upgrade.sh revert runtime-pg
```

- 이전 이미지로 모두 준비되면 기본 백업을 새로 받음. 옛 서버가 멈추며 올린 WAL이 새 메이저의 폴더로 가서 이전 폴더의 WAL이 이어지지 않기 때문
- 원인을 고친 뒤 새 기록 파일 이름으로 `start`부터 다시
- 이미 새 버전으로 시작했으면 `revert`가 거부함. 아래로

### 새 버전으로 시작한 뒤의 되돌리기

이전 메이저의 폴더에서 [시점 복구](postgres-cnpg-restore.md)함. 목표 시각은 기록 파일의 `target`이고 그때까지의 WAL은 `start`가 저장소에 보내 둠.

```sh
OLD_IMAGE=$(grep '^image|' runtime-pg.record | cut -d'|' -f2)
export OLD_IMAGE TARGET=$(grep '^target|' runtime-pg.record | cut -d'|' -f2)
kubectl -n bot-platform get cluster runtime-pg -o yaml |
  yq '.spec.imageName = strenv(OLD_IMAGE) | .spec.plugins[0].parameters.serverName = "runtime-pg-<이전 메이저>"' |
  yq --from-file docs/runbooks/postgres-cnpg-restore.yq | kubectl apply -f -
kubectl -n bot-platform wait cluster/runtime-pg-restore --for=condition=Ready --timeout=4h
docs/runbooks/postgres-upgrade.sh record runtime-pg-restore
```

- `runtime-pg-restore`는 1인스턴스이고 백업하지 않음. 운영으로 되돌리려면 `runtime-pg`를 지우고 이 백업에서 같은 이름으로 다시 만들어야 하며, 그 절차는 리허설하지 않음
- CNPG는 `Cluster`의 메이저를 내리는 변경을 거부함

## 메이저: 논리 복제

위 표에서 논리 복제로 정한 클러스터만. 전환 뒤의 이름(`<클러스터>-next`)을 차트가 만들지 않으므로, 운영에서 쓰려면 접속 대상, 인증서, 백업 예약, 정책을 새 이름으로 바꾸는 PR이 먼저 있어야 함. 아래는 `runtime-pg`의 예이고 `tests/cnpg-upgrade.sh`가 같은 순서로 돌림.

1. 모든 표에 기본 키가 있는지 확인. 없는 표는 `UPDATE`와 `DELETE`가 복제되지 않고 실패함
2. 새 클러스터와 복제를 만듦. 스키마를 옮기고 처음 데이터를 복사한 뒤 변경을 이어서 받음. 이때부터 전환까지 스키마를 바꾸지 않음

   ```sh
   psql_on() { kubectl -n bot-platform exec -i -c postgres "$1" -- \
     env PGOPTIONS='-c search_path=pg_catalog' psql -qXAt -v ON_ERROR_STOP=1 -d runtime; }
   psql_on <주 서버 파드> <<<'ALTER ROLE runtime REPLICATION'
   kubectl -n bot-platform get cluster runtime-pg -o yaml |
     IMAGE=$IMAGE yq --from-file docs/runbooks/postgres-upgrade-logical.yq | kubectl apply -f -
   psql_on runtime-pg-next-1 <<<"SELECT srrelid::regclass, srsubstate FROM pg_subscription_rel"   # 모두 r
   ```

3. 쓰는 서비스를 0으로 줄이고 남은 변경이 다 적용됐는지 확인. `t`여야 함

   ```sh
   LSN=$(psql_on <주 서버 파드> <<<'SELECT pg_current_wal_lsn()')
   psql_on <주 서버 파드> <<<"SELECT replay_lsn >= '$LSN' FROM pg_stat_replication WHERE application_name = 'next'"
   ```

4. 시퀀스를 옮기고 구체화 뷰를 채운 뒤 전후를 대조

   ```sh
   psql_on <주 서버 파드> <<'SQL' | psql_on runtime-pg-next-1
   SELECT format('SELECT setval(%L, %s);', format('%I.%I', schemaname, sequencename), last_value)
   FROM pg_sequences WHERE last_value IS NOT NULL;
   SELECT format('REFRESH MATERIALIZED VIEW %s;', oid::regclass)
   FROM pg_class WHERE relkind = 'm' AND relispopulated ORDER BY oid;
   SQL
   docs/runbooks/postgres-upgrade.sh record runtime-pg >origin.record &&
     docs/runbooks/postgres-upgrade.sh record runtime-pg-next >next.record &&
     docs/runbooks/postgres-upgrade.sh compare origin.record next.record
   ```

5. [서비스 역할](../design/roles.md)을 새 클러스터에 만들고 권한을 다시 줌. 차트의 `DatabaseRole`은 `runtime-pg`를 가리키므로 `runtime-pg-next`로 바꾼 것을 따로 적용하고, 권한은 `bot-migrate up`을 새 클러스터에 실행해 줌. 역할을 옮기는 이 단계는 리허설하지 않음
6. 서비스의 접속 대상과 Secret을 새 클러스터로 바꿔 켬
7. 구독을 발행보다 먼저 지움. 순서를 바꾸거나 구독을 남기면 옛 클러스터의 복제 슬롯이 WAL을 붙잡음

   ```sh
   kubectl -n bot-platform delete subscription runtime-pg-next
   kubectl -n bot-platform delete publication runtime-pg-next
   ```

- 그만두려면 7을 실행하고 `runtime-pg-next`를 지운 뒤 `ALTER ROLE runtime NOREPLICATION`

## 대기 데이터센터가 있을 때

[데이터센터 전환 런북](postgres-dr.md)의 구성에서만. 이 절은 리허설하지 않음.

- 마이너: 대기를 먼저 `start`로 올리고, 주를 `start`와 `finish`로 올린 뒤 대기의 `finish`. 대기는 읽기 전용이라 확장 갱신이 주에서 복제돼 와야 `finish`가 통과함
- 메이저: 주만 위 절차로 올림. 대기의 데이터는 `pg_upgrade`로 올릴 수 없는데 CNPG가 막지 않으므로 `start`가 거부함
  1. 주 데이터센터의 클러스터가 새 폴더에 쓰기 시작하면 대기는 업그레이드 직전 시점에서 멈춤. 다시 복제할 때까지 주 데이터센터를 잃으면 그 뒤의 쓰기를 대기에서 되살릴 수 없음
  2. 주 데이터센터의 새 기본 백업(in-place 절차의 7)이 끝나고 버전 PR을 병합한 뒤, 대기에서 `kubectl --context <대기> -n bot-platform delete cluster --all`을 실행하고 차트를 다시 적용. 새 메이저의 폴더에서 처음부터 복제함

## 확장 모듈 호환 목록

`postgresql:<버전>-202612210809-standard-trixie` 이미지에서 확인(2026-12-23). `shared_preload_libraries`로 불러오는 확장은 ADR-0004의 둘뿐.

| 확장 | 17.12 | 18.7 | 19.0 | 메이저를 올릴 때 |
|---|---|---|---|---|
| `pgaudit` | 17.2 | 18.1 | 19.0 | 메이저를 건너는 갱신 스크립트가 없음. 지우고 다시 만듦. 저장하는 데이터는 없음 |
| `pg_stat_statements` | 1.11 | 1.12 | 1.13 | `ALTER EXTENSION ... UPDATE` |
| `plpgsql` | 1.0 | 1.0 | 1.0 | 할 일 없음 |

- `finish`가 위 방법대로 갱신함. `pg_upgrade`가 만드는 `update_extensions.sql`은 `pgaudit`에서 실패하므로 쓰지 않음
- 새 이미지의 표를 만드는 명령

  ```sh
  docker run --rm --entrypoint sh "$IMAGE" -c \
    'cd /usr/share/postgresql/*/extension && grep default_version pgaudit.control pg_stat_statements.control plpgsql.control; ls pgaudit--*'
  ```

- 두 이미지의 배포판이 같아야 함(`trixie`). CNPG는 배포판이 다른 이미지 사이의 메이저 업그레이드를 지원하지 않음
- 17.0~17.5에서는 `max_slot_wal_keep_size`를 정한 클러스터의 메이저 업그레이드가 실패함. 차트가 이 값을 넣으므로 17.6 이상에서 시작

## 운영자

CNPG 마이너는 약 석 달마다 나오고, 다음 마이너가 나온 뒤 석 달까지 지원됨. 1.31은 2027년 6월 무렵까지.

| 구성요소 | 지금 | 맞는 버전 |
|---|---|---|
| CNPG 운영자 | 1.31.0(차트 0.30.0) | Postgres 15~19. 쿠버네티스 1.35~1.37 지원, 1.33과 1.34는 시험만 |
| Barman Cloud Plugin | 0.16.0(차트 0.9.0) | CNPG 1.31.0과 함께 `tests/cnpg-pitr.sh`가 확인 |
| 차트의 이미지 정책 | `ValidatingAdmissionPolicy` v1 | 쿠버네티스 1.30 이상 |

1. 릴리스 노트의 「Upgrading to」 절을 읽음. 마이너를 건너뛰지 않고 하나씩 올림
2. 네 클러스터에 26시간 안의 백업이 있고 모두 정상인지 확인. `record`로 전 상태를 남김
3. `Chart.yaml`, `Chart.lock`, `values.yaml`, `versions.yaml`의 운영자 버전을 바꾸는 PR을 병합. Postgres 이미지 PR과 겹치지 않게 함. 데이터 단계도 함께 바뀌면 [업그레이드 순서](../design/tasks/dp-argocd.md#업그레이드-순서)를 따름
4. 운영자가 바뀌면 네 클러스터가 저절로 롤링되고 스위치오버함. 인스턴스 관리자가 파드 안에 있기 때문. 한꺼번에 도는 것이 부담이면 `values.yaml`의 `cloudnative-pg.config.data.CLUSTERS_ROLLOUT_DELAY`(초)로 클러스터 사이를 벌림
5. 모두 정상이 되면 `record`를 다시 남기고 `compare`

- 1.32에서 내장 `barmanObjectStore`가 빠짐. 이 차트는 플러그인만 써서 해당 없음
- 이 절은 CNPG 문서를 옮긴 것이고 리허설하지 않음

## 리허설 기록

`tests/cnpg-upgrade.sh`가 PR마다 같은 절차를 돌림. GitHub Actions 러너 한 대의 kind(노드 3개), `runtime-pg` 3인스턴스, 표 3개와 약 2만 5천 행. 쓰기 중단은 이 크기에서만 맞는 값.

| 날짜 | 올린 버전 | 방식 | 쓰기 중단 | 결과 |
|---|---|---|---|---|
| 2026-12-23 | 17.11 → 17.12 | 마이너, 스위치오버 | 13초 | 확인된 커밋 1737건 유실 0건 |
| 2026-12-23 | 17.12 → 18.7 | 새 클러스터로 논리 복제 | 3초 | 확인된 커밋 3459건 유실 0건, 행 수 일치 |
| 2026-12-23 | 17.12 → 18.7 | in-place 실패 뒤 `revert` | 재지 않음 | 17.12로 돌아옴, 행 수 일치 |
| 2026-12-23 | 17.12 → 18.7 | in-place | 87초 | 확인된 커밋 98건 유실 0건, 행 수 일치 |
| 2026-12-23 | 18.7 → 17.12 | 업그레이드 전 백업에서 `target` 시각으로 복구 | 재지 않음 | 업그레이드 직전의 행 수와 일치 |

- 실행: [51358046000](https://github.com/bot-loop/bot-deploy/actions/runs/51358046000)의 `cnpg-upgrade` 잡
- 같은 날 앞선 실행들의 쓰기 중단: 마이너 10~13초, 논리 복제 3~4초, in-place 84~85초
- 실패한 메이저는 `pg_upgrade`가 거부하는 `regproc` 열을 만들어 일으킴

## 확인 못 한 것

- 사내 스테이징의 마이너와 메이저 리허설. 이슈 #22의 완료 조건이라 스테이징이 생기면 위 표에 더함
- 운영 크기의 중단 시간. 위 추정에 쓴 초당 200MB는 재지 않은 값
- 운영자 업그레이드, Argo CD의 동기화가 정책에 막히는 모습. 정책은 `kubectl apply`로만 확인
- 업그레이드 앞뒤의 질의 지연 비교. 비교할 서비스 질의가 아직 없음

## 출처

- CNPG 메이저 업그레이드: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/postgres_upgrades.md
- 롤링과 이미지·설정 동시 변경 제한: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/rolling_update.md
- 논리 복제: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/logical_replication.md, https://www.postgresql.org/docs/current/logical-replication-restrictions.html
- 운영자 업그레이드와 지원 버전: https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/installation_upgrade.md, https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/supported_releases.md
- `pg_upgrade --link`: https://www.postgresql.org/docs/current/pgupgrade.html
- GitHub 웹훅 재전송: https://docs.github.com/en/webhooks/using-webhooks/handling-failed-webhook-deliveries
