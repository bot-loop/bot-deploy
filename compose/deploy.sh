#!/usr/bin/env bash
# 마이그레이션이 모두 성공한 뒤에만 서비스를 올림. up만 쓰면 옛 서비스를 먼저 지워 실패했을 때 남는 서비스가 없음
# 사용법: compose/deploy.sh <env 파일>...
set -euo pipefail

if [ $# -eq 0 ]; then
  echo "사용법: compose/deploy.sh <env 파일>..." >&2
  exit 2
fi
env_args=()
for file in "$@"; do
  env_args+=(--env-file "$file")
done
root=$(dirname "$0")

compose() { docker compose "${env_args[@]}" -f "$root/compose.yaml" "$@"; }

services=$(compose config --services)
for service in $services; do
  case $service in
    migrate-install) ;;
    migrate-*) compose run --rm -T "$service" ;;
  esac
done
compose up -d --wait
