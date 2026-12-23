#!/usr/bin/env bash
# OTel Collector와 Langfuse의 구성 검사. 컨테이너, 클러스터, 외부 네트워크를 쓰지 않음
# 실제로 띄우는 검사는 tests/obs-collector.sh와 tests/obs-live.sh. 설명은 docs/design/obs.md
set -uo pipefail
cd "$(dirname "$0")/.." || exit

for tool in helm yq python3 node docker openssl; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
docker compose version >/dev/null 2>&1 || { echo "docker compose 없음" >&2; exit 2; }
while read -r name version; do
  [ -f "charts/bot-platform/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build charts/bot-platform 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' charts/bot-platform/Chart.yaml)

PYTHONUTF8=1 python3 - <<'PY'
import copy
import functools
import http.server
import json
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

CHART = "charts/bot-platform"
TARGETS = {
    "company": (["-f", "values-company.yaml", "-f", "tests/fixtures/values/company-site.yaml"],
                ["--env-file", "env/company.env", "--env-file", "tests/fixtures/compose/company-site.env"]),
    "local": (["-f", "values-local.yaml"], ["--env-file", "env/local.env"]),
}
DIGEST = "sha256:" + "a" * 64
MIN_LANGFUSE = (3, 167, 0)
QUEUE = "file_storage/queue"


def check(ok, message):
    if not ok:
        raise AssertionError(message)


def run(args, **kwargs):
    return subprocess.run(args, capture_output=True, text=True, **kwargs)


def yaml_docs(text):
    out = run(["yq", "-o=json", "-I0", "."], input=text)
    check(out.returncode == 0, out.stderr)
    return [d for d in map(json.loads, out.stdout.splitlines()) if d is not None]


def load(path):
    with open(path, encoding="utf-8") as f:
        return yaml_docs(f.read())[0]


def helm(*args):
    return run(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *args])


@functools.lru_cache(maxsize=None)
def render(target):
    out = helm(*TARGETS[target][0])
    check(out.returncode == 0, out.stderr)
    return {f"{d['kind']}/{d['metadata']['name']}": d for d in yaml_docs(out.stdout)}


@functools.lru_cache(maxsize=None)
def compose(target):
    env = {k: os.environ[k] for k in ("PATH", "HOME")}
    out = run(["docker", "compose", *TARGETS[target][1], "-f", "compose/compose.yaml", "config", "--format", "json"], env=env)
    check(out.returncode == 0, out.stderr)
    return json.loads(out.stdout)["services"]


def rejects(wanted, *args):
    out = helm(*args)
    check(out.returncode != 0, f"렌더링이 성공함: {args}")
    check(wanted in out.stderr, f"stderr에 없음: {wanted}\n{out.stderr}")


def each_target(test):
    @functools.wraps(test)
    def wrapped():
        for target in TARGETS:
            try:
                test(target)
            except AssertionError as e:
                raise AssertionError(f"{target}: {e}") from None
    return wrapped


# --- Collector

def pod(target):
    return render(target)["StatefulSet/bot-platform-otel-collector"]["spec"]["template"]["spec"]


def helm_collector(target):
    """파드가 실제로 읽는 설정"""
    spec = pod(target)
    config = next(v["configMap"] for v in spec["volumes"] if "configMap" in v)
    mount = next(m for m in spec["containers"][0]["volumeMounts"]
                 if m["name"] == next(v["name"] for v in spec["volumes"] if "configMap" in v))
    item = config["items"][0]
    check(spec["containers"][0]["args"] == [f"--config={mount['mountPath']}/{item['path']}"], "설정 파일 경로가 다름")
    return yaml_docs(render(target)[f"ConfigMap/{config['name']}"]["data"][item["key"]])[0]


def compose_collector():
    return load("compose/obs/otel-collector.yaml")


def is_loopback(endpoint):
    return re.match(r"(http://)?127\.0\.0\.1:\d+$", endpoint) is not None


def pipelines(config, *, outside):
    """파드 밖에서 받는 파이프라인이나 그 뒤 프로세스 안의 파이프라인"""
    def from_outside(pipeline):
        return any(not is_loopback(config["receivers"][r]["protocols"]["http"]["endpoint"])
                   for r in pipeline["receivers"] if r in config["receivers"])
    found = [(n, p) for n, p in config["service"]["pipelines"].items() if from_outside(p) == outside]
    check(found, "파이프라인이 없음")
    return found


@each_target
def memory_limiter_is_first(target):
    for config in (helm_collector(target), compose_collector()):
        for name, pipeline in pipelines(config, outside=True):
            check(pipeline["processors"][0] == "memory_limiter", f"{name}의 첫 프로세서: {pipeline['processors'][0]}")
        limiter = config["processors"]["memory_limiter"]
        check(0 < limiter["limit_percentage"] < 100, "메모리 상한이 없음")


def redaction_covers_every_place(config):
    """resource 새로 만들기, 속성으로 옮기기, 가리기, 되돌리기가 이 순서로 있고 뒤에 다른 프로세서가 없음
    자리마다 실제로 가려지는지는 tests/obs-collector.sh가 봄"""
    for name, pipeline in pipelines(config, outside=True):
        check(pipeline["processors"][-4:] == ["groupbyattrs", "transform/expose", "redaction", "transform/restore"],
              f"{name}의 프로세서 순서: {pipeline['processors']}")
    redaction = config["processors"]["redaction"]
    check(redaction["redact_all_types"] is True, "문자열이 아닌 속성을 검사하지 않음")
    skipped = {"ignored_keys", "ignored_key_patterns", "allowed_values"} & set(redaction)
    check(not skipped, f"가리지 않고 넘기는 예외: {sorted(skipped)}")
    for step in ("expose", "restore"):
        check(config["processors"][f"transform/{step}"]["error_mode"] == "propagate",
              f"transform/{step}이 실패해도 가리지 않은 값을 보냄")


@each_target
def every_pipeline_redacts(target):
    redaction_covers_every_place(helm_collector(target))
    redaction_covers_every_place(compose_collector())


