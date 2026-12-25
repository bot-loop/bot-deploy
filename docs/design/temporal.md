# Temporal 구성

쿠버네티스는 네 서비스를 나눠 띄우고 Compose는 한 프로세스에 모두 띄움. 서버 이미지, shard 수, 네임스페이스, 저장소는 같음. 이슈 #32. 직접 운영하기로 한 이유와 버전 정책은 [ADR-0005](../decisions/0005-temporal-자체-운영.md).

| | 사내 쿠버네티스 | 로컬 쿠버네티스 | Compose(사내·로컬) |
|---|---|---|---|
| frontend, history, matching, worker | 파드 각 3개 | 파드 각 1개 | 컨테이너 1개에 넷 모두 |
| Web UI | 파드 2개 | 파드 1개 | 컨테이너 1개 |
| 스키마 | Job | Job | 일회성 서비스 `temporal-schema` |
| 네임스페이스 | Job | Job | 일회성 서비스 `temporal-namespaces` |
| `temporal-pg` | 3인스턴스, `max_connections` 300 | 1인스턴스, 300 | 1인스턴스, 100 |

- 이미지는 `temporalio/server`와 `temporalio/admin-tools`. 시작할 때 스키마를 함께 만드는 개발용 `auto-setup` 이미지는 `templates/temporal/validate.yaml`이 렌더링에서 거부함
- `numHistoryShards`는 512. 만든 뒤 바꿀 수 없어 `values.schema.json`이 다른 값을 거부함. 서버는 설정과 DB에 기록된 값이 다르면 DB의 값을 씀
- 서버는 Authorizer 없이 뜸. #34가 끝나기 전에는 사내에 배포하지 않음

## 노드 하나를 비울 때

- 다섯 구성요소(네 서비스와 web)마다 PodDisruptionBudget `maxUnavailable: 1`. 노드를 비우거나 노드 그룹을 교체할 때 서비스마다 한 파드씩만 나감
  - `minAvailable`은 쓰지 않음. 로컬은 파드가 하나라 `minAvailable: 1`이면 노드를 비울 수 없음
  - 노드가 갑자기 죽는 것은 PDB가 막지 못함. 그때는 아래 분산이 피해를 서비스당 한 파드로 줄임
- 노드 분산은 `kubernetes.io/hostname` 기준 `maxSkew: 1`, `DoNotSchedule`. 노드가 셋이면 서비스마다 한 노드에 하나씩 뜸
- `nodeTaintsPolicy: Honor`로 파드가 갈 수 없는 노드를 계산에서 뺌. 비운 노드에 자동으로 붙는 `unschedulable` 테인트도 여기에 들어감. 기본값 `Ignore`면 그 노드를 파드 0개로 세어, 내보낸 파드가 남은 노드에 뜨지 못함
  - 대가: 노드를 되돌린 뒤에도 파드 둘이 한 노드에 남음. 점검이 끝나면 `kubectl -n bot-platform rollout restart deployment -l app.kubernetes.io/name=temporal`로 다시 나눔

### 노드 비우기 측정

`tests/temporal.sh kind`가 PR마다 CI에서 잼. 워커 노드 하나를 `kubectl drain`으로 비우는 동안 쉬지 않는 워크플로 넷과 1초마다 새로 시작하는 짧은 워크플로를 돌리고 흐름마다 완료 사이의 가장 긴 공백을 잼. 공백이나 새 워크플로의 지연이 60초를 넘거나 끝나지 않은 실행이 하나라도 있으면 테스트가 실패함.

