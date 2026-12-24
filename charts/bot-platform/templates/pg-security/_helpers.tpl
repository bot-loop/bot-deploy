{{- /* templates/postgres/cluster.yaml이 부르는 조각. 인자는 클러스터 키(runtime 등). 결정과 이유: docs/design/postgres.md 「보안」 */ -}}

{{- define "bot-platform.pg-security.certificates" -}}
serverTLSSecret: {{ . }}-pg-server-tls
serverCASecret: {{ . }}-pg-server-tls
replicationTLSSecret: {{ . }}-pg-replication-tls
# 이 Secret의 ca.crt만 읽음. CA 키는 인스턴스에 주지 않음
clientCASecret: {{ . }}-pg-replication-tls
{{- end -}}

{{- /* CNPG가 마지막에 붙이는 규칙이 host all all all scram-sha-256이라 reject가 없으면 평문이 통과함 */ -}}
{{- define "bot-platform.pg-security.hba" -}}
- hostssl all all all scram-sha-256
- host all all all reject
{{- end -}}

{{- /* pgaudit.*와 pg_stat_statements.* 값이 있으면 CNPG가 라이브러리를 불러오고 모든 DB에 확장을 만듦 */ -}}
{{- define "bot-platform.pg-security.parameters" -}}
pgaudit.log: ddl, role
{{- if eq . "ontology" }}
pgaudit.role: action_audit
{{- end }}
pg_stat_statements.track: top
{{- end -}}
