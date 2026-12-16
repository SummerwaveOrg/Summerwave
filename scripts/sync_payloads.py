#!/usr/bin/env python3

# sync_payloads.py
# 把 infosource 里登记的产物抓下来，按瓶子标签命名，写成一棵树。
#
#   <out>/bottle/<包名>/<包名>@<版本>.<os>-<arch><扩展名>
#   <out>/deps/<依赖名>/<依赖名>@<版本>.<os>-<arch><扩展名>
#
# 平台标签只有一支词表（macos|linux + arm64|amd64，由 config/platforminfo.bottle_tag
# 决定），单远端靠文件名里的标签区分架构，不再按架构分目录。
#
# 这棵树同时是两种东西：
#   1. 上传到 Bottle / Deps 仓库 Release 的内容（CI 用）
#   2. 镜像站 nginx 的根目录（用户自己用 rsync/发布工具同步过去）
#
# 字节原样搬运，不重打包，所以 sha256 必须与索引里写的一致；不一致就报错，
# 不写入 —— 宁可缺一个包，也不要放一个校验不过的文件进去。
#
# 用法：
#   python3 scripts/sync_payloads.py --infosource ../infosource --out ./mirror
#   python3 scripts/sync_payloads.py --infosource ../infosource --out ./mirror --only jq,yq
#   python3 scripts/sync_payloads.py --infosource ../infosource --out ./mirror --kinds bottle
#
# 重复运行是安全的：已经存在且校验通过的文件会跳过。

import argparse
import concurrent.futures as futures
import hashlib
import re
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_DIR = SCRIPT_DIR.parent
sys.path.insert(0, str(SCRIPT_DIR))
import components  # noqa: E402

components.add_to_sys_path()

import domains  # noqa: E402  —— 命名规则只此一份，避免脚本与客户端各写一套
import prune_payloads  # noqa: E402  —— 保留策略（含按包名例外）只那一份

SHA_RE = re.compile(r'^sha256:\s*"([0-9a-f]{64})"\s*$', re.M)
URL_RE = re.compile(r'^url:\s*"([^"]+)"\s*$', re.M)
FILE_RE = re.compile(r'^file:\s*"([^"]+)"\s*$', re.M)

# 索引是单一命名空间，直接放在仓库根下（没有 pkg/、deps/ 之分）。
# 平台与架构编在记录名里：_<名>@<版本>.<os>-<arch>。
# 捕获 os 与 arch 两段：产物名必须按**记录里的 os**生成，不能用本机 os ——
# 在 Linux 镜像站上跑时，macos 记录会被算成 linux 名，与真正的 linux 记录撞成
# 同一个目的地，两个下载线程互相覆盖，校验必然失败并把好文件 unlink 掉。
BOTTLE_TAG_RE = re.compile(r'\.(macos|linux)-(arm64|amd64)$')
NOT_A_PACKAGE = {"docs", "scripts", "LICENSE", "README.md", ".github", ".gitignore"}


KIND_TO_DIR = {"pkg": "bottle", "deps": "deps"}


def _common_kind(common):
    """@common 的 kind → 落盘目录名（pkg→bottle、deps→deps）；判不出返回 None。

    优先读显式的 `kind` 字段。没有该字段时按 `bin_name` / `dep_name` 退回 —— 那是
    加 kind 之前的老索引，仍然能认出来，不至于整批跳过。
    """
    try:
        text = common.read_text()
    except OSError:
        return None
    match = re.search(r'^kind:\s*"([^"]*)"', text, re.M)
    if match:
        return KIND_TO_DIR.get(match.group(1).strip())
    if re.search(r'^dep_name:', text, re.M) and not re.search(r'^bin_name:', text, re.M):
        return "deps"
    if re.search(r'^bin_name:', text, re.M):
        return "bottle"
    return None


