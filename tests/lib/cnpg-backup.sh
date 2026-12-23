# shellcheck shell=bash
# kind에서 백업까지 켠 CNPG를 띄우는 공용 함수. tests/cnpg-failover.sh, tests/cnpg-pitr.sh가 읽음
# 부르는 쪽이 chart, ns, tmp, kind_name, KUBECONFIG를 정함
# shellcheck disable=SC2016,SC2154

prometheus=docker.io/prom/prometheus
prometheus_tag=v3.17.0
prometheus_digest=sha256:a6f2ddb4d32d78318cb4b13444db5bc15121785be19b74599ae1067a9a20761c

k() { kubectl -n "$ns" "$@"; }

# wait_until <초> <설명> <명령...>
wait_until() {
  local limit=$1 what=$2 start=$SECONDS
  shift 2
  until "$@"; do
    [ $((SECONDS - start)) -lt "$limit" ] || { echo "${limit}초 안에 끝나지 않음: ${what}"; return 1; }
    sleep 1
  done
}

# preload_images <versions.yaml의 이름...>: cert-manager와 함께 노드에 적재
preload_images() {
  names=$* yq '{"images": [.images[] | select(.name as $n | (strenv(names) | split(" ")) | contains([$n]))],
    "prerequisites": [.prerequisites[] | .images |= map(select(.name != "cert-manager-startupapicheck" and
      .name != "cert-manager-acmesolver"))]}' versions.yaml >"$tmp/images.yaml" || return 1
  [ "$(yq '.images | length' "$tmp/images.yaml")" = $# ] || { echo "versions.yaml에 없는 이름: $*"; return 1; }
  local/preload.sh --kind "$kind_name" "$tmp/images.yaml"
}

# 플러그인의 gRPC 인증서와 Postgres의 서버·복제 인증서를 cert-manager가 발급함
install_cert_manager() {
  helm install cert-manager oci://quay.io/jetstack/charts/cert-manager \
    --version "$(yq '.prerequisites[] | select(.name == "cert-manager") | .version' versions.yaml)" \
    -n cert-manager --create-namespace -f charts/cert-manager-values.yaml --set startupapicheck.enabled=false \
    --wait --timeout 180s >/dev/null || return 1
  # 웹훅은 준비 상태가 된 뒤에도 잠시 거부할 수 있음
  wait_until 60 "발급자 적용" kubectl apply -f compose/tls/clusterissuer-local.yaml >"$tmp/issuer" 2>&1 ||
    { tail -n 5 "$tmp/issuer"; return 1; }
}

# 발급이 끝나기 전에 Cluster를 만들면 CNPG가 길게는 16분 뒤에 다시 시도함(docs/design/tls.md)
certificates_ready() { k wait certificate --all --for=condition=Ready --timeout=180s >/dev/null; }

# apply_certificates <매니페스트>: Certificate와 Issuer만 먼저 적용
apply_certificates() {
  yq 'select(.kind == "Certificate" or .kind == "Issuer")' "$1" >"$tmp/certificates.yaml" &&
    k apply -f "$tmp/certificates.yaml" >/dev/null && certificates_ready
}

# 시험용 비밀값. 네임스페이스가 먼저 있어야 함
apply_secrets() {
  (
    umask 077
    yq '.secrets[].keys[].env | select(. != null)' secrets.schema.yaml | while read -r name; do
      echo "$name=$(openssl rand -hex 32)"
    done >"$tmp/env"
  ) && local/secrets.sh k8s --context "kind-$kind_name" --env "$tmp/env" >/dev/null
}

# 로컬 값의 SeaweedFS와 버킷, ObjectStore. store_node_selector를 정하면 저장소를 그 노드에 둠
apply_object_store() {
  helm template bot-platform "$chart" -n "$ns" -f values-local.yaml >"$tmp/local.yaml" || return 1
  yq 'select(.metadata.name == "bot-platform-s3-all-in-one*" or .metadata.name == "bot-platform-s3-master-config" or
      (.kind == "Job" and .metadata.name == "bot-platform-bucket-hook") or .kind == "ObjectStore")' \
    "$tmp/local.yaml" >"$tmp/store.yaml"
  if [ -n "${store_node_selector:-}" ]; then
    selector=$store_node_selector yq -i 'with(select(.kind == "Deployment").spec.template.spec;
      .nodeSelector[strenv(selector)] = "" | .tolerations = [{"operator": "Exists"}])' "$tmp/store.yaml"
  fi
  k apply -f "$tmp/store.yaml" >/dev/null || return 1
  k rollout status deployment/bot-platform-s3-all-in-one --timeout=180s >/dev/null &&
    k wait --for=condition=Complete job/bot-platform-bucket-hook --timeout=180s >/dev/null
}

# promtool_test <폴더>: 폴더의 test.yaml을 돌림
promtool_test() {
  local image=$prometheus@$prometheus_digest
  printf 'images:\n  - {repository: %s, tag: %s, digest: "%s"}\nprerequisites: []\n' \
    "$prometheus" "$prometheus_tag" "$prometheus_digest" >"$tmp/prometheus.yaml"
  docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >/dev/null ||
    local/preload.sh "$tmp/prometheus.yaml" >/dev/null || return 1
  tar -C "$1" -cf - . | docker run --rm -i --network none --entrypoint sh \
    "$image" -c 'cd /tmp && tar -xf - && promtool test rules test.yaml'
}
