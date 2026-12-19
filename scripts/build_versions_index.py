#!/usr/bin/env python3

# build_versions_index.py
#
# 为「列出版本 / 列出软件包」生成镜像自备的清单。
#
# 为什么需要：设了 SUMMERWAVE_API_DOMAIN 之后，客户端不再问 api.github.com，而是读
#   <api>/versions            一行一个包名
#   <api>/<包名>/versions     一行一个版本记录文件名
#                                         （_jq@1.8.2.macos-arm64 —— 平台标签在名字里）
# infosource 仓库里没有这两类文件 —— 它们本来由 GitHub 的 contents 接口动态算出。
#
# 顺手还写一份 <api>/INDEX.md：根目录有 150 多个包目录，人在网页上翻不动。它**只给人看**，
# 客户端一个字节都不读（机器读 versions）。两者用同一份过滤结果，所以不会互相矛盾。
#
# 关键设计：**只列镜像里真实存在的产物**。索引里有 12 条记录按设计或缺陷拿不到产物
# （test_001 上游已删、ldid 校验值不符等）。若把它们也列进去，用户执行 `wave install ldid`
# 会解析出一个装不上的版本，下载阶段才 404 —— 报错位置离原因太远。宁可让它「没有这个版本」。
#
# 用法：
#   python3 scripts/build_versions_index.py \
#       --infosource /opt/macwaveorg/infosource \
#       --mirror /www/wwwroot/mirror.repohub.top/MacWave

import argparse
import json
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import components  # noqa: E402

components.add_to_sys_path()

import domains  # noqa: E402
import indexrecord  # noqa: E402  —— 别名解析只有一份实现
import versioncompare  # noqa: E402  —— 版本排序只有这一份实现，INDEX.md 不另造一套
from sync_payloads import read_record, records  # noqa: E402

# 0.1.0 起索引是单一命名空间（根下 <名>/_<名>@<版本>.<os>-<arch>），
# 清单只有一份，直接写到索引根。


def version_entry_path(infosource):
    # 清单要写到索引根本身（<api>/versions 与 <api>/<包名>/versions）
    return infosource


def collect(infosource, mirror, keep_missing=False):
    # 扁平命名空间只有一份清单，且**只列软件包**：依赖没有 bin_name，列进 `versions`
    # 只会让 `wave install <依赖名>` 在取 bin_name 时报错。依赖的产物存在性照样检查，
    # 缺了要报出来（那也是镜像该有的东西）。
    tree = {}
    versions_of = {}
    missing = []

    for kind, os_name, arch, name, version, record in records(infosource):
        sha, url, upstream_name = read_record(record)
        if not sha or not url or not upstream_name:
            missing.append(f"{record}（记录字段不全）")
            continue

        filename = domains.payload_filename(name, version, arch, upstream_name,
                                            os_name=os_name)
        if not (mirror / kind / name / filename).is_file():
            missing.append(f"{record}（镜像里没有 {kind}/{name}/{filename}）")
            # keep_missing：镜像按保留策略剪掉了旧产物。记录本身仍然有效 ——
            # 客户端靠它才知道这个版本存在，取不到产物再回退上游（并先问用户）。
            # 不列出来的话，`wave install pkg@老版本` 会在「版本不存在」处失败，
            # 用户拿不到任何可选项。
            if not keep_missing:
                continue

        if kind != "bottle":
            continue

        tree.setdefault(name, []).append(record.name[1:])
        versions_of.setdefault(name, []).append(version)

    return tree, versions_of, missing


def collect_aliases(infosource, packages):
    # 别名声明在 _<包名>@common 的 aliases 字段里；没有快照（catalog.json）的客户端
    # 读索引根这份很小的映射文件（全大写，突出它是人/客户端都会看的根文件）
    # 来解析 `wave install <别名>`。
    # 真实包名永远优先：撞上任何索引目录名（忽略大小写）的别名直接跳过。
    taken = {path.name.casefold() for path in infosource.iterdir() if path.is_dir()}
    mapping = {}
    for name in sorted(packages):
        common = infosource / name / f"_{name}@common"
        if not common.is_file():
            continue
        fields = indexrecord.parse_fields(common.read_text(encoding="utf-8"))
        for alias in fields.get("aliases", []):
            if alias and alias != name and alias.casefold() not in taken \
                    and alias not in mapping:
                mapping[alias] = name
    return mapping


def latest_of(versions):
    # 怪版本号让 sort_key 抛异常时退回字符串序：INDEX.md 只是给人看的，
    # 不值得为一个版本号让整条清单生成失败。
    try:
        return max(versions, key=versioncompare.sort_key)
    except Exception:
        return max(versions)