2026-12-25의 [실행](https://github.com/bot-loop/bot-deploy/actions/runs/51713108612). 쉬지 않는 워크플로 칸은 넷 가운데 가장 긴 값.

| 비운 노드 | 비우는 데 | 쉬지 않는 워크플로의 공백 | 새 워크플로의 완료 사이 공백 | 새 워크플로의 가장 긴 지연 | 다시 보낸 시작 요청 |
|---|---|---|---|---|---|
| `temporal-pg` 대기 서버가 있는 노드 | 4.0초 | 11.5초 | 4.0초 | 3.1초 | 0번 |
| `temporal-pg` 주 서버가 있는 노드 | 23.8초 | 18.6초 | 17.9초 | 17.0초 | 3번 |

- 시작한 새 워크플로 167건이 모두 끝남. 앞선 실행 둘([1](https://github.com/bot-loop/bot-deploy/actions/runs/51708365540), [2](https://github.com/bot-loop/bot-deploy/actions/runs/51710522570))의 가장 긴 공백은 대기 노드 13.3초와 5.7초, 주 노드 24.4초
- 주 서버가 있는 노드를 비우면 CNPG가 주 서버를 옮기는 동안 Temporal도 쓰지 못함. 진행하던 워크플로는 저절로 이어지지만 새 시작 요청은 SDK의 제한 시간 10초를 넘겨 `context deadline exceeded`로 실패할 수 있음. 위 두 번째 실행에서 7건이 실패함
  - 부르는 쪽은 정한 워크플로 ID와 `REJECT_DUPLICATE`로 다시 보내야 함. 앞 요청이 이미 시작했으면 같은 실행을 돌려받음. 시험 클라이언트가 이 방식임
- 조건: GitHub Actions 러너의 kind, 쿠버네티스 1.37.0, 워커 3대, 사내 레플리카 수에 자원과 디스크만 줄임. 실제 부하와 사내 스토리지에서는 달라짐
- 서비스마다 파드 둘을 잇달아 축출하면 두 번째는 PDB가 거부하는 것도 같은 테스트가 확인

## 자원

사내 값은 [값 계약](tasks/dp-values.md)의 표. web, admin-tools, 스키마와 네임스페이스 Job은 두 대상이 같아 `charts/bot-platform/values.yaml`에 둠.

- 모든 컨테이너에 CPU·메모리 요청과 메모리 상한이 있음. 없으면 `tests/temporal.sh`가 실패함
- 쿠버네티스에는 CPU 상한을 두지 않음. 다른 구성요소와 같은 [값 계약](tasks/dp-values.md)의 규칙. 상한에 걸린 파드는 노드의 CPU가 남아도 느려짐
- 요청량은 부하로 잰 값이 아닌 [인프라 산정](infra-sizing.md)의 추정. 사내 서버에서 부하 테스트를 돌린 뒤 고침

## DB 연결

Temporal은 [연결 풀](postgres.md#연결-풀)을 거치지 않고 `temporal-pg`에 바로 붙음. 파드마다 두 저장소에 따로 풀을 엶.

| | 파드 | 파드당 연결(기록 + 조회) | 최대 | `max_connections` |
|---|---|---|---|---|
| 사내 쿠버네티스 | 12 | 10 + 5 | 180 | 300 |
| 사내, 배포하는 동안(서비스마다 하나씩 더) | 16 | 10 + 5 | 240 | 300 |
| Compose | 네 서비스를 한 프로세스에 | 서비스마다 10 + 10 | 80 | 100 |

- 상한이 없으면 부하가 커질 때 연결을 다 써서 `too many clients already`가 남([Temporal 구성 시제품](tasks/dp-compose.md#temporal))
- 남는 60개는 스키마 작업, 관리 접속, 지표 수집, 백업의 몫. `tests/temporal.sh`가 레플리카 수나 상한을 바꿔도 20개 넘게 남는지 계산함
- 이미 떠 있는 클러스터에서 `max_connections`를 바꾸면 CNPG가 인스턴스를 차례로 재시작함
- 10과 5는 계산값. 사내 부하에서 커넥션 대기가 보이면 `loadtest/temporal/persistence/`로 다시 정함

## 네임스페이스

| 네임스페이스 | 닫힌 실행 보관 | 쓰는 곳 |
|---|---|---|
| `bot-runtime` | 30일 | 봇 런타임 |
| `ontology` | 30일 | 온톨로지 서비스 |

- 배포할 때마다 작업이 돌지만 없는 네임스페이스만 만들고 있는 것은 그대로 둠. 손으로 바꾼 보관 기간이 배포로 되돌아가지 않음
- 보관 기간을 바꾸려면 `values.yaml`과 `compose/data.yaml`을 함께 고친 뒤 `temporal operator namespace update -n <이름> --retention <기간>`을 직접 실행함. 줄이면 지난 실행은 다시 볼 수 없음
- 더할 때도 두 파일을 함께 고침. 목록이 다르면 `tests/temporal.sh`가 실패함

## Web UI

사내 SSO를 아직 붙이지 않아 바깥에서 들어오는 길을 모두 닫음.

- 쿠버네티스는 `web.ingress.enabled: true`와 `ClusterIP` 밖의 Service를 스키마가 거부하고 NetworkPolicy도 UI의 8080을 열지 않음. Compose는 포트를 내지 않고 프록시 경로도 없음
- 볼 일이 있으면 `kubectl port-forward`를 씀. 클러스터 권한이 있는 사람만 가능함
- SSO를 붙이려면 필요한 것
  - UI에서 IdP로 나가는 경로. UI는 시작할 때 IdP의 설정을 읽지 못하면 종료하므로 경로보다 먼저 켤 수 없음(ui 2.61.0 소스 확인)
  - 사람이 쓰는 화면의 인바운드 경로. 지금 있는 것은 웹훅 전용([웹훅 인바운드](ingress.md))
  - Authorizer(#34). UI 로그인만으로는 frontend에 바로 붙는 접속을 막지 못함

## 확인하지 못한 것

- 사내 클러스터의 노드 비우기와 노드 그룹 교체. 위 측정은 kind 한 대 안의 노드 넷
- 실제 부하에서 연결 상한과 자원 요청이 맞는지
- 사내 SSO 로그인
