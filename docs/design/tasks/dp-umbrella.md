# 우산 차트 `bot-platform` 계약

- 작업: `dp.umbrella` (#2). 구현은 `dp.umbrella.impl`, 확인은 `dp.umbrella.verify`
- 근거: ADR-0004, ADR-0005, ADR-0006, `docs/design/infra-sizing.md`
- 확인 표시: 「렌더링 확인」은 2026-12-22에 시제품 차트를 Helm 4.3.1과 3.22.1로 렌더링해 본 결과. 클러스터 설치는 하지 못함(「확인 못 한 것」)

## 목표

- `charts/bot-platform` 하나로 운영자(CloudNativePG, Barman Cloud Plugin, ClickHouse)와 데이터 구성요소(Temporal, OTel Collector, Langfuse, OpenSearch)를 설치
- 잘못된 값 키와 다이제스트 없는 이미지를 렌더링 단계에서 거부
- 차트·이미지·Postgres·Temporal 버전을 저장소 루트 `versions.yaml` 한 곳에서 대조

## 범위 밖

| 항목 | 맡는 작업 |
|---|---|
| CNPG `Cluster`, `Pooler`, 백업 리소스 | `dp.cnpg-cluster`, `dp.pool`, `dp.cnpg-backup` |
| cert-manager `Issuer`, `Certificate` | `dp.tls` |
| `values-company.yaml`, `values-local.yaml` | `dp.values` |
| Secret 만들기와 주입 | `dp.secrets` |
| Collector 파이프라인과 대시보드 | `dp.obs` |
| Temporal 레플리카·PDB, mTLS, Authorizer | `dp.tp-helm`, `dp.tp-mtls`, `dp.tp-authz` |
| 봇 서비스 차트 | 서비스 저장소가 이미지와 OCI 차트를 낸 뒤 버전 PR. 아래 「서비스 차트 추가」 |

## 결정

### cert-manager는 하위 차트에 넣지 않고 먼저 설치

- cert-manager 문서는 다른 차트의 하위 차트로 넣지 말라고 적음. 클러스터 범위 리소스라 한 번만 설치해야 함
- Barman Cloud Plugin과 ClickHouse 운영자가 `Certificate`·`Issuer`를 만들기 때문에 `bot-platform`보다 먼저 있어야 함
- 버전과 이미지는 `versions.yaml`의 `prerequisites`와 `charts/cert-manager-values.yaml`로 고정
- 이미 cert-manager가 있는 클러스터에는 다시 설치하지 않음

### 첫 설치는 세 단계

- 서비스는 데이터 구성요소가 준비된 뒤 마지막에 켬. 마이그레이션 Job이 `pre-install,pre-upgrade` hook이라 같은 릴리스가 만드는 Postgres보다 먼저 돌기 때문(`dp-migrate.md`의 「배포 순서」)

- Helm 문서: CRD 선언은 그 CRD를 쓰는 리소스보다 먼저 등록돼야 함. 운영자 차트 셋은 CRD를 `crds/`가 아닌 `templates/`에 두므로(렌더링 확인) 운영자와 커스텀 리소스를 한 번에 설치할 수 없음
- 운영자 차트에는 `tags: [operators]`, 데이터 구성요소에는 `tags: [data]`. 직접 설치에서는 `data`만 첫 설치에서 끔. 태그를 나눠 끄는 곳은 Argo CD(`dp-argocd.md`)
- 값 파일의 태그 셋은 항상 `true`. `false`는 1단계 명령의 `--set`과 `argocd/`의 단계 분리에만 씀
- 업그레이드에서 `tags.data=false`를 주면 데이터 구성요소가 지워지므로 템플릿이 거부
- 뒤 작업은 이 차트가 설치하는 CRD(`postgresql.cnpg.io`, `barmancloud.cnpg.io`, `clickhouse.com`)의 리소스 템플릿을 `{{- if .Values.tags.data }}`로 감쌈
- Argo CD는 `helm template` 결과만 적용하므로 태그로 나눈 Application 셋을 sync wave로 순서 지음(`dp-argocd.md`)

### 이미지는 `태그@sha256:다이제스트` 한 형식

- 하위 차트 대부분이 `repository:tag`를 이어 붙이고 `digest` 키는 일부에만 있음. 모든 이미지의 `tag`에 `<태그>@sha256:<64자리>`를 넣으면 같은 규칙으로 검사할 수 있음(`postgres.image`를 뺀 16개를 렌더링으로 확인)
- 저장소 이름은 레지스트리 호스트까지 적음(`docker.io/temporalio/admin-tools`). `versions.yaml`과 문자열로 바로 비교
- OpenSearch 차트는 태그를 semver로 해석해 다이제스트가 붙으면 렌더링이 실패함. `majorVersion: "3"`을 주면 해석을 건너뜀
- OpenSearch 볼륨 권한 초기화 컨테이너의 기본값이 `busybox:latest`라 `persistence.image`와 `persistence.imageTag`를 반드시 지정

### 하위 차트 최상위 키를 스키마에 열거

- Helm은 하위 차트의 기본값까지 합친 값을 부모 스키마로 검사함(렌더링 확인). 우리가 쓰는 키만 적고 `additionalProperties: false`를 걸면 기본값이 거부됨
- 하위 차트마다 `helm show values`의 최상위 키 전부와 `global`을 `properties`에 적고 `additionalProperties: false`를 검
- 하위 차트 버전을 올려 최상위 키가 늘면 렌더링이 실패하고, 버전 PR에서 스키마를 함께 고침
- 하위 차트의 둘째 단계 아래 키 오타는 스키마가 잡지 못함. 이미지, Temporal DB, shard 수는 따로 엄격하게 정의

### Temporal 스키마 Job은 일반 Job

- 공식 차트 기본값은 `pre-install,pre-upgrade` hook. 1단계에는 데이터 구성요소가 없고 2단계 hook은 같은 릴리스가 만드는 `temporal-pg`보다 먼저 돌아 끝나지 않음
- `temporal.schema.useHelmHooks: false`로 고정. Job은 DB가 준비될 때까지 재시도하고 서버 파드는 스키마가 생길 때까지 재시작함

### Langfuse 저장소 구성

- `postgresql.deploy: false`로 두고 `langfuse-pg`(CNPG)를 씀
- ClickHouse는 운영자의 `ClickHouseCluster`·`KeeperCluster`, 객체 저장소와 Redis는 Langfuse 차트에 든 SeaweedFS와 Valkey
- `clickhouse.crdCheck: false`. `true`면 클러스터 없이 `helm template`이 실패함
- `docker.langfuse.com`은 이 작업 환경에서 접속 시간 초과. Docker Hub의 같은 버전 이미지를 씀(`langfuse/langfuse:4.98.0`은 GHCR과 다이제스트가 같음)

## 공개 인터페이스

### 하위 차트

| 이름 | alias | 버전 | 저장소 | tags | 압축 파일 sha256 |
|---|---|---|---|---|---|
| `cloudnative-pg` | 없음 | `0.30.0` | `oci://ghcr.io/cloudnative-pg/charts` | 없음 | `993da831f6ef8dd38b8d22da88a4c21fc4d5a520c02a1ceee4cde4f593e77c3c` |
| `plugin-barman-cloud` | 없음 | `0.9.0` | `oci://ghcr.io/cloudnative-pg/charts` | 없음 | `7fb78e89f25c18737e5649ae3c5e840065052f89757d541eaf310a1706ebd7dd` |
| `clickhouse-operator-helm` | `clickhouse-operator` | `0.0.9` | `oci://ghcr.io/clickhouse` | 없음 | `d8d3907fe4fd98d3682b558f4bad9182b391714cb5c9c7a42a8e596adc9e4ae0` |
| `temporal` | 없음 | `1.10.0` | `https://go.temporal.io/helm-charts` | `data` | `e384688040856592b76f52a7d35f1ea19de1ca3e1ceb7faba734e1054872b6b7` |
| `opentelemetry-collector` | `otel-collector` | `0.185.0` | `oci://ghcr.io/open-telemetry/opentelemetry-helm-charts` | `data` | `1e08fcd694075ee659d50ff4e48e5757d08481861e2c3bd3d7785b55b430dcd1` |
| `langfuse` | 없음 | `2.4.1` | `https://langfuse.github.io/langfuse-k8s` | `data` | `b199fb7bffdd3ad875cbd5b68c045213ecd37031c1697816fc9cf5020c0f3c67` |
| `opensearch` | 없음 | `3.11.0` | `https://opensearch-project.github.io/helm-charts` | `data` | `ea0330deb142151c9a6378edb2e63bfdbc351b01fc62ac6d0fd1bdb2ddb9fb5d` |

- `Chart.yaml`: `apiVersion: v2`, `name: bot-platform`, `type: application`, `version: 0.1.0`, `kubeVersion: ">=1.30.0-0"`(승격과 이미지 변경을 막는 `ValidatingAdmissionPolicy` v1의 요구. CNPG 차트는 1.29)
- 버전은 범위(`^`, `~`, `x`) 없이 정확히 적음
- `Chart.lock`을 커밋하고 `charts/bot-platform/charts/`는 `.gitignore`에 넣음
- `Chart.lock`은 버전 목록만 고정하고 압축 파일 내용은 고정하지 않음. 내용은 `versions.yaml`의 `sha256`으로 대조

### 이미지

| 값 경로 | 저장소 | 태그 | 다이제스트 |
|---|---|---|---|
| `cloudnative-pg.image` | `ghcr.io/cloudnative-pg/cloudnative-pg` | `1.31.0` | `sha256:6ed63fb1eabc68487e1abdc5ca70973ccb8caced885f887a8953f0260ca9293e` |
| `plugin-barman-cloud.image` | `ghcr.io/cloudnative-pg/plugin-barman-cloud` | `v0.16.0` | `sha256:6404a416718bd7aad943c67a25a7bb20d0558b43edfeab0bf167f013ca435882` |
| `plugin-barman-cloud.sidecarImage` | `ghcr.io/cloudnative-pg/plugin-barman-cloud-sidecar` | `v0.16.0` | `sha256:c669259e20ed1e11fad821f735c396c19d929985aa05b9544b13ecc8b5a386d0` |
| `clickhouse-operator.manager.image` | `ghcr.io/clickhouse/clickhouse-operator` | `v0.0.9` | `sha256:4328397866ca951e114fc12c2840024315158bf08df4c52f1edb2936bf2fae0b` |
| `postgres.image` | `ghcr.io/cloudnative-pg/postgresql` | `18.7-202612210809-standard-trixie` | `sha256:098d55e73d851849dc7eb0cc4d7f2c93c33c57696bcccccedbde746641e21b54` |
| `postgres.pooler.image` | `ghcr.io/cloudnative-pg/pgbouncer` | `1.26.2-202612211230-trixie` | `sha256:8de393efefa500815547af9008474a8af5ae7b1d50ef2197a027443c345d7b28` |
| `temporal.server.image` | `ghcr.io/bot-loop/temporal-server` | `1.33.0-53ceb09743fb` | `sha256:76a3542e7d076014ec1d314368199c8a7ecad52eab6df34f52b808e650d3df7b` |
| `temporal.admintools.image` | `docker.io/temporalio/admin-tools` | `1.33.0` | `sha256:6a92ffde3fd4d949204e3216b0c749bcc536b2902ec808ea665059762fcca27f` |
| `temporal.web.image` | `docker.io/temporalio/ui` | `2.61.0` | `sha256:182cf87609221e4629beb63e81642c04933b4527681f2ac0a669188e4cd2901a` |
| `otel-collector.image` | `docker.io/otel/opentelemetry-collector-contrib` | `0.167.0` | `sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0` |
| `langfuse.langfuse.web.image` | `docker.io/langfuse/langfuse` | `4.98.0` | `sha256:20a501766b7b0d06e4f6f00482a6481f27d292889749918f8e504ca0041842ed` |
| `langfuse.langfuse.worker.image` | `docker.io/langfuse/langfuse-worker` | `4.98.0` | `sha256:b1bfe08d18ca8e5347e21750228a0440e9178e5436ff25f0b0ac98ce548daf86` |
| `langfuse.redis.image` | `docker.io/valkey/valkey` | `8.0.14` | `sha256:26ee2f6b081262599637dc529105c70e068d35419dcb825de969874db6b153ac` |
| `langfuse.clickhouse.cluster.image` | `docker.io/clickhouse/clickhouse-server` | `26.8.36.3` | `sha256:d426d2f612e1e189c90f9a3f8dcd85a03c6851273833817a296bb327e63aa7a7` |
| `langfuse.clickhouse.keeper.image` | `docker.io/clickhouse/clickhouse-keeper` | `26.8.36.3` | `sha256:a847f2f30ac6950828d6f2413828adeeee4c9d261cb88f88eb6f1606a5f5a062` |
| `langfuse.s3.image` | `docker.io/chrislusf/seaweedfs` | `4.23` | `sha256:c6d6fb84b081f1f09bb089184ff4b45d2f163a1bfa8b354d04cf400c6e06f242` |
| `opensearch.image` | `docker.io/opensearchproject/opensearch` | `3.10.1` | `sha256:e4376b22e50c281676aba06a35eefcb28c6481d956ac751c71f2a4551eb4a108` |
| `opensearch.persistence.image`, `imageTag` | `docker.io/library/busybox` | `1.37.0` | `sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028` |

- 다이제스트는 2026-12-22에 `crane digest <저장소>:<태그>`로 조회한 멀티 아키텍처 인덱스 값. 구현 때 다시 조회하고, 다르면 태그가 옮겨진 것이므로 PR에 적음
- `registry` 키가 따로 있는 이미지(Barman 플러그인, Langfuse web·worker, Valkey)는 호스트를 `registry`에, 나머지를 `repository`에 나눠 적음. 렌더링 결과는 표와 같음

### 이미지 밖의 기본값(`charts/bot-platform/values.yaml`)

| 키 | 값 | 이유 |
|---|---|---|
| `tags.data` | `true` | 첫 설치 1단계에서만 `false` |
| `tags.operators`, `tags.services` | `true` | Argo CD의 단계별 Application, `services`는 첫 설치 1단계에서도 `false` |
| `temporal.server.config.persistence.numHistoryShards` | `512` | ADR-0005. 만든 뒤 바꿀 수 없음 |
| `temporal.server.config.persistence.datastores.default.sql` | `pluginName`·`driverName` `postgres12`, `databaseName` `temporal`, `connectAddr` `temporal-pg-rw:5432`, `connectProtocol` `tcp`, `user` `temporal`, `existingSecret` `temporal-pg-app`, `secretKey` `password`, `createDatabase` `false`, `manageSchema` `true` | CNPG 서비스 이름 `<클러스터>-rw`와 앱 Secret 이름 `<클러스터>-app` |
| `temporal.server.config.persistence.datastores.visibility.sql` | 위와 같고 `databaseName` `temporal_visibility` | DB 분리 |
| 두 datastore의 `sql.maxConns`·`maxIdleConns` | `default` 10, `visibility` 5 | 파드 수와 곱한 합이 `max_connections` 안에 있어야 함([DB 연결](../temporal.md#db-연결)) |
| `temporal.server.config.namespaces` | `bot-runtime`, `ontology`, 보관 30일 | [네임스페이스](../temporal.md#네임스페이스) |
| `temporal`의 다섯 구성요소의 `podDisruptionBudget`, `topologySpreadConstraints` | `maxUnavailable: 1`, 노드 기준 `maxSkew: 1` | [노드 하나를 비울 때](../temporal.md#노드-하나를-비울-때) |
| `temporal.schema.useHelmHooks` | `false` | 위 결정 |
| `temporal.schema.jobAnnotations` | `argocd.argoproj.io/hook: Sync`, `argocd.argoproj.io/hook-delete-policy: BeforeHookCreation` | 이미지만 바뀐 Job은 고칠 수 없음. 네임스페이스 Job에도 붙어 `PostSync` 대신 `Sync`에서 돎([Argo CD 계약](dp-argocd.md#temporal-스키마-job)) |
| `otel-collector.mode` | `statefulset` | 디스크 큐를 파드별 볼륨에 둠([관측 구성](../obs.md#디스크-큐)) |
| `langfuse.langfuse.features.telemetryEnabled` | `false` | 외부로 사용 통계를 보내지 않음 |
| 두 datastore의 `sql.tls` | `enabled`·`enableHostVerification` `true`, `caFile` `/etc/temporal/tls/postgres/ca.crt` | Postgres가 평문을 거부. 다른 값은 스키마가 거부 |
| `langfuse.postgresql` | `deploy` `false`, `host` `langfuse-pg-rw`, `auth.username`·`auth.database` `langfuse`, `auth.existingSecret` `langfuse-pg-app`, `auth.secretKeys.userPasswordKey` `password` | CNPG 사용 |
| `langfuse.clickhouse.crdCheck` | `false` | 클러스터 없는 렌더링 |
| `opensearch.majorVersion` | `"3"` | 다이제스트 태그 허용 |

- YAML 앵커와 병합 키를 쓰지 않고 두 datastore를 각각 적음

### Secret 이름

차트는 비밀값을 만들지 않고 아래 이름만 참조함. `dp.secrets`가 `secrets.schema.yaml`에 옮김.

| Secret | 키 | 참조하는 값 | 만드는 곳 |
|---|---|---|---|
| `temporal-pg-app` | `password` | 두 datastore의 `existingSecret` | CNPG 운영자 |
| `langfuse-pg-app` | `password` | `langfuse.postgresql.auth.existingSecret` | CNPG 운영자 |
| `langfuse-app` | `salt`, `encryption-key`, `nextauth-secret` | `langfuse.langfuse.salt`, `encryptionKey`, `nextauth.secret`의 `secretKeyRef` | `dp.secrets` |
| `langfuse-app` | `project-public-key`, `project-secret-key`, `alert-webhook-url` | `langfuse.langfuse.web.pod.additionalEnv`, `otel-collector.extraVolumes`, `templates/obs/daily.yaml` | `dp.secrets` |
| `langfuse-oidc` | `client-id`, `client-secret` | `langfuse.langfuse.web.pod.additionalEnv` | `dp.secrets` |
| `langfuse-redis-auth` | `default` | `langfuse.redis.auth.existingSecret`과 `usersExistingSecret`, `existingSecretPasswordKey: default` | `dp.secrets` |
| `langfuse-clickhouse` | `password` | `langfuse.clickhouse.auth.existingSecret`, `existingSecretKey: password` | `dp.secrets` |
| `langfuse-s3` | `accessKey`, `secretKey`, `seaweedfs_s3_config` | `langfuse.s3.auth.existingSecret`(`rootUserSecretKey: accessKey`, `rootPasswordSecretKey: secretKey`), `langfuse.s3.allInOne.s3.existingConfigSecret` | `dp.secrets` |
| `opensearch-admin` | `password` | `opensearch.extraEnvs`의 `OPENSEARCH_INITIAL_ADMIN_PASSWORD` | `dp.secrets` |

- 이름을 비워 두면 Langfuse 차트가 무작위 값을 만듦. 클러스터 조회가 없는 `helm template`과 Argo CD에서는 렌더링할 때마다 값이 바뀜
- 예외 하나: 내장 SeaweedFS 차트가 SFTP용 Secret `bot-platform-s3-sftp-secret`을 항상 만듦. SFTP를 켜지 않아 읽는 파드가 없고 끄는 값도 없음

### `values.schema.json`

- `$schema`는 draft-07. Helm의 정규식은 Go 문법이라 전방 탐색(`(?!...)`)을 쓰지 않음
- 루트: `additionalProperties: false`. 허용 키는 `global`, `tags`, `postgres`, `cloudnative-pg`, `plugin-barman-cloud`, `clickhouse-operator`, `temporal`, `otel-collector`, `langfuse`, `opensearch`. `global`을 뺀 전부가 `required`
- `definitions`

| 이름 | 규칙 |
|---|---|
| `pinnedTag` | 문자열, `pattern` `^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}@sha256:[0-9a-f]{64}$`, `not: {pattern: "^latest@"}` |
| `image` | `required` `repository`, `tag`. `additionalProperties: false`. 키는 `registry`, `repository`, `tag`(`pinnedTag`), `digest`(빈 문자열이나 null만), `pullPolicy`(`IfNotPresent`, `Always`, `Never`, null), `pullSecrets`(배열이나 null) |
| `temporalSql` | `additionalProperties: false`. `required` `pluginName`, `databaseName`, `connectAddr`, `user`, `existingSecret`, `secretKey`. 그 밖에 `createDatabase`, `manageSchema`(불리언), `driverName`, `connectProtocol`, `maxConnLifetime`(문자열), `maxConns`, `maxIdleConns`(1 이상 정수), `tls`(객체). `password` 키가 없어 평문 비밀번호를 거부 |

- 경로별 규칙
  - `tags`: 키 `operators`, `data`, `services`(불리언), 셋 다 `required`, `additionalProperties: false`
  - `postgres`: 키 `image` 하나, `required`, `additionalProperties: false`
  - 위 이미지 표의 값 경로는 전부 `image`를 참조하고 그 경로의 부모까지 `required`. `opensearch.persistence`는 `image`와 `imageTag`가 필수이고 `imageTag`는 `pinnedTag`
  - `numHistoryShards`: `const: 512`. 부하 테스트로 값을 바꾸면 `dp.tp-shards` 결과를 붙인 PR에서 스키마도 고침
  - `datastores`: `default.sql`, `visibility.sql`이 필수이고 둘 다 `temporalSql`. `default`와 `visibility`에는 `sql` 밖의 키 금지
  - `temporal.schema.useHelmHooks`: `const: false`, `langfuse.postgresql.deploy`: `const: false`
  - 하위 차트 일곱 개: `additionalProperties: false`, `properties`에 최상위 키 전부. 따로 규칙이 없는 키는 `true`
- 최상위 키 목록을 뽑는 명령: `helm show values charts/bot-platform/charts/<이름>-<버전>.tgz | yq 'keys'`
- 뒤 작업이 루트나 `postgres`에 키를 더할 때는 `values.yaml`과 `values.schema.json`을 같은 PR에서 고침

### 템플릿

`templates/_helpers.tpl`

```yaml
{{- define "bot-platform.image" -}}
{{- $tag := toString .tag -}}
{{- if or (not .repository) (hasPrefix "latest@" $tag) (not (regexMatch "^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}@sha256:[0-9a-f]{64}$" $tag)) -}}
{{- fail (printf "bot-platform: 이미지 %q 태그 %q: <태그>@sha256:<64자리 16진수> 형식이 아님" (toString .repository) $tag) -}}
{{- end -}}
{{- printf "%s:%s" .repository $tag -}}
{{- end -}}

{{- define "bot-platform.validate" -}}
{{- if and .Release.IsUpgrade (not .Values.tags.data) -}}
{{- fail "bot-platform: tags.data=false는 첫 설치에만 씀. 업그레이드에 쓰면 데이터 구성요소가 지워짐" -}}
{{- end -}}
{{- $_ := include "bot-platform.image" .Values.postgres.image -}}
{{- end -}}
```

- `bot-platform.image`: `repository`와 `tag`가 있는 객체를 받아 이미지 문자열을 돌려줌. 뒤 작업이 이 차트 템플릿에 이미지를 쓸 때는 항상 이 헬퍼를 거침
- `templates/validate.yaml`: `{{- include "bot-platform.validate" . -}}` 한 줄. 렌더링 결과에 리소스를 더하지 않음
- `--skip-schema-validation`으로 스키마를 건너뛰어도 이 검사는 남음

### `versions.yaml`

- 위치는 저장소 루트. Compose(`dp.compose`)와 `tools/images.sh`(`dp.images`)도 읽음

```yaml
schemaVersion: 1
platform:
  postgres: "18.7"
  temporal: "1.33.0"
charts:
  - name: temporal            # Chart.yaml dependencies의 name. 순서도 같음
    version: "1.10.0"
    repository: https://go.temporal.io/helm-charts
    sha256: e384688040856592b76f52a7d35f1ea19de1ca3e1ceb7faba734e1054872b6b7
prerequisites:
  - name: cert-manager
    version: "v1.22.0"
    repository: oci://quay.io/jetstack/charts
    sha256: 32282a777ad6a5719960dc9792877520bfa209dd5344e27f642860f28bd19301
    images:
      - name: cert-manager-controller
        repository: quay.io/jetstack/cert-manager-controller
        tag: "v1.22.0"
        digest: sha256:cf1702d844d598bb53e8a4dd4effe4f841b3794859283f82fb8f450dd0e46802
images:
  - name: server              # 저장소 경로의 마지막 마디. 직접 빌드하는 서버는 예외
    repository: ghcr.io/bot-loop/temporal-server
    tag: "1.33.0-53ceb09743fb" # 다이제스트를 뺀 태그
    digest: sha256:76a3542e7d076014ec1d314368199c8a7ecad52eab6df34f52b808e650d3df7b
```

- 예시는 항목 하나씩만 적음. 파일에는 하위 차트 7개, 이미지 17개, cert-manager 이미지 5개가 모두 들어감
- 받을 이미지 문자열은 `repository:tag@digest`. 앞에서부터 이어 붙이면 됨
- `platform.postgres`와 `platform.temporal`은 사람이 읽는 버전. 두 값은 각각 `server`와 `postgresql` 태그의 앞부분과 같음

### cert-manager 선행 설치

- `charts/cert-manager-values.yaml`: `crds.enabled: true`, `crds.keep: true`, 아래 이미지를 `image`, `webhook.image`, `cainjector.image`, `startupapicheck.image`, `acmesolver.image`에 `repository`·`tag`(`v1.22.0`)·`digest`로 나눠 적음(렌더링 확인)

| 저장소 | 다이제스트 |
|---|---|
| `quay.io/jetstack/cert-manager-controller` | `sha256:cf1702d844d598bb53e8a4dd4effe4f841b3794859283f82fb8f450dd0e46802` |
| `quay.io/jetstack/cert-manager-webhook` | `sha256:22153db422d5069ee492b77d62891e4b8b9ab9dd11f18eaee0ff24d4af89ee5b` |
| `quay.io/jetstack/cert-manager-cainjector` | `sha256:bdadc8b553f396f148ad62586b573f8faf47a1e4fc4891114374e1ac387aa7ca` |
| `quay.io/jetstack/cert-manager-startupapicheck` | `sha256:311055fc234654f6a1fa2d2ab3056e4e50c78bd5bad8874122da53ff19cb151b` |
| `quay.io/jetstack/cert-manager-acmesolver` | `sha256:e2ee200a9dbff9adc03965c64177513412deae42f7a5b838f75567b58c5b9cbb` |

### 설치 명령

```sh
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.22.0 \
  -n cert-manager --create-namespace -f charts/cert-manager-values.yaml --wait
helm install bot-platform charts/bot-platform -n bot-platform --create-namespace \
  -f values-local.yaml --set tags.data=false,tags.services=false --wait
kubectl -n bot-platform wait certificate --all --for=condition=Ready --timeout=3m
helm upgrade bot-platform charts/bot-platform -n bot-platform -f values-local.yaml \
  --set tags.services=false --wait --timeout 20m
helm upgrade bot-platform charts/bot-platform -n bot-platform -f values-local.yaml --wait --timeout 20m
```

- 릴리스 이름과 네임스페이스는 `bot-platform`으로 고정. Secret 이름 `bot-platform-s3-sftp-secret`이 릴리스 이름에서 나옴
- 1단계 뒤에 인증서 발급을 확인하고 2단계로 감. `Cluster`가 인증서보다 먼저 생기면 준비가 길게는 16분 늦음([발급 순서](../tls.md#발급-순서))
- 2단계 뒤에 `kubectl -n bot-platform wait databaserole --all --for=jsonpath='{.status.applied}'=true`로 서비스 역할을 확인하고 3단계로 감. `--wait`은 이 객체를 기다리지 않고, 역할이 없으면 마이그레이션 Job이 실패함
- 버전을 올릴 때는 마지막 명령만 실행. `tags.services=false`를 주면 도는 서비스가 지워짐
- 2단계는 `dp.cnpg-cluster`와 `dp.secrets`가 끝나기 전에는 준비 상태가 되지 않음. 그 전까지 이 차트의 확인 범위는 렌더링

### 의존성 받기

```sh
helm repo add temporal https://go.temporal.io/helm-charts
helm repo add langfuse https://langfuse.github.io/langfuse-k8s
helm repo add opensearch https://opensearch-project.github.io/helm-charts
helm dependency build charts/bot-platform
```

- `Chart.lock`이 있으면 `helm dependency build`는 HTTP 저장소가 미리 등록돼 있어야 하고, 없으면 `no repository definition for ...`로 실패(두 Helm 버전에서 확인). `Chart.lock`이 없을 때만 등록 없이 받아짐
- CNPG, ClickHouse 운영자, OTel Collector 차트는 OCI라 등록이 필요 없음. 나머지 셋은 GHCR·Docker Hub에서 OCI 차트를 찾지 못함
- 이 명령은 README의 「차트 검사」 절에도 적음. 기계마다 한 번 등록하면 됨

### 서비스 차트 추가

- 조건: 서비스 저장소가 이미지 다이제스트와 `oci://ghcr.io/bot-loop/charts/<서비스>` 차트를 냄
- 한 PR에서 함께 고침: `Chart.yaml`(`tags: [services]`, `condition: workloads.enabled`)과 `Chart.lock`, `values.yaml`, `values.schema.json`(루트 키와 하위 차트 최상위 키), `versions.yaml`(차트와 이미지), `tools/deploy-consistency/services.yaml`과 `config/<서비스>.schema.json`(Compose 서비스와의 짝, 환경 변수 키)
- DB를 쓰는 서비스는 `dp-migrate.md`의 「서비스를 처음 더하는 PR」 표도 같은 PR에서 고침
- `services` 태그: Argo CD가 서비스를 데이터 다음 단계로 동기화(`dp-argocd.md`). 직접 설치의 1단계와 2단계에서도 `--set tags.services=false`를 줌

## 오류 종류와 실패 때 동작

| 상황 | 막는 곳 | 메시지에 들어가는 말 | 동작 |
|---|---|---|---|
| 모르는 값 키 | 스키마 | `additional properties '<키>' not allowed` | `helm lint`·`template`·`install`이 0이 아닌 코드로 끝나고 클러스터는 그대로 |
| 다이제스트 없음, 길이나 대소문자 틀림 | 스키마 | `does not match pattern` | 같음 |
| `latest@sha256:...` | 스키마 | `'not' failed` | 같음 |
| 이미지 태그 누락 | 스키마 | `missing property 'tag'` | 같음 |
| shard 수 변경 | 스키마 | `value must be 512` | 같음 |
| 스키마를 건너뛴 잘못된 `postgres.image` | 템플릿 | `형식이 아님` | 같음 |
| 데이터센터 하나에서 `workloads.enabled=false` | 템플릿 | `workloads.enabled=false는 대기 데이터센터에만 씀` | 같음 |
| 업그레이드에서 `tags.data=false` | 템플릿 | `tags.data=false는 첫 설치에만 씀` | 같음. 기존 데이터 구성요소가 남음 |
| 스키마가 모르는 경로로 들어온 고정 안 된 이미지 | `tests/schema.sh` | 이미지 문자열 | CI 실패 |
| `versions.yaml`과 차트·이미지·압축 파일이 다름 | `tests/schema.sh` | `diff` 결과나 두 sha256 | CI 실패 |
| 의존성을 받지 않음 | `tests/schema.sh` | `helm dependency build charts/bot-platform 먼저 실행` | 종료 코드 2 |
| `helm`이나 `yq`가 없음 | `tests/schema.sh` | `<도구> 없음` | 종료 코드 2 |
| 1단계 설치 실패 | Helm | Helm 오류 | `helm uninstall` 뒤 1단계부터 다시. 데이터는 아직 없음. CRD는 `helm.sh/resource-policy: keep`으로 남음(14개 모두 렌더링 확인) |
| cert-manager 없이 1단계 실행 | API 서버 | `no matches for kind "Certificate"`(예상. 설치로 확인하지 못함) | 설치 실패. cert-manager부터 설치 |

- `helm lint`는 하위 차트를 받지 않아도 경고만 내고 0으로 끝남. `helm lint`만 통과한 것을 렌더링 통과로 적지 않음

## 테스트

`tests/schema.sh` 하나에 둠. 클러스터와 네트워크를 쓰지 않음.

### 안전장치마다 빼면 실패해야 하는 테스트

| 안전장치 | 빼는 방법 | 실패해야 하는 테스트 |
|---|---|---|
| `additionalProperties` 거부(루트) | 루트 `additionalProperties` 삭제 | `schema_rejects_unknown_root_key` |
| `additionalProperties` 거부(하위 차트) | 해당 하위 차트의 `additionalProperties` 삭제 | `schema_rejects_unknown_key_<하위 차트>`(7개) |
| `additionalProperties` 거부(`tags`) | `tags`의 `additionalProperties` 삭제 | `schema_rejects_unknown_tag_key` |
| 다이제스트 형식 | `pinnedTag.pattern` 삭제 | `schema_rejects_tag_without_digest`, `schema_rejects_short_digest`, `schema_rejects_uppercase_digest` |
| `latest` 금지 | `pinnedTag.not` 삭제 | `schema_rejects_latest_with_digest` |
| 다이제스트 형식(템플릿) | `bot-platform.image`의 `fail` 삭제 | `template_rejects_bad_digest_without_schema` |
| 다이제스트 형식(렌더링) | `opensearch.persistence.imageTag` 삭제와 스키마 `required` 해제, 또는 `temporal.server.frontend.image`에 다이제스트 없는 태그 추가 | `rendered_images_pinned_company`, `rendered_images_pinned_local` |

- 시제품에서 표의 안전장치를 하나씩 제거해(하위 차트는 7개 각각) 표의 테스트가 실패하는 것을 확인

### 나머지 테스트

| 이름 | 확인하는 것 |
|---|---|
| `render_company`, `render_local` | `tests/fixtures/umbrella/` 두 값으로 렌더링 성공 |
| `render_first_install` | `tags.data=false` 렌더링 성공 |
| `schema_rejects_missing_image_tag` | `postgres.image.tag=null` 거부 |
| `schema_rejects_other_shard_count` | shard 수 4 거부 |
| `template_rejects_data_off_on_upgrade` | `--is-upgrade --set tags.data=false` 거부 |
| `versions_match_rendered_images_company`, `versions_match_rendered_images_local` | 렌더링한 이미지 + `postgres.image` 집합이 `versions.yaml`의 `images`와 같음. 한쪽에만 있어도 실패 |
| `versions_match_chart_dependencies` | 이름·버전·저장소·순서가 `Chart.yaml`과 같음 |
| `versions_match_cert_manager_values` | `charts/cert-manager-values.yaml`의 이미지와 같음 |
| `chart_archives_match_sha256` | 받은 압축 파일의 sha256 |
| `renders_no_secret_values` | 값이 든 Secret이 `bot-platform-s3-sftp-secret` 하나뿐 |

### 작성 규칙

- 거부 테스트는 명령이 실패하고 stderr에 위 메시지와 값 경로가 함께 있을 때만 통과. 다른 이유로 실패한 것을 통과로 치지 않음
- 이미지 추출은 CRD를 뺀 모든 리소스에서 네 가지를 모음: 문자열 `image`, 문자열 `imageName`(CNPG `Cluster`), 객체 `image`의 `repository`·`tag`(ClickHouse CR), ConfigMap의 `SIDECAR_IMAGE`. 추출 결과가 비면 실패
- 이미지 허용 형식: `^[a-z0-9.-]+\.[a-z]+/[^@ ]+:[A-Za-z0-9_.-]+@sha256:[0-9a-f]{64}$`
- 테스트마다 `ok <이름>`이나 `FAIL <이름>`을 출력하고 끝까지 돈 뒤 실패가 하나라도 있으면 1로 끝남. 건너뛰기 분기를 두지 않음
- `yq`는 mikefarah v4. macOS 기본 bash 3.2에서도 돌아야 함
- 변수 바로 뒤에 한글이 오면 `${ran}개`처럼 중괄호를 씀. bash 3.2는 `$ran개`를 한 변수 이름으로 읽어 오류를 내는데, `trap ... EXIT`가 있으면 종료 코드가 0으로 나오는 것을 시제품에서 확인
- `tests/fixtures/umbrella/company.yaml`은 `temporal.server.replicaCount: 3`, `opensearch.replicas: 3`. `local.yaml`은 각각 `1`과 `opensearch.singleNode: true`. `dp.values`의 실제 파일 두 개는 그 작업의 `tests/render-same.sh`가 검사

## 파일별 변경

| 파일 | 내용 | `dp.umbrella.impl`의 touches |
|---|---|---|
| `charts/bot-platform/Chart.yaml` | 하위 차트 7개 | 있음 |
| `charts/bot-platform/values.schema.json` | 위 스키마 | 있음 |
| `charts/bot-platform/templates/_helpers.tpl` | 헬퍼 둘 | 있음 |
| `versions.yaml` | 버전 고정 표 | 있음 |
| `.github/workflows/chart.yml` | 아래 CI | 있음 |
| `charts/bot-platform/Chart.lock` | `helm dependency update` 결과 | 없음 |
| `charts/bot-platform/values.yaml` | 기본값. 비밀값과 사내 주소 없음 | 없음 |
| `charts/bot-platform/templates/validate.yaml` | 검사 호출 한 줄 | 없음 |
| `charts/cert-manager-values.yaml` | cert-manager 고정값 | 없음 |
| `tests/schema.sh` | 위 테스트. 실행 권한 | 없음 |
| `tests/fixtures/umbrella/company.yaml`, `local.yaml` | 렌더링 테스트 값 | 없음 |
| `.gitignore` | `charts/bot-platform/charts/` 한 줄 추가 | 없음 |
| `README.md` | 폴더 표의 상태와 `versions.yaml` 위치(루트), 「차트 검사」 절 | 공통 예외 |

- 「없음」 항목이 없으면 승인 명령 `tests/schema.sh`를 돌릴 수 없음. 구현을 시작하기 전에 작업 정의의 touches에 더해야 함
- `dp.values`가 루트나 `postgres`에 키를 더하려면 그 작업의 touches에도 `values.yaml`과 `values.schema.json`이 있어야 함

### CI(`.github/workflows/chart.yml`)

- 트리거: `pull_request`, `main` push. `permissions: contents: read`, `timeout-minutes: 15`, `ubuntu-24.04`
- 액션은 커밋 SHA로 고정: `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1`(v7.0.1), `azure/setup-helm@2f5e7bc67f1f9972ab16657bb795f36d8f04de0e`(v5.1.0, `version: v4.3.1`)
- 단계: 위 「의존성 받기」 명령 → `helm lint charts/bot-platform` → `tests/schema.sh`
- `yq`는 러너 이미지에 든 v4를 씀

## 검증 명령

```sh
helm dependency build charts/bot-platform
helm lint charts/bot-platform
tests/schema.sh
```

- 기대: 종료 코드 0, 마지막 줄 `28개 실행, 0개 실패`
- 그 뒤 버린 작업 사본에서 위 안전장치 표를 한 줄씩 적용해 실패를 확인

## 확인 못 한 것

- 클러스터 설치: `ci/kind/smoke.sh`가 CI의 kind에서 cert-manager, 1단계, 2단계를 위 명령 그대로 확인. 3단계와 재실행은 `local/kind-up.sh`가 CI에서 돌림. 다만 켤 서비스가 아직 없음. 1단계 실패 뒤 재설치는 돌려 보지 못함
- 사내 클러스터에 cert-manager나 CNPG 운영자가 이미 있는지: #1에서 확인. 운영자가 이미 있으면 CRD 소유권 충돌로 1단계가 실패하므로 설치를 멈추고 이 계약을 고침
- [미확인] Temporal 1.33.0의 `postgres12` 플러그인과 Postgres 18 조합. `dp.tp-persist`에서 스키마 생성과 함께 확인
- [미확인] ClickHouse 운영자는 Langfuse 차트 주석이 alpha 품질이라고 적음. 운영 중 업그레이드와 장애 복구는 `dp.obs`에서 확인
- OpenSearch 기본 데모 인증서 교체, Valkey와 SeaweedFS의 이중화는 이 차트가 정하지 않음. 앞은 `dp.tls`, 뒤는 `dp.values`와 `dp.obs`에서 정함
- 차트 저장소가 내려가면 의존성을 받지 못함. 압축 파일을 저장소에 넣지 않으므로 CI가 실패함

## 출처

- Helm 하위 차트 태그, 스키마 파일, CRD 제약: https://helm.sh/docs/topics/charts/
- Helm CRD 순서: https://helm.sh/docs/chart_best_practices/custom_resource_definitions/
- cert-manager 하위 차트 금지: https://cert-manager.io/docs/installation/helm/
- Langfuse 차트의 선행 설치물과 `crdCheck`: https://github.com/langfuse/langfuse-k8s
- ClickHouse 운영자의 이미지 문자열 조합: https://github.com/ClickHouse/clickhouse-operator/blob/v0.0.9/api/v1alpha1/common.go
- CNPG 앱 Secret과 서비스 이름: https://github.com/cloudnative-pg/cloudnative-pg/blob/release-1.31/docs/src/applications.md
- Temporal 차트: https://github.com/temporalio/helm-charts
- OpenSearch 차트: https://github.com/opensearch-project/helm-charts
- Argo CD의 Helm 처리: https://argo-cd.readthedocs.io/en/stable/user-guide/helm/
