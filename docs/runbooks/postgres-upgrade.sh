#!/usr/bin/env bash
# CloudNativePG 클러스터의 Postgres 이미지를 올림. 절차와 이유: docs/runbooks/postgres-upgrade.md
# 사용법:
#   postgres-upgrade.sh backup <클러스터>                      원격 저장소에 기본 백업
#   postgres-upgrade.sh check <클러스터>                       26시간 안의 백업과 WAL 아카이브만 확인
#   postgres-upgrade.sh start <클러스터> <이미지> <기록 파일>  백업 확인, 전 상태 기록, 이미지 변경
#   postgres-upgrade.sh finish <클러스터> <기록 파일>          확장과 통계 갱신, 전후 대조
#   postgres-upgrade.sh revert <클러스터>                      pg_upgrade가 실패했을 때 이전 이미지로
#   postgres-upgrade.sh record <클러스터>                      버전, 표마다 행 수, 확장 버전을 출력
#   postgres-upgrade.sh compare <전 기록> <후 기록>
# UPGRADE_TIMEOUT: 백업이나 업그레이드를 기다리는 초. 기본 14400
# shellcheck disable=SC2016 # yq 식의 $는 셸 변수가 아님
set -euo pipefail

store=postgres-backup
plugin=barman-cloud.cloudnative-pg.io
# 「기본 백업 나이」 경보와 같은 값(26시간)
max_backup_age=93600
pinned='^[^@]+:([0-9]+)\.[0-9]+[^@:/]*@sha256:[0-9a-f]{64}$'

die() {
  echo "$*" >&2
  exit 1
}

k() { kubectl -n bot-platform "$@"; }

# wait_for <초> <설명> <명령...>
wait_for() {
  local limit=$1 what=$2 start=$SECONDS
  shift 2
  until "$@"; do
    [ $((SECONDS - start)) -lt "$limit" ] || die "${limit}초 안에 끝나지 않음: ${what}"
    sleep 2
  done
}

# get <클러스터> <yq 식>
get() { k get cluster "$1" -o json | yq -p=json -oy "$2"; }

# sql <클러스터> <DB>: 표준 입력의 SQL을 주 서버에서 superuser로 실행
# 앱 역할이 public에 만든 format 같은 함수를 부르지 않게 pg_catalog만 찾음. 접속 옵션이라 DB의 설정보다 우선함(docs/design/roles.md)
sql() {
  local primary
  primary=$(get "$1" .status.currentPrimary) || return 1
  k exec -i "$primary" -c postgres -- env PGOPTIONS='-c search_path=pg_catalog' psql -qXAt -v ON_ERROR_STOP=1 -d "$2"
}

major() {
  [[ $1 =~ $pinned ]] || die "<태그>@sha256:<다이제스트> 형식이 아니거나 버전을 알 수 없는 이미지: $1"
  echo "${BASH_REMATCH[1]}"
}

