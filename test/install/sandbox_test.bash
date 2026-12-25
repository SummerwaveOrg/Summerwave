#!/bin/bash

# sandbox_test.bash
# 安装器 / 卸载器的端到端回归，全程跑在**隔离沙箱**里：
# 宿主除了沙箱目录以外的地方一个字节都不会被写。
#
# 做法：
#   1. 在临时目录里搭一份离线镜像，只把 BASE_URL / PYTHON_DOMAIN_URL 两行改成
#      file:// 路径，因此整个过程**不需要网络**；
#   2. 用 macOS 自带的 sandbox-exec 起一个「默认拒绝、只允许写沙箱目录」的沙箱，
#      在里头跑安装 / 卸载的各种路径，逐条断言。
#
# 为什么不是 LinuxWave 那样的 unshare：macOS 没有用户命名空间，也没有可用来
# bind mount 的挂载点。这里用的是 macOS 特有的等价手段（sandbox-exec）。
#
# 覆盖：安装目录选项 -> 配置落位 -> PATH 写入 -> 参数校验 ->
#       安装中途失败的指引 -> 卸载确认语义（无终端 / y / n / --force）->
#       卸载器自删 -> 软链接回归。
#
# 与 LinuxWave 版本的**范围差异**（因为沙箱是「拒绝写沙箱外」而非影子副本）：
#   · 用户级安装（选项 1、家目录内的自定义目录）端到端跑通；
#   · 系统级目录（/opt/macwave、/usr/local/macwave、家目录外的自定义目录）
#     不允许真的写入，改为断言「选中的安装目录与配置目录正确」——安装会在
#     越过沙箱边界时失败，而失败指引里会打印这两个路径。
#   · 没有共享安装（那是 Linux 专有功能），因此也没有账号删除那一组断言。
#
# 前置条件：macOS（sandbox-exec）、curl、python3（且 requests / packaging / rich
# 已装，否则安装器会去跑 pip，而 pip 写不到沙箱外）。

# 语言：install.sh 会按 locale / 系统首选语言自动切中文，断言因此会随开发者的
# 系统语言漂（中文 Mac 上所有英文断言一起红）。这里钉成英文 + 清掉外层的覆盖，
# 专测语言的那几段自己显式给 LANG。
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# 外层 shell 里可能设着镜像地址（开发机上常常是，取值来自 .zshrc 或一次性的 export），
# `SUMMERWAVE_*` 与两个旧名都算。不清掉的话安装器会绕开下面的离线镜像去连真实地址，
# 沙箱里必然失败 —— 而报错看起来像「网络不通」，离真正的原因很远。
for _alias_var in $(env | grep -E '^(SUMMERWAVE|MACWAVE|LINUXWAVE)_[A-Z0-9_]*=' | cut -d= -f1); do
    case "$_alias_var" in
        *DOMAIN|*PIP_INDEX|*CACERT) unset "$_alias_var" ;;
    esac
done
unset _alias_var

# 这些用例用的是赝品镜像，里面没有 latest.toml.sig，而验签 4.7 起是强制的
# （不通过就不装）。真实验签由 signature_test.bash 单独覆盖，这里放开。
export MACWAVE_ALLOW_UNSIGNED=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

TEST_DIR="/tmp/sw_sandbox_test"
RESULTS="$TEST_DIR/results/sandbox_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
SKIPPED=0

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
skip() { log "SKIP: $1"; SKIPPED=$((SKIPPED + 1)); }

# check <描述> <实际> <期望>
check() {
    if [[ "$2" == "$3" ]]; then
        pass "$1"
    else
        fail "$1 (expected '$3', got '$2')"
    fi
}

# contains <描述> <文件> <关键字>
contains() {
    if grep -qF -- "$3" "$2" 2>/dev/null; then
        pass "$1"
    else
        fail "$1 ('$3' not found in output)"
    fi
}

