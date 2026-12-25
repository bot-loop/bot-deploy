# 공용 PG의 장애

형태 B. 장애 조치, 백업, 확장은 운영 팀이 함. 우리는 연락하고, 우리 쪽 문제가 아닌지 확인하고, 끝난 뒤 데이터를 확인함. 형태 B는 아직 고르지 않음([회신 양식](../../design/postgres-shared-request.md)).

## 연락

1. 우리 쪽 확인을 5분 안에 끝내고 운영 팀을 부름. 확인이 덜 끝났어도 쓰기가 안 되면 먼저 부름
2. 아래를 한 번에 전함
   - 시작 시각과 시간대, 우리 쪽에서 보이는 오류 문구
   - 인스턴스와 DB 이름, 접속하는 역할
   - 쓰기와 읽기가 각각 되는지, 접속이 되는지
   - 최근 한 시간 안에 우리가 한 배포나 마이그레이션
3. 응답 목표는 15분. 넘으면 합의한 다음 연락처로
4. 물어볼 것: 장애 조치를 했는지, 응답한 커밋을 잃었는지(RPO 0), 언제 끝나는지, 시점 복구가 필요한지

- 연락처와 호출 경로는 사내 문서에 둠. 이 저장소에는 적지 않음

## 우리 쪽 확인

`conn`에는 운영 팀이 준 주소와 CA. 비밀번호는 `PGPASSWORD`나 `~/.pgpass`

```sh
conn='host=<주소> port=5432 dbname=runtime user=runtime sslmode=verify-full sslrootcert=ca.crt connect_timeout=5'
psql -X "$conn" -c 'SELECT pg_is_in_recovery(), clock_timestamp()'
psql -X "$conn" -c 'CREATE TEMP TABLE runbook_check AS SELECT 1'
psql -X "$conn" -c 'SELECT usename, state, count(*) FROM pg_stat_activity WHERE usename = current_user GROUP BY 1, 2'
openssl s_client -starttls postgres -connect '<주소>:5432' </dev/null 2>/dev/null | openssl x509 -noout -enddate
```

| 결과 | 뜻 |
|---|---|
| `CREATE TEMP TABLE`이 끝나지 않음 | 동기 대기가 없어 커밋이 멈춤. 운영 팀에 그대로 전함 |
| 접속이 안 됨 | 다른 네트워크에서도 해 봄. 한쪽만 안 되면 우리 쪽 정책이나 방화벽 |
| `password authentication failed` | 비밀번호가 바뀜. 우리 쪽 비밀값과 대조 |
| `certificate verify failed` | CA나 서버 인증서가 바뀜 |
| `pg_is_in_recovery`가 `t` | 대기에 붙음. 장애 조치 뒤 주소가 옛 서버를 가리킴 |
| `cannot execute ... in a read-only transaction` | 위와 같거나 운영 팀이 쓰기를 막음 |
| 연결 수가 150개에 가까움 | 우리 쪽 누수. [연결 고갈](connections-exhausted.md) |

- 임시 표는 접속이 끊기면 사라짐. 만들 때도 커밋이 동기 대기를 기다리므로, 이 명령이 끝나지 않고 멈춰 있으면 운영 팀의 동기 대기가 없는 것

## 끝난 뒤

- 앱이 다시 접속했는지. 풀이 옛 주소를 붙들고 있으면 PgBouncer를 다시 띄움
- 장애 구간에 들어온 웹훅과 액션 기록을 외부 시스템의 기록과 대조
- 운영 팀의 장애 보고서를 받아 [장애 기록](rehearsals.md#기록-양식)에 붙임. 잃은 커밋이 있으면 합의한 RPO 0을 지키지 못한 것
