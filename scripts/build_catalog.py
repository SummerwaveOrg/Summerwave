#!/usr/bin/env python3

# build_catalog.py
#
# 把整棵索引投影成**一个** JSON 文件，给客户端与图形界面当本地索引用。
#
# 为什么需要：客户端现在回答一次 `wave info` 要取三份文件（`<名>/versions`、版本
# 记录、`@common`），而图形界面把 Browse 页铺开就是几百次这样的取件。索引本身只有
# 274 KB（183 个包），一次取全、之后全部本地读，比逐文件按需取快两个数量级，
# 而且是**原子的** —— 不会拼出「新的 versions + 旧的记录」这种半个状态。
#
# 产物：
#   <out>              完整目录（默认 <infosource>/catalog.json）
#   <out 去 .json>.sha256   同一份的哈希，客户端下载后校验（传输损坏挡在这里）
#
# 里面每个包放两样东西：
#   meta      @common 的字段（des / hom / lic / aut / bin_name / kind）
#   versions  `<版本>.<os>-<arch>` → 该版本记录的字段（sha256 / file / url /
#             min_os / relocated / install / deps）
# 加上 latest（按 lib/versioncompare.py 排序，与 `wave info` 显示的同一个值）。
#
# 关键：**只收镜像里真的有产物的版本**（给了 --mirror 时）。理由与
# build_versions_index.py 相同 —— 列了却下不到，报错位置离原因太远。
#
# 输出必须**可复现**：键排序、紧凑分隔、不写随机量。`generated_at` 与 `index_commit`
# 是唯一的时间/来源标记，`--check` 时忽略它们，只比 packages（CI 用它盯漂移）。
#
# 用法：
#   python3 scripts/build_catalog.py --infosource ../SeaLane --mirror <镜像根>
#   python3 scripts/build_catalog.py --infosource ../SeaLane --check

import argparse
import hashlib
import json
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

import components  # noqa: E402

components.add_to_sys_path()

import domains  # noqa: E402
import indexrecord  # noqa: E402
import versioncompare  # noqa: E402
from sync_payloads import read_record, records  # noqa: E402

SCHEMA = 1
META_KEYS = ("des", "hom", "lic", "aut", "bin_name", "kind", "aliases")
VERSION_KEYS = ("sha256", "file", "url", "min_os", "relocated", "install", "deps")


