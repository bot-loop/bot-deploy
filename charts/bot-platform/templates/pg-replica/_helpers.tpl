{{- /* 결정과 이유: docs/design/postgres.md 「원격지 replica cluster」 */ -}}

{{- /* Cluster의 spec에 더하는 값. 인자: root, key */ -}}
{{- define "bot-platform.pg-replica.cluster" -}}
{{- $r := .root.Values.postgres.replica -}}
monitoring:
  customQueriesConfigMap:
    - {name: postgres-heartbeat-metrics, key: queries}
replica:
  self: {{ $r.self }}
  primary: {{ $r.primary }}
  source: {{ $r.peer }}
  {{- with get $r.promotionTokens .key }}
  promotionToken: {{ . | quote }}
  {{- end }}
externalClusters:
  {{- range $site, $store := dict $r.self "postgres-backup" $r.peer "postgres-peer-backup" }}
  - name: {{ $site }}
    plugin:
      name: barman-cloud.cloudnative-pg.io
      parameters: {barmanObjectName: {{ $store }}, serverName: {{ include "bot-platform.pg-backup.folder" $ }}}
  {{- end }}
{{- end -}}
