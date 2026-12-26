#!/usr/bin/env bash
# Compose Postgres의 백업, 동기 대기, 수동 승격, 복구를 실제 컨테이너로 확인. runtime-pg 하나만 띄움
# 서버 두 대는 Compose 프로젝트 둘로 흉내 냄. 서로의 네트워크에는 닿지 못하고 중계기끼리만 네트워크 하나($id-wire)로 만남
# Docker는 브리지 사이의 통신을 막으므로 같은 호스트에서 호스트 포트로는 만날 수 없음. 포트를 연 주소만 확인
# docker, yq, openssl이 필요함. 만든 컨테이너·네트워크·볼륨은 끝날 때 지움. 앞 단계의 결과를 뒤에서 쓰므로 실패하면 멈춤
# 테스트 함수는 마지막 반복문에서 이름으로 부름
# 작은따옴표 안의 $는 컨테이너의 셸이 풂. A && B || fail은 둘 중 하나라도 실패하면 fail
# shellcheck disable=SC2015,SC2016,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

for tool in docker yq openssl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
docker compose version >/dev/null 2>&1 || { echo "docker compose 없음" >&2; exit 2; }

id=pgtest$$
# 맥의 VM은 홈 폴더만 공유하므로 저장소 안(git 밖)에 둠
work=$PWD/out/$id
mkdir -p "$work"
projects="$id-a $id-b $id-c $id-d"

cleanup() {
  local p
  if [ -n "${writer:-}" ]; then kill "$writer" 2>/dev/null; fi
  docker rm -fv "$id-s3" >/dev/null 2>&1
  for p in $projects; do
    docker ps -aq --filter "label=com.docker.compose.project=$p" | xargs docker rm -fv >/dev/null 2>&1
    docker network ls -q --filter "label=com.docker.compose.project=$p" | xargs docker network rm >/dev/null 2>&1
    docker volume ls -q --filter "label=com.docker.compose.project=$p" | xargs docker volume rm >/dev/null 2>&1
  done
  docker network rm "$id-wire" "$id-addr-a" "$id-addr-b" >/dev/null 2>&1
  # 리눅스에서는 컨테이너의 root가 만든 파일이 남을 수 있음
  rm -rf "${work:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

fail() {
  echo "$*"
  return 1
}

# until_ok <초> <명령>...
until_ok() {
  local end=$((SECONDS + $1))
  shift
  until "$@"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 1
  done
}

# dc <a|b|c|d> <docker compose 인자>...: a와 b는 서버 2대 구성. 환경을 비워 셸 변수를 막음
dc() {
  local p=$1 files=(-f compose/compose.yaml)
  shift
  case $p in a | b) files+=(-f compose/postgres/pair.yaml) ;; esac
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$id-$p" \
    --env-file env/local.env --env-file "$work/common.env" --env-file "$work/$p.env" "${files[@]}" "$@"
}

ops() { local p=$1; shift; dc "$p" exec -T runtime-pg-backup pg-ops "$@"; }
# sql <서버> <psql 인자>...: superuser, 유닉스 소켓
sql() { local p=$1; shift; dc "$p" exec -T -u postgres runtime-pg psql -XAtq -v ON_ERROR_STOP=1 -d runtime "$@"; }
is() { [ "$(sql "$1" -c "$2" 2>/dev/null)" = "$3" ]; }
logs() { local p=$1; shift; dc "$p" logs --no-log-prefix "$@" 2>&1; }

# says <문구> <명령>...: 출력에 문구가 있는지. grep -q는 먼저 끝나 앞 명령을 SIGPIPE로 실패시킬 수 있어 쓰지 않음
says() {
  local want=$1 out
  shift
  out=$("$@" 2>&1)
  [[ $out == *"$want"* ]]
}

# refused <stderr에 있어야 하는 문구> <명령>...
refused() {
  local want=$1
  shift
  if "$@" >"$work/refused" 2>&1; then
    cat "$work/refused"
    fail "거부하지 않음: $*"
    return
  fi
  grep -qF -- "$want" "$work/refused" || { cat "$work/refused"; fail "문구가 없음: $want"; }
}

# health_says <서버> <문구>
health_says() { says "$2" ops "$1" health; }
backup_count() { ops "$1" status 2>/dev/null | grep -cE "^ +(full|diff|incr) backup:"; }
has_backups() { [ "$(backup_count "$1")" -ge "$2" ]; }
logged() { says "$2" logs "$1" runtime-pg; }

