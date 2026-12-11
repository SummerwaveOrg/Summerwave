#!/bin/bash

# unarchive.sh - 按扩展名解压预编译产物（软件包与依赖共用这一个入口）
# 用法: bash unarchive.sh <压缩包路径> <解压目录>
#
# 格式判断只在这里做。新增格式时**只改本文件**，不要让调用方各写一份
# case 语句 —— 以前 zip/tar.gz/tar.bz2 三条分支就在两处各抄了一遍。
#
# 压缩器的可用性在两个平台并不一致（macOS 的 bsdtar 认 `--zstd`，GNU tar 1.31
# 之前不认、老 Linux 还要另装 `zstd` 命令），所以凡是「系统工具支持不一致」的
# 格式，一律优先用**自带的 Python**（3.14 起 tarfile 原生支持 zstd，标准库还带
# lzma/bz2/gzip），系统命令只作降级手段。
#
# 安全规则（SECURITY.md / AGENTS.md）：解压出来的**符号链接**必须逐个检查目标是否
# 落在 base_dir 之外，除了 /bin /sbin /usr/bin /usr/sbin /usr/lib /usr/libexec
# /System /Library/Apple 这几处（SIP 保护，且不含隐私文件）。越界链接要拒绝。
#
# 本脚本目前**没有**这道检查，各分支能把越界链接解出来。改这里时按上面规则处理：
# 落点在 base_dir 内或上述系统位置 → 放行；其它 → 拒绝并指出是哪个成员、指向哪里。

set -e

# 颜色定义
RED_BOLD='\033[1;31m'
RESET='\033[0m'

ARCHIVE_PATH="$1"
EXTRACT_DIR="$2"

if [[ -z "$ARCHIVE_PATH" || -z "$EXTRACT_DIR" ]]; then
    echo -e "${RED_BOLD}🌊 Error: Missing archive path or extract directory.${RESET}"
    exit 1
fi

if [[ ! -f "$ARCHIVE_PATH" ]]; then
    echo -e "${RED_BOLD}🌊 Error: Archive file not found: $ARCHIVE_PATH${RESET}"
    exit 1
fi

# 确保解压目录存在
mkdir -p "$EXTRACT_DIR"

# 调用方（pkginstaller.py / depsinstaller.py）用 MW_PYTHON 传进 sys.executable，
# 所以这里不需要在 PATH 上找 python3 —— 自带解释器才是能保证有 3.14 的那个。
PYTHON="${MW_PYTHON:-python3}"

# 链接策略只有一份实现：../config/configpaths.py。它在**落盘前**按成员判断，
# 因为事后再查只能发现「那条链接存在」，写穿出去的东西收不回来。
LINK_GUARD_POLICY="$(cd "$(dirname "$0")" && pwd)/../config/configpaths.py"

require_link_guard() {
    if [[ ! -f "$LINK_GUARD_POLICY" ]]; then
        echo -e "${RED_BOLD}🌊 Error: config/configpaths.py not found; cannot check the payload's links.${RESET}" >&2
        echo "   Reinstall Summerwave with lib/install.sh." >&2
        exit 1
    fi
}

# 根据文件后缀选择解压命令
case "$ARCHIVE_PATH" in
    *.zip)
        unzip -q "$ARCHIVE_PATH" -d "$EXTRACT_DIR"
        ;;
    *.tar.gz|*.tgz)
        tar -xzf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"
        ;;
    *.tar.bz2|*.tbz2)
        tar -xjf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"
        ;;
    *.tar.xz|*.txz)
        tar -xJf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"
        ;;
    *.tar.zst|*.tzst)
        # zstd 压缩的 tar。两头不一致的地方有三处：macOS 的 bsdtar 要较新的
        # libarchive 才认 `--zstd`；GNU tar 1.31 之前完全不认；老系统连 `zstd`
        # 命令都没有。自带 Python 3.14 的 tarfile 已经原生支持（PEP 784），
        # 两端行为一致，所以先问它；真不成就退回系统 tar，最后才报错。
        require_link_guard
        rc=0
        "$PYTHON" - "$ARCHIVE_PATH" "$EXTRACT_DIR" "$LINK_GUARD_POLICY" << 'PYEOF' || rc=$?
import importlib.util
import os
import sys
import tarfile

policy = sys.argv[3]
sys.path.insert(0, os.path.dirname(policy))       # envcompat/envvar/platforminfo 同目录
spec = importlib.util.spec_from_file_location("configpaths", policy)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

guard = module.tar_guard(sys.argv[2])


