#!/usr/bin/env python3

# bottle_coverage.py
# 索引 × 产物 × 平台的覆盖矩阵：哪个包在哪个平台上缺产物。
#
# 为什么需要：`wave install jq` 在 macOS arm64 上能装，在 Intel Mac 或 Linux 上
# 可能根本没有那个平台的产物 —— 而索引看起来是好的（缺的那条记录压根不存在，
# 客户端只会说「没有可装版本」）。这不是一次性的排查，是每加一个包都要看一眼的账。
#
# （`commands` 里没有对应命令：它是发布维护工具，不是终端用户要跑的东西。）
#
# 用法：
#   python3 scripts/bottle_coverage.py                      # 汇总
#   python3 scripts/bottle_coverage.py --missing linux-arm64 # 列出该平台缺产物的包
#   python3 scripts/bottle_coverage.py --matrix              # 逐包矩阵（只列有缺口的）
#   python3 scripts/bottle_coverage.py --json
#   python3 scripts/bottle_coverage.py --assets /tmp/assets.txt  # 离线：用抓好的清单
#
# 产物清单从 GitHub 拿（`gh api repos/<org>/Bottle/releases`），也接受一份文本：
# 每行 `<包名>|<资产名>,<资产名>`。索引树里**有记录**但产物不存在同样算缺口 ——
# 那会让客户端在下载那一步 404，比「缺记录」更难查。

import argparse
import collections
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
DEFAULT_INFOSOURCE = REPO.parent / "SeaLane"
DEFAULT_REPO = "SummerwaveOrg/Bottle"

PLATFORMS = ("macos-arm64", "macos-amd64", "linux-arm64", "linux-amd64")

# 索引记录名里的平台标签。与 config/platforminfo.py 的词表一致。
TAG_RE = re.compile(r"\.(macos|linux)-(arm64|amd64)$")

# 只给测试用的夹具，本来就没有产物。列在这里而不是「忽略所有 test_*」：
# 将来真有一个叫 testdisk 之类的东西时不能被顺手放过。
FIXTURES = {"test_001", "test_no_sha256", "test_wrong_sha256"}


def fetch_assets(repo):
    """从 GitHub 读每个 release 的资产名：{包名: {资产名}}。"""
    assets = collections.defaultdict(set)
    page = 1
    while True:
        try:
            out = subprocess.run(
                ["gh", "api", f"repos/{repo}/releases?per_page=100&page={page}",
                 "--jq", '.[] | .tag_name + "|" + ([.assets[].name]|join(","))'],
                capture_output=True, text=True, timeout=120)
        except (OSError, subprocess.SubprocessError) as error:
            sys.exit(f"🌊 Error: cannot list releases: {error}")
        if out.returncode != 0:
            sys.exit(f"🌊 Error: gh api failed: {out.stderr.strip()[:200]}")
        lines = [line for line in out.stdout.splitlines() if line.strip()]
        if not lines:
            break
        for line in lines:
            tag, _, names = line.partition("|")
            for name in names.split(","):
                if name:
                    assets[tag].add(name)
        if len(lines) < 100:
            break
        page += 1
    return assets


def read_assets(path):
    assets = collections.defaultdict(set)
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if "|" not in line:
            continue
        tag, _, names = line.partition("|")
        for name in names.split(","):
            if name:
                assets[tag].add(name)
    return assets


def read_index(infosource):
    """{包名: {"kind":…, "records": {(平台, 版本): 资产名}}}"""
    index = {}
    for directory in sorted(Path(infosource).iterdir()):
        if not directory.is_dir() or directory.name.startswith("."):
            continue
        common = directory / f"_{directory.name}@common"
        if not common.is_file():
            continue
        text = common.read_text(encoding="utf-8")
        match = re.search(r'^kind:\s*"([^"]+)"', text, re.M)
        kind = match.group(1) if match else "pkg"
        records = {}
        for record in directory.glob(f"_{directory.name}@*"):
            tag = TAG_RE.search(record.name)
            if not tag:
                continue
            platform = f"{tag.group(1)}-{tag.group(2)}"
            version = record.name.split("@", 1)[1][: -len(tag.group(0))]
            fields = record.read_text(encoding="utf-8")
            filename = re.search(r'^file:\s*"([^"]+)"', fields, re.M)
            records[(platform, version)] = filename.group(1) if filename else ""
        index[directory.name] = {"kind": kind, "records": records}
    return index