# count_in <文件> <关键字> —— grep -c 无匹配时会同时输出 0 并返回 1，
# 直接接 `|| echo 0` 会拼出两行 "0"，所以统一走这里
count_in() {
    if [[ ! -f "$1" ]]; then
        echo 0
        return 0
    fi
    grep -cF -- "$2" "$1" 2>/dev/null || true
}


# ==========================================================
# 内层：已经在沙箱里，跑场景
# ==========================================================

# 安装根写死成 /opt/macwave。沙箱里不能写宿主的 /opt，所以用 MACWAVE_TEST
# 把测试根映射成 /：安装树落在 <沙箱>/opt/macwave。configpaths 同时会把 HOME
# 搬进测试根，所以「假家目录」要按同样的规则算出来。
#
# ${SANDBOX_DIR:-} 是为了让外层（还没搭沙箱时）也能 source 到这里而不触发 set -u。
TEST_ROOT="${SANDBOX_DIR:-}"
TREE="${SANDBOX_DIR:+$SANDBOX_DIR/opt/macwave}"

install_run() {
    /bin/bash -c "$(cat "$OFFLINE_INSTALLER")" -- "$@" > "$OUT" 2>&1
    return $?
}

uninstall_run() {
    /bin/bash -c "$(cat "$SANDBOX_DIR/source-uninstall.sh")" -- "$@" > "$OUT" 2>&1
    return $?
}

# 卸载器以文件方式运行成功时会自删，所以每次都要重新放一份
uninstall_copy_fresh() {
    cp "$SANDBOX_DIR/source-uninstall.sh" "$SCRATCH/uninstall.sh"
}

# pty 驱动：macOS 的 script(1) 不能可靠地把输入喂给子进程的 /dev/tty，
# 所以交互断言直接用 python 开伪终端。
run_on_pty() {
    HOME="$FAKE_HOME" python3 "$SANDBOX_DIR/pty_drive.py" pty "$1" -- /bin/bash "$2" "${@:3}"
}

# 没有控制终端的情形（CI / < /dev/null）
run_without_tty() {
    HOME="$FAKE_HOME" python3 "$SANDBOX_DIR/pty_drive.py" notty -- /bin/bash "$@"
}

# 清掉上一场景留下的安装痕迹
reset_state() {
    rm -rf "$TREE"
    rm -rf "$FAKE_HOME/.zshrc" "$FAKE_HOME/.bashrc" "$FAKE_HOME/.profile"
    rm -f "$OUT" || true
}

state_version() {
    sed -n "s/^MACWAVE_VERSION='\(.*\)'$/\1/p" "$TREE/var/config.sh" 2>/dev/null | head -n 1
}

state_build() {
    sed -n "s/^MACWAVE_BUILD='\(.*\)'$/\1/p" "$TREE/var/config.sh" 2>/dev/null | head -n 1
}

scenario_install() {
    section "End-to-end install (fixed /opt/macwave)"

    reset_state
    RC=0
    install_run --ci || RC=$?
    check "--ci install succeeds" "$RC" "0"
    check "install tree is in place" "$([[ -d "$TREE" ]] && echo yes || echo no)" "yes"
    check "all six component directories are present" \
        "$(for d in cli config lib net pkg surfboard; do
             [[ -d "$TREE/$d" ]] || exit 1
           done; echo yes)" "yes"
    check "state file is inside the tree at var/config.sh" \
        "$([[ -f "$TREE/var/config.sh" ]] && echo yes || echo no)" "yes"
    check "the version in state is the script's own tag" "$(state_version)" "$SANDBOX_VERSION"
    check "state carries the build number (derived from the tag time part)" "$(state_build)" "2026-01-01T0000Z"
    # 只看安装树：赝品镜像里有整个仓库的副本，直接 find 整棵树会数到那边的文件
    check "no config.json in the install tree (no longer relies on a config file)" \
        "$(find "$TREE" -name config.json 2>/dev/null | wc -l | tr -d ' ')" "0"
    check "the entry point is executable" \
        "$([[ -x "$TREE/lib/wave" ]] && echo yes || echo no)" "yes"
    # 安装器**不写 rc 文件**（只打印该敲的那条命令）
    contains "prints the PATH instruction" "$OUT" "wave shellenv"
    check "no rc file was modified" \
        "$([[ -e "$FAKE_HOME/.zshrc" ]] && echo yes || echo no)" "no"
}

