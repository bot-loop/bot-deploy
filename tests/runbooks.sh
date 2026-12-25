#!/usr/bin/env bash
# Postgres 장애 런북 검사. 컨테이너를 띄우지 않음. helm, yq, python3 필요
#   호출 경보마다 런북 절차가 하나, 절차마다 호출 경보가 하나. 색인 표(docs/runbooks/postgres/README.md)도 같은 짝
#   색인에서 닿지 않는 런북, 깨진 링크, 문법이 틀린 명령 블록이 없음
# 경보는 차트가 렌더링한 규칙에서 읽음. Compose는 같은 alerts/postgres.yaml을 읽음(tests/pg-monitor.sh가 대조)
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

chart=charts/bot-platform
for tool in helm yq python3; do
  command -v "$tool" >/dev/null || { echo "${tool} 없음" >&2; exit 2; }
done
while read -r name version; do
  [ -f "$chart/charts/${name}-${version}.tgz" ] ||
    { echo "helm dependency build $chart 먼저 실행" >&2; exit 2; }
done < <(yq '.dependencies[] | .name + " " + .version' "$chart/Chart.yaml")

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

# rules <이름> <helm 인자>...: 렌더링한 ConfigMap에서 Prometheus 규칙을 뽑음
rules() {
  local name=$1
  shift
  helm template bot-platform "$chart" -n bot-platform "$@" >"$tmp/$name.yaml" 2>"$tmp/$name.err" ||
    { cat "$tmp/$name.err" >&2; return 1; }
  yq -o=json -I0 'select(.kind == "ConfigMap") | .data // {} | to_entries | .[] |
    select(.value | test("(?m)^groups:")) | .value | from_yaml' "$tmp/$name.yaml" >"$tmp/$name.rules"
}
company=(-f values-company.yaml -f tests/fixtures/values/company-site.yaml)
# 대기 데이터센터에만 있는 경보
standby=(--set workloads.enabled=false --set "postgres.replica.self=remote,postgres.replica.peer=main,postgres.replica.primary=main"
  --set "postgres.replica.peerStore.endpointURL=https://main.example.com:9443,postgres.replica.peerStore.bucket=main-backup"
  --set "postgres.replica.peerStore.endpointCIDRs={192.0.2.10/32}")
rules local -f values-local.yaml && rules company "${company[@]}" && rules standby "${company[@]}" "${standby[@]}" || exit 1

failed=0
PYTHONUTF8=1 python3 - "$tmp" <<'PY' || failed=1
import glob
import json
import os
import re
import subprocess
import sys

ROOT = "docs/runbooks"
INDEX = f"{ROOT}/postgres/README.md"
SECTION = "호출 경보"


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def pages(folder):
    """렌더링한 규칙의 호출 등급 경보. 등급은 규칙의 severity 라벨"""
    found = set()
    for path in glob.glob(f"{folder}/*.rules"):
        for line in read(path).splitlines():
            for group in json.loads(line)["groups"]:
                found |= {r["alert"] for r in group["rules"]
                          if "alert" in r and r.get("labels", {}).get("severity") == "page"}
    return found


def prose(text):
    return re.sub(r"^ *```.*?^ *```", "", text, flags=re.M | re.S)


def procedures(alerts, docs):
    """제목이 경보 이름 하나인 절이 그 경보의 절차. {경보: [파일]}"""
    out = {}
    for path, text in docs.items():
        for name in re.findall(r"^#{2,6} +(\w+) *$", prose(text), flags=re.M):
            if name in alerts or re.fullmatch(r"Postgres[A-Z]\w+", name):
                out.setdefault(name, []).append(path)
    return out


def index_rows(text):
    parts = re.split(rf"^## {SECTION} *$", text, flags=re.M)
    if len(parts) != 2:
        return []
    section = re.split(r"^## ", parts[1], flags=re.M)[0]
    return re.findall(r"^\| `(\w+)` \| \[[^\]]+\]\(([^)]+)\) \|$", section, flags=re.M)


def pair_errors(alerts, docs):
    errors = []
    found = procedures(alerts, docs)
    if not alerts:
        errors.append("호출 경보를 하나도 읽지 못함")
    errors += [f"런북 절차가 없는 호출 경보: {a}" for a in sorted(alerts - set(found))]
    errors += [f"호출 경보가 아닌 절차: {a}({', '.join(p)})" for a, p in sorted(found.items()) if a not in alerts]
    errors += [f"절차가 여럿인 경보: {a}({', '.join(p)})" for a, p in sorted(found.items()) if len(p) > 1]

    rows = index_rows(docs[INDEX])
    names = [name for name, _ in rows]
    errors += [f"색인에 없는 호출 경보: {a}" for a in sorted(alerts - set(names))]
    errors += [f"호출 경보가 아닌 색인: {a}" for a in sorted(set(names) - alerts)]
    errors += [f"색인에 여러 번 나옴: {a}" for a in sorted({n for n in names if names.count(n) > 1})]
    for name, link in rows:
        target, _, anchor = link.partition("#")
        path = os.path.normpath(os.path.join(os.path.dirname(INDEX), target))
        if anchor != name.lower() or path not in found.get(name, []):
            errors.append(f"색인의 링크가 그 경보의 절차가 아님: {name} -> {link}")
    return errors


