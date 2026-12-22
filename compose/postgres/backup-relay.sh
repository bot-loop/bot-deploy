#!/bin/sh
# 원격 백업 저장소로 가는 중계기의 시작. 저장소 주소를 나누고 CA 묶음을 만든 뒤 haproxy 사용자로 내려감
set -eu
case $POSTGRES_BACKUP_ENDPOINT_URL in
  none) address=127.0.0.1:9 S3_TLS=no port=9 ;;
  https://*) address=${POSTGRES_BACKUP_ENDPOINT_URL#https://} S3_TLS=yes port=443 ;;
  http://*) address=${POSTGRES_BACKUP_ENDPOINT_URL#http://} S3_TLS=no port=80 ;;
  *)
    echo "backup-relay: POSTGRES_BACKUP_ENDPOINT_URL은 none이나 http(s) 주소" >&2
    exit 1
    ;;
esac
address=${address%%/*}
case $address in *:*) port=${address##*:} ;; esac
S3_HOST=${address%%:*}
S3_PORT=$port
export S3_HOST S3_PORT S3_TLS

# 사내 CA로 서명한 저장소도 검증할 수 있게 플랫폼 CA를 더함
cat /etc/ssl/certs/ca-certificates.crt /run/secrets/platform-ca >/run/backup-relay/ca.crt
exec setpriv --reuid=haproxy --regid=haproxy --init-groups haproxy -W -db -f /usr/local/etc/haproxy/haproxy.cfg
