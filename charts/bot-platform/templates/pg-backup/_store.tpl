{{- /* ObjectStore의 저장소 설정. 자기 저장소(backup.yaml)와 상대 데이터센터의 저장소(pg-replica/store.yaml)가 함께 씀 */ -}}
{{- define "bot-platform.pg-backup.store" -}}
configuration:
  destinationPath: s3://{{ .store.bucket }}/barman
  endpointURL: {{ .store.endpointURL }}
  {{- with .store.endpointCASecret }}
  endpointCA: {name: {{ . }}, key: ca.crt}
  {{- end }}
  s3Credentials:
    accessKeyId: {name: {{ .credentials }}, key: access-key}
    secretAccessKey: {name: {{ .credentials }}, key: secret-key}
  wal: {compression: zstd, maxParallel: 4}
  data: {compression: zstd}
instanceSidecarConfiguration:
  resources: {{- toYaml .resources | nindent 4 }}
  # AWS가 아닌 S3 호환 저장소는 boto3가 기본으로 붙이는 체크섬을 거부할 수 있음
  env:
    - {name: AWS_REQUEST_CHECKSUM_CALCULATION, value: when_required}
    - {name: AWS_RESPONSE_CHECKSUM_VALIDATION, value: when_required}
{{- end -}}

{{- /* 저장소 안의 폴더. 메이저마다 나눔. pg_upgrade는 타임라인을 1로 되돌려 같은 폴더에 쓰면 옛 WAL을 덮을 수 있음. 인자: root, key */ -}}
{{- define "bot-platform.pg-backup.folder" -}}
{{ .key }}-pg-{{ regexFind "^[0-9]+" (toString .root.Values.postgres.image.tag) }}
{{- end -}}
