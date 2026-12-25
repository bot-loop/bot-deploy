{{- /* 구성요소의 파드 라벨과 허용 경로. 한 줄이 받는 쪽 ingress와 보내는 쪽 egress를 함께 만듦 */ -}}
{{- define "bot-platform.network" -}}
{{- $instance := .Release.Name -}}
components:
  cnpg-operator: {app.kubernetes.io/name: cloudnative-pg, app.kubernetes.io/instance: {{ $instance }}}
  barman-plugin: {app.kubernetes.io/name: plugin-barman-cloud, app.kubernetes.io/instance: {{ $instance }}}
  clickhouse-operator: {app.kubernetes.io/name: clickhouse-operator, app.kubernetes.io/instance: {{ $instance }}}
  {{- range $cluster, $_ := .Values.postgres.clusters }}
  {{ $cluster }}-pg: {cnpg.io/cluster: {{ $cluster }}-pg}
  # 시점 복구로 잠시 띄우는 클러스터(docs/runbooks/postgres-cnpg-restore.md)
  {{ $cluster }}-pg-restore: {cnpg.io/cluster: {{ $cluster }}-pg-restore}
  # 논리 복제로 메이저를 올릴 때의 새 클러스터(docs/runbooks/postgres-upgrade.md)
  {{ $cluster }}-pg-next: {cnpg.io/cluster: {{ $cluster }}-pg-next}
  {{ $cluster }}-pg-heartbeat: {app.kubernetes.io/name: {{ $cluster }}-pg-heartbeat, app.kubernetes.io/instance: {{ $instance }}}
  {{- end }}
  # 풀의 파드에는 cnpg.io/cluster 라벨도 있어 Postgres와 API 서버로 가는 길은 <클러스터>-pg의 것을 씀
  {{- range $cluster, $pools := .Values.postgres.pooler.serverConnections }}
  {{- range $type, $_ := $pools }}
  {{ $cluster }}-pooler-{{ $type }}: {cnpg.io/poolerName: {{ $cluster }}-pooler-{{ $type }}}
  {{- end }}
  {{- end }}
  postgres-snapshot-cleanup: {app.kubernetes.io/name: postgres-snapshot-cleanup, app.kubernetes.io/instance: {{ $instance }}}
  temporal: {app.kubernetes.io/name: temporal, app.kubernetes.io/instance: {{ $instance }}}
  temporal-frontend: {app.kubernetes.io/name: temporal, app.kubernetes.io/instance: {{ $instance }}, app.kubernetes.io/component: frontend}
  # SDK 지표를 내는 워커. 라벨은 서비스 차트가 붙임(docs/design/temporal.md 「워커가 맞출 것」)
  temporal-sdk: {bot-platform/metrics: temporal-sdk}
  langfuse: {app.kubernetes.io/name: langfuse, app.kubernetes.io/instance: {{ $instance }}}
  otel-collector: {app.kubernetes.io/name: otel-collector, app.kubernetes.io/instance: {{ $instance }}}
  obs-daily: {app.kubernetes.io/name: obs-daily, app.kubernetes.io/instance: {{ $instance }}}
  prometheus: {app.kubernetes.io/name: prometheus, app.kubernetes.io/instance: {{ $instance }}}
  alertmanager: {app.kubernetes.io/name: alertmanager, app.kubernetes.io/instance: {{ $instance }}}
  redis: {app.kubernetes.io/name: redis, app.kubernetes.io/instance: {{ $instance }}}
  s3: {app.kubernetes.io/name: s3, app.kubernetes.io/instance: {{ $instance }}}
  s3-bucket-job: {batch.kubernetes.io/job-name: {{ $instance }}-bucket-hook}
  clickhouse: {app: {{ $instance }}-langfuse-clickhouse, clickhouse.com/role: clickhouse-server}
  clickhouse-keeper: {app: {{ $instance }}-langfuse-keeper, clickhouse.com/role: clickhouse-keeper}
  pg-audit: {app.kubernetes.io/name: pg-audit, app.kubernetes.io/instance: {{ $instance }}}
  opensearch: {app.kubernetes.io/name: opensearch, app.kubernetes.io/instance: {{ $instance }}}
  migrate: {app.kubernetes.io/name: migrate, app.kubernetes.io/instance: {{ $instance }}}
  {{- range $group, $_ := .Values.egress.allow }}
  {{ $group }}: {bot-platform/egress: {{ $group }}}
  egress-{{ $group }}: {app.kubernetes.io/name: egress-{{ $group }}, app.kubernetes.io/instance: {{ $instance }}}
  {{- end }}