def write_human_index(directory, packages, versions_of):
    # <api>/INDEX.md：按首字分组的总览表。自动生成，不参与客户端任何逻辑。
    groups = {}
    for name in packages:
        head = name[0]
        groups.setdefault(head if head.isalpha() else "0-9", []).append(name)

    total = sum(len(v) for v in packages.values())
    lines = [
        "# 索引总览",
        "",
        "> 自动生成，请勿手工编辑 —— 由 `scripts/build_versions_index.py` 写出。",
        f"> 共 {len(packages)} 个名字、{total} 条记录；机器请读 `versions`，这里只是给人翻的。",
        "",
    ]
    for head in sorted(groups):
        lines += [f"## {head.upper()}", "",
                  "| 名字 | 版本数 | 最新版本 |", "| --- | ---: | --- |"]
        for name in sorted(groups[head]):
            versions = sorted(set(versions_of.get(name, [])))
            lines.append(f"| `{name}` | {len(versions)} | `{latest_of(versions)}` |")
        lines.append("")

    (directory / "INDEX.md").write_text("\n".join(lines), encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(
        description="Generate the versions lists that a mirror has to serve.")
    parser.add_argument("--infosource", required=True, type=Path,
                        help="path to a checkout of SummerwaveOrg/SeaLane (written in place)")
    parser.add_argument("--mirror", required=True, type=Path,
                        help="mirror root; its bottle/ and deps/ subtrees decide what gets listed")
    parser.add_argument("--keep-missing", action="store_true",
                        help="list records whose payload is absent too (a mirror that prunes "
                             "old payloads still has to advertise the versions)")
    args = parser.parse_args()

    # 单一命名空间之后没有 pkg/ 可判，改认记录本身：根下至少要有 <名>/_<名>@<版本>.*
    if not any(args.infosource.glob("*/_*@*")):
        print(f"🌊 Error: {args.infosource} does not look like the SeaLane index "
              "(no <name>/_<name>@<version>.* record found).")
        return 1
    if not (args.mirror / "bottle").is_dir():
        print(f"🌊 Error: {args.mirror} does not look like a mirror root (no bottle/).")
        return 1

    tree, versions_of, missing = collect(args.infosource, args.mirror, args.keep_missing)

    # 先清掉旧文件，再写新的 —— 顺序不能反。镜像里删掉的产物必须同时从清单里消失，
    # 否则客户端会拿到一个指向已删除文件的版本号，直到下载阶段才 404。
    # 这一步也要在「镜像为空」之前做：空镜像的正确结果就是「一个都没有」，
    # 而不是保留上一次的清单。
    for stale in args.infosource.glob("*/versions"):
        stale.unlink()
    (args.infosource / "versions").unlink(missing_ok=True)
    (args.infosource / "ALIASES.toml").unlink(missing_ok=True)
    (args.infosource / "INDEX.md").unlink(missing_ok=True)

    if not tree:
        print("🌊 Nothing to list: the mirror has no payloads. Lists were cleared.")
        return 1

    packages = tree
    directory = version_entry_path(args.infosource)
    directory.mkdir(parents=True, exist_ok=True)

    (directory / "versions").write_text(
        "".join(f"{name}\n" for name in sorted(packages)))

    for name, entries in packages.items():
        # 包目录一定已存在（记录就在里面），但从空镜像重建时未必，统一补一次。
        (directory / name).mkdir(parents=True, exist_ok=True)
        (directory / name / "versions").write_text(
            "".join(f"{entry}\n" for entry in sorted(entries)))

    aliases = collect_aliases(args.infosource, packages)
    if aliases:
        lines = [
            "# ALIASES.toml — alias = canonical package name (generated; do not edit)",
            "[aliases]",
        ]
        for alias, package in sorted(aliases.items()):
            bare = alias and all(ch.isascii() and (ch.isalnum() or ch in "-_") for ch in alias)
            key = alias if bare else json.dumps(alias)
            lines.append(f"{key} = {json.dumps(package)}")
        (directory / "ALIASES.toml").write_text("\n".join(lines) + "\n")

    total = sum(len(v) for v in packages.values())
    print(f"  {len(packages)} 个包, {total} 条版本")

    write_human_index(directory, packages, versions_of)

    if missing:
        print(f"\n🌊 {len(missing)} 条记录未列入（镜像里没有对应产物）：")
        for line in missing:
            print(f"  - {line}")

    print("\n🌊 Done. 现在可以把 SUMMERWAVE_API_DOMAIN 指向这个 infosource 的对外地址。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
