#!/usr/bin/env python3

# fill_missing_artifacts.py
# 「索引里已经有、Bottle 里还没有」的产物，一次性补齐：重打 → 上传 → 回填 sha256/file。
#
# 为什么需要它：SeaLane 的自动更新器每天把上游新版本写进索引（只有 sha256/file/url），
# 但**产物不会自己出现**。于是合并那种 PR 之后：
#   * `mirror-sync.sh` 的第 5 步会失败（缺产物就是失败项），cron 报 rc=1；
#   * 客户端 `wave install <名>` 能查到版本，安装时 404。
# 以前这一步靠人一条条跑 prepare_bottle，188 条就走了一晚上。这个脚本把它变成一条命令。
#
# 用法：
#   python3 scripts/fill_missing_artifacts.py                 只报告（默认，不写任何东西）
#   python3 scripts/fill_missing_artifacts.py --apply          真的打 + 上传 + 回填
#   python3 scripts/fill_missing_artifacts.py --apply --jobs 4
#   python3 scripts/fill_missing_artifacts.py --only age,uv    只处理这几个包
#
# 之后还要两步（脚本不做，因为都要人看一眼）：
#   git -C ../SeaLane commit && git push      # 回填后的索引
#   ssh <镜像> /root/mirror-sync/sync-run.sh  # 同步产物与 versions 清单
#
# 记住：这一条命令只能补「上游本来就有对应产物」的包。上游只发源码的包
# （没有 macOS 二进制）会被 prepare_bottle 拦下并提示去 SummerwaveOrg/Ports 加端口 ——
# 那是另一件事，不能指望自动补。

import argparse
import hashlib
import json
import pathlib
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
REPO = SCRIPT_DIR.parent
sys.path.insert(0, str(SCRIPT_DIR))

import components  # noqa: E402

components.add_to_sys_path()

import platforminfo  # noqa: E402
from sync_payloads import read_record, records  # noqa: E402

DEFAULT_INFOSOURCE = REPO.parent / "SeaLane"
DEFAULT_BOTTLE_REPO = "SummerwaveOrg/Bottle"

# `sync_payloads.records()` 里软件包这一类叫 `bottle`（它是产物仓库的名字），
# 而 `prepare_bottle --kind` 认的是 `pkg` / `deps`。两个词表在这里对一次，
# 别把它们混着用 —— 混的结果是「一条都不缺」，因为过滤条件永远不成立。
KIND_ALIASES = {"bottle": "pkg", "pkg": "pkg", "deps": "deps"}

lock = threading.Lock()


def release_assets(repo):
    """<包名> -> 该 release 里已有的资产名集合。"""
    assets, page = {}, 1
    while True:
        raw = subprocess.run(
            ["gh", "api", f"repos/{repo}/releases?per_page=100&page={page}"],
            capture_output=True, text=True).stdout
        batch = json.loads(raw or "[]")
        if not batch:
            break
        for item in batch:
            assets[item["tag_name"]] = {a["name"] for a in item["assets"]}
        if len(batch) < 100:
            break
        page += 1
    return assets


def known_bad(infosource):
    path = SCRIPT_DIR / "known-bad-records.txt"
    if not path.is_file():
        path = infosource / "scripts" / "known-bad-records.txt"
    if not path.is_file():
        return set()
    return {line.strip() for line in path.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.startswith("#")}


def find_missing(infosource, assets, kinds):
    """[(kind, 平台, 架构, 包名, 版本, 期望文件名)]"""
    skip = known_bad(infosource)
    missing = []
    for kind, os_name, arch, name, version, record in records(infosource):
        kind = KIND_ALIASES.get(kind, kind)
        if kind not in kinds or name in skip:
            continue
        _sha, _url, upstream = read_record(record)
        if not upstream:
            continue
        # 期望产物名必须与 prepare_bottle 的 repacked_name() 一致：**一律 .tar.bz2**。
        # 不能从上游文件名推扩展名 —— 上游是裸可执行文件（cloudflared-fips-linux-amd64
        # 这种）时，payload_suffix 会给出空串，于是这里去找一个不带扩展名的产物，
        # 而 prepare_bottle 实际写的是 .tar.bz2：报告说缺、构建说成了、上传找不到文件。
        filename = (f"{name}@{version}."
                    f"{platforminfo.bottle_tag(arch, os_name=os_name)}.tar.bz2")
        if filename not in assets.get(name, set()):
            missing.append((kind, os_name, arch, name, version, filename))
    return sorted(set(missing))