def index_commit(infosource):
    """索引树是 git 检出的就记下提交号，不是就留空。"""
    try:
        out = subprocess.run(["git", "-C", str(infosource), "rev-parse", "HEAD"],
                             capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return ""
    return out.stdout.strip() if out.returncode == 0 else ""


def tag_of(version, os_name, arch):
    # 记录名里平台标签在版本后面：_jq@1.8.2.macos-arm64
    return f"{version}.{os_name}-{arch}"


def collect(infosource, mirror):
    """返回 (packages, skipped)。skipped 是「索引里有、但镜像里没有产物」的记录。"""
    packages = {}
    skipped = []
    plain_versions = {}     # 包名 → {1.0, 1.1}：latest 从这里算，不能从标签里切

    for kind, os_name, arch, name, version, record in records(infosource):
        sha, url, upstream = read_record(record)
        if not sha or not url or not upstream:
            skipped.append(f"{record.name}（记录字段不全）")
            continue
        # records() 产出的 kind 已经是**落盘目录名**（bottle / deps），见
        # sync_payloads.KIND_TO_DIR；记录里写的是 pkg / deps，两者别混。
        directory = kind
        if mirror is not None:
            filename = domains.payload_filename(name, version, arch, upstream,
                                                os_name=os_name)
            if not (mirror / directory / name / filename).is_file():
                skipped.append(f"{record.name}（镜像里没有 {directory}/{name}/{filename}）")
                continue

        fields = indexrecord.parse_fields(record.read_text(encoding="utf-8"))
        version_fields = {key: fields[key] for key in VERSION_KEYS if key in fields}
        version_fields["kind"] = "pkg" if directory == "bottle" else "deps"
        entry = packages.setdefault(name, {"meta": {}, "versions": {}})
        entry["versions"][tag_of(version, os_name, arch)] = version_fields
        plain_versions.setdefault(name, set()).add(version)

    for name, entry in packages.items():
        common = infosource / name / f"_{name}@common"
        if common.is_file():
            meta = indexrecord.parse_fields(common.read_text(encoding="utf-8"))
            entry["meta"] = {key: meta[key] for key in META_KEYS if key in meta}
        # latest 给 GUI 显示「最新版本」。排序只有一份实现（lib/versioncompare.py），
        # 与 `wave info` 显示的同一个值；版本号里可能带多个点，所以用收集时记下的
        # 原始版本串，不从 `<版本>.<os>-<arch>` 这种标签里切。
        try:
            entry["latest"] = versioncompare.get_max_version(
                sorted(plain_versions.get(name, ()))) or ""
        except Exception:
            entry["latest"] = ""

    ordered = {name: packages[name] for name in sorted(packages)}
    for entry in ordered.values():
        entry["versions"] = {tag: entry["versions"][tag] for tag in sorted(entry["versions"])}
    return ordered, skipped


def render(packages, commit, generated_at):
    document = {
        "schema": SCHEMA,
        "generated_at": generated_at,
        "index_commit": commit,
        "packages": packages,
    }
    # 紧凑、无缩进、键已排序 —— 两次生成同一份索引必须得到逐字节相同的文件，
    # 否则客户端每次都要重下，ETag 也失去意义。
    return json.dumps(document, ensure_ascii=False, separators=(",", ":"), sort_keys=True)


def check(path, packages, skipped):
    """比对现有文件与新算出来的 packages，只报告差异，不写盘。"""
    if not path.is_file():
        print(f"🌊 Error: {path} does not exist; nothing to check", file=sys.stderr)
        return 1
    try:
        existing = json.loads(path.read_text(encoding="utf-8"))
    except ValueError as error:
        print(f"🌊 Error: {path} is not valid JSON: {error}", file=sys.stderr)
        return 1

    old = existing.get("packages", {})
    if old == packages:
        print(f"🌊 OK: catalog is up to date ({len(packages)} package(s))")
        return 0

    added = sorted(set(packages) - set(old))
    removed = sorted(set(old) - set(packages))
    changed = sorted(name for name in set(old) & set(packages) if old[name] != packages[name])
    print(f"🌊 Error: {path} is stale", file=sys.stderr)
    for label, names in (("added", added), ("removed", removed), ("changed", changed)):
        if names:
            shown = ", ".join(names[:8])
            more = f" (+{len(names) - 8})" if len(names) > 8 else ""
            print(f"🌊   {label}: {shown}{more}", file=sys.stderr)
    if skipped:
        print(f"🌊   {len(skipped)} record(s) have no payload", file=sys.stderr)
    print("🌊 Next      rerun without --check to refresh it", file=sys.stderr)
    return 1


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Project the whole index into one catalog.json for local use.")
    parser.add_argument("--infosource", required=True, help="index tree (SeaLane checkout)")
    parser.add_argument("--mirror", default="", help="mirror root; only list versions "
                        "whose payload really exists there")
    parser.add_argument("--out", default="", help="output path (default <infosource>/catalog.json)")
    parser.add_argument("--check", action="store_true",
                        help="compare an existing catalog with the index; do not write")
    parser.add_argument("--generated-at", default="", help="override the timestamp (tests)")
    args = parser.parse_args(argv)

    infosource = Path(args.infosource).resolve()
    if not infosource.is_dir():
        sys.exit(f"🌊 Error: infosource not found: {infosource}")
    mirror = Path(args.mirror).resolve() if args.mirror else None
    if mirror is not None and not mirror.is_dir():
        sys.exit(f"🌊 Error: mirror root not found: {mirror}")

    out = Path(args.out).resolve() if args.out else infosource / "catalog.json"

    packages, skipped = collect(infosource, mirror)
    if not packages:
        sys.exit("🌊 Error: no packages collected; the infosource looks wrong")

    if args.check:
        return check(out, packages, skipped)

    generated_at = args.generated_at
    if not generated_at:
        import datetime
        generated_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    body = render(packages, index_commit(infosource), generated_at) + "\n"
    out.parent.mkdir(parents=True, exist_ok=True)
    # 先写临时文件再 rename：服务器上可能正好有客户端在取，不能让它读到半个文件
    scratch = out.with_suffix(out.suffix + ".tmp")
    scratch.write_text(body, encoding="utf-8")
    scratch.replace(out)

    digest = hashlib.sha256(body.encode("utf-8")).hexdigest()
    sidecar = out.with_suffix("")
    sidecar = sidecar.with_name(sidecar.name + ".sha256")
    sidecar.write_text(f"{digest}  {out.name}\n", encoding="utf-8")

    versions = sum(len(entry["versions"]) for entry in packages.values())
    print(f"🌊 catalog   {out} ({len(body)} bytes, {len(packages)} package(s), "
          f"{versions} version(s))")
    print(f"🌊 sha256    {digest}  ({sidecar.name})")
    if skipped:
        print(f"🌊 warn      {len(skipped)} record(s) skipped (no payload in the mirror)")
        for line in skipped[:5]:
            print(f"🌊           {line}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