def checked(member, dest_path):
    try:
        return guard(member, dest_path)
    except ValueError as error:
        print(f"🌊 Error: {error}", file=sys.stderr)
        raise SystemExit(3)          # 策略拒绝：调用方必须中止，不许降级到系统 tar


with tarfile.open(sys.argv[1]) as archive:
    archive.extractall(sys.argv[2], filter=checked)
PYEOF
        if [[ "$rc" -eq 3 ]]; then
            # 越界链接：已经判死，别再让系统 tar 把它解出来。
            exit 1
        fi
        if [[ "$rc" -ne 0 ]]; then
            tar --zstd -xf "$ARCHIVE_PATH" -C "$EXTRACT_DIR" 2>/dev/null \
                || tar --use-compress-program=unzstd -xf "$ARCHIVE_PATH" -C "$EXTRACT_DIR" 2>/dev/null \
                || {
                    echo -e "${RED_BOLD}🌊 Error: cannot extract a .tar.zst payload.${RESET}"
                    echo "   neither the bundled Python nor tar on this system can read zstd."
                    echo "   Python 3.14+ is required (the one shipped under <base>/python)."
                    exit 1
                }
        fi
        ;;
    *.tar)
        tar -xf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"
        ;;
    *.gz)
        gzip -dk "$ARCHIVE_PATH" -c > "$EXTRACT_DIR/$(basename "${ARCHIVE_PATH%.gz}")"
        ;;
    *.bz2)
        bzip2 -dk "$ARCHIVE_PATH" -c > "$EXTRACT_DIR/$(basename "${ARCHIVE_PATH%.bz2}")"
        ;;
    *.xz)
        # macOS 不自带 xz 命令，改用 Python 标准库 lzma（裸 .xz，非 .tar.xz）
        "$PYTHON" - "$ARCHIVE_PATH" "$EXTRACT_DIR/$(basename "${ARCHIVE_PATH%.xz}")" << 'PYEOF'
import lzma
import shutil
import sys

with lzma.open(sys.argv[1], 'rb') as source, open(sys.argv[2], 'wb') as target:
    shutil.copyfileobj(source, target)
PYEOF
        ;;
    *.conda)
        # .conda 是 conda 的第二种包格式：本质是个 zip，里面装两个 zstd 压缩的 tar，
        # pkg-*.tar.zst 才是要落盘的载荷，info-*.tar.zst 只是元数据。
        # zstd 用 Python 3.14 的标准库 compression.zstd（macOS 不自带 zstd 命令）。
        require_link_guard
        "$PYTHON" - "$ARCHIVE_PATH" "$EXTRACT_DIR" "$LINK_GUARD_POLICY" << 'PYEOF'
import importlib.util
import os
import sys
import tarfile
import zipfile

try:
    from compression import zstd
except ImportError:
    print("🌊 Error: .conda packages need Python 3.14 or newer.", file=sys.stderr)
    sys.exit(1)

archive_path, extract_dir = sys.argv[1], sys.argv[2]

with zipfile.ZipFile(archive_path) as archive:
    payloads = [name for name in archive.namelist()
                if os.path.basename(name).startswith('pkg-') and name.endswith('.tar.zst')]
    if not payloads:
        print("🌊 Error: no pkg-*.tar.zst found inside the .conda archive.", file=sys.stderr)
        sys.exit(1)

    with archive.open(payloads[0]) as raw:
        with zstd.ZstdFile(raw, 'rb') as decompressed:
            # 用自己的守卫，不用 filter='tar'：后者的策略是 Python 的实现细节，
            # 而且我们的规则比它多一点（系统库位置豁免）也严一点（硬链接）。
            # 规则见 SECURITY.md 与 config/configpaths.py 的 tar_guard()。
            # 链接目标越界 → SystemExit(3)，调用方据此中止，不会退回系统 tar 再解一遍。
            policy = sys.argv[3]
            sys.path.insert(0, os.path.dirname(policy))
            spec = importlib.util.spec_from_file_location("configpaths", policy)
            module = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(module)

            guard = module.tar_guard(extract_dir)

            def checked(member, dest_path):
                try:
                    return guard(member, dest_path)
                except ValueError as error:
                    print(f"🌊 Error: {error}", file=sys.stderr)
                    raise SystemExit(3)

            with tarfile.open(fileobj=decompressed, mode='r|') as tar:
                tar.extractall(extract_dir, filter=checked)
PYEOF
        ;;
    *)
        echo -e "${RED_BOLD}🌊 Error: Unsupported archive format: $ARCHIVE_PATH${RESET}"
        exit 1
        ;;
esac

echo "🌊 Extraction successful!"
exit 0
