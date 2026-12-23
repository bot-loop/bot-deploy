# shellcheck shell=bash
# tests/migrate.sh와 tests/migrate-kind.sh가 함께 읽음. 저장소 루트에서 source
# tmp와 sql은 부르는 스크립트가 정하고 service_values는 부르는 스크립트가 씀
# shellcheck disable=SC2154,SC2034

fixtures=tests/fixtures/migrate
# 예시 서비스를 켜는 값. 도구 이미지는 테스트가 따로 줌
service_values=(--set migrate.services.example.database=runtime)

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
  done
}

# make_chart <폴더>: 우산 차트에서 마이그레이션 템플릿과 네트워크 정책만 남기고 예시 서비스 하위 차트를 넣음
make_chart() {
  local from=charts/bot-platform
  mkdir -p "$1/templates/network" "$1/charts" &&
    cp "$from/Chart.yaml" "$from/values.yaml" "$from/values.schema.json" "$1" &&
    cp -R "$from/templates/_helpers.tpl" "$from/templates/migrate" "$1/templates" &&
    cp "$from/templates/network/_network.tpl" "$from/templates/network/policies.yaml" "$1/templates/network" &&
    cp -R "$fixtures/chart" "$1/charts/example" &&
    yq -i '.dependencies = [{"name": "example", "version": "0.1.0", "tags": ["services"]}]' "$1/Chart.yaml" &&
    yq -i -o=json '.properties.example = {"type": "object"}' "$1/values.schema.json"
}

# build_images <작업 폴더> <태그>: 도구 이미지 test.invalid/migrate:<태그>와
# 예시 서비스 이미지 test.invalid/example:<태그>-v1..v3을 만듦. vN은 마이그레이션을 0001부터 N개 가짐
build_images() {
  local work=$1 tag=$2 arch v n
  arch=$(docker version -f '{{.Server.Arch}}') || return 1
  local -x CGO_ENABLED=0 GOOS=linux GOARCH=$arch
  go build -trimpath -ldflags='-s -w' -o "$work/migrate/$arch/bot-migrate" ./tools/migrate || return 1
  go build -trimpath -ldflags='-s -w' -o "$work/example" "./$fixtures/example" || return 1
  docker build -q --load --provenance=false --build-arg "TARGETARCH=$arch" -t "test.invalid/migrate:$tag" \
    -f images/migrate/Dockerfile "$work/migrate" || return 1
  for v in 1 2 3; do
    mkdir -p "$work/v$v/migrations"
    cp "$work/example" "$work/v$v/example"
    cp "$fixtures/insert-v$v.sql" "$work/v$v/insert.sql"
    for n in $(seq "$v"); do cp "$fixtures/migrations/000$n"_*.sql "$work/v$v/migrations"; done
    docker build -q --load --provenance=false -t "test.invalid/example:$tag-v$v" \
      -f "$fixtures/Dockerfile" "$work/v$v" || return 1
  done
}

# make_secrets <작업 폴더>: 무작위 비밀값과 인증서를 <작업 폴더>/secrets에 만듦. 형식은 docs/design/secrets.md
make_secrets() {
  local name
  yq '.secrets[].keys[] | .env // ""' secrets.schema.yaml | grep . | while read -r name; do
    printf '%s=%s\n' "$name" "$(openssl rand -hex 16)"
  done >"$1/dotenv"
  chmod 600 "$1/dotenv"
  local/secrets.sh files --env "$1/dotenv" --out "$1/secrets" >/dev/null &&
    compose/tls/certs.sh issue "$1/secrets" >/dev/null
}

# wait_until <초> <설명> <명령...>
wait_until() {
  local limit=$1 what=$2 start=$SECONDS
  shift 2
  until "$@"; do
    [ $((SECONDS - start)) -lt "$limit" ] || { echo "${limit}초 안에 되지 않음: ${what}"; return 1; }
    sleep 0.5
  done
}

# 아래 함수가 쓰는 sql은 superuser로 runtime DB에 SQL 하나를 실행함

has_source_column() {
  [ "$(sql "SELECT count(*) FROM information_schema.columns WHERE table_name = 'items' AND column_name = 'source'")" = 1 ]
}

# writes <조건>: 조건에 맞는 행이 계속 늘어나는지
writes() {
  local before
  before=$(sql "SELECT count(*) FROM items WHERE $1") || return 1
  wait_until 15 "행 증가($1)" more_rows "$1" "$before"
}
more_rows() {
  local now
  now=$(sql "SELECT count(*) FROM items WHERE $1") && [ "$now" -gt "$2" ]
}

# 표 잠금은 ACCESS SHARE. ALTER TABLE과 충돌하고 INSERT와는 충돌하지 않음. 잡는 방법은 스크립트마다 다름
lock_held() {
  [ "$(sql "SELECT count(*) FROM pg_locks JOIN pg_stat_activity USING (pid)
    WHERE application_name = 'holder' AND relation = 'items'::regclass AND granted")" = 1 ]
}
release_lock() {
  sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = 'holder'" >/dev/null
}

ran=0
failed=0
# run <이름>...: 같은 이름의 함수를 차례로 실행. 실패해도 끝까지 감
run() {
  local t
  for t in "$@"; do
    ran=$((ran + 1))
    if "$t" >"$tmp/out" 2>&1; then
      echo "ok $t"
    else
      echo "FAIL $t"
      sed 's/^/    /' "$tmp/out"
      failed=$((failed + 1))
    fi
  done
}
finish() {
  echo "${ran}개 실행, ${failed}개 실패"
  [ "$failed" -eq 0 ]
}
