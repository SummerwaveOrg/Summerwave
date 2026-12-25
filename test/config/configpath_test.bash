#!/bin/bash

# configpath_test.bash
# 安装根解析回归（离线，不碰网络、不碰真实的 /opt 与 ${HOME}）：
#   安装根是写死的（config/platforminfo.py 的 default_prefix()），
#   没有配置文件、没有候选目录、也没有环境变量覆盖；
#   MACWAVE_TEST 只做一件事：把这个绝对路径映射进测试根。
#   版本号只从树内 <prefix>/var/config.sh 读。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -e

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
CONFIGPATHS_PY="$REPO_DIR/config/configpaths.py"

if [[ ! -f "$CONFIGPATHS_PY" ]]; then
    echo -e "${RED_BOLD}🌊 Error: configpaths.py not found at $CONFIGPATHS_PY${RESET}"
    exit 1
fi

FAILED=0
PASSED=0

pass() {
    echo -e "${GREEN}🌊 PASS: $1${RESET}"
    PASSED=$((PASSED + 1))
}

fail() {
    echo -e "${RED_BOLD}🌊 FAIL: $1${RESET}"
    FAILED=$((FAILED + 1))
}

echo "========== install root resolution =========="

TMP_ROOT="$(mktemp -d)"
cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

if MACWAVE_TEST="$TMP_ROOT" python3 - "$CONFIGPATHS_PY" << 'PYEOF'
import importlib.util
import sys
from pathlib import Path

# configpaths 会 import 同目录的 envvar / platforminfo，所以它所在目录要在
# sys.path 上 —— 生产环境里这一步由 lib/wave.py 做。
sys.path.insert(0, str(Path(sys.argv[1]).parent))

spec = importlib.util.spec_from_file_location('configpaths_module', sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

import platforminfo

# 1) 写死的路径；MACWAVE_TEST 只把它映射进测试根
root = module.TEST_ROOT
assert root is not None
expected = root / platforminfo.default_prefix().lstrip("/")
assert module.load_prefix() == expected, (module.load_prefix(), expected)

# 2) 候选目录与配置文件读取这一整套都不存在了
for gone in ("SYSTEM_CONFIG_DIR", "USER_CONFIG_DIR", "config_dir_candidates",
             "find_config_dir", "CONFIG_FILE_NAME", "VERSION_FILE"):
    assert not hasattr(module, gone), gone

# 3) 配置文件出现在任何地方都不会改变安装根
(root / "opt" / "macwave_config").mkdir(parents=True)
(root / "opt" / "macwave_config" / "config.json").write_text('{"prefix": "/tmp/elsewhere"}')
assert module.load_prefix() == expected

# 4) 状态目录：var/config.sh 在就是它，不在就没有
base = expected
assert module.internal_state_dir() is None
(base / "var").mkdir(parents=True)
(base / "var" / "config.sh").write_text(
    "# comment\nMACWAVE_VERSION='1.2.3'\nMACWAVE_BUILD='9ABC'\n")
assert module.internal_state_dir() == base / "var"
assert module.installed_version() == "1.2.3"
assert module.installed_build() == "9ABC"

# 5) 状态文件里没有版本号时是 None，不当成 "unknown"
(base / "var" / "config.sh").write_text("MACWAVE_INSTALLED_AT='2026-01-01T00:00:00Z'\n")
assert module.installed_version() is None
assert module.installed_build() is None

print('🌊 install root is fixed and state is read from var/config.sh')
PYEOF
then
    pass "固定安装根 / 测试根映射 / 状态读取"
else
    fail "install root resolution"
fi

echo ""
echo "========== 测试根：SUMMERWAVE_TEST 与 SUMMERWAVE_TEST_ROOT 同义 =========="

# 同一个前缀下 _TEST 优先于 _TEST_ROOT；旧前缀（MACWAVE_ / LINUXWAVE_）两拼都认。
if python3 - "$CONFIGPATHS_PY" << 'PYEOF'
import importlib.util
import os
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]).parent))


