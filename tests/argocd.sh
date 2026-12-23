#!/usr/bin/env bash
# argocd/의 Application과 단계별 렌더링 검사. 클러스터와 네트워크를 쓰지 않음
# 계약: docs/design/tasks/dp-argocd.md
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

for tool in git helm yq python3; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
# Argo CD의 상태 평가는 Lua 5.1 계열
LUA="$(command -v lua5.1 || command -v luajit)" || { echo "lua5.1 또는 luajit 없음" >&2; exit 2; }
export LUA
while read -r name version; do
  [ -f "charts/bot-platform/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build charts/bot-platform 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' charts/bot-platform/Chart.yaml)

PYTHONUTF8=1 python3 - <<'PY'
import functools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

CHART = "charts/bot-platform"
# 사내 값 저장소의 비공개 파일 자리
PRIVATE = "tests/fixtures/values/company-site.yaml"
VALUES_REPO = "https://git.example.com/bot-platform-values.git"
STAGES = ["operators", "data", "services"]
RANDOM = "Secret/bot-platform-s3-sftp-secret"
BUILTIN_GROUPS = {
    "", "apps", "batch", "policy", "rbac.authorization.k8s.io",
    "admissionregistration.k8s.io", "apiextensions.k8s.io", "networking.k8s.io",
    "autoscaling", "storage.k8s.io",
}
# 우산 차트보다 먼저 설치하는 것
PREREQUISITE_GROUPS = {"cert-manager.io"}
# 클라이언트 적용이 객체를 통째로 담는 주석의 크기 상한
ANNOTATION_LIMIT = 262144
AUTO_MERGE = re.compile(
    r"gh\s+pr\s+merge|pulls/[^\n]*?/merge|enablePullRequestAutoMerge|mergePullRequest"
    r"|auto-?merge|git\s+push[^\n]*[\s:]main\b", re.I)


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
        docs = yaml_docs(f.read())
    check(len(docs) == 1, f"문서가 하나가 아님: {path}")
    return docs[0]


def resources(args):
    out = run(args)
    check(out.returncode == 0, out.stderr)
    docs = {}
    for doc in yaml_docs(out.stdout):
        key = f"{doc['kind']}/{doc['metadata']['name']}"
        check(key not in docs, f"같은 리소스가 두 번 나옴: {key}")
        docs[key] = doc
    return docs


def helm_apps(*args):
    return run(["helm", "template", "bot-platform", "argocd/apps", "-n", "argocd", *args])


@functools.lru_cache(maxsize=None)
def apps():
    """단계 이름 -> Application. sync wave 오름차순"""
    out = helm_apps("--set", f"valuesRepo.url={VALUES_REPO}")
    check(out.returncode == 0, out.stderr)
    docs = yaml_docs(out.stdout)
    check(all(d["kind"] == "Application" for d in docs), "Application이 아닌 리소스가 있음")
    docs.sort(key=lambda d: int(d["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"]))
    return {d["metadata"]["name"].removeprefix("bot-platform-"): d for d in docs}


def chart_source(app):
    return next(s for s in app["spec"]["sources"] if "path" in s)


def render_app(app, chart=None):
    """Argo CD가 이 Application으로 적용할 리소스"""
    source = chart_source(app)
    helm = source["helm"]
    args = ["helm", "template", helm["releaseName"], chart or source["path"],
            "-n", app["spec"]["destination"]["namespace"], "--include-crds"]
    for name in helm["valueFiles"]:
        if name.startswith("$values/"):
            args += ["-f", PRIVATE]
        else:
            args += ["-f", os.path.normpath(os.path.join(source["path"], name))]
    with tempfile.NamedTemporaryFile("w", suffix=".json") as inline:
        json.dump(helm["valuesObject"], inline)
        inline.flush()
        return resources(args + ["-f", inline.name])


@functools.lru_cache(maxsize=None)
def stage(name):
    return render_app(apps()[name])


def group(doc):
    version = doc["apiVersion"]
    return version.split("/")[0] if "/" in version else ""


def crds(docs):
    return {k: d for k, d in docs.items() if d["kind"] == "CustomResourceDefinition"}


def sync_waves_order_stages():
    check(list(apps()) == STAGES, f"sync wave 순서가 {STAGES}가 아님: {list(apps())}")
    waves = [a["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"] for a in apps().values()]
    check(len(set(waves)) == len(waves), f"같은 wave를 쓰는 단계가 있음: {waves}")


def crds_come_before_custom_resources():
    served = set(PREREQUISITE_GROUPS)
    used = set()
    for name in apps():
        for key, doc in stage(name).items():
            if group(doc) not in BUILTIN_GROUPS:
                check(group(doc) in served, f"{name}: {key}의 CRD가 앞 단계에 없음")
                used.add(group(doc))
        served |= {d["spec"]["group"] for d in crds(stage(name)).values()}
    check("clickhouse.com" in used, "커스텀 리소스를 하나도 확인하지 못함")


def crds_and_operators_only_in_first_stage():
    check(crds(stage("operators")), "첫 단계에 CRD가 없음")
    for name in STAGES[1:]:
        check(not crds(stage(name)), f"{name}에 CRD가 있음: {sorted(crds(stage(name)))}")


def every_dependency_has_one_stage_tag():
    for dep in load(f"{CHART}/Chart.yaml")["dependencies"]:
        tags = dep.get("tags", [])
        check(len(tags) == 1 and tags[0] in STAGES, f"단계 태그가 하나가 아님: {dep['name']} {tags}")


def stages_split_full_render():
    full = resources([
        "helm", "template", "bot-platform", CHART, "-n", "bot-platform", "--include-crds",
        "-f", "values-company.yaml", "-f", PRIVATE])
    seen = {}
    for name in STAGES:
        for key in stage(name):
            check(key not in seen, f"두 단계에 있음: {key} ({seen.get(key)}, {name}). "
                  "우산 차트 템플릿은 tags로 감쌈")
            seen[key] = name
    check(set(seen) == set(full), f"전체 렌더링과 다름: {sorted(set(full) ^ set(seen))}")


def large_crds_use_server_side_apply():
    large = [k for name in STAGES for k, d in crds(stage(name)).items()
             if len(json.dumps(d, separators=(",", ":"))) > ANNOTATION_LIMIT]
    check(large, "상한을 넘는 CRD가 없으면 이 검사를 다시 볼 것")
    check("ServerSideApply=true" in apps()["operators"]["spec"]["syncPolicy"]["syncOptions"],
          f"ServerSideApply 없이는 적용할 수 없음: {large}")


def apps_sync_without_deleting():
    for name, app in apps().items():
        policy = app["spec"]["syncPolicy"]
        check(policy.get("automated") == {"prune": False, "selfHeal": False},
              f"{name}: automated는 prune, selfHeal 없이 둠")
        check(policy["retry"]["limit"] > 0, f"{name}: 재시도 없음")
        check(not app["metadata"].get("finalizers"), f"{name}: 삭제가 리소스까지 지움")


def apps_share_release_and_read_company_values():
    for name, app in apps().items():
        helm = chart_source(app)["helm"]
        check(helm["releaseName"] == "bot-platform", f"{name}: releaseName")
        check(app["spec"]["destination"]["namespace"] == "bot-platform", f"{name}: namespace")
        check(helm["valueFiles"] == [
            "../../values-company.yaml", "$values/bot-platform/values-company.private.yaml"],
            f"{name}: 값 파일 {helm['valueFiles']}")
        ref = [s for s in app["spec"]["sources"] if s.get("ref") == "values"]
        check([s["repoURL"] for s in ref] == [VALUES_REPO], f"{name}: 값 저장소 소스")


def target_revision_rolls_back_every_app():
    revision = "1234567"
    out = helm_apps("--set", f"valuesRepo.url={VALUES_REPO}", "--set-string",
                    f"targetRevision={revision}")
    check(out.returncode == 0, out.stderr)
    docs = yaml_docs(out.stdout)
    check(len(docs) == len(STAGES), "Application 수")
    for app in docs:
        check(chart_source(app)["targetRevision"] == revision, app["metadata"]["name"])
        ref = next(s for s in app["spec"]["sources"] if "ref" in s)
        check(ref["targetRevision"] == "main", "값 저장소 리비전까지 바뀜")


def placeholder_values_repo_rejected():
    out = helm_apps()
    check(out.returncode != 0 and "채우지 않은 자리표시자" in out.stderr,
          f"자리표시자 주소로 렌더링됨: {out.stderr}")


def root_app_is_manual_and_uses_values_repo():
    root = load("argocd/root.yaml")
    check("syncPolicy" not in root["spec"], "상위 Application은 자동 동기화하지 않음")
    check(root["metadata"]["namespace"] == "argocd", "네임스페이스")
    chart, ref = root["spec"]["sources"]
    check(chart["path"] == "argocd/apps", "path")
    check(chart["helm"]["valueFiles"] == ["$values/bot-platform/argocd.yaml"], "값 파일")
    check(ref["ref"] == "values" and ".invalid/" in ref["repoURL"],
          "사내 값 저장소 주소는 자리표시자여야 함")


def health_check_for_applications_provided():
    data = load("argocd/argocd-cm-health.yaml")["data"]
    lua = data.get("resource.customizations.health.argoproj.io_Application", "")
    check(lua, "Application 상태 평가 설정이 없음")
    cases = [
        ("{}", "Progressing", ""),
        ("{status = {}}", "Progressing", ""),
        ('{status = {health = {status = "Healthy"}}}', "Healthy", ""),
        ('{status = {health = {status = "Progressing"}}}', "Progressing", ""),
        ('{status = {health = {status = "Degraded", message = "sync failed"}}}',
         "Degraded", "sync failed"),
    ]
    for obj, status, message in cases:
        script = (f"obj = {obj}\nlocal function health()\n{lua}\nend\n"
                  "local hs = health()\nio.write(tostring(hs.status), '\\n', hs.message)\n")
        out = run([os.environ["LUA"], "-"], input=script)
        check(out.returncode == 0, f"{obj}: {out.stderr}")
        check(out.stdout == f"{status}\n{message}", f"{obj}: {out.stdout!r}")


def service_bump_changes_only_services_app():
    with tempfile.TemporaryDirectory() as tmp:
        chart = os.path.join(tmp, "bot-platform")
        shutil.copytree(CHART, chart)
        sub = os.path.join(chart, "charts", "sample-service")
        os.makedirs(os.path.join(sub, "templates"))
        with open(os.path.join(sub, "templates", "deployment.yaml"), "w") as f:
            f.write("apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: sample-service\n"
                    "spec:\n  template:\n    spec:\n      containers:\n"
                    "        - name: app\n          image: {{ .Values.image }}\n")

        def bump(version):
            with open(os.path.join(sub, "Chart.yaml"), "w") as f:
                f.write(f"apiVersion: v2\nname: sample-service\nversion: {version}\n")
            meta = load(f"{CHART}/Chart.yaml")
            meta["dependencies"].append({
                "name": "sample-service", "version": version,
                "repository": "oci://registry.example.com/charts", "tags": ["services"]})
            values = load(f"{CHART}/values.yaml")
            values["sample-service"] = {"image": f"registry.example.com/sample:{version}"}
            schema = load(f"{CHART}/values.schema.json")
            schema["properties"]["sample-service"] = {"type": "object"}
            for name, content in (("Chart.yaml", meta), ("values.yaml", values),
                                  ("values.schema.json", schema)):
                with open(os.path.join(chart, name), "w") as f:
                    json.dump(content, f)
            rendered = {n: render_app(a, chart) for n, a in apps().items()}
            for docs in rendered.values():
                docs.pop(RANDOM, None)
            return rendered

        before, after = bump("0.1.0"), bump("0.2.0")
        changed = [n for n in STAGES if before[n] != after[n]]
        check(changed == ["services"], f"바뀐 단계: {changed}")
        check(sorted(after["services"]) == sorted([*stage("services"), "Deployment/sample-service"]),
              "services 단계 내용")


def auto_merge_pattern_matches_paths_with_spaces():
    for line in (
        "gh api -X PUT repos/o/r/pulls/${{ github.event.number }}/merge",
        'gh api -X PUT "repos/o/r/pulls/$(jq .number "$GITHUB_EVENT_PATH")/merge"',
        "gh api -X PUT repos/o/r/pulls/12/merge",
    ):
        check(AUTO_MERGE.search(line), f"잡지 못함: {line}")


def no_auto_merge():
    out = run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"])
    check(out.returncode == 0, out.stderr)
    scanned = [p for p in out.stdout.split("\0")
               if p and not p.endswith(".md") and not p.startswith("tests/")]
    check("argocd/root.yaml" in scanned and ".github/workflows/ci.yml" in scanned,
          "검사 대상 목록이 비었음")
    for path in scanned:
        with open(path, encoding="utf-8") as f:
            found = AUTO_MERGE.search(f.read())
        check(not found, f"자동 병합: {path}: {found and found.group()}")


TESTS = [
    sync_waves_order_stages,
    crds_come_before_custom_resources,
    crds_and_operators_only_in_first_stage,
    every_dependency_has_one_stage_tag,
    stages_split_full_render,
    large_crds_use_server_side_apply,
    apps_sync_without_deleting,
    apps_share_release_and_read_company_values,
    target_revision_rolls_back_every_app,
    placeholder_values_repo_rejected,
    root_app_is_manual_and_uses_values_repo,
    health_check_for_applications_provided,
    service_bump_changes_only_services_app,
    auto_merge_pattern_matches_paths_with_spaces,
    no_auto_merge,
]
failed = 0
for test in TESTS:
    try:
        test()
        print(f"ok {test.__name__}")
    except Exception as e:
        failed += 1
        print(f"FAIL {test.__name__}")
        print(f"  {type(e).__name__}: {e}")
print(f"{len(TESTS)}개 실행, {failed}개 실패")
sys.exit(1 if failed else 0)
PY
