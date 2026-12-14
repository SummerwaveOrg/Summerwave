#!/usr/bin/env python3

# prune_payloads.py
# 镜像保留策略：每个包在每个平台上只留最新的 N 个版本，其余产物删掉。
#
# 为什么需要：bottle 只增不删（多版本共存是设计前提），于是镜像的体积随每次索引
# 更新单调上涨 —— 实测每天 0.7–1 GB，40 GB 的盘两个月就满。而流量侧的实际情况是
# **绝大多数历史版本从来没人下载**（某次统计：16 GB 里 800 个文件、10.4 GB 从未被
# 命中）。保留策略把「盘」和「实际需求」对齐。
#
# 删掉的后果由客户端兜住：`wave install pkg@老版本` 在镜像上取不到产物时，会提示并
# 询问是否回退到索引记录里的上游地址（见 pkg/pkginstaller.confirm_upstream_fallback）。
# 索引记录本身不删 —— 只有产物删，版本清单仍然完整，客户端才知道那个版本存在。
#
# 只处理 bottle/：deps/ 是依赖，一个依赖通常只有一个版本，而且体积小、删了会让
# 已有的安装无法重装。宁可留着。
#
# 用法：
#   python3 scripts/prune_payloads.py --mirror /www/wwwroot/mirror.repohub.top/Summerwave --keep-versions 3
#   python3 scripts/prune_payloads.py --mirror <root> --keep-versions 1 --dry-run
#   python3 scripts/prune_payloads.py --mirror <root> --keep-versions 3 --json
#
# 退出码：0 成功（含「没有可删的」）；1 删某个文件失败。

import argparse
import json
import re
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import components  # noqa: E402

components.add_to_sys_path()

import versioncompare  # noqa: E402  —— 版本排序只此一份

# 按包名的例外。默认每个包都按 --keep-versions 留；这里的包另有配额。
#
# ollama：单个产物 1.7–1.9 GB（自带 CUDA 两套 cuBLAS），留 3 个版本就是 5.7 GB，
# 而实际情况是多数人装机就装最新版、旧版几乎没人要。2026-12 这台 40 GB 的镜像站
# 上 ollama 六个产物合计 11 GB —— 不减一个都放不下。
# 只有一份：write_mirror_policy.py 直接读这张表，写进 mirror.json 的策略与这里一致。
KEEP_OVERRIDES = {"ollama": 1}


# <名>@<版本>.<os>-<arch><扩展名>
ASSET_RE = re.compile(
    r"^(?P<name>[^@/]+)@(?P<version>.+)\.(?P<os>macos|linux)-(?P<arch>arm64|amd64)"
    r"(?P<ext>\..+)?$"
)


def newest_first(key):
    """版本的「新到旧」排序键。怪版本号让 sort_key 抛异常时退回字符串序 ——
    为一两个畸形版本号让整轮清理失败不值得，而字符串序最坏也只是多留/多删一个。"""
    def order(version):
        try:
            return (0, versioncompare.sort_key(version))
        except Exception:
            return (1, version)
    return order


def collect(mirror, only_platform=None):
    """{ (包名, os, arch): [(版本, 路径), …] }，只看 bottle/。"""
    groups = {}
    bottle = mirror / "bottle"
    if not bottle.is_dir():
        return groups
    for package_dir in sorted(bottle.iterdir()):
        if not package_dir.is_dir():
            continue
        for asset in package_dir.iterdir():
            if not asset.is_file():
                continue
            match = ASSET_RE.match(asset.name)
            if not match:
                continue
            platform = f"{match['os']}-{match['arch']}"
            if only_platform and platform != only_platform:
                continue
            key = (match["name"], match["os"], match["arch"])
            groups.setdefault(key, []).append((match["version"], asset))
    return groups


def keep_for(name, keep_versions, overrides):
    """这个包在该平台上留几个版本：按包名的例外优先，否则用全局的那个数。"""
    return overrides.get(name, keep_versions)


def plan(groups, keep_versions, overrides=None):
    """返回 [(路径, 版本, 大小), …]：按保留策略该删掉的那些。"""
    effective = dict(KEEP_OVERRIDES)
    if overrides:
        effective.update(overrides)
    doomed = []
    for key, items in sorted(groups.items()):
        keep = keep_for(key[0], keep_versions, effective)
        # 新→旧；同版本多份（不该有）按路径名稳定排序
        ordered = sorted(items, key=lambda item: (newest_first(item[0])(item[0]), item[1].name),
                         reverse=True)
        for version, path in ordered[keep:]:
            try:
                size = path.stat().st_size
            except OSError:
                size = 0
            doomed.append((path, version, size))
    return doomed


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Keep only the newest N payloads per package and platform.")
    parser.add_argument("--mirror", required=True, type=Path,
                        help="mirror root; its bottle/ subdirectory is pruned")
    parser.add_argument("--keep-versions", required=True, type=int,
                        help="versions to keep per (package, os, arch); 1 is the minimum")
    parser.add_argument("--platform", default=None,
                        choices=("macos-arm64", "macos-amd64", "linux-arm64", "linux-amd64"),
                        help="only prune this platform (default: all)")
    parser.add_argument("--keep-package", action="append", default=[], metavar="NAME=N",
                        help="per-package override of --keep-versions, e.g. ollama=1; "
                             "repeatable. Defaults come from KEEP_OVERRIDES in this file")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--json", action="store_true", help="machine-readable summary")
    args = parser.parse_args(argv)

    if args.keep_versions < 1:
        print("🌊 Error: --keep-versions must be at least 1; "
              "use 0 to mean 'keep everything' at the caller instead", file=sys.stderr)
        return 2
    if not args.mirror.is_dir():
        print(f"🌊 Error: {args.mirror} is not a directory", file=sys.stderr)
        return 2

    overrides = {}
    for item in args.keep_package:
        name, sep, value = item.partition("=")
        if not sep or not name or not value.isdigit() or int(value) < 1:
            print(f"🌊 Error: --keep-package wants NAME=N (N >= 1), got {item!r}",
                  file=sys.stderr)
            return 2
        overrides[name] = int(value)

    groups = collect(args.mirror, args.platform)
    doomed = plan(groups, args.keep_versions, overrides)

    removed = 0
    freed = 0
    failures = []
    for path, _version, size in doomed:
        if args.dry_run:
            removed += 1
            freed += size
            continue
        try:
            path.unlink()
            removed += 1
            freed += size
        except OSError as error:
            failures.append(f"{path}: {error}")

    effective = dict(KEEP_OVERRIDES)
    effective.update(overrides)
    summary = {
        "groups": len(groups),
        "keep_versions": args.keep_versions,
        "package_overrides": effective,
        "removed": removed,
        "freed_bytes": freed,
        "dry_run": args.dry_run,
        "failures": failures,
    }
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    else:
        verb = "would remove" if args.dry_run else "removed"
        print(f"🌊 {len(groups)} package/platform group(s), keeping the newest "
              f"{args.keep_versions} version(s)")
        for name, keep in sorted(effective.items()):
            print(f"🌊   {name}: keeps {keep} (per-package override)")
        print(f"🌊 {verb} {removed} payload(s), {freed / 2**30:.2f} GiB")
        for failure in failures:
            print(f"  ❌ {failure}")
    return 0 if not failures else 1


if __name__ == "__main__":
    sys.exit(main())