def records(infosource):
    # 产出 (kind, os_name, arch, name, version, path)。kind ∈ bottle / deps，来自同目录
    # `@common` 的 `kind` 字段（pkg → bottle，deps → deps）——
    # 0.1.0 起索引是单一扁平命名空间，目录名不带类型，只有这个字段能判断。
    for directory in sorted(p for p in infosource.iterdir()
                            if p.is_dir() and p.name not in NOT_A_PACKAGE
                            and not p.name.startswith(".")):
        common = directory / f"_{directory.name}@common"
        kind = _common_kind(common)
        if kind is None:
            continue
        for record in sorted(directory.glob("_*@*")):
            if record.name.endswith("@common"):
                continue
            # _<名字>@<版本>.<os>-<arch>
            stem = record.name[1:]
            name, _, version_tag = stem.partition("@")
            match = BOTTLE_TAG_RE.search(version_tag)
            if not name or not version_tag or not match:
                continue
            os_name = match.group(1)
            arch = match.group(2)
            version = BOTTLE_TAG_RE.sub("", version_tag)
            yield kind, os_name, arch, name, version, record


def read_record(path):
    text = path.read_text()
    sha = SHA_RE.search(text)
    url = URL_RE.search(text)
    fil = FILE_RE.search(text)
    return (sha.group(1) if sha else "",
            url.group(1) if url else "",
            fil.group(1) if fil else "")


def sha256_of(path):
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fetch(url, destination, timeout=60, attempts=3):
    import requests

    partial = destination.with_suffix(destination.suffix + ".part")
    destination.parent.mkdir(parents=True, exist_ok=True)

    for attempt in range(1, attempts + 1):
        try:
            with requests.get(url, stream=True, timeout=timeout) as response:
                if response.status_code != 200:
                    return f"HTTP {response.status_code}"
                with open(partial, "wb") as stream:
                    for chunk in response.iter_content(1 << 16):
                        stream.write(chunk)
            partial.replace(destination)
            return ""
        except Exception as error:
            partial.unlink(missing_ok=True)
            if attempt == attempts:
                return str(error)[:120]
    return "download failed"


def sync_one(job, out_dir, overwrite, source):
    kind, os_name, arch, name, version, record = job
    sha, url, upstream_name = read_record(record)

    if not sha:
        return ("error", f"{record}: no sha256")
    if not url:
        return ("error", f"{record}: no url")
    if not upstream_name:
        return ("error", f"{record}: no file field (run backfill_file_field.py first)")

    filename = domains.payload_filename(name, version, arch, upstream_name,
                                        os_name=os_name)
    destination = out_dir / kind / name / filename

    if source == "payload":
        # 从我们自己的存储（Bottle / Deps 的 Release）取，不再打扰上游。
        # 香港镜像站用它同步：链路是 香港→GitHub，与大陆出口无关。
        url = domains.payload_url(kind, name, filename)

    if destination.exists() and not overwrite:
        if sha256_of(destination) == sha:
            return ("skip", str(destination))
        # 内容不对就重下：磁盘上这份是坏的，留着只会让人以为已经同步好了
        destination.unlink()

    problem = fetch(url, destination)
    if problem:
        return ("error", f"{destination}: {problem}")

    actual = sha256_of(destination)
    if actual != sha:
        destination.unlink()
        return ("error", f"{destination}: sha256 mismatch (want {sha[:12]}, got {actual[:12]})")

    return ("ok", str(destination))


def retention_filter(jobs, keep_versions, overrides=None):
    """Drop the versions the mirror's retention policy would prune right after.

    Without this step 5 downloads old versions that step 5.5 deletes again (#15):
    measured ~10 GB of download per run for zero net change, and the pruned list
    grows with every index update.

    Runs the very same selection as `prune_payloads.plan()` — per
    (package, os, arch) group, newest `keep_versions` versions kept, with the
    per-package overrides (`KEEP_OVERRIDES`) applied. Index records are never
    touched: only *which payload to fetch* is trimmed.
    """
    if keep_versions <= 0:
        return jobs
    effective = dict(prune_payloads.KEEP_OVERRIDES)
    if overrides:
        effective.update(overrides)

    groups = {}
    for job in jobs:
        _kind, os_name, arch, name, version, _path = job
        groups.setdefault((name, os_name, arch), []).append(job)

    kept = []
    for key, items in groups.items():
        keep = effective.get(key[0], keep_versions)
        ordered = sorted(items,
                         key=lambda job: prune_payloads.newest_first(job[4])(job[4]),
                         reverse=True)
        kept.extend(ordered[:keep])
    return kept


def parse_overrides(values):
    """--keep-package NAME=N → {NAME: N}（与 prune_payloads 的约定一致）。"""
    overrides = {}
    for item in values:
        name, sep, value = item.partition("=")
        if not sep or not name or not value.isdigit() or int(value) < 1:
            raise SystemExit(f"🌊 Error: --keep-package wants NAME=N (N >= 1), got {item!r}")
        overrides[name] = int(value)
    return overrides


