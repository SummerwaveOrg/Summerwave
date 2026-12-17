#!/usr/bin/env python3

# audit_min_os.py
# 回答一个问题：**这些产物到底能不能在 macOS 15 上跑？**
#
# 为什么要单独一个工具：`selfbuilt_check.sh --max-minos` 只查自建端口（十几个包），
# 而绝大多数产物是上游的 / conda 重打的（几百个），那部分的 minos 从来没人看过。
# 而它恰恰是「能装、跑起来就炸」最隐蔽的一种死法 —— 装的时候一切正常。
#
# 读什么：
#   * Mach-O 的 `LC_BUILD_VERSION.minos`（arm64 用 `LC_VERSION_MIN_MACOSX` 的更老）
#   * 没有 minos 的（脚本、纯数据）跳过，不算问题
#
# 两种用法：
#   1. 对着镜像跑（在服务器上执行；镜像里放的是 .tar.bz2，直接读归档里的头部）
#        python3 scripts/audit_min_os.py --mirror /www/wwwroot/mirror.repohub.top/Summerwave
#      只查 `*.macos-<arch>.tar.*` 那一半 —— linux 的 ELF 没有 Mach-O 头，查不了。
#      结果按「文件名 + sha256」缓存在 .min-os-cache.json，重复跑只算新文件。
#   2. 对着一个解开的包目录跑（检查单个产物，开发时最方便）
#        python3 scripts/audit_min_os.py --tree /tmp/x/Shore/python3/3.15.2
#
# 判据（**不是**「minos 高于地板就报错」—— 那会把合法的包也判成坏）：
#
# 判据只有一条主轴：**产物能不能在我们的地板上跑**（arm64 15.0 / amd64 12.0）。
#
#   minos ≤ 地板                     → 通过。这是绝大多数包，也是我们承诺的底线。
#   minos > 地板，且记录声明 ≥ minos  → 通过。声明是给用户的契约：`min_os: "26.0"`
#                                      的包在 15 上装不上，客户端会提示，诚实。
#   minos > 地板，且记录没声明        → 问题。谎报兼容性 —— 用户装上才崩。
#   minos > 地板，且声明 < minos      → 问题。说的和做的不一致，比没声明更糟。
#
# 注意地板以下不许挑刺：记录声明 10.12 而产物要 11.0，只影响 10.13 那批早就
# 停更的机器，不在我们承诺范围内，报了也只是噪音。
#
# 地板与 SummerwaveOrg/Ports 的 scripts/build-env.sh 同一组值。
#
# 注意：minos ≤ 地板只是**必要条件**。它能证明「没声明要更新的系统」，
# 但证明不了「在旧系统上真的能跑」—— 那需要真机（或 CI 的固定版本 runner）。
# 两者是两层，别混。

import argparse
import hashlib
import json
import os
import struct
import sys
import tarfile
from pathlib import Path

# 与 SummerwaveOrg/Ports 的 scripts/build-env.sh 同一组值。改那里时这里一起改。
FLOOR = {"arm64": "15.0", "amd64": "12.0"}

MACHO_MAGICS = {
    "feedface", "feedfacf", "cefaedfe", "cffaedfe", "cafebabe", "cafebabf",
}

LC_VERSION_MIN_MACOSX = 0x24
LC_BUILD_VERSION = 0x32
PLATFORM_MACOS = 1
PLATFORM_IOSSIMULATOR = 7
PLATFORM_TVOSSIMULATOR = 8
PLATFORM_WATCHOSSIMULATOR = 9
PLATFORM_VISIONOSSIMULATOR = 12


def version_of(value):
    """32 位打包的版本号（xxxx.yy.zz）→ 'X.Y' 字符串。"""
    major = (value >> 16) & 0xFFFF
    minor = (value >> 8) & 0xFF
    return f"{major}.{minor}"