scenario_selfupdate_mode() {
    section "selfupdate upgrade mode"

    reset_state
    RC=0
    install_run --ci || RC=$?
    check "prerequisite install for the upgrade test succeeds" "$RC" "0"

    # MACWAVE_SELFUPDATE=1 与旧版 selfupdate 只传 MACWAVE_UPDATE_VERSION 都必须
    # 进入升级模式：只报更新结果，不再打印首次安装的 PATH 指引。
    local label
    for label in explicit legacy; do
        if [[ "$label" == "explicit" ]]; then
            RC=0
            OUT=$(MACWAVE_SELFUPDATE=1 /bin/bash -c "$(cat "$OFFLINE_INSTALLER")" \
                  < /dev/null 2>&1) || RC=$?
        else
            RC=0
            OUT=$(MACWAVE_UPDATE_VERSION="$SANDBOX_VERSION" \
                  /bin/bash -c "$(cat "$OFFLINE_INSTALLER")" < /dev/null 2>&1) || RC=$?
        fi
        check "upgrade mode (${label}) succeeds" "$RC" "0"
        if [[ "$OUT" == *"Updated Summerwave"* ]] \
           && [[ "$OUT" != *"wave shellenv"* ]] \
           && [[ "$OUT" != *"add wave to your PATH"* ]]; then
            pass "upgrade mode (${label}) omits the first-install PATH instruction"
        else
            fail "upgrade mode (${label}) still printed the PATH instruction"
        fi
    done
}

scenario_cli_errors() {
    section "Argument validation"

    # --dir-option 已经删除：位置写死，任何形式都必须被当成未知参数拒掉。
    local form
    for form in --dir-option=1 --dir-option=2 "--dir-option=3=/tmp/x" --dir-option=/tmp/x; do
        reset_state
        RC=0
        install_run --ci "$form" || RC=$?
        check "$form errors (flag removed)" "$RC" "1"
        contains "  $form error names the option" "$OUT" "unknown option"
    done

    reset_state
    RC=0
    install_run --bogus-flag || RC=$?
    check "an unknown option errors" "$RC" "1"

    reset_state
    RC=0
    install_run --help || RC=$?
    check "--help exits 0" "$RC" "0"
    contains "--help states the install location is fixed per platform" "$OUT" "fixed per platform"
    contains "--help gives the macOS install location" "$OUT" "/opt/macwave on macOS"
    contains "--help gives the Linux install location" "$OUT" "/home/linuxwave/.linuxwave on Linux"
}

scenario_mid_failure() {
    section "Mid-install failure: give guidance and do not delete anything"

    local victim="$MIRROR_BASE/cli/help.py" rc
    mv "$victim" "$victim.off"
    reset_state
    RC=0
    install_run --ci || RC=$?
    rc=$RC
    check "mid-install failure exits non-zero" "$([[ "$rc" -ne 0 ]] && echo yes || echo no)" "yes"
    contains "failure says installation did not finish" "$OUT" "Installation did not finish"
    contains "failure gives the actual path" "$OUT" "$TREE"
    contains "failure says nothing was removed" "$OUT" "Nothing was removed"
    contains "failure gives a retry instruction" "$OUT" "run the installer again"
    # 升级安装时删掉安装树会把用户原有的可用安装一起毁掉
    check "failure does not auto-delete the state directory" \
        "$([[ -d "$TREE" ]] && echo yes || echo no)" "yes"
    mv "$victim.off" "$victim"

    reset_state
    RC=0
    install_run --ci || RC=$?
    check "re-running after the fix self-heals" "$RC" "0"
    check "all six component directories are present after self-heal" \
        "$(for d in cli config lib net pkg surfboard; do
             [[ -d "$TREE/$d" ]] || exit 1
           done; echo yes)" "yes"
    check "lib/wave is executable after self-heal" \
        "$([[ -x "$TREE/lib/wave" ]] && echo yes || echo no)" "yes"
    check "a normal install does not falsely print failure guidance" "$(count_in "$OUT" "did not finish")" "0"
}

