#!/usr/bin/env python3

# wave.py

import sys
from pathlib import Path

# configerror 要在读到 prefix **之前**就跑（它判断的正是「这台机器装了没」），
# 所以这几个目录只能按脚本自身的位置推 —— install 树与仓库里，lib/ 与 cli/、
# config/ 都是同级目录，两种情形同一条规则。
HERE = Path(__file__).resolve().parent      # <prefix>/lib
ROOT = HERE.parent                          # <prefix>

sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "config"))
sys.path.insert(0, str(ROOT / "cli"))


import args as args_module

# SIGINT 可能落在分发之前（顶层 import、check_dependencies 里的 `import requests` 等）。
# 交给 cli/args.py 统一兜住，只有 -v/--verbose 时才打印栈回溯。
args_module.install_interrupt_handler()

try:
    # 环境变量的新旧名（SUMMERWAVE_* / MACWAVE_*）在这里先对齐：configerror 一上来
    # 就要读测试根，等不到分发前那一段。
    from envcompat import apply as apply_env_aliases
    apply_env_aliases()

    # -------------------- 配置与模块路径 --------------------

    # 平台认不出来就到此为止：不猜安装根，-V / --prefix 也不回答（它们同样依赖平台）。
    # 必须在 configpaths 之前判断 —— 它在 import 期就会去算安装根。
    from configerror import check_environment, check_platform
    check_platform()

    from configpaths import load_prefix
except ModuleNotFoundError as exc:
    # 安装树不完整（少了一个模块）。这种情况**必须给一条能照做的命令**，不能甩
    # 一句 traceback：wave 起不来，患者手里就只剩 install.sh —— 而 2026-11-15
    # 那次正是两者同时失效，用户试了七八次都以为是自己敲错了。
    # 用 print 而不是 steplog：那些模块现在恰恰就是缺的那一批。
    import sys as _sys
    print(f"🌊 Error: this Summerwave installation is incomplete: {exc}", file=_sys.stderr)
    print(f"🌊 At        {Path(__file__).resolve()}", file=_sys.stderr)
    print("🌊 Next      reinstall it (nothing you installed will be removed):", file=_sys.stderr)
    print('🌊             /bin/bash -c "$(curl -fsSL '
          'https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh)"',
          file=_sys.stderr)
    _sys.exit(1)

# -V / --prefix 必须在 check_environment 之前处理：状态文件缺失且当前目录在 git
# 仓库里时，check_environment 会去跑 `git rev-parse`；有的机器上 git 会卡住
# （例如 Xcode 命令行工具还没装、弹出安装提示）。-V 是图形界面的探活命令，
# 不该被这件事拖住。它们也不需要网络或第三方依赖。
args_module.handle_early(sys.argv[1:])

check_environment()

PREFIX = load_prefix()
CLI_DIR = PREFIX / "cli"
CONFIG_DIR = PREFIX / "config"
LIB_DIR = PREFIX / "lib"
NET_DIR = PREFIX / "net"
PKG_DIR = PREFIX / "pkg"
SURFBOARD_DIR = PREFIX / "surfboard"

# 顺序与 scripts/components.txt 一致。逆序 insert 才会得到那个顺序：每次 insert(0)
# 都插在最前面，所以最后插入的排在首位。cli/ 与 config/ 因此压在 lib/ 之上 ——
# 从 MacWave 4.3.x 升级上来的树里还留着 lib/help.py 之类的旧副本，不能让它们盖住新模块。
for _component in (SURFBOARD_DIR, PKG_DIR, NET_DIR, LIB_DIR, CONFIG_DIR, CLI_DIR):
    sys.path.insert(0, str(_component))
del _component

from configerror import check_dependencies
check_dependencies()

if __name__ == "__main__":
    args_module.main(sys.argv[1:])