def analyse(index, assets):
    """返回 (coverage, missing)。

    coverage: {包名: {平台: 最新版本或 ""}}
    missing:  [(包名, 平台, 原因)]
      · "no record"     索引里没有这个平台的任何记录
      · "no payload"    有记录，但 Bottle 上没有对应产物（客户端会 404）
    """
    import sys as _sys
    _sys.path.insert(0, str(REPO / "lib"))
    sys.path.insert(0, str(REPO / "lib"))
    import versioncompare  # noqa: E402

    coverage, missing = {}, []
    for name, entry in index.items():
        if entry["kind"] != "pkg" or name in FIXTURES:
            continue
        per_platform = {}
        for (platform, version), filename in entry["records"].items():
            per_platform.setdefault(platform, []).append(version)
        row = {}
        for platform in PLATFORMS:
            versions = sorted(per_platform.get(platform, []), key=versioncompare.client_key)
            if not versions:
                row[platform] = ""
                missing.append((name, platform, "no record"))
                continue
            latest = versions[-1]
            expected = f"{name}@{latest}.{platform}.tar.bz2"
            if expected not in assets.get(name, set()):
                row[platform] = ""
                missing.append((name, platform, "no payload"))
                continue
            row[platform] = latest
        coverage[name] = row
    return coverage, missing


def summarise(coverage, missing):
    print(f"🌊 {len(coverage)} package(s) in the index")
    print()
    for platform in PLATFORMS:
        have = sum(1 for row in coverage.values() if row[platform])
        print(f"   {platform:<14} {have:>4} / {len(coverage)}")
    print()
    reasons = collections.Counter(reason for _n, _p, reason in missing)
    if missing:
        print(f"🌊 {len(missing)} gap(s): "
              + ", ".join(f"{reason}={count}" for reason, count in reasons.items()))
        by_platform = collections.Counter(platform for _n, platform, _r in missing)
        for platform in PLATFORMS:
            if by_platform[platform]:
                print(f"   {platform:<14} {by_platform[platform]} package(s) short")
    else:
        print("🌊 No gaps: every package has a payload on every platform")


def matrix(coverage):
    for name in sorted(coverage):
        row = coverage[name]
        gaps = [platform for platform in PLATFORMS if not row[platform]]
        if not gaps:
            continue
        cells = " ".join(f"{platform.replace('-', ':')}={row[platform] or '-'}"
                         for platform in PLATFORMS)
        print(f"{name:<20} {cells}")


def main(argv=None):
    parser = argparse.ArgumentParser(description="Which packages lack a bottle on which platform")
    parser.add_argument("--infosource", default=str(DEFAULT_INFOSOURCE))
    parser.add_argument("--repo", default=DEFAULT_REPO)
    parser.add_argument("--assets", default="", help="offline asset list (<name>|<assets>)")
    parser.add_argument("--missing", default="", help="list packages missing this platform")
    parser.add_argument("--matrix", action="store_true", help="one line per package with a gap")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)

    if not Path(args.infosource).is_dir():
        sys.exit(f"🌊 Error: infosource not found: {args.infosource}")
    assets = read_assets(args.assets) if args.assets else fetch_assets(args.repo)
    index = read_index(args.infosource)
    coverage, missing = analyse(index, assets)

    if args.json:
        print(json.dumps({"coverage": coverage,
                          "missing": [{"package": n, "platform": p, "reason": r}
                                      for n, p, r in missing]}, indent=2))
        return 0
    if args.missing:
        if args.missing not in PLATFORMS:
            sys.exit(f"🌊 Error: unknown platform {args.missing!r}; "
                     f"expected one of {', '.join(PLATFORMS)}")
        picked = [(name, reason) for name, platform, reason in missing if platform == args.missing]
        print(f"🌊 {len(picked)} package(s) without a {args.missing} bottle")
        for name, reason in picked:
            print(f"   {name:<20} {reason}")
        return 0
    if args.matrix:
        matrix(coverage)
        return 0
    summarise(coverage, missing)
    return 0


if __name__ == "__main__":
    sys.exit(main())