image() { n=$1 yq '(.images[], .composeImages[]) | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }

setup() {
  local name net
  yq -r '.secrets[].keys[] | .env // ""' secrets.schema.yaml | grep . | while read -r name; do
    printf '%s=%s\n' "$name" "$(openssl rand -hex 16)"
  done >"$work/dotenv"
  # pgpass의 구분 문자가 든 비밀번호도 되는지 봄
  sed -i.bak 's/^\(POSTGRES_REPLICATION_PASSWORD=\).*/\1p:w\\d/' "$work/dotenv"
  chmod 600 "$work/dotenv"
  local/secrets.sh files --env "$work/dotenv" --out "$work/secrets" >/dev/null &&
    compose/tls/certs.sh issue "$work/secrets" >/dev/null || return 1

  # 플랫폼 CA가 서명한 S3 저장소. 이름은 s3.test
  mkdir "$work/s3"
  openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=s3.test \
    -keyout "$work/s3/tls.key" -out "$work/s3/csr" 2>/dev/null &&
    openssl x509 -req -in "$work/s3/csr" -CA "$work/secrets/ca.crt" -CAkey "$work/secrets/ca.key" -days 2 \
      -extfile <(echo subjectAltName=DNS:s3.test) -out "$work/s3/tls.crt" 2>/dev/null || return 1
  AK=$(cat "$work/secrets/postgres-backup-s3/access-key") SK=$(cat "$work/secrets/postgres-backup-s3/secret-key") \
    yq -n -o=json '{"identities": [{"name": "backup", "credentials": [{"accessKey": strenv(AK),
      "secretKey": strenv(SK)}], "actions": ["Admin", "Read", "Write", "List", "Tagging"]}]}' >"$work/s3/s3.json"
  chmod 644 "$work"/s3/*
  docker run -d --name "$id-s3" --pull "$pull" -v "$work/s3:/conf:ro" "$(image seaweedfs)" \
    server -dir=/data -ip.bind=0.0.0.0 -master.volumeSizeLimitMB=100 -volume.max=50 -filer -s3 \
    -s3.port=8333 -s3.port.https=8443 -s3.config=/conf/s3.json \
    -s3.cert.file=/conf/tls.crt -s3.key.file=/conf/tls.key >/dev/null || return 1
  until_ok 60 make_bucket || { docker logs --tail 30 "$id-s3"; fail "버킷을 만들지 못함"; return; }

  cat >"$work/common.env" <<ENV
BOT_SECRETS_DIR=$work/secrets
PG_INIT=deny
POSTGRES_BACKUP_ENDPOINT_URL=https://s3.test:8443
POSTGRES_BACKUP_BUCKET=pg-backup
ENV
  : >"$work/c.env"
  : >"$work/d.env"
  # 포트를 열 주소. 서로 다른 네트워크의 게이트웨이이고 호스트가 가진 사설 주소임
  for name in a b; do
    docker network create "$id-addr-$name" >/dev/null || return 1
    docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' "$id-addr-$name" >"$work/bind-$name"
  done
  # 두 중계기를 잇는 네트워크. 주소를 고정하려면 대역을 줘야 하므로 비어 있는 대역을 Docker에게서 받아 다시 만듦
  docker network create "$id-wire" >/dev/null || return 1
  net=$(docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "$id-wire")
  docker network rm "$id-wire" >/dev/null && docker network create --subnet "$net" "$id-wire" >/dev/null || return 1
  printf '%s' "${net%.*}.11" >"$work/addr-a"
  printf '%s' "${net%.*}.12" >"$work/addr-b"
  pair_env a b "$(cat "$work/addr-b")/32"
  pair_env b a "$(cat "$work/addr-a")/32"
}
make_bucket() {
  docker exec "$id-s3" sh -c 'echo "s3.bucket.create --name pg-backup" | weed shell >/dev/null 2>&1
    echo s3.bucket.list | weed shell 2>/dev/null | grep -q pg-backup'
}
# pair_env <서버> <상대> <상대가 접속해 오는 대역>
pair_env() {
  cat >"$work/$1.env" <<ENV
PG_REPLICATION_ADDRESS=$(cat "$work/bind-$1")
PG_PEER_ADDRESS=$(cat "$work/addr-$2")
PG_PEER_SOURCE=$3
ENV
}
# wire <서버>: 중계기를 만들어 상대 서버와 잇고 시작. 설정이 바뀌면 컨테이너를 새로 만들어 다시 이어야 함
wire() {
  dc "$1" up --no-start --pull "$pull" postgres-peer >"$work/up" 2>&1 || { cat "$work/up"; return 1; }
  docker network connect --ip "$(cat "$work/addr-$1")" "$id-wire" "$(dc "$1" ps -aq postgres-peer)" || return 1
  dc "$1" up -d --wait --no-deps postgres-peer >"$work/up" 2>&1 || { cat "$work/up"; return 1; }
}

# start <서버> <PG_INIT> <서비스>...: S3를 이 서버의 backup 네트워크에 붙인 뒤 시작
start() {
  local p=$1 init=$2
  shift 2
  echo "PG_INIT=$init" >>"$work/$p.env"
  dc "$p" up --no-start --quiet-pull --pull "$pull" "$@" >"$work/up" 2>&1 || { cat "$work/up"; return 1; }
  docker network connect --alias s3.test "$id-${p}_backup" "$id-s3" 2>/dev/null
  dc "$p" up -d --wait --wait-timeout 180 --pull "$pull" "$@" >"$work/up" 2>&1 ||
    { cat "$work/up"; logs "$p" --tail 40; return 1; }
  sed -i.bak '/^PG_INIT=/d' "$work/$p.env"
}

# ---------------------------------------------------------------- 주 서버와 백업

empty_volume_is_refused() {
  dc a up -d --pull "$pull" runtime-pg >"$work/up" 2>&1 || { cat "$work/up"; return 1; }
  until_ok 60 logged a '데이터 볼륨이 비어 있음' || { logs a runtime-pg; return 1; }
  dc a down -v >/dev/null 2>&1
}

# relay_reaches <S3의 이름>: 그 이름으로 부른 저장소가 중계기를 거쳐 HTTP로 답하는지
relay_reaches() {
  echo "POSTGRES_BACKUP_ENDPOINT_URL=https://$1:8443" >"$work/d.env"
  dc d up --no-start --pull "$pull" backup-relay >"$work/up" 2>&1 || { cat "$work/up"; return 2; }
  docker network connect --alias s3.test --alias other.test "$id-d_backup" "$id-s3" 2>/dev/null
  dc d up -d --wait backup-relay >"$work/up" 2>&1 || { cat "$work/up"; return 2; }
  # 이름을 찾는 데 몇 초 걸리므로 되풀이함
  until_ok "$2" says HTTP/1.1 dc d exec -T backup-relay timeout 5 bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/8443; printf "GET / HTTP/1.1\r\nHost: s3.test\r\nConnection: close\r\n\r\n" >&3; cat <&3'
}
storage_certificate_is_verified() {
  relay_reaches s3.test 60 || { logs d backup-relay; fail "저장소에 닿지 못함"; return; }
  # 같은 저장소를 인증서에 없는 이름으로 부름
  if relay_reaches other.test 20; then fail "이름이 다른 인증서를 받아들임"; return; fi
  says 'certificate verify failed' logs d backup-relay || { logs d backup-relay; fail "TLS 검증이 아닌 다른 이유로 실패함"; return; }
  dc d down >/dev/null 2>&1
  : >"$work/d.env"
}

# 원격 저장소가 none이어도 뜨고 저장소 하나에 백업함(개인 맥)
local_values_back_up_to_one_repo() {
  echo POSTGRES_BACKUP_ENDPOINT_URL=none >>"$work/c.env"
  start c allow runtime-pg-backup && until_ok 120 has_backups c 1 && ops c check >/dev/null &&
    ops c health && says '원격 저장소가 없음' logs c runtime-pg-backup
  local rc=$?
  dc c down -v >/dev/null 2>&1
  : >"$work/c.env"
  return "$rc"
}

primary_backs_up_to_both_repos() {
  start a allow runtime-pg-backup postgres-peer || return 1
  until_ok 180 has_backups a 2 || { logs a runtime-pg-backup; fail "두 저장소에 백업이 없음"; return; }
  ops a status | grep -E 'repo[12]: ' || fail "저장소 번호가 없음"
  ops a check >"$work/check" 2>&1 || { cat "$work/check"; return 1; }
  [ "$(grep -c 'successfully archived' "$work/check")" -eq 2 ] || { cat "$work/check"; fail "두 저장소를 확인하지 않음"; }
}

second_backup_is_differential() {
  ops a backup diff >"$work/out" 2>&1 || { cat "$work/out"; return 1; }
  [ "$(ops a status | grep -c 'diff backup:')" -eq 2 ] || { ops a status; fail "차등 백업이 저장소마다 하나가 아님"; }
}

repo_is_encrypted() {
  local head
  head=$(dc a exec -T runtime-pg head -c 8 /var/lib/pgbackrest/backup/runtime/backup.info) || return 1
  [ "$head" = Salted__ ] || fail "평문으로 저장됨: $head"
}

archives_within_archive_timeout() {
  # heartbeat가 WAL을 만들므로 쓰기가 없어도 archive_timeout(60초)마다 하나씩 도착함
  local before
  before=$(sql a -c 'SELECT archived_count FROM pg_stat_archiver')
  sleep 65
  until_ok 60 is a "SELECT archived_count > $before FROM pg_stat_archiver" t || fail "조용한 1분 동안 WAL이 보관되지 않음"
}

audits_ddl() {
  sql a -c 'CREATE TABLE audit_probe (id int)' -c 'DROP TABLE audit_probe' || return 1
  until_ok 10 logged a 'AUDIT: SESSION,1,1,DDL,CREATE TABLE' || fail "감사 로그가 없음"
  is a "SELECT string_agg(extname, ' ' ORDER BY extname) FROM pg_extension WHERE extname LIKE 'pg%'" 'pg_stat_statements pgaudit' ||
    fail "확장이 다름"
}

# app <서버> <호스트> <DB> <사용자> <sslmode>
app() {
  dc "$1" exec -T -e PGPASSWORD="$(cat "$work/secrets/runtime-pg-app/password")" -e PGSSLROOTCERT=/run/secrets/pg-tls-ca \
    runtime-pg psql -XAtq -d "host=$2 port=5432 dbname=$3 user=$4 sslmode=$5" -c 'SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()'
}
serves_verified_tls() {
  [ "$(app a runtime-pg-rw runtime runtime verify-full)" = t ] || fail "verify-full 접속이 되지 않음" || return 1
  refused 'no pg_hba.conf entry' app a runtime-pg-rw postgres postgres verify-full || return 1
  refused 'no pg_hba.conf entry' app a runtime-pg-rw postgres runtime verify-full || return 1
  # 복제 접속은 TLS만
  refused 'no pg_hba.conf entry' dc a exec -T runtime-pg \
    psql -d 'host=runtime-pg-rw user=standby replication=true sslmode=disable' -c IDENTIFY_SYSTEM
}

# 원격 저장소에 닿지 못하면 check가 실패로 끝나고 경보가 남음. 돌아오면 풀림
check_failure_is_reported() {
  dc a stop backup-relay >/dev/null 2>&1
  refused ERROR ops a check || return 1
  dc a exec -T runtime-pg-backup rm /run/bot-postgres/state/checked
  until_ok 180 health_says a 'pgbackrest check 실패' ||
    { logs a --tail 30 runtime-pg-backup; fail "check 실패가 경보로 남지 않음"; return; }
  if healthy a; then fail "헬스체크가 성공함"; return; fi
  dc a start backup-relay >/dev/null 2>&1
  until_ok 240 check_is_quiet || { ops a health; logs a --tail 30 runtime-pg-backup; fail "저장소가 돌아왔는데 경보가 풀리지 않음"; }
}
# 서버 2대 구성의 다른 경보(동기 대기 없음)는 아직 남아 있음
check_is_quiet() { dc a exec -T runtime-pg-backup sh -c '[ -e /run/bot-postgres/state/checked ] && [ ! -e /run/bot-postgres/state/problem.check ]'; }
healthy() { ops "$1" health >/dev/null 2>&1; }

verify_detects_corruption() {
  local file
  # 첫 백업이 시작할 때 보관한 WAL 하나를 깨뜨림
  file=$(dc a exec -T runtime-pg sh -c 'find /var/lib/pgbackrest/archive -name "*.zst" | sort | head -1')
  [ -n "$file" ] || fail "보관한 WAL이 없음" || return 1
  dc a exec -T runtime-pg sh -c "cp -p '$file' '$file.keep' && printf broken | dd of='$file' bs=1 seek=100 conv=notrunc 2>/dev/null" || return 1
  refused ERROR ops a backup diff
  local rc=$?
  dc a exec -T runtime-pg mv "$file.keep" "$file"
  return "$rc"
}

# ---------------------------------------------------------------- 서버 2대

sync_without_standby_is_refused() { refused '스트리밍 중인 대기가 없음' ops a sync-on; }

only_peer_can_reach_replication_port() {
  [ "$(dc a port postgres-peer 15432)" = "$(cat "$work/bind-a"):15432" ] || fail "다른 주소에 포트를 엶" || return 1
  # a가 다른 주소만 허용하는 경우
  pair_env a b 192.0.2.1/32
  wire a && wire b || return 1
  if until_ok 10 peer_answers; then fail "허용하지 않은 주소에서 접속됨"; return; fi
  pair_env a b "$(cat "$work/addr-b")/32"
  wire a || return 1
  until_ok 20 peer_answers || { logs a postgres-peer; logs b postgres-peer; fail "상대 서버에서 접속되지 않음"; }
}
# b의 중계기를 거쳐 a의 runtime-pg에 SSLRequest를 보내면 S로 답함
peer_answers() {
  [ "$(dc b exec -T postgres-peer timeout 5 bash -c \
    'exec 3<>/dev/tcp/127.0.0.1/25432; printf "\0\0\0\10\4\322\26\57" >&3; head -c 1 <&3' 2>/dev/null)" = S ]
}

standby_streams() {
  sql a -c 'CREATE TABLE acked (id bigint PRIMARY KEY)' -c 'ALTER TABLE acked OWNER TO runtime' || return 1
  start b standby runtime-pg-backup postgres-peer || return 1
  is b 'SELECT pg_is_in_recovery()' t || fail "대기가 아님" || return 1
  until_ok 30 is a "SELECT count(*) FROM pg_stat_replication r JOIN pg_stat_ssl s USING (pid) WHERE s.ssl AND application_name = 'standby'" 1 ||
    fail "TLS 복제 접속이 없음"
}

# 역할은 복제되고 접속 규칙은 대기의 엔트리포인트가 씀
standby_accepts_exporter() {
  until_ok 60 exporter_session b postgres_exporter || fail "대기에 접속하지 못함" || return 1
  refused 'Peer authentication failed for user "postgres"' exporter_session b postgres
}
# exporter_session <서버> <역할>: exporter의 uid로 연 세션이 superuser가 아닌 대기 세션인지
exporter_session() {
  local uid
  uid=$(yq '.x-exporter.user | sub(":.*", "")' compose/pg-exporter.yaml)
  [ "$(dc "$1" exec -T runtime-pg setpriv --reuid="$uid" --regid="$uid" --clear-groups \
    psql -XAtq -d "host=/var/run/postgresql user=$2 dbname=postgres" \
    -c 'SELECT pg_is_in_recovery(), rolsuper FROM pg_roles WHERE rolname = session_user')" = 't|f' ]
}

missing_sync_standby_is_alerted() {
  # 대기가 붙어 있어도 sync-on 전에는 비동기
  until_ok 120 health_says a '동기 대기 없음' || fail "경보가 없음" || return 1
  ops a sync-on || return 1
  is a "SELECT sync_state FROM pg_stat_replication" quorum || fail "동기 대기가 아님" || return 1
  until_ok 60 healthy a || { ops a health; fail "경보가 풀리지 않음"; }
}

insert_a() { sql a -c "INSERT INTO acked VALUES ($1)"; }
waits_for_sync() { is a "SELECT count(*) > 0 FROM pg_stat_activity WHERE wait_event = 'SyncRep'" t; }

# 대기가 하나뿐이라 대기가 멈추면 쓰기도 멈춤. 동기를 끄면 다시 됨
writes_stop_without_standby() {
  dc b stop runtime-pg >/dev/null 2>&1
  insert_a 1 >"$work/insert" 2>&1 &
  local pid=$!
  until_ok 20 waits_for_sync || fail "쓰기가 대기를 기다리지 않음" || return 1
  sleep 5
  kill -0 "$pid" 2>/dev/null || { cat "$work/insert"; fail "대기 없이 쓰기가 끝남"; return; }
  until_ok 120 health_says a '동기 대기 없음' || fail "경보가 없음" || return 1
  ops a sync-off || return 1
  wait "$pid" || { cat "$work/insert"; fail "동기를 껐는데 쓰기가 끝나지 않음"; return; }
  insert_a 2 || return 1
  dc b start runtime-pg >/dev/null 2>&1
  until_ok 60 ops a sync-on >"$work/out" 2>&1 || { cat "$work/out"; return 1; }
  until_ok 60 is b 'SELECT count(*) FROM acked' 2 || fail "대기가 따라잡지 못함"
}

promote_needs_isolation() {
  local peer
  peer=$(cat "$work/addr-a")
  refused '옛 주 서버의 격리를 확인한 뒤' ops b promote &&
    refused '옛 주 서버의 격리를 확인한 뒤' ops b promote --isolated 192.0.2.9 &&
    refused '옛 주 서버가 WAL을 보내고 있음' ops b promote --isolated "$peer" || return 1
  # 복제만 끊기고 주 서버는 살아 있는 경우
  sql a -c 'ALTER ROLE standby NOLOGIN' -c 'SELECT pg_terminate_backend(pid) FROM pg_stat_replication' >/dev/null || return 1
  until_ok 30 is b "SELECT count(*) FROM pg_stat_wal_receiver WHERE status = 'streaming'" 0 || return 1
  refused '옛 주 서버가 응답함' ops b promote --isolated "$peer" || return 1
  # 중계기가 죽으면 살아 있는 주 서버도 응답이 없어 보임
  dc b stop postgres-peer >/dev/null 2>&1
  refused 'postgres-peer에 접속하지 못해' ops b promote --isolated "$peer" || return 1
  dc b up -d --wait --no-deps postgres-peer >/dev/null 2>&1
  # 동기 대기가 없어 역할 변경도 멈추므로 이 세션만 로컬로
  sql a -c 'SET synchronous_commit = local' -c 'ALTER ROLE standby LOGIN' || return 1
  until_ok 60 is a "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'quorum'" 1 || fail "복제가 돌아오지 않음" || return 1
  is b 'SELECT pg_is_in_recovery()' t || fail "거부했는데 승격됨"
}

# 주 서버를 잃어도 성공으로 응답한 커밋은 대기에 모두 있음
promotion_keeps_acked_commits() {
  local t0 t1 lost
  # 동기를 켠 뒤에 복제한 대기는 주 서버의 동기 설정을 갖고 있음
  sql b -c "ALTER SYSTEM SET synchronous_standby_names = 'ANY 1 (standby)'" -c 'SELECT pg_reload_conf()' >/dev/null || return 1
  dc a exec -T -u postgres runtime-pg bash -c 'for i in $(seq 1000 99999); do
    psql -XAtq -v ON_ERROR_STOP=1 -d runtime -c "INSERT INTO acked VALUES ($i) RETURNING id" || exit; done' \
    >"$work/acked" 2>/dev/null &
  writer=$!
  sleep 5
  dc a kill >/dev/null 2>&1
  t0=$SECONDS
  wait "$writer" 2>/dev/null
  writer=
  [ "$(wc -l <"$work/acked")" -gt 20 ] || fail "대조할 커밋이 모자람" || return 1
  until_ok 60 ops b promote --isolated "$(cat "$work/addr-a")" >"$work/out" 2>&1 || { cat "$work/out"; return 1; }
  t1=$SECONDS
  cat "$work/out"
  is b 'SELECT pg_is_in_recovery()' f || fail "승격되지 않음" || return 1
  lost=$(comm -23 <(sort "$work/acked") <(sql b -c 'SELECT id FROM acked' | sort) | wc -l)
  echo "측정: 주 서버 강제 종료부터 쓰기 재개까지 $((t1 - t0))초, 확인된 커밋 $(wc -l <"$work/acked" | tr -d ' ')건 중 유실 $((lost))건"
  [ "$lost" -eq 0 ] || fail "확인된 커밋을 잃음"
}

pgbouncer_writes_to_new_primary() {
  start b allow pgbouncer || return 1
  sql b -c 'GRANT INSERT ON acked TO bot_runtime' &&
    dc b exec -T -e PGPASSWORD="$(cat "$work/secrets/bot-runtime-db/password")" -e PGSSLMODE=verify-full \
      -e PGSSLROOTCERT=/run/pgbouncer/server-ca.crt pgbouncer \
      psql -XAtq -v ON_ERROR_STOP=1 -h pgbouncer -p 6432 -U bot_runtime -d runtime -c 'INSERT INTO acked VALUES (500000)' &&
    is b 'SELECT count(*) FROM acked WHERE id = 500000' 1
}

new_primary_backs_up() {
  until_ok 240 repo1_has_backup b || { logs b --tail 40 runtime-pg-backup; fail "새 주 서버의 백업이 없음"; return; }
  ops b check >"$work/out" 2>&1 || { cat "$work/out"; return 1; }
}
repo1_has_backup() { says 'repo1: backup' ops "$1" status; }

old_primary_returns_as_standby() {
  dc a rm -fsv runtime-pg runtime-pg-backup >/dev/null 2>&1
  docker volume rm "$id-a_runtime-pg-data" "$id-a_runtime-pg-wal" >/dev/null || return 1
  start a standby runtime-pg-backup postgres-peer || return 1
  until_ok 60 ops b sync-on >"$work/out" 2>&1 || { cat "$work/out"; return 1; }
  is a 'SELECT count(*) FROM acked WHERE id = 500000' 1 || fail "옛 주 서버가 새 주 서버를 따라가지 않음"
}

# ---------------------------------------------------------------- 서버 1대: 원격 백업 복구

records_restore_points() {
  # 동기를 켠 상태의 백업. 복구한 서버가 이 설정을 이어받으면 쓰기가 멈춤
  ops b backup diff >"$work/out" 2>&1 || { cat "$work/out"; return 1; }
  sql b -c 'CREATE TABLE points (name text)' -c "INSERT INTO points VALUES ('before')" || return 1
  sleep 2
  sql b -c 'SELECT clock_timestamp()' >"$work/target" || return 1
  sleep 2
  sql b -c "INSERT INTO points VALUES ('after')" || return 1
  # heartbeat가 목표보다 늦은 값이 되는 상황. 감시가 덮어쓰지 않게 멈춤
  dc b stop runtime-pg-backup >/dev/null 2>&1
  sql b -c '\c postgres' -c "UPDATE ops.heartbeat SET at = clock_timestamp() + interval '1 hour'" || return 1
  sleep 2
  sql b -c 'SELECT clock_timestamp()' >"$work/late-target" || return 1
  sleep 2
  sql b -c '\c postgres' -c 'UPDATE ops.heartbeat SET at = clock_timestamp()' || return 1
  dc b start runtime-pg-backup >/dev/null 2>&1
  until_ok 60 ops b check >/dev/null 2>&1 || fail "마지막 WAL이 보관되지 않음"
  sql b -c 'SELECT count(*) FROM acked' >"$work/rows"
}

# 두 서버를 모두 버리고 원격 저장소만으로 새 서버를 만듦
remote_restore_recovers_latest() {
  local t0 p
  for p in a b; do
    docker network disconnect "$id-${p}_backup" "$id-s3"
    dc "$p" down -v >/dev/null 2>&1
  done
  t0=$SECONDS
  start c restore runtime-pg || return 1
  logs c runtime-pg | grep '복구 완료'
  echo "측정: 빈 서버에서 원격 복구를 마치고 접속을 받기까지 $((SECONDS - t0))초, DB $(sql c -c "SELECT pg_size_pretty(sum(pg_database_size(oid))) FROM pg_database")"
  t0=$SECONDS
  start c restore runtime-pg-backup || return 1
  echo "측정: 백업 컨테이너가 정상이 되기까지 $((SECONDS - t0))초"
  logs c runtime-pg-backup | grep -A1 '경보\|ERROR' | sed 's/^/측정: /'
  is c 'SELECT count(*) FROM acked' "$(cat "$work/rows")" || fail "행 수가 다름" || return 1
  is c "SELECT count(*) FROM points" 2 || fail "마지막 커밋이 없음" || return 1
  timeout 20 docker exec -u postgres "$(dc c ps -q runtime-pg)" psql -XAtq -d runtime -c 'INSERT INTO acked VALUES (600000)' ||
    fail "복구한 서버에 쓰지 못함" || return 1
  until_ok 240 repo1_has_backup c || { logs c --tail 40 runtime-pg-backup; fail "복구한 서버의 백업이 없음"; return; }
  ops c check >"$work/out" 2>&1 || { cat "$work/out"; return 1; }
}

# pitr <목표> <docker compose run 인자>...: 운영과 다른 프로젝트에 시점 복구. 컨테이너 이름은 $id-pitr
pitr() {
  local target=$1
  shift
  docker rm -fv "$id-pitr" >/dev/null 2>&1
  dc d down -v >/dev/null 2>&1
  dc d up --no-start --pull "$pull" backup-relay >/dev/null 2>&1
  docker network connect --alias s3.test "$id-d_backup" "$id-s3" 2>/dev/null
  dc d up -d --wait backup-relay >/dev/null 2>&1 || return 1
  dc d run -d --name "$id-pitr" -e PG_INIT=restore -e PG_RESTORE_TARGET="$target" "$@" runtime-pg >/dev/null 2>&1
}
pitr_sql() { docker exec -u postgres "$id-pitr" psql -XAtq -d runtime -c "$1" 2>/dev/null; }
pitr_says() { says "$1" docker logs "$id-pitr"; }
pitr_stopped() { [ "$(docker inspect -f '{{.State.Running}}' "$id-pitr")" = false ]; }
pitr_rejects() {
  until_ok 120 pitr_stopped || { docker logs --tail 30 "$id-pitr"; fail "멈추지 않음"; return; }
  pitr_says "$1" || { docker logs --tail 30 "$id-pitr"; fail "문구가 없음: $1"; return; }
  [ "$(docker inspect -f '{{.State.ExitCode}}' "$id-pitr")" = 1 ] || fail "종료 코드가 1이 아님"
}
pitr_serving() { docker exec "$id-pitr" pg_isready -q -h 127.0.0.1; }

point_in_time_restore_stops_at_target() {
  pitr "$(cat "$work/target")" || return 1
  until_ok 120 pitr_serving || { docker logs --tail 30 "$id-pitr"; return 1; }
  docker logs "$id-pitr" 2>&1 | grep '복구 완료'
  [ "$(pitr_sql 'SELECT name FROM points')" = before ] || fail "목표 시각과 다른 내용: $(pitr_sql 'SELECT name FROM points')" || return 1
  # 운영 저장소에 새 타임라인을 쓰지 않음
  [ "$(pitr_sql 'SHOW archive_mode')" = off ] || fail "WAL을 보관하고 있음" || return 1
  docker restart "$id-pitr" >/dev/null
  until_ok 60 pitr_serving && [ "$(pitr_sql 'SHOW archive_mode')" = off ] || fail "재시작한 뒤 WAL을 보관함"
}

restore_rejects_wrong_time() {
  pitr "$(cat "$work/target")" -e PG_RESTORE_MAX_GAP=0 || return 1
  pitr_rejects '복구한 시각이 목표와 다름' || return 1
  pitr "$(cat "$work/late-target")" || return 1
  pitr_rejects '복구한 시각이 목표와 다름' || return 1
  # 마지막 WAL보다 뒤
  pitr "$(sql c -c "SELECT clock_timestamp() + interval '1 day'")" || return 1
  pitr_rejects '복구가 끝나기 전에 Postgres가 종료됨' || return 1
  pitr '2026-12-23 09:00:00' || return 1
  pitr_rejects 'PG_RESTORE_TARGET 형식'
}

containers_keep_secrets_out_of_inspect() {
  local value found=0 file
  docker ps -aq --filter "label=com.docker.compose.project=$id-c" | xargs docker inspect >"$work/inspect" || return 1
  dc c logs >"$work/logs" 2>&1
  for file in "$work"/secrets/postgres-*/* "$work"/secrets/runtime-pg-app/*; do
    value=$(cat "$file")
    ! grep -qF -- "$value" "$work/inspect" "$work/logs" || { echo "값이 보임: ${file##*/secrets/}"; found=1; }
  done
  return "$found"
}

