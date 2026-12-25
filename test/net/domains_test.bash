#!/bin/bash

# domains_test.bash
# 4.0 的地址层回归：环境变量 → 域名 → 下载地址，以及「平时不读 url」这条规则。
# 全程离线，不碰网络也不碰已安装的 MacWave。

# 语言：install.sh 会按 locale / 系统首选语言自动切中文，断言因此会随开发者的
# 系统语言漂（中文 Mac 上所有英文断言一起红）。这里钉成英文 + 清掉外层的覆盖，
# 专测语言的那几段自己显式给 LANG。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# 域名断言要的是**默认值**：外层 shell 里若有 SUMMERWAVE_*_DOMAIN（开发机常配
# 镜像地址），地址形状那几条会跟着漂。这里一次性清掉，需要覆盖的用例自己给值。
unset SUMMERWAVE_API_DOMAIN SUMMERWAVE_BOTTLE_DOMAIN SUMMERWAVE_DEPS_DOMAIN \
      SUMMERWAVE_CORE_DOMAIN SUMMERWAVE_RELEASE_DOMAIN SUMMERWAVE_PYTHON_DOMAIN \
      SUMMERWAVE_RELEASE_DOMAIN

# 这些用例用的是赝品镜像，里面没有 latest.toml.sig，而验签 4.7 起是强制的
# （不通过就不装）。真实验签由 signature_test.bash 单独覆盖，这里放开。
export MACWAVE_ALLOW_UNSIGNED=1

set -e

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
LIB_DIR="$REPO_DIR/lib"
PY_PATHS="$(component_paths)"

FAILED=0

pass() { echo -e "  ${GREEN}✅ $1${RESET}"; }
fail() { echo -e "  ${RED_BOLD}❌ $1${RESET}"; FAILED=$((FAILED + 1)); }

echo "========== 1. 默认地址形状 =========="

# 一个都不设时拼出来的地址，是「不设环境变量就没有意外」的唯一依据。
# 4.0 起索引 / core 仍是 3.x 的 raw 地址，但自更新数据与解释器换了布局
# （macwavedata/latest.toml、pythondata/latest.toml），所以下面逐条写死预期值。
if PYTHONPATH="$PY_PATHS" python3 - << 'PY'
import domains

checks = [
    ("索引 @common", f"{domains.api_domain()}/jq/_jq@common",
     "https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD/jq/_jq@common"),
    ("索引版本文件", f"{domains.api_domain()}/jq/_jq@1.7.1",
     "https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD/jq/_jq@1.7.1"),
    ("依赖索引", f"{domains.api_domain()}/depsinfo/libidn2/_libidn2@common",
     "https://raw.githubusercontent.com/SummerwaveOrg/SeaLane/HEAD/depsinfo/libidn2/_libidn2@common"),
    ("发布接口", domains.release_latest_url(),
     "https://api.github.com/repos/SummerwaveOrg/Summerwave/releases/latest"),
    ("发布列表", domains.release_list_url(),
     "https://api.github.com/repos/SummerwaveOrg/Summerwave/releases?per_page=30"),
    ("载荷（包）", domains.bottle_domain(),
     "https://github.com/SummerwaveOrg/Bottle/releases/download"),
    ("载荷（依赖）", domains.deps_domain(),
     "https://github.com/SummerwaveOrg/Bottle/releases/download"),
    ("自身文件", domains.core_domain(),
     "https://raw.githubusercontent.com/SummerwaveOrg/Summerwave"),
    ("列版本", domains.index_list_url("jq"),
     "https://api.github.com/repos/SummerwaveOrg/SeaLane/contents/jq?ref=HEAD"),
    ("列软件包", domains.index_list_url(),
     "https://api.github.com/repos/SummerwaveOrg/SeaLane/contents?ref=HEAD"),
]

print(f"  {len(checks)} 项")
bad = [(name, got, want) for name, got, want in checks if got != want]
for name, got, want in bad:
    print(f"    {name}: got {got}\n      want {want}")
raise SystemExit(1 if bad else 0)
PY
then
    pass "默认地址与预期逐字一致"
else
    fail "默认地址与预期不一致"
fi

echo
echo "========== 2. 环境变量覆盖与规范化 =========="

if PYTHONPATH="$PY_PATHS" SUMMERWAVE_API_DOMAIN="https://mirror.example.com/macwave/" \
     SUMMERWAVE_RELEASE_DOMAIN="https://mirror.example.com/su" python3 - << 'PY'
import domains

ok = True
if domains.api_domain() != "https://mirror.example.com/macwave":     # 末尾斜杠被去掉
    print(f"    api: {domains.api_domain()}")
    ok = False
if domains.index_list_url("jq") != "https://mirror.example.com/macwave/jq/versions":
    print(f"    list: {domains.index_list_url('jq')}")
    ok = False