paths:
  {{- range $cluster, $_ := .Values.postgres.clusters }}
  - {from: cnpg-operator, to: {{ $cluster }}-pg, ports: [5432, 8000]}
  - {from: {{ $cluster }}-pg, to: {{ $cluster }}-pg, ports: [5432, 8000]}
  - {from: {{ $cluster }}-pg, to: s3, ports: [8333]}
  - {from: cnpg-operator, to: {{ $cluster }}-pg-restore, ports: [5432, 8000]}
  - {from: {{ $cluster }}-pg-restore, to: {{ $cluster }}-pg-restore, ports: [5432, 8000]}
  - {from: {{ $cluster }}-pg-restore, to: s3, ports: [8333]}
  - {from: cnpg-operator, to: {{ $cluster }}-pg-next, ports: [5432, 8000]}
  - {from: {{ $cluster }}-pg-next, to: {{ $cluster }}-pg-next, ports: [5432, 8000]}
  - {from: {{ $cluster }}-pg-next, to: {{ $cluster }}-pg, ports: [5432]}
  - {from: {{ $cluster }}-pg-heartbeat, to: {{ $cluster }}-pg, ports: [5432]}
  - {from: prometheus, to: {{ $cluster }}-pg, ports: [9187]}
  {{- end }}
  - {from: cnpg-operator, to: barman-plugin, ports: [9090]}
  - {from: prometheus, to: alertmanager, ports: [9093]}
  - {from: prometheus, to: temporal, ports: [9090]}
  - {from: prometheus, to: temporal-sdk, ports: [9090]}
  - {from: temporal, to: temporal-pg, ports: [5432]}
  - {from: temporal, to: temporal-frontend, ports: [7233, 7243]}
  - {from: temporal, to: temporal, ports: [6933, 6934, 6935, 6939, 7234, 7235, 7239]}
  - {from: langfuse, to: langfuse-pg, ports: [5432]}
  - {from: langfuse, to: redis, ports: [6379]}
  - {from: langfuse, to: s3, ports: [8333]}
  - {from: langfuse, to: clickhouse, ports: [8123, 9000]}
  - {from: otel-collector, to: langfuse, ports: [3000]}
  - {from: obs-daily, to: otel-collector, ports: [4318]}
  - {from: obs-daily, to: langfuse, ports: [3000]}
  - {from: obs-daily, to: clickhouse, ports: [8123]}
  - {from: obs-daily, to: s3, ports: [8333]}
  - {from: s3-bucket-job, to: s3, ports: [8080, 8333, 8888, 9333, 18080, 18888, 19333]}
  - {from: clickhouse, to: clickhouse-keeper, ports: [2181]}
  - {from: clickhouse, to: clickhouse, ports: [9000, 9001, 9009]}
  - {from: clickhouse-keeper, to: clickhouse-keeper, ports: [9234]}
  - {from: clickhouse-operator, to: clickhouse, ports: [9001, 9002]}
  - {from: clickhouse-operator, to: clickhouse-keeper, ports: [2181, 9123]}
  - {from: opensearch, to: opensearch, ports: [9200, 9300]}
  - {from: pg-audit, to: opensearch, ports: [9200]}
  - {from: migrate, to: runtime-pg, ports: [5432]}
  - {from: migrate, to: ontology-pg, ports: [5432]}
  {{- range $group, $_ := .Values.egress.allow }}
  - {from: {{ $group }}, to: egress-{{ $group }}, ports: [3128]}
  {{- end }}
# API 서버는 노드 주소로 보여 파드 라벨로 고를 수 없음
kubeAPI: [cnpg-operator, barman-plugin, clickhouse-operator, postgres-snapshot-cleanup, prometheus{{ range $cluster, $_ := .Values.postgres.clusters }}, {{ $cluster }}-pg, {{ $cluster }}-pg-restore, {{ $cluster }}-pg-next{{ end }}]
webhooks: [cnpg-operator, clickhouse-operator]
{{- end -}}
