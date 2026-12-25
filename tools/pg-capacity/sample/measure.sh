#!/usr/bin/env bash
# 실제 마이그레이션으로 만든 표에 합성 행을 넣고 표별 크기와 WAL을 잼. 결과는 tools/pg-capacity/model.yaml의 행 크기
# 사용법: tools/pg-capacity/sample/measure.sh <bot-runtime 폴더> <ontology 폴더> <결과 폴더>
# 띄운 컨테이너는 끝날 때 지움. 볼륨과 네트워크는 만들지 않음
set -euo pipefail
[ $# = 3 ] || { sed -n 3p "$0" >&2; exit 2; }
for tool in docker yq; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
mkdir -p "$3"
runtime=$(cd "$1/migrations" && pwd) ontology=$(cd "$2/migrations" && pwd) out=$(cd "$3" && pwd)
cd "$(dirname "$0")/../../.."

image=$(yq '.images[] | select(.name == "postgresql") | .repository + ":" + .tag + "@" + .digest' versions.yaml)
name=pg-capacity-$$
trap 'docker rm -f "$name" >/dev/null 2>&1' EXIT
trap 'exit 130' INT TERM
docker run -d --name "$name" --network none --entrypoint sleep "$image" infinity >/dev/null

# 맥의 VM이 폴더를 공유하지 않아도 되도록 붙이지 않고 복사함
docker exec "$name" mkdir -p /tmp/work/runtime /tmp/work/ontology
docker cp "$runtime/." "$name:/tmp/work/runtime"
docker cp "$ontology/." "$name:/tmp/work/ontology"
docker cp sql/roles/create "$name:/tmp/work/roles"
docker cp tools/pg-capacity/. "$name:/tmp/work/pg-capacity"

docker exec -i "$name" bash -euo pipefail <<'IN' >"$out/measure.log"
export PGDATA=/tmp/data PGHOST=/tmp
initdb -U postgres -A trust -E UTF8 --locale=C >/dev/null
pg_ctl -w -o "-c listen_addresses= -c unix_socket_directories=/tmp -c max_wal_size=8GB -c autovacuum=off" -l /tmp/log start >/dev/null
for role in runtime bot_approval bot_runtime ontology ontology_analyst ontology_api ontology_derive ontology_sync; do
  export "PASSWORD_$role=unused"
done
for db in runtime ontology; do
  psql -XqAt -U postgres -f "/tmp/work/roles/$db.sql"
  psql -XqAt -U postgres -c "CREATE DATABASE $db OWNER $db"
  for file in /tmp/work/$db/*.sql; do
    psql -XqAt -v ON_ERROR_STOP=1 -1 -U "$db" -d "$db" -f "$file" >/dev/null
  done
  for sample in /tmp/work/pg-capacity/sample/"$db"*.sql; do
    start=$(psql -XAt -U postgres -c "SELECT pg_current_wal_insert_lsn()")
    psql -XqAt -U "$db" -d "$db" -f "$sample" >/dev/null
    psql -XAt -U postgres -c "SELECT '$(basename "$sample") WAL', pg_wal_lsn_diff(pg_current_wal_insert_lsn(), '$start')"
  done
  psql -XqAt -U "$db" -d "$db" -f /tmp/work/pg-capacity/sizes.sql >"/tmp/work/$db.csv"
done
postgres --version
IN
for db in runtime ontology; do docker cp "$name:/tmp/work/$db.csv" "$out/$db.csv" >/dev/null; done
cat "$out/measure.log"