def persistent_queue(config):
    """받은 것이 모두 디스크 큐를 거치는지 보고 큐 폴더를 돌려줌"""
    folders = set()
    for name, pipeline in pipelines(config, outside=True):
        # batch 프로세서는 메모리에 쌓은 것을 받은 것으로 답해 재시작 때 잃음
        check(not any(p.split("/")[0] == "batch" for p in pipeline["processors"]), f"{name}에 batch 프로세서")
        for exporter in pipeline["exporters"]:
            settings = config["exporters"][exporter]
            storage = settings.get("sending_queue", {}).get("storage")
            check(storage in config["extensions"] and storage in config["service"]["extensions"],
                  f"{exporter}의 큐가 디스크에 없음: {storage}")
            check(settings["sending_queue"].get("enabled", True), f"{exporter}의 큐가 꺼져 있음")
            retry = settings["retry_on_failure"]
            check(retry.get("enabled", True), f"{exporter}의 재시도가 꺼져 한 번 실패하면 큐에서 지움")
            check(retry["max_elapsed_time"] == "0s", f"{exporter}가 재시도를 포기함")
            check(config["extensions"][storage].get("fsync"), "전원이 끊기면 받은 trace가 디스크에 없을 수 있음")
            folders.add(config["extensions"][storage]["directory"])
    return folders


@each_target
def queue_keeps_what_langfuse_rejects_for_now(target):
    """큐 뒤에서는 메모리에 쌓지 않고, Langfuse의 5xx, 401, 403을 큐가 재시도하는 오류로 바꾸는지 봄"""
    for config in (helm_collector(target), compose_collector()):
        entries = {r["protocols"]["http"]["endpoint"] for r in config["receivers"].values()}
        for name, pipeline in pipelines(config, outside=True):
            for exporter in pipeline["exporters"]:
                endpoint = config["exporters"][exporter]["endpoint"]
                check(is_loopback(endpoint) and endpoint.removeprefix("http://") in entries, f"{name}이 바로 밖으로 보냄")
        for name, pipeline in pipelines(config, outside=False):
            check(not pipeline.get("processors"), f"큐 뒤 {name}에 프로세서")
            for exporter in pipeline["exporters"]:
                settings = {**config["exporters"], **config["connectors"]}[exporter]
                check(settings["sending_queue"]["enabled"] is False, f"{exporter}가 메모리 큐에 넣고 받은 것으로 답함")
                if exporter in config["exporters"]:
                    check(all(r.startswith("failover/") for r in pipeline["receivers"]), f"{name}이 failover를 거치지 않음")
                    check(settings["retry_on_failure"]["enabled"] is False, f"{exporter}가 큐의 제한 시간보다 오래 재시도")
                else:
                    codes = settings["condition"]["error"]["contains"]
                    wanted = {"HTTP Status Code 5", "HTTP Status Code 401", "HTTP Status Code 403"}
                    check(wanted <= set(codes), f"{exporter}가 재시도할 응답: {codes}")


def mounted(folder, mounts):
    found = [m for m in mounts if folder == m[0] or folder.startswith(m[0].rstrip("/") + "/")]
    check(found, f"볼륨이 아닌 폴더: {folder}")
    return max(found, key=lambda m: len(m[0]))[1]


@each_target
def helm_queue_survives_pod_replacement(target):
    # Deployment의 파드는 볼륨을 이어받지 못하므로 StatefulSet의 파드별 볼륨이어야 함
    check("Deployment/bot-platform-otel-collector" not in render(target), "Deployment로 배포됨")
    stateful = render(target)["StatefulSet/bot-platform-otel-collector"]["spec"]
    claims = {c["metadata"]["name"] for c in stateful.get("volumeClaimTemplates") or []}
    mounts = [(m["mountPath"], m["name"]) for m in pod(target)["containers"][0]["volumeMounts"]]
    for folder in persistent_queue(helm_collector(target)):
        check(mounted(folder, mounts) in claims, f"{folder}가 PVC가 아님")
    policy = stateful.get("persistentVolumeClaimRetentionPolicy", {})
    check(set(policy.values()) <= {"Retain"}, f"파드를 줄이거나 지우면 큐도 지움: {policy}")


@each_target
def compose_queue_survives_recreation(target):
    service = compose(target)["otel-collector"]
    mounts = [(v["target"], v) for v in service["volumes"]] + [(t, None) for t in service.get("tmpfs") or []]
    for folder in persistent_queue(compose_collector()):
        volume = mounted(folder, mounts)
        check(volume and volume["type"] in ("volume", "bind") and volume.get("source"), f"{folder}가 이름 있는 볼륨이 아님")
    check(set(service["depends_on"]) == {"otel-probe", "secrets-owner"}, "Langfuse가 없으면 Collector가 뜨지 않음")


def queue_fits_volume():
    claim = render("company")["StatefulSet/bot-platform-otel-collector"]["spec"]["volumeClaimTemplates"][0]
    size = claim["spec"]["resources"]["requests"]["storage"]
    check(size.endswith("Gi"), size)
    queue = helm_collector("company")["exporters"]["otlp_http/queue"]["sending_queue"]
    check(queue["sizer"] == "bytes", "큐 상한이 바이트가 아님")
    # 지운 항목의 자리가 파일에 남으므로 절반까지만 씀
    check(queue["queue_size"] * 2 <= int(size[:-2]) * 1024 ** 3, f"큐 상한 {queue['queue_size']}, 볼륨 {size}")


@each_target
def collector_config_is_same_in_compose(target):
    check(helm_collector(target) == compose_collector(), "values.yaml의 alternateConfig와 compose/obs/otel-collector.yaml이 다름")


def schema_rejects_unsafe_collector():
    where = "at '/otel-collector/"
    traces = "alternateConfig.service.pipelines.traces.processors"
    rejects(where + "mode'", "--set", "otel-collector.mode=deployment")
    rejects(where + "statefulset/volumeClaimTemplates'", "--set-json", "otel-collector.statefulset.volumeClaimTemplates=[]")
    exporters = "otel-collector.alternateConfig.exporters.otlp_http"
    rejects(where + "alternateConfig/exporters/otlp_http~1queue/sending_queue/storage'",
            "--set", f"{exporters}/queue.sending_queue.storage=null")
    rejects(where + "alternateConfig/exporters/otlp_http~1queue/sending_queue/enabled'",
            "--set", f"{exporters}/queue.sending_queue.enabled=false")
    rejects(where + "alternateConfig/exporters/otlp_http~1queue/retry_on_failure/enabled'",
            "--set", f"{exporters}/queue.retry_on_failure.enabled=false")
    rejects(where + "alternateConfig/exporters/otlp_http~1queue/retry_on_failure/max_elapsed_time'",
            "--set", f"{exporters}/queue.retry_on_failure.max_elapsed_time=5m")
    rejects(where + "alternateConfig/exporters/otlp_http~1langfuse/sending_queue/enabled'",
            "--set", f"{exporters}/langfuse.sending_queue.enabled=true")
    rejects(where + "alternateConfig/service/pipelines/traces/processors/0'",
            "--set-json", f'otel-collector.{traces}=["redaction","memory_limiter"]')


