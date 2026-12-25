# TLS 인증서

## 발급자

| 대상 | 발급자 | 적용 |
|---|---|---|
| 로컬 | 자체 서명 루트 CA로 서명하는 `ClusterIssuer` `local-ca` | `kubectl apply -f compose/tls/clusterissuer-local.yaml` |
| 사내 | 사내 CA를 담은 `ClusterIssuer` | `compose/tls/clusterissuer-company.yaml` 머리의 명령 |
| Compose | `compose/tls/certs.sh`가 직접 발급 | CA를 주지 않으면 자체 서명 CA 생성 |

- `temporal-internode-tls`만 위 발급자 대신 전용 CA가 서명함. 쿠버네티스는 차트의 `Issuer` `temporal-internode-ca`, Compose는 `certs.sh`가 만드는 `temporal-internode-ca.crt`([이유](temporal.md#mtls))
- `ClusterIssuer`는 cert-manager 설치 뒤, `bot-platform` 설치 전에 적용. 차트는 `tls.clusterIssuer` 이름만 참조([값 계약](tasks/dp-values.md))

## 인증서

이름과 Secret 이름이 같고, 목록은 `charts/bot-platform/values.yaml`의 `tls.certificates` 하나. Helm 템플릿과 `certs.sh`가 함께 읽음.

| 이름 | 접속 이름 | 용도 | Temporal 역할 | 읽는 쪽 |
|---|---|---|---|---|
| `temporal-internode-tls` | `temporal-internode` | 서버, 클라이언트 | 없음 | Temporal 서버 |
| `temporal-frontend-tls` | `temporal-frontend` | 서버, 클라이언트 | `admin` | Temporal frontend, admin-tools |
| `temporal-worker-tls` | `temporal-worker` | 클라이언트 | `system` | Temporal 서버의 시스템 워크플로가 frontend에 접속할 때 |
| `temporal-web-tls` | `temporal-web` | 클라이언트 | `operator` | Temporal UI |
| `bot-dispatcher-tls`, `bot-worker-tls` | `bot-dispatcher`, `bot-worker` | 클라이언트 | `dispatcher`, `worker` | bot-runtime의 디스패처와 워커. 서비스를 더하는 PR이 붙임 |
| `<클러스터>-pg-server-tls` | `<클러스터>-pg-rw`, `-r`, `-ro` | 서버 | 없음 | CNPG `Cluster` 넷(`runtime`, `ontology`, `temporal`, `langfuse`). `temporal`의 CA는 Temporal 서버와 스키마 Job도 읽음 |
| `pgbouncer-tls` | `pgbouncer`, `runtime-pooler-rw`, `ontology-pooler-rw`, `ontology-pooler-ro` | 서버 | 없음 | Compose의 PgBouncer, CNPG `Pooler` 셋 |

- Temporal frontend는 인증서의 CN(첫 접속 이름)으로 역할을 정함([권한](temporal.md#권한)). 첫 접속 이름을 바꾸면 서버의 주체 표에 없는 이름이 되어 모든 요청이 거부됨
- SAN: 접속 이름마다 `<이름>`, `<이름>.<네임스페이스>`, `.svc`, `.svc.cluster.local`
- 키: ECDSA P-256. 갱신 때마다 새 키
- 유효 90일, 만료 30일 전 갱신

- 웹훅 도메인의 `edge-tls`는 이 목록 밖. 도메인이 대상마다 달라 `templates/ingress/ingress.yaml`과 `compose/proxy/cert.sh`가 만듦([웹훅 인바운드](ingress.md#인증서))

- 복제용 `<클러스터>-pg-replication-tls`, `Pooler`의 `<클러스터>-pg-pooler`, 두 인증서의 CA도 이 목록 밖. 클러스터마다 다른 CA가 발급하고 Compose는 비밀번호로 복제함([Postgres 구성](postgres.md#cloudnativepg의-인증서와-접속-규칙))

## 발급 순서

- 인증서는 운영자 단계(`tags.operators`)에 두고 `Cluster`는 데이터 단계(`tags.data`)에 둠. 두 단계 사이에 발급이 끝난 것을 확인([설치 명령](tasks/dp-umbrella.md#설치-명령))
- CNPG 1.31.0은 `Cluster`의 첫 조정이 성공해야 지정한 인증서 Secret을 감시 대상에 넣음. 인증서가 늦게 생기면 그 생성을 알아채지 못하고 재시도 간격만 기다림. `DatabaseRole`이 생길 때마다 실패가 쌓여 간격이 1000초까지 늘어남(kind에서 재현)
- `Unable to create required cluster objects`에서 멈춘 `Cluster`는 `kubectl -n bot-platform rollout restart deployment/bot-platform-cloudnative-pg`로 바로 다시 시도하게 할 수 있음

## 만료 경보

- 쿠버네티스: ConfigMap `bot-platform-tls-alerts`의 `tls.rules.yaml`. 차트의 Prometheus가 cert-manager 지표를 모으고 만료 14일 미만이 1시간 이어지면 경보
- Temporal 서버가 읽어 둔 인증서는 두 대상 모두 [따로 봄](temporal.md#만료-경보)
- Compose: `compose/tls/certs.sh check <디렉터리>`가 14일 안 만료, SAN, CA, 키 짝이 어긋나면 종료 코드 1. Temporal이 쓰지 않는 인증서의 주기 실행과 알림 연결은 Compose 구성(#14)에서

## Compose 발급

```sh
compose/tls/certs.sh issue <디렉터리>                      # 자체 서명
compose/tls/certs.sh issue <디렉터리> <CA 인증서> <CA 키>  # 사내 CA
compose/tls/certs.sh check <디렉터리>
```

- 디렉터리는 git 밖에 둠. 키 파일은 0600
- `issue`를 다시 실행하면 남은 기간 30일 미만이거나 검사에 실패한 인증서만 발급. 모두 발급하고 검사한 뒤에만 파일을 옮김. 인증서 목록 읽기, 서명, 검사 가운데 하나라도 실패하면 CA 인증서를 포함해 쓰던 파일을 바꾸지 않고 종료 코드 1. Temporal은 새 파일을 스스로 읽음([인증서 교체](temporal.md#인증서-교체)). 나머지 서비스의 재시작은 Compose 구성(#14)에서
- CA 교체와 CA 만료(자체 서명 5년)는 자동이 아님. 새 CA와 키를 주고 `issue`를 실행하면 `temporal-internode-tls`를 뺀 모든 인증서를 다시 발급. internode 전용 CA는 `temporal-internode-ca.crt`와 `.key`를 지운 뒤 `issue`를 실행하면 새로 만듦
- `check`는 인증서마다 자기 CA로 검사함. `temporal-internode-tls`가 공통 CA로 서명됐거나 두 CA 가운데 하나가 14일 안에 만료하면 종료 코드 1

## 남은 것

- OpenSearch 데모 인증서 교체([우산 차트 계약](tasks/dp-umbrella.md))
- Langfuse, ClickHouse, OTel Collector, OpenSearch 구간의 TLS