def fat_slices(data):
    """fat 二进制拆成 [(offset, size)]；非 fat 返回 [(0, len(data))]。

    arm64 的产物常是 thin，但 Homebrew / 上游偶尔发 universal —— 每一段都要看，
    只看第一段会把 amd64 那半的 minos 漏掉。
    """
    magic = data[:4].hex()
    if magic in ("cafebabe", "cafebabf"):
        if len(data) < 8:
            return []
        count = struct.unpack(">I", data[4:8])[0]
        wide = magic == "cafebabf"
        step = 32 if wide else 20
        need = 24 if wide else 16
        slices = []
        for index in range(count):
            base = 8 + index * step
            if base + need > len(data):
                break                      # 截断的 fat 头：能读几段算几段
            if wide:
                _cpu, _sub, offset, size = struct.unpack(">IIQQ", data[base:base + need])
            else:
                _cpu, _sub, offset, size = struct.unpack(">IIII", data[base:base + need])
            slices.append((offset, size))
        return slices
    return [(0, len(data))]


def minos_of_slice(chunk):
    """一段 Mach-O 里的 (平台, minos)；读不到返回 (None, None)。"""
    magic = chunk[:4].hex()
    little = magic in ("cefaedfe", "cffaedfe")
    is64 = magic in ("feedfacf", "cffaedfe")
    endian = "<" if little else ">"
    if magic not in MACHO_MAGICS:
        return None, None

    header_size = 32 if is64 else 28
    if len(chunk) < header_size:
        return None, None
    ncmds = struct.unpack(endian + "I", chunk[16:20])[0]
    offset = header_size
    for _ in range(ncmds):
        if offset + 8 > len(chunk):
            break
        cmd, cmdsize = struct.unpack(endian + "II", chunk[offset:offset + 8])
        if cmdsize < 8:
            break
        if cmd == LC_BUILD_VERSION:
            platform, minos = struct.unpack(endian + "II", chunk[offset + 8:offset + 16])
            return platform, version_of(minos)
        if cmd == LC_VERSION_MIN_MACOSX:
            minos = struct.unpack(endian + "I", chunk[offset + 8:offset + 12])[0]
            return PLATFORM_MACOS, version_of(minos)
        offset += cmdsize
    return None, None


def version_tuple(text):
    return tuple(int(part) for part in text.split(".") if part.isdigit())


def load_declared(infosource):
    """(包名, 版本, 平台标签) -> min_os，从索引记录里读。

    **键必须带平台标签**：同一个版本在 arm64 与 amd64 上是两条记录，min_os 可能
    不同（ipsw 就有一边 26.0、一边 27.3 的版本）。只按 (包名, 版本) 存会让后读到的
    那条覆盖前一条，于是两边都用同一个值 —— 报出来的差异是假的。


    索引是扁平命名空间：<名>/_<名>@<版本>.<os>-<arch>，字段是 `key: "value"` 行。
    只读 `min_os`，其余字段不关心。
    """
    declared = {}
    root = Path(infosource)
    if not root.is_dir():
        return declared
    for record in root.glob("*/_*@*"):
        name = record.parent.name
        stem = record.name[1:]                      # 去掉开头的下划线：<名>@<版本>.<os>-<arch>
        # 版本号自己带点（3.1.742），所以不能 split(".")，要先剥掉末尾的
        # `.macos-arm64` / `.linux-amd64` 这一段。少了这一步，所有 ipsw 记录
        # 的版本都会变成 "3"，互相覆盖 —— 于是判据拿错了 min_os。
        _package, version = split_package_version(stem) if "@" in stem else ("", "")
        tag = ""
        for suffix in (".macos-arm64", ".macos-amd64", ".linux-arm64", ".linux-amd64"):
            if record.name.endswith(suffix):
                tag = suffix[1:]
                break
        try:
            text = record.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        for line in text.splitlines():
            if line.startswith("min_os:"):
                declared.setdefault((name, version, tag), line.split('"')[1])
                break
    return declared