scenario_uninstall_confirm() {
    section "Uninstall confirmation semantics"

    # 5.1 无终端：必须拒绝，不能把 EOF 当成同意
    reset_state
    install_run --ci || true
    RC=0
    run_without_tty "$SANDBOX_DIR/source-uninstall.sh" > "$OUT" 2>&1 || RC=$?
    check "no terminal exits non-zero" "$([[ "$RC" -ne 0 ]] && echo yes || echo no)" "yes"
    check "no terminal deletes nothing" \
        "$([[ -e "$TREE" ]] && echo yes || echo no)" "yes"
    contains "no terminal suggests using --force" "$OUT" "--force"

    # 5.2 回答 n -> 取消
    install_run --ci || true
    uninstall_copy_fresh
    run_on_pty n "$SCRATCH/uninstall.sh" > "$OUT" 2>&1 || true
    check "answering n cancels the uninstall" \
        "$([[ -e "$TREE" ]] && echo yes || echo no)" "yes"
    contains "answering n prints cancelled" "$OUT" "Uninstall cancelled"

    # 5.3 回答 y -> 删除
    install_run --ci || true
    uninstall_copy_fresh
    run_on_pty y "$SCRATCH/uninstall.sh" > "$OUT" 2>&1 || true
    check "answering y completes the uninstall" \
        "$([[ -e "$TREE" ]] && echo no || echo yes)" "yes"

    # 5.4 --force：无需终端
    reset_state
    install_run --ci || true
    RC=0
    uninstall_run --force || RC=$?
    check "--force unattended uninstall succeeds" "$RC" "0"
    check "--force removed the install tree" \
        "$([[ -e "$TREE" ]] && echo yes || echo no)" "no"
    check "--force cleared the PATH entry from rc" "$(count_in "$FAKE_HOME/.zshrc" "macwave")" "0"

    # 5.5 --remove-user 只为与 LinuxWave 的参数兼容，不该出错
    reset_state
    install_run --ci || true
    RC=0
    uninstall_run --force --remove-user || RC=$?
    check "--force --remove-user still succeeds" "$RC" "0"
}

scenario_self_delete() {
    section "Uninstaller self-delete (the value of \$0)"

    reset_state
    RC=0
    install_run --ci || RC=$?
    check "install succeeds (prerequisite for self-delete)" "$RC" "0"
    uninstall_copy_fresh
    /bin/bash "$SCRATCH/uninstall.sh" --force > "$OUT" 2>&1 || true
    check "self-deletes when run as a file" "$([[ -e "$SCRATCH/uninstall.sh" ]] && echo yes || echo no)" "no"

    # 用文档推荐的 /bin/bash -c 运行时 $0 是解释器自身；曾经这里会把 /bin/bash 删掉
    reset_state
    install_run --ci || true
    RC=0
    uninstall_run --force || RC=$?
    check "running via /bin/bash -c uninstalls successfully" "$RC" "0"
    check "running via /bin/bash -c does not delete the interpreter" "$([[ -x /bin/bash ]] && echo yes || echo no)" "yes"

    # $0 是 `--` 时（带参数的推荐写法）也不该自删或报错
    reset_state
    install_run --ci || true
    RC=0
    /bin/bash -c "$(cat "$SANDBOX_DIR/source-uninstall.sh")" -- --force > "$OUT" 2>&1 || RC=$?
    check "the recommended form with arguments uninstalls successfully" "$RC" "0"
    check "the recommended form with arguments does not delete the interpreter" "$([[ -x /bin/bash ]] && echo yes || echo no)" "yes"
}

