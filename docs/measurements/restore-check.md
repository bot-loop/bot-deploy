# 복구 리허설 결과

`tools/restore-check`로 잰 값. 확인 항목의 뜻은 [복구 리허설](../design/postgres.md#복구-리허설)

| 날짜 | 환경 | 클러스터 | DB 크기 | 복구 시간 | 확인 |
|---|---|---|---|---|---|
| 2026-12-25 | CI, Compose | `runtime-pg` | 7MiB | 1.7초 | heartbeat 3초 앞, 표 2개 300행, inbox 마지막 이벤트 일치 |
| 2026-12-25 | CI, Compose | `ontology-pg` | 8MiB | 1.7초 | heartbeat 4초 앞, 해시 연쇄 200행, 마이그레이션 2개 |
| 2026-12-25 | CI, Compose | `temporal-pg` | 15MiB | 2초 | heartbeat 4초 앞, DB 2개 열림, 스키마 1.19(테스트가 넣은 값) |
| 2026-12-25 | CI, Compose, 시점 복구 | `runtime-pg` | 8MiB | 1.7초 | heartbeat가 목표보다 7초 앞, 목표 뒤에 넣은 행 없음 |
| 2026-12-25 | CI, kind | `runtime-pg` | 7MiB | 51.4초 | heartbeat 20초 앞, 표 2개 300행, inbox 마지막 이벤트 일치 |

- [CI 실행](https://github.com/bot-loop/bot-deploy/actions/runs/51652417570/job/159661447377). 원격 저장소는 같은 러너의 SeaweedFS
- 데이터가 작아 운영의 복구 시간을 가늠하는 데 쓸 수 없음. kind의 값에는 CNPG가 파드를 만들고 준비되기까지의 시간이 들어 있음
- 운영 백업의 첫 리허설은 이미지를 고정해 켠 뒤 적음