def verdict(minos, floor, declared_min_os):
    """这个产物的 minos 算不算问题。返回 None（通过）或一句人类可读的理由。

    就三条，按顺序判：
      1. 我们的地板上能跑              → 通过（地板以下不挑刺）
      2. 跑不了，但记录声明了真实要求    → 通过（诚实，客户端会提示）
      3. 跑不了，且没声明或声明低了      → 问题
    """
    if not newer_than(minos, floor):
        return None
    if not declared_min_os:
        return f"minos {minos} > floor {floor}，而记录没有 min_os（谎报兼容性）"
    if version_tuple(declared_min_os) < version_tuple(minos):
        return f"minos {minos} > 记录声明的 min_os {declared_min_os}（说的和做的不一致）"
    return None


def newer_than(minos, floor):
    return version_tuple(minos) > version_tuple(floor)


def scan_file(path):
    """返回 [(arch, platform, minos)]；不是 Mach-O 返回 []。"""
    try:
        with open(path, "rb") as handle:
            data = handle.read(4096 * 64)      # 头部足够；不用读整份
    except OSError:
        return []
    if data[:4].hex() not in MACHO_MAGICS:
        return []
    found = []
    for offset, _size in fat_slices(data):
        if offset >= len(data):
            continue                        # fat 头里写了偏移，但文件没那么多字节
        chunk = data[offset:offset + 4096 * 32]
        platform, minos = minos_of_slice(chunk)
        if minos:
            found.append((platform, minos))
    return found


def walk(root):
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            if os.path.islink(path):
                continue
            yield path


def audit_tree(root, arch, floor, verbose):
    problems, checked, oldest = [], 0, None
    for path in walk(root):
        for platform, minos in scan_file(path):
            checked += 1
            if oldest is None or version_tuple(minos) > version_tuple(oldest):
                oldest = minos
            if platform not in (PLATFORM_MACOS,):
                problems.append((path, f"built for another platform ({platform})"))
                continue
            if newer_than(minos, floor):
                problems.append((path, f"minos {minos} > floor {floor}"))
            elif verbose:
                print(f"   ok  {minos}  {path}")
    return problems, checked, oldest


# -------------------- 归档（镜像里放的是 .tar.bz2 / .tar.gz） --------------------

ARCHIVE_SUFFIXES = (".tar.bz2", ".tar.gz", ".tar.xz", ".tar.zst", ".tar")


PLATFORM_TAGS = (".macos-arm64", ".macos-amd64", ".linux-arm64", ".linux-amd64")


def split_package_version(stem):
    """`jq@1.8.2.macos-arm64[.tar.bz2]` → ("jq", "1.8.2")。

    为什么不能简单 split(".")：版本号自己带点（3.1.742），先切会得到 "3"，
    于是所有 ipsw 记录塌成同一个键 —— 这个坑我踩了两次（load_declared 一次、
    audit_mirror 一次），所以抽出来只写一份。
    """
    package, _, rest = stem.partition("@")
    for suffix in ARCHIVE_SUFFIXES:
        if rest.endswith(suffix):
            rest = rest[: -len(suffix)]
            break
    for tag in PLATFORM_TAGS:
        if rest.endswith(tag):
            return package, rest[: -len(tag)]
    return package, rest


def is_archive(name):
    return name.endswith(ARCHIVE_SUFFIXES)


def archive_arch(name):
    """产物名里的架构：`<名>@<版本>.macos-arm64.tar.bz2` → `arm64`。

    名字由 domains.payload_filename() 生成，与索引记录名同源 —— 这是唯一可靠的
    架构来源（归档里的 Mach-O 也可能只有一半，那时以文件名说的为准）。
    """
    for tag in ("macos-arm64", "macos-amd64", "linux-arm64", "linux-amd64"):
        if f".{tag}." in name or name.endswith(f".{tag}"):
            return tag.split("-", 1)[1]
    return None