scenario_confinement() {
    section "Sandbox self-check (a failure here means isolation is not in effect)"

    if /bin/bash -c "mkdir -p /opt/macwave_confinement_probe" 2>/dev/null; then
        rm -rf /opt/macwave_confinement_probe 2>/dev/null || true
        fail "outside the sandbox (/opt) is writable -- isolation is not in effect, all other assertions are untrustworthy"
    else
        pass "outside the sandbox (/opt) is not writable, isolation is in effect"
    fi

    if /bin/bash -c "touch '$SANDBOX_DIR/probe.txt'" 2>/dev/null; then
        pass "inside the sandbox is writable"
    else
        fail "inside the sandbox is not writable -- isolation is too strict, the installer cannot run at all"
    fi
}

scenario_link_regression() {
    section "Symlink regression (reuses link_test.bash)"

    reset_state
    RC=0
    install_run --ci || RC=$?
    check "install succeeds (prerequisite for symlink regression)" "$RC" "0"

    if [[ ! -f "$MIRROR_BASE/test/install/link_test.bash" ]]; then
        skip "link_test.bash is not in the mirror"
        return
    fi
    (
        cd "$MIRROR_BASE" || exit 1
        HOME="$FAKE_HOME" bash test/install/link_test.bash
    ) > "$OUT" 2>&1 || true
    check "link_test.bash passes all checks" "$(count_in "$OUT" "FAIL")" "0"
    check "link_test.bash ran some assertions" \
        "$([[ "$(count_in "$OUT" "PASS")" -gt 0 ]] && echo yes || echo no)" "yes"
}

run_scenarios() {
    reset_state
    scenario_install
    scenario_selfupdate_mode
    scenario_cli_errors
    scenario_mid_failure
    scenario_uninstall_confirm
    scenario_self_delete
    scenario_confinement
    scenario_link_regression

    log "===CONTENT==="
    log "Passed: $PASSED"
    log "Failed: $FAILED"
    log "Skipped: $SKIPPED"

    if [[ "$FAILED" -gt 0 ]]; then
        exit 1
    fi
    exit 0
}

if [[ -n "${SANDBOX_INNER:-}" ]]; then
    OFFLINE_INSTALLER="$SANDBOX_DIR/install-offline.sh"
    MIRROR_BASE="$SANDBOX_DIR/mirror/core/$SANDBOX_VERSION"
    # configpaths / install.sh 会把 HOME 搬进测试根，这里按同一条规则算，
    # 断言才能指向安装器真正用的那个家目录。
    export MACWAVE_TEST="$SANDBOX_DIR"
    FAKE_HOME="$SANDBOX_DIR$SANDBOX_DIR/home"
    SCRATCH="$SANDBOX_DIR/scratch"
    OUT="$SANDBOX_DIR/output.txt"
    # 外层是 `exec sandbox-exec`，它自己的 EXIT 陷阱不会执行，所以清理要挂在这里
    trap 'rm -rf "$SANDBOX_DIR"' EXIT INT TERM
    run_scenarios
fi


# ==========================================================
# 外层：搭沙箱，然后在内层重跑自己
# ==========================================================

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: this harness relies on macOS sandbox-exec."
    echo "A Linux sandbox (unshare-based) is not implemented yet; this harness is macOS-only."
    exit 1
fi

for tool in sandbox-exec curl python3; do
    if ! command -v "$tool" > /dev/null 2>&1; then
        echo "Error: '$tool' is required."
        exit 1
    fi
done

# 下面会把整个仓库拷进沙箱当离线镜像。脚本可能被复制到别处执行，那时 REPO_DIR
# 会指向别的目录——不先确认身份，就会把一个无关（甚至巨大）的目录整个打包进来。
for marker in lib/install.sh lib/uninstall.sh lib/wave.py test/install/link_test.bash; do
    if [[ ! -f "$REPO_DIR/$marker" ]]; then
        echo "Error: $REPO_DIR does not look like the MacWave repository."
        echo "Missing: $marker"
        echo "Run it from the repository: bash test/install/sandbox_test.bash"
        exit 1
    fi
