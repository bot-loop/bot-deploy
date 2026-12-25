# Temporal 서버 업그레이드

- 대상: 쿠버네티스의 Temporal 서버와 admin-tools. Compose는 [Compose 업그레이드](compose-upgrade.md#temporal), Web UI는 [따로](#web-ui)
- 순서: 로컬 리허설(`tests/temporal-upgrade.sh`, `tests/compose-upgrade.sh`) → 사내 스테이징 → 운영
- 저장소 루트에서 실행. `kubectl`, `helm`, `yq`(mikefarah v4), `bash`가 필요. 먼저 `helm dependency build charts/bot-platform`
- 버전 정책은 [ADR-0005](../decisions/0005-temporal-자체-운영.md): 지금 마이너의 최신 패치로 맞춘 뒤 마이너 하나

## 릴리스 추적

| 항목 | 내용 |
|---|---|
| 담당 | 플랫폼 운영 담당 한 명. 분기 첫 주에 [Postgres 리허설](postgres/rehearsals.md)의 담당과 함께 이슈로 정함. 이름은 문서에 적지 않음 |
| 주기 | 매월 첫 주에 [릴리스 목록](https://github.com/temporalio/temporal/releases)을 읽고 업그레이드 이슈를 만들거나 「올릴 것 없음」을 남김. GitHub의 릴리스 알림도 켬 |
| 보안·데이터 유실 수정 | 나온 주에 패치 |
| 일반 패치 | 매월 확인할 때 |
| 새 마이너 | 첫 패치(`x.y.1`)가 나온 뒤. 늦어도 그다음 마이너가 나오기 전 |
| 하한 | Temporal은 최근 마이너 셋에만 패치를 냄. 지금 버전이 셋 밖으로 나가면 보안 수정도 받지 못함 |

- 2026년의 마이너는 1.31(4월), 1.32(9월), 1.33(12월). 정해진 간격은 없음
- 주기는 시작값. 첫 분기의 기록으로 고침

## 1. 올릴 경로와 PR

1. 지금 버전과 그 마이너의 최신 패치를 봄. 다르면 최신 패치까지가 첫 번째 업그레이드

   ```sh
   kubectl -n bot-platform exec deployment/bot-platform-temporal-admintools -- temporal operator cluster describe -o json | yq -p=json .serverVersion
   crane ls docker.io/temporalio/server | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 20
   ```

2. 다음 마이너의 최신 패치로 올림. 둘 이상 떨어져 있으면 마이너마다 PR과 실행을 나눔
3. 건너뛰는 패치까지 경로의 [릴리스 노트](https://github.com/temporalio/temporal/releases)를 모두 읽음. 볼 것은 스키마 변경, 기본값이 바뀐 동적 설정, 거쳐야 하는 중간 버전. 노트가 다른 순서를 요구하면 그 순서를 따름
4. PR 하나에 이미지 변경만 넣음. 설정과 차트 버전 변경은 다른 PR로 먼저 배포함

| 파일 | 바꿀 것 |
|---|---|
| `temporal-server/go.mod`, `go.sum` | `go.temporal.io/server` |
| `temporal-server/Dockerfile` | 공식 이미지의 태그와 다이제스트 |
| `temporal-server/authz/` | 새 API의 분류. `TestEveryAPIIsClassified`가 빠진 것을 알려 줌([권한](../design/temporal.md#권한)) |
| `versions.yaml` | `platform.temporal`, `server`, `admin-tools` |
| `charts/bot-platform/values.yaml`, `compose/data.yaml` | 같은 태그와 다이제스트 |
| `tests/compose-upgrade.sh` | `server_first`, `tools_first`를 지금 운영 버전으로. 두 리허설이 함께 씀 |

- 서버 이미지의 다이제스트는 브랜치에 push하면 발행됨([서버 이미지](../design/temporal.md#서버-이미지))
- CI와 리뷰를 통과시키고 **병합하지 않음**. Argo CD의 데이터 Application은 자동 동기화라, 먼저 병합하면 백업과 마이너 간격을 확인하지 않은 채 스키마와 네 서비스가 함께 바뀜

## 2. 확인

PR의 브랜치에서 실행. 값 파일은 배포에 쓰는 것 전부를 같은 순서로 줌.

```sh
argocd app set bot-platform-data --sync-policy none     # 올리는 동안 다른 PR의 동기화가 전 이미지로 되돌리지 않게
VALUES="values-company.yaml <사내 값 저장소>/bot-platform/values-company.private.yaml"
docs/runbooks/postgres-upgrade.sh backup temporal-pg     # 26시간 안의 백업이 있으면 생략
docs/runbooks/temporal-upgrade.sh check $VALUES
```

`check`와 `upgrade`는 아래 가운데 하나라도 아니면 아무것도 바꾸지 않고 1로 끝남.

| 확인 | 기준 |
|---|---|
| 버전 | 같은 마이너의 같거나 높은 패치, 또는 바로 다음 마이너. 건너뛰기, 내리기, 메이저 변경은 거부 |
| 스키마 도구 | `admin-tools`와 서버의 버전이 같음 |
| 지금 서버 | 네 서비스의 이미지가 같고 모든 파드가 준비됨 |
| 바뀌는 내용 | 이미지만. 렌더링한 차트에 지금 이미지를 넣어 `kubectl diff`로 비교 |
| 앞선 스키마 Job | 돌고 있지 않음 |
| `temporal-pg` | 26시간 안의 원격 기본 백업, WAL 아카이브 정상 |

사람이 볼 것

- [Temporal 경보](temporal/alerts.md)가 울리고 있지 않음
- 릴리스 노트가 `executions_visibility`를 다시 만든다고 하면 표 크기의 두 배만큼 디스크 여유. 만드는 동안 목록과 검색이 느려지거나 실패함
- 업무 시간 밖. history를 바꾸는 동안 요청이 늦어짐

## 3. 올리기

```sh
docs/runbooks/temporal-upgrade.sh upgrade $VALUES
```

| 단계 | 하는 일 | 넘어가는 조건 | 실패하면 |
|---|---|---|---|
| 1 | 위 확인 | 모두 통과 | 바뀐 것 없음 |
| 2 | Job `bot-platform-temporal-schema-upgrade`가 새 `admin-tools`로 기록 DB와 visibility DB의 스키마를 올림 | Job 완료 | 로그를 내고 멈춤. 서버는 전 이미지로 계속 돎 |
| 3 | `frontend` → `worker` → `matching` → `history` 순서로 한 서비스씩 롤링 | 그 서비스의 파드가 모두 새 이미지로 준비되고, frontend를 거쳐 두 DB를 읽음 | 바꾼 서비스를 모두 전 이미지로 되돌리고 멈춤 |
| 4 | `admintools`를 새 이미지로 | 같음 | 같음 |

- 서버는 시작할 때 스키마 버전을 보고, 자기 버전보다 낮으면 뜨지 않음. 스키마가 먼저인 이유
- history가 마지막인 이유: 다시 뜰 때 shard가 옮겨 다녀 네 서비스 가운데 영향이 가장 큼. 순서는 공식 문서가 흔한 예로 든 것
- 스키마 Job은 한 번만 시도함. 실패한 뒤 자동으로 다시 돌면 원인이 되는 첫 로그가 사라짐
- 스키마 Job을 기다리는 시간은 `SCHEMA_TIMEOUT`(기본 14,400초). 넘으면 스크립트만 끝나고 Job은 계속 돎. 표를 다시 만드는 중이면 멈췄을 때 처음부터 다시 하므로 지우지 않음. 이미지를 받지 못하는 것처럼 파드가 시작하지 못한 경우에만 `kubectl -n bot-platform delete job bot-platform-temporal-schema-upgrade`로 지우고 다시 실행
- 서비스 하나를 기다리는 시간은 `UPGRADE_TIMEOUT`(기본 600초)

### 스키마 Job이 실패했을 때

1. 출력에 나온 SQL 오류를 봄. 전체 로그는 `kubectl -n bot-platform logs job/bot-platform-temporal-schema-upgrade --all-containers --ignore-errors`
2. 원인을 고친 뒤 `upgrade`를 다시 실행. 도구는 DB에 적힌 버전 다음부터 이어서 적용함
3. 바로 고칠 수 없으면 전 서버로 둔 채 이슈를 만듦. 이미 적용된 표나 열을 손으로 되돌리지 않음

## 4. 올린 뒤 확인

```sh
tctl() { kubectl -n bot-platform exec deployment/bot-platform-temporal-admintools -- temporal "$@"; }
tctl operator cluster describe -o json | yq -p=json .serverVersion
tctl workflow count -n bot-runtime --query 'ExecutionStatus = "Running"'
tctl workflow list -n bot-runtime --query 'ExecutionStatus = "Running"' --limit 5
```

1. 버전이 올린 버전과 같음
2. 올리기 전에 돌던 실행 하나를 골라 이어서 진행하거나 끝나는지 봄
3. 30분 동안 [Temporal 경보](../design/temporal.md#지표와-경보)가 울리지 않음. 새 API를 권한 표에 넣지 않았으면 `TemporalRequestDenied`가 울림
4. PR을 병합하고 동기화를 되돌림. 이미지가 이미 같아 서버 파드는 다시 뜨지 않음. 차트의 스키마 Job과 네임스페이스 Job은 새 이미지로 한 번 더 돌고 바꿀 것 없이 끝남([이유](../design/tasks/dp-argocd.md#temporal-스키마-job))

   ```sh
   argocd app sync bot-platform-data && argocd app wait bot-platform-data --sync --health
   argocd app sync bot-platform        # 자동 동기화를 다시 켬
   ```

5. 다음 마이너가 남았으면 하루 이상 지켜본 뒤 1부터 다시
6. 아래 [리허설 기록](#리허설-기록)에 줄을 더함

## 되돌리기

```sh
docs/runbooks/temporal-upgrade.sh rollback
```

- 이미지를 `upgrade`를 시작하기 전으로 돌림. 스키마는 새 버전 그대로. 바로 앞 마이너의 서버는 새 스키마에서 돎
- 한 번 전까지만. 전 이미지는 Deployment의 주석 `bot-platform/temporal-previous-image`에 있고, 되돌리거나 다음 `upgrade`를 시작하면 지움
- `upgrade`가 도중에 끊겨 서비스마다 이미지가 다를 때도 이 명령으로 맞춘 뒤 다시 올림
- 병합한 뒤라면 `argocd app set bot-platform-data --sync-policy none`을 먼저 실행하고, 되돌린 뒤 PR도 되돌림
- DB를 백업으로 되돌리는 것은 [시점 복구](postgres-cnpg-restore.md). 그 시각 뒤의 실행 기록을 잃으므로 서버를 되돌려도 풀리지 않을 때만

## Web UI

- 서버와 따로 나옴([릴리스](https://github.com/temporalio/ui/releases)). 서버를 올리고 확인이 끝난 뒤 다른 PR로 올림
- 상태가 없어 보통의 PR 병합으로 충분함

## 리허설 기록

`tests/temporal-upgrade.sh`가 PR마다 이 문서의 명령을 돌림. kind 노드 4개, 서버는 사내 레플리카 수(서비스마다 3개)와 mTLS, `temporal-pg`는 1인스턴스. 쉬지 않는 워크플로 다섯과 1초마다 새로 시작하는 워크플로를 돌리는 채로 올림.

| 날짜 | 환경 | 구간 | 걸린 시간 | 쉬지 않는 워크플로의 가장 긴 공백 | 새 워크플로의 완료 사이 |
|---|---|---|---|---|---|
| 2026-12-26 | [CI의 kind](https://github.com/bot-loop/bot-deploy/actions/runs/51832367954/job/160243911084) | 1.32.4 → 1.33.0 | 37초 | 5.6초 | 4.8초 |
| 2026-12-26 | 같은 실행 | 1.33.0 → 1.32.4 되돌리기 | 36초 | 2.2초 | 2.1초 |
| 2026-12-26 | 같은 실행 | 1.32.4 → 1.33.0 다시 | 61초 | 4.1초 | 3.4초 |

- 새 워크플로 679건을 시작해 679건이 끝남. 다시 보낸 시작 요청과 실패는 0건
- 같은 날 앞선 CI 실행 둘에서는 첫 업그레이드가 36초와 64초, 가장 긴 공백이 7.2초와 9.4초. 실행마다 이만큼 달라짐
- 올리기 전에 시작한 워크플로 하나가 스키마 실패, 되돌리기, 재시도를 모두 거친 뒤 끝난 것을 같은 테스트가 확인함
- 거부와 중단을 확인한 것: 백업 없음, 마이너 둘 건너뛰기, 내리기, 메이저 변경, 도구와 서버의 버전 차이, 설정이 섞인 변경, 스키마 Job 실패, 받을 수 없는 새 이미지, 도중에 끊긴 스크립트
- 앞 마이너는 권한 검사가 없는 공식 이미지. 이 저장소의 서버 이미지가 1.33.0부터라 앞 버전이 없음
- Compose의 같은 구간은 [Compose 업그레이드](compose-upgrade.md#리허설-기록)

## 확인 못 한 것

- 사내 스테이징의 리허설. 이슈 #37의 완료 조건이라 스테이징이 생기면 위 표에 더함
- 이 저장소의 서버 이미지끼리의 업그레이드와 패치 맞춤. 다음 버전이 나오면 같은 테스트가 돌림. 지금은 `check`가 패치를 받아들이는 것까지만 확인
- 운영 크기의 스키마 변경 시간과 실제 부하에서의 지연

## 출처

- 업그레이드 순서, 스키마 호환, 서비스 순서: https://docs.temporal.io/self-hosted-guide/upgrade-server
- 지원하는 마이너: https://docs.temporal.io/temporal-service/temporal-server#versions-and-support
- 체크리스트: https://docs.temporal.io/self-hosted-guide/production-checklist
