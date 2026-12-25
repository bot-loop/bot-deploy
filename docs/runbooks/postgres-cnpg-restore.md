# CloudNativePG 시점 복구

- 대상: 형태 A에서 잘못된 쓰기나 마이그레이션을 되돌릴 때. 운영 클러스터를 덮어쓰지 않고 `<클러스터>-restore`에 복구한 뒤 필요한 표만 옮김
- 노드나 주 서버를 잃은 장애는 자동 승격이 처리함. 데이터센터를 잃었으면 [데이터센터 전환](postgres-dr.md)
- 아래는 `runtime-pg`의 예. `kubectl`과 `yq`(mikefarah v4)가 필요하고 저장소 루트에서 실행

## 복구

1. 목표 시각을 정함. 잘못된 쓰기의 바로 앞이고 시간대를 반드시 적음. 시간대가 없으면 UTC로 읽힘

   ```sh
   export TARGET='2026-12-23 09:41:00+09:00'
   ```

2. 복구할 수 있는 범위 안인지 확인. 목표가 `firstRecoverabilityPoint`보다 앞이면 복구할 수 없음

   ```sh
   kubectl -n bot-platform get objectstore postgres-backup -o yaml | yq '.status.serverRecoveryWindow."runtime-pg-18"'
   kubectl -n bot-platform exec -c postgres runtime-pg-1 -- psql -c 'SELECT last_archived_time FROM pg_stat_archiver'
   ```

   - `runtime-pg-18`은 보관 폴더 이름 `<클러스터>-<메이저 버전>`. 메이저를 올리기 전의 시점은 [업그레이드 런북](postgres-upgrade.md#새-버전으로-시작한-뒤의-되돌리기)
   - 두 번째 명령은 주 서버 파드에서 실행(`kubectl get cluster`의 `PRIMARY`). 이 시각이 목표보다 뒤여야 함. 저장소에 있는 WAL이 목표에 못 미치면 복구가 실패함

3. 복구용 클러스터를 만듦. 운영과 같은 크기의 볼륨 한 벌이 더 필요함

   ```sh
   kubectl -n bot-platform get cluster runtime-pg -o yaml |
     yq --from-file docs/runbooks/postgres-cnpg-restore.yq | kubectl apply -f -
   kubectl -n bot-platform wait cluster/runtime-pg-restore --for=condition=Ready --timeout=4h
   ```

   - 진행 로그: `kubectl -n bot-platform logs -f -l cnpg.io/cluster=runtime-pg-restore --all-containers`
   - 이 클러스터는 WAL 보관소에 쓰지 않음. 이름이 `<클러스터>-restore`가 아니면 NetworkPolicy가 운영자와 저장소로 가는 길을 막음

4. 복구한 시각을 확인. heartbeat는 20초마다 기록하므로 목표보다 앞이고 1분 안이어야 함

   ```sh
   kubectl -n bot-platform exec -c postgres runtime-pg-restore-1 -- psql -c 'SELECT at FROM ops.heartbeat'
   ```

5. 필요한 표를 옮김. 운영의 표를 바로 덮지 않고 파일로 받아 차이를 확인한 뒤 넣음

   ```sh
   kubectl -n bot-platform exec -c postgres runtime-pg-restore-1 -- pg_dump -d runtime -t <표> >restored.sql
   ```

6. 지움. 볼륨도 함께 지워짐

   ```sh
   kubectl -n bot-platform delete cluster runtime-pg-restore
   ```

운영 `Cluster`를 읽을 수 없으면 3의 첫 줄 대신 `helm template`으로 만든 `Cluster/runtime-pg`를 넘김.

## 볼륨 스냅샷에서 복구

같은 영역의 저장소가 살아 있으면 기본 백업을 내려받는 시간을 줄일 수 있음. 스냅샷에는 WAL이 없어 원격 저장소의 WAL도 읽음.

- `kubectl -n bot-platform get backup -l cnpg.io/scheduled-backup=runtime-pg-snapshot`에서 목표 시각보다 앞서 끝난 것을 고름
- 3의 결과를 파일로 받아 `spec.bootstrap.recovery`에 `volumeSnapshots.storage: {name: <VolumeSnapshot 이름>, kind: VolumeSnapshot, apiGroup: snapshot.storage.k8s.io}`를 더함. `source`는 그대로 둠
- CSI 스냅샷이 되는 클러스터가 없어 돌려 보지 못함

## 리허설 기록

| 날짜 | 환경 | 결과 |
|---|---|---|
| 2026-12-23 | GitHub Actions 러너의 kind 노드 하나, `runtime-pg` 1인스턴스, 200행. 저장소는 같은 클러스터의 SeaweedFS([CI 실행](https://github.com/bot-loop/bot-deploy/actions/runs/51238386232)) | 기본 백업 뒤에 쓴 200행을 WAL로 복구. 목표 시각 뒤의 추가, 삭제, 수정은 없음. 잘못된 쓰기부터 복구 뒤 대조까지 58초 |

- 운영 크기(1년 뒤 산정값 647GB)의 복구 시간은 재지 않음. 매주 재는 값은 [복구 리허설](../design/postgres.md#복구-리허설)
