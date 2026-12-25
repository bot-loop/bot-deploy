{{- /* 결정과 이유: docs/design/postgres.md 「복구 리허설」 */ -}}

{{- /* 도구 이미지를 정했으면 true, 아니면 빈 문자열 */ -}}
{{- define "bot-platform.restore-check.enabled" -}}
{{- if .Values.postgres.restoreCheck.image.tag -}}true{{- end -}}
{{- end -}}

{{- define "bot-platform.restore-check.namespace" -}}
{{ .Release.Namespace }}-restore-check
{{- end -}}

{{- /* 클러스터마다 접속해 볼 DB. temporal-pg에는 Database 리소스로 만든 DB가 하나 더 있음 */ -}}
{{- define "bot-platform.restore-check.config" -}}
{{- $clusters := list -}}
{{- range list "runtime" "ontology" "temporal" "langfuse" -}}
{{- $databases := eq . "temporal" | ternary (list . (printf "%s_visibility" .)) (list .) -}}
{{- $clusters = append $clusters (dict "name" . "host" (printf "%s-pg-rw" .) "databases" $databases "secrets" (printf "/run/secrets/postgres/%s" .)) -}}
{{- end -}}
{{- $r := .Values.postgres.restoreCheck -}}
{{- dict "weekday" (int $r.weekday) "hour" (int $r.hour) "timeout" $r.timeout "clusters" $clusters "kube" (dict
      "namespace" (include "bot-platform.restore-check.namespace" .)
      "manifests" "/etc/restore-check/manifests"
      "stores" "/run/secrets/stores"
      "listen" ":8080"
      "api" "https://kubernetes.default.svc"
      "account" "/var/run/secrets/kubernetes.io/serviceaccount") | toPrettyJson -}}
{{- end -}}

{{- /* 백업에서 복구하는 Cluster 하나. 이름과 네임스페이스는 도구가 붙임. plugins와 backup이 없어 운영의 저장소에 쓰지 않음
       인자: root, key */ -}}
{{- define "bot-platform.restore-check.cluster" -}}
{{- $pg := .root.Values.postgres -}}
{{- $c := get $pg.clusters .key -}}
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
spec:
  instances: 1
  imageName: {{ include "bot-platform.image" $pg.image }}
  enablePDB: false
  storage: {storageClass: {{ $pg.storageClass }}, size: {{ $c.storageSize }}}
  walStorage: {storageClass: {{ $pg.storageClass }}, size: {{ $c.walStorageSize }}}
  resources: {{- toYaml $c.resources | nindent 4 }}
  postgresql:
    pg_hba:
      {{- include "bot-platform.pg-security.hba" .key | nindent 6 }}
    parameters:
      {{- include "bot-platform.pg-security.parameters" .key | nindent 6 }}
  bootstrap:
    recovery:
      source: origin
      database: {{ .key }}
      owner: {{ .key }}
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: restore-check
          serverName: {{ include "bot-platform.pg-backup.folder" . }}
{{- end -}}