def scan_archive(path):
    """读归档里每个成员的头部，返回 [(成员名, platform, minos)]。

    不解到磁盘：`extractfile()` 只在需要时解压那一个成员。bzip2 是流式的，
    所以整体耗时约等于解压一遍 —— 这就是要缓存的原因。
    """
    found = []
    try:
        with tarfile.open(path, "r:*") as archive:
            for member in archive:
                if not member.isfile():
                    continue
                handle = archive.extractfile(member)
                if handle is None:
                    continue
                head = handle.read(4096 * 64)
                if head[:4].hex() not in MACHO_MAGICS:
                    continue
                for offset, _size in fat_slices(head):
                    if offset >= len(head):
                        continue
                    platform, minos = minos_of_slice(head[offset:offset + 4096 * 32])
                    if minos:
                        found.append((member.name, platform, minos))
    except (tarfile.TarError, OSError) as error:
        return [("", None, f"unreadable: {error}")]
    return found


def audit_mirror(root, arch, floor, cache_path, verbose, declared=None, observed=None):
    """只查 `*.macos-<arch>.tar.*`。linux 的 ELF 没有 Mach-O 头。"""
    wanted = f".macos-{arch}."
    problems, checked, oldest, seen = [], 0, None, 0
    cache = {}
    if cache_path and Path(cache_path).is_file():
        try:
            cache = json.loads(Path(cache_path).read_text())
        except (OSError, ValueError):
            cache = {}

    for sub in ("bottle", "deps"):
        base = Path(root) / sub
        if not base.is_dir():
            continue
        for dirpath, _dirnames, filenames in os.walk(base):
            for name in sorted(filenames):
                if not is_archive(name) or wanted not in name:
                    continue
                seen += 1
                # `<名>@<版本>.macos-<arch>.tar.bz2` → 包名与版本
                package, version = split_package_version(name)
                os_name = ("macos" if ".macos-" in name else "linux") + "-" + arch
                declared_min = (declared or {}).get((package, version, os_name))
                path = os.path.join(dirpath, name)
                try:
                    digest = hashlib.sha256(Path(path).read_bytes()).hexdigest()
                except OSError:
                    continue
                key = f"{name}:{digest}"
                if key in cache:
                    entries = cache[key]
                else:
                    entries = scan_archive(path)
                    cache[key] = entries
                # 记下这个产物实际要的最高 minos（--suggest 用它回填 min_os）
                for member, platform, minos in entries:
                    if minos.startswith("unreadable"):
                        continue
                    if observed is not None:
                        key = (package, version, os_name)
                        if key not in observed or version_tuple(minos) > version_tuple(observed[key]):
                            observed[key] = minos
                for member, platform, minos in entries:
                    if minos.startswith("unreadable"):
                        problems.append((f"{name}/{member}", minos))
                        continue
                    checked += 1
                    if oldest is None or version_tuple(minos) > version_tuple(oldest):
                        oldest = minos
                    if platform not in (PLATFORM_MACOS,):
                        problems.append((f"{name}/{member}", f"built for another platform ({platform})"))
                    else:
                        reason = verdict(minos, floor, declared_min)
                        if reason:
                            problems.append((f"{name}/{member}", reason))
                        elif verbose:
                            print(f"   ok  {minos}  {name}/{member}")

    if cache_path:
        try:
            Path(cache_path).write_text(json.dumps(cache), encoding="utf-8")
        except OSError:
            pass
    print(f"   {seen} archive(s), {checked} Mach-O slice(s), highest minos: {oldest or '(none)'}")
    return problems, checked, oldest


