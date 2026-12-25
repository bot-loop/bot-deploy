#!/usr/bin/env bash
# 이미지에 넣을 실행 파일을 만듦. 발행 워크플로와 tests/temporal-authz.sh가 함께 써서 같은 소스면 해시가 같음
# 사용법: temporal-server/build.sh <폴더>   <폴더>/<arch>/temporal-server. amd64와 arm64
set -euo pipefail
out=${1:?폴더}
mkdir -p "$out"
out=$(cd "$out" && pwd)
cd "$(dirname "$0")"
version=$(sed -n 's/^go //p' go.mod)
for arch in amd64 arm64; do
  # 다른 버전의 Go나 환경에 설정한 플래그로 빌드하면 해시가 달라짐
  env -u GOEXPERIMENT -u GOAMD64 -u GOARM64 -u GOFIPS140 GOTOOLCHAIN="go$version" GOFLAGS='' GOENV=off GOWORK=off \
    CGO_ENABLED=0 GOOS=linux GOARCH=$arch \
    go build -trimpath -buildvcs=false -tags disable_grpc_modules -ldflags='-s -w' -o "$out/$arch/temporal-server" .
done
