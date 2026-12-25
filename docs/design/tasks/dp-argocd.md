# Argo CD Application과 버전 올림 흐름

- 작업: `dp.argocd.impl` (#12)
- 근거: ADR-0006, `dp-umbrella.md`, `dp-values.md`
- 확인 범위: 렌더링 검사(`tests/argocd.sh`)까지. Argo CD에는 적용해 보지 못함
- `tests/argocd.sh`는 `argocd-cm-health.yaml`의 Lua를 `lua5.1`(없으면 `luajit`)로 실행해 상태별 반환값을 확인. Argo CD에 든 Lua 실행기에서는 확인하지 않음

## 구성

| 경로 | 내용 |
|---|---|
| `argocd/root.yaml` | 사람이 한 번 적용하는 상위 Application. 자동 동기화 없음 |
| `argocd/apps/` | 단계별 Application 셋을 만드는 차트 |
| `argocd/argocd-cm-health.yaml` | `argocd-cm`에 더하는 Application 상태 평가 |

세 Application은 같은 우산 차트를 릴리스 이름 `bot-platform`으로 렌더링하고 `tags`만 다르게 줌.

| sync wave | Application | 켜는 태그 | 내용 |
|---|---|---|---|
| 0 | `bot-platform-operators` | `tags.operators` | 운영자와 CRD, 네트워크 정책과 아웃바운드 프록시, 내부 구간 인증서 |
| 1 | `bot-platform-data` | `tags.data` | 데이터 구성요소, 커스텀 리소스 |
| 2 | `bot-platform-services` | `tags.services` | 웹훅 프록시([웹훅 인바운드](../ingress.md)), 서비스 차트. 서비스 차트는 아직 없음 |

- 우산 차트의 하위 차트는 세 태그 중 하나를 가짐. 우산 차트의 자체 템플릿은 그 리소스가 속한 단계의 태그로 감쌈. 감싸지 않으면 세 Application에 모두 들어가 `tests/argocd.sh`가 실패
- 직접 `helm`으로 설치할 때는 세 태그가 모두 `true`. 1단계의 `--set tags.data=false`는 그대로
- 서비스 단계의 마이그레이션 Job은 Helm hook이라 Argo CD가 `PreSync`로 실행. 실패하면 동기화가 멈추고 서비스 매니페스트를 적용하지 않음(`dp-migrate.md`)
- `bot-platform-services`에는 선택 동기화(selective sync)를 쓰지 않음. hook을 실행하지 않아 새 서비스가 옛 스키마에서 뜸
- `argocd.argoproj.io/hook` 주석을 서비스 차트에 쓰지 않음. 하나라도 있으면 Helm hook을 모두 무시함
- sync wave는 상위 Application을 동기화할 때만 순서를 만듦. `main` 병합 뒤의 자동 동기화에는 순서가 없음([업그레이드 순서](#업그레이드-순서))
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
- Temporal 서버의 버전 PR도 스크립트로 먼저 올린 뒤 병합함([업그레이드 런북](../../runbooks/temporal-upgrade.md)). 먼저 병합하면 막는 정책이 없어 백업과 마이너 간격을 확인하지 않고 바뀜
- 서비스를 처음 더하는 PR은 `dp-umbrella.md`의 「서비스 차트 추가」를 따름
- 서비스 저장소 CI의 PR 생성은 아직 없음. 서비스 차트가 나온 뒤 서비스 저장소에서 만듦

## 업그레이드 순서

하위 Application 셋은 각자 `main`을 읽어 자동 동기화. 병합으로는 하위 Application의 매니페스트가 바뀌지 않아 상위 Application의 sync wave가 끼어들지 않음. 두 단계 이상을 바꾸는 PR은 순서 없이 동시에 적용될 수 있음(설정에서 추론, 클러스터에서 재현하지 않음).

순서는 운영자(`operators`) → 데이터(`data`) → 서비스(`services`).

### 바뀌는 단계 확인

PR의 작업 트리와 `main`의 작업 트리에서 각각 실행해 결과를 비교.

```sh
helm dependency build charts/bot-platform
for stage in operators data services; do
  helm template bot-platform charts/bot-platform -n bot-platform --include-crds \
    -f values-company.yaml -f tests/fixtures/values/company-site.yaml \
    --set tags.operators=false,tags.data=false,tags.services=false --set "tags.$stage=true" \
    > "/tmp/$stage.yaml"
done
```

- `Secret/bot-platform-s3-sftp-secret`의 값은 렌더링마다 달라 비교에서 뺌
- 사내 값 저장소만 바꾸는 변경은 그 저장소의 값 파일로 렌더링해 비교

### 기본: PR을 단계별로 나눔

1. 한 PR은 한 단계만 바꿈
2. 앞 단계 PR을 병합하고, 그 Application이 병합 커밋을 읽어 `Synced`, `Healthy`가 된 것을 확인
3. 다음 단계 PR을 병합

```sh
argocd app get bot-platform-operators --refresh -o yaml   # status.sync.revisions의 첫 값이 병합 커밋
argocd app wait bot-platform-operators --sync --health
```

### 나눌 수 없을 때: 뒤 단계의 자동 동기화를 끔

한 커밋이 여러 단계를 함께 바꿔야 렌더링이나 검사를 통과하는 경우.

1. 병합 전에 뒤 단계의 자동 동기화를 끔. 상위 Application은 수동이라 다시 켜지지 않음. 이 사이에 상위 Application을 동기화하지 않음

   ```sh
   argocd app set bot-platform-data --sync-policy none
   argocd app set bot-platform-services --sync-policy none
   ```

2. 병합하고 `bot-platform-operators`를 위 명령으로 확인
3. `argocd app sync bot-platform-data` 뒤 `argocd app wait bot-platform-data --sync --health`
4. `argocd app sync bot-platform-services` 뒤 같은 확인
5. `argocd app sync bot-platform`으로 자동 동기화를 되돌림

앞 단계가 실패하면 뒤 단계를 동기화하지 않고 「되돌림」을 따름.

### Temporal 스키마 Job

- 이름에 차트 버전과 리비전만 들어가고 Argo CD에서는 리비전이 늘 1. 차트 버전 그대로 이미지만 바꾸면 같은 이름의 Job을 고쳐야 하는데 쿠버네티스가 `field is immutable`로 거부함
- `values.yaml`의 `temporal.schema.jobAnnotations`로 Argo CD의 `Sync` hook으로 둠. 동기화할 때마다 앞 Job을 지우고(`BeforeHookCreation`) 다시 만듦. 스키마 도구는 이미 적용한 버전을 건너뛰어 다시 돌아도 바뀌는 것이 없음
- Job이 끝나야 동기화가 끝남. 실패하면 `backoffLimit`(100)까지 다시 시도하는 동안 `waiting for completion of hook`으로 남음

2026-12-26에 개인 맥의 kind에서 Argo CD v3.6.7로 확인. 위 Application과 같은 `automated`, `ServerSideApply=true`에 Job 하나와 ConfigMap 하나를 둔 시험용 저장소.

| Job의 표시 | 이미지만 바꾼 커밋의 결과 |
|---|---|
| 없음 | 비교가 `Failed to compare desired state to live state`로 실패. 동기화가 시작되지 않아 같은 Application의 다른 변경도 적용되지 않음 |
| `sync-options: Force=true,Replace=true` | 같음. 비교가 먼저 실패해 옵션이 쓰이지 않음 |
| 위에 `compare-options: ServerSideDiff=false`를 더함 | 같음 |
| `hook: Sync`, `BeforeHookCreation` | 새 이미지의 Job이 끝나고 `Synced`. Argo CD 표시 없이 Helm `post-upgrade`만 붙인 시험용 Job은 `PostSync`로 돎 |

- 차트 1.10은 `schema.jobAnnotations`를 네임스페이스 Job(`bot-platform-temporal-namespace`)에도 붙이고, 따로 정하는 값이 없음
  - Argo CD 표시가 있는 객체는 Helm hook 종류를 무시함([v3.6.7 소스](https://github.com/argoproj/argo-cd/blob/v3.6.7/gitops-engine/pkg/sync/hook/hook.go)). 이 Job은 `post-install,post-upgrade`가 있어도 `PostSync`로 가지 않고 `Sync` 단계에서 스키마 Job, 서버와 함께 시작함
  - 서버가 답하기 전의 시도는 실패하고 `OnFailure`로 다시 함. 네임스페이스가 이미 있으면 조회만 하고 끝남. 서버가 끝내 뜨지 않으면 이 Job도 `backoffLimit`(100)까지 동기화를 붙잡음
  - 지우는 정책은 두 표시를 합침([소스](https://github.com/argoproj/argo-cd/blob/v3.6.7/gitops-engine/pkg/sync/hook/delete_policy.go)). Helm의 `hook-succeeded`가 남아 있어 성공하면 지워짐
  - 직접 `helm`으로 설치할 때는 Helm hook 그대로 서버를 적용한 뒤에 돎
  - 렌더링과 소스로 확인. 이 Job을 Argo CD로 돌려 보지는 못함
- 표시가 없던 Job이 남아 있으면 hook으로 바꾸는 첫 동기화는 그 Job을 지우기만 하고 새로 만들지 않음. 이 표시가 없는 버전을 Argo CD로 배포한 적이 있으면 `kubectl -n bot-platform delete job -l app.kubernetes.io/name=temporal,app.kubernetes.io/component=database`를 먼저 실행

## 되돌림

`targetRevision`을 이전 커밋으로 바꾸고 상위 Application을 동기화. 세 Application이 모두 그 커밋을 읽음. 값 저장소는 `main` 그대로.

```sh
argocd app set bot-platform --source-position 1 -p targetRevision=<이전 커밋 SHA>
argocd app sync bot-platform
```

- 병합 커밋을 되돌리는 PR이 병합되면 매개변수를 지움: `argocd app unset bot-platform --source-position 1 -p targetRevision`
- 세 단계의 대상 커밋이 한 번에 바뀜. 단계를 나눠 되돌리는 순서는 정하지 않았고, 이때 sync wave가 앞 단계를 기다리는지 확인하지 못함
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
- Helm `pre-install` hook인 `bot-platform-s3-sftp-secret`은 동기화마다 새 값이 될 것으로 예상. 읽는 파드는 없음

## 출처

- app of apps와 sync wave: https://argo-cd.readthedocs.io/en/stable/operator-manual/cluster-bootstrapping/
- Application 상태 평가: https://argo-cd.readthedocs.io/en/stable/operator-manual/health/#argocd-app
- 여러 소스의 값 파일: https://argo-cd.readthedocs.io/en/stable/user-guide/multiple_sources/
- Helm hook 처리: https://argo-cd.readthedocs.io/en/stable/user-guide/helm/#helm-hooks
