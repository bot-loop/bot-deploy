# 공식 이미지에서 서버 실행 파일만 바꿈. 엔트리포인트와 사용자는 공식 값
# 빌드 컨텍스트는 temporal-server/build.sh가 만든 폴더. 다이제스트는 temporalio/server:1.33.0
FROM docker.io/temporalio/server:1.33.0@sha256:186e82429c2c22489a82cd1ef38f22b101d3b9e06a4e1d88b662061587182518
ARG TARGETARCH
LABEL org.opencontainers.image.source=https://github.com/bot-loop/bot-deploy
COPY --chmod=755 ${TARGETARCH}/temporal-server /usr/local/bin/temporal-server
