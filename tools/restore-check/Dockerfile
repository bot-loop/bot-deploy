# 실행 파일은 이미지 밖에서 만들어 복사함. 빌드 컨텍스트는 out/restore-check
FROM scratch
ARG TARGETARCH
COPY ${TARGETARCH}/restore-check /restore-check
USER 65532:65532
ENTRYPOINT ["/restore-check"]
