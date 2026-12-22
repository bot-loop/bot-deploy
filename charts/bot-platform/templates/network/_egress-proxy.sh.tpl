#!/bin/sh
# 허용 호스트의 443 포트로 가는 CONNECT만 통과시키는 Envoy. 나머지 요청은 맞는 경로가 없어 404
# Helm은 템플릿으로 읽어 ConfigMap에 넣고 Compose는 이 파일을 그대로 붙임. 여는 중괄호를 이어 쓰면 Helm이 해석함
#   EGRESS_ALLOW      허용 호스트. 쉼표로 구분
#   EGRESS_PROXY_URL  상위 프록시 http://<호스트>:<포트>. none이면 직접 연결
#   EGRESS_NO_PROXY   상위 프록시를 거치지 않을 호스트나 상위 도메인. 쉼표로 구분. none이면 없음
set -euf

die() {
  echo "egress-proxy: $*" >&2
  exit 1
}

# 와일드카드, 포트, IP 주소는 받지 않음
is_host() {
  case $1 in *[!a-z0-9.-]*) return 1 ;; esac
  printf '%s\n' "$1" | grep -Eqx '([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]([a-z0-9-]*[a-z0-9])?'
}

skips_proxy() {
  for entry in $no_proxy; do
    case $1 in "$entry" | *."$entry") return 0 ;; esac
  done
  return 1
}

# vhost <이름> <도메인 목록> <route 항목>
vhost() {
  [ -n "$2" ] || return 0
  cat <<YAML
                    - name: $1
                      domains: [$2]
                      routes:
                        - match: {connect_matcher: {}}
                          route: {timeout: 0s, $3}
YAML
}

[ -n "${EGRESS_ALLOW:-}" ] || die "EGRESS_ALLOW가 비어 있음"
[ -n "${EGRESS_PROXY_URL:-}" ] || die "EGRESS_PROXY_URL이 비어 있음. 직접 연결은 none"
[ -n "${EGRESS_NO_PROXY:-}" ] || die "EGRESS_NO_PROXY가 비어 있음. 예외가 없으면 none"

IFS=,
no_proxy=
[ "$EGRESS_NO_PROXY" = none ] || no_proxy=$EGRESS_NO_PROXY

upstream_cluster=
if [ "$EGRESS_PROXY_URL" != none ]; then
  address=${EGRESS_PROXY_URL#http://}
  proxy_host=${address%:*}
  proxy_port=${address##*:}
  case $proxy_host in '' | *[!A-Za-z0-9.-]*) die "EGRESS_PROXY_URL이 http://<호스트>:<포트> 형식이 아님" ;; esac
  case $proxy_port in '' | *[!0-9]*) die "EGRESS_PROXY_URL이 http://<호스트>:<포트> 형식이 아님" ;; esac
  upstream_cluster="
    - name: upstream
      type: STRICT_DNS
      dns_lookup_family: V4_ONLY
      connect_timeout: 10s
      load_assignment:
        cluster_name: upstream
        endpoints:
          - lb_endpoints:
              - endpoint: {address: {socket_address: {address: $proxy_host, port_value: $proxy_port}}}"
fi

direct='' upstream=''
for host in $EGRESS_ALLOW; do
  is_host "$host" || die "호스트 이름이 아님: $host"
  if [ -z "$upstream_cluster" ] || skips_proxy "$host"; then
    direct="$direct${direct:+, }\"$host:443\""
  else
    upstream="$upstream${upstream:+, }\"$host:443\""
  fi
done

v3=type.googleapis.com/envoy.extensions
dns_cache="{name: egress, dns_lookup_family: V4_ONLY, typed_dns_resolver_config: {
  name: envoy.network.dns_resolver.cares, typed_config: {
  '@type': $v3.network.dns_resolver.cares.v3.CaresDnsResolverConfig,
  dns_resolver_options: {no_default_search_domain: true}}}}"

config=$(cat <<YAML
static_resources:
  listeners:
    - name: egress
      address: {socket_address: {address: 0.0.0.0, port_value: 3128}}
      filter_chains:
        - filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                '@type': $v3.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: egress
                codec_type: HTTP1
                request_headers_timeout: 10s
                # Socket Mode 연결과 응답이 늦은 모델 호출은 오래 조용할 수 있음. 기본값은 5분
                stream_idle_timeout: 3600s
                access_log:
                  - name: envoy.access_loggers.stdout
                    typed_config:
                      '@type': $v3.access_loggers.stream.v3.StdoutAccessLog
                      log_format:
                        json_format:
                          time: '%START_TIME%'
                          client: '%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%'
                          method: '%REQ(:METHOD)%'
                          host: '%REQ(:AUTHORITY)%'
                          status: '%RESPONSE_CODE%'
                          flags: '%RESPONSE_FLAGS%'
                          duration_ms: '%DURATION%'
                http_filters:
                  - name: envoy.filters.http.dynamic_forward_proxy
                    typed_config:
                      '@type': $v3.filters.http.dynamic_forward_proxy.v3.FilterConfig
                      dns_cache_config: $dns_cache
                  - name: envoy.filters.http.router
                    typed_config: {'@type': $v3.filters.http.router.v3.Router}
                route_config:
                  virtual_hosts:
$(vhost direct "$direct" 'cluster: direct, upgrade_configs: [{upgrade_type: CONNECT, connect_config: {}}]')
$(vhost upstream "$upstream" 'cluster: upstream, upgrade_configs: [{upgrade_type: CONNECT}]')
  clusters:
    - name: direct
      connect_timeout: 10s
      lb_policy: CLUSTER_PROVIDED
      cluster_type:
        name: envoy.clusters.dynamic_forward_proxy
        typed_config:
          '@type': $v3.clusters.dynamic_forward_proxy.v3.ClusterConfig
          dns_cache_config: $dns_cache$upstream_cluster
YAML
)

exec envoy --disable-hot-restart --concurrency 2 --log-level warning --config-yaml "$config" "$@"