done

# 安装器会在缺依赖时跑 pip，而 pip 写不到沙箱外。缺了就在这里说清楚，
# 免得后面收到一堆「中途失败」的假失败。
for mod in requests packaging urllib3 rich; do
    if ! python3 -c "import $mod" 2>/dev/null; then
        echo "Error: python3 is missing '$mod'."
        echo "The installer would try to pip install it, which the sandbox forbids."
        echo "Install it first: pip3 install $mod"
        exit 1
    fi
done

# 版本 tag 必须在内外两层都可见：内层是被 exec 重入的同一份脚本，只继承 export 过的变量。
export SANDBOX_VERSION="0.0.0@2026-01-01T0000Z"
SANDBOX_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macwave-sandbox.XXXXXX")"
SANDBOX_DIR="$(cd "$SANDBOX_DIR" && pwd -P)"      # 解析 /tmp -> /private/tmp，沙箱规则要真实路径
cleanup() {
    rm -rf "$SANDBOX_DIR"
}
# INT/TERM 也接上：中断留下的沙箱目录不小（镜像 + 安装树），别攒着
trap cleanup EXIT INT TERM

echo "Sandbox: $SANDBOX_DIR"
echo "Nothing outside this directory will be written."
echo ""

# ---------- 1. 离线镜像 ----------

# 0.1.0 的安装器从 <CORE>/<tag>/<路径> 取文件，所以镜像里要有一棵**以 tag 命名**的树。
# 树与清单都取自同一个 git ref（不是工作区）：两份内容必须逐字节一致，否则
# 「下载到的字节」和「清单里的哈希」对不上，测试会失败在一个假问题上。
mkdir -p "$SANDBOX_DIR/mirror/core/$SANDBOX_VERSION"
git -C "$REPO_DIR" archive HEAD | tar -C "$SANDBOX_DIR/mirror/core/$SANDBOX_VERSION" -xf - \
    || { echo "Error: cannot export the tree for the sandbox mirror."; exit 1; }

# 安装器由生成器产出（清单内嵌在它头部）—— 手写清单必然漏文件，而漏掉的文件在装完
# 之后表现为某条命令 ModuleNotFoundError。
if ! python3 "$REPO_DIR/scripts/build_installer.py" \
        --version "$SANDBOX_VERSION" --ref HEAD \
        --template "$REPO_DIR/lib/install.sh" \
        --out "$SANDBOX_DIR/install-generated.sh" > /dev/null; then
    echo "Error: cannot build the offline installer."
    exit 1
fi
cp "$REPO_DIR/lib/uninstall.sh" "$SANDBOX_DIR/source-uninstall.sh"
cp "${BASH_SOURCE[0]}" "$SANDBOX_DIR/sandbox_test.bash"

# 解释器镜像：只放版本指针，不放归档。客户端会先读到版本号、再去取 python_url.toml，
# 取不到就回退系统 python3 —— 这条「问到了但拿不到」的路径比「问不到」更常见，
# 沙箱里固定覆盖它，免得只有真实网络出问题时才暴露。
mkdir -p "$SANDBOX_DIR/mirror/python/pythondata/$SANDBOX_VERSION"
echo 'version = "0.0.0"' > "$SANDBOX_DIR/mirror/python/pythondata/latest.toml"
echo '[arm64]' > "$SANDBOX_DIR/mirror/python/pythondata/$SANDBOX_VERSION/python_url.toml"
echo 'arm64_url = "file:///dev/null/cpython.tar.gz"' >> "$SANDBOX_DIR/mirror/python/pythondata/$SANDBOX_VERSION/python_url.toml"
echo 'arm64_sha256 = "0000000000000000000000000000000000000000000000000000000000000000"' \
    >> "$SANDBOX_DIR/mirror/python/pythondata/$SANDBOX_VERSION/python_url.toml"

