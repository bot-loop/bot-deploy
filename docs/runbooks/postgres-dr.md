# CloudNativePG 데이터센터 전환

- 대상: 형태 A(사내 쿠버네티스)에서 데이터센터 하나를 통째로 잃었거나 점검으로 비울 때. 구성과 이유는 [원격지 replica cluster](../design/postgres.md#원격지-replica-cluster)
- 노드나 주 서버 하나를 잃은 장애는 자동 승격이 처리함. 잘못된 쓰기는 [시점 복구](postgres-cnpg-restore.md)
- 자동 전환은 없음. 사람이 옛 주 데이터센터의 격리를 확인한 뒤 승격
- 목표: RPO 5분, RTO 4시간(호출 응답 포함)

## 구성

```text
데이터센터 main(주)                        데이터센터 remote(대기)
앱 ─▶ *-pg-rw ─▶ Cluster 넷                Cluster 넷(읽기 전용), 앱은 띄우지 않음
                 │ WAL, 백업                  │ WAL, 백업          ▲ WAL 읽기
                 ▼                            ▼                    │
              버킷 main ──────────────────────┼────────────────────┘
                                           버킷 remote
```

- 예시의 이름은 `main`, `remote`. 두 버킷은 주 데이터센터를 잃어도 읽을 수 있는 곳에 둠
- 아래에서 값 파일은 데이터센터마다 따로 둔 `values-company.private.yaml`. 적용은 `helm upgrade`(Argo CD면 값 저장소에 커밋)

```sh
apply() {   # apply <kubectl 컨텍스트> <그 데이터센터의 값 파일>
  helm upgrade bot-platform charts/bot-platform -n bot-platform --kube-context "$1" -f values-company.yaml -f "$2"
}
```

## 처음 만들기

1. 저장소 계정: 데이터센터마다 자기 버킷은 읽기·쓰기, 상대 버킷은 읽기·목록만. 상대 저장소의 키가 다르면 `access-key`, `secret-key`가 든 Secret을 따로 만들고 이름을 `peerStore.credentialsSecret`에 적음
2. `main`의 값에 다음을 더해 적용

   ```yaml
   postgres:
     replica:
       self: main
       peer: remote
       primary: main
       peerStore:
         endpointURL: https://<remote 버킷이 있는 저장소>
         bucket: <remote의 버킷>
         endpointCIDRs: [<저장소 주소>/32]
   ```

3. 이 구성이 들어오기 전에 만든 클러스터면 `main`에서 한 번 실행. 지연 지표가 heartbeat를 읽는 권한이고 `remote`에는 복제로 전해짐

   ```sh
   for pg in runtime ontology temporal langfuse; do
     kubectl --context <main> -n bot-platform exec -c postgres "$(kubectl --context <main> -n bot-platform get cluster $pg-pg -o jsonpath='{.status.currentPrimary}')" -- \
       psql -c 'GRANT USAGE ON SCHEMA ops TO pg_monitor' -c 'GRANT SELECT ON ops.heartbeat TO pg_monitor'
   done
   ```

4. `main`에서 네 클러스터의 원격 백업이 하나씩 끝났는지 확인: `kubectl -n bot-platform get backup`
5. `remote`의 값에 다음을 적고 [설치 단계](../design/tasks/dp-umbrella.md#설치-명령)대로 설치. Secret은 `main`과 같은 이름으로 먼저 만듦

   ```yaml
   workloads:
     enabled: false
   postgres:
     backup:
       bucket: <remote의 버킷>      # 빈 버킷이어야 함
     replica:
       self: remote
       peer: main
       primary: main
       peerStore:
         endpointURL: https://<main 버킷이 있는 저장소>
         bucket: <main의 버킷>
         endpointCIDRs: [<저장소 주소>/32]
   ```

6. `kubectl --context <remote> -n bot-platform get cluster`가 모두 준비 상태이고 다음 값이 5분 안인지 확인

   ```sh
   kubectl --context <remote> -n bot-platform exec -c postgres runtime-pg-1 -- psql -c 'SELECT pg_is_in_recovery(), clock_timestamp() - at FROM ops.heartbeat'
   ```

- `workloads.enabled: false`는 처음부터 대기로 만든 데이터센터에만 씀. 앱이 돌던 데이터센터에 적용하면 Langfuse의 S3 볼륨처럼 차트가 만든 데이터가 지워짐
- `remote`에는 승격한 뒤 앱을 모두 띄울 만큼의 노드 자원이 있어야 함

## 데이터센터를 잃었을 때

### 1. 격리 확인

- `main`이 응답하지 않는 것은 격리가 아님. `remote`와의 회선만 끊겼으면 `main`은 계속 쓰기를 받고 있음. 이때 승격하면 두 데이터센터에 서로 다른 쓰기가 생김
- 다음 가운데 하나를 직접 확인하고 결과를 장애 기록에 남김
  - `main`의 쿠버네티스 노드 전원이 꺼짐(서버 관리 콘솔)
  - 접속할 수 있으면 `main`에서 `Cluster`를 모두 멈춤: `kubectl --context <main> -n bot-platform annotate cluster --all cnpg.io/fencedInstances='["*"]'`
  - 둘 다 안 되면 네트워크 팀이 `main`의 바깥 회선을 차단. 앱 사용자, 웹훅, 백업 저장소로 가는 길이 모두 막혀야 함
- 전원이 돌아오면 `main`이 다시 주로 뜨므로 격리는 [다시 붙이기](#옛-주-데이터센터-다시-붙이기)까지 유지

### 2. 남은 WAL 확인

```sh
docs/runbooks/postgres-dr-check.sh <remote>
```

- 2분 동안 heartbeat가 그대로면 종료 코드 0. 출력의 마지막 heartbeat가 데이터가 남아 있는 시각이고, 그때부터 장애까지가 잃는 구간. 장애 기록에 적음
- `WAL이 계속 도착함`이면 `main`이 살아 있거나 재생이 덜 끝난 것. 1로 돌아가거나 기다렸다가 다시 실행
- 이 확인이 통과해도 격리됐다는 뜻은 아님. `main`이 저장소에 쓰지 못할 뿐 살아 있을 수 있음

### 3. 승격

`remote`의 값에서 `primary`를 바꾸고 1에서 격리를 확인한 데이터센터의 이름을 `isolated`에 적어 적용

```yaml
postgres:
  replica:
    primary: remote
    isolated: main
```

| 문구 | 뜻과 할 일 |
|---|---|
| `승격 거부: 주 데이터센터 main의 격리를 확인하지 않음` | `isolated`가 없거나 다름. 1을 다시 확인 |
| `isolated "…"는 상대 데이터센터 "…"여야 함` | 이름을 잘못 적음 |
| `대기 데이터센터에는 postgres.replica.isolated와 promotionTokens를 두지 않음` | `primary`를 함께 바꾸지 않음 |

- 네 클러스터를 함께 승격. 하나만 옮기면 앱이 두 데이터센터에 걸침
- 승격한 뒤에는 되돌리지 않음. `main`에는 전해지지 않은 쓰기가 남아 있을 수 있어 새로 복제해야 함

### 4. 확인

```sh
kubectl --context <remote> -n bot-platform get cluster
kubectl --context <remote> -n bot-platform exec -c postgres runtime-pg-1 -- psql -c 'SELECT pg_is_in_recovery(), at FROM ops.heartbeat'   # f, 1분 안
```

- heartbeat는 전용 역할로 `*-pg-rw`에 `verify-full`로 접속해 쓰므로, 시각이 움직이면 접속 경로와 서버 인증서가 맞음. 역할의 비밀번호는 승격한 뒤에 CNPG가 만들어 파드가 그때까지 기다림. 앱 역할의 비밀번호는 확인하지 않음

### 5. 연결 대상 변경

1. `remote`의 값에서 `workloads` 절을 지우고 적용. Temporal, Langfuse, OpenSearch와 서비스가 뜨고, 접속 이름 `<클러스터>-pg-rw`가 같아서 `remote`의 새 주 서버에 붙음
2. 웹훅과 UI 도메인의 DNS를 `remote`의 인그레스로 바꿈
3. OpenSearch, ClickHouse, Langfuse의 S3 데이터는 복제하지 않아 빈 상태로 시작함
4. 잃은 구간에 들어온 웹훅은 GitHub와 Jira에서 다시 보냄. 그 구간의 액션 기록은 외부 시스템의 기록과 대조

- `<클러스터>-pg-app` Secret은 승격할 때 CNPG가 `remote`에 만들고 그 비밀번호를 앱 역할에 넣음. `main`의 비밀번호와 다름
- 서비스 역할의 Secret `<역할>-db`([역할과 권한](../design/roles.md))도 대기에는 없고 승격한 뒤 CNPG가 만듦([CNPG 문서](https://cloudnative-pg.io/documentation/1.31/declarative_role_management/#replica-clusters)). 앱은 이 Secret이 생긴 뒤에 켬

## 계획된 전환

점검이나 리허설. 확인된 커밋을 잃지 않고 옛 주 데이터센터를 다시 만들지 않아도 됨.

1. `main`의 값에서 `primary: remote`로 바꿔 적용. 이때부터 쓰기가 멈춤
2. `main`의 앱을 멈춤. 적용할 때마다 차트의 레플리카 수로 돌아가므로 1 다음에 실행

   ```sh
   kubectl --context <main> -n bot-platform scale deployment -l 'app.kubernetes.io/name in (temporal, langfuse)' --replicas=0
   ```

3. 네 클러스터의 강등 토큰을 받음. 비어 있으면 아직 강등이 끝나지 않은 것

   ```sh
   for pg in runtime ontology temporal langfuse; do
     echo "$pg: $(kubectl --context <main> -n bot-platform get cluster $pg-pg -o jsonpath='{.status.demotionToken}')"
   done
   ```

4. `remote`의 값에 `primary`와 토큰을 한 번에 적어 적용. 토큰 없이 승격하면 `main`을 새로 복제해야 함

   ```yaml
   postgres:
     replica:
       primary: remote
       promotionTokens:
         runtime: <토큰>
         ontology: <토큰>
         temporal: <토큰>
         langfuse: <토큰>
   ```

5. 위 [확인](#4-확인)과 [연결 대상 변경](#5-연결-대상-변경). `main`은 대기가 되어 `remote`의 버킷에서 WAL을 읽음

- 돌아올 때는 두 데이터센터를 바꿔 같은 절차. 대기가 되는 쪽의 값에서 `isolated`와 `promotionTokens`를 지움
- 4에서 승격이 끝나지 않으면 토큰이 가리키는 마지막 WAL이 `main`의 버킷에 없는 것. `main`의 아카이브 상태를 확인

## 옛 주 데이터센터 다시 붙이기

격리한 `main`의 데이터는 버리고 `remote`에서 새로 복제함. `main`에만 남은 쓰기를 살펴야 하면 볼륨을 먼저 복사해 둠.

1. 새 빈 버킷을 만듦. 옛 버킷에 새 클러스터가 쓰면 CNPG가 `Expected empty archive`로 거부함
2. `main`을 바깥과 끊은 채로 켜고 `Cluster`를 지움: `kubectl --context <main> -n bot-platform delete cluster --all`
3. `main`의 값에서 `postgres.backup.bucket`은 새 버킷, `primary: remote`로 바꾸고 `isolated`와 `promotionTokens`는 비움. `remote`의 `peerStore.bucket`도 새 버킷으로 바꿈
4. 회선을 다시 연결하고 적용. 처음 만들기의 6으로 확인
5. `main`의 앱은 계획된 전환의 2처럼 멈춤

- 옛 버킷은 보관 기간이 지난 뒤 지움

## 경보

대기 데이터센터에서만 울림. 그동안 주 데이터센터를 잃으면 RPO 5분을 넘겨 잃을 수 있음. 앱의 쓰기에는 영향이 없음

### PostgresReplicaClusterStale

- 조건: 대기가 마지막으로 재생한 heartbeat가 5분을 넘김
- 주 데이터센터의 `PostgresWalArchiveStale`이 함께 울리면 그쪽 저장소 문제. [WAL 아카이브 멈춤](postgres/wal-archive-failure.md#postgreswalarchivestale)
- 대기에서만 울리면 designated primary의 `plugin-barman-cloud` 로그에서 상대 저장소 접속을 확인

### PostgresReplicaClusterAgeMissing

- 조건: 위의 나이 지표가 5분 동안 없음
- 대기의 파드가 떠 있는지, `cnpg_metrics_exporter`에게 `ops.heartbeat` 권한이 있는지 확인([처음 만들기](#처음-만들기) 3)

## 리허설 기록

| 날짜 | 환경 | 결과 |
|---|---|---|
| 2026-12-23 | GitHub Actions 러너 한 대의 kind 클러스터 둘과 저장소 컨테이너, `runtime-pg` 1인스턴스, 약 1,300행([CI 실행](https://github.com/bot-loop/bot-deploy/actions/runs/51340015611)) | 데이터센터 하나를 끔: 새 주의 쓰기까지 142초(남은 WAL 확인 120초 포함), 잃은 구간 33초(응답한 1095건 가운데 끝의 242건). 계획된 전환: 강등부터 새 주의 쓰기까지 31초, 유실 0건. 옛 주는 다시 만들지 않고 따라옴 |

- `tests/cnpg-replica.sh`가 PR마다 같은 절차를 돌림. 격리 없이 승격하는 변경 다섯 가지가 거부되는지도 봄
- 이 값으로 RPO 5분과 RTO 4시간을 판정하지 않음. 데이터센터 사이 회선, 운영 크기의 WAL, 3인스턴스, 호출 응답, 격리 확인, 앱 기동, DNS 변경이 빠져 있음. 사내 리허설에서 전체 시간과 잃은 구간을 재고 이 표에 적음
