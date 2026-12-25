# 인증서 만료

명령의 `k`, `primary`, `sql`, `dc`는 [명령 준비](README.md#명령-준비). 인증서 목록과 발급자는 [TLS 인증서](../../design/tls.md).

- 유효 90일, 만료 30일 전에 자동 갱신. 14일 전에 알림이 왔으면 갱신이 2주 넘게 실패한 것
- 만료되면 `verify-full`로 접속하는 앱이 모두 실패하고, 복제용이 만료되면 대기가 끊겨 [쓰기가 멈춤](sync-standby-missing.md)

## 1. 확인

```sh
k get certificate
k get cluster "$pg" -o jsonpath='{.status.certificates.expirations}{"\n"}'
k describe certificate "$pg-server-tls" | tail -n 15
k get certificaterequest
kubectl get clusterissuer
kubectl -n cert-manager get pods
```

| 인증서 | 만료되면 |
|---|---|
| `<클러스터>-server-tls` | 그 클러스터로 가는 `verify-full` 접속 |
| `<클러스터>-replication-tls` | 대기의 복제 |
| `<클러스터>-pooler`, `pgbouncer-tls` | 연결 풀을 거치는 봇 서비스 |

- `ClusterIssuer`가 `Ready`가 아니면 사내 CA나 그 Secret의 문제. 아래로 가기 전에 고침

## 2. 다시 발급

```sh
renew() {
  k patch certificate "$1" --subresource=status --type=merge -p "{\"status\":{\"conditions\":[{\"type\":\"Issuing\",\"status\":\"True\",\"reason\":\"ManuallyTriggered\",\"message\":\"runbook\",\"lastTransitionTime\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}]}}"
}
renew "$pg-server-tls"
sleep 10
k get certificate "$pg-server-tls" -o jsonpath='{.status.revision} {.status.notAfter}{"\n"}'
```

- 앞의 숫자(발급 횟수)가 1 늘고 만료 시각이 90일 뒤면 끝. 그대로면 `k get certificaterequest`에서 새 요청이 실패한 이유를 봄
- Secret을 지워서 갱신하지 않음. 발급자가 고장 났으면 쓰던 인증서까지 사라짐
- CNPG는 바뀐 Secret을 스스로 읽음. Postgres를 다시 띄우지 않아도 1분쯤 뒤 새 인증서로 답함
- 복제용은 `renew "$pg-replication-tls"`, 풀은 `renew "$pg-pooler"`와 `renew pgbouncer-tls`

## 3. 확인

서버가 실제로 내주는 인증서

```sh
kubectl -n bot-platform port-forward "service/$pg-rw" 15432:5432 >/dev/null & forward=$!
sleep 3
openssl s_client -starttls postgres -connect 127.0.0.1:15432 </dev/null 2>/dev/null | openssl x509 -noout -serial -enddate
kill "$forward"
sql 'SELECT application_name, state, sync_state FROM pg_stat_replication'
```

## Compose

자동 갱신이 없음. `secrets`는 `BOT_SECRETS_DIR`의 경로

```sh
secrets=out/secrets
compose/tls/certs.sh check "$secrets"
compose/tls/certs.sh issue "$secrets"
dc restart "$pg"
dc up -d --wait "$pg"
```

- `issue`는 남은 기간이 30일 미만이거나 검사에 실패한 인증서만 다시 만들고 나머지는 `유지`로 둠
- 사내 CA를 쓰면 `issue`의 뒤에 CA 인증서와 키를 줌
- Postgres는 뜰 때 인증서를 읽으므로 다시 띄워야 함. 그동안 쓰기가 끊김. `pgbouncer`도 `dc up -d --force-recreate --wait pgbouncer`
