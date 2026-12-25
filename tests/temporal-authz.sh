#!/usr/bin/env bash
# Temporal 서버의 권한 검사를 배포되는 이미지와 설정으로 확인. 권한 표는 docs/design/temporal.md 「권한」
# 사용법: tests/temporal-authz.sh [static]
#   인자 없음  전부
#   static     차트와 Compose의 설정만. 컨테이너를 띄우지 않음
# 만든 컨테이너와 볼륨은 끝날 때 지움. 이미지를 미리 넣은 곳은 PULL=never
# 테스트 함수는 run이 이름으로 부름. A && B || { 실패 }는 둘 중 하나라도 실패하면 실패
# shellcheck disable=SC2015,SC2329
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
# shellcheck source=tests/fixtures/migrate/lib.sh
. tests/fixtures/migrate/lib.sh

mode=${1:-all}
case $mode in
  all) need docker helm yq go git crane openssl ;;
  static) need docker helm yq ;;
  *) echo "사용법: tests/temporal-authz.sh [static]" >&2; exit 2 ;;
esac
chart=charts/bot-platform
while read -r archive; do
  [ -f "$chart/charts/$archive" ] || { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + "-" + .version + ".tgz"' "$chart/Chart.yaml")

repository=ghcr.io/bot-loop/temporal-server
# 맥의 컨테이너 VM은 임시 폴더를 공유하지 않을 수 있어 저장소 안에 둠
mkdir -p out
tmp=$(mktemp -d "$PWD/out/temporal-authz.XXXXXX")
project=temporal-authz-$$
overlay=()
cleanup() {
  [ ! -f "$tmp/test.env" ] || dc down -v -t 1 --remove-orphans >/dev/null 2>&1
  rm -rf "${tmp:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

image() { n=$1 yq '.images[] | select(.name == strenv(n)) | .repository + ":" + .tag + "@" + .digest' versions.yaml; }
dc() {
  env -i PATH="$PATH" HOME="$HOME" ${DOCKER_HOST:+DOCKER_HOST="$DOCKER_HOST"} docker compose -p "$project" \
    --env-file env/local.env --env-file "$tmp/test.env" -f compose/compose.yaml ${overlay[@]+"${overlay[@]}"} "$@"
}
# expect <기대값> <실제 값> <설명>
expect() { [ "$1" = "$2" ] || { echo "$3: 기대값 $1, 실제 값 $2"; return 1; }; }

# --- 차트와 Compose의 설정

template() { helm template bot-platform "$chart" -n bot-platform -f values-local.yaml "$@" 2>&1; }
# rejects <출력에 있어야 하는 말> <helm 인자>...
rejects() {
  local want=$1 out
  shift
  if out=$(template "$@"); then echo "렌더링이 성공함: $*"; return 1; fi
  grep -qF -- "$want" <<<"$out" || { echo "문구가 없음: $want"; echo "$out"; return 1; }
}

static_other_server_image_is_rejected() {
  local path
  template >"$tmp/rendered" || { tail -n 5 "$tmp/rendered"; return 1; }
  for path in server server.frontend server.history server.matching server.worker; do
    rejects "temporal.$path.image.repository docker.io/temporalio/server: 권한 검사가 없는 서버 이미지" \
      --set "temporal.$path.image.repository=docker.io/temporalio/server" || return 1
  done
}

# 스키마가 막는 경로와 사유가 같은 줄에 있어야 통과
static_bypass_values_are_rejected() {
  local key at="- at '/temporal/server"
  rejects "$at/config/authorization': false schema" --set temporal.server.config.authorization.authorizer=default &&
    rejects "$at/config/authorization': false schema" --set temporal.server.config.authorization.claimMapper=default &&
    rejects "$at/internal-frontend/enabled': value must be false" --set temporal.server.internal-frontend.enabled=true || return 1
  # 서버는 동적 설정의 키를 대소문자 구분 없이 읽음
  for key in system.disableStreamingAuthorizer system.enableCrossNamespaceCommands \
    frontend.enableTokenNamespaceEnforcement frontend.exposeAuthorizerErrors SYSTEM.DisableStreamingAuthorizer; do
    rejects "$at/dynamicConfig/$key': false schema" \
      --set-json "temporal.server.dynamicConfig={\"$key\":[{\"value\":true}]}" || return 1
  done
}

static_compose_cannot_bypass() {
  local target found
  local -a files
  for target in company local; do
    files=(--env-file "env/$target.env")
    [ "$target" = local ] || files+=(--env-file tests/fixtures/compose/company-site.env)
    env -i PATH="$PATH" HOME="$HOME" docker compose "${files[@]}" -f compose/compose.yaml config --format json \
      >"$tmp/compose.json" || return 1
    expect "$(image server)" "$(yq -p=json -oy '.services.temporal.image' "$tmp/compose.json")" "$target: 이미지" || return 1
    [[ $(image server) == "$repository:"* ]] || { echo "versions.yaml의 server가 $repository 가 아님"; return 1; }
    found=$(yq -p=json -oy '.services[].image | select(test("temporalio/(server|auto-setup)"))' "$tmp/compose.json")
    [ -z "$found" ] || { echo "$target: 권한 검사가 없는 서버 이미지: $found"; return 1; }
    found=$(yq -p=json -oy '.services.temporal | (.environment | to_entries[] | .key + "=" + .value), .command[]' "$tmp/compose.json" |
      grep -iE 'TEMPORAL_ALLOW_NO_AUTH|allow-no-auth|internal-frontend')
    [ -z "$found" ] || { echo "$target: 시작을 거부당하거나 검사를 피하는 값: $found"; return 1; }
    # 서버가 읽는 템플릿이라 {{ }}를 지워야 YAML로 읽힘
    yq -p=json -oy '.configs.temporal-config.content' "$tmp/compose.json" | sed -E 's/\{\{[^}]*\}\}/""/' >"$tmp/config.yaml"
    expect true "$(yq '.global.tls.frontend.server.requireClientAuth' "$tmp/config.yaml")" "$target: requireClientAuth" &&
      expect false "$(yq '.global | has("authorization")' "$tmp/config.yaml")" "$target: global.authorization" &&
      expect false "$(yq '.services | has("internal-frontend")' "$tmp/config.yaml")" "$target: internal-frontend" &&
      expect false "$(yq '.global.tls.frontend | has("hostOverrides")' "$tmp/config.yaml")" "$target: hostOverrides" || return 1
    yq -p=json -oy '.configs.temporal-dynamic-config.content' "$tmp/compose.json" >"$tmp/dynamic.yaml"
    [ "$(yq 'length' "$tmp/dynamic.yaml")" -gt 0 ] || { echo "$target: 동적 설정을 읽지 못함"; return 1; }
    found=$(yq 'keys | .[]' "$tmp/dynamic.yaml" |
      grep -iE 'disableStreamingAuthorizer|enableCrossNamespaceCommands|enableTokenNamespaceEnforcement|exposeAuthorizerErrors')
    [ -z "$found" ] || { echo "$target: 권한 검사를 바꾸는 동적 설정: $found"; return 1; }
  done
}

# --- 이미지

sha256() { (command -v sha256sum >/dev/null && sha256sum || shasum -a 256) | cut -d' ' -f1; }
image_matches_source() {
  local tree tag arch want got
  # 커밋하지 않은 변경도 봄. 저장소의 인덱스는 건드리지 않음
  cp "$(git rev-parse --git-path index)" "$tmp/index" &&
    GIT_INDEX_FILE=$tmp/index git add -A temporal-server &&
    tree=$(GIT_INDEX_FILE=$tmp/index git write-tree --prefix=temporal-server/) || return 1
  tag=$(yq '.platform.temporal' versions.yaml)-${tree:0:12}
  expect "$repository:$tag" "$(image server | cut -d@ -f1)" "temporal-server/의 태그" || return 1
  temporal-server/build.sh "$tmp/build" || return 1
  for arch in amd64 arm64; do
    want=$(sha256 <"$tmp/build/$arch/temporal-server")
    got=$(crane export --platform "linux/$arch" "$(image server)" - | tar -xO usr/local/bin/temporal-server | sha256) || return 1
    expect "$want" "$got" "$arch 실행 파일의 sha256" || return 1
  done
}

# start_refused <출력에 있어야 하는 말> <설정 파일> <docker run 인자>...
start_refused() {
  local want=$1 config=$2 out rc
  shift 2
  out=$(docker run --rm --pull "${PULL:-missing}" -v "$config:/config.yaml:ro" -e TEMPORAL_SERVER_CONFIG_FILE_PATH=/config.yaml \
    -e SERVICES=frontend "$@" "$(image server)" 2>&1)
  rc=$?
  expect 1 "$rc" "종료 코드" && grep -qF -- "$want" <<<"$out" || { echo "문구가 없음: $want"; tail -n 5 <<<"$out"; return 1; }
}
image_refuses_to_start_without_auth() {
  yq '.configs.temporal-config.content' compose/data.yaml | sed 's/\$\$/$/g' >"$tmp/start.yaml"
  sed 's/^global:$/&\n  authorization: {authorizer: default, claimMapper: default}/' "$tmp/start.yaml" >"$tmp/authorizer.yaml"
  grep -q 'authorizer: default' "$tmp/authorizer.yaml" || { echo "설정에 authorizer를 넣지 못함"; return 1; }
  chmod 644 "$tmp/start.yaml" "$tmp/authorizer.yaml"
  start_refused "TEMPORAL_ALLOW_NO_AUTH=true: 권한 검사 없이 띄울 수 없음" "$tmp/start.yaml" -e TEMPORAL_ALLOW_NO_AUTH=true &&
    start_refused 'global.authorization의 authorizer "default"' "$tmp/authorizer.yaml"
}

# --- Compose의 서버. 앞 단계의 실행을 다음 단계가 씀

# as <인증서 폴더> <요청>...: 요청의 결과를 표준 출력으로
as() {
  local dir=$1
  shift
  docker run --rm --network "${project}_app" -v "$tmp/client:/client:ro" --entrypoint /client/authz "$(image admin-tools)" \
    -address bot-platform-temporal-frontend:7233 -server-name temporal-frontend -tls "/client/$dir" -namespace "${ns:-bot-runtime}" "$@" \
    2>"$tmp/authz.err" || { cat "$tmp/authz.err" >&2; return 1; }
}
# answers <기대하는 상태> <인증서 폴더> <요청>...
answers() {
  local want=$1 got
  shift
  got=$(as "$@") || return 1
  expect "$want" "$got" "$*" || { cat "$tmp/authz.err"; return 1; }
}
status_is() { answers "$1" temporal-web-tls status "$2"; }

compose_starts() {
  local name d=$tmp/client/stranger
  make_secrets "$tmp" && mkdir "$tmp/client" || return 1
  CGO_ENABLED=0 GOOS=linux GOARCH=$(docker version -f '{{.Server.Arch}}') go build -trimpath -ldflags='-s -w' \
    -o "$tmp/client/authz" ./tests/fixtures/temporal/authz || return 1
  # secrets-owner가 소유자를 바꾸므로 클라이언트는 사본을 씀
  for name in bot-dispatcher-tls bot-worker-tls temporal-web-tls; do cp -R "$tmp/secrets/$name" "$tmp/client/" || return 1; done
  mkdir "$d" && cp "$tmp/secrets/ca.crt" "$d/ca.crt" &&
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=stranger \
      -keyout "$d/tls.key" -out "$tmp/stranger.csr" 2>/dev/null &&
    openssl x509 -req -in "$tmp/stranger.csr" -CA "$tmp/secrets/ca.crt" -CAkey "$tmp/secrets/ca.key" -days 1 \
      -extfile <(echo extendedKeyUsage=clientAuth) -out "$d/tls.crt" 2>/dev/null || { echo "인증서를 만들지 못함"; return 1; }
  chmod -R a+rX "$tmp/client"
  printf '%s\n' "BOT_SECRETS_DIR=$tmp/secrets" PG_INIT=allow >"$tmp/test.env"
  up || return 1
  # frontend는 새 네임스페이스를 10초 안에 읽음. child가 받을 작업이 parent의 것뿐이도록 워커가 없는 큐에 넣음
  wait_until 60 "디스패처의 시작" starts_target
}
starts_target() { answers OK bot-dispatcher-tls -queue idle start target >"$tmp/start"; }
# up [<docker compose up 인자>...]
up() {
  dc up -d "$@" --wait --wait-timeout 300 --quiet-pull --pull "${PULL:-missing}" temporal >"$tmp/up" 2>&1 &&
    dc run --rm --no-deps -T temporal-namespaces >>"$tmp/up" 2>&1 ||
    { cat "$tmp/up"; dc logs --tail 40 temporal temporal-schema; return 1; }
}

compose_worker_cannot_terminate() {
  answers PermissionDenied bot-worker-tls terminate target && status_is Running target
}
compose_child_policy_cannot_terminate() {
  answers OK bot-dispatcher-tls start parent || return 1
  answers $'PermissionDenied\nOK' bot-worker-tls child target && status_is Running target
}
# 다른 테스트의 작업을 받지 않도록 큐를 따로 씀
compose_internal_access_is_denied() {
  answers PermissionDenied bot-worker-tls -queue temporal-sys-per-ns-tq poll &&
    answers OK bot-dispatcher-tls -queue signal start sender &&
    answers $'PermissionDenied\nOK' bot-worker-tls -queue signal signal target && status_is Running target
}
# 앞 테스트가 서버 고장으로 통과하지 않았다는 확인
compose_operator_can_terminate() { answers OK temporal-web-tls terminate target && status_is Terminated target; }
compose_unknown_subject_is_denied() { answers PermissionDenied stranger system-info && answers OK bot-worker-tls system-info; }
# 서버 1.33.0은 스트림의 거부를 gRPC 코드로 바꾸지 않아 Unknown이 나옴. 문구로 거부인지 가림
reflection_is_denied() {
  answers Unknown bot-worker-tls reflection && grep -qF 'Request unauthorized.' "$tmp/authz.err" || { cat "$tmp/authz.err"; return 1; }
}
compose_unknown_api_is_denied() { reflection_is_denied; }
compose_other_namespace_is_denied() { ns=ontology answers PermissionDenied bot-worker-tls poll; }

# 서버는 지표를 모았다가 냄
compose_denial_is_recorded() { wait_until 30 "거부 기록" denials_recorded >"$tmp/recorded" || { tail -n 40 "$tmp/recorded"; return 1; }; }
denials_recorded() {
  local role reason subject api
  dc exec -T temporal wget -qO- http://127.0.0.1:9090/metrics >"$tmp/metrics" && dc logs --no-color --no-log-prefix temporal >"$tmp/log" || return 1
  while read -r role reason subject api; do
    grep '^authz_denied_requests{' "$tmp/metrics" | grep -F "reason=\"$reason\"" | grep -F "role=\"$role\"" | grep -qvE ' 0$' ||
      { echo "지표에 없음: $role $reason"; grep '^authz_denied_requests' "$tmp/metrics"; return 1; }
    grep -F 'Temporal API 요청 거부' "$tmp/log" | grep -F "\"subject\":\"$subject\"" | grep -F "\"reason\":\"$reason\"" | grep -qF "/$api\"" ||
      { echo "로그에 없음: $subject $reason $api"; grep -F 'Temporal API 요청 거부' "$tmp/log"; return 1; }
  done <<'EOF'
worker api_not_allowed bot-worker TerminateWorkflowExecution
worker terminate_policy bot-worker RespondWorkflowTaskCompleted
worker internal_task_queue bot-worker PollWorkflowTaskQueue
worker internal_workflow bot-worker RespondWorkflowTaskCompleted
unknown unknown_subject stranger GetSystemInfo
worker unknown_api bot-worker ServerReflectionInfo
worker namespace_not_allowed bot-worker PollWorkflowTaskQueue
EOF
}
# 정상 요청은 하나도 거부하지 않음. 시스템 워커의 거부는 system 역할로 나옴
compose_platform_is_not_denied() {
  local found
  found=$(grep '^authz_denied_requests{' "$tmp/metrics" | grep -E 'role="(system|admin|operator|dispatcher)"' | grep -vE ' 0$')
  [ -z "$found" ] || { echo "$found"; grep -F 'Temporal API 요청 거부' "$tmp/log"; return 1; }
}
compose_streaming_stays_authorized() {
  {
    printf 'configs:\n  temporal-dynamic-config:\n    content: |\n'
    { yq '.configs.temporal-dynamic-config.content' compose/data.yaml
      printf 'system.disableStreamingAuthorizer:\n  - value: true\n'; } | grep . | sed 's/^/      /'
  } >"$tmp/dynamic-config.yaml"
  overlay=(-f "$tmp/dynamic-config.yaml")
  # Compose는 configs의 내용만 바뀌면 컨테이너를 다시 만들지 않음
  up --force-recreate || return 1
  dc exec -T temporal cat /etc/temporal/dynamic_config/dynamic_config.yaml | grep -q disableStreamingAuthorizer ||
    { echo "동적 설정이 바뀌지 않음"; return 1; }
  reflection_is_denied && answers OK bot-worker-tls system-info
}

run static_other_server_image_is_rejected static_bypass_values_are_rejected static_compose_cannot_bypass
if [ "$mode" = all ]; then
  run image_matches_source image_refuses_to_start_without_auth
  for t in compose_starts compose_worker_cannot_terminate compose_child_policy_cannot_terminate \
    compose_internal_access_is_denied compose_operator_can_terminate \
    compose_unknown_subject_is_denied compose_unknown_api_is_denied compose_other_namespace_is_denied \
    compose_denial_is_recorded compose_platform_is_not_denied compose_streaming_stays_authorized; do
    before=$failed
    run "$t"
    # 뒤의 테스트를 돌리지 못했으므로 실패로 끝냄
    [ "$failed" -eq "$before" ] || { echo "$t 뒤의 Compose 테스트는 실행하지 않음"; break; }
  done
fi
finish
