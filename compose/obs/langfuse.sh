#!/bin/sh
# 비밀값 파일을 환경 변수로 넘기고 이미지의 시작 스크립트를 부름. 사용법: langfuse.sh web|worker
set -eu

# put <비밀값 파일> <환경 변수>...
put() {
  value=$(cat "/run/secrets/$1")
  shift
  for name; do export "$name=$value"; done
}

put langfuse-app-salt SALT
put langfuse-app-encryption-key ENCRYPTION_KEY
put langfuse-app-nextauth-secret NEXTAUTH_SECRET
put langfuse-pg-app-password DATABASE_PASSWORD
put langfuse-redis-auth REDIS_PASSWORD
put langfuse-clickhouse-password CLICKHOUSE_PASSWORD
put langfuse-s3-access-key LANGFUSE_S3_EVENT_UPLOAD_ACCESS_KEY_ID \
  LANGFUSE_S3_BATCH_EXPORT_ACCESS_KEY_ID LANGFUSE_S3_MEDIA_UPLOAD_ACCESS_KEY_ID
put langfuse-s3-secret-key LANGFUSE_S3_EVENT_UPLOAD_SECRET_ACCESS_KEY \
  LANGFUSE_S3_BATCH_EXPORT_SECRET_ACCESS_KEY LANGFUSE_S3_MEDIA_UPLOAD_SECRET_ACCESS_KEY
# 쿠버네티스가 푸는 자리표시자 $(REDIS_PASSWORD)를 직접 바꿈
# shellcheck disable=SC2016
hole='$(REDIS_PASSWORD)'
export REDIS_CONNECTION_STRING="${REDIS_CONNECTION_STRING%%"$hole"*}$REDIS_PASSWORD${REDIS_CONNECTION_STRING#*"$hole"}"

case $1 in
  web)
    put langfuse-oidc-client-id AUTH_CUSTOM_CLIENT_ID
    put langfuse-oidc-client-secret AUTH_CUSTOM_CLIENT_SECRET
    put langfuse-app-project-public-key LANGFUSE_INIT_PROJECT_PUBLIC_KEY
    put langfuse-app-project-secret-key LANGFUSE_INIT_PROJECT_SECRET_KEY
    export AUTH_DISABLE_USERNAME_PASSWORD=true
    exec ./web/entrypoint.sh node ./web/server.js
    ;;
  worker) exec ./worker/entrypoint.sh node worker/dist/index.js ;;
  *) echo "사용법: langfuse.sh web|worker" >&2; exit 2 ;;
esac
