# 사내·로컬 values 오버레이 계약

- 작업: `dp.values` (#3). 구현은 `dp.values.impl`
- 근거: ADR-0004, ADR-0005, ADR-0006, `docs/design/infra-sizing.md`, `docs/design/tasks/dp-umbrella.md`
- 확인 표시: 「시제품 확인」은 2026-12-22에 저장소 밖 사본에 이 계약대로 만들어 Helm 4.3.1로 렌더링해 본 결과. 클러스터 설치는 하지 못함

## 목표

- 저장소 루트에 `values-company.yaml`과 `values-local.yaml`을 둠. 키 구조는 같고 값만 다름
- 두 파일로 렌더링한 리소스의 kind·이름 목록이 같고, 내용 차이는 `values-diff-allow.yaml`에 적은 곳에만 있음
- 환경마다 다른 값의 키를 뒤 작업이 읽을 것까지 여기서 정함
- 회사 호스트 이름, 그룹 이름, 프록시 주소는 공개 저장소에 없고, 빠뜨리고 배포하면 렌더링이 실패함

## 범위 밖

| 항목 | 맡는 이슈 |
|---|---|
| `tools/values-diff`, 값 키 경로의 허용 목록(`values-diff-allow.yaml`의 `values` 절) | #4 |
| Secret 만들기와 주입, `secrets.schema.yaml` | #8 |
| 인증서와 `ClusterIssuer` | #9 |
| NetworkPolicy, 프록시 환경 변수 주입 | #10 |
| Ingress | #11 |
| Argo CD Application | #12 |
| CNPG `Cluster`와 백업 리소스 | #19, #20 |
| Temporal PodDisruptionBudget, 네임스페이스([Temporal 구성](../temporal.md)), UI의 SSO | #32 |
| Compose의 `env/company.env`, `env/local.env` | #14. 아래 키 표를 원본으로 씀 |

## 결정

### 오버레이에는 다른 값만

- 두 대상이 같은 값은 `charts/bot-platform/values.yaml`에만 둠. mTLS, shard 수, 이미지, Secret 이름이 여기에 들어감
- 오버레이의 모든 키는 두 파일에 다 있고 값이 서로 다름. 값이 같아지면 기본값으로 옮김
- 새로 더하는 루트 키(`postgres`의 새 키, `tls`, `ingress`, `egress`, `oidc`)의 기본값은 `values-local.yaml`과 같음. 오버레이 없이 도는 `helm lint`와 `tests/schema.sh`가 계속 통과해야 하기 때문. 오버레이 없는 설치는 지원하지 않음

### 회사 값은 자리표시자와 git 밖 파일로

- `values-company.yaml`에서 회사가 정하는 값 16개는 `<이름>.invalid` 형식. `.invalid`는 RFC 6761이 예약한 최상위 이름이라 실제 주소와 겹치지 않음
- 실제 값은 `values-company.private.yaml`에 같은 키로 적고 마지막 `-f`로 줌. 여러 `-f` 가운데 뒤의 파일이 우선함
- `.gitignore`에 `*.private.yaml`을 더함
- `bot-platform.validate`가 값 전체에서 `.invalid`를 찾으면 렌더링을 실패시키고 남은 이름을 모두 출력. 스키마를 건너뛰어도 남는 검사
- Argo CD는 비공개 저장소의 값 파일을 `ref` 소스와 `$values/...`로 받음(#12). Argo CD도 `helm template`을 쓰므로 같은 검사가 걸림
- CI와 테스트는 `tests/fixtures/values/company-site.yaml`을 비공개 파일 자리에 씀. `example.com` 예시 값만 있고, 키 목록이 곧 비공개 파일이 채울 키 목록

### 차트 밖에 두는 것

아래는 한 환경에만 필요하거나 이름이 달라 차트에 넣으면 kind·이름 목록이 갈라짐.

| 항목 | 두는 곳 |
|---|---|
| `ClusterIssuer`와 CA | cert-manager처럼 먼저 설치. 차트는 `tls.clusterIssuer` 이름만 참조 |
| 사내 시크릿 저장소 연동 리소스 | 차트 밖. 차트는 고정된 Secret 이름만 참조하므로 비밀값 출처를 고르는 값 키가 없음 |
| 로컬 개발용 OIDC 서버 | 차트 밖. 사내 SSO와 같은 자리이고 차트는 `oidc.issuerURL`만 참조 |
| 인그레스 컨트롤러 | 차트 밖. `Ingress` 리소스는 두 환경에 모두 만들고, 로컬은 컨트롤러가 없어 아무 일도 하지 않음 |

### 구성요소별 선택

- Postgres: `instances`는 1이나 3. 동기 복제(`method: any`, `number: 1`, `dataDurability: required`)는 값 키로 두지 않고 #19의 템플릿이 `instances`가 1보다 클 때 고정값으로 넣음. CNPG 1.31은 `number`가 인스턴스 수 이상이면 `Cluster`를 거부하므로 1인스턴스에는 넣을 수 없음
- Temporal: 네 서비스에 레플리카와 자원을 따로 적음. mTLS는 두 환경 모두 활성화하고 발급자만 다름
- OpenSearch: `singleNode`를 쓰지 않고 `replicas`만 바꿈. `singleNode: true`는 환경 변수 `cluster.initial_master_nodes`를 빼고 `discovery.type`을 넣어 두 환경의 변수 이름이 갈라짐(시제품 확인)
- Valkey: 두 환경 모두 한 대. 복제를 활성화하면 `Deployment`가 `StatefulSet`으로 바뀌고, Langfuse 차트는 내장 Valkey에 Sentinel을 허용하지 않아 복제해도 자동 승격이 없음
- 객체 저장소: 두 환경 모두 내장 SeaweedFS 한 대. 사내 S3 호환 저장소가 있는지는 #1에서 확인. 바꾸려면 `langfuse.s3.deploy`가 갈라져 #3의 완료 조건과 부딪히므로 그 PR에서 이 계약을 함께 고침
- Langfuse와 운영자: 레플리카만 다름. Langfuse의 PodDisruptionBudget은 레플리카 수와 무관하게 만들어짐(시제품 확인)

## 공개 인터페이스

### 렌더링과 설치

```sh
helm template bot-platform charts/bot-platform -n bot-platform -f values-local.yaml
helm template bot-platform charts/bot-platform -n bot-platform \
  -f values-company.yaml -f values-company.private.yaml
```

- 세 단계 설치 순서는 `dp-umbrella.md`의 「설치 명령」과 같음. 사내는 단계마다 `-f` 둘을 줌

### 플랫폼 키

「효과」의 이슈 번호는 그 키를 읽는 템플릿을 만드는 이슈. 그 전까지 이 키는 렌더링 결과를 바꾸지 않음.

| 키 | company | local | 효과 |
|---|---|---|---|
| `postgres.storageClass` | `postgres-storage-class.invalid` | `standard` | #19 |
| `postgres.clusters.<이름>` | 아래 표 | 아래 표 | #19 |
| `postgres.backup.endpointURL` | `https://postgres-backup-endpoint.invalid` | `http://bot-platform-s3-all-in-one:8333` | 백업 저장소 주소([CloudNativePG 백업](../postgres.md#cloudnativepg-백업)) |
| `postgres.backup.bucket` | `postgres-backup-bucket.invalid` | `postgres-backup` | 백업 버킷 |
| `postgres.backup.retentionPolicy` | `35d` | `7d` | 시점 복구 범위 |
| `postgres.backup.volumeSnapshotClass` | `postgres-snapshot-class.invalid` | `none`(스냅샷 백업을 멈춤) | 볼륨 스냅샷 종류 |
| `postgres.backup.endpointCIDRs` | `[postgres-backup-address.invalid]` | `[]` | Postgres 파드가 클러스터 밖으로 나갈 수 있는 저장소 주소 |
| `postgres.backup.sidecarResources` | 500m, 1Gi(요청과 상한이 같음) | 50m, 128Mi / 상한 1 CPU, 512Mi | 백업 사이드카의 자원 |
| `postgres.backup.endpointCASecret`, `postgres.backup.snapshotsToKeep` | 공통 값. 오버레이에 두지 않음 | 공통 값 | 저장소 인증서의 CA, 남길 스냅샷 수 |
| `postgres.pooler.instances` | 2 | 1 | 풀마다 PgBouncer 파드 수([연결 풀](../postgres.md#연결-풀)) |
| `postgres.pooler.resources.requests` | 250m, 256Mi | 20m, 64Mi | PgBouncer의 자원 요청. 상한은 공통 값 |
| `postgres.pooler.image`, `postgres.pooler.serverConnections` | 공통 값. 오버레이에 두지 않음 | 공통 값 | 이미지, 풀마다 서버 연결 상한 |
| `tls.clusterIssuer` | `tls-cluster-issuer.invalid` | `local-ca` | `Certificate`의 발급자 |
| `tls.certificates.<이름>` | 공통 값. 오버레이에 두지 않음 | 공통 값 | `Certificate`와 Secret 이름, SAN(`dnsNames`), 용도(`usages`), 전용 CA(`ca`). `compose/tls/certs.sh`도 읽음([TLS 인증서](../tls.md)) |
| `ingress.className` | `ingress-class.invalid` | `none` | `Ingress`의 컨트롤러([웹훅 인바운드](../ingress.md)) |
| `ingress.hosts.webhook` | `webhook-host.invalid` | `webhook.localhost` | `Ingress`, 인증서, 프록시의 도메인 |
| `ingress.image`, `ingress.allow.github` | 공통 값. 오버레이에 두지 않음 | 공통 값 | 웹훅 프록시의 이미지, GitHub 발신 대역 |
| `ingress.replicas` | 2 | 1 | 웹훅 프록시의 레플리카 |
| `ingress.trustedProxies` | `[ingress-trusted-proxy.invalid]` | `[127.0.0.1/32]` | `X-Forwarded-For`를 믿을 앞단 |
| `ingress.allow.jira` | `[ingress-jira-address.invalid]` | `[127.0.0.1/32]` | Jira 웹훅을 보낼 수 있는 주소 |
| `ingress.hosts.temporal` | `temporal-host.invalid` | `temporal.localhost` | #32 |
| `ingress.hosts.codec` | `codec-host.invalid` | `codec.localhost` | #35 |
| `egress.replicas` | 2 | 1 | 프록시마다 레플리카 수 |
| `egress.proxyURL` | `http://egress-proxy.invalid:3128` | `""`(직접 연결) | 프록시가 거쳐 나갈 상위 프록시 |
| `egress.noProxy` | `[egress-no-proxy.invalid]` | `[]` | 상위 프록시를 거치지 않을 허용 호스트 |
| `oidc.issuerURL` | `https://oidc-issuer.invalid` | `http://dev-oidc.dev-oidc.svc:5556` | #13, #32 |
| `oidc.groups.admin` | `oidc-admin-group.invalid` | `bot-platform-admin` | #32 |
| `oidc.groups.viewer` | `oidc-viewer-group.invalid` | `bot-platform-viewer` | #32 |
| `langfuse.langfuse.nextauth.url` | `https://langfuse-host.invalid` | `http://langfuse.localhost:3000` | 바로 적용 |

- `ingress.hosts`에 Langfuse가 없는 이유: 하위 차트가 `nextauth.url`을 템플릿으로 풀지 않아 부모 값을 참조하지 못함. 같은 호스트를 두 번 적지 않게, Langfuse용 `Ingress`는 이 URL에서 호스트를 꺼냄
- `noProxy`에는 회사 고유 항목만 적음. 클러스터 내부 이름은 봇 서비스의 `NO_PROXY`에 둠([아웃바운드와 네트워크 정책](../egress.md))
- OIDC 클라이언트 ID와 비밀값은 Secret에 두고 값 키를 만들지 않음(#8)
- 인증이 필요한 상위 프록시와 `https://` 프록시는 지원하지 않음. 스키마가 `http://<호스트>:<포트>`만 받음

Postgres 클러스터마다 키는 `instances`, `storageSize`, `walStorageSize`, `resources.requests.{cpu,memory}`, `resources.limits.{cpu,memory}`.

| 이름 | company 인스턴스 | company 데이터 / WAL | company 자원 | local |
|---|---|---|---|---|
| `runtime` | 3 | `120Gi` / `20Gi` | 요청과 상한 모두 CPU `"2"`, 메모리 `4Gi` | 넷 모두 1인스턴스, `2Gi` / `1Gi`, 요청 `100m`·`512Mi`, 상한 `"1"`·`512Mi` |
| `ontology` | 3 | `1200Gi` / `20Gi` | 같음 | 같음 |
| `temporal` | 3 | `600Gi` / `50Gi` | 같음 | 같음 |
| `langfuse` | 3 | `50Gi` / `10Gi` | 같음 | 같음 |

- 사내는 요청과 상한을 같게 둠. CNPG 문서가 Postgres에 Guaranteed QoS를 권함
- 데이터 크기와 자원은 `infra-sizing.md` 3단계의 인스턴스당 볼륨과 최소 사양. WAL 크기는 추정(클러스터별 하루 WAL의 하루치 이상. 가장 많은 `temporal`이 37GB)

### 하위 차트 키

자원은 `요청 CPU / 요청 메모리 / 상한 메모리`. CPU 상한은 적지 않음.

| 키 | company | local |
|---|---|---|
| `cloudnative-pg.replicaCount` | 2 | 1 |
| `plugin-barman-cloud.replicaCount` | 2 | 1 |
| `clickhouse-operator.manager.replicas` | 2 | 1 |
| `temporal.server.{frontend,history,matching,worker}.replicaCount` | 각 3 | 각 1 |
| `temporal.server.history.resources` | `"2"` / `4Gi` / `4Gi` | `50m` / `128Mi` / `512Mi` |
| `temporal.server.{frontend,matching,worker}.resources` | `500m` / `1Gi` / `1Gi` | `50m` / `128Mi` / `512Mi` |
| `temporal.web.replicaCount` | 2 | 1 |
| `otel-collector.replicaCount` | 2 | 1 |
| `otel-collector.resources` | `"1"` / `2Gi` / `2Gi` | `100m` / `256Mi` / `512Mi` |
| `langfuse.langfuse.{web,worker}.replicas` | 각 2 | 각 1 |
| `langfuse.langfuse.{web,worker}.resources` | `"2"` / `4Gi` / `4Gi` | `200m` / `768Mi` / `1536Mi` |
| `langfuse.clickhouse.cluster.replicas` | 3 | 1 |
| `langfuse.clickhouse.cluster.storage.size` | `800Gi` | `10Gi` |
| `langfuse.clickhouse.cluster.resources` | `"2"` / `8Gi` / `8Gi` | `300m` / `1536Mi` / `2Gi` |
| `langfuse.clickhouse.keeper.replicas` | 3 | 1 |
| `langfuse.clickhouse.keeper.storage.size` | `20Gi` | `1Gi` |
| `langfuse.clickhouse.keeper.resources` | `250m` / `256Mi` / `1Gi` | `50m` / `128Mi` / `512Mi` |
| `langfuse.redis.dataStorage.requestedSize` | `8Gi` | `1Gi` |
| `langfuse.redis.resources` | `"1"` / `1536Mi` / `1536Mi` | `50m` / `64Mi` / `256Mi` |
| `langfuse.s3.allInOne.s3.createBuckets`의 `langfuse-events` `ttl` | `90d` | `7d` |
| `langfuse.s3.allInOne.data.size` | `1200Gi` | `5Gi` |
| `langfuse.s3.allInOne.resources` | `"2"` / `4Gi` / `4Gi` | `100m` / `256Mi` / `1Gi` |
| `opensearch.replicas` | 3 | 1 |
| `opensearch.opensearchJavaOpts` | `-Xms4g -Xmx4g` | `-Xms768m -Xmx768m` |
| `opensearch.resources` | `"2"` / `8Gi` / `8Gi` | `300m` / `1536Mi` / `1536Mi` |
| `opensearch.persistence.size` | `100Gi` | `5Gi` |

- company는 `infra-sizing.md` 3단계의 최소 열. 볼륨은 같은 문서의 인스턴스당 볼륨이고, 객체 저장소 `1200Gi`는 월 360GB의 90일치에 여유를 더한 값
- local은 추정. 요청 합계가 Postgres까지 1.91 vCPU, 7.75GiB(시제품 확인). 4 vCPU·12GiB 안에 쿠버네티스 제어부와 함께 넣으려고 요청을 낮추고 상한은 유휴 측정값 위로 둠
- company 요청 합계는 60.27 vCPU, 143.38GiB(시제품 확인. 봇 서비스와 에이전트 제외)

### 기본값에 더하는 공통 값(`charts/bot-platform/values.yaml`)

- 위 「플랫폼 키」는 기본값에도 local 값으로 적음. `langfuse.langfuse.nextauth.url`도 같음
- Temporal mTLS

```yaml
temporal:
  server:
    tls:
      internode:
        enabled: true
        secretName: temporal-internode-tls
        requireClientAuth: true
        serverName: temporal-internode
      frontend:
        enabled: true
        secretName: temporal-frontend-tls
        requireClientAuth: true
        serverName: temporal-frontend
  web:
    tls:
      enabled: true
      secretName: temporal-web-tls
      serverName: temporal-frontend
      enableHostVerification: true
```

- 세 Secret의 키는 `tls.crt`, `tls.key`, `ca.crt`. `temporal-internode-tls`는 전용 CA가, 나머지는 `tls.clusterIssuer`가 발급([mTLS](../temporal.md#mtls)). 인증서가 생기기 전에는 Temporal 파드가 볼륨을 기다리며 시작하지 않음
- `temporal-internode-tls`와 `temporal-frontend-tls`는 서버와 클라이언트 용도를 모두 가져야 함. 서버의 시스템 워크플로는 `temporal-worker-tls`로, admin-tools는 frontend 인증서로 frontend에 접속함
- `serverName`은 각 인증서의 SAN에 들어가야 함

### `values.schema.json`

- 루트 `properties`와 `required`에 `tls`, `ingress`, `egress`, `oidc`를 더함
- 새 객체는 전부 `additionalProperties: false`이고 적은 키가 모두 `required`. `dp-umbrella.md`의 「`postgres`: 키 `image` 하나」는 이 계약으로 대체
- 더하는 `definitions`

| 이름 | 규칙 |
|---|---|
| `name` | 문자열, `minLength: 1` |
| `url` | `^https?://[^@/ ]+(/.*)?$` |
| `size` | `^[1-9][0-9]*(Mi\|Gi\|Ti)$` |
| `emptyPlaintext` | 문자열이나 null, `maxLength: 0` |
| `s3Upload` | `accessKeyId.value`와 `secretAccessKey.value`가 `emptyPlaintext`. 다른 키는 검사하지 않음 |
| `pgCluster` | `instances`는 `enum: [1, 3]`, `storageSize`·`walStorageSize`는 `size`, `resources`는 `pgResources` |
| `pgResources` | `requests`와 `limits` 모두 `cpu`(`name`)와 `memory`(`size`)가 있어야 함 |

- 경로별 규칙
  - `postgres.backup.endpointURL`, `oidc.issuerURL`: `url`. `postgres.backup.retentionPolicy`: `^[1-9][0-9]*d$`
  - `egress.proxyURL`: `^(http://[A-Za-z0-9.-]+:[0-9]+)?$`. `egress.noProxy`와 `egress.allow.<구성요소>`: `egressHost`(소문자 호스트 이름)의 배열
  - `tls.certificates`: 인증서가 하나 이상. 항목마다 `dnsNames`(`name`의 배열)와 `usages`(`server auth`, `client auth`)가 비어 있지 않아야 하고 다른 키는 거부. `temporal-internode-tls`는 필수이고 `ca`가 `const: temporal-internode-ca`. 다른 인증서의 `ca`는 거부
  - `ingress.trustedProxies`, `ingress.allow.*`: `cidrs`. 하나 이상의 `<주소>/<1 이상의 길이>`나 `<이름>.invalid`. 전체를 여는 `/0`은 거부
  - `tls`, `ingress`, `oidc.groups`의 나머지와 `postgres.storageClass`, `postgres.backup.bucket`, `postgres.backup.volumeSnapshotClass`: `name`
  - `postgres.backup.endpointCIDRs`: `cidrs`나 빈 배열. `postgres.backup.endpointCASecret`: 문자열. `postgres.backup.snapshotsToKeep`: 1 이상의 정수. `postgres.backup.sidecarResources`: `pgResources`
  - `temporal.server.tls.{internode,frontend}`: `enabled`와 `requireClientAuth`가 `const: true`, `secretName`과 `serverName` 필수. internode의 `secretName`은 `const: temporal-internode-tls`. `temporal.web.tls`: `enabled`와 `enableHostVerification`이 `const: true`, 나머지는 같음
  - `temporal.server.config.tls`: `refreshInterval`, `expirationChecks`, `systemWorker`만 받고 모두 필수. `systemWorker`는 `const`. 하위 차트가 `temporal.server.tls`로 만든 설정 위에 이 값을 덮어쓰므로 다른 키를 받으면 `requireClientAuth: false`가 위 `const`를 거치지 않음. 간격은 1초~59분, `warningWindow`는 `const: 336h`([인증서 교체](../temporal.md#인증서-교체))
  - `temporal.server.dynamicConfig`: `system.enableRingpopTLS`가 `const: [{value: true}]`
  - `emptyPlaintext`를 쓰는 `langfuse` 아래 19곳: `langfuse.salt.value`, `langfuse.encryptionKey.value`, `langfuse.nextauth.secret.value`, `langfuse.licenseKey.value`, `langfuse.smtp.connectionUrl`, `postgresql.auth.password`, `postgresql.directUrl`, `postgresql.shadowDatabaseUrl`, `redis.auth.password`, `clickhouse.auth.password`, `s3.auth.rootPassword`, `s3.accessKeyId.value`, `s3.secretAccessKey.value`, `s3Upload`를 쓰는 `s3.eventUpload`·`s3.mediaUpload`·`s3.batchExport`의 `accessKeyId.value`와 `secretAccessKey.value`

### 자리표시자 검사(`templates/_helpers.tpl`)

`bot-platform.validate`의 `tags.data` 검사 뒤에 더함.

```yaml
{{- $left := regexFindAll "[A-Za-z0-9-]+\\.invalid" (toJson .Values) -1 | uniq -}}
{{- if $left -}}
{{- fail (printf "bot-platform: 채우지 않은 자리표시자: %s. 회사 값 파일을 -f로 함께 줌" (join ", " $left)) -}}
{{- end -}}
```

### `values-diff-allow.yaml`

```yaml
# 두 values로 렌더링한 결과에서 달라도 되는 곳. *는 / 사이 한 마디
schemaVersion: 1
rendered:
  - {resource: "*/*", path: spec/replicas, why: 레플리카 수}
  - {resource: "*/*", path: "spec/template/spec/containers/*/resources/*/*", why: 자원}
  - {resource: "*Cluster/bot-platform-langfuse", path: "spec/containerTemplate/resources/*/*", why: 자원}
  - {resource: "PersistentVolumeClaim/*", path: spec/resources/requests/storage, why: 디스크 크기}
  - {resource: "StatefulSet/*", path: "spec/volumeClaimTemplates/*/spec/resources/requests/storage", why: 디스크 크기}
  - {resource: "*Cluster/bot-platform-langfuse", path: spec/dataVolumeClaimSpec/resources/requests/storage, why: 디스크 크기}
  - {resource: StatefulSet/bot-platform-otel-collector, path: "spec/template/spec/containers/*/env/[GOMEMLIMIT]/value", why: 차트가 메모리 상한에서 계산}
  - {resource: StatefulSet/opensearch-cluster-master, path: "spec/template/spec/containers/*/env/[OPENSEARCH_JAVA_OPTS]/value", why: 힙 크기}
  - {resource: StatefulSet/opensearch-cluster-master, path: "spec/template/spec/containers/*/env/[cluster.initial_master_nodes]/value", why: 차트가 레플리카 수에서 계산}
  - {resource: "Deployment/bot-platform-langfuse-*", path: "spec/template/spec/containers/*/env/[NEXTAUTH_URL]/value", why: 도메인}
  - {resource: Deployment/bot-platform-obs-daily, path: "spec/template/spec/containers/*/env/[RETENTION_DAYS]/value", why: "보관 기간: ClickHouse의 trace"}
  - {resource: Job/bot-platform-bucket-hook, path: "spec/template/spec/containers/*/command/[2]", why: "보관 기간: 수신 원본 버킷의 ttl"}
  - {resource: ConfigMap/bot-platform-langfuse-env, path: data/AUTH_CUSTOM_ISSUER, why: IdP}
  - {resource: Secret/bot-platform-s3-sftp-secret, path: "stringData/*", why: 렌더링마다 무작위. 읽는 파드 없음}
  - {resource: "Certificate/*", path: spec/issuerRef/name, why: 인증서 발급자}
  - {resource: Certificate/edge-tls, path: "spec/dnsNames/*", why: 도메인}
  - {resource: Ingress/webhook, path: spec/ingressClassName, why: 도메인을 받는 인그레스 컨트롤러}
  - {resource: Ingress/webhook, path: "spec/rules/*/host", why: 도메인}
  - {resource: Ingress/webhook, path: "spec/tls/*/hosts/*", why: 도메인}
  - {resource: Deployment/edge-proxy, path: "spec/template/spec/containers/*/env/[WEBHOOK_HOST]/value", why: 도메인}
  - {resource: Deployment/edge-proxy, path: "spec/template/spec/containers/*/env/[WEBHOOK_TRUSTED_PROXIES]/value", why: 앞단 주소}
  - {resource: Deployment/edge-proxy, path: "spec/template/spec/containers/*/env/[WEBHOOK_JIRA_ALLOW]/value", why: Jira 주소}
# 아직 읽는 템플릿이 없는 오버레이 키. 템플릿을 만드는 이슈가 지움
pending:
  - {key: postgres.storageClass, issues: [19]}
  - {key: postgres.clusters, issues: [19]}
  - {key: ingress.hosts.temporal, issues: [32]}
  - {key: ingress.hosts.codec, issues: [35]}
  - {key: oidc.groups, issues: [32]}
```

- `resource`는 `<kind>/<이름>`. `path`는 `/`로 이은 필드 경로
- 목록 원소는 모든 원소에 겹치지 않는 `name`이 있으면 `[이름]`, 아니면 `[번호]`. 환경 변수가 끼어들어도 뒤 항목이 밀리지 않음
- `*`는 한 마디 안에서만 맞음. 규칙의 `[`는 글자 그대로 비교

### 오버레이 키를 더하거나 쓰기 시작할 때

- 새 키: 두 오버레이, `values.yaml`, 스키마, 이 문서의 표를 한 PR에서 고침
- 새 키가 `values-diff-allow.yaml`의 `values` 절에 있는 패턴에 맞지 않으면 규칙을 이유와 함께 더함. ADR-0006 「값으로만 다른 것」에 드는 키만 가능(`tools/values-diff`, #4)
- 템플릿이 `pending`의 키를 읽기 시작하면 그 항목을 지우고, 새로 생긴 렌더링 차이를 `rendered`에 이유와 함께 더함. 일부 키만 읽기 시작했으면 남은 키로 항목을 나눔
- 부모 값을 하위 차트의 환경 변수로 넘길 때는 우산 차트가 ConfigMap을 만들고 하위 차트의 `additionalEnvFrom`(Langfuse)이나 `additionalEnvConfigMapName`(Temporal UI)으로 참조. 비공개 파일에 같은 주소를 두 번 적는 일을 막음

## 오류 종류와 실패 때 동작

| 상황 | 막는 곳 | 메시지에 들어가는 말 | 동작 |
|---|---|---|---|
| 회사 값 파일을 빠뜨렸거나 일부만 채움 | 템플릿 | `채우지 않은 자리표시자: <이름들>` | 렌더링 실패. 클러스터는 그대로 |
| 모르는 플랫폼 키 | 스키마 | `additional properties '<키>' not allowed` | 같음 |
| 인스턴스 2개 | 스키마 | `/postgres/clusters/<이름>/instances` | 같음 |
| 평문 비밀값 | 스키마 | `maxLength: got <n>, want 0` | 같음 |
| 프록시 URL에 사용자·비밀번호 | 스키마 | `/egress/proxyURL`, `does not match pattern` | 같음. 이 메시지는 값을 그대로 출력하므로 실제 비밀번호를 넣어 테스트하지 않음 |
| mTLS 비활성화 | 스키마 | `value must be true` | 같음 |
| 허용 밖 렌더링 차이, 한쪽에만 있는 리소스 | `tests/render-same.sh` | `허용 밖 차이: <리소스> <경로>`, `한쪽에만 있음: <리소스>` | CI 실패 |
| 하위 차트 키 오타 | `tests/render-same.sh` | `효과 없음: <키>` | CI 실패 |
| `helm`, `yq`, `python3` 중 하나가 없음 | `tests/render-same.sh` | `<도구> 없음` | 종료 코드 2 |
| Temporal 인증서 Secret이 없음 | kubelet | 볼륨 마운트 실패 이벤트(예상. 설치로 확인하지 못함) | 파드가 시작하지 않고 기다림 |

## 테스트

`tests/render-same.sh` 하나에 둠. 클러스터와 네트워크를 쓰지 않음. company는 `values-company.yaml`과 `tests/fixtures/values/company-site.yaml`을 함께 줌.

| 이름 | 확인하는 것 |
|---|---|
| `render_company`, `render_local` | 렌더링 성공 |
| `overlays_have_same_keys` | 두 오버레이의 잎 키 경로 집합이 같음 |
| `overlays_hold_only_differences` | 모든 키의 값이 서로 다름 |
| `company_placeholders_match_site_fixture` | `.invalid`가 든 키 집합이 예시 파일의 키 집합과 같음 |
| `company_without_site_values_rejected` | 예시 파일 없이 실패하고 stderr에 자리표시자 이름이 모두 나옴. `--skip-schema-validation`으로 실행 |
| `renders_same_kinds_and_names` | `<kind>/<이름>` 목록이 같음 |
| `first_install_renders_same_kinds_and_names` | `tags.data=false`에서도 같음 |
| `rendered_differences_allowed` | 모든 차이가 `rendered` 규칙에 맞음 |
| `unlisted_difference_is_reported` | local에 `temporal.web.image.pullPolicy=Always`를 주면 허용 밖 차이로 그 한 곳만 보고 |
| `missing_resource_is_reported` | local에 `opensearch.maxUnavailable=0`을 주면 빠진 PodDisruptionBudget만 보고 |
| `allow_rules_all_used` | 규칙마다 실제 차이가 하나 이상 있음 |
| `overlay_keys_take_effect` | company에서 키 하나를 local 값으로 바꾸면 렌더링이 달라짐. `pending` 항목은 바꿔도 같아야 함 |
| `renders_no_secret_values` | 두 렌더링에서 값이 든 Secret이 `bot-platform-s3-sftp-secret` 하나뿐 |
| `rendered_env_has_no_inline_secret` | 이름에 비밀값 낱말이 든 환경 변수에 평문 `value`가 없음. 주소에 `사용자:비밀번호@`가 없음. 평문을 넣은 사본은 보고됨 |
| `schema_rejects_plaintext_secret` | 위 19곳에 값을 주면 19곳 모두 거부 |
| `schema_rejects_proxy_credentials` | `egress.proxyURL`, `oidc.issuerURL`, `postgres.backup.endpointURL`의 `사용자:비밀번호@` 거부 |
| `schema_rejects_malformed_size` | 클러스터 네 곳의 저장 용량과 메모리에 `10`, `10G`, `0Gi`를 주면 모두 거부 |
| `schema_rejects_malformed_retention` | `postgres.backup.retentionPolicy`의 `35`, `5w`, `0d` 거부 |
| `schema_rejects_mtls_off` | 불리언 여섯 개를 `false`로 주면 모두 거부 |
| `schema_rejects_raw_temporal_tls` | `temporal.server.config.tls`에 끄는 값, 켜는 값, `null`을 하나씩 주면 모두 거부. 빈 객체는 설정을 바꾸지 않음 |
| `schema_rejects_two_instances` | `instances: 2` 거부 |
| `schema_rejects_unknown_platform_key` | 새 객체 11곳(`postgres`, `postgres.clusters`, `postgres.clusters.runtime`, `postgres.backup`, `tls`, `ingress`, `ingress.hosts`, `ingress.allow`, `egress`, `oidc`, `oidc.groups`)의 모르는 키 거부 |
| `private_values_ignored` | `git check-ignore`가 `values-company.private.yaml`을 무시 대상으로 답함 |

### 안전장치마다 빼면 실패해야 하는 테스트

| 안전장치 | 빼는 방법 | 실패해야 하는 테스트 |
|---|---|---|
| 허용 목록 밖 차이 금지(비교기) | 규칙 대조를 건너뛰고 빈 목록을 돌려줌 | `unlisted_difference_is_reported` |
| 허용 목록 밖 차이 금지(리소스 목록) | 한쪽에만 있는 리소스 보고를 삭제 | `missing_resource_is_reported` |
| 허용 목록 밖 차이 금지(값) | 두 오버레이에 서로 다른 `temporal.server.config.logLevel` 추가 | `rendered_differences_allowed` |
| 같은 kind·이름 목록 | company에만 `langfuse.redis.replica.enabled: true` | `renders_same_kinds_and_names` |
| 같은 키 구조 | local에서 `oidc.groups.viewer` 삭제 | `overlays_have_same_keys` |
| 비밀값 금지(스키마) | `emptyPlaintext.maxLength` 삭제 | `schema_rejects_plaintext_secret` |
| 비밀값 금지(S3 업로드 키) | `langfuse.s3`의 `eventUpload`, `mediaUpload`, `batchExport`나 `s3Upload`의 두 키 중 하나 삭제 | `schema_rejects_plaintext_secret` |
| 비밀값 금지(프록시) | `egress.proxyURL.pattern` 삭제 | `schema_rejects_proxy_credentials` |
| 비밀값 금지(주소) | `definitions.url.pattern` 삭제 | `schema_rejects_proxy_credentials` |
| 용량 형식 | `definitions.size.pattern` 삭제 | `schema_rejects_malformed_size` |
| 보관 기간 형식 | `postgres.backup.retentionPolicy.pattern` 삭제 | `schema_rejects_malformed_retention` |
| 비밀값 금지(환경 변수 값) | 기본값의 `langfuse.langfuse.additionalEnv`에 평문 `AUTH_CUSTOM_CLIENT_SECRET` 추가 | `rendered_env_has_no_inline_secret` |
| 비밀값 금지(환경 변수 검사기) | 이름 검사 조건을 항상 거짓으로 바꿈 | `rendered_env_has_no_inline_secret` |
| 비밀값 금지(Secret 리소스) | 기본값의 `langfuse.extraManifests`에 값이 든 Secret 추가 | `renders_no_secret_values` |
| 비밀값 금지(커밋) | `.gitignore`의 `*.private.yaml` 삭제 | `private_values_ignored` |
| 회사 값 금지 | `ingress.hosts.webhook`에 `.invalid`가 아닌 주소 | `company_placeholders_match_site_fixture` |
| 자리표시자 검사 | 템플릿의 `fail` 삭제 | `company_without_site_values_rejected` |
| mTLS 강제 | `requireClientAuth`의 `const` 삭제 | `schema_rejects_mtls_off` |
| mTLS 강제(직접 지정) | `temporal.server.config.tls`의 `additionalProperties: false` 삭제 | `schema_rejects_raw_temporal_tls` |
| 인스턴스 수 | `instances.enum` 삭제 | `schema_rejects_two_instances` |
| 플랫폼 키 오타 | `oidc`의 `additionalProperties` 삭제 | `schema_rejects_unknown_platform_key` |
| 하위 차트 키 오타 | 두 오버레이에 `temporal.server.histroy.replicaCount` 추가 | `overlay_keys_take_effect` |
| 쓰이지 않는 키 표시 | `tls.clusterIssuer`를 읽는 템플릿을 만들고 `pending`은 그대로 둠 | `overlay_keys_take_effect` |

- 시제품에서 표의 줄을 하나씩 적용해 적힌 테스트가 실패하는 것을 확인. 다른 테스트가 함께 실패하는 줄도 있음

### 작성 규칙

- bash가 도구를 확인하고 비교는 `tests/doc-links.sh`처럼 안에 든 python3 표준 라이브러리로 함. YAML은 `yq -o=json -I0`으로 바꿔 읽음
- 테스트마다 `ok <이름>`이나 `FAIL <이름>`을 출력하고 끝까지 돈 뒤 하나라도 실패하면 1로 끝남. 건너뛰기 분기를 두지 않음
- 거부 테스트는 명령이 실패하고 stderr에 위 메시지와 값 경로가 함께 있을 때만 통과
- 같은 `<kind>/<이름>`이 한 렌더링에 두 번 나오면 실패. 덮어써서 차이를 놓치는 일을 막음
- 비밀값 낱말은 `PASSWORD`, `SECRET`, `TOKEN`, `KEY`, `SALT`, `CREDENTIALS`. 환경 변수 이름을 `_`와 `.`로 나눈 마디가 이 낱말과 같을 때만 봄. `VALKEY_LOGLEVEL`은 걸리지 않음. 값이 `/`로 시작하면 파일 경로라 뺌
- `overlay_keys_take_effect`는 매번 무작위인 `bot-platform-s3-sftp-secret`을 빼고 비교. 값은 `--set-json`으로 줌. 키마다 한 번 렌더링해 전체가 약 45초(시제품 확인)

## 파일별 변경

`dp.values.impl`의 touches는 이 표.

| 파일 | 내용 |
|---|---|
| `values-company.yaml` | 위 표의 company 열. 새 파일 |
| `values-local.yaml` | 위 표의 local 열. 새 파일 |
| `values-diff-allow.yaml` | 위 내용. 새 파일 |
| `charts/bot-platform/values.yaml` | 플랫폼 키의 기본값, Temporal mTLS, `nextauth.url` |
| `charts/bot-platform/values.schema.json` | 위 스키마 |
| `charts/bot-platform/templates/_helpers.tpl` | 자리표시자 검사 |
| `tests/render-same.sh` | 위 테스트. 새 파일, 실행 권한 |
| `tests/fixtures/values/company-site.yaml` | 자리표시자 키 16개의 `example.com` 예시. 새 파일 |
| `.github/workflows/chart.yml` | `tests/schema.sh` 뒤에 `tests/render-same.sh` 단계 |
| `.gitignore` | `*.private.yaml` |
| `README.md` | 폴더 표의 상태, 「차트 검사」에 `tests/render-same.sh`, 회사 값 파일 만드는 법(예시 파일을 `values-company.private.yaml`로 복사해 채움) |

- `tests/schema.sh`, `tests/fixtures/umbrella/`, `versions.yaml`, `Chart.yaml`은 고치지 않음. 이미지와 하위 차트가 그대로
- `AGENTS.md`는 Helm을 바꾸면 Compose도 같은 PR에서 바꾸라고 적음. Compose 파일이 아직 없어 이번에는 해당 없음. #14가 이 문서의 키 표를 옮김
- `AGENTS.md`의 복구 리허설 링크 규칙도 이번에는 해당 없음. 설치된 클러스터가 없고 Temporal persistence 값은 그대로임

## 검증 명령

```sh
helm dependency build charts/bot-platform
helm lint charts/bot-platform
bash tests/schema.sh
bash tests/render-same.sh
```

- 기대: 종료 코드 0. `tests/schema.sh`의 마지막 줄은 `28개 실행, 0개 실패`, `tests/render-same.sh`는 `21개 실행, 0개 실패`
- 그 뒤 버린 작업 사본에서 안전장치 표를 한 줄씩 적용해 실패를 확인
- push 전에 `git diff origin/main`에서 회사 이름, 로컬 경로, 사내 주소를 찾음

## 확인 못 한 것

- 사내 값으로 클러스터 설치. 로컬 값은 `ci/kind/smoke.sh`가 4 vCPU 노드 하나에 설치해 모든 파드가 뜨는 것을 확인
- 자원과 디스크 값은 산정치이고 부하 테스트(#38)로 고침
- OpenSearch는 `network.host: 0.0.0.0`이라 한 대여도 bootstrap 검사를 함. 노드의 `vm.max_map_count`가 262144 이상이어야 하고, 사내 노드와 로컬 VM의 값은 확인하지 못함
- [미확인] 빈 문자열 프록시 환경 변수를 모든 구성요소가 직접 연결로 다루는지. #10에서 확인
- [미확인] 사내의 인증서 발급자 종류. `ClusterIssuer`로 연결할 수 없으면 `tls` 키를 고침
- 비공개 파일 자체는 공개 CI가 검사하지 못함. 빠진 값은 배포 때의 렌더링이 막지만 틀린 값은 막지 못함

## 출처

- `.invalid` 예약: https://www.rfc-editor.org/rfc/rfc6761#section-6.4
- 여러 값 파일의 우선순위: https://helm.sh/docs/helm/helm_install/
- Argo CD에서 다른 저장소의 값 파일 쓰기: https://argo-cd.readthedocs.io/en/stable/user-guide/multiple_sources/
- CNPG의 동기 복제 검사: https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/internal/webhook/v1/cluster_webhook.go
- CNPG 자원 권고: https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/resource_management.md
- Temporal 차트의 TLS 값: https://github.com/temporalio/helm-charts/blob/main/charts/temporal/values.yaml
- Langfuse 차트의 Valkey·ClickHouse 제약: https://github.com/langfuse/langfuse-k8s
- OpenSearch bootstrap 검사와 힙 크기: https://docs.opensearch.org/latest/install-and-configure/install-opensearch/index/
- kind의 기본 StorageClass: https://github.com/kubernetes-sigs/kind/blob/main/pkg/build/nodeimage/const_storage.go
