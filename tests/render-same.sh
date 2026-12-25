#!/usr/bin/env bash
# values-company.yaml과 values-local.yaml의 렌더링 대조, 값 파일과 스키마 검사. 클러스터와 네트워크를 쓰지 않음
# 계약: docs/design/tasks/dp-values.md
set -uo pipefail
cd "$(dirname "$0")/.."

for tool in helm yq python3; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "charts/bot-platform/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build charts/bot-platform 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' charts/bot-platform/Chart.yaml)

PYTHONUTF8=1 python3 - <<'PY'
import copy
import functools
import json
import re
import subprocess
import sys

CHART = "charts/bot-platform"
COMPANY = ("-f", "values-company.yaml", "-f", "tests/fixtures/values/company-site.yaml")
LOCAL = ("-f", "values-local.yaml")
# 렌더링마다 내용이 무작위인 리소스
RANDOM = "Secret/bot-platform-s3-sftp-secret"
SECRET_WORDS = {"PASSWORD", "SECRET", "TOKEN", "KEY", "SALT", "CREDENTIALS"}
PLAINTEXT_PATHS = [
    "langfuse.langfuse.salt.value",
    "langfuse.langfuse.encryptionKey.value",
    "langfuse.langfuse.nextauth.secret.value",
    "langfuse.langfuse.licenseKey.value",
    "langfuse.langfuse.smtp.connectionUrl",
    "langfuse.postgresql.auth.password",
    "langfuse.postgresql.directUrl",
    "langfuse.postgresql.shadowDatabaseUrl",
    "langfuse.redis.auth.password",
    "langfuse.clickhouse.auth.password",
    "langfuse.s3.auth.rootPassword",
    "langfuse.s3.accessKeyId.value",
    "langfuse.s3.secretAccessKey.value",
    "langfuse.s3.eventUpload.accessKeyId.value",
    "langfuse.s3.eventUpload.secretAccessKey.value",
    "langfuse.s3.mediaUpload.accessKeyId.value",
    "langfuse.s3.mediaUpload.secretAccessKey.value",
    "langfuse.s3.batchExport.accessKeyId.value",
    "langfuse.s3.batchExport.secretAccessKey.value",
]
MTLS_PATHS = [
    "temporal.server.tls.internode.enabled",
    "temporal.server.tls.internode.requireClientAuth",
    "temporal.server.tls.frontend.enabled",
    "temporal.server.tls.frontend.requireClientAuth",
    "temporal.web.tls.enabled",
    "temporal.web.tls.enableHostVerification",
    "temporal.server.config.persistence.datastores.default.sql.tls.enabled",
    "temporal.server.config.persistence.datastores.default.sql.tls.enableHostVerification",
    "temporal.server.config.persistence.datastores.visibility.sql.tls.enabled",
    "temporal.server.config.persistence.datastores.visibility.sql.tls.enableHostVerification",
]
# 하위 차트가 server.tls에서 만든 설정 위에 덮어쓰는 값. 안전한 값과 빈 객체도 거부
RAW_TLS_VALUES = [
    {"frontend": {"server": {"requireClientAuth": False}}},
    {"internode": {"server": {"requireClientAuth": False}}},
    {"frontend": {"client": {"disableHostVerification": True}}},
    {"frontend": {"server": {"requireClientAuth": True}}},
]
PINNED_DYNAMIC_CONFIG = [
    "system.disableStreamingAuthorizer", "system.enableCrossNamespaceCommands",
    "frontend.enableTokenNamespaceEnforcement", "frontend.exposeAuthorizerErrors",
]
CLUSTERS = ["runtime", "ontology", "temporal", "langfuse"]
CLOSED_OBJECTS = [
    "postgres", "postgres.clusters", "postgres.clusters.runtime", "postgres.backup", "tls",
    "ingress", "ingress.hosts", "ingress.allow", "egress", "oidc", "oidc.groups",
]
# $(이름)은 kubelet이 다른 환경 변수(secretKeyRef)로 바꾸는 참조라 평문이 아님
URL_PASSWORD = re.compile(r"://[^/@\s:'\"]*:(?!\$\(\w+\)@)[^/@\s'\"]+@")
MISSING = object()


def check(ok, message):
    if not ok:
        raise AssertionError(message)


def run(args, **kwargs):
    return subprocess.run(args, capture_output=True, text=True, **kwargs)


def helm(*args):
    return run(["helm", "template", "bot-platform", CHART, "-n", "bot-platform", *args])


def yaml_docs(text):
    out = run(["yq", "-o=json", "-I0", "."], input=text)
    check(out.returncode == 0, out.stderr)
    return [d for d in map(json.loads, out.stdout.splitlines()) if d is not None]


