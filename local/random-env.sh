#!/usr/bin/env bash
# secrets.schema.yaml의 변수마다 무작위 값을 넣은 .env를 출력
set -euo pipefail

vars=$(yq '.secrets[].keys[].env | select(. != null)' "$(dirname "$0")/../secrets.schema.yaml")
[ -n "$vars" ] || { echo "secrets.schema.yaml에 변수가 없음" >&2; exit 1; }
for name in $vars; do
  # OpenSearch는 대소문자, 숫자, 기호가 섞인 비밀번호만 받음
  case $name in
    OPENSEARCH_*) prefix=Aa1- ;;
    LANGFUSE_PROJECT_PUBLIC_KEY) prefix=pk-lf- ;;
    LANGFUSE_PROJECT_SECRET_KEY) prefix=sk-lf- ;;
    *) prefix='' ;;
  esac
  value=$(openssl rand -hex 32)
  echo "$name=$prefix$value"
done