raise SystemExit(0 if ok else 1)
PY
then
    pass "镜像地址生效，末尾斜杠被去掉，版本清单改读镜像"
else
    fail "镜像地址处理不对"
fi

# 不合法的值必须在拼地址之前就被拒绝（它们会进 URL，也会进错误信息）
for bad in "ftp://x.example.com" "http://mirror.example.com" "no-scheme" "https://exa mple.com"; do
    if PYTHONPATH="$PY_PATHS" SUMMERWAVE_API_DOMAIN="$bad" python3 -c "import domains; domains.api_domain()" > /dev/null 2>&1; then
        fail "非法值被接受：$bad"
    else
        pass "非法值被拒绝：$bad"
    fi
done

# 本机回环允许明文 http（离线镜像、测试用）
if PYTHONPATH="$PY_PATHS" SUMMERWAVE_API_DOMAIN="http://127.0.0.1:8080/idx" \
     python3 -c "import domains; assert domains.api_domain() == 'http://127.0.0.1:8080/idx'"; then
    pass "回环地址允许明文 http"
else
    fail "回环地址被误拒"
fi

echo
echo "========== 3. 永远从自己的存储取（url 字段只是上游线索，不参与安装） =========="

if PYTHONPATH="$PY_PATHS" HOST_OS="$(host_os)" python3 - << 'PY'
import os

import domains

# 产物标签的 os 一侧来自平台，断言跟着本机走：这几条测的是命名规则，
# 不是「macOS 的规则」。
TAG_OS = os.environ["HOST_OS"]

ok = True


def check(label, got, want):
    global ok
    if got != want:
        print(f"    {label}: {got}")
        print(f"    want{' ' * (len(label) - 4)}: {want}")
        ok = False


# 3.1 默认从我们自己的存储取，url 一个字都不读
payload = domains.resolve_payload(
    "bottle", "jq", "1.7.1", "arm64",
    upstream_filename="jq-macos-arm64")
check("transport", payload["transport"], "https")
check("文件名带平台标签", payload["filename"], f"jq@1.7.1.{TAG_OS}-arm64")
check("地址形状", payload["url"],
      f"https://github.com/SummerwaveOrg/Bottle/releases/download/jq/jq%401.7.1.{TAG_OS}-arm64")
check("不出现上游主机", "github.com/jqlang" in payload["url"], False)

# 3.2 两个架构不撞名（arm64 / amd64 是同名同版本的两条索引记录）
amd = domains.resolve_payload("bottle", "jq", "1.7.1", "amd64",
                              upstream_filename="jq-macos-arm64")
check("amd64 文件名", amd["filename"], f"jq@1.7.1.{TAG_OS}-amd64")
check("两架构不同名", amd["filename"] != payload["filename"], True)

# 3.3 归档一律 .tar.bz2：重打包（scripts/prepare_bottle.py）只出 bz2，
# 上游是 zip 还是 xz 都不影响落盘名 —— 沿用上游后缀会拼出镜像里没有的文件。
payload = domains.resolve_payload("bottle", "jq", "1.7.1", "arm64",
                                  upstream_filename="jq-1.7.1.zip")
check("zip 上游也落成 bz2", payload["filename"], f"jq@1.7.1.{TAG_OS}-arm64.tar.bz2")

# 3.4 上游 .tar.xz 不能被当成别的后缀漏过去
payload = domains.resolve_payload("deps", "libidn2", "2.3.7", "arm64",
                                  upstream_filename="libidn2-darwin.tar.xz")
check("xz 上游也落成 bz2", payload["filename"], f"libidn2@2.3.7.{TAG_OS}-arm64.tar.bz2")
check("依赖专用仓库", payload["url"].split("/releases")[0],
      "https://github.com/SummerwaveOrg/Bottle")

# 3.5 裸可执行文件没有扩展名，合法
payload = domains.resolve_payload("bottle", "choma", "1.0", "amd64",
                                  upstream_filename="ChOma")
check("裸二进制", payload["filename"], f"choma@1.0.{TAG_OS}-amd64")

# 3.6 --install-from-source 已彻底删除：下层不再收 from_source 参数
try:
    domains.resolve_payload("bottle", "jq", "1.7.1", "arm64",
                            upstream_filename="jq.zip", from_source=True)
    check("from_source 参数已被拒绝", "接受", "拒绝（TypeError）")
except TypeError:
    pass
check("resolve_payload 只收 5 个参数",
      len(domains.resolve_payload.__code__.co_varnames[:5]), 5)

# 3.7 重建版（-1 后缀）同样落成 bz2
payload = domains.resolve_payload("bottle", "jq", "1.7.1-1", "arm64",
                                  upstream_filename="jq.tar.gz")
check("重建版后缀", payload["filename"], f"jq@1.7.1-1.{TAG_OS}-arm64.tar.bz2")

