#!/usr/bin/env bash
# versions.yaml의 이미지(composeImages, prerequisites 포함)를 한 줄에 하나씩 repository:tag@digest로 출력
# 사용법: tools/images.sh [versions.yaml]
set -euo pipefail

file=${1:-"$(dirname "$0")/../versions.yaml"}
pinned='^[a-z0-9.-]+\.[a-z]+/[a-z0-9._/-]+:[A-Za-z0-9_][A-Za-z0-9._-]*@sha256:[0-9a-f]{64}$'

refs=$(yq '(.images[], .composeImages[], .prerequisites[].images[]) |
  (.repository // "") + ":" + (.tag // "") + "@" + (.digest // "")' "$file")
[ -n "$refs" ] || { echo "${file}: 이미지 항목이 없음" >&2; exit 1; }

# 하나라도 틀리면 목록을 내지 않음
if bad=$(printf '%s\n' "$refs" | grep -E -v "$pinned"); then
  printf '%s: repository:tag@sha256:<64자리> 형식이 아님\n%s\n' "$file" "$bad" >&2
  exit 1
fi
if bad=$(printf '%s\n' "$refs" | grep -F ':latest@'); then
  printf '%s: latest 태그는 쓰지 않음\n%s\n' "$file" "$bad" >&2
  exit 1
fi
printf '%s\n' "$refs"
