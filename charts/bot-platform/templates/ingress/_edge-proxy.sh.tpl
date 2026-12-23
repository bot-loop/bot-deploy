#!/bin/sh
# 웹훅 두 경로만 관문으로 넘기는 Envoy. 경로마다 발신 IP, 요청 속도, 본문 크기를 검사하고 나머지 요청은 403
# Helm은 템플릿으로 읽어 ConfigMap에 넣고 Compose는 이 파일을 그대로 붙임. 여는 중괄호를 이어 쓰면 Helm이 해석함
#   WEBHOOK_HOST             웹훅을 받는 도메인
#   WEBHOOK_GITHUB_ALLOW     /webhooks/github에 보낼 수 있는 CIDR. 쉼표로 구분
#   WEBHOOK_JIRA_ALLOW       /webhooks/jira에 보낼 수 있는 CIDR
#   WEBHOOK_TRUSTED_PROXIES  X-Forwarded-For를 믿을 앞단의 CIDR. 다른 곳에서 온 연결은 헤더를 무시하고 연결 주소를 봄
#   PROXY_TLS                on이면 8443에서 TLS를 종료(/run/secrets의 인증서). off면 8080에서 평문을 받음
set -euf

max_body_bytes=2097152
rate_burst=200
rate_per_second=50

die() {
  echo "edge-proxy: $*" >&2
  exit 1
}

# cidrs <변수 이름> <목록> <항목 앞에 붙일 키>: Envoy CidrRange 목록. 전체를 여는 /0과 빈 목록은 받지 않음
cidrs() {
  [ -n "$2" ] || die "$1이 비어 있음"
  out=
  IFS=,
  for cidr in $2; do
    printf '%s\n' "$cidr" |
      grep -Eqx '[0-9]+(\.[0-9]+){3}/([1-9]|[12][0-9]|3[0-2])|[0-9a-f]*:[0-9a-f:]*/([1-9][0-9]?|1[01][0-9]|12[0-8])' ||
      die "$1의 항목이 <주소>/<1 이상의 길이> 형식이 아님: $cidr"
    range="{address_prefix: '${cidr%/*}', prefix_len: ${cidr#*/}}"
    out="$out${out:+, }${3:+{$3: }$range${3:+\}}"
  done
  printf '%s\n' "$out"
}

v3=type.googleapis.com/envoy.extensions
filters=$v3.filters.http

# route <이름> <경로> <허용 CIDR 목록>
route() {
  cat <<YAML
                        - name: $1
                          match: {path: $2, headers: [{name: ':method', string_match: {exact: POST}}]}
                          route: {cluster: gateway, timeout: 10s}
                          typed_per_filter_config:
                            envoy.filters.http.rbac:
                              '@type': $filters.rbac.v3.RBACPerRoute
                              rbac: {rules: {action: ALLOW, policies: {
                                $1: {permissions: [{any: true}], principals: [$3]}}}}
                            envoy.filters.http.local_ratelimit:
                              '@type': $filters.local_ratelimit.v3.LocalRateLimit
                              stat_prefix: $1
                              token_bucket: {max_tokens: $rate_burst, tokens_per_fill: $rate_per_second, fill_interval: 1s}
                              filter_enabled: {default_value: {numerator: 100}}
                              filter_enforced: {default_value: {numerator: 100}}
YAML
}

printf '%s\n' "${WEBHOOK_HOST:-}" | grep -Eqx '[a-z0-9]([a-z0-9.-]*[a-z0-9])?' ||
  die "WEBHOOK_HOST가 소문자 호스트 이름이 아님: ${WEBHOOK_HOST:-}"
github=$(cidrs WEBHOOK_GITHUB_ALLOW "${WEBHOOK_GITHUB_ALLOW:-}" remote_ip)
jira=$(cidrs WEBHOOK_JIRA_ALLOW "${WEBHOOK_JIRA_ALLOW:-}" remote_ip)
trusted=$(cidrs WEBHOOK_TRUSTED_PROXIES "${WEBHOOK_TRUSTED_PROXIES:-}" '')

case ${PROXY_TLS:-} in
  on)
    port=8443
    tls="
          transport_socket:
            name: envoy.transport_sockets.tls
            typed_config:
              '@type': $v3.transport_sockets.tls.v3.DownstreamTlsContext
              common_tls_context:
                alpn_protocols: [http/1.1]
                tls_certificates:
                  - certificate_chain: {filename: /run/secrets/edge-tls-crt}
                    private_key: {filename: /run/secrets/edge-tls-key}"
    ;;
  off)
    port=8080
    tls=
    ;;
  *) die "PROXY_TLS는 on이나 off: ${PROXY_TLS:-}" ;;
esac

config=$(cat <<YAML
static_resources:
  listeners:
    - name: edge
      address: {socket_address: {address: 0.0.0.0, port_value: $port}}
      filter_chains:
        - filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                '@type': $v3.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: edge
                codec_type: HTTP1
                request_headers_timeout: 10s
                request_timeout: 10s
                strip_any_host_port: true
                original_ip_detection_extensions:
                  - name: envoy.http.original_ip_detection.xff
                    typed_config:
                      '@type': $v3.http.original_ip_detection.xff.v3.XffConfig
                      xff_trusted_cidrs: {cidrs: [$trusted]}
                access_log:
                  - name: envoy.access_loggers.stdout
                    typed_config:
                      '@type': $v3.access_loggers.stream.v3.StdoutAccessLog
                      # 질의 문자열에는 비밀값이 들어올 수 있어 경로만 남김
                      log_format:
                        json_format:
                          time: '%START_TIME%'
                          client: '%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%'
                          peer: '%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%'
                          method: '%REQ(:METHOD)%'
                          host: '%REQ(:AUTHORITY)%'
                          path: '%PATH(NQ)%'
                          status: '%RESPONSE_CODE%'
                          reason: '%RESPONSE_CODE_DETAILS%'
                          bytes: '%BYTES_RECEIVED%'
                          duration_ms: '%DURATION%'
                          github_delivery: '%REQ(X-GITHUB-DELIVERY)%'
                http_filters:
                  # 정책이 없는 ALLOW는 모두 거부. 경로마다 발신 IP를 적은 곳만 열림
                  - name: envoy.filters.http.rbac
                    typed_config: {'@type': $filters.rbac.v3.RBAC, rules: {action: ALLOW}}
                  - name: envoy.filters.http.local_ratelimit
                    typed_config: {'@type': $filters.local_ratelimit.v3.LocalRateLimit, stat_prefix: edge}
                  - name: envoy.filters.http.buffer
                    typed_config: {'@type': $filters.buffer.v3.Buffer, max_request_bytes: $max_body_bytes}
                  - name: envoy.filters.http.router
                    typed_config: {'@type': $filters.router.v3.Router}
                route_config:
                  virtual_hosts:
                    - name: webhook
                      domains: ['$WEBHOOK_HOST']
                      routes:
$(route github /webhooks/github "$github")
$(route jira /webhooks/jira "$jira")$tls
  clusters:
    - name: gateway
      type: STRICT_DNS
      dns_lookup_family: V4_ONLY
      connect_timeout: 2s
      load_assignment:
        cluster_name: gateway
        endpoints:
          - lb_endpoints:
              - endpoint: {address: {socket_address: {address: gateway, port_value: 8080}}}
YAML
)

exec envoy --disable-hot-restart --concurrency 2 --log-level warning --config-yaml "$config" "$@"