def endpoint_comes_from_values():
    out = helm("-f", "values-local.yaml", "--set",
               "otel-collector.alternateConfig.exporters.otlp_http/langfuse.endpoint=https://trace.example.com/otel")
    check(out.returncode == 0, out.stderr)
    check("endpoint: https://trace.example.com/otel" in out.stdout, "내보낼 곳이 바뀌지 않음")


PEM = "\n".join(["-----BEGIN PRIVATE KEY-----", "a1" * 32, "a1" * 32, "a1+/" * 5 + "==", "-----END PRIVATE KEY-----"])
# Collector는 RE2, 여기는 Python. 쓰는 문법이 겹치는 범위라 결과가 같음. 실제 Collector의 결과는 tests/obs-collector.sh와 tests/obs-live.sh
MASKED = {
    "휴대전화": ["010-1234-5678", "01012345678", "010 1234 5678", "010.1234.5678", "010)1234-5678", "+82 10-1234-5678",
             "+82-10-1234-5678", "821012345678", "번호는01012345678입니다", r'{"t":"a\n010-1234-5678"}', r"a\u000a01012345678",
             "tel_01012345678_x"],
    "유선전화": ["02-123-4567", "031)123-4567", "070-1234-5678", "+82-2-123-4567"],
    "주민등록번호": ["900101-1234567", "9001011234567", "000101-3123456"],
    "이메일": ["hong.gildong@example.co.kr", r"\nfoo@example.com"],
    "카드번호": ["4111-1111-1111-1111", "4111111111111111", "5500 0000 0000 0004", "340000000000009"],
    "키와 토큰": ["sk-" + "a1" * 12, "ghp_" + "a1" * 15, "github_pat_" + "a1" * 15, "glpat-" + "a1" * 10,
              "xoxb-" + "a1" * 8, "AKIA" + "A1" * 8, "AIza" + "a1" * 17, "Bearer " + "a1" * 6, "eyJhbGciOi.eyJzdWIi.c2ln"],
    # 줄바꿈이 있는 원문, JSON 문자열 안에서 \n으로 적힌 것, 끝이 잘린 것
    "PEM 개인 키": [PEM, json.dumps({"key": PEM}), json.dumps({"key": PEM.replace(" PRIVATE", " RSA PRIVATE")}),
                PEM.split("-----END")[0]],
}
# 가린 뒤에 하나라도 남으면 안 되는 조각. a1, A1은 키와 토큰 표본의 본문이고 KEY는 PEM의 첫 줄과 끝 줄
LEFTOVER = r"\d{4}|gildong|foo|[aA]1|eyJ|c2ln|KEY"
KEPT = ["1766450123456789012", "1766450123456", "0.0234567891", "2026-12-23T05:46:30.123Z", "192.168.0.1", "v1.2.3",
        "PROJ-1", "a01012345678b9f0a01012345678b9f0", "task-implementation-of-something-long", "review-bot", "1234567890",
        "github.com/bot-loop/bot-deploy"]
# 값의 형식과 상관없이 이름만으로 값 전체를 가리는 속성
MASKED_NAMES = ["password", "db.password", "DB_PASSWORD", "passwd", "secret", "client_secret", "clientSecret",
                "api_key", "api-key", "x-api-key", "openai.apiKey", "authorization", "http.request.header.authorization",
                "Proxy-Authorization", "credential", "aws.credentials", "access_token", "accessToken", "refresh-token"]
KEPT_NAMES = ["gen_ai.usage.input_tokens", "gen_ai.usage.output_tokens", "gen_ai.request.max_tokens", "gen_ai.request.model",
              "langfuse.observation.input", "langfuse.session.id", "service.name", "author", "redact.name", "redact.status",
              "redact.version", "redact.keys"]


def mask(text, without=""):
    """without가 들어 있는 규칙은 빼고 가림"""
    patterns = compose_collector()["processors"]["redaction"]["blocked_values"]
    if without:
        check(any(without in p for p in patterns), f"규칙이 없음: {without}")
        patterns = [p for p in patterns if without not in p]
    for pattern in patterns:
        text = re.sub(pattern, "****", text, flags=re.ASCII)
    return text


def name_is_masked(name):
    patterns = compose_collector()["processors"]["redaction"].get("blocked_key_patterns", [])
    return any(re.search(p, name, flags=re.ASCII) for p in patterns)


def mask_named(node):
    """OTLP JSON에서 이름이 걸리는 속성의 값을 통째로 가림"""
    if isinstance(node, list):
        return [mask_named(n) for n in node]
    if not isinstance(node, dict):
        return node
    if set(node) == {"key", "value"} and name_is_masked(node["key"]):
        return {"key": node["key"], "value": {"stringValue": "****"}}
    return {k: mask_named(v) for k, v in node.items()}


def redaction_masks_sensitive_names():
    missed = [n for n in MASKED_NAMES if not name_is_masked(n)]
    check(not missed, f"가리지 않는 이름: {missed}")
    hidden = [n for n in KEPT_NAMES if name_is_masked(n)]
    check(not hidden, f"가려지는 정상 이름: {hidden}")


def redaction_patterns_mask_personal_data():
    for kind, samples in MASKED.items():
        for sample in samples:
            check(re.search(LEFTOVER, sample), f"{kind}: 가려지지 않아도 알 수 없는 표본: {sample}")
            left = mask(sample)
            check("****" in left and not re.search(LEFTOVER, left), f"{kind}: {sample} -> {left}")


def redaction_patterns_keep_ordinary_values():
    changed = [v for v in KEPT if mask(v) != v]
    check(not changed, f"가려진 정상 값: {changed}")


# --- Langfuse

def version_of(tag):
    found = re.match(r"(\d+)\.(\d+)\.(\d+)(@|$)", tag)
    check(found, f"버전 형식이 아님: {tag}")
    return tuple(map(int, found.groups()[:3]))


def langfuse_images_are_patched():
    found = {i["name"]: i["tag"] for i in load("versions.yaml")["images"] if i["name"].startswith("langfuse")}
    check(set(found) == {"langfuse", "langfuse-worker"}, f"Langfuse 이미지: {sorted(found)}")
    values = load(f"{CHART}/values.yaml")["langfuse"]["langfuse"]
    images = [s["image"] for target in TARGETS for s in compose(target).values() if "langfuse/langfuse" in s["image"]]
    check(images, "Compose에 Langfuse가 없음")
    for tag in [*found.values(), *(values[n]["image"]["tag"] for n in ("web", "worker")),
                *(i.split(":", 1)[1] for i in images)]:
        check(version_of(tag) >= MIN_LANGFUSE, f"3.167.0 미만: {tag}")


