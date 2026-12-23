#!/usr/bin/env bash
# Collector 컨테이너 하나를 배포 설정으로 띄워, span의 모든 자리에 넣은 가짜 전화번호가 가려져 나가는지 확인
# 사용법: tests/obs-collector.sh [Collector 설정]
# 받는 쪽의 비밀값과 내보낼 곳만 바꿈. 끝나면 이 스크립트가 띄운 컨테이너만 지움
set -uo pipefail
cd "$(dirname "$0")/.." || exit

for tool in docker yq python3; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done

PYTHONUTF8=1 python3 - "${1:-compose/obs/otel-collector.yaml}" <<'PY'
import copy
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request


def check(ok, message):
    if not ok:
        raise AssertionError(message)


def run(*args, **kwargs):
    out = subprocess.run(args, capture_output=True, text=True, **kwargs)
    check(out.returncode == 0, f"{args[0]} {args[1]}: {out.stderr}")
    return out.stdout


CONFIG = json.loads(run("yq", "-o=json", ".", sys.argv[1]))
IMAGE = run("yq", ".services.otel-collector.image", "compose/obs.yaml").strip()
NUMBER = r"010-1111-\d{4}"


def forward(config, body):
    """설정대로 띄운 Collector에 trace를 보내고 내보낸 OTLP JSON을 돌려줌"""
    config = copy.deepcopy(config)
    config["extensions"]["basic_auth/langfuse"]["client_auth"] = {"username": "test", "password": "test"}
    config["exporters"].pop("otlp_http/langfuse")
    config["exporters"]["file/out"] = {"path": "/dev/stdout"}
    config["service"]["pipelines"]["traces/langfuse"]["exporters"] = ["file/out"]
    container = run("docker", "run", "-d", "--cap-drop", "ALL", "--tmpfs", "/var/lib/otelcol:mode=1777", "-e", "CONFIG",
                    "-p", "127.0.0.1::4318", "-p", "127.0.0.1::13133", IMAGE, "--config=env:CONFIG",
                    env={**os.environ, "CONFIG": json.dumps(config)}).strip()

    def wait(what, probe):
        deadline = time.monotonic() + 60
        while not (found := probe()):
            if time.monotonic() > deadline:
                logs = subprocess.run(["docker", "logs", "--tail", "20", container], capture_output=True, text=True)
                raise AssertionError(f"60초 안에 {what}\n{logs.stderr}")
            time.sleep(0.3)
        return found

    def ready():
        try:
            port = run("docker", "port", container, "13133").strip()
            with urllib.request.urlopen(f"http://{port}/", timeout=2):
                return True
        except (AssertionError, OSError):
            return False

    try:
        wait("Collector가 준비되지 않음", ready)
        url = f"http://{run('docker', 'port', container, '4318').strip()}/v1/traces"
        request = urllib.request.Request(url, json.dumps(body).encode(), {"content-type": "application/json"})
        with urllib.request.urlopen(request, timeout=30) as response:
            check(response.status == 200, f"수신 HTTP {response.status}")
        return json.loads(wait("내보내지 않음", lambda: run("docker", "logs", container).strip()))
    finally:
        subprocess.run(["docker", "rm", "-f", container], capture_output=True)


# transform은 문장 묶음을 가장 아래 단위마다 실행하므로, 이벤트가 없는 span이 처리에서 빠질 수 있음
WITH_EVENT, WITHOUT_EVENT = KINDS = ("이벤트 있는 span", "이벤트 없는 span")


def text(value):
    return {"stringValue": value}


class Dirty:
    """자리마다 다른 가짜 번호가 든 trace. 이벤트가 있는 span과 없는 span을 resource부터 따로 둠"""

    def __init__(self):
        self.places = {}
        self.body = {"resourceSpans": [self.resource_spans(kind) for kind in KINDS]}

    def resource_spans(self, kind):
        def fake(place):
            return self.fake(f"{kind}: {place}")

        def attributes(where):
            return self.attributes(f"{kind}: {where}")

        span = {
            "traceId": "a" * 32, "spanId": "b" * 16, "traceState": "k=" + fake("span traceState"),
            "name": fake("span name"), "startTimeUnixNano": "1766450123456789012",
            "endTimeUnixNano": "1766450123456789013", "attributes": attributes("span"),
            "status": {"code": 2, "message": fake("span status")},
            "links": [{"traceId": "c" * 32, "spanId": "d" * 16, "traceState": "k=" + fake("link traceState"),
                       "attributes": attributes("link")}],
        }
        if kind == WITH_EVENT:
            span["events"] = [{"timeUnixNano": "1766450123456789012", "name": fake("event name"),
                               "attributes": attributes("event")}]
        return {
            "schemaUrl": fake("resource schemaUrl"),
            "resource": {"attributes": attributes("resource"), "entityRefs": [{
                "schemaUrl": fake("entityRefs schemaUrl"), "type": fake("entityRefs type"),
                "idKeys": [fake("entityRefs idKeys")], "descriptionKeys": [fake("entityRefs descriptionKeys")]}]},
            "scopeSpans": [{
                "schemaUrl": fake("scope schemaUrl"),
                "scope": {"name": fake("scope name"), "version": fake("scope version"), "attributes": attributes("scope")},
                "spans": [span],
            }],
        }

    def fake(self, place):
        number = f"010-1111-{len(self.places) + 1:04d}"
        self.places[number] = place
        return f"v {number}"

    def attributes(self, where):
        return [
            {"key": "contact", "value": text(self.fake(f"{where} 속성값"))},
            {"key": self.fake(f"{where} 속성 이름"), "value": text("x")},
            # redaction이 자기가 쓴 요약으로 보고 건너뛰는 이름
            {"key": "redaction.masked.keys", "value": text(self.fake(f"{where} 요약 속성"))},
            {"key": "nested", "value": {"kvlistValue": {"values": [
                {"key": self.fake(f"{where} 맵 속의 이름"), "value": text(self.fake(f"{where} 맵 속의 값"))}]}}},
            {"key": "langfuse.kept", "value": {"intValue": "7"}},
        ]

    def leaked(self, out):
        return {self.places[n] for n in re.findall(NUMBER, json.dumps(out, ensure_ascii=False))}


