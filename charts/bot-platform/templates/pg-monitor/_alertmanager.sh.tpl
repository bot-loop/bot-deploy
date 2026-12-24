#!/bin/sh
# Alertmanager의 시작 명령. Helm과 Compose가 같은 파일을 씀. 웹훅 주소가 none이면 알림을 보내지 않음
set -eu
config=/tmp/alertmanager.yaml
if [ "$(cat /run/secrets/alert-webhook-url)" = none ]; then
  echo 'alert-webhook-url이 none이라 알림을 보내지 않음. 경보는 Alertmanager에만 남음'
  sed 's/^  receiver: slack$/  receiver: none/' /etc/alertmanager/alertmanager.yaml >"$config"
  grep -q '^  receiver: none$' "$config"
else
  cp /etc/alertmanager/alertmanager.yaml "$config"
fi
exec /bin/alertmanager --config.file="$config" --storage.path=/alertmanager --cluster.listen-address=