def template_rejects_old_langfuse():
    for name in ("web", "worker"):
        path = f"langfuse.langfuse.{name}.image.tag"
        for tag in ("3.166.9", "2.95.0", "3.167.0-rc.1"):
            rejects(f"bot-platform: {path}", "--set-string", f"{path}={tag}@{DIGEST}")
        out = helm("--set-string", f"{path}=3.167.0@{DIGEST}")
        check(out.returncode == 0, out.stderr)


def container_env(target, resource):
    docs = render(target)
    container = docs[resource]["spec"]["template"]["spec"]["containers"][0]

    def value(entry):
        source = entry.get("valueFrom", {})
        if "configMapKeyRef" in source:
            ref = source["configMapKeyRef"]
            return docs[f"ConfigMap/{ref['name']}"]["data"][ref["key"]]
        return "" if source else entry["value"]

    return {e["name"]: value(e) for e in container["env"]}


@each_target
def compose_env_matches_helm(target):
    # 환경마다 다른 값과 시작 스크립트가 채우는 값
    differs = {"NEXTAUTH_URL", "AUTH_CUSTOM_ISSUER", "AUTH_DISABLE_USERNAME_PASSWORD"}
    numbers = {"LANGFUSE_S3_MEDIA_UPLOAD_MAX_CONTENT_LENGTH"}
    for service, resource in (("langfuse-web", "bot-platform-langfuse-web"), ("langfuse-worker", "bot-platform-langfuse-worker"),
                              ("obs-daily", "bot-platform-obs-daily")):
        wanted = container_env(target, f"Deployment/{resource}")
        # docker compose config는 $를 $$로 적음
        got = {k: v.replace("$$", "$") for k, v in compose(target)[service]["environment"].items()}
        check(set(wanted) == set(got), f"{service}: 한쪽에만 있는 환경 변수 {sorted(set(wanted) ^ set(got))}")
        wrong = [k for k in wanted if k not in differs and wanted[k] != got[k]
                 and not (k in numbers and float(wanted[k]) == float(got[k]))]
        check(not wrong, f"{service}: 값이 다른 환경 변수 {wrong}")


@each_target
def worker_waits_for_clickhouse(target):
    # 1초에 한 번 써 보므로 횟수가 곧 기다리는 초
    env = container_env(target, "Deployment/bot-platform-langfuse-worker")
    check(int(env.get("LANGFUSE_INGESTION_CLICKHOUSE_MAX_ATTEMPTS", 3)) >= 600, "ClickHouse가 10분 안에 돌아와도 trace를 버림")


@each_target
def migration_is_not_killed_by_liveness(target):
    # 마이그레이션 중에는 포트가 열리지 않음. startupProbe가 통과하기 전에는 liveness가 돌지 않음
    web = render(target)["Deployment/bot-platform-langfuse-web"]["spec"]["template"]["spec"]["containers"][0]
    probe = web.get("startupProbe")
    check(probe, "startupProbe가 없어 마이그레이션 도중에 파드를 죽임")
    check(probe["periodSeconds"] * probe["failureThreshold"] >= 900, f"기다리는 시간이 짧음: {probe}")


@each_target
def login_is_sso_only(target):
    env = container_env(target, "Deployment/bot-platform-langfuse-web")
    check(env["AUTH_DISABLE_USERNAME_PASSWORD"] == "true", "비밀번호 로그인이 열려 있음")
    check(env["LANGFUSE_DEFAULT_ORG_ROLE"] == "VIEWER", "SSO 사용자의 기본 역할이 읽기가 아님")
    with open("compose/obs/langfuse.sh", encoding="utf-8") as f:
        check("export AUTH_DISABLE_USERNAME_PASSWORD=true" in f.read(), "Compose에서 비밀번호 로그인이 열려 있음")


def retention_is_same_everywhere():
    for target, days in (("company", "90"), ("local", "7")):
        docs = render(target)
        daily = container_env(target, "Deployment/bot-platform-obs-daily")
        hook = docs["Job/bot-platform-bucket-hook"]["spec"]["template"]["spec"]["containers"][0]["command"][2]
        ttl = re.findall(r"-locationPrefix=/buckets/(\S+)/ -ttl=(\S+) ", hook)
        check(daily["RETENTION_DAYS"] == days, f"{target}: ClickHouse 보관 {daily['RETENTION_DAYS']}일")
        check(ttl == [("langfuse-events", f"{days}d")], f"{target}: 버킷 ttl {ttl}")
        for service in ("obs-daily", "langfuse-buckets"):
            got = compose(target)[service]["environment"]["RETENTION_DAYS"]
            check(got == days, f"{target}: Compose {service} 보관 {got}일")


def template_rejects_bad_retention():
    for ttl in ("", "0d", "256d", "7h", "7"):
        buckets = json.dumps([{"name": "langfuse"}, {"name": "langfuse-events", "ttl": ttl}])
        rejects("1d부터 255d까지만 됨", "--set-json", f"langfuse.s3.allInOne.s3.createBuckets={buckets}")


# --- NetworkPolicy. default-deny 아래에서는 보내는 쪽과 받는 쪽 정책이 모두 열어야 닿음

def selects(selector, labels):
    expressions = selector.get("matchExpressions") or []
    check(set(selector) <= {"matchLabels", "matchExpressions"} and all(e["operator"] == "Exists" for e in expressions),
          f"읽지 못하는 셀렉터: {selector}")
    return (selector.get("matchLabels") or {}).items() <= labels.items() and all(e["key"] in labels for e in expressions)


def policy_allows(target, direction, pod_labels, peer_labels, port):
    applied = [d["spec"] for d in render(target).values()
               if d["kind"] == "NetworkPolicy" and direction in d["spec"]["policyTypes"]
               and selects(d["spec"]["podSelector"], pod_labels)]
    check(applied, f"{direction} 정책이 걸리지 않는 파드: {pod_labels}")
    peers, field = ("to", "egress") if direction == "Egress" else ("from", "ingress")
    # 같은 네임스페이스의 파드를 라벨로 고르는 규칙만 셈
    return any(any(set(p) == {"podSelector"} and selects(p["podSelector"], peer_labels) for p in rule.get(peers) or [])
               and any(p["protocol"] == "TCP" and p["port"] == port for p in rule.get("ports") or [])
               for spec in applied for rule in spec.get(field) or [])


