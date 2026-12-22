# bot-deploy

bot-loop 봇 플랫폼을 사내 쿠버네티스(Helm), 쿠버네티스 없는 사내 서버(Docker Compose), 개인 맥(Compose 기본)에 배포하는 저장소다. 세 대상은 같은 컨테이너 이미지와 같은 설정 키를 쓰고 값만 다르다. Postgres 운영 방식만 대상에 따라 다르다(ADR-0004).

결정 문서: [Postgres 자체 운영](docs/decisions/0004-postgres-자체-운영.md), [Temporal 자체 운영](docs/decisions/0005-temporal-자체-운영.md), [세 배포 대상](docs/decisions/0006-사내-로컬-동일-배포.md). 상세는 [Postgres 구성](docs/design/postgres.md), [인프라 산정](docs/design/infra-sizing.md). 공용 PG 운영 팀에 보내는 [요구 조건 회신 양식](docs/design/postgres-shared-request.md)(미회신).

## 폴더

| 경로 | 내용 | 상태 |
|---|---|---|
| `charts/bot-platform/` | 우산 Helm 차트, `values.schema.json`. 운영자와 데이터 구성요소([계약](docs/design/tasks/dp-umbrella.md)) | 일부 있음 |
| `versions.yaml` | 차트·이미지·Postgres·Temporal 버전 고정 표 | 있음 |
| `charts/cert-manager-values.yaml` | 먼저 설치하는 cert-manager의 고정값 | 있음 |
| `tests/` | `schema.sh`(값 검사, 렌더링, 버전 대조), `doc-links.sh`(문서 상대 링크, 공용 PG 요구 항목 대조) | 있음 |
| `values-company.yaml`, `values-local.yaml` | Helm 값 | 계획 |
| `compose/`, `env/company.env`, `env/local.env` | Compose 파일과 환경별 값 | 계획 |
| `values-diff-allow.yaml`, `tools/values-diff` | 환경별 값 차이 허용 목록과 검사기. Helm·Compose 이미지와 설정 키 일치 검사 | 계획 |
| `argocd/` | 사내 Argo CD Application | 계획 |
| `local/` | Compose·kind 기동, 이미지 사전 적재, `.env` → Secret 스크립트 | 계획 |
| `temporal-server/` | Authorizer·ClaimMapper를 넣은 Temporal 서버 빌드 | 계획 |
| `docs/decisions/`, `docs/design/`, `docs/runbooks/`, `docs/measurements/` | 결정, 설계, 런북, 측정 | 일부 있음 |

## 차트 검사

`helm`과 `yq`(mikefarah v4)가 필요하다. HTTP 차트 저장소 셋은 기계마다 한 번 등록한다. `Chart.lock`이 있으면 등록 없이는 `helm dependency build`가 실패한다.

```sh
helm repo add temporal https://go.temporal.io/helm-charts
helm repo add langfuse https://langfuse.github.io/langfuse-k8s
helm repo add opensearch https://opensearch-project.github.io/helm-charts
helm dependency build charts/bot-platform
helm lint charts/bot-platform
tests/schema.sh
```

설치는 두 단계다. 명령은 [계약 문서](docs/design/tasks/dp-umbrella.md#설치-명령)에 있다. 클러스터 설치는 아직 돌려 보지 못했다.

## 환경별로 달라도 되는 값

- 레플리카·인스턴스 수와 자원, 보관 기간
- 도메인과 인증서 발급자(사내 CA, 로컬 자체 서명)
- 비밀값 출처(사내 시크릿 저장소나 서버의 0600 파일, 로컬 `.env`)
- 아웃바운드(사내 프록시·허용 목록, 로컬 직접)
- IdP(사내 SSO, 로컬 개발용 OIDC)

이 밖의 키가 다르면 CI가 실패한다.
