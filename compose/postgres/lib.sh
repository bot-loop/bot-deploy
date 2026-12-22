# shellcheck shell=sh disable=SC2034
# entrypoint.sh와 ops.sh가 함께 읽음. 비밀값은 /run/bot-postgres(tmpfs)에만 풀어 놓음
run=/run/bot-postgres
data=/var/lib/postgresql/data/pgdata
conf=$run/pgbackrest.conf
backrest_bin=/opt/pgbackrest/pgbackrest

die() {
  echo "postgres: $*" >&2
  exit 1
}

as_postgres() {
  setpriv --reuid=postgres --regid=postgres --init-groups "$@"
}

secret() {
  [ -s "/run/secrets/$1" ] || die "비밀값 파일이 비어 있음: $1"
  cat "/run/secrets/$1"
}

backrest() {
  "$backrest_bin" --config="$conf" --stanza="$PG_ROLE" "$@"
}

# 저장소 번호. 원격 저장소가 none이면 1만
repos() {
  if [ "$POSTGRES_BACKUP_ENDPOINT_URL" = none ]; then echo 1; else echo '1 2'; fi
}

# 상대 서버의 같은 클러스터로 가는 postgres-peer 포트. compose/postgres/peer.cfg와 같음
peer_port() {
  case $PG_ROLE in
    runtime) echo 25432 ;;
    ontology) echo 25433 ;;
    temporal) echo 25434 ;;
    langfuse) echo 25435 ;;
    *) die "모르는 클러스터: $PG_ROLE" ;;
  esac
}

# root로 실행. 저장소 1은 같은 서버의 다른 디스크, 2는 원격지 S3 호환 저장소
write_backup_conf() {
  install -d -o postgres -g postgres -m 0700 "$run"
  cipher=$(secret postgres-backup-cipher)
  (
    umask 077
    {
      echo "[global]
cmd=$backrest_bin
lock-path=$run/lock
spool-path=$run/spool
log-level-console=info
log-level-file=off
compress-type=zst
process-max=2
start-fast=y
repo1-path=/var/lib/pgbackrest"
      if [ "$POSTGRES_BACKUP_ENDPOINT_URL" != none ]; then
        key=$(secret postgres-backup-s3-access-key)
        key_secret=$(secret postgres-backup-s3-secret-key)
        # 사내 CA로 서명한 저장소도 검증할 수 있게 플랫폼 CA를 더함
        cat /etc/ssl/certs/ca-certificates.crt /run/secrets/pg-tls-ca >"$run/s3-ca.crt"
        chown postgres:postgres "$run/s3-ca.crt"
        echo "repo2-type=s3
repo2-path=/pgbackrest
repo2-s3-endpoint=$POSTGRES_BACKUP_ENDPOINT_URL
repo2-s3-bucket=$POSTGRES_BACKUP_BUCKET
repo2-s3-region=us-east-1
repo2-s3-uri-style=path
repo2-s3-key=$key
repo2-s3-key-secret=$key_secret
repo2-storage-host=backup-relay
repo2-storage-port=8443
repo2-storage-ca-file=$run/s3-ca.crt"
      fi
      for repo in $(repos); do
        echo "repo$repo-cipher-type=aes-256-cbc
repo$repo-cipher-pass=$cipher
repo$repo-bundle=y
repo$repo-retention-full-type=time
repo$repo-retention-full=$POSTGRES_BACKUP_RETENTION_DAYS"
      done
      echo "
[global:archive-push]
archive-async=y
log-level-console=warn

[global:archive-get]
log-level-console=warn

[$PG_ROLE]
pg1-path=$data
pg1-socket-path=/var/run/postgresql"
    } >"$conf"
  )
  chown postgres:postgres "$conf"
}
