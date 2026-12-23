# shellcheck shell=bash
# 구성요소를 실제로 띄우는 테스트가 함께 읽음. 저장소 루트에서 source

# 예제 실행 기록을 보내는 명령. 버전을 고정함
emit_module=github.com/bot-loop/bot-record
emit_version=v0.1.2-0.20261222133832-8c893a09bee4

# build_example_run <새 폴더> [GOOS]: 폴더에 botrecord-emit과 예제 실행 기록 run.json을 만듦. GOOS가 없으면 이 기기용
build_example_run() {
  mkdir "$1" || return 1
  (
    cd "$1" && go mod init emit && go get "$emit_module/cmd/botrecord-emit@$emit_version" &&
      CGO_ENABLED=0 GOOS=${2:-} go build -o botrecord-emit "$emit_module/cmd/botrecord-emit"
  ) >"$1/go.log" 2>&1 || { cat "$1/go.log"; return 1; }
  # 예제의 시각을 지금으로 옮김. 그대로 두면 보관 기간이 지난 뒤에 지워짐
  python3 - "$(cd "$1" && go list -m -f '{{.Dir}}' "$emit_module")/cmd/botrecord-emit/testdata/run.json" >"$1/run.json" <<'PY'
import datetime
import json
import sys

fmt = "%Y-%m-%dT%H:%M:%SZ"
with open(sys.argv[1], encoding="utf-8") as f:
    run = json.load(f)
shift = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) - datetime.datetime.strptime(run["end"], fmt)
for item in (run, *run["steps"]):
    for key in ("start", "end"):
        item[key] = (datetime.datetime.strptime(item[key], fmt) + shift).strftime(fmt)
json.dump(run, sys.stdout)
PY
}

# random_env: secrets.schema.yaml의 변수마다 무작위 값을 넣은 .env를 출력
random_env() {
  local name prefix
  yq '.secrets[].keys[].env | select(. != null)' secrets.schema.yaml | while read -r name; do
    # OpenSearch는 대소문자, 숫자, 기호가 섞인 비밀번호만 받음
    case $name in
      OPENSEARCH_*) prefix=Aa1- ;;
      LANGFUSE_PROJECT_PUBLIC_KEY) prefix=pk-lf- ;;
      LANGFUSE_PROJECT_SECRET_KEY) prefix=sk-lf- ;;
      *) prefix='' ;;
    esac
    echo "$name=$prefix$(openssl rand -hex 32)"
  done
}
