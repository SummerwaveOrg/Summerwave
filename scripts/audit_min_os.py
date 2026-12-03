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
# 判据：mos 高于地板就是问题。地板按架构取（与 build/ports/scripts/build-env.sh 一致）：
#   arm64 = 15.0   x86_64 = 12.0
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

# 与 build/ports/scripts/build-env.sh 同一组值。改那里时这里一起改。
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


def audit_mirror(root, arch, floor, cache_path, verbose):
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
                for member, platform, minos in entries:
                    if minos.startswith("unreadable"):
                        problems.append((f"{name}/{member}", minos))
                        continue
                    checked += 1
                    if oldest is None or version_tuple(minos) > version_tuple(oldest):
                        oldest = minos
                    if platform not in (PLATFORM_MACOS,):
                        problems.append((f"{name}/{member}", f"built for another platform ({platform})"))
                    elif newer_than(minos, floor):
                        problems.append((f"{name}/{member}", f"minos {minos} > floor {floor}"))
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
    parser.add_argument("--cache", default=None,
                        help="镜像模式的缓存文件（默认 <mirror>/.min-os-cache.json）")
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
        problems, _checked, _oldest = audit_mirror(
            args.mirror, args.arch, floor, args.cache, args.verbose)
        total_problems += len(problems)
        for path, detail in problems[:40]:
            print(f"   ❌ {path}: {detail}")
        if len(problems) > 40:
            print(f"   … 另有 {len(problems) - 40} 条")
        roots = list(args.tree)

    for root in roots:
        print(f"🌊 scanning tree {root}")
        problems, checked, oldest = audit_tree(root, args.arch, floor, args.verbose)
        total_problems += len(problems)
        print(f"   {checked} Mach-O slice(s), highest minos seen: {oldest or '(none)'}")
        for path, detail in problems[:40]:
            relative = os.path.relpath(path, root)
            print(f"   ❌ {relative}: {detail}")
        if len(problems) > 40:
            print(f"   … 另有 {len(problems) - 40} 条")

    if total_problems:
        print(f"\n🌊 {total_problems} problem(s). 这些产物在 macOS {floor} 上会拒跑。")
        print("   修法：重打时显式给部署目标（见 build/ports/scripts/build-env.sh），"
              "或者在索引里用 min_os 声明真实要求。")
        return 1
    print(f"\n🌊 全部通过：没有产物的 minos 超过 macOS {floor}。")
    print("   注意这只是**必要条件** —— 真能不能跑要在那台系统上实跑一次。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
