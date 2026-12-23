{{- /* pgAudit 기록을 노드의 컨테이너 로그에서 OpenSearch로 옮기는 설정. 이유: docs/design/postgres.md 「감사 로그」 */ -}}

{{- define "bot-platform.pg-security.collector" -}}
extensions:
  health_check:
    endpoint: 0.0.0.0:13133
  file_storage:
    directory: /var/lib/otelcol
    fsync: true
  basic_auth:
    client_auth:
      username: admin
      password_file: /run/secrets/opensearch/password
receivers:
  file_log:
    include:
      - /var/log/pods/{{ .Release.Namespace }}_*-pg-*_*/postgres/*.log
      # kubelet이 돌린 파일. 압축된 것은 그 전에 읽은 파일
      - /var/log/pods/{{ .Release.Namespace }}_*-pg-*_*/postgres/*.log.*
    exclude: ["/var/log/pods/**/*.gz", "/var/log/pods/**/*.tmp"]
    start_at: beginning
    include_file_name: false
    # 두 줄로 나뉜 기록을 파일별로 이어 붙이는 데 필요
    include_file_path: true
    storage: file_storage
    # OpenSearch가 멈추면 읽기를 멈추고 끝없이 다시 보냄
    retry_on_failure: {enabled: true, max_elapsed_time: 0s}
    operators:
      - type: container
        add_metadata_from_filepath: false
      - type: filter
        expr: 'not (body contains "\"logger\":\"pgaudit\"")'
      - type: json_parser
        parse_to: body
      # 1MiB를 넘어 잘린 기록. 문서로 만들 수 있게 원문을 필드에 담음
      - type: move
        if: type(body) == "string"
        from: body
        to: body.unparsed
connectors:
  # exporter는 연결 실패도 재시도할 수 없는 오류로 돌려주고 receiver는 그런 기록을 버림.
  # 이 커넥터가 재시도할 수 있는 오류로 바꿈
  failover:
    priority_levels: [[logs/opensearch]]
    retry_interval: 5s
    sending_queue: {enabled: false}
exporters:
  opensearch:
    http:
      endpoint: https://opensearch-cluster-master:9200
      auth: {authenticator: basic_auth}
      # OpenSearch가 데모 인증서를 씀(docs/design/tls.md 「남은 것」)
      tls: {insecure_skip_verify: true}
    logs_index: pg-audit
    logs_index_time_format: yyyy.MM
    mapping: {mode: bodymap}
    # 큐가 있으면 보내기 전에 읽은 위치가 저장됨
    sending_queue: {enabled: false}
    retry_on_failure: {enabled: false}
service:
  extensions: [health_check, file_storage, basic_auth]
  pipelines:
    logs/pods:
      receivers: [file_log]
      exporters: [failover]
    logs/opensearch:
      receivers: [failover]
      exporters: [opensearch]
{{- end -}}

{{- /* 색인은 달마다 하나. 월말 기록도 13개월(최대 397일)을 채우도록 색인을 만든 날부터 31일을 더 둠 */ -}}
{{- define "bot-platform.pg-security.retention" -}}
policy:
  description: pgAudit 기록 13개월 보관
  default_state: keep
  states:
    - name: keep
      actions: []
      transitions:
        - {state_name: delete, conditions: {min_index_age: 428d}}
    - name: delete
      actions: [{delete: {}}]
      transitions: []
  ism_template:
    - {index_patterns: [pg-audit-*], priority: 100}
{{- end -}}

{{- /* 감사 구문이 날짜처럼 생겨도 문자열로 저장. 형이 어긋난 문서는 색인이 거부하고 뒤 기록까지 막힘 */ -}}
{{- define "bot-platform.pg-security.index" -}}
index_patterns: [pg-audit-*]
template:
  settings: {number_of_shards: 1, auto_expand_replicas: 0-1}
  mappings:
    date_detection: false
    properties:
      ts: {type: date}
{{- end -}}
