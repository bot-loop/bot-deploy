#!/usr/bin/env bash
# OTel Collector와 Langfuse의 구성 검사. 컨테이너, 클러스터, 외부 네트워크를 쓰지 않음
# 실제로 띄우는 검사는 tests/obs-live.sh. 설명은 docs/design/obs.md
set -uo pipefail
cd "$(dirname "$0")/.." || exit

for tool in helm yq python3 node docker; do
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
import subprocess
import sys
import tempfile
import threading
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


def redaction_covers_names(config):
    """속성으로 옮기기, 가리기, 되돌리기가 이 순서로 있고 뒤에 다른 프로세서가 없음"""
    for name, pipeline in pipelines(config, outside=True):
        check(pipeline["processors"][-3:] == ["transform/expose", "redaction", "transform/restore"],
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
    redaction_covers_names(helm_collector(target))
    redaction_covers_names(compose_collector())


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


# Collector는 RE2, 여기는 Python. 쓰는 문법이 겹치는 범위라 결과가 같음. 실제 Collector의 결과는 tests/obs-live.sh
MASKED = {
    "휴대전화": ["010-1234-5678", "01012345678", "010 1234 5678", "010.1234.5678", "010)1234-5678", "+82 10-1234-5678",
             "+82-10-1234-5678", "821012345678", "번호는01012345678입니다", r'{"t":"a\n010-1234-5678"}', r"a\u000a01012345678",
             "tel_01012345678_x"],
    "유선전화": ["02-123-4567", "031)123-4567", "070-1234-5678", "+82-2-123-4567"],
    "주민등록번호": ["900101-1234567", "9001011234567", "000101-3123456"],
    "이메일": ["hong.gildong@example.co.kr", r"\nfoo@example.com"],
    "카드번호": ["4111-1111-1111-1111", "4111111111111111", "5500 0000 0000 0004", "340000000000009"],
    "키와 토큰": ["sk-" + "a1" * 12, "ghp_" + "a1" * 15, "glpat-" + "a1" * 10, "AKIA" + "A1" * 8,
              "Bearer " + "a1" * 6, "eyJhbGciOi.eyJzdWIi.c2ln"],
}
KEPT = ["1766450123456789012", "1766450123456", "0.0234567891", "2026-12-23T05:46:30.123Z", "192.168.0.1", "v1.2.3",
        "PROJ-1", "a01012345678b9f0a01012345678b9f0", "task-implementation-of-something-long", "review-bot", "1234567890",
        "github.com/bot-loop/bot-deploy"]
# 값의 형식과 상관없이 이름만으로 값 전체를 가리는 속성
MASKED_NAMES = ["password", "db.password", "DB_PASSWORD", "passwd", "secret", "client_secret", "clientSecret",
                "api_key", "api-key", "x-api-key", "openai.apiKey", "authorization", "http.request.header.authorization",
                "Proxy-Authorization", "credential", "aws.credentials", "access_token", "accessToken", "refresh-token"]
KEPT_NAMES = ["gen_ai.usage.input_tokens", "gen_ai.usage.output_tokens", "gen_ai.request.max_tokens", "gen_ai.request.model",
              "langfuse.observation.input", "langfuse.session.id", "service.name", "author", "redact.name", "redact.status"]


def mask(text):
    for pattern in compose_collector()["processors"]["redaction"]["blocked_values"]:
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
            left = mask(sample)
            check("****" in left and not re.search(r"\d{4}|gildong|foo", left), f"{kind}: {sample} -> {left}")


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


# --- 일일 작업. 가짜 Langfuse·Collector·ClickHouse·웹훅에 스크립트를 그대로 돌림

class Fake:
    """실제 구성요소 대신 답하는 서버. 속성을 바꿔 고장을 흉내 냄"""

    def __init__(self):
        self.ttl = {t: "" for t in ("events_full", "events_core", "observations", "traces", "scores")}
        self.ttl_works = True
        self.mask = True
        self.mask_names = True
        self.arrives = True
        self.drop_content = False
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
        if self.drop_content:
            return 200, json.dumps({"trace_id": trace})
        stored = self.trace
        if self.mask_names:
            stored = json.dumps(mask_named(json.loads(stored)), ensure_ascii=False)
        if self.mask:
            stored = mask(stored)
        return 200, json.dumps({"trace_id": trace, "row": stored}, ensure_ascii=False)

    def daily(self, webhook="/hook-secret-path"):
        """스크립트를 한 번 돌리고 (종료 코드, 출력)을 돌려줌"""
        with tempfile.TemporaryDirectory() as tmp:
            script = os.path.join(tmp, "daily.mjs")
            shutil.copy(f"{CHART}/templates/obs/_daily.mjs.tpl", script)
            out = run(["node", script, "once"], timeout=60, env={
                "PATH": os.environ["PATH"], "LANGFUSE_URL": self.url, "LANGFUSE_PUBLIC_KEY": "pk-lf-test",
                "LANGFUSE_SECRET_KEY": "sk-lf-test", "OTEL_COLLECTOR_URL": self.url, "CLICKHOUSE_URL": self.url,
                "CLICKHOUSE_USER": "default", "CLICKHOUSE_PASSWORD": "test", "RETENTION_DAYS": "7",
                "DASHBOARDS_FILE": f"{CHART}/templates/obs/_dashboards.json.tpl",
                "READY_TIMEOUT_SECONDS": "2", "ARRIVE_TIMEOUT_SECONDS": "2",
                "ALERT_WEBHOOK_URL": webhook if webhook == "none" else self.url + webhook,
            })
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
    sent = re.findall(r"010-0000-\d{4}", fake.trace)
    check(sent and not any(s in fake.alerts[0] + out for s in sent), "알림이나 출력에 개인정보가 있음")


def daily_alerts_on_unmasked_names():
    fake, out = fails_with_alert("events_full에 저장됨: password, secret, api_key, authorization (", mask_names=False)
    sent = re.findall(r"plain-[0-9a-f]{8}", fake.trace)
    check(len(set(sent)) == 4 and not any(s in fake.alerts[0] + out for s in sent), "알림이나 출력에 비밀값이 있음")


def daily_alerts_when_trace_does_not_arrive():
    fails_with_alert("확인용 trace가 events_full에 저장되지 않음", arrives=False)


def daily_alerts_when_content_is_dropped():
    fails_with_alert("확인용 trace의 내용이 저장되지 않음", drop_content=True)


def daily_alerts_on_stored_llm_key():
    fails_with_alert("LLM 연결이 1개 있음", connections=1)


def daily_alerts_when_retention_is_not_applied():
    fails_with_alert("보관 기간이 적용되지 않은 테이블이 있음 (events_full, ", ttl_works=False)


def daily_alerts_when_langfuse_is_down():
    fails_with_alert("Langfuse가 준비되지 않음", ready=False)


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


TESTS = [
    memory_limiter_is_first, every_pipeline_redacts, helm_queue_survives_pod_replacement,
    compose_queue_survives_recreation, queue_keeps_what_langfuse_rejects_for_now, queue_fits_volume,
    collector_config_is_same_in_compose, schema_rejects_unsafe_collector, endpoint_comes_from_values, redaction_patterns_mask_personal_data,
    redaction_masks_sensitive_names, redaction_patterns_keep_ordinary_values, langfuse_images_are_patched, template_rejects_old_langfuse,
    compose_env_matches_helm, worker_waits_for_clickhouse, login_is_sso_only, retention_is_same_everywhere, template_rejects_bad_retention,
    daily_passes_and_is_idempotent, daily_alerts_on_unmasked_data, daily_alerts_on_unmasked_names, daily_alerts_when_trace_does_not_arrive,
    daily_alerts_when_content_is_dropped, daily_alerts_on_stored_llm_key, daily_alerts_when_retention_is_not_applied,
    daily_alerts_when_langfuse_is_down, daily_reports_failed_alert_without_url, daily_fails_without_webhook,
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
