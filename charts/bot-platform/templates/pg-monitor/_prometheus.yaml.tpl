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
  # Temporal 서버의 네 서비스. web과 admin-tools에는 9090이 없음
  - job_name: temporal
    kubernetes_sd_configs:
      - role: pod
        namespaces: {names: [{{ .Release.Namespace }}]}
        selectors: [{role: pod, label: "app.kubernetes.io/name=temporal,app.kubernetes.io/instance={{ .Release.Name }}"}]
    relabel_configs:
      - {action: keep, source_labels: [__meta_kubernetes_pod_container_port_number], regex: "9090"}
      - {source_labels: [__meta_kubernetes_pod_name], target_label: instance}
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