def main():
    parser = argparse.ArgumentParser(
        description="Check the macOS deployment floor baked into every Mach-O we ship.")
    parser.add_argument("--mirror", help="镜像站根（含 bottle/ 与 deps/）")
    parser.add_argument("--tree", action="append", default=[],
                        help="一个解开的包目录（可重复）")
    parser.add_argument("--arch", default="arm64", choices=("arm64", "amd64"))
    parser.add_argument("--floor", default=None,
                        help="覆盖地板（默认 arm64=15.0 / amd64=12.0，与 build-env.sh 一致）")
    parser.add_argument("--infosource", default=None,
                        help="索引检出（用它读每条记录的 min_os）："
                             "声明了就以声明为准，没声明才守地板")
    parser.add_argument("--cache", default=None,
                        help="镜像模式的缓存文件（默认 <mirror>/.min-os-cache.json）")
    parser.add_argument("--suggest", default=None,
                        help="把「每条记录应该写什么 min_os」写成 TSV"
                             "（包名, 版本, 平台标签, 需要的 min_os）")
    parser.add_argument("--verbose", action="store_true", help="每个文件都打一行")
    args = parser.parse_args()

    floor = args.floor or FLOOR[args.arch]
    if not args.mirror and not args.tree:
        parser.error("give --mirror and/or --tree")
    if args.mirror and not args.cache:
        args.cache = str(Path(args.mirror) / ".min-os-cache.json")
    roots = list(args.tree)

    print(f"🌊 floor: macOS {floor} ({args.arch})")
    total_problems = 0
    if args.mirror:
        print(f"🌊 scanning archives under {args.mirror} (macos-{args.arch} only)")
        declared = load_declared(args.infosource) if args.infosource else {}
        if args.infosource and not declared:
            print(f"   ⚠️  {args.infosource} 里没有读到 min_os，全部按地板判")
        observed = {} if args.suggest else None
        problems, _checked, _oldest = audit_mirror(
            args.mirror, args.arch, floor, args.cache, args.verbose, declared, observed)
        if args.suggest and observed:
            lines = []
            for (package, version, os_name), minos in sorted(observed.items()):
                current = (declared or {}).get((package, version, os_name))
                if current == minos:
                    continue
                if current and version_tuple(current) >= version_tuple(minos):
                    continue        # 声明已经够了，不用动
                if not newer_than(minos, floor):
                    continue        # 我们的地板上本来就能跑，补了只是噪音
                lines.append("\t".join((package, version, os_name, minos, current or "-")))
            Path(args.suggest).write_text("\n".join(lines) + "\n", encoding="utf-8")
            print(f"   suggested {len(lines)} record(s) → {args.suggest}")
        total_problems += len(problems)
        for path, detail in problems[:40]:
            print(f"   ❌ {path}: {detail}")
        if len(problems) > 40:
            print(f"   … 另有 {len(problems) - 40} 条")
        roots = list(args.tree)

    for root in roots:
        print(f"🌊 scanning tree {root}")
        problems, checked, oldest = audit_tree(root, args.arch, floor, args.verbose)
        if checked == 0:
            # 一个 Mach-O 都没读到时报「通过」是最坏的一种绿：它看起来验证过了，
            # 实际上什么也没查。常见手误是把 Ports/out 这种**装着 .tar.bz2
            # 的目录**当 --tree 传进来 —— 归档不是解开的树，扫不到任何文件。
            archives = sum(1 for path in walk(root) if is_archive(os.path.basename(path)))
            hint = (f"（这里看起来装着 {archives} 个归档，用 --mirror 或先解开）"
                    if archives else "（确认路径指向解开的安装树，例如 <根>/Shore）")
            print(f"   ⚠️  一个 Mach-O 都没找到{hint}")
            total_problems += 1
            continue
        total_problems += len(problems)
        print(f"   {checked} Mach-O slice(s), highest minos seen: {oldest or '(none)'}")
        for path, detail in problems[:40]:
            relative = os.path.relpath(path, root)
            print(f"   ❌ {relative}: {detail}")
        if len(problems) > 40:
            print(f"   … 另有 {len(problems) - 40} 条")

    if total_problems:
        print(f"\n🌊 {total_problems} problem(s)。两类都要修，但修法不同：")
        print("   · 「记录没有 min_os」→ 产物实际要更高系统，等于谎报兼容性；"
              "要么重打时压低部署目标，要么在记录里补 min_os。")
        print("   · 「> declared」→ 记录说的和产物不符，改记录或重打。")
        return 1
    print(f"\n🌊 全部通过：没有产物的 minos 超过 macOS {floor}。")
    print("   注意这只是**必要条件** —— 真能不能跑要在那台系统上实跑一次。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
