# 셸이 없는 서비스 이미지. 빌드 컨텍스트는 lib.sh의 build_images가 만듦
FROM scratch
COPY example /example
COPY insert.sql /insert.sql
COPY migrations /migrations
USER 65532:65532
ENTRYPOINT ["/example"]
