#!/bin/bash

# testlib.sh
# 测试脚本共用的平台事实。**除这里以外，测试里不许再自己判断平台。**
#
# 为什么需要它：安装根与产物标签都由 config/platforminfo.py 按平台决定 ——
# macOS 是 /opt/macwave + `macos-<arch>`，Linux 是 /home/linuxwave/.linuxwave +
# `linux-<arch>`。测试里写死 `<测试根>/opt/macwave` 的后果不是「报错」，而是客户端
# 在自己的根里找不到状态文件，于是报一句「Summerwave is a shallow clone」：
# 看上去像安装器坏了，实际是测试把树搭在了客户端不会去看的位置。
# 1.0 合并 Linux 之后，Linux 那一线因此红了 19 个脚本。
#
# 用法（SCRIPT_DIR 已就绪）：
#
#   source "$SCRIPT_DIR/testlib.sh"
#   BOTTLE_TAG="$(host_bottle_tag)"
#   BASE="$(test_prefix "$ROOT")"

TESTLIB_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# 平台词表与 config/platforminfo.py 的 BOTTLE_OSES 一致：封闭的两项。
host_os() {
    case "$(uname -s)" in
        Darwin) echo macos ;;
        Linux)  echo linux ;;
        *)
            echo "🌊 testlib: unsupported platform $(uname -s)" >&2
            exit 1
            ;;
    esac
}

# 架构归一：与 config/platforminfo.py 的 _ARCH_ALIASES 同一套映射。
host_arch() {
    case "$(uname -m)" in
        arm64|aarch64) echo arm64 ;;
        *) echo amd64 ;;
    esac
}

# 与 bottle_tag() 的输出逐字相同：`macos-arm64` / `linux-amd64`。
host_bottle_tag() {
    printf '%s-%s\n' "$(host_os)" "$(host_arch)"
}

# 安装根。**问客户端自己**，不在测试里猜：
# `MACWAVE_TEST=<测试根>` 时 load_prefix() 返回的就是客户端会用的那棵树。
test_prefix() {
    local root="$1"
    # config/ 要作为顶层目录进 sys.path：configpaths 用的是扁平导入
    # （`import envvar`），只在仓库根上跑 `import config.configpaths` 会炸。
    ( cd "$TESTLIB_REPO" && MACWAVE_TEST="$root" \
        PYTHONPATH="$TESTLIB_REPO/config${PYTHONPATH:+:$PYTHONPATH}" \
        "${PYTHON:-python3}" -c 'import configpaths; print(configpaths.load_prefix())' )
}

# 按客户端的布局把安装树的空目录建齐：bin/ 放链接，Shore/ 放本体，
# var/ 放状态，downloads/tmp 放下载中的产物。
test_make_tree() {
    local base="$1"
    mkdir -p "$base"/{bin,Shore,var,downloads/tmp}
}