@functools.lru_cache(maxsize=None)
def render(*args):
    """<kind>/<이름> -> 매니페스트. 반환값은 고치지 않음"""
    out = helm(*args)
    check(out.returncode == 0, out.stderr)
    docs = {}
    for doc in yaml_docs(out.stdout):
        key = f"{doc['kind']}/{doc['metadata']['name']}"
        check(key not in docs, f"같은 리소스가 두 번 나옴: {key}")
        docs[key] = doc
    check(docs, "렌더링 결과가 비어 있음")
    return docs


def load(path):
    with open(path, encoding="utf-8") as f:
        docs = yaml_docs(f.read())
    check(len(docs) == 1, f"문서가 하나가 아님: {path}")
    return docs[0]


def leaves(value, prefix=""):
    if isinstance(value, dict) and value:
        out = {}
        for k, v in value.items():
            out.update(leaves(v, f"{prefix}.{k}" if prefix else k))
        return out
    return {prefix: value}


def named(items):
    names = [i.get("name") if isinstance(i, dict) else None for i in items]
    return all(isinstance(n, str) for n in names) and len(set(names)) == len(names)


def diff(a, b, path=()):
    """값이 다른 필드 경로. 한쪽에만 있는 객체와 목록은 끝까지 내려감"""
    if a == b:
        return []
    present = [v for v in (a, b) if v is not MISSING]
    if all(isinstance(v, dict) for v in present):
        x, y = [{} if v is MISSING else v for v in (a, b)]
    elif all(isinstance(v, list) for v in present):
        lists = [[] if v is MISSING else v for v in (a, b)]
        by_name = all(named(v) for v in lists)
        x, y = [{f"[{e['name'] if by_name else i}]": e for i, e in enumerate(v)} for v in lists]
    else:
        return [path]
    found = []
    for k in sorted(set(x) | set(y)):
        found += diff(x.get(k, MISSING), y.get(k, MISSING), path + (k,))
    # 빈 객체와 없음, 순서만 다른 목록
    return found or [path]


def matches(pattern, parts):
    wanted = pattern.split("/")
    return len(wanted) == len(parts) and all(
        re.fullmatch(re.escape(w).replace(r"\*", ".*"), p) for w, p in zip(wanted, parts))


def rule_matches(rule, resource, path):
    return matches(rule["resource"], resource.split("/")) and matches(rule["path"], path)


def rendered_diffs(a, b):
    return [(r, p) for r in sorted(set(a) & set(b)) for p in diff(a[r], b[r])]


def one_sided(a, b):
    return [f"한쪽에만 있음: {r}" for r in sorted(set(a) ^ set(b))]


def violations(a, b):
    rules = load("values-diff-allow.yaml")["rendered"]
    return one_sided(a, b) + [
        f"허용 밖 차이: {r} {'/'.join(p)}" for r, p in rendered_diffs(a, b)
        if not any(rule_matches(rule, r, p) for rule in rules)]


def walk_env(value):
    if isinstance(value, dict):
        for k, v in value.items():
            if k == "env" and isinstance(v, list):
                yield from (e for e in v if isinstance(e, dict) and "name" in e)
            yield from walk_env(v)
    elif isinstance(value, list):
        for v in value:
            yield from walk_env(v)


def inline_secrets(docs):
    found = []
    for resource, doc in docs.items():
        if doc["kind"] == "CustomResourceDefinition":
            continue
        strings = [(k, v) for k, v in (doc.get("data") or {}).items()] if doc["kind"] == "ConfigMap" else []
        for env in walk_env(doc):
            value = env.get("value")
            if value in (None, ""):
                continue
            value = str(value)
            strings.append((env["name"], value))
            if SECRET_WORDS & set(re.split(r"[_.]", env["name"].upper())) and not value.startswith("/"):
                found.append(f"평문 비밀값: {resource} {env['name']}")
        found += [f"주소에 비밀번호: {resource} {name}" for name, value in strings
                  if URL_PASSWORD.search(value)]
    return found


def rejects(args, wanted):
    out = helm(*args)
    check(out.returncode != 0, f"렌더링이 성공함: {' '.join(args)}")
    for w in wanted:
        check(w in out.stderr, f"stderr에 없음: {w}\n{out.stderr}")


def sets(flag, pairs):
    return [a for path, value in pairs for a in (flag, f"{path}={value}")]


def at(path):
    return f"at '/{path.replace('.', '/')}'"


def rejected_lines(args, wanted):
    """경로와 사유가 같은 줄에 있어야 통과"""
    out = helm(*args)
    check(out.returncode != 0, f"렌더링이 성공함: {' '.join(args)}")
    lines = out.stderr.splitlines()
    for path, reason in wanted:
        check(any(at(path) in line and reason in line for line in lines),
              f"stderr에 없음: {at(path)} {reason}\n{out.stderr}")


def render_company():
    render(*COMPANY)