# CI는 레지스트리에서 받고, 이미지를 미리 넣은 곳은 PULL=never
pull=${PULL:-missing}

ran=0
start_time=$SECONDS
for t in setup empty_volume_is_refused storage_certificate_is_verified local_values_back_up_to_one_repo primary_backs_up_to_both_repos \
  second_backup_is_differential repo_is_encrypted archives_within_archive_timeout audits_ddl serves_verified_tls \
  verify_detects_corruption check_failure_is_reported \
  sync_without_standby_is_refused only_peer_can_reach_replication_port standby_streams standby_accepts_exporter \
  missing_sync_standby_is_alerted writes_stop_without_standby promote_needs_isolation \
  promotion_keeps_acked_commits pgbouncer_writes_to_new_primary new_primary_backs_up old_primary_returns_as_standby \
  records_restore_points remote_restore_recovers_latest containers_keep_secrets_out_of_inspect \
  point_in_time_restore_stops_at_target restore_rejects_wrong_time; do
  ran=$((ran + 1))
  t0=$SECONDS
  if "$t" >"$work/result" 2>&1; then
    echo "ok $t ($((SECONDS - t0))초)"
    grep -E '^(측정|postgres: 복구)' "$work/result" | sed 's/^/    /'
  else
    echo "FAIL $t"
    sed 's/^/    /' "$work/result"
    exit 1
  fi
done
echo "${ran}개 실행, 0개 실패, $((SECONDS - start_time))초"
