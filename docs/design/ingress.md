# 웹훅 인바운드

- 이슈: #11. 근거: ADR-0006 「네트워크」
- 바깥에서 들어오는 요청은 GitHub과 Jira의 웹훅뿐. Slack은 관문이 바깥으로 여는 Socket Mode라 경로를 두지 않음

## 구조

```text
쿠버네티스  GitHub·Jira ─▶ (사내 앞단) ─▶ 인그레스 컨트롤러(TLS 종료) ─▶ edge-proxy:8080 ─▶ gateway:8080
Compose     GitHub·Jira ─▶ (사내 앞단) ─▶ proxy:8443(TLS 종료) ─▶ gateway:8080
```

- 검사는 두 대상 모두 같은 Envoy 이미지와 같은 스크립트(`templates/ingress/_edge-proxy.sh.tpl`)가 함. 본문 크기, 발신 IP, 속도 제한은 `Ingress` 표준에 없고 컨트롤러마다 주석이 다름. 사내 컨트롤러의 종류를 모르는 채로 주석에 맡기면 적용되지 않아도 드러나지 않음
- `Ingress`에는 호스트 하나와 `pathType: Exact` 경로 둘만 적음

## 검사

| 순서 | 검사 | 값 | 어길 때 |
|---|---|---|---|
| 1 | 호스트, 경로, 메서드 | `ingress.hosts.webhook`, `POST /webhooks/github`와 `POST /webhooks/jira`. 글자가 같아야 함 | 403 |
| 2 | 경로마다 다른 발신 IP 목록 | `ingress.allow.github`, `ingress.allow.jira` | 403 |
| 3 | 경로마다 따로 세는 요청 속도 | 프록시 하나에 초당 50건, 순간 200건 | 429 |
| 4 | 본문 크기 | 2MiB | 413 |