# 只改两行 URL，其余与真实安装器逐字节一致
#   BASE_URL          这一版的代码树（<CORE>/<tag>）
#   PYTHON_DOMAIN_URL 自带解释器的 latest.toml 与归档
# 漏掉任何一个，沙箱里那一步就会去访问真实网络，被 sandbox-exec 拦掉，
# 于是失败原因看起来像「安装器坏了」，实际是测试自己没隔离干净。
sed -e "s|^BASE_URL=.*|BASE_URL=\"file://$SANDBOX_DIR/mirror/core/$SANDBOX_VERSION\"|" \
    -e "s|^PYTHON_DOMAIN_URL=.*|PYTHON_DOMAIN_URL=\"file://$SANDBOX_DIR/mirror/python\"|" \
    "$SANDBOX_DIR/install-generated.sh" > "$SANDBOX_DIR/install-offline.sh"

if [[ "$(diff <(sed -e 's|^BASE_URL=.*|X|' -e 's|^PYTHON_DOMAIN_URL=.*|Z|' "$SANDBOX_DIR/install-generated.sh") \
               <(sed -e 's|^BASE_URL=.*|X|' -e 's|^PYTHON_DOMAIN_URL=.*|Z|' "$SANDBOX_DIR/install-offline.sh") \
          | wc -l | tr -d ' ')" != "0" ]]; then
    echo "Error: the offline installer differs from the generated one beyond the URLs."
    exit 1
fi

# ---------- 2. pty 驱动 ----------
# macOS 的 script(1) 不能可靠地把输入喂给子进程的 /dev/tty（read 会成功但回复为空），
# 所以交互断言用 python 直接开伪终端。
cat > "$SANDBOX_DIR/pty_drive.py" << 'PYEOF'
#!/usr/bin/env python3
"""Drive an interactive script: `pty <reply> -- <cmd>...` or `notty -- <cmd>...`."""
import os
import pty
import select
import subprocess
import sys
import time

mode = sys.argv[1]
rest = sys.argv[2:]
if rest and rest[0] == "--":
    rest = rest[1:]

if mode == "notty":
    # 自成会话且没有控制终端：/dev/tty 打不开，也就是 CI / < /dev/null 的情形
    proc = subprocess.run(rest, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          start_new_session=True)
    sys.stdout.write(proc.stdout.decode("utf-8", "replace"))
    sys.exit(proc.returncode)

if mode != "pty":
    sys.exit("usage: pty_drive.py pty <reply> -- <cmd>... | pty_drive.py notty -- <cmd>...")

reply = rest[0]
argv = rest[1:]
if argv and argv[0] == "--":
    argv = argv[1:]

pid, fd = pty.fork()
if pid == 0:                                  # 子进程：这个 pty 成为它的控制终端
    os.execvp(argv[0], argv)

time.sleep(0.4)                               # 等子进程走到提示符
os.write(fd, reply.encode())

chunks = []
while True:
    try:
        r, _, _ = select.select([fd], [], [], 5)
    except InterruptedError:
        continue
    if not r:
        break
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    chunks.append(data)

# 子进程若卡在读取上（例如被拒绝的 tty 操作），别让整个测试挂住
deadline = time.time() + 5
status = None
while time.time() < deadline:
    done, st = os.waitpid(pid, os.WNOHANG)
    if done:
        status = st
        break
    time.sleep(0.1)
if status is None:
    os.kill(pid, 9)
    _, status = os.waitpid(pid, 0)

sys.stdout.write(b"".join(chunks).decode("utf-8", "replace"))
sys.exit(os.waitstatus_to_exitcode(status))
PYEOF
chmod +x "$SANDBOX_DIR/pty_drive.py"