def orphan_errors(docs):
    links = {os.path.normpath(os.path.join(os.path.dirname(INDEX), link.partition("#")[0]))
             for link in re.findall(r"\]\(([^)\s]+)\)", prose(docs[INDEX]))}
    return [f"색인에서 닿지 않는 런북: {p}" for p in sorted(docs) if p != INDEX and p not in links]


def shell_errors(docs):
    errors = []
    for path, text in docs.items():
        for indent, body in re.findall(r"^( *)```sh\n(.*?)^ *```", text, flags=re.M | re.S):
            code = "\n".join(line[len(indent):] for line in body.splitlines()) + "\n"
            out = subprocess.run(["bash", "-n"], input=code, capture_output=True, text=True)
            if out.returncode:
                errors.append(f"{path}: 문법이 틀린 명령\n{out.stderr}{code}")
    return errors


def self_test(alerts, docs):
    """검사가 망가진 사본을 거부하는지. 사례마다 기대하는 문구가 나와야 함"""
    name = "PostgresWalArchiveStale"
    page = f"{ROOT}/postgres/wal-archive-failure.md"
    row = next(line for line in docs[INDEX].splitlines(keepends=True) if line.startswith(f"| `{name}`"))

    def changed(path, old, new):
        assert old in docs[path], f"{path}: {old}"
        return {**docs, path: docs[path].replace(old, new, 1)}

    def index(old, new):
        return changed(INDEX, old, new)

    cases = [
        ("새 호출 경보", pair_errors(alerts | {"PostgresNew"}, docs), "런북 절차가 없는 호출 경보: PostgresNew"),
        ("새 호출 경보, 색인", pair_errors(alerts | {"PostgresNew"}, docs), "색인에 없는 호출 경보: PostgresNew"),
        ("없어진 경보", pair_errors(alerts - {name}, docs), f"호출 경보가 아닌 절차: {name}"),
        ("없어진 경보, 색인", pair_errors(alerts - {name}, docs), f"호출 경보가 아닌 색인: {name}"),
        ("경보 없음", pair_errors(set(), docs), "하나도 읽지 못함"),
        ("절차 삭제", pair_errors(alerts, changed(page, f"## {name}\n", "## 다른 제목\n")), f"런북 절차가 없는 호출 경보: {name}"),
        ("절차 중복", pair_errors(alerts, changed(page, f"## {name}\n", f"## {name}\n\n### {name}\n")), f"절차가 여럿인 경보: {name}"),
        ("색인 행 삭제", pair_errors(alerts, index(row, "")), f"색인에 없는 호출 경보: {name}"),
        ("색인 행 중복", pair_errors(alerts, index(row, row + row)), f"색인에 여러 번 나옴: {name}"),
        ("다른 경보의 앵커", pair_errors(alerts, index("#postgreswalarchivestale", "#postgreswalarchiveneversucceeded")), f"절차가 아님: {name}"),
        ("다른 파일의 링크", pair_errors(alerts, index("wal-archive-failure.md#postgreswalarchivestale", "disk-full.md#postgreswalarchivestale")), f"절차가 아님: {name}"),
        ("닿지 않는 런북", orphan_errors({**docs, f"{ROOT}/postgres/new.md": "# 새 런북\n"}), "닿지 않는 런북: docs/runbooks/postgres/new.md"),
        ("틀린 명령", shell_errors({**docs, page: docs[page] + "\n```sh\nfor x in; do\n```\n"}), "문법이 틀린 명령"),
    ]
    return [f"자체 검사 실패: 「{label}」을 거부하지 않음" for label, errors, want in cases
            if not any(want in e for e in errors)]


ALERTS = pages(sys.argv[1])
DOCS = {p: read(p) for p in sorted(glob.glob(f"{ROOT}/**/*.md", recursive=True))}
NEW = {p: t for p, t in DOCS.items() if p.startswith(f"{ROOT}/postgres/")}
problems = 0
for title, errors in (
    (f"호출 경보 {len(ALERTS)}개와 런북이 하나씩 대응", pair_errors(ALERTS, DOCS)),
    (f"색인에서 런북 {len(DOCS) - 1}개에 닿음", orphan_errors(DOCS)),
    ("명령 블록의 문법", shell_errors(NEW)),
    ("망가진 사본을 거부함", self_test(ALERTS, DOCS)),
):
    problems += bool(errors)
    print(f"FAIL {title}" if errors else f"ok {title}")
    for e in errors:
        print("    " + e.replace("\n", "\n    "))
sys.exit(1 if problems else 0)
PY

find docs/runbooks -name '*.md' -print0 | xargs -0 tests/doc-links.sh || failed=1
[ "$failed" = 0 ] || { echo "런북 검사 실패"; exit 1; }
echo "모두 통과"
