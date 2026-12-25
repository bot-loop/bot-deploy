#!/usr/bin/env bash
# history shard 수 512와 1024로 같은 persistence 부하 테스트를 차례로 돌리고 shard 잠금 대기를 견줘 하나를 고름
# 사용법: loadtest/temporal/shards/run.sh [--smoke] [--data <빈 폴더>] [--env <파일>]
#   인자의 뜻은 ../persistence/run.sh와 같음. shard 수마다 DB를 새로 만들고 끝나면 지움
# 결과는 out/temporal-shards/<시각>/에 남음. docker, go, openssl, yq가 필요함
set -euo pipefail

usage() { sed -n 's/^# 사용법: /사용법: /p' "$0" >&2; exit 2; }

smoke='' args=()
while [ $# -gt 0 ]; do
  case $1 in
    --smoke) smoke=1 args+=("$1") ;;
    --data | --env)
      [ $# -ge 2 ] || usage
      # 아래에서 저장소 루트로 옮기므로 절대 경로로 바꿈
      case $2 in /*) args+=("$1" "$2") ;; *) args+=("$1" "$PWD/$2") ;; esac
      shift
      ;;
    *) usage ;;
  esac
  shift
done
cd "$(dirname "$0")/../../.."

result=out/temporal-shards/$(date +%Y%m%dT%H%M%S)-$$
mkdir -p "$result"

runs=()
for shards in 512 1024; do
  echo "== shard $shards"
  loadtest/temporal/persistence/run.sh ${args[@]+"${args[@]}"} --shards "$shards" | tee "$result/$shards.log"
  mv "$(sed -n 's/^결과: //p' "$result/$shards.log")" "$result/$shards"
  runs+=("$shards=$result/$shards")
done

echo "== 비교"
go run ./loadtest/temporal/shards "${runs[@]}" >"$result/report.md"
cat "$result/report.md"
if [ -n "$smoke" ]; then
  grep -qx '판정: 판정 보류' "$result/report.md" || { echo '스모크가 shard 수를 고름' >&2; exit 1; }
  for shards in 512 1024; do
    yq -p json -o yaml -e '.shard_waits | length == 2' "$result/$shards/measurement.json" >/dev/null ||
      { echo "shard ${shards}의 잠금 대기를 재지 못함" >&2; exit 1; }
  done
fi
echo "결과: $result"