def build_one(item, out_dir, cache, tsv, log, allow_apple_third_party=False, no_smoke=False):
    kind, os_name, arch, name, version, filename = item
    target = out_dir / filename
    if target.is_file():
        # 上一轮已经打出来了（这个脚本随时可以中断重跑）：直接记进 tsv，别再打一遍
        sha = hashlib.sha256(target.read_bytes()).hexdigest()
        with lock:
            with tsv.open("a", encoding="utf-8") as handle:
                handle.write("\t".join((kind, name, version, arch, filename, sha)) + "\n")
        return True
    with lock:
        print(f"== {kind} {name}@{version} {os_name}-{arch}", flush=True)
    cmd = [sys.executable, str(SCRIPT_DIR / "prepare_bottle.py"),
           "--kind", kind, "--name", name, "--version", version,
           "--arch", arch, "--source", "auto", "--out", str(out_dir)]
    if cache:
        cmd += ["--cache", str(cache)]
    if os_name != "macos":
        cmd += ["--os", os_name]
    if allow_apple_third_party:
        cmd += ["--allow-apple-third-party"]
    if no_smoke:
        cmd += ["--no-smoke"]
    done = subprocess.run(cmd, capture_output=True, text=True)
    if done.returncode != 0:
        with lock:
            with log.open("a", encoding="utf-8") as handle:
                handle.write(f"### {name}@{version} {os_name}-{arch}\n")
                handle.write(done.stdout[-1500:] + "\n" + done.stderr[-1500:] + "\n")
        return False
    # prepare_bottle 只在 --all 批处理里写 tsv，单条构建这条路不写 —— 这里自己补一行。
    # 少了它，「产物已上传」与「索引还是旧 file/sha256」就会错位：客户端下到的字节与
    # 索引里的校验值对不上，而索引本身看起来完全正常。
    if tsv and target.is_file():
        sha = hashlib.sha256(target.read_bytes()).hexdigest()
        with lock:
            with tsv.open("a", encoding="utf-8") as handle:
                handle.write("\t".join((kind, name, version, arch, filename, sha)) + "\n")
    return True


def upload(row_groups, out_dir, repo, create_missing):
    """按包名分组上传；release 不存在就建（产物仓库是「一个包一个 release」）。

    返回 (uploaded, failures)：uploaded 是**确实上传成功**的产物文件名集合。
    回填索引只认这一份 —— 某个包上传失败时，它的记录不能指向不存在的字节。
    """
    uploaded = set()
    failures = []
    for name, files in sorted(row_groups.items()):
        existing = subprocess.run(["gh", "release", "view", name, "--repo", repo],
                                  capture_output=True, text=True)
        if existing.returncode != 0:
            if not create_missing:
                failures.append((name, "release does not exist"))
                continue
            subprocess.run(["gh", "release", "create", name, "--repo", repo,
                            "--title", name, "--notes", f"{name}"], capture_output=True)
        done = subprocess.run(["gh", "release", "upload", name, "--repo", repo,
                               *files, "--clobber"], cwd=out_dir, capture_output=True, text=True)
        if done.returncode != 0:
            failures.append((name, done.stderr.strip()[-200:]))
        else:
            uploaded.update(files)
            print(f"   uploaded {name}: {len(files)}")
    return uploaded, failures


def filter_uploaded_rows(tsv_path, uploaded):
    """从 tsv 里挑出产物**确实上传成功**的行；没上传的不许回填索引。"""
    rows, skipped = [], 0
    for line in tsv_path.read_text(encoding="utf-8").splitlines():
        fields = line.split("\t")
        if len(fields) == 6 and fields[4] in uploaded:
            rows.append(line)
        else:
            skipped += 1
    return rows, skipped