def pod_labels(target, resource):
    return render(target)[resource]["spec"]["template"]["metadata"]["labels"]


def behind(target, url):
    """주소의 서비스가 고르는 파드의 라벨과 포트"""
    url = urllib.parse.urlsplit(url)
    if url.hostname == "bot-platform-langfuse-clickhouse-headless":
        # 서비스와 파드를 운영자가 만들어 렌더링에 없음. 실제 라벨은 tests/egress-components.sh가 설치해 확인
        check("ClickHouseCluster/bot-platform-langfuse" in render(target), "ClickHouse가 없음")
        return {"app": "bot-platform-langfuse-clickhouse", "clickhouse.com/role": "clickhouse-server"}, url.port
    service = render(target)[f"Service/{url.hostname}"]["spec"]
    port = next(p for p in service["ports"] if p["port"] == url.port)["targetPort"]
    found = [d["spec"]["template"] for d in render(target).values() if d["kind"] in ("Deployment", "StatefulSet")
             and service["selector"].items() <= d["spec"]["template"]["metadata"]["labels"].items()]
    check(len(found) == 1, f"{url.hostname} 뒤의 파드: {len(found)}개")
    if isinstance(port, str):
        port = next(p["containerPort"] for c in found[0]["spec"]["containers"] for p in c["ports"] if p.get("name") == port)
    return found[0]["metadata"]["labels"], port


@each_target
def network_policy_allows_obs_paths(target):
    daily = "Deployment/bot-platform-obs-daily"
    env = container_env(target, daily)
    paths = [("StatefulSet/bot-platform-otel-collector", helm_collector(target)["exporters"]["otlp_http/langfuse"]["endpoint"])]
    paths += [(daily, env[k]) for k in ("OTEL_COLLECTOR_URL", "LANGFUSE_URL", "CLICKHOUSE_URL", "S3_URL", "HTTPS_PROXY")]
    for source, url in paths:
        labels = pod_labels(target, source)
        peer, port = behind(target, url)
        for direction, pod_, other in (("Egress", labels, peer), ("Ingress", peer, labels)):
            check(policy_allows(target, direction, pod_, other, port), f"{source} -> {url}: {direction}가 막힘")
    # 막혀야 하는 길이 막힌 것으로 나와야 위의 판정을 믿을 수 있음
    check(not policy_allows(target, "Egress", pod_labels(target, daily), {"cnpg.io/cluster": "langfuse-pg"}, 5432),
          "일일 작업이 Postgres에 닿음")
    collector = pod_labels(target, "StatefulSet/bot-platform-otel-collector")
    check(not policy_allows(target, "Ingress", collector, {"app": "unknown"}, 4318), "라벨이 다른 파드가 Collector에 닿음")


# --- 일일 작업. 가짜 Langfuse·Collector·ClickHouse·웹훅에 스크립트를 그대로 돌림