def render_local():
    render(*LOCAL)


def overlay_leaves():
    return leaves(load("values-company.yaml")), leaves(load("values-local.yaml"))


def overlays_have_same_keys():
    company, local = overlay_leaves()
    check(set(company) == set(local), f"한쪽에만 있는 키: {sorted(set(company) ^ set(local))}")


def overlays_hold_only_differences():
    company, local = overlay_leaves()
    same = sorted(k for k in set(company) & set(local) if company[k] == local[k])
    check(not same, f"두 값이 같은 키: {same}")


def company_placeholders_match_site_fixture():
    company, _ = overlay_leaves()
    holes = {k for k, v in company.items() if ".invalid" in json.dumps(v)}
    site = set(leaves(load("tests/fixtures/values/company-site.yaml")))
    check(holes == site, f"자리표시자와 예시 파일의 키가 다름: {sorted(holes ^ site)}")


def company_without_site_values_rejected():
    with open("values-company.yaml", encoding="utf-8") as f:
        body = "".join(line for line in f if not line.startswith("#"))
    names = re.findall(r"[A-Za-z0-9-]+\.invalid", body)
    check(names, "자리표시자가 없음")
    rejects(["-f", "values-company.yaml", "--skip-schema-validation"], ["채우지 않은 자리표시자", *names])


def same_names(*extra):
    found = one_sided(render(*COMPANY, *extra), render(*LOCAL, *extra))
    check(not found, "\n".join(found))


def renders_same_kinds_and_names():
    same_names()


def first_install_renders_same_kinds_and_names():
    same_names("--set", "tags.data=false")


def rendered_differences_allowed():
    found = violations(render(*COMPANY), render(*LOCAL))
    check(not found, "\n".join(found))


def reports_only(local_set, expected):
    found = violations(render(*COMPANY), render(*LOCAL, "--set", local_set))
    base = violations(render(*COMPANY), render(*LOCAL))
    added = [f for f in found if f not in base]
    check(added == [expected], f"{expected} 하나만 보고해야 함. 보고: {added}")


def unlisted_difference_is_reported():
    reports_only(
        "temporal.web.image.pullPolicy=Always",
        "허용 밖 차이: Deployment/bot-platform-temporal-web "
        "spec/template/spec/containers/[temporal-web]/imagePullPolicy")


def missing_resource_is_reported():
    reports_only("opensearch.maxUnavailable=0",
                 "한쪽에만 있음: PodDisruptionBudget/opensearch-cluster-master-pdb")


def allow_rules_all_used():
    found = rendered_diffs(render(*COMPANY), render(*LOCAL))
    unused = [rule for rule in load("values-diff-allow.yaml")["rendered"]
              if not any(rule_matches(rule, r, p) for r, p in found)]
    check(not unused, f"맞는 차이가 없는 규칙: {unused}")


def overlay_keys_take_effect():
    company, local = overlay_leaves()
    pending = [p["key"] for p in load("values-diff-allow.yaml")["pending"]]

    def stable(docs):
        return {k: v for k, v in docs.items() if k != RANDOM}

    base = stable(render(*COMPANY))
    errors = []
    for key in sorted(set(company) & set(local)):
        changed = stable(render(*COMPANY, "--set-json", f"{key}={json.dumps(local[key])}")) != base
        waiting = any(key == p or key.startswith(p + ".") for p in pending)
        if waiting and changed:
            errors.append(f"pending인데 렌더링이 달라짐: {key}")
        elif not waiting and not changed:
            errors.append(f"효과 없음: {key}")
    check(not errors, "\n".join(errors))


def renders_no_secret_values():
    for target in (COMPANY, LOCAL):
        found = [r for r, d in render(*target).items()
                 if d["kind"] == "Secret" and (d.get("data") or d.get("stringData"))]
        check(found == [RANDOM], f"값이 든 Secret: {found}")


def rendered_env_has_no_inline_secret():
    for target in (COMPANY, LOCAL):
        found = inline_secrets(render(*target))
        check(not found, "\n".join(found))
    # 검사기가 평문을 실제로 보고하는지 확인
    broken = copy.deepcopy(render(*LOCAL))
    pod = broken["Deployment/bot-platform-langfuse-web"]["spec"]["template"]["spec"]
    pod["containers"][0]["env"] += [
        {"name": "ZZ_CLIENT_SECRET", "value": "plain"},
        {"name": "ZZ_URL", "value": "http://user:plain@host.example.com"},
    ]
    found = inline_secrets(broken)
    wanted = ["평문 비밀값: Deployment/bot-platform-langfuse-web ZZ_CLIENT_SECRET",
              "주소에 비밀번호: Deployment/bot-platform-langfuse-web ZZ_URL"]
    check(found == wanted, f"넣은 평문 두 개를 보고해야 함. 보고: {found}")