# 가릴 것이 없는 trace. 하이픈과 숫자가 든 이름, 배열과 맵도 그대로여야 함
CLEAN = {"resourceSpans": [{
    "resource": {"attributes": [{"key": "service.name", "value": text("review-bot")}]},
    "scopeSpans": [{
        "scope": {"name": "bot-record", "version": "v0.1.2", "attributes": [{"key": "x-1", "value": text("1")}]},
        "spans": [{
            "traceId": "a" * 32, "spanId": "b" * 16, "parentSpanId": "e" * 16, "name": "run", "kind": 1,
            "startTimeUnixNano": "1766450123456789012", "endTimeUnixNano": "1766450123456789013",
            "attributes": [
                {"key": "gen_ai.usage.input_tokens", "value": {"intValue": "1200"}},
                {"key": "http.request.header.x-request-id", "value": text("r-1")},
                {"key": "list", "value": {"arrayValue": {"values": [text("a"), text("b")]}}},
                {"key": "map", "value": {"kvlistValue": {"values": [{"key": "k", "value": {"boolValue": True}}]}}},
            ],
            "events": [{"timeUnixNano": "1766450123456789012", "name": "step", "attributes": [{"key": "n", "value": text("1")}]}],
            "status": {"message": "실패", "code": 2},
        }]}]}, {
    "resource": {"attributes": [{"key": "service.name", "value": text("work-bot")}]},
    "scopeSpans": [{
        "scope": {"name": "bot-record"},
        "spans": [{
            "traceId": "a" * 32, "spanId": "e" * 16, "name": "이벤트 없음", "kind": 1,
            "startTimeUnixNano": "1766450123456789012", "endTimeUnixNano": "1766450123456789013",
            "attributes": [{"key": "x-1", "value": text("1")}], "status": {},
        }]}]}]}


def no_place_leaks():
    dirty = Dirty()
    out = forward(CONFIG, dirty.body)
    check(not dirty.leaked(out), f"가려지지 않은 자리: {sorted(dirty.leaked(out))}")
    check(len(out["resourceSpans"]) == len(KINDS), f"resource 수: {len(out['resourceSpans'])}")
    for kind, resource in zip(KINDS, out["resourceSpans"]):
        scope = resource["scopeSpans"][0]
        span = scope["spans"][0]
        events = span.get("events", [])
        check(len(events) == (1 if kind == WITH_EVENT else 0), f"{kind}의 이벤트: {events}")
        check(span["traceId"] == "a" * 32 and span["startTimeUnixNano"] == "1766450123456789012", f"식별자나 시각이 바뀜: {span}")
        masked = [scope["scope"]["name"], scope["scope"]["version"], span["name"], span["status"]["message"], *(e["name"] for e in events)]
        check(set(masked) == {"v ****"}, f"{kind}에서 통째로 사라지거나 바뀐 자리: {masked}")
        for where, item in (("resource", resource["resource"]), ("scope", scope["scope"]), ("span", span), *(("event", e) for e in events)):
            found = {a["key"]: a["value"] for a in item["attributes"]}
            check(found == {"contact": text("v ****"), "nested": text('{"v ****":"v ****"}'), "langfuse.kept": {"intValue": "7"}},
                  f"{kind}: {where}의 남은 속성: {found}")


def clean_trace_is_unchanged():
    out = forward(CONFIG, CLEAN)
    check(out == CLEAN, f"바뀐 trace: {json.dumps(out, ensure_ascii=False)}")


def leaks_are_visible_without_protection():
    """redaction만 남기면 속성값이 아닌 자리가 모두 새는지. 새지 않으면 위의 검사가 그 자리를 보지 못하는 것"""
    config = copy.deepcopy(CONFIG)
    config["service"]["pipelines"]["traces"]["processors"] = ["memory_limiter", "redaction"]
    dirty = Dirty()
    leaked = dirty.leaked(forward(config, dirty.body))
    covered = {f"{kind}: {where} {what}" for kind in KINDS for where in ("resource", "scope", "span", "event")
               for what in ("속성값", "맵 속의 이름", "맵 속의 값")}
    expected = set(dirty.places.values()) - covered
    check(leaked == expected, f"예상과 다른 자리: {sorted(leaked ^ expected)}")


TESTS = [no_place_leaks, clean_trace_is_unchanged, leaks_are_visible_without_protection]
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