def root_name(environ):
    """在给定的环境变量下问一次 test_root_name()（同一进程里模块级状态要重来）。"""
    saved = dict(os.environ)
    try:
        for key in list(os.environ):
            if key.endswith("_TEST") or key.endswith("_TEST_ROOT"):
                del os.environ[key]
        os.environ.update(environ)
        spec = importlib.util.spec_from_file_location('configpaths_module', sys.argv[1])
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module.test_root_name(), module.TEST_ROOT
    finally:
        os.environ.clear()
        os.environ.update(saved)


def box():
    return Path(tempfile.mkdtemp(prefix="mwc-root-")).resolve()


a, b, c, d, e, f, g, h = (box() for _ in range(8))
cases = [
    ({"SUMMERWAVE_TEST": str(a)}, "SUMMERWAVE_TEST", a),
    ({"SUMMERWAVE_TEST_ROOT": str(b)}, "SUMMERWAVE_TEST_ROOT", b),
    ({"MACWAVE_TEST_ROOT": str(c)}, "MACWAVE_TEST_ROOT", c),
    ({"LINUXWAVE_TEST_ROOT": str(d)}, "LINUXWAVE_TEST_ROOT", d),
    # 同一个前缀下 _TEST 优先
    ({"SUMMERWAVE_TEST": str(e), "SUMMERWAVE_TEST_ROOT": str(f)}, "SUMMERWAVE_TEST", e),
    # 新前缀优先于旧前缀
    ({"SUMMERWAVE_TEST_ROOT": str(g), "MACWAVE_TEST": str(h)}, "SUMMERWAVE_TEST_ROOT", g),
    # 都没设：默认名，TEST_ROOT 是 None
    ({}, "SUMMERWAVE_TEST", None),
]
for environ, expected_name, expected_root in cases:
    name, resolved = root_name(environ)
    assert name == expected_name, (environ, name, expected_name)
    assert resolved == expected_root, (environ, resolved, expected_root)

print("🌊 test root aliases ok")
PYEOF
then
    pass "SUMMERWAVE_TEST / SUMMERWAVE_TEST_ROOT（含旧前缀）都被认"
else
    fail "测试根别名解析不对"
fi

echo ""
echo "========== 未知平台：不猜安装根 =========="

if python3 - "$CONFIGPATHS_PY" << 'PYEOF'
import importlib.util
import sys
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]).parent))

# 模拟一个不认识的平台：platforminfo 在 import 时读 sys.platform
sys.platform = "freebsd12"
import platforminfo

assert not platforminfo.supported()
for fn in (platforminfo.host_os_name, platforminfo.default_prefix, platforminfo.bottle_tag):
    try:
        fn()
    except platforminfo.UnsupportedPlatform:
        pass
    else:
        raise AssertionError(f"{fn.__name__} 没有报错")

spec = importlib.util.spec_from_file_location('configpaths_module', sys.argv[1])
module = importlib.util.module_from_spec(spec)
try:
    spec.loader.exec_module(module)
except platforminfo.UnsupportedPlatform:
    pass
else:
    raise AssertionError("configpaths 在未知平台上没有报错")

print("platform errors ok")
PYEOF
then
    pass "未知平台：platforminfo / load_prefix 报错，不落到任何安装根"
else
    fail "未知平台被静默映射到了某个安装根"
fi

OUT=$(MACWAVE_TEST="$TMP_ROOT" python3 - "$REPO_DIR/lib/wave.py" << 'PYEOF' 2>&1
import runpy
import sys

wave_py = sys.argv[1]
sys.platform = "freebsd12"
sys.argv = ["wave", "--prefix"]
runpy.run_path(wave_py, run_name="__main__")
PYEOF
) && RC=0 || RC=$?
if [[ "$RC" -eq 2 ]] && [[ "$OUT" == *"not recognised"* ]]; then
    pass "终端（wave）：未知平台打印错误并退出 2"
else
    fail "wave 在未知平台上的行为不对（rc=${RC}）：$OUT"
fi

echo ""
echo "🌊 configpath test: $PASSED passed, $FAILED failed"

if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