def schema_rejects_plaintext_secret():
    rejected_lines(sets("--set-string", [(p, "x") for p in PLAINTEXT_PATHS]),
                   [(p, "maxLength") for p in PLAINTEXT_PATHS])


def schema_rejects_proxy_credentials():
    urls = [("egress.proxyURL", "http://user:example@proxy.example.com:3128"),
            ("oidc.issuerURL", "https://user:example@idp.example.com"),
            ("postgres.backup.endpointURL", "https://user:example@s3.example.com")]
    rejected_lines(sets("--set-string", urls), [(p, "does not match pattern") for p, _ in urls])


def schema_rejects_malformed_size():
    paths = [f"postgres.clusters.{c}.{k}" for c in CLUSTERS
             for k in ("storageSize", "walStorageSize", "resources.requests.memory", "resources.limits.memory")]
    for value in ("10", "10G", "0Gi"):
        rejected_lines(sets("--set-string", [(p, value) for p in paths]),
                       [(p, "does not match pattern") for p in paths])


def schema_rejects_malformed_retention():
    path = "postgres.backup.retentionPolicy"
    for value in ("35", "5w", "0d"):
        rejected_lines(["--set-string", f"{path}={value}"], [(path, "does not match pattern")])


def schema_rejects_mtls_off():
    rejected_lines(sets("--set", [(p, "false") for p in MTLS_PATHS]),
                   [(p, "value must be true") for p in MTLS_PATHS])


def schema_rejects_raw_temporal_tls():
    path = "temporal.server.config.tls"
    for value in RAW_TLS_VALUES:
        section = next(iter(value))
        rejected_lines([*LOCAL, "--set-json", f"{path}={json.dumps(value)}"],
                       [(path, f"additional properties '{section}' not allowed")])
    # 빈 객체는 values.yaml의 값과 합쳐져 아무것도 바꾸지 않음
    config = "ConfigMap/bot-platform-temporal-config"
    check(render(*LOCAL, "--set-json", f"{path}={{}}")[config] == render(*LOCAL)[config], "빈 객체가 설정을 바꿈")
    rejected_lines([*LOCAL, "--set-json", f"{path}=null"], [(path, "got null, want object")])


def schema_rejects_authorization_bypass():
    server = "temporal.server"
    rejected_lines([*LOCAL, "--set", f"{server}.config.authorization.authorizer=default"],
                   [(f"{server}.config.authorization", "false schema")])
    rejected_lines([*LOCAL, "--set", f"{server}.internal-frontend.enabled=true"],
                   [(f"{server}.internal-frontend.enabled", "value must be false")])
    for key in PINNED_DYNAMIC_CONFIG:
        # 서버는 키를 대소문자 구분 없이 읽음
        for name in (key, key.lower()):
            out = helm(*LOCAL, "--set-json", f"{server}.dynamicConfig={json.dumps({name: [{'value': True}]})}")
            check(out.returncode != 0 and f"at '/temporal/server/dynamicConfig/{name}': false schema" in out.stderr,
                  f"막지 않음: {name}\n{out.stderr}")


def schema_rejects_two_instances():
    paths = [f"postgres.clusters.{c}.instances" for c in CLUSTERS]
    rejected_lines(sets("--set", [(p, 2) for p in paths]), [(p, "value must be one of 1, 3") for p in paths])


def schema_rejects_unknown_platform_key():
    rejected_lines(sets("--set", [(f"{p}.zz_unknown", 1) for p in CLOSED_OBJECTS]),
                   [(p, "additional properties 'zz_unknown' not allowed") for p in CLOSED_OBJECTS])


def private_values_ignored():
    out = run(["git", "check-ignore", "-v", "values-company.private.yaml"])
    check(out.returncode == 0 and out.stdout.startswith(".gitignore:"),
          f".gitignore가 values-company.private.yaml을 무시하지 않음: {out.stdout}{out.stderr}")


TESTS = [
    render_company, render_local, overlays_have_same_keys, overlays_hold_only_differences,
    company_placeholders_match_site_fixture, company_without_site_values_rejected,
    renders_same_kinds_and_names, first_install_renders_same_kinds_and_names,
    rendered_differences_allowed, unlisted_difference_is_reported, missing_resource_is_reported,
    allow_rules_all_used, overlay_keys_take_effect, renders_no_secret_values,
    rendered_env_has_no_inline_secret, schema_rejects_plaintext_secret,
    schema_rejects_proxy_credentials, schema_rejects_malformed_size, schema_rejects_malformed_retention,
    schema_rejects_mtls_off, schema_rejects_raw_temporal_tls, schema_rejects_authorization_bypass,
    schema_rejects_two_instances, schema_rejects_unknown_platform_key, private_values_ignored,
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
