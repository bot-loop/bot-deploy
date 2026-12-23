# Argo CD Application과 버전 올림 흐름

- 작업: `dp.argocd.impl` (#12)
- 근거: ADR-0006, `dp-umbrella.md`, `dp-values.md`
- 확인 범위: 렌더링 검사(`tests/argocd.sh`)까지. Argo CD에는 적용해 보지 못함

## 구성

| 경로 | 내용 |
|---|---|
| `argocd/root.yaml` | 사람이 한 번 적용하는 상위 Application. 자동 동기화 없음 |
| `argocd/apps/` | 단계별 Application 셋을 만드는 차트 |
| `argocd/argocd-cm-health.yaml` | `argocd-cm`에 더하는 Application 상태 평가 |

세 Application은 같은 우산 차트를 릴리스 이름 `bot-platform`으로 렌더링하고 `tags`만 다르게 줌.

| sync wave | Application | 켜는 태그 | 내용 |
|---|---|---|---|
| 0 | `bot-platform-operators` | `tags.operators` | 운영자와 CRD, 네트워크 정책과 아웃바운드 프록시 |
| 1 | `bot-platform-data` | `tags.data` | 데이터 구성요소, 커스텀 리소스 |
| 2 | `bot-platform-services` | `tags.services` | 웹훅 프록시([웹훅 인바운드](../ingress.md)), 서비스 차트. 서비스 차트는 아직 없음 |

- 우산 차트의 하위 차트는 세 태그 중 하나를 가짐. 우산 차트의 자체 템플릿은 그 리소스가 속한 단계의 태그로 감쌈. 감싸지 않으면 세 Application에 모두 들어가 `tests/argocd.sh`가 실패
- 직접 `helm`으로 설치할 때는 세 태그가 모두 `true`. 1단계의 `--set tags.data=false`는 그대로
- 서비스 단계의 마이그레이션 Job은 Helm hook이라 Argo CD가 `PreSync`로 실행. 실패하면 동기화가 멈추고 서비스 매니페스트를 적용하지 않음(`dp-migrate.md`)
- `bot-platform-services`에는 선택 동기화(selective sync)를 쓰지 않음. hook을 실행하지 않아 새 서비스가 옛 스키마에서 뜸
- `argocd.argoproj.io/hook` 주석을 서비스 차트에 쓰지 않음. 하나라도 있으면 Helm hook을 모두 무시함
- sync wave가 앞 단계의 Healthy를 기다리려면 `argocd-cm-health.yaml`이 필요. 없으면 생성 순서만 정해지고, 실패한 동기화는 `retry`(5번)에 맡김
- 하위 Application은 자동 동기화. 삭제(`prune`)와 손으로 고친 값 되돌리기(`selfHeal`)는 끔
- CNPG CRD 일부가 262144바이트를 넘어 `ServerSideApply=true`가 필요
- cert-manager, `ClusterIssuer`, Secret은 Application 밖. 먼저 있어야 함

## 값

- `values-company.yaml`은 이 저장소, 실제 값은 사내 값 저장소(비공개)
- 사내 값 저장소에 두는 파일

| 경로 | 내용 |
|---|---|
| `bot-platform/values-company.private.yaml` | `tests/fixtures/values/company-site.yaml`의 키를 실제 값으로 |
| `bot-platform/argocd.yaml` | 아래 예시 |

```yaml
valuesRepo:
  url: <사내 값 저장소 주소>
```

- 사내 Argo CD의 주소와 프로젝트 이름이 기본과 다르면 `destination.server`, `project`도 `argocd.yaml`에 적음. 상위 Application의 `project`는 `root.yaml`에서 고침
- 값 저장소 주소에 `.invalid`가 남으면 렌더링 실패

## 처음 적용

사람이 사내 클러스터에서 실행. 이 저장소의 CI와 스크립트는 사내를 동기화하지 않음.

```sh
kubectl -n argocd patch configmap argocd-cm --patch-file argocd/argocd-cm-health.yaml
kubectl apply -f <사내 저장소의 root.yaml 사본>   # 값 저장소 주소를 바꾼 것
argocd app sync bot-platform
```

## 버전 올림

1. 서비스 저장소 CI가 이 저장소에 PR을 올림. 고치는 파일은 `Chart.yaml`, `Chart.lock`, `values.yaml`, `versions.yaml`
2. 사람이 검토하고 병합. 자동 병합은 쓰지 않음
3. `bot-platform-services`가 `main`을 읽어 맞춤

- Postgres 이미지를 바꾸는 PR은 클러스터를 먼저 올린 뒤 병합함([업그레이드 런북](../../runbooks/postgres-upgrade.md#이미지를-바꾸는-순서)). 먼저 병합하면 `bot-platform-data`의 동기화가 정책에 막혀 실패함
- 서비스를 처음 더하는 PR은 `dp-umbrella.md`의 「서비스 차트 추가」를 따름
- 서비스 저장소 CI의 PR 생성은 아직 없음. 서비스 차트가 나온 뒤 서비스 저장소에서 만듦

## 되돌림

`targetRevision`을 이전 커밋으로 바꾸고 상위 Application을 동기화. 세 Application이 모두 그 커밋을 읽음. 값 저장소는 `main` 그대로.

```sh
argocd app set bot-platform --source-position 1 -p targetRevision=<이전 커밋 SHA>
argocd app sync bot-platform
```

- 병합 커밋을 되돌리는 PR이 병합되면 매개변수를 지움: `argocd app unset bot-platform --source-position 1 -p targetRevision`
- 새 버전에서 추가된 리소스는 남음. 확인하고 손으로 삭제
- 데이터 구성요소의 되돌림은 매니페스트만 돌아감. 데이터는 ADR-0004의 복구 절차

## 동기화·되돌림 기록

| 날짜 | 서비스 | 올린 커밋 | 동기화 결과 | 되돌린 커밋 | 되돌림 결과 |
|---|---|---|---|---|---|
| 아직 없음 | | | | | |

## 확인 못 한 것

- Argo CD 적용 전체. Application 스키마 검증, 여러 소스의 값 파일 읽기, wave 대기, 위 명령
- 사내 Argo CD 버전. 여러 소스와 `helm.valuesObject`를 지원해야 함
- 리소스 추적 방식이 label이면 차트의 `app.kubernetes.io/instance`를 덮음. 기본값인 annotation인지 확인
- Temporal 스키마 Job은 이름에 차트 버전과 리비전만 들어감. 차트 버전 그대로 이미지만 올리면 Job 수정이 거부될 것으로 예상
- Helm `pre-install` hook인 `bot-platform-s3-sftp-secret`은 동기화마다 새 값이 될 것으로 예상. 읽는 파드는 없음

## 출처

- app of apps와 sync wave: https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/
- Application 상태 평가: https://argo-cd.readthedocs.io/en/stable/operator-manual/health/#argocd-app
- 여러 소스의 값 파일: https://argo-cd.readthedocs.io/en/stable/user-guide/multiple_sources/
- Helm hook 처리: https://argo-cd.readthedocs.io/en/stable/user-guide/helm/#helm-hooks