def main():
    parser = argparse.ArgumentParser(
        description="Build/upload artifacts for index records that have none yet.")
    parser.add_argument("--infosource", default=str(DEFAULT_INFOSOURCE))
    parser.add_argument("--repo", default=DEFAULT_BOTTLE_REPO)
    parser.add_argument("--out", default="/tmp/prebuilt")
    parser.add_argument("--cache", default="/tmp/summerwave-cache/bottle")
    parser.add_argument("--tsv", default="/tmp/prebuilt-missing.tsv")
    parser.add_argument("--log", default="/tmp/fill-missing.log")
    parser.add_argument("--kinds", default="pkg",
                        help="comma separated: pkg,deps (deps 默认不动)")
    parser.add_argument("--only", default="", help="comma separated package names")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("--apply", action="store_true",
                        help="真的打、上传、回填（默认只报告）")
    parser.add_argument("--no-upload", action="store_true",
                        help="只构建，不上传，也不回填索引")
    parser.add_argument("--allow-apple-third-party", action="store_true",
                        help="pass through to prepare_bottle: accept payloads that link an "
                             "Apple system library (libiconv et al). Some upstream macOS "
                             "builds do, and the static audit otherwise rejects them")
    parser.add_argument("--no-smoke", action="store_true",
                        help="pass through to prepare_bottle: skip running every executable "
                             "(needed for packages with interactive/GUI launchers)")
    args = parser.parse_args()

    infosource = pathlib.Path(args.infosource)
    if not infosource.is_dir():
        sys.exit(f"🌊 Error: infosource not found: {infosource}")

    kinds = {k.strip() for k in args.kinds.split(",") if k.strip()}
    only = {k.strip() for k in args.only.split(",") if k.strip()}

    print("🌊 reading the release assets …", flush=True)
    assets = release_assets(args.repo)
    missing = [item for item in find_missing(infosource, assets, kinds)
               if not only or item[3] in only]

    if not missing:
        print("🌊 Nothing missing: every record has an artifact.")
        return 0

    print(f"🌊 {len(missing)} artifact(s) missing:")
    for _kind, os_name, arch, name, version, filename in missing:
        print(f"   {name}@{version} {os_name}-{arch}  ->  {filename}")

    if not args.apply:
        print("\n🌊 Dry run: nothing was built. Re-run with --apply to do it.")
        return 0

    out_dir = pathlib.Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)
    tsv = pathlib.Path(args.tsv)
    log = pathlib.Path(args.log)
    tsv.unlink(missing_ok=True)
    log.unlink(missing_ok=True)

    print(f"\n🌊 building with {args.jobs} job(s) …", flush=True)
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        results = list(pool.map(
            lambda item: build_one(item, out_dir, args.cache, tsv, log,
                                   args.allow_apple_third_party, args.no_smoke), missing))
    failed = [item for item, ok in zip(missing, results) if not ok]
    print(f"🌊 built {len(missing) - len(failed)}, failed {len(failed)}")
    if failed:
        print(f"   详见 {log}")

    uploaded = set()
    if not args.no_upload:
        # 部分构建失败也要上传成功的那些；否则下次重跑时这些产物还要再打一遍，
        # 而且索引回填会被整批拖住。只有上传成功的产物才允许回填索引。
        groups = {}
        for _kind, _os_name, _arch, name, _version, filename in missing:
            if (out_dir / filename).is_file():
                groups.setdefault(name, []).append(filename)
        if groups:
            print(f"\n🌊 uploading {sum(len(v) for v in groups.values())} file(s) "
                  f"to {args.repo} …", flush=True)
            uploaded, problems = upload(groups, out_dir, args.repo, create_missing=True)
            for name, error in problems:
                print(f"   ❌ {name}: {error}")
            if problems:
                failed.extend(problems)
    else:
        print("\n🌊 --no-upload: skipping upload and index write-back.", flush=True)

    if tsv.is_file() and uploaded:
        rows, skipped = filter_uploaded_rows(tsv, uploaded)
        print("\n🌊 writing sha256/file back into the index …")
        if skipped:
            print(f"   skipped {skipped} row(s) whose artifact was not uploaded")
        if rows:
            uploaded_tsv = tsv.with_name(tsv.name + ".uploaded")
            uploaded_tsv.write_text("\n".join(rows) + "\n", encoding="utf-8")
            subprocess.run([sys.executable, str(SCRIPT_DIR / "apply_rebuilt_records.py"),
                            "--tsv", str(uploaded_tsv), "--prebuilt", str(out_dir), "--apply"],
                           check=False)

    print("\n🌊 Next:")
    print(f"   git -C {infosource} commit -am 'feat(index): 回填新版本的 sha256/file' && git push")
    print("   ssh <镜像> /root/mirror-sync/sync-run.sh")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
