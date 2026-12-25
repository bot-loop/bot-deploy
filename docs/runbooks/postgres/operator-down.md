# CNPG 운영자 장애

명령의 `k`, `primary`, `sql`은 [명령 준비](README.md#명령-준비). 형태 A만.

- 운영자가 멈춰도 Postgres는 계속 읽고 씀. 대신 자동 장애 조치, 복제 구성, 백업 예약이 멈춤. 이때 주 서버를 잃으면 [주 서버 없음](primary-missing.md)으로 이어짐
- 백업 플러그인(`plugin-barman-cloud`)만 멈춰도 같음. 운영자가 플러그인에 닿지 못하면 조정 전체를 멈춤
- 운영자가 멈췄다는 경보는 없음. `Cluster`를 바꾸는 명령이나 동기화가 `failed calling webhook "mcluster.cnpg.io"`로 실패해서 알게 됨

## 확인

```sh
k get deployment,pod -l 'app.kubernetes.io/name in (cloudnative-pg, plugin-barman-cloud)' -o wide
k get cluster
k get endpointslice -l kubernetes.io/service-name=cnpg-webhook-service
k logs -l app.kubernetes.io/name=cloudnative-pg --prefix --tail=5 | cut -c1-300
```

- `kubectl get cluster`의 상태는 운영자가 마지막에 적은 값임. 운영자가 멈추면 정상으로 남아 있음
- 상태가 `Cluster cannot proceed to reconciliation due to an error while interacting with plugins`면 플러그인부터 봄

## 되살리기

```sh
k rollout restart deployment -l 'app.kubernetes.io/name in (cloudnative-pg, plugin-barman-cloud)'
k rollout status deployment -l 'app.kubernetes.io/name in (cloudnative-pg, plugin-barman-cloud)' --timeout=180s
```

| 뜨지 않는 이유 | 할 일 |
|---|---|
| `Pending`, 노드 둘 이상이 `NotReady` | [노드에 걸린 파드 지우기](primary-missing.md#2-운영자와-플러그인-되살리기) |
| 이미지를 받지 못함 | 사내 레지스트리와 `versions.yaml`의 다이제스트 |
| 플러그인의 `barman-cloud-server-tls`가 없음 | [인증서](certificate-expiry.md) |
| 버전을 올린 직후 | [업그레이드 런북](../postgres-upgrade.md)과 [되돌림](../../design/tasks/dp-argocd.md#되돌림) |

- 운영자 파드가 떠도 몇 초 동안 웹훅이 접속을 거부할 수 있음. 다시 시도

## 확인

운영자가 `Cluster`를 다시 다루는지. 쓰지 않는 주석을 달았다가 지움

```sh
k annotate cluster "$pg" bot-platform/runbook=check
k annotate cluster "$pg" bot-platform/runbook-
k get lease
k get cluster "$pg" -o jsonpath='{.status.phase}{"\n"}'
```