class Fake:
    """실제 구성요소 대신 답하는 서버. 속성을 바꿔 고장을 흉내 냄"""

    def __init__(self):
        self.ttl = {t: "" for t in ("events_full", "events_core", "observations", "traces", "scores")}
        self.ttl_works = True
        self.mask = True
        self.mask_without = ""
        self.mask_names = True
        # 이벤트가 없는 span과 그 resource, scope를 가리지 않는 Collector
        self.skip_without_events = False
        self.arrives = True
        # ClickHouse에 저장되는 span 수의 상한
        self.stored_spans = 2
        # 저장되는 내용을 바꾸는 함수
        self.rewrite = lambda stored: stored
        # 보낸 것과 가린 것을 받아 버킷에 남는 원본을 만드는 함수
        self.received = lambda sent, masked: masked
        self.connections = 0
        self.ready = True
        self.webhook_status = 200
        self.trace = None
        self.widgets, self.dashboards = {}, {}
        self.alerts, self.alters, self.deleted, self.auth = [], [], [], set()
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def handle_any(self):
                body = self.rfile.read(int(self.headers.get("content-length") or 0)).decode()
                status, text = fake.answer(self.command, urllib.parse.urlsplit(self.path), body, self.headers)
                data = text.encode()
                self.send_response(status)
                self.send_header("content-length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = do_PATCH = do_DELETE = handle_any

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def answer(self, method, url, body, headers):
        path = url.path
        if path == "/":
            return self.clickhouse(url, body)
        if path == "/hook-secret-path":
            self.alerts.append(json.loads(body)["text"])
            return self.webhook_status, ""
        if path.startswith("/langfuse-events"):
            return self.bucket(url, headers)
        if path == "/v1/traces":
            self.trace = body
            return 200, "{}"
        if path == "/api/public/ready":
            return (200 if self.ready else 503), "{}"
        self.auth.add(headers["authorization"])
        if path == "/api/public/llm-connections":
            return 200, json.dumps({"data": [], "meta": {"totalItems": self.connections}})
        if path.startswith("/api/public/traces/") and method == "DELETE":
            self.deleted.append(path.rsplit("/", 1)[1])
            return 200, "{}"
        for name, store in (("dashboard-widgets", self.widgets), ("dashboards", self.dashboards)):
            prefix = f"/api/public/unstable/{name}"
            if path == prefix and method == "GET":
                data = [{"id": i, "name": v["name"]} for i, v in store.items()]
                return 200, json.dumps({"data": data, "meta": {"totalPages": 1}})
            if path == prefix and method == "POST":
                key = f"{name}-{len(store)}"
                store[key] = json.loads(body)
                return 200, json.dumps({"id": key})
            if path.startswith(prefix + "/") and method == "PATCH":
                store[path.rsplit("/", 1)[1]] = json.loads(body)
                return 200, "{}"
        return 404, path

    def clickhouse(self, url, sql):
        if "system.tables" in sql:
            return 200, "\n".join(json.dumps({"name": t, "engine_full": f"ReplicatedReplacingMergeTree {v}"})
                                  for t, v in self.ttl.items())
        altered = re.fullmatch(r"ALTER TABLE (\w+) MODIFY TTL toDate\((\w+)\) \+ INTERVAL (\d+) DAY DELETE", sql)
        if altered:
            table, column, days = altered.groups()
            self.alters.append(table)
            if self.ttl_works:
                self.ttl[table] = f"TTL toDate({column}) + toIntervalDay({days})"
            return 200, ""
        trace = urllib.parse.parse_qs(url.query).get("param_trace", [""])[0]
        if not self.arrives or not self.trace or trace not in self.trace:
            return 200, ""
        return 200, "\n".join(json.dumps({"trace_id": trace, "span_id": r["scopeSpans"][0]["spans"][0]["spanId"],
                                          "project_id": "test-project",
                                          "row": self.rewrite(self.mask_resource(r))}, ensure_ascii=False)
                              for r in self.sent()[:self.stored_spans])

    def sent(self):
        return json.loads(self.trace)["resourceSpans"]

    def mask_resource(self, resource):
        if self.skip_without_events and not resource["scopeSpans"][0]["spans"][0]["events"]:
            return json.dumps(resource, ensure_ascii=False)
        stored = json.dumps(mask_named(resource) if self.mask_names else resource, ensure_ascii=False)
        return mask(stored, self.mask_without) if self.mask else stored

    def masked(self):
        return "[" + ", ".join(self.mask_resource(r) for r in self.sent()) + "]"

    def bucket(self, url, headers):
        """목록의 첫 쪽에는 다른 trace, 둘째 쪽에 확인용 trace가 있는 버킷"""
        if not headers.get("authorization", "").startswith("AWS4-HMAC-SHA256 Credential=test-access/"):
            return 403, "<Code>AccessDenied</Code>"
        objects = {"other": "[]", "canary": self.received(self.trace, self.masked())}
        if url.path != "/langfuse-events":
            return 200, objects[url.path.rsplit("/", 1)[1]]
        query = {k: v[0] for k, v in urllib.parse.parse_qs(url.query).items()}
        if not re.fullmatch(r"otel/test-project/\d{4}/\d\d/\d\d/\d\d/\d\d/", query["prefix"]):
            return 400, query["prefix"]
        if "continuation-token" in query:
            return 200, f"<Contents><Key>{query['prefix']}canary</Key></Contents>"
        return 200, f"<Contents><Key>{query['prefix']}other</Key></Contents><NextContinuationToken>a+/=</NextContinuationToken>"

    def env(self, webhook="/hook-secret-path"):
        return {
            "PATH": os.environ["PATH"], "LANGFUSE_URL": self.url, "LANGFUSE_PUBLIC_KEY": "pk-lf-test",
            "LANGFUSE_SECRET_KEY": "sk-lf-test", "OTEL_COLLECTOR_URL": self.url, "CLICKHOUSE_URL": self.url,
            "CLICKHOUSE_USER": "default", "CLICKHOUSE_PASSWORD": "test", "RETENTION_DAYS": "7",
            "S3_URL": self.url, "S3_BUCKET": "langfuse-events", "S3_ACCESS_KEY": "test-access", "S3_SECRET_KEY": "test-secret",
            "DASHBOARDS_FILE": f"{CHART}/templates/obs/_dashboards.json.tpl",
            "READY_TIMEOUT_SECONDS": "2", "ARRIVE_TIMEOUT_SECONDS": "2",
            "ALERT_WEBHOOK_URL": self.url + webhook if webhook.startswith("/") else webhook,
        }

    def daily(self, webhook="/hook-secret-path", **extra):
        """스크립트를 한 번 돌리고 (종료 코드, 출력)을 돌려줌"""
        with tempfile.TemporaryDirectory() as tmp:
            script = os.path.join(tmp, "daily.mjs")
            shutil.copy(f"{CHART}/templates/obs/_daily.mjs.tpl", script)
            out = run(["node", script, "once"], timeout=60, env={**self.env(webhook), **extra})
        return out.returncode, out.stdout + out.stderr


def daily_passes_and_is_idempotent():
    fake = Fake()
    code, out = fake.daily()
    check(code == 0 and not fake.alerts, out)
    check(sorted(fake.alters) == sorted(fake.ttl), f"보관 기간을 바꾼 테이블: {fake.alters}")
    check(len(fake.deleted) == 1, "확인용 trace를 지우지 않음")
    first = copy.deepcopy((fake.widgets, fake.dashboards))
    code, out = fake.daily()
    check(code == 0, out)
    check(sorted(fake.alters) == sorted(fake.ttl), "같은 보관 기간을 다시 적음")
    check((fake.widgets, fake.dashboards) == first, "대시보드를 새로 만듦")
    placed = [w["widgetId"] for d in fake.dashboards.values() for w in d["definition"]["widgets"]]
    check(placed and sorted(placed) == sorted(fake.widgets), f"대시보드에 없는 위젯: {placed}")


def fails_with_alert(wanted, **broken):
    fake = Fake()
    for name, value in broken.items():
        setattr(fake, name, value)
    code, out = fake.daily()
    check(code == 1, f"종료 코드 {code}\n{out}")
    check(len(fake.alerts) == 1 and wanted in fake.alerts[0], f"알림: {fake.alerts}\n{out}")
    return fake, out


def daily_alerts_on_unmasked_data():
    fake, out = fails_with_alert("가려지지 않은 개인정보가 events_full에 저장됨: phone,", mask=False)
    check("; 이벤트 없는 span: phone," in fake.alerts[0], fake.alerts[0])
    sent = re.findall(r"010-00\d0-\d{4}", fake.trace)
    check(len(set(sent)) == 2 and not any(s in fake.alerts[0] + out for s in sent), "알림이나 출력에 개인정보가 있음")


def daily_alerts_on_spans_without_events():
    fails_with_alert("가려지지 않은 개인정보가 events_full에 저장됨: 이벤트 없는 span: phone,", skip_without_events=True)
    # ClickHouse에는 가려져 있고 버킷의 수신 원본에만 남은 경우
    fake, out = fails_with_alert("langfuse-events에 저장됨: 이벤트 없는 span: phone,",
                                 received=lambda sent, masked: masked + json.dumps(json.loads(sent)["resourceSpans"][1]))
    sent = re.findall(r"010-001\d-\d{4}", fake.trace)
    check(sent and not any(s in fake.alerts[0] + out for s in sent), "알림이나 출력에 개인정보가 있음")


def daily_alerts_on_unmasked_names():
    names = "password, secret, api_key, authorization"
    fake, out = fails_with_alert(f"events_full에 저장됨: {names}; 이벤트 없는 span: {names} (", mask_names=False)
    sent = re.findall(r"plain-[0-9a-f]{8}", fake.trace)
    check(len(set(sent)) == 8 and not any(s in fake.alerts[0] + out for s in sent), "알림이나 출력에 비밀값이 있음")


def daily_alerts_when_trace_does_not_arrive():
    fails_with_alert("확인용 trace가 events_full에 저장되지 않음", arrives=False)
    fails_with_alert("확인용 trace가 langfuse-events에 저장되지 않음", received=lambda sent, masked: "[]")
    # 두 span 가운데 하나만 도착
    fails_with_alert("확인용 trace가 events_full에 저장되지 않음", stored_spans=1)
    fails_with_alert("확인용 trace가 langfuse-events에 저장되지 않음",
                     received=lambda sent, masked: json.dumps(json.loads(masked)[:1]))


def odd_attributes(resource):
    """이름에 번호가 든 속성이 있는 곳. 이벤트가 있으면 이벤트, 없으면 span"""
    span = resource["scopeSpans"][0]["spans"][0]
    return span["events"][0]["attributes"] if span["events"] else span["attributes"]


# 속성값이 아니거나 redaction이 건너뛰는 자리와, 확인용 trace에서 그 자리를 읽는 함수
OTHER_PLACES = {
    "scopeVersion": lambda r: r["scopeSpans"][0]["scope"]["version"],
    "traceState": lambda r: r["scopeSpans"][0]["spans"][0]["traceState"],
    "linkTraceState": lambda r: r["scopeSpans"][0]["spans"][0]["links"][0]["traceState"],
    "linkAttribute": lambda r: r["scopeSpans"][0]["spans"][0]["links"][0]["attributes"],
    "attributeName": lambda r: [a["key"] for a in odd_attributes(r)],
    "summaryAttribute": lambda r: [a["value"] for a in odd_attributes(r) if a["key"] == "redaction.masked.keys"],
    "schemaUrl": lambda r: r["schemaUrl"],
    "entityRef": lambda r: r["resource"]["entityRefs"],
}


def daily_alerts_on_unmasked_places():
    """ClickHouse에는 없고 버킷의 수신 원본에만 남은 것도 알림이 가는지, 어느 자리인지 적는지"""
    for i, prefix in enumerate(("", "이벤트 없는 span: ")):
        for place, read in OTHER_PLACES.items():
            def received(sent, masked, i=i, read=read):
                return masked + json.dumps(read(json.loads(sent)["resourceSpans"][i]), ensure_ascii=False)
            fake, out = fails_with_alert(f"langfuse-events에 저장됨: {prefix}{place} (", received=received)
            sent = re.findall(r"010-00\d\d-\d{4}", fake.trace)
            check(sent and not any(s in fake.alerts[0] + out for s in sent), "알림이나 출력에 개인정보가 있음")


def daily_alerts_on_unmasked_private_key():
    fake, out = fails_with_alert("events_full에 저장됨: privateKey; 이벤트 없는 span: privateKey (", mask_without="PRIVATE KEY")
    sent = re.findall(r"[0-9a-f]{64}", fake.trace)
    check(len(sent) == 4 and len(set(sent)) == 2, "확인용 trace의 span마다 줄바꿈이 있는 개인 키와 JSON 안의 개인 키가 하나씩 있지 않음")
    check(not any(s in fake.alerts[0] + out for s in sent), "알림이나 출력에 개인 키가 있음")


def daily_alerts_when_content_is_dropped():
    # 비어 있음, 표시 없이 통째로 가려짐, 표시만 남고 가린 자리가 없음
    for rewrite in (lambda s: "", lambda s: "****", lambda s: s.replace("****", "")):
        fails_with_alert("확인용 trace의 내용이 저장되지 않음", rewrite=rewrite)


def daily_alerts_on_stored_llm_key():
    fails_with_alert("LLM 연결이 1개 있음", connections=1)


def daily_alerts_when_retention_is_not_applied():
    fails_with_alert("보관 기간이 적용되지 않은 테이블이 있음 (events_full, ", ttl_works=False)


def daily_alerts_when_langfuse_is_down():
    fails_with_alert("Langfuse가 준비되지 않음", ready=False)


def readiness_probe():
    """배포되는 준비 상태 명령. Helm과 Compose가 같음"""
    found = set()
    for target in TARGETS:
        container = render(target)["Deployment/bot-platform-obs-daily"]["spec"]["template"]["spec"]["containers"][0]
        # docker compose config는 $를 $$로 적음
        found |= {container["readinessProbe"]["exec"]["command"][-1],
                  compose(target)["obs-daily"]["healthcheck"]["test"][-1].replace("$$", "$")}
    check(len(found) == 1, f"Helm과 Compose의 준비 상태 명령이 다름: {found}")
    return found.pop()


def daily_is_ready_only_after_passing():
    """once 없이 계속 도는 모드. 실패하면 준비 상태가 되지 않고, 한 시간 뒤 다시 해서 통과하면 준비 상태가 됨"""
    fake = Fake()
    fake.connections = 1
    with tempfile.TemporaryDirectory() as tmp:
        ok_file, script = os.path.join(tmp, "ok"), os.path.join(tmp, "daily.mjs")
        with open(f"{CHART}/templates/obs/_daily.mjs.tpl", encoding="utf-8") as f:
            source = f.read()
        # 시험용 사본에서 준비 파일의 자리와 한 시간의 길이만 바꿈
        for old, new in (('"/tmp/obs-daily.ok"', json.dumps(ok_file)), ("const HOUR = 60 * 60 * 1000;", "const HOUR = 1000;")):
            check(source.count(old) == 1, f"스크립트에 없음: {old}")
            source = source.replace(old, new)
        with open(script, "w", encoding="utf-8") as f:
            f.write(source)
        probe = readiness_probe()
        check("/tmp/obs-daily.ok" in probe, f"준비 상태가 보는 파일이 다름: {probe}")

        def ready():
            return run(["sh", "-c", probe.replace("/tmp/obs-daily.ok", ok_file)]).returncode == 0

        def wait(what, done):
            deadline = time.monotonic() + 120
            while not done():
                check(daily.poll() is None, f"스크립트가 끝남: {daily.returncode}")
                check(time.monotonic() < deadline, f"120초 안에 {what}")
                time.sleep(0.1)

        with open(os.path.join(tmp, "log"), "w+", encoding="utf-8") as log:
            daily = subprocess.Popen(["node", script], env=fake.env(), stdout=log, stderr=log)
            try:
                # 두 번째 알림은 첫 실행이 끝까지 간 뒤에만 나옴
                wait("다시 확인하지 않음", lambda: len(fake.alerts) >= 2)
                check(not os.path.exists(ok_file) and not ready(), "확인에 실패했는데 준비 상태가 됨")
                fake.connections = 0
                wait("준비 상태가 되지 않음", ready)
                os.utime(ok_file, (time.time() - 26 * 3600,) * 2)
                check(not ready(), "26시간 전에 통과한 것을 준비 상태로 봄")
                daily.terminate()
                check(daily.wait(10) == 0, f"SIGTERM 뒤 종료 코드 {daily.returncode}")
            except AssertionError as e:
                log.seek(0)
                raise AssertionError(f"{e}\n{log.read()}") from None
            finally:
                daily.kill()
                daily.wait()


def daily_reports_failed_alert_without_url():
    fake = Fake()
    fake.connections, fake.webhook_status = 1, 500
    code, out = fake.daily()
    check(code == 1 and "알림 전송 실패: HTTP 500" in out, out)
    check("hook-secret-path" not in out, "웹훅 주소가 출력됨")
    fake.server.shutdown()
    fake.server.server_close()
    code, out = fake.daily()
    check(code == 1 and "알림 전송 실패: ECONNREFUSED" in out and "hook-secret-path" not in out, out)


def daily_fails_without_webhook():
    fake = Fake()
    fake.connections = 1
    code, out = fake.daily(webhook="none")
    check(code == 1 and "알림을 보내지 않음" in out and not fake.alerts, out)


class FakeEgress:
    """허용 호스트로 가는 CONNECT만 받는 프록시와 그 뒤의 https 웹훅"""

    def __init__(self, folder, allowed):
        self.certificate = os.path.join(folder, "webhook.crt")
        key = os.path.join(folder, "webhook.key")
        out = run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
                   "-days", "1", "-subj", f"/CN={allowed}", "-addext", f"subjectAltName=DNS:{allowed}",
                   "-keyout", key, "-out", self.certificate])
        check(out.returncode == 0, out.stderr)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(self.certificate, key)
        self.connects, self.alerts = [], []
        fake = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_CONNECT(self):
                fake.connects.append(self.path)
                self.send_response(200 if self.path == f"{allowed}:443" else 404)
                self.end_headers()
                self.close_connection = True
                if self.path != f"{allowed}:443":
                    return
                with tls.wrap_socket(self.connection, server_side=True) as inner:
                    Webhook(inner, self.client_address, self.server)

        class Webhook(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                fake.alerts.append(json.loads(self.rfile.read(int(self.headers["content-length"])))["text"])
                self.send_response(200)
                self.send_header("content-length", "0")
                self.end_headers()
                self.close_connection = True

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()


def daily_alert_goes_through_egress_proxy():
    # 배포되는 환경 변수를 그대로 쓰고 주소만 가짜로 바꿈
    deployed = container_env("company", "Deployment/bot-platform-obs-daily")
    internal = {urllib.parse.urlsplit(deployed[k]).hostname for k in ("LANGFUSE_URL", "OTEL_COLLECTOR_URL", "CLICKHOUSE_URL", "S3_URL")}
    check(set(deployed["NO_PROXY"].split(",")) == internal, f"NO_PROXY가 내부 주소와 다름: {deployed['NO_PROXY']}")
    check(deployed["HTTPS_PROXY"] == "http://egress-obs:3128", deployed["HTTPS_PROXY"])
    # 프록시를 거치지 않으면 실제 서버에 닿는 대신 이름 풀이에서 실패하게 .invalid를 씀
    allowed, other = "alert.invalid", "not-allowed.invalid"
    with tempfile.TemporaryDirectory() as folder:
        proxy = FakeEgress(folder, allowed)
        env = {"NODE_USE_ENV_PROXY": deployed["NODE_USE_ENV_PROXY"], "HTTPS_PROXY": proxy.url,
               "NODE_EXTRA_CA_CERTS": proxy.certificate}
        fake = Fake()
        fake.connections = 1
        code, out = fake.daily(webhook=f"https://{allowed}/hook-secret-path", **env)
        check(code == 1 and "알림 보냄" in out, out)
        check(len(proxy.alerts) == 1 and "LLM 연결이 1개 있음" in proxy.alerts[0], f"알림: {proxy.alerts}\n{out}")
        check(proxy.connects == [f"{allowed}:443"], f"프록시를 거친 요청: {proxy.connects}")
        # 허용 목록 밖의 웹훅은 프록시가 거부하고, 그 사실이 로그에 남음
        code, out = fake.daily(webhook=f"https://{other}/hook-secret-path", **env)
        check(code == 1 and "FAIL 알림 전송 실패: " in out and "hook-secret-path" not in out, out)
        check(proxy.connects[1:] == [f"{other}:443"] and len(proxy.alerts) == 1, f"{proxy.connects} {proxy.alerts}")


TESTS = [
    memory_limiter_is_first, every_pipeline_redacts, helm_queue_survives_pod_replacement,
    compose_queue_survives_recreation, queue_keeps_what_langfuse_rejects_for_now, queue_fits_volume,
    collector_config_is_same_in_compose, schema_rejects_unsafe_collector, endpoint_comes_from_values, redaction_patterns_mask_personal_data,
    redaction_masks_sensitive_names, redaction_patterns_keep_ordinary_values, langfuse_images_are_patched, template_rejects_old_langfuse,
    compose_env_matches_helm, worker_waits_for_clickhouse, migration_is_not_killed_by_liveness, login_is_sso_only, retention_is_same_everywhere, template_rejects_bad_retention,
    daily_passes_and_is_idempotent, daily_alerts_on_unmasked_data, daily_alerts_on_unmasked_names, daily_alerts_on_unmasked_private_key,
    daily_alerts_on_unmasked_places, daily_alerts_on_spans_without_events,
    daily_is_ready_only_after_passing, daily_alerts_when_trace_does_not_arrive,
    daily_alerts_when_content_is_dropped, daily_alerts_on_stored_llm_key, daily_alerts_when_retention_is_not_applied,
    daily_alerts_when_langfuse_is_down, daily_reports_failed_alert_without_url, daily_fails_without_webhook,
    network_policy_allows_obs_paths, daily_alert_goes_through_egress_proxy,
]
failed = 0
for test in TESTS:
    try:
        test()
        print(f"ok {test.__name__}", flush=True)
    except Exception as e:
        failed += 1
        print(f"FAIL {test.__name__}")
        print("\n".join("    " + line for line in f"{type(e).__name__}: {e}".splitlines()), flush=True)
print(f"{len(TESTS)}개 실행, {failed}개 실패")
sys.exit(1 if failed else 0)
PY
