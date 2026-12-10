#!/usr/bin/env python3

# audit_payload_signatures.py
# 线上产物（bottle / deps）的签名体检：把每个载荷下下来，对里面**每一个** Mach-O
# 跑 `codesign --verify --strict`。
#
# 为什么需要它：签名只在缺页时校验，一个签坏的库可以静静躺在瓶子里几个月，直到某条
# 代码路径第一次摸到那一页 —— 内核当场 SIGKILL 整个进程。2026-12-10 就是这样炸的：
# ncurses@6.6 的 libtinfo 在 repack 时改了字节没重签，任何 `import readline` 的
# python3 都变成 `zsh: killed`，而 `python3 --help` 完全正常（`-h` 在解释器初始化
# 之前就退出了），排查方向被带偏很久。
#
# 判据必须是 `--strict`：不带它时 codesign 只看 CodeDirectory 的结构和页表，
# 不逐页比对哈希，正好漏掉这一类。
#
# 用法：
#   python3 scripts/audit_payload_signatures.py                 # 全部 macOS 记录
#   python3 scripts/audit_payload_signatures.py --only ncurses,icu
#   python3 scripts/audit_payload_signatures.py --limit 20 --jobs 4
#   python3 scripts/audit_payload_signatures.py --json
#
# 退出码：0 = 全部有效；1 = 有坏的（见输出）；2 = 用法错误。

import argparse
import concurrent.futures
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_DIR = SCRIPT_DIR.parent
DEFAULT_INFOSOURCE = REPO_DIR.parent / "SeaLane"
DEFAULT_BOTTLE_REPO = "SummerwaveOrg/Bottle"
DEFAULT_DEPS_REPO = "SummerwaveOrg/Deps"

MACHO_MAGICS = (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe",
                b"\xfe\xed\xfa\xcf", b"\xfe\xed\xfa\xce")


def parse_record(path):
    """索引记录是 `键: "值"` 的逐行文本；只取我们关心的几个键。"""
    fields = {}
    for raw in path.read_text(errors="replace").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or ":" not in line:
            continue
        key, value = line.split(":", 1)
        fields[key.strip()] = value.strip().strip('"')
    return fields


def records(infosource, kinds):
    """产出 (kind, name, version, os, arch, fields)。os/arch 从记录文件名里取。"""
    for kind in kinds:
        for package_dir in sorted(infosource.iterdir()):
            if not package_dir.is_dir():
                continue
            for record in sorted(package_dir.glob("_*")):
                if record.name.endswith("@common"):
                    continue
                stem = record.name.lstrip("_")
                if "@" not in stem:
                    continue
                _name, rest = stem.split("@", 1)
                if "." not in rest:
                    continue
                version, suffix = rest.rsplit(".", 1)
                if "-" not in suffix:
                    continue
                os_name, arch = suffix.rsplit("-", 1)
                yield kind, package_dir.name, version, os_name, arch, parse_record(record)


def asset_url(kind, name, version, os_name, arch, filename, bottle_repo, deps_repo):
    repo = bottle_repo if kind == "pkg" else deps_repo
    tag = name
    quoted = filename.replace("@", "%40")
    return f"https://github.com/{repo}/releases/download/{tag}/{quoted}"


def download(url, dest):
    result = subprocess.run(
        # --max-time 与 --speed-time 都是必需的：校园网/公共 Wi-Fi 上偶尔会有一个
        # 连接建立成功却再也不传字节的对端，只给 --connect-timeout 会一直挂着。
        ["curl", "-fsSL", "--proto", "=https", "--retry", "2",
         "--connect-timeout", "20", "--max-time", "600",
         "--speed-limit", "1024", "--speed-time", "60",
         "-o", str(dest), url],
        capture_output=True, text=True, errors="replace")
    return result.returncode == 0


def macho_files(root):
    for path in root.rglob("*"):
        if path.is_symlink() or not path.is_file():
            continue
        try:
            with open(path, "rb") as handle:
                if handle.read(4) not in MACHO_MAGICS:
                    continue
        except OSError:
            continue
        yield path


def verify(path):
    """返回 None 表示签名有效，否则返回 codesign 的第一行抱怨。"""
    result = subprocess.run(["codesign", "--verify", "--strict", str(path)],
                            capture_output=True, text=True, errors="replace")
    if result.returncode == 0:
        return None
    detail = (result.stderr or "").strip().splitlines()
    return detail[-1] if detail else "codesign --verify --strict 失败"