def main():
    parser = argparse.ArgumentParser(description="Fetch and lay out MacWave 4.0 payloads.")
    parser.add_argument("--infosource", required=True, type=Path,
                        help="path to a checkout of SummerwaveOrg/SeaLane")
    parser.add_argument("--out", required=True, type=Path,
                        help="output tree; its bottle/ and deps/ subdirs are what a mirror serves")
    parser.add_argument("--kinds", default="bottle,deps",
                        help="comma separated: bottle, deps (default: both)")
    parser.add_argument("--only", default="",
                        help="comma separated package/dependency names to limit the run")
    parser.add_argument("--skip", default="",
                        help="comma separated names to leave out (known-bad index records)")
    parser.add_argument("--jobs", type=int, default=8)
    parser.add_argument("--overwrite", action="store_true",
                        help="re-download even when the file is already correct")
    parser.add_argument("--keep-versions", type=int, default=0,
                        help="only fetch payloads within the newest N versions per "
                             "(package, os, arch) — the mirror's retention policy. "
                             "0 = fetch everything")
    parser.add_argument("--keep-package", action="append", default=[], metavar="NAME=N",
                        help="per-package override of --keep-versions (repeatable)")
    parser.add_argument("--source", choices=("upstream", "payload"), default="upstream",
                        help="upstream: fetch from the url recorded in the index (CI); "
                             "payload: fetch from our own Release/mirror (a mirror box)")
    args = parser.parse_args()

    if not any(args.infosource.glob("*/_*@common")):
        print(f"🌊 Error: {args.infosource} does not look like the infosource repository "
              f"(expected <name>/_<name>@common).")
        return 1

    wanted_kinds = {kind.strip() for kind in args.kinds.split(",") if kind.strip()}
    only = {name.strip() for name in args.only.split(",") if name.strip()}
    skip = {name.strip() for name in args.skip.split(",") if name.strip()}

    # --skip 是给「索引里本身就坏的记录」用的：它们的 sha256 与上游不符、或者上游已经 404。
    # 这类记录进不了镜像 —— 拿它去比对只会在每次同步时制造同样的失败，而失败信息
    # 又会淹没真正的问题。跳过它们，让同步结果只剩「该成功却失败」的那些。
    skipped = sorted({job[3] for job in records(args.infosource)
                      if job[0] in wanted_kinds and job[3] in skip})

    jobs = [job for job in records(args.infosource)
            if job[0] in wanted_kinds
            and (not only or job[3] in only)
            and job[3] not in skip]

    if skipped:
        print(f"🌊 Skipping by request: {', '.join(skipped)}")

    overrides = parse_overrides(args.keep_package)
    before = len(jobs)
    jobs = retention_filter(jobs, args.keep_versions, overrides)
    if len(jobs) != before:
        print(f"🌊 Retention: fetching {len(jobs)} of {before} artifact(s) "
              f"(newest {args.keep_versions} per package/platform; the rest is pruned anyway)")

    if not jobs:
        print("🌊 Nothing to do: no matching records.")
        return 0

    print(f"🌊 {len(jobs)} artifact(s) → {args.out}")

    counts = {"ok": 0, "skip": 0, "error": 0}
    failures = []

    with futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        for status, detail in pool.map(
                lambda job: sync_one(job, args.out, args.overwrite, args.source), jobs):
            counts[status] += 1
            if status == "error":
                failures.append(detail)
            elif status == "ok":
                print(f"  ↓ {detail}")

    print(f"\n🌊 fetched {counts['ok']}, already present {counts['skip']}, failed {counts['error']}")

    for detail in failures:
        print(f"  ❌ {detail}")

    if counts["error"]:
        print("🌊 Fix the failures above; a missing or unverified file must not reach a mirror.")
        return 1

    print(f"🌊 Mirror root: {args.out}")
    print("🌊   SUMMERWAVE_BOTTLE_DOMAIN=<该目录对外地址>/bottle")
    print("🌊   SUMMERWAVE_DEPS_DOMAIN=<该目录对外地址>/deps")
    return 0


if __name__ == "__main__":
    sys.exit(main())
