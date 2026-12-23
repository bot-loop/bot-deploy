#!/bin/sh
# 클러스터마다 최근에 완료된 볼륨 스냅샷 백업 KEEP개를 남기고 그보다 오래된 것을 지움
# 실패한 백업은 개수에 넣지 않음. 스냅샷이 계속 실패해도 쓸 수 있는 KEEP개가 남음
set -eu

account=/var/run/secrets/kubernetes.io/serviceaccount
api=https://kubernetes.default.svc/apis/postgresql.cnpg.io/v1/namespaces/$(cat "$account/namespace")/backups

call() {
  printf 'Authorization: Bearer %s' "$(cat "$account/token")" |
    curl -sSf --retry 3 --max-time 30 --cacert "$account/ca.crt" -H @- -X "$1" "$2"
}

for cluster in $CLUSTERS; do
  schedule=$cluster-pg-snapshot
  list=$(call GET "$api?labelSelector=cnpg.io/scheduled-backup=$schedule")
  # 이름 끝이 예정 시각(연월일시분초)
  names=$(printf '%s\n' "$list" | grep -oE "\"name\": ?\"$schedule-[0-9]{14}\"" | grep -oE "$schedule-[0-9]{14}" | sort -ru || true)
  kept=0
  for name in $names; do
    if [ "$kept" -ge "$KEEP" ]; then
      call DELETE "$api/$name" >/dev/null
      echo "지움: $name"
      continue
    fi
    backup=$(call GET "$api/$name")
    if printf '%s\n' "$backup" | grep -qE '"phase": ?"completed"'; then
      kept=$((kept + 1))
    fi
  done
  echo "$schedule: 완료된 백업 ${kept}개 남김"
done