- 경로에 발신 IP 목록을 적지 않으면 거부가 기본값. 새 경로를 더하면서 목록을 빠뜨려도 열리지 않음
- 목록 밖에서 온 요청은 속도 제한량을 쓰지 않고, 본문도 버퍼에 담지 않음
- 관문이 없거나 10초 안에 답하지 않으면 5xx. 받지 못한 웹훅에 2xx를 돌려주지 않음
- GitHub은 실패한 delivery를 [스스로 다시 보내지 않음](https://docs.github.com/en/webhooks/using-webhooks/handling-failed-webhook-deliveries). 413과 429를 받은 delivery는 GitHub의 전송 기록에서 다시 보냄
- 속도와 크기는 추정값. GitHub의 상한은 [25MB](https://docs.github.com/en/webhooks/webhook-events-and-payloads#payload-cap)지만 PR과 댓글 이벤트는 본문 길이 제한이 있어 2MiB 안에 들어올 것으로 봄. 관문 부하 테스트(bot-runtime#12) 뒤에 다시 정함
- 서명 검증은 관문이 함. GitHub 사용자는 누구나 GitHub 주소에서 이 주소로 웹훅을 보낼 수 있으므로 IP 검사로 서명 검증을 대신할 수 없음

## 발신 IP

- `X-Forwarded-For`는 연결한 주소가 `ingress.trustedProxies`(`WEBHOOK_TRUSTED_PROXIES`)에 있을 때만 읽음. 오른쪽부터 보면서 목록에 없는 첫 주소가 발신 IP. 그 왼쪽은 보낸 쪽이 적은 값이라 쓰지 않음
- 다른 곳에서 온 연결은 헤더를 무시하고 연결 주소로 판정
- 회사가 채우는 값

| 키 | 넣을 주소 |
|---|---|
| `ingress.trustedProxies` | 인그레스 컨트롤러 파드와 그 앞 장비의 CIDR. 범위가 넓으면 그 안의 다른 파드가 발신 IP를 꾸밀 수 있음 |
| `WEBHOOK_TRUSTED_PROXIES` | 서버 앞 장비의 CIDR. 앞에 아무것도 없으면 서버 자신의 주소. Docker 네트워크의 게이트웨이 주소는 넣지 않음 |
| `ingress.allow.jira`, `WEBHOOK_JIRA_ALLOW` | Jira 서버의 주소. Jira Cloud면 [공개된 대역](https://support.atlassian.com/organization-administration/docs/ip-addresses-and-domains-for-atlassian-cloud-products/) |

- 앞단이 `X-Forwarded-For`를 붙이지 않거나 주소를 바꿔(SNAT) 넘기면 웹훅이 모두 403. 접근 로그의 `client`와 `peer`로 확인. 쿠버네티스에서는 컨트롤러 Service의 `externalTrafficPolicy: Local`이 필요할 수 있음
- GitHub 대역은 [`/meta`](https://docs.github.com/en/rest/meta/meta)의 `hooks`. 두 곳(`values.yaml`, `compose/proxy.yaml`)에 있고 `tests/ingress.sh`가 대조. 대역이 바뀌면 새 주소의 웹훅이 403이 되므로 `webhook-ranges` 워크플로가 매일 `tests/ingress.sh github-ranges`로 비교

## 인증서

- Secret `edge-tls`. 쿠버네티스는 `tls.clusterIssuer`가 발급하고 `Ingress`가 읽음
- Compose는 `compose/proxy/cert.sh`가 `certs.sh`의 CA로 서명. 회사가 준 인증서를 쓰면 `<비밀값 폴더>/edge-tls/tls.crt`와 `tls.key`에 두고 `check`만 씀

```sh
compose/proxy/cert.sh issue out/secrets webhook.localhost   # 남은 기간이 30일 미만이면 다시 발급
compose/proxy/cert.sh check out/secrets webhook.localhost   # 도메인, 키 짝, 14일 안 만료
```

- 인증서를 바꾼 뒤에는 `up -d --force-recreate proxy`. 서버에서는 파일 소유자가 바뀐 뒤라 `issue`를 root로 실행
- GitHub은 웹훅을 보낼 때 인증서를 검증함. 사내 CA로 서명한 인증서를 쓰면 앞단 장비가 공인 인증서로 TLS를 종료해야 함

## 쿠버네티스

- `edge-proxy`는 서비스 단계(`tags.services`). 사내는 레플리카 2, 로컬은 1
- NetworkPolicy가 프록시 파드에서 나가는 연결을 관문과 DNS로 제한. 프록시가 뚫려도 다른 구성요소에 바로 닿지 못함
- 컨트롤러에도 본문 상한이 있으면 더 작은 쪽이 적용됨
- 관문 차트가 맞출 것: Service 이름 `gateway`, 포트 8080, 파드 라벨 `app.kubernetes.io/name: gateway`와 `app.kubernetes.io/instance: <릴리스>`. Compose는 서비스 이름 `gateway`, 네트워크 `app`

## 로컬

- 웹훅을 받지 않음. `Ingress`는 컨트롤러가 없어 동작하지 않고, 프록시의 허용 목록과 신뢰하는 앞단은 `127.0.0.1/32`
- 기록한 delivery를 재생하는 도구(bot-runtime#10의 `tools/replay`)가 관문으로 바로 보냄

## 남는 위험

- 본문을 다 받은 뒤 넘기므로 느리게 보내는 큰 요청이 겹치면 메모리 상한 256MiB를 넘을 수 있음. 허용된 주소에서만 가능하고 요청 하나는 10초 뒤 끊김
- 속도 제한은 프록시마다 따로 셈. 레플리카가 2면 전체 상한도 두 배

## 확인 못 한 것

- 사내에서 GitHub ping 성공, 실제 Jira의 발신 주소
- 인그레스 컨트롤러를 거친 요청. 테스트는 컨트롤러 자리에서 `X-Forwarded-For`를 붙여 보냄