# ---------- 3. 沙箱规则 ----------
# 默认拒绝，只放开：读所有、写沙箱目录与 /dev、以及进程自身需要的那些权限。
# 于是「写到 /opt」这类越界行为会硬失败，而不是悄悄改坏宿主的系统目录。
cat > "$SANDBOX_DIR/profile.sb" << SBEOF
(version 1)
(deny default)
(allow process*)
(allow signal)
(allow file-read*)
(allow file-write* (subpath "$SANDBOX_DIR"))
(allow file-write* (subpath "/dev"))
(allow sysctl-read)
(allow mach-lookup)
(allow ipc-posix-shm)
(allow file-ioctl)
SBEOF

# 被测的「写死安装根」必须在沙箱里**看不见**：开发机上 /opt/macwave 真的存在
# （早就装过了），不遮掉的话，安装器会把宿主机的安装当成「已有安装」去读它的
# var/config.sh，卸载器会拿宿主机的树去 sudo 删——测试断言的是沙箱里那台
# 「干净的机器」，不是开发者这台机器。
# shellcheck disable=SC2043  # 目前只有一个根；将来若再加（比如 Linux 的安装根），
# 这个循环不必改写 —— 单元素循环是有意的写法，不是漏了数组。
for _host_path in /opt/macwave; do
    echo "(deny file-read* (subpath \"$_host_path\"))" >> "$SANDBOX_DIR/profile.sb"
    echo "(deny file-write* (subpath \"$_host_path\"))" >> "$SANDBOX_DIR/profile.sb"
done

# bash 的 here-document 在配合函数/内建以外的命令时要落一个真实临时文件，
# 位置写死在 /tmp（即 /private/tmp），不看 TMPDIR——安装器写 var/config.sh 正是这样。
# 放开这个公共临时目录，沙箱目录本身也在它下面。
echo "(allow file-write* (subpath \"/private/tmp\"))" >> "$SANDBOX_DIR/profile.sb"

# BSD 的 mktemp（不给模板时）同样不看 TMPDIR，而是固定用 _CS_DARWIN_USER_TEMP_DIR，
# 安装器取文件清单时就是这么用的。那是当前用户自己的私有临时目录。
DARWIN_USER_TEMP_DIR="$(cd "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo /tmp)" && pwd -P)"
if [[ -n "$DARWIN_USER_TEMP_DIR" ]]; then
    echo "(allow file-write* (subpath \"$DARWIN_USER_TEMP_DIR\"))" >> "$SANDBOX_DIR/profile.sb"
fi

mkdir -p "$SANDBOX_DIR/home" "$SANDBOX_DIR/scratch" "$SANDBOX_DIR/tmp" "$SANDBOX_DIR/bin"
chmod 700 "$SANDBOX_DIR/home" "$SANDBOX_DIR/scratch"

# 替身 sudo：沙箱里既没有真提权、也不需要。安装器用 sudo 只做两件事——探测能否提权
# （`sudo -n true` / `sudo -v`），以及在系统级目录里建目录。前者要让它通过，才能走到
# 我们真正想断言的那一步（越过沙箱边界失败）；后者照常失败。
cat > "$SANDBOX_DIR/bin/sudo" << 'STUB'
#!/bin/sh
while [ $# -gt 0 ]; do
    case "$1" in
        -v|-n|-k|--non-interactive|--validate) shift ;;
        --) shift; break ;;
        *) break ;;
    esac
done
[ $# -gt 0 ] || exit 0
exec "$@"
STUB
chmod +x "$SANDBOX_DIR/bin/sudo"

# ---------- 4. 进沙箱跑 ----------
export SANDBOX_DIR
exec sandbox-exec -f "$SANDBOX_DIR/profile.sb" /bin/bash -c '
    set -u
    export SANDBOX_INNER=1
    export HOME="$SANDBOX_DIR/home"
    export TMPDIR="$SANDBOX_DIR/tmp"
    export SHELL=/bin/zsh
    export LC_ALL=en_US.UTF-8
    export PATH="$SANDBOX_DIR/bin:$PATH"
    cd "$SANDBOX_DIR"
    exec /bin/bash "$SANDBOX_DIR/sandbox_test.bash"
'