# settled <클러스터> <이미지>: 모든 인스턴스가 그 이미지로 떠 있고 준비됐는지
settled() {
  local ready images
  ready=$(image=$2 get "$1" '.status.phase == "Cluster in healthy state" and
    .status.readyInstances == .spec.instances and .status.image == strenv(image)') || return 1
  [ "$ready" = true ] || return 1
  images=$(k get pods -l "cnpg.io/cluster=$1,cnpg.io/podRole=instance" -o json |
    yq -p=json -oy '[.items[].spec.containers[] | select(.name == "postgres") | .image] | unique | .[]') || return 1
  [ "$images" = "$2" ]
}

upgrade_job_failed() {
  local failed
  failed=$(k get jobs -l "cnpg.io/cluster=$1,cnpg.io/jobRole=major-upgrade" -o json |
    yq -p=json -oy '[.items[] | select(.status.failed > 0)] | length') || return 1
  [ "$failed" -gt 0 ]
}

settled_or_failed() { settled "$1" "$2" || upgrade_job_failed "$1"; }

wait_settled() {
  wait_for "${UPGRADE_TIMEOUT:-14400}" "$1의 모든 인스턴스가 $2로 준비됨" settled_or_failed "$1" "$2"
  if upgrade_job_failed "$1"; then
    k logs -l "cnpg.io/cluster=$1,cnpg.io/jobRole=major-upgrade" --all-containers --tail=60 >&2 || true
    die "pg_upgrade가 실패함. 원인은 위 로그. 되돌리기: $0 revert $1"
  fi
}

backup_finished() {
  phase=$(k get "$1" -o json | yq -p=json -oy '.status.phase // ""') || return 1
  [ "$phase" = completed ] || [ "$phase" = failed ]
}

backup() {
  local name phase=""
  name=$(k create -o name -f - <<YAML
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {generateName: $1-upgrade-}
spec: {cluster: {name: $1}, method: plugin, pluginConfiguration: {name: $plugin}}
YAML
  )
  wait_for "${UPGRADE_TIMEOUT:-14400}" "$name" backup_finished "$name"
  [ "$phase" = completed ] || die "백업 실패: kubectl -n bot-platform get $name -o yaml"
  echo "백업 완료 $name"
}

# 지금 쓰는 보관 폴더에 최근 기본 백업이 있고 WAL이 이어서 올라가는지
check_backup() {
  local server age archiving
  server=$(get "$1" '.spec.plugins[] | select(.isWALArchiver) | .parameters.serverName')
  age=$(k get objectstore "$store" -o json | server=$server yq -p=json -oy '
    .status.serverRecoveryWindow[strenv(server)].lastSuccessfulBackupTime |
    select(. != null) | . tag = "!!timestamp" | (now | to_unix) - to_unix')
  [ -n "$age" ] || die "중단: ${store}의 ${server}에 완료된 기본 백업이 없음. 먼저 $0 backup $1"
  [ "$age" -le "$max_backup_age" ] ||
    die "중단: ${server}의 마지막 기본 백업이 ${age}초 전. 26시간 안이어야 함. 먼저 $0 backup $1"
  archiving=$(get "$1" '.status.conditions[] | select(.type == "ContinuousArchiving") | .status')
  [ "$archiving" = True ] || die "중단: $1의 WAL 아카이브가 멈춰 있음"
  echo "백업 확인 ${server}: ${age}초 전"
}
check() { check_backup "$1"; }

# 명령 치환 안에서는 set -e가 꺼지므로 실패를 하나씩 돌려줌. 빠진 DB가 있는 기록으로는 대조할 수 없음.
# 채우지 않은 구체화 뷰(WITH NO DATA)는 읽을 수 없고 행도 없어 세지 않음
record() {
  local dbs db
  sql "$1" postgres <<'SQL' || return 1
SELECT 'server', current_setting('server_version_num')::int / 10000, split_part(current_setting('server_version'), ' ', 1);
SQL
  dbs=$(sql "$1" postgres <<<"SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY 1") || return 1
  for db in $dbs; do
    sql "$1" "$db" <<'SQL' || return 1
SELECT 'ext', current_database(), extname, extversion, coalesce(default_version, '이미지에 없음')
FROM pg_extension LEFT JOIN pg_available_extensions ON name = extname ORDER BY extname;
SELECT format('SELECT ''rows'', current_database(), %L, count(*) FROM %I.%I', nspname || '.' || relname, nspname, relname)
FROM pg_class c JOIN pg_namespace n ON n.oid = relnamespace
WHERE relkind IN ('r', 'm') AND relispopulated AND nspname NOT IN ('pg_catalog', 'information_schema') AND relpersistence <> 't'
ORDER BY nspname, relname \gexec
SQL
  done
}

# 메이저가 다르면 쓰기를 멈춘 뒤의 기록이라 행 수가 같아야 함. 같으면 쓰는 동안이라 줄지만 않으면 됨
compare() {
  if [ ! -s "$1" ] || [ ! -s "$2" ]; then die "비어 있는 기록: $1 또는 $2"; fi
  awk -F'|' '
    function bad(message) { print "불일치: " message; failed = 1 }
    { key = $2 "|" $3 }
    FILENAME == ARGV[1] {
      if ($1 == "server") { old = $2; from = $3 }
      if ($1 == "rows") rows[key] = $4 + 0
      if ($1 == "ext") ext[key] = $4
      next
    }
    $1 == "server" { new = $2; to = $3 }
    $1 == "rows" && !(key in rows) { if (new != old) bad("전에 없던 표 " key); next }
    $1 == "rows" {
      seen[key] = 1; tables++; total += $4
      if (new != old ? $4 + 0 != rows[key] : $4 + 0 < rows[key]) bad("행 수 " key " " rows[key] " -> " $4)
    }
    $1 == "ext" {
      found[key] = 1
      if ($4 != $5) bad("확장 " key " " $4 ", 이미지의 버전 " $5)
      else if (key in ext && ext[key] != $4) print "확장 " key " " ext[key] " -> " $4
    }
    END {
      if (!old || !new) bad("서버 버전이 없는 기록")
      for (key in rows) if (!(key in seen)) bad("없어진 표 " key)
      for (key in ext) if (!(key in found)) bad("없어진 확장 " key)
      if (!tables) bad("대조한 표가 없음")
      if (!failed) print "대조 통과 " from " -> " to ": 표 " tables "개, " total "행"
      exit failed
    }' "$1" "$2"
}

# set_image <클러스터> <이미지>: 차트의 렌더링 결과와 같은 이미지와 보관 폴더로. 주석이 있어야 image-guard.yaml이 받아 줌
set_image() {
  local patch server
  server=$1-$(major "$2")
  patch=$(image=$2 server=$server get "$1" '
    (.spec.plugins[] | select(.isWALArchiver) | .parameters.serverName) = strenv(server) |
    (.spec | select(.replica) | .externalClusters[].plugin.parameters.serverName) = strenv(server) | {
      "metadata": {"annotations": {"bot-platform/postgres-image": strenv(image)}},
      "spec": {"imageName": strenv(image), "plugins": .spec.plugins, "externalClusters": .spec.externalClusters}
    } | to_json(0)')
  k patch cluster "$1" --type=merge -p "$patch"
}

archived() { [ "$(sql "$1" postgres <<<"SELECT last_archived_wal >= '$2' FROM pg_stat_archiver")" = t ]; }

start() {
  local cluster=$1 image=$2 file=$3 from old new standby before segment target=""
  [ ! -e "$file" ] || die "이미 있는 파일: $file"
  from=$(get "$cluster" .spec.imageName)
  old=$(major "$from")
  new=$(major "$image")
  [ "$from" != "$image" ] || die "이미 $image"
  [ "$new" -ge "$old" ] || die "메이저는 내릴 수 없음: $old -> $new"
  # pg_upgrade는 대기 데이터를 올리지 못하는데 CNPG가 막지 않음
  standby=$(get "$cluster" '.spec.replica.primary != .spec.replica.self')
  [ "$new" = "$old" ] || [ "$standby" = false ] ||
    die "중단: ${cluster}는 대기 데이터센터의 클러스터라 메이저를 올릴 수 없음. 주 데이터센터를 올린 뒤 새로 복제함"
  settled "$cluster" "$from" || die "중단: ${cluster}의 모든 인스턴스가 준비된 상태가 아님"
  check_backup "$cluster"

  before=$(record "$cluster") || die "중단: ${cluster}의 전 상태를 기록하지 못함. 이미지는 바꾸지 않음"
  if [ "$new" -gt "$old" ]; then
    target=$(sql "$cluster" postgres \
      <<<"SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00:00'")
    # 목표 시각 뒤의 커밋까지 보관돼 있어야 그 시각으로 복구할 수 있음.
    # 이미지를 바꾼 뒤 옛 서버가 멈추며 올리는 WAL은 새 폴더로 감
    segment=$(printf '%s\n' 'UPDATE ops.heartbeat SET at = clock_timestamp();' \
      'SELECT pg_walfile_name(pg_switch_wal());' | sql "$cluster" postgres)
    wait_for 600 "WAL ${segment}의 아카이브" archived "$cluster" "$segment"
  fi
  printf '%s\n' "$before" "image|$from|$image" "target|$target" >"$file"

  set_image "$cluster" "$image"
  wait_settled "$cluster" "$image"
  echo "완료. 다음: $0 finish $cluster $file"
}

finish() {
  local cluster=$1 file=$2 from image dbs db after
  IFS='|' read -r _ from image < <(grep '^image|' "$file") || die "start가 만든 기록이 아님: $file"
  settled "$cluster" "$image" || die "중단: ${cluster}의 모든 인스턴스가 $image로 준비된 상태가 아님"
  dbs=$(sql "$cluster" postgres <<<"SELECT datname FROM pg_database WHERE datallowconn ORDER BY 1")
  for db in $dbs; do
    # pgaudit은 메이저를 건너는 갱신 스크립트가 없고 저장하는 데이터도 없어 다시 만듦
    sql "$cluster" "$db" <<'SQL'
SELECT CASE extname
  WHEN 'pgaudit' THEN format('DROP EXTENSION pgaudit; CREATE EXTENSION pgaudit SCHEMA %I', nspname)
  ELSE format('ALTER EXTENSION %I UPDATE', extname) END
FROM pg_extension JOIN pg_available_extensions ON name = extname JOIN pg_namespace n ON n.oid = extnamespace
WHERE extversion <> default_version \gexec
SQL
  done
  if [ "$(major "$from")" != "$(major "$image")" ]; then
    k exec "$(get "$cluster" .status.currentPrimary)" -c postgres -- \
      vacuumdb --all --analyze-in-stages --missing-stats-only --quiet
  fi
  after=$(record "$cluster") || die "중단: ${cluster}의 후 상태를 기록하지 못해 대조하지 않음. 원인을 고친 뒤 finish를 다시 실행"
  printf '%s\n' "$after" >"$file.after"
  compare "$file" "$file.after"
}

revert() {
  local cluster=$1 image requested data
  requested=$(major "$(get "$cluster" .spec.imageName)")
  image=$(get "$cluster" .status.pgDataImageInfo.image)
  data=$(get "$cluster" .status.pgDataImageInfo.majorVersion)
  [ "$requested" -gt "$data" ] ||
    die "되돌릴 수 없음: 데이터가 이미 Postgres ${data}임. 백업에서 복구함"
  set_image "$cluster" "$image"
  wait_for "${UPGRADE_TIMEOUT:-14400}" "$cluster가 $image로 복귀" settled "$cluster" "$image"
  # 옛 서버가 멈추며 올린 WAL이 새 메이저의 폴더로 가서 이전 폴더에 빈 곳이 생김
  backup "$cluster"
}

case "${1:-} $#" in
  "backup 2" | "check 2" | "record 2" | "revert 2" | "compare 3" | "finish 3" | "start 4") "$@" ;;
  *) sed -n '3,10s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
