#!/usr/bin/env bash
# 마크다운 문서의 상대 링크(파일, 제목 앵커)를 검사. http 링크는 네트워크를 쓰지 않으려고 대상에서 뺌.
# postgres-shared-request.md는 요구 항목 11개가 postgres.md의 요구 표와 같은지도 검사
set -euo pipefail
[ $# -gt 0 ] || { echo "사용법: $0 <문서.md>..." >&2; exit 2; }

PYTHONUTF8=1 python3 - "$@" <<'PY'
import os
import re
import sys
from urllib.parse import unquote

REQUEST = "postgres-shared-request.md"
SOURCE = "postgres.md"
SECTION = "사내 공용 PG 요구 조건"
ITEMS = 11


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def prose(text):
    return re.sub(r"^```.*?^```", "", text, flags=re.M | re.S)


def anchors(text):
    seen, out = {}, set()
    for title in re.findall(r"^#{1,6} +(.+?) *$", prose(text), flags=re.M):
        slug = re.sub(r"[^\w\- ]", "", title.lower()).replace(" ", "-")
        n = seen.get(slug, 0)
        seen[slug] = n + 1
        out.add(f"{slug}-{n}" if n else slug)
    return out


def link_errors(path, text):
    errors = []
    for link in re.findall(r"\]\(([^)\s]+)\)", prose(text)):
        if re.match(r"[a-z][a-z0-9+.-]*:", link):
            continue
        target, _, anchor = unquote(link).partition("#")
        target = os.path.join(os.path.dirname(path), target) if target else path
        if not os.path.exists(target):
            errors.append(f"없는 파일: {link}")
        elif anchor and anchor not in anchors(text if target == path else read(target)):
            errors.append(f"없는 앵커: {link}")
    return errors


def rows(text, heading):
    """제목 아래 첫 표의 (항목, 요구) 목록"""
    parts = re.split(rf"^## {re.escape(heading)} *$", text, flags=re.M)
    if len(parts) != 2:
        return []
    table = re.search(r"(?:^\|.*\n?)+", re.split(r"^## ", parts[1], flags=re.M)[0], flags=re.M)
    if not table:
        return []
    lines = table.group().splitlines()[2:]
    return [tuple(c.strip() for c in line.split("|")[1:3]) for line in lines]


def item_errors(source, text):
    wanted = rows(source, SECTION)
    got = rows(text, "요구 항목")
    errors = []
    if len(wanted) != ITEMS:
        errors.append(f"{SOURCE} 요구 표가 {len(wanted)}행. {ITEMS}행이어야 함")
    if len(got) != ITEMS:
        errors.append(f"회신 표가 {len(got)}행. {ITEMS}행이어야 함")
    errors += [f"회신 표에 없거나 원본과 다름: {r[0]}" for r in wanted if r not in got]
    return errors


def self_test(path, source, text):
    """검사가 망가진 사본을 실제로 거부하는지 확인. 사례마다 검사 하나만 걸림"""
    item, requirement = rows(text, "요구 항목")[0]
    row = re.search(rf"^\| {re.escape(item)} \|.*\n", text, flags=re.M).group()
    changed = text.replace(requirement, requirement + " 변경", 1)
    source_short = re.sub(rf"^\| {re.escape(item)} \|.*\n", "", source, count=1, flags=re.M)
    cases = {
        "원본과 다른 요구 문장": (source, changed),
        "회신 표의 남는 행": (source, text.replace(row, row + "| 추가 | 추가 | | |\n", 1)),
        "원본에서 빠진 항목": (source_short, text),
    }
    for name, _ in rows(text, "요구 항목"):
        dropped = re.sub(rf"^\| {re.escape(name)} \|.*\n", "", text, count=1, flags=re.M)
        cases[f"「{name}」 행 누락"] = (source, dropped)
    errors = [f"자체 검사 실패: 통과함: {k}" for k, v in cases.items() if not item_errors(*v)]
    for link in (f"{SOURCE}#없는-제목", "없는-파일.md"):
        if not link_errors(path, text + f"\n[x]({link})\n"):
            errors.append(f"자체 검사 실패: 깨진 링크가 통과함: {link}")
    return errors


failed = False
for path in sys.argv[1:]:
    text = read(path)
    errors = link_errors(path, text)
    if os.path.basename(path) == REQUEST:
        source = read(os.path.join(os.path.dirname(path), SOURCE))
        errors += item_errors(source, text) or self_test(path, source, text)
    for e in errors:
        print(f"{path}: {e}", file=sys.stderr)
    failed = failed or bool(errors)
    if not errors:
        print(f"ok {path}")
sys.exit(1 if failed else 0)
PY