def audit_one(job, keep_dir=None):
    kind, name, version, os_name, arch, fields, bottle_repo, deps_repo = job
    filename = fields.get("file", "")
    if not filename:
        return {"package": name, "version": version, "os": os_name, "arch": arch,
                "status": "skip", "detail": "记录没有 file 字段"}

    work = Path(keep_dir) if keep_dir else Path(tempfile.mkdtemp(prefix="audit-sig-"))
    work.mkdir(parents=True, exist_ok=True)
    arch_ip = work / filename
    url = asset_url(kind, name, version, os_name, arch, filename, bottle_repo, deps_repo)
    try:
        if not download(url, archive_path := arch_ip):
            return {"package": name, "version": version, "os": os_name, "arch": arch,
                    "status": "missing", "detail": f"取不到 {url}"}

        extracted = work / "x"
        extracted.mkdir(exist_ok=True)
        try:
            with tarfile.open(archive_path) as archive:
                archive.extractall(extracted, filter="data")
        except (tarfile.TarError, OSError) as error:
            return {"package": name, "version": version, "os": os_name, "arch": arch,
                    "status": "skip", "detail": f"解不开：{error}"}

        broken = []
        total = 0
        for path in macho_files(extracted):
            total += 1
            problem = verify(path)
            if problem:
                broken.append((str(path.relative_to(extracted)), problem))
        if not total:
            return {"package": name, "version": version, "os": os_name, "arch": arch,
                    "status": "skip", "detail": "没有 Mach-O"}
        if broken:
            return {"package": name, "version": version, "os": os_name, "arch": arch,
                    "status": "broken", "detail": f"{len(broken)}/{total} 个签名无效",
                    "files": broken[:20]}
        return {"package": name, "version": version, "os": os_name, "arch": arch,
                "status": "ok", "detail": f"{total} 个 Mach-O"}
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main(argv):
    parser = argparse.ArgumentParser(description="线上产物签名体检（codesign --verify --strict）")
    parser.add_argument("--infosource", type=Path, default=DEFAULT_INFOSOURCE)
    parser.add_argument("--kinds", default="pkg", help="逗号分隔：pkg,deps")
    parser.add_argument("--os", default="macos", help="逗号分隔；all = 不限")
    parser.add_argument("--only", default="", help="逗号分隔的包名")
    parser.add_argument("--limit", type=int, default=0, help="只查前 N 条")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--bottle-repo", default=os.environ.get("SUMMERWAVE_BOTTLE_REPO", DEFAULT_BOTTLE_REPO))
    parser.add_argument("--deps-repo", default=os.environ.get("SUMMERWAVE_DEPS_REPO", DEFAULT_DEPS_REPO))
    args = parser.parse_args(argv[1:])

    if shutil.which("codesign") is None:
        print("🌊 codesign 只在 macOS 上有；这个体检只能在 Darwin 上跑", file=sys.stderr)
        return 2
    if not args.infosource.is_dir():
        print(f"🌊 Error: infosource 不存在：{args.infosource}", file=sys.stderr)
        return 2

    kinds = [k.strip() for k in args.kinds.split(",") if k.strip()]
    wanted_os = {"all"} if args.os == "all" else {o.strip() for o in args.os.split(",") if o.strip()}
    only = {n.strip() for n in args.only.split(",") if n.strip()}

    jobs = []
    for kind, name, version, os_name, arch, fields in records(args.infosource, kinds):
        if wanted_os != {"all"} and os_name not in wanted_os:
            continue
        if only and name not in only:
            continue
        jobs.append((kind, name, version, os_name, arch, fields,
                     args.bottle_repo, args.deps_repo))
    if args.limit:
        jobs = jobs[:args.limit]
    if not jobs:
        print("🌊 没有匹配的记录", file=sys.stderr)
        return 2

    print(f"🌊 体检 {len(jobs)} 条记录（{args.jobs} 并发）", file=sys.stderr)
    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        for result in pool.map(audit_one, jobs):
            results.append(result)
            if not args.json:
                mark = {"ok": "✅", "broken": "❌", "missing": "⚠️ ", "skip": "· "}[result["status"]]
                print(f"  {mark} {result['package']}@{result['version']}."
                      f"{result['os']}-{result['arch']}  {result['detail']}", flush=True)

    broken = [r for r in results if r["status"] == "broken"]
    if args.json:
        print(json.dumps({"total": len(results), "broken": broken,
                          "results": results}, ensure_ascii=False, indent=2))
    else:
        tally = {}
        for result in results:
            tally[result["status"]] = tally.get(result["status"], 0) + 1
        print()
        print(f"  有效 {tally.get('ok', 0)} · 无效 {len(broken)} · "
              f"取不到 {tally.get('missing', 0)} · 跳过 {tally.get('skip', 0)}")
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
