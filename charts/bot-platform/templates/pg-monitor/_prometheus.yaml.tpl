{{- $clusters := printf "(%s)-pg" (keys .Values.postgres.clusters | sortAlpha | join "|") -}}
global: {scrape_interval: 15s, evaluation_interval: 15s}
storage: {tsdb: {retention: {time: 30d, size: 8GB}}}
rule_files: [/etc/prometheus/rules/*.yaml]
alerting:
  alertmanagers:
    - static_configs: [{targets: ["alertmanager:9093"]}]
scrape_configs:
  # CNPG 인스턴스에 든 exporter. 시점 복구와 업그레이드로 잠시 띄우는 클러스터는 뺌
  - job_name: postgres
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: cnpg.io/podRole=instance}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_label_cnpg_io_cluster], regex: {{ $clusters | quote }}}
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "9187"}
      - {source_labels: [__meta_kubernetes_pod_label_cnpg_io_cluster], target_label: cluster}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: pod}
      - {source_labels: [__meta_kubernetes_namespace], target_label: namespace}
  {{- if include "bot-platform.restore-check.enabled" . }}
  # 복구 리허설의 결과. 지표에 적힌 cluster를 그대로 씀
  - job_name: restore-check
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: app.kubernetes.io/name=restore-check}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "8080"}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
  {{- end }}
  {{- if ne (toString .Values.workloads.enabled) "false" }}
  # Temporal 서비스 넷. web과 작업 파드는 이 포트를 열지 않음
  - job_name: temporal
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: app.kubernetes.io/name=temporal}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "9090"}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
    metric_relabel_configs:
      # 규칙이 읽는 지표만 남김. 서버 하나가 큐마다 수백 개씩 냄
      - action: keep
        source_labels: [__name__]
        regex: "persistence_requests|persistence_latency_bucket|visibility_persistence_latency_bucket\
          |service_requests|service_errors|lock_latency_bucket|semaphore_latency_bucket\
          |approximate_backlog_count|approximate_backlog_age_seconds|poll_success|poll_timeouts\
          |task_schedule_to_start_latency_bucket|workflow_success|workflow_failed|workflow_timeout\
          |certificates_expiring|certificates_expired|authz_denied_requests"
  # 워커의 SDK 지표. 워커 파드가 이 라벨을 붙이고 9090을 엶(docs/design/temporal.md 「워커가 맞출 것」)
  - job_name: temporal-sdk
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: bot-platform/metrics=temporal-sdk}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "9090"}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
    metric_relabel_configs:
      - action: keep
        source_labels: [__name__]
        regex: "temporal_(activity|workflow_task)_schedule_to_start_latency_seconds_bucket|temporal_activity_execution_failed_total"
  {{- end }}
  # 인증서의 만료 시각. templates/tls/alerts.yaml의 규칙이 읽음
  - job_name: cert-manager
    static_configs: [{targets: ["cert-manager.cert-manager.svc:9402"]}]
    metric_relabel_configs:
      - action: keep
        source_labels: [__name__, namespace]
        regex: "certmanager_certificate_expiration_timestamp_seconds;{{ .Release.Namespace }}"
  # 볼륨 사용률은 Postgres가 내지 않아 kubelet에서 받음. kubelet 인증서를 클러스터 CA로 검증함
  - job_name: kubelet
    scrape_interval: 60s
    scheme: https
    authorization: {credentials_file: /var/run/secrets/kubernetes.io/serviceaccount/token}
    tls_config: {ca_file: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt}
    kubernetes_sd_configs: [{role: node}]
    metric_relabel_configs:
      - action: keep
        source_labels: [__name__, namespace, persistentvolumeclaim]
        regex: "kubelet_volume_stats_(used|available|capacity)_bytes;{{ .Release.Namespace }};{{ $clusters }}-[0-9]+(-wal)?"
