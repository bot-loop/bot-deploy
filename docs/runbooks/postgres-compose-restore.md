# Compose Postgres 백업 복구

- 대상: 형태 C. 서버를 잃었거나(1대 구성, 2대를 모두 잃음) 잘못된 쓰기를 되돌릴 때. 서버 2대에서 하나만 잃었으면 [수동 승격](postgres-manual-promote.md)
- 저장소 1은 같은 서버의 다른 디스크, 2는 원격지 S3 호환 저장소. 복구는 백업이 있는 저장소를 번호 순서로 찾음
- `dc`는 [수동 승격 런북](postgres-manual-promote.md#구성)과 같음. 서버 1대면 `-f compose/postgres/pair.yaml`을 뺌

## 먼저 필요한 것

- `postgres-backup-cipher`의 값. 잃으면 백업을 읽을 수 없음. 서버가 아닌 사내 시크릿 저장소에도 두고, 복구 리허설 때 그 사본으로 확인
- `postgres-backup-s3` 자격 증명, `POSTGRES_BACKUP_ENDPOINT_URL`, `POSTGRES_BACKUP_BUCKET`

## 새 서버에 최신 시점으로 복구

1. 옛 서버를 격리. 옛 서버가 살아 있으면 같은 저장소에 WAL을 계속 써서 두 기록이 섞임
2. 새 서버에 저장소, 비밀값, 인증서를 준비하고 `tests/compose.sh check env/company.env env/company.private.env`
3. 빈 볼륨에 복구

   ```sh
   PG_INIT=restore dc up -d runtime-pg ontology-pg temporal-pg langfuse-pg
   dc logs -f runtime-pg        # 「복구 완료. ... 마지막 heartbeat <시각>」
   ```

   - 네 클러스터를 함께 받으면 회선을 나눠 씀. 급한 순서는 `runtime-pg`, `ontology-pg`, `temporal-pg`, `langfuse-pg`
   - 복구가 끝날 때까지 컨테이너는 unhealthy. 재시작하면 처음부터 다시 받음
4. 마지막 heartbeat가 잃은 구간의 시작. 장애 기록에 적음
5. `dc up -d --wait`로 나머지를 띄움. 백업 컨테이너가 새 디스크에 전체 백업을 시작
6. `dc exec runtime-pg-backup pg-ops check`가 0으로 끝나는지 확인

## 특정 시각으로 복구

운영 DB를 덮어쓰지 않고 다른 프로젝트에 복구한 뒤 필요한 표만 옮김. 이 인스턴스는 WAL을 저장소에 보내지 않음

```sh
export RUNTIME_PG_DATA=/srv/bot-platform/pitr/data RUNTIME_PG_WAL=/srv/bot-platform/pitr/wal   # 빈 폴더
docker compose -p bot-platform-pitr --env-file env/company.env --env-file env/company.private.env \
  -f compose/compose.yaml up -d --wait backup-relay
docker compose -p bot-platform-pitr --env-file env/company.env --env-file env/company.private.env \
  -f compose/compose.yaml run -d --name runtime-pitr \
  -e PG_INIT=restore -e PG_RESTORE_TARGET='2026-12-23 09:00:00+09' runtime-pg
docker logs -f runtime-pitr
docker exec -u postgres runtime-pitr pg_dump -d runtime -t <표>
```

- 목표 시각에는 시간대를 반드시 적음
- 목표 시각 대조: 복구한 DB의 마지막 heartbeat가 목표보다 늦거나 120초 넘게 앞서면 데이터를 버리고 `복구한 시각이 목표와 다름`으로 끝남
  - heartbeat는 20초마다 기록함. 목표 시각에 운영 DB가 멈춰 있었으면 정상 복구도 거부되므로, 멈춘 구간을 확인하고 `-e PG_RESTORE_MAX_GAP=<초>`를 더함
- `복구가 끝나기 전에 Postgres가 종료됨`: 목표가 마지막 WAL보다 뒤. 로그의 `last completed transaction` 시각보다 앞을 줌
- 끝나면 `docker rm -f runtime-pitr`, `docker compose -p bot-platform-pitr ... down`, 폴더 삭제

## 리허설 기록

| 날짜 | 환경 | 결과 |
|---|---|---|
| 2026-12-23 | GitHub Actions 러너, `runtime-pg`만, 31MB. 원격 저장소는 같은 러너의 SeaweedFS. 실행 둘([1](https://github.com/bot-loop/bot-deploy/actions/runs/51191401527), [2](https://github.com/bot-loop/bot-deploy/actions/runs/51194375439)) | 두 서버의 볼륨을 모두 지운 뒤 원격 저장소만으로 복구. 빈 서버에서 접속을 받기까지 19초, 20초. 행 수 일치. 시점 복구는 목표 시각 앞의 행만 있음 |

- 운영 크기(330GB)의 복구 시간은 재지 않음. 원격 저장소의 읽기 속도가 정해진 뒤 잼(#39)