raise SystemExit(0 if ok else 1)
PY
then
    pass "地址形状、架构不撞名、扩展名、from_source 已删除，全部符合预期"
else
    fail "payload 规则不对"
fi

echo
echo "========== 4. 缺数据必须报错，不能悄悄回落 =========="

# 没有 file 字段 → 报错（否则不知道压缩格式）
if PYTHONPATH="$PY_PATHS" python3 - << 'PY' > /dev/null 2>&1
import domains
domains.resolve_payload("bottle", "jq", "1.7.1", "arm64", upstream_filename="")
PY
then
    fail "缺 file 字段却继续了"
else
    pass "缺 file 字段 → 报错"
fi

# from_source 参数已经不存在：传了就应当 TypeError（不是被静默忽略）
if PYTHONPATH="$PY_PATHS" python3 - << 'PY' > /dev/null 2>&1
import domains
domains.resolve_payload("bottle", "jq", "1.7.1", "arm64",
                        upstream_filename="jq.tar.gz", from_source=True)
PY
then
    fail "from_source 被静默接受了"
else
    pass "from_source 已被彻底删除（TypeError）"
fi

# 默认值被清空时必须报错（防守性路径：正常使用不会走到，但代码里必须挡得住）
if PYTHONPATH="$PY_PATHS" python3 - << 'PY' > /dev/null 2>&1
import domains
domains.DEFAULTS["bottle"] = ""
domains.resolve_payload("bottle", "jq", "1.7.1", "arm64",
                        upstream_filename="jq.tar.gz")
PY
then
    fail "没有可用域名却继续了"
else
    pass "域名缺失 → 报错（不回落到上游）"
fi

echo "========== 5. 旗标解析 =========="

# `--install-from-source` 自 4.4 起暂时下线：CLI 层会干净拒绝它。这里钉住三件事：
#   5a. 那个开关现在必须被拒绝（否则「下线」只是文档里的一句空话）
#   5b. 它不带值 —— 不能进 FLAGS_TAKING_VALUE，否则重新上线时
#       `wave install --install-from-source jq` 会把 jq 当成它的值
#   5c. 包名解析本身不受它影响（纯函数，与是否接受这个旗标无关）
if PYTHONPATH="$PY_PATHS" python3 - << 'PY'
import io
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

# pkginstaller 顶层有 `PREFIX = load_prefix()`，而 load_prefix() 在找不到
# 配置时会直接 sys.exit(1)。这里只测纯函数，先把那个来源换成常量 ——
# 否则这段测试只在「装过 MacWave 的机器」上能过，干净容器里必红。
import configpaths
configpaths.load_prefix = lambda: Path("/nonexistent-prefix")

import pkginstaller

ok = True

for line in ("wave install jq --install-from-source",
             "wave install --install-from-source jq"):
    buffer = io.StringIO()
    try:
        with redirect_stdout(buffer), redirect_stderr(buffer):
            pkginstaller.handle_download_args(line)
    except SystemExit as exc:
        if exc.code != 1:
            print(f"    {line}: 退出码是 {exc.code}，应为 1")
            ok = False
    else:
        print(f"    {line}: 竟然被接受了 —— 旗标没下线干净")
        ok = False

for line, expected_package in [
    ("wave install jq", "jq"),
    ("wave install --install-from-source jq", "jq"),
]:
    if pkginstaller.first_package_token(line) != expected_package:
        print(f"    {line}: 包名被解析成 {pkginstaller.first_package_token(line)}")
        ok = False
if "--install-from-source" in pkginstaller.FLAGS_TAKING_VALUE:
    print("    --install-from-source 出现在 FLAGS_TAKING_VALUE 里（它不带值）")
    ok = False
raise SystemExit(0 if ok else 1)
PY
then
    pass "旗标已下线且包名解析不受影响"
else
    fail "旗标解析不对"
fi

echo
echo "========== 6. 两份 shell 脚本的域名块必须逐字一致 =========="

# 0.1.0 换轨之后只剩 lib/install.sh 一份 shell 脚本（lib/selfupdate.sh 已删），
# 「两份域名块要逐字一致」这条检查没有对象了。域名仍由 check_domain_defaults.py
# 对着 config/envvar.py 校验。

# 两边的默认值也必须与 config/envvar.py 对得上（那是唯一来源），
# 否则 shell 和 Python 会指向不同的地方。
if python3 "$REPO_DIR/scripts/check_domain_defaults.py"; then
    pass "shell 与 config/envvar.py 的默认值一致"
else
    fail "shell 与 config/envvar.py 的默认值不一致"
fi

echo
echo "=========================================="
if [[ "$FAILED" -gt 0 ]]; then
    echo -e "${RED_BOLD}🌊 Domain tests failed: $FAILED${RESET}"
    exit 1
fi
echo -e "${GREEN}🌊 All domain tests passed${RESET}"
