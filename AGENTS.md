# 작업 규칙

- 세 배포 대상은 같은 이미지와 같은 설정 키를 쓴다. 한 대상에만 있는 구성요소나 키를 만들지 않는다. Helm을 바꾸면 Compose도 같은 PR에서 바꾼다. 값 차이는 `values-diff-allow.yaml`에 있는 키 경로만 허용한다.
- 비밀값, 토큰, 사내 주소, 인증서 키는 저장소에 넣지 않는다. Secret 이름과 키 목록만 `secrets.schema.yaml`에 둔다.
- 이미지와 차트 버전은 다이제스트·버전으로 고정한다. `latest` 태그를 쓰지 않는다.
- 데이터 구성요소(CloudNativePG Cluster, Temporal persistence)의 값을 바꾸는 PR은 복구 리허설 결과 링크를 붙인다.
- Temporal history shard 수는 만든 뒤 바꿀 수 없다. 이 값을 바꾸는 PR은 새 클러스터 이전 계획 없이는 병합하지 않는다.
- 검증 순서: `helm lint` → `helm template`(두 values) → `docker compose config` → `tools/values-diff` → kind·Compose 스모크(CI) → 리뷰. 돌려 보지 못한 것은 PR에 적는다.
- 이슈 제목은 `[영역] 대상 + 작업 명사`, 본문은 개조식(배경 / 할 일 / 완료 조건 / 선행).
