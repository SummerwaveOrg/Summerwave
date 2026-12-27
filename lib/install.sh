#!/bin/bash

# bash 3.2 (macOS)
# 本文件最近一次更新于：2026-12-23

# Summerwave 🌊 Official Installer
# This script downloads wave.py, installs dependencies, and configures PATH.
# Usage: /bin/bash -c "$(curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh)"
# Unattended (CI): /bin/bash -c "$(curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh)" -- --ci

# 退出码要有语义
# 0 = 成功
# 1 = 用法错误
# 2 = 环境不满足（如 bash 太旧）
# 3 = 网络/下载失败

set -eE
set -u
set -o pipefail

# ==========================================
# 环境变量的新旧名字（SUMMERWAVE_ / MACWAVE_ / LINUXWAVE_）
# ==========================================
#
# 与 config/envcompat.py 同一条规则：**新的赢，旧的补齐**，优先级
# SUMMERWAVE_ > MACWAVE_ > LINUXWAVE_。装机脚本是 curl 下来直接执行的，
# 拿不到 Python 那份，所以这一小段要自己来一遍 —— 否则用户 .zshrc 里写的
# `MACWAVE_API_DOMAIN=…` 装机时就悄悄没生效，装完才发现连的是官方源。
#
# 放在最前面：下面每一段（测试根、镜像地址、pip 源）都可能用到这些变量。
summerwave_alias_env() {
    local key base winner prefix name value
    # 只取键名：env 的值里可能有换行，逐行读会把值当成键。
    while IFS= read -r key; do
        case "$key" in
            SUMMERWAVE_*) base="${key#SUMMERWAVE_}" ;;
            MACWAVE_*)    base="${key#MACWAVE_}" ;;
            LINUXWAVE_*)  base="${key#LINUXWAVE_}" ;;
            *) continue ;;
        esac
        [ -n "$base" ] || continue
        # 取值按优先级来：先看新名，再看两个旧名。
        # 用 printenv 而不是 ${!name}：macOS 自带的 bash 3.2 不支持
        # ${!name:-default} 这种组合，写 eval 又是在拼命令 —— 两者都不该出现。
        winner=""
        for prefix in SUMMERWAVE_ MACWAVE_ LINUXWAVE_; do
            value="$(printenv "${prefix}${base}" 2>/dev/null || true)"
            if [ -n "$value" ]; then winner="$value"; break; fi
        done
        [ -n "$winner" ] || continue
        for prefix in SUMMERWAVE_ MACWAVE_ LINUXWAVE_; do
            name="${prefix}${base}"
            value="$(printenv "$name" 2>/dev/null || true)"
            [ "$value" = "$winner" ] && continue
            export "$name=$winner"
        done
    done < <(env | sed 's/=.*//')
}
summerwave_alias_env

# 测试根：SUMMERWAVE_TEST（旧前缀经上面的别名补齐到 MACWAVE_TEST）。
# 同义的 SUMMERWAVE_TEST_ROOT 也认，`_TEST` 优先 —— 与 config/configpaths.py 的
# test_root_name() 同一个顺序。下面一律用 MW_TEST_ROOT。
MW_TEST_ROOT="${MACWAVE_TEST:-${MACWAVE_TEST_ROOT:-}}"

# ==========================================
# --raw：无 🌊、无颜色、井号进度条
# ==========================================
#
# 与 `wave install --raw` 同一条规则：输出可以直接进日志、进 grep、进 diff。
#
#   * 不带行首的 🌊
#   * 不带任何 ANSI 颜色（调色板在下面定义后立刻清空）
#   * 下载进度用井号刻度，而不是光标重绘出来的东西
#
# 为什么在文件描述符（stdout/stderr）这一层做、而不是改每个调用点：这个脚本有
# 180 多处 🌊 字符串，散在 echo、mw_say、mw_say_err 三种写法里，逐个改必然漏
# 一处 —— 而漏一处就是「--raw 的输出里还有 emoji」。把 1、2 号文件描述符接到
# 一个过滤器上，是唯一能保证「一律」的地方（与 cli/silent.py 里 raw_output()
# 的做法同一条理由）。
#
# 顺带说明：这里说的是**文件描述符**，不是 `fd` 这个命令 —— 安装器只用 bash 内建
# 与 curl / tar / sed 这类 macOS 自带工具，不需要用户预先装任何东西。
#
# **装在第一条输出之前**：参数解析本身不打字，解析完立刻装过滤器，之后的测试根
# 提示、横幅、错误提示就都在过滤范围内。之前这里要先扫一遍参数才能做到「一律」，
# 那正是「版本号请求夹在解析中间」逼出来的结构 —— 现在解析在前、取版本在后，
# 一遍扫描就够。
# 注意：这里**只定义**过滤器，不安装它。参数还没解析，此刻还不知道有没有 --raw；
# 真正把它接到 1、2 号文件描述符上，是在参数解析之后（见“装上 --raw 的过滤器”）。
CLI_RAW=false

mw_raw() { [[ "${CLI_RAW:-false}" == "true" ]]; }

mw_raw_filter() {
    # 逐行读 stdin，去掉行首的 🌊 与紧跟的一个空格。
    # 🌊 用 printf 的字节写：$'\U0001F30A' 这种写法 bash 3.2 不支持。
    local line item
    item="$(printf '\xf0\x9f\x8c\x8a')"
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            "$item "*) line="${line#"$item "}" ;;
            "$item"*) line="${line#"$item"}" ;;
        esac
        printf '%s\n' "$line"
    done
}

# ==========================================
# --verbose：细节全打、装饰全不打
# ==========================================
#
# 与 --raw 的差别是**用途**，不是成分：
#
#   --raw       给机器读：去 🌊、去颜色、进度条用井号。交互不变。
#   --verbose   给人排查：🌊 与颜色都留着，但补上每一步的细节 —— 实际执行的命令、
#               每个文件是下载还是跳过、下载地址、curl 自己的进度条、以及那些
#               「其他用户要怎么做」的补充说明。
#
# 默认输出是「一行一步」：做了什么就说什么，不解释为什么。所以下面多了第三种
# 打印函数 mw_detail —— 解释性的话归它，只在 --verbose 下打。
#
# 反过来，装饰（WAVE 艺术字、诗句、分隔线）在 --verbose 下**去掉**：那时终端上
# 要装的是证据，不是标语。判断统一走 mw_deco。
CLI_VERBOSE=false

mw_verbose() { [[ "${CLI_VERBOSE:-false}" == "true" ]]; }

mw_deco() {
    # 该不该打装饰。--raw 与 --verbose 都不打。
    mw_raw && return 1
    mw_verbose && return 1
    return 0
}

# ==========================================
# 颜色定义
# ==========================================

RED_BOLD='\033[1;31m'
GREEN='\033[32m'
YELLOW='\033[33m'
RESET='\033[0m'
SKY_BLUE='\033[38;5;74m'
RED='\033[1;31m'


# ==========================================
# 语言
# ==========================================
# 不做 gettext、不依赖外部工具 —— 这个脚本要在裸 macOS 上跑，多一个依赖就多一处
# 装不上。文案直接写两份，由 mw_say() 按 MW_LANG 选。
#
# 默认英文，但**自动认**中文用户：手上这个终端/这台机器如果本来就是中文环境，
# 就没有理由先用英文糊一脸、再让人自己去加 --zh。
mw_lang_of_tag() {
    # mw_lang_of_tag <locale 或语言标签>：认得出就 echo zh / en，认不出（空串）返回 1。
    local tag="$1" lang charset=""
    [[ -n "$tag" ]] || return 1
    lang="${tag%%.*}"
    [[ "$tag" == *.* ]] && charset="${tag#*.}"
    case "$lang" in
        [Zz][Hh]|[Zz][Hh]_*|[Zz][Hh]-*) ;;
        *) echo en; return 0 ;;
    esac
    # 非 UTF-8 的中文 locale（zh_CN.eucCN、zh_TW.Big5）下，我们的 UTF-8 文案会糊成
    # 一片问号，那还不如给英文。
    case "$charset" in
        ""|*[Uu][Tt][Ff][-_]8*|*[Uu][Tt][Ff]8*) echo zh; return 0 ;;
        *) echo en; return 0 ;;
    esac
}

mw_detect_lang() {
    # 判定顺序（先到先算）：
    #   1. MACWAVE_LANG —— 调用方（CI、用户自己）显式给的；
    #   2. LC_ALL / LC_MESSAGES / LANG —— POSIX 惯例，终端与 ssh 都认这几项；
    #   3. macOS 的系统首选语言（`defaults read -g AppleLanguages` 的第一项）。
    #
    # 第 2 步一旦有值就以它为准，**不再看系统语言**：系统设成中文、LANG 却特意留在
    # en_US.UTF-8 的人（日志、CI、工具链要英文）通常是真不想要中文，反着猜只会更烦。
    local tag chosen
    for tag in "${MACWAVE_LANG:-}" "${LC_ALL:-}" "${LC_MESSAGES:-}" "${LANG:-}"; do
        if chosen="$(mw_lang_of_tag "$tag")"; then
            echo "$chosen"
            return 0
        fi
    done
    # `defaults read` 打出来是一个 plist 数组，第一项就是用户排在最前面的语言。
    # 取不到（容器里没有 defaults、被沙箱挡掉）就当没设过。
    if command -v defaults >/dev/null 2>&1; then
        raw_langs="$(defaults read -g AppleLanguages 2>/dev/null || true)"
        tag="$(grep -o '"[^"]*"' <<<"$raw_langs" | sed -n '1s/^"\(.*\)"$/\1/p' || true)"
        if chosen="$(mw_lang_of_tag "$tag")"; then
            echo "$chosen"
            return 0
        fi
    fi
    echo en
}

MW_LANG="$(mw_detect_lang)"

# 输出函数一律带 mw_ 前缀。macOS 自带 /usr/bin/say（把参数念出来的朗读命令），
# 一个裸名 say 的函数被粘进终端时不会 command not found，只会把参数念给整个
# 房间听；叫 mw_say 最坏也只是 command not found，安静且无副作用。

mw_mktemp() {
    # mw_mktemp <名字前缀>：可移植的临时文件。
    #
    # macOS 的 `mktemp -t 前缀` 会自动补随机后缀，GNU mktemp 则要求模板里
    # **至少三个 X** —— 同一句 `mktemp -t foo` 在 Linux 上直接报
    # "too few X's in template"。统一写成「完整路径 + 六个 X」，两边都认。
    mktemp "${TMPDIR:-/tmp}/$1.XXXXXX"
}

mw_say() {
    # mw_say "<English>" "<中文>"
    #
    # 只给一句时两种语言都用它（`${2-$1}`）—— 空行、纯符号行、以及中英同文的
    # 命令行都属于这种。注意是 `-` 不是 `:-`：显式传了空串（英文有下半句、中文
    # 已经说完了）必须打空行，不能回退到英文。
    # 不给默认值时，`set -u` 下中文模式会以 "$2: unbound variable" 崩掉 —— 而那只
    # 发生在 --zh，属于「本地英文一切正常、用户用中文就炸」的典型。
    if [[ "$MW_LANG" == "zh" ]]; then
        printf '%b\n' "${2-$1}"
    else
        printf '%b\n' "$1"
    fi
}

mw_say_err() {
    if [[ "$MW_LANG" == "zh" ]]; then
        printf '%b\n' "$2" >&2
    else
        printf '%b\n' "$1" >&2
    fi
}

mw_detail() {
    # 只在 --verbose 下打。给「为什么会这样 / 其他用户怎么办 / 下一步做什么」这类
    # 解释用：默认模式下它们是噪音，--verbose 下是排查依据。参数与 mw_say 相同。
    mw_verbose || return 0
    mw_say "$@"
}

mw_detail_err() {
    # 同 mw_detail，但走 stderr。有些函数（ensure_portable_python）的 stdout 是
    # **返回值**（解释器路径，被调用方 $( ) 捕获），进度与细节只能走 stderr。
    mw_verbose || return 0
    mw_say_err "$@"
}

# 中途失败的收尾三句：什么都没删、半成品在哪、重跑是安全的。
# ERR trap 走这里；那些自己打了更具体原因的失败（比如下载失败）也要在退出前
# 调一次 —— 否则用户只看到「cannot download xxx」，既不知道有没有被删东西，
# 也不知道重跑会不会把现场搅得更糟。
install_failure_notice() {
    local code="${1:-1}"
    echo "" >&2
    echo -e "${RED_BOLD}🌊 Installation did not finish (exit $code).${RESET}" >&2
    mw_say_err "🌊 Nothing was removed. Files already downloaded may be left in:" "🌊 没有删除任何内容。已下载的文件可能留在："
    echo "     ${PREFIX:-<not chosen yet>}" >&2
    mw_say_err "🌊 Fix the cause (network, permissions, disk space) and run the installer again;" "🌊 请排除原因（网络、权限、磁盘空间）后重新运行安装程序；"
    mw_say_err "🌊 a repeated install overwrites what it downloaded and is safe to rerun." "🌊 重复安装会覆盖已下载的内容，可以安全重跑。"
}

# sudo 凭据保活
#
# 为什么需要：安装过程里每一条提权命令都是独立的 `sudo …`，它们共用同一份凭据缓存
# （macOS 与多数发行版默认 5 分钟）。慢网络下一次大文件下载就能超过这个窗口，于是
# 后续第一次提权会重新索要密码 —— 而那时脚本已经不在前台读终端，得到的是
# `sudo: timed out`，整次安装以 exit 1 收场。用户看到的是「装到一半就失败」，
# 真正的原因却是几分钟前那次超时下载。
SUDO_KEEPALIVE=""

start_sudo_keepalive() {
    [[ -n "$SUDO_KEEPALIVE" ]] && return 0
    # 每 50 秒刷一次（远小于任何默认 5 分钟窗口）。失败就自己退出：那是
    # 「凭据本来就没了」的信号，与其硬撑不如让真正需要提权的那一步去报错。
    ( while sleep 50; do sudo -n true 2>/dev/null || exit 0; done ) &
    SUDO_KEEPALIVE=$!
}

stop_sudo_keepalive() {
    if [[ -n "$SUDO_KEEPALIVE" ]]; then
        kill "$SUDO_KEEPALIVE" 2>/dev/null || true
        SUDO_KEEPALIVE=""
    fi
}

# ==========================================
# 试运行（--dry-run）
# ==========================================
#
# 走完整条流程、把每一步会做什么打出来，但不下载、不提权、不建目录、不写文件。
# 用来看安装时终端会输出什么 —— 确认语、校验、PATH 提示都在，唯独没有副作用。
#
# 定义必须放在版本读取之前：默认源取不到版本号时，试运行要靠它继续往下走，
# 否则在断网的机器上永远只能看到第一行报错。
CLI_DRY_RUN=false

mw_dry_run() {
    [[ "${CLI_DRY_RUN:-false}" == "true" ]]
}

mw_plan() {
    # mw_plan <English> <中文>：试运行时把「本来会发生什么」打出来。
    # 不在试运行时一个字都不输出，调用点因此不必套 if。
    mw_dry_run || return 0
    if [[ "$MW_LANG" == "zh" ]]; then
        printf '%b\n' "$2"
    else
        printf '%b\n' "$1"
    fi
}



# ==========================================
# 域名（MacWave 4.0：每个对外地址都能用环境变量换掉）
# ==========================================
#
# 与 lib/domains.py 是同一张表，一份给 Python、一份给 shell：install.sh 是
# `curl | bash` 直接执行的，没有本地文件可以 source，只能在这里重复一遍。
# 默认值仍是 MacWave 3.x 在用的地址，一个变量都不设时行为与 MacWave 3.x 完全一致。
#
# 这一段必须与 lib/selfupdate.sh 逐字一致 —— test/net/domains_test.bash 有断言。

mw_domain() {
    # mw_domain <变量名> <值>：校验协议、去掉末尾斜杠，然后打印规范化后的值
    local name="$1"
    local value="$2"

    while [[ "$value" == */ ]]; do
        value="${value%/}"
    done

    case "$value" in
        https://?*|file://?*) printf '%s\n' "$value"; return 0 ;;
        # 明文 http 只给本机镜像（离线测试、本机代理）
        http://127.0.0.1:?*|http://localhost:?*) printf '%s\n' "$value"; return 0 ;;
    esac

    echo -e "${RED_BOLD}🌊 Error: $name must be an https:// (or file://) address, got: $value${RESET}" >&2
    exit 1
}

mw_redact() {
    # mw_redact <url>：把 URL 里的口令换成 ***，日志与报错里不能出现明文。
    # 只在 host 段找 @ —— path 里的 @ 是合法文件名（jq@1.7.1.arm64）。
    local url="$1"
    local scheme rest authority path userinfo host user

    case "$url" in
        *://*) ;;
        *) printf '%s\n' "$url"; return 0 ;;
    esac

    scheme="${url%%://*}"
    rest="${url#*://}"
    authority="${rest%%/*}"
    if [[ "$rest" == */* ]]; then path="/${rest#*/}"; else path=""; fi

    case "$authority" in
        *@*) ;;
        *) printf '%s\n' "$url"; return 0 ;;
    esac

    userinfo="${authority%@*}"
    host="${authority##*@}"
    user="${userinfo%%:*}"
    if [[ "$userinfo" == *:* ]]; then
        printf '%s://%s:***@%s%s\n' "$scheme" "$user" "$host" "$path"
    else
        printf '%s://***@%s%s\n' "$scheme" "$host" "$path"
    fi
}

# pip 依赖（requests / packaging / rich）不在我们自己的存储里，仍走 PyPI。
# 国内直连 pypi.org 常超时，所以留一个可覆盖的索引地址：默认官方，设了就换。
#
# 与上面六个变量的差别：它不参与「Summerwave 从哪取文件」的判断，只影响 pip 一次调用，
# 所以校验规则更松（允许 https 与 http 回环，与 mw_domain 同）。
PIP_INDEX_URL="$(mw_domain MACWAVE_PIP_INDEX "${MACWAVE_PIP_INDEX:-https://pypi.org/simple}")"

# Summerwave 自身文件（后面再拼 /<tag>/<路径>）。0.1.0 起按 **tag** 取，不按分支：
# 清单已经内嵌在脚本里、哈希属于某个确定的版本，分支一动哈希就对不上。
CORE_URL="$(mw_domain SUMMERWAVE_CORE_DOMAIN "${SUMMERWAVE_CORE_DOMAIN:-https://raw.githubusercontent.com/SummerwaveOrg/Summerwave}")"
# 内置运行时的产物仓（tag = curl-<版本>）。它不是软件包，安装器只把裸二进制放进 sbin/。
RUNTIME_URL="$(mw_domain SUMMERWAVE_RUNTIME_DOMAIN "${SUMMERWAVE_RUNTIME_DOMAIN:-https://github.com/SummerwaveOrg/Runtime/releases/download}")"
CURL_VERSION="8.23.0"
# 内置 openssl：安装器自己算 sha256、`wave selfupdate` 验安装器签名都用它。
# 放在 libexec 而不是依赖 PATH，理由见 SummerwaveOrg/Ports 的 openssl-cli/build.sh 文件头。
OPENSSL_VERSION="3.5.10"
# 自带 CPython 的清单
# 解释器单独一个仓库（体积与发布节奏都和自更新数据不同）
# 便携 Python 不在这里定地址：版本、文件名、sha256 与 Release asset id 全部由
# scripts/build_installer.py 注入（数据来自 config/portable_python.toml），
# 运行时只有一次 api.github.com 请求。见 portable_python_asset / ensure_portable_python。

# 用户协议所在页面。MacWave 4.7 起安装器只在开头把地址念一遍（不记录同意、结尾也不问），
# 所以它纯粹是给人看的一个链接。站点在 summerwave.org。
AGREEMENT_URL="${MACWAVE_AGREEMENT_URL:-https://summerwave.org}"

# ==========================================
# 额外根证书（MACWAVE_CACERT）
# ==========================================
#
# 企业网络里 TLS 会被中间设备重签，自建镜像也可能用私有 CA。把根证书交给我们就
# 够了，不必让人为了连上而关掉校验（本脚本没有 --skip-ssl）。
#
# 设了就必须可用：静默忽略的后果是用户以为自己已经信任了那家 CA，实际还在失败，
# 于是他会去怀疑镜像、怀疑网络，唯独不会想到是路径写错了。
#
# 用 ${CURL_CACERT:+--cacert "$CURL_CACERT"} 展开，而不是把它拼进一段无引号的
# 参数串 —— 路径里带空格是常事（"~/Library/Application Support/..."）。
CURL_CACERT=""
if [[ -n "${MACWAVE_CACERT:-}" ]]; then
    _cacert="${MACWAVE_CACERT/#\~/$HOME}"
    if [[ ! -f "$_cacert" || ! -r "$_cacert" ]]; then
        echo -e "${RED_BOLD}🌊 Error: MACWAVE_CACERT is not a readable file: ${_cacert}${RESET}" >&2
        echo -e "${RED_BOLD}🌊 Next      point it at the CA's root certificate in PEM form, e.g. export MACWAVE_CACERT=/etc/ssl/corp-root.pem${RESET}" >&2
        echo -e "${RED_BOLD}🌊           unset it to go back to the system trust store${RESET}" >&2
        exit 1
    fi
    CURL_CACERT="$_cacert"
fi


# -------------------- 签名校验（0.1.0 起的位置变了） --------------------
#
# 0.1.0 不再有「带签名的版本数据」：版本号与逐文件清单都在这个脚本里，清单又逐条钉住
# 每个文件的 sha256。所以可信起点变成了**这份脚本本身**：
#
#   * `wave selfupdate` 在 bash 它之前，先验同 tag 的 `install.sh.sig`（不通过不执行）；
#   * 手工安装用文档里那条「下载脚本 + 下载 .sig → 验签 → 再运行」的两步命令；
#     `curl … | bash` 省掉了这一步，只在能确认来源时才用。
#
# 下面的 mw_trusted_pub / mw_verify_* 仍然保留：它们是「验一份字节是否由我们签的」
# 的唯一实现（scripts/shared/signature_verify.sh 与它逐字一致，check_shared_blocks.py
# 盯着），手工验签与后续把「执行前校验」搬进来都用它。
#
# 公钥从哪来：mw_trusted_pub() 见下面 —— 优先 MACWAVE_RSA_PUB（一个 PEM 路径），
# 否则用脚本里内嵌的那把钥（scripts/embed_rsa_pub.py 维护）。

# 算一个文件的 sha256。
#
# 优先用自带的 <prefix>/libexec/openssl —— 否则「谁来校验下载到的字节」由用户的
# PATH 决定。同一台 Mac 上 `which -a openssl` 常能列出四份（SeaLane 的包、
# Homebrew、MacPorts、Apple 的 LibreSSL），而精简 Linux 容器里可能一份都没有。
#
# 之后的候选一律用**绝对路径**，且顺序固定：系统的 /usr/bin 两份先，PATH 上的
# sha256sum 最后（busybox 也提供它）。都找不到就明确失败，不要拿空串去比 ——
# 那会把「这台机器没有哈希工具」报成「mirror copy is probably stale」。
_MW_SHA256_TOOL=""
_MW_SHA256_KIND=""

mw_sha256_pick() {
    [[ -n "$_MW_SHA256_TOOL" ]] && return 0
    local bundled="${LIBEXEC_DIR:-}/openssl"
    if [[ -x "$bundled" ]]; then
        _MW_SHA256_TOOL="$bundled"; _MW_SHA256_KIND=openssl; return 0
    fi
    if [[ -x /usr/bin/openssl ]]; then
        _MW_SHA256_TOOL=/usr/bin/openssl; _MW_SHA256_KIND=openssl; return 0
    fi
    if [[ -x /usr/bin/shasum ]]; then
        _MW_SHA256_TOOL=/usr/bin/shasum; _MW_SHA256_KIND=shasum; return 0
    fi
    if command -v sha256sum >/dev/null 2>&1; then
        _MW_SHA256_TOOL="$(command -v sha256sum)"; _MW_SHA256_KIND=sha256sum; return 0
    fi
    return 1
}

mw_sha256() {
    if ! mw_sha256_pick; then
        echo -e "${RED_BOLD}🌊 Error: no sha256 tool on this machine.${RESET}" >&2
        echo -e "${RED_BOLD}🌊 Looked for: ${LIBEXEC_DIR:-<prefix>/libexec}/openssl, "
        echo -e "🌊   /usr/bin/openssl, /usr/bin/shasum, sha256sum${RESET}" >&2
        echo -e "${RED_BOLD}🌊 Without one nothing can be verified, so the install stops here.${RESET}" >&2
        echo -e "${RED_BOLD}🌊 Install one (openssl or coreutils) and run the installer again.${RESET}" >&2
        exit 1
    fi
    case "$_MW_SHA256_KIND" in
        openssl) "$_MW_SHA256_TOOL" dgst -sha256 -r "$1" 2>/dev/null | awk '{print $1}' ;;
        shasum) "$_MW_SHA256_TOOL" -a 256 "$1" 2>/dev/null | awk '{print $1}' ;;
        *) "$_MW_SHA256_TOOL" "$1" 2>/dev/null | awk '{print $1}' ;;
    esac
}

mw_signature_note() {
    # mw_signature_note <一行英文> <一行中文>
    echo -e "${YELLOW}$1${RESET}" >&2
    echo -e "${YELLOW}$2${RESET}" >&2
}

mw_check_integrity() {
    # mw_check_integrity <说明> <文件> <期望 sha256>
    # 空期望值 = 这一版没带哈希（实验期的常态），直接放行。
    local what="$1" file="$2" expect="$3" got
    [[ -n "$expect" ]] || return 0
    got="$(mw_sha256 "$file")"
    [[ "$got" == "$expect" ]] && return 0
    if [[ "${MACWAVE_STRICT_HASHES:-}" == "1" ]]; then
        echo -e "${RED_BOLD}🌊 Error: $what does not match the signed data.${RESET}" >&2
        echo -e "${RED_BOLD}🌊   expected $expect${RESET}" >&2
        echo -e "${RED_BOLD}🌊   got      ${got:-<unreadable>}${RESET}" >&2
        exit 1
    fi
    mw_signature_note "🌊 Warning: $what does not match the signed data (continuing)" \
        "🌊 警告：$what 与已签名数据不符（继续）"
    echo -e "${YELLOW}🌊   expected $expect${RESET}" >&2
    echo -e "${YELLOW}🌊   got      ${got:-<unreadable>}${RESET}" >&2
    return 0
}

# >>> RSA public key (managed by scripts/embed_rsa_pub.py) >>>
MW_RSA_PUB_PEM='-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAjU1mGJPPTAhFrjXYtE65
xfDZtAaK8OM+uWJSTnXkLJuFWXMZsFtqVU78Hab/qYWGFbb4csY/9nDe3gChVWNe
z6gz+pevUmMBI53IaUlj/ifqHbMzINyTcVrass2D60+dzyFxwd0n58IFWsKEBq2m
tTO9o2aQWmJPHjK4mOmItXDpbjM8qcDnf6tOHBoPBJni07zE/v1b3eRuJt3m++J0
F1zKJN4PWdgyuwSQWxXHP3/zeT0oTFC25zR/4jdCI10MY9fYZk7R1u6bf65nW0dd
W/Bixk2Gn5rI1ddGn+FpLgilggVPRyF+PoLtsEDqGT2pWieEU+TrpHNWzPbYNTfj
CThk8UNi6xGfnYsok3MkS1QRG4F1JZ0hkoI2ChgefKam9xYIRcdnJ3i65/2ZUpAx
nIybx6s0ysMUITaqQOUCNBo009W9ivRuwD8Iae9t0Hwpv7Ou87fkBWvysYYRwF9l
yrQUrEHrNKHvFDhzyAHAFrSBjLATEQrNLZhwnkSjV447AgMBAAE=
-----END PUBLIC KEY-----'
# <<< RSA public key <<<

# 验签的函数不在这里了：0.1.0 换轨之后自更新是「取目标 tag 的 install.sh 与它的
# .sig、验签、执行」，那件事在 lib/selfupdate.py 里用 openssl 做（与这里原先的
# mw_verify_latest_signature 同一条命令、同一把公钥）。上面内嵌的 MW_RSA_PUB_PEM
# 必须留着 —— Python 侧就是从这一份里抠出锚点，用安装树里的 Keys/ 那份等于自证。

# <<< signature helpers <<<


# ==========================================
# 辅助函数：将路径中的 $HOME 替换为 ~
# ==========================================

home_to_tilde() {
    local path="$1"
    if [[ "$path" == "$HOME"* ]]; then
        echo "~${path#$HOME}"
    else
        echo "$path"
    fi
}

# 同上，但结果会**原样交给用户复制执行**，所以要照顾 shell 的展开规则：
#   - `~` 只在引号外展开，`"~/a b/x"` 展开不了；含空格的片段写成 `~/"a b"/x`，
#     bash、zsh 与 csh 都实测可用。
#   - 路径不在家目录下且含空格时，整段加引号。
home_to_tilde_arg() {
    local path="$1"
    local prefix="" rest="$path"
    if [[ "$path" == "$HOME" || "$path" == "$HOME"/* ]]; then
        prefix="~"
        rest="${path#"$HOME"}"
        rest="${rest#/}"
        [[ -z "$rest" ]] && { printf '~'; return; }
    fi
    if [[ "$rest" == *" "* || "$rest" == *'"'* ]]; then
        rest="${rest//\"/\\\"}"
        printf '%s"%s"' "${prefix:+$prefix/}" "$rest"
    else
        printf '%s%s' "${prefix:+$prefix/}" "$rest"
    fi
}

# 必须让 shell 自己展开的场合（grep 的匹配模式、csh 的双引号里）改用 $HOME/…：
# 它在双引号内也会展开，而 ~ 不会。
home_to_homevar() {
    local path="$1"
    if [[ "$path" == "$HOME" || "$path" == "$HOME"/* ]]; then
        local rest="${path#"$HOME"}"
        rest="${rest#/}"
        [[ -z "$rest" ]] && { printf '$HOME'; return; }
        printf '$HOME/%s' "$rest"
    else
        printf '%s' "$path"
    fi
}

# ==========================================
# 安装位置
# ==========================================
#
# 位置是写死的，按平台各一处：macOS 是 /opt/macwave，Linux 是
# /home/linuxwave/.linuxwave（唯一来源是 config/platforminfo.py 的
# default_prefix()）。这里不提供菜单、候选目录或自定义目录 —— 一台机器一棵树，
# 路径一变，排查问题时日志里的路径就对不上。
#
# 为什么是 /opt（而不是 ~/.local 之类）：
#   - 依赖只有一份：Shore/ 动辄几百 MB，多个用户各装一份 ~/.local 就是 N 份；
#   - 与 Homebrew（/opt/homebrew）同一套心智；
#   - 不受 HOME 影响：搬机、改用户名、用 sudo 跑脚本都不会打偏；
#   - 权限模型干净：root:<管理员组> 775（目录 setgid），管理员组成员装包不用
#     sudo，其他用户只读，任何本地用户都不能替换 bin/ 里的链接。
# 代价：安装要一次管理员密码；树是共享状态（同机多个管理员时才会互相影响）。

mw_platform() {
    # 只认内核：Darwin 是 macOS，Linux 是 Linux，其它一律 unknown。
    # 越狱的 iPhone、Android 上的 Termux、ChromeOS 的容器**一概不单独识别** ——
    # 这些设备上装不装得成，由用户自己保证，见 config/platforminfo.py 的文件头。
    #
    # 认不出就报错（见 mw_fail_unsupported_platform），**不猜安装根**。
    local kernel
    kernel="$(uname -s 2>/dev/null || true)"
    case "$kernel" in
        Darwin) echo macos ;;
        Linux)  echo linux ;;
        *)      echo unknown ;;
    esac
}

ARCH=$(uname -m)

# 出站请求的标识。镜像与上游的日志靠它把「真客户端」和脚本循环分开；
# 没有它，日志里只有 curl/x.y，滥用与正常用户无从分辨。**不是门槛** ——
# 服务端不该只放行它，否则用户手动 curl 排查问题就会失败。
case "$ARCH" in
    x86_64|amd64) MW_ARCH_TAG=amd64 ;;
    arm64|aarch64) MW_ARCH_TAG=arm64 ;;
    *) MW_ARCH_TAG="$ARCH" ;;
esac
case "$(mw_platform)" in
    macos) MW_OS_TAG=macos ;;
    linux) MW_OS_TAG=linux ;;
    *)     MW_OS_TAG=unknown ;;
esac
CURL_AGENT="Summerwave/${MACWAVE_VERSION:-unknown} (${MW_OS_TAG}-${MW_ARCH_TAG})"

# ==========================================
# 下载（--raw 时带井号刻度）
# ==========================================

mw_download() {
    # mw_download <url> <out> <max-time>
    #
    # 非 --raw 时就是原来那句 `curl -fsSL … -o <out>` —— 行为、返回值完全不变。
    # --raw 时多打一行井号刻度：**总长已知就每 10% 一个 #**（与 Python 侧
    # _RawProgress 同一条规则），未知就每 MiB 一个。不换行重绘、不带颜色，
    # 所以落进日志是一行完整的进度，而不是一串控制字符。
    local url="$1" out="$2" cap="$3" total pid rc=0 size shown=0 step silent_flags
    shift 3
    # 多出来的参数按「每个都是 header 值」处理 —— api.github.com 的 Release 资产接口
    # 要 Accept: application/octet-stream 才会 302 到 CDN。
    local header_args=()
    while [[ $# -gt 0 ]]; do header_args+=(-H "$1"); shift; done
    if ! mw_raw; then
        # --verbose 走 curl 自己的进度条：那两次下载（整包、便携 Python）都可能
        # 几十 MB，没有进度条就分不清「在下」和「卡住」。默认模式不打 —— 默认是
        # 「一行一步」，进度条属于细节。
        silent_flags="-fsSL"
        mw_verbose && silent_flags="-fSL --progress-bar"
        # 单个大文件（便携 Python）允许强制要进度条：慢镜像下它要跑十几分钟，
        # 默认那层「一行一步」在这里会变成「一行都没有」。
        [[ "${MW_PROGRESS:-0}" == "1" ]] && silent_flags="-fSL --progress-bar"
        curl $silent_flags --max-time "$cap" --user-agent "$CURL_AGENT" ${CURL_CACERT:+--cacert "$CURL_CACERT"} \
            ${header_args[@]+"${header_args[@]}"} -o "$out" "$url"
        return $?
    fi

    # 先问一次长度。HEAD 失败不算错：拿不到就按 MiB 打刻度。
    total="$(curl -fsSI --max-time "$cap" --user-agent "$CURL_AGENT" ${CURL_CACERT:+--cacert "$CURL_CACERT"} \
        ${header_args[@]+"${header_args[@]}"} "$url" 2>/dev/null \
        | tr -d '\r' | tr 'A-Z' 'a-z' | awk -F': *' '$1=="content-length"{print $2}' | tail -n 1)"
    case "$total" in
        ''|*[!0-9]*) total=0 ;;
    esac
    if (( total > 0 )); then
        step=$(( total / 10 ))
        (( step > 0 )) || step=1
    else
        step=1048576
    fi

    rm -f "$out" 2>/dev/null || true
    curl -fsSL --max-time "$cap" --user-agent "$CURL_AGENT" ${CURL_CACERT:+--cacert "$CURL_CACERT"} \
        ${header_args[@]+"${header_args[@]}"} -o "$out" "$url" & pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        size=$(wc -c < "$out" 2>/dev/null | tr -d ' ')
        size=${size:-0}
        while (( (shown + 1) * step <= size )); do
            printf '#'
            shown=$(( shown + 1 ))
        done
        sleep 0.2
    done
    wait "$pid" || rc=$?

    if (( rc == 0 )); then
        # 小文件可能一格都没打；补满十个 #，让每一行下载都是同一个形状
        while (( shown < 10 )); do
            printf '#'
            shown=$(( shown + 1 ))
        done
        printf '  %s\n' "$(wc -c < "$out" 2>/dev/null | tr -d ' ')"
    else
        printf '\n'
    fi
    return $rc
}

# ==========================================
# 命令行参数（批量 / 脚本化安装）
# ==========================================

CLI_CI=false
# --skip-probe：不真写那个探针文件，提权判定只用 test -w 的静态结论。
# 见「是否需要 sudo」那一节里 mw_can_write 的说明。
CLI_SKIP_PROBE=false
# --help：打用法后**停**在这里；--print-usage：打用法后继续安装（或继续试运行）。
CLI_HELP=false
CLI_PRINT_USAGE=false

usage() {
    # 用法一律走 mw_say —— 语言由它挑（--zh），呈现规则与其它输出一致：
    # --raw 时调色板已清空、🌊 也会被输出过滤器剥掉，所以这里不必再判断一次。
    #
    # 每一项是**一段**（段内用 \n 分行），而不是一行一次调用：中英两种语言的
    # 折行位置本来就不同，逐行成对会逼着一边凑行数，凑出来的空行在中文里就是
    # 多出来的空白。按段落给，各自折各自的。
    mw_say "Summerwave installer" "Summerwave 安装程序"
    mw_say ""
    mw_say "Usage:" "用法："
    mw_say "  install.sh [options]" "  install.sh [选项]"
    mw_say ""
    mw_say "Options:" "选项："
    mw_say "      --ci, --CI          No interaction at all: no confirmation, no questions.\n\
                          Installs into the fixed location, so it needs\n\
                          passwordless sudo or root." \
           "      --ci, --CI          完全不交互：不确认、不提问。装到固定位置，\n\
                          因此需要免密 sudo 或以 root 运行。"
    mw_say "      --dry-run           Print what the installer would do and change\n\
                          nothing: no download, no sudo, no directory\n\
                          created, no file written. When the latest version\n\
                          cannot be fetched it continues with a placeholder,\n\
                          so the output can be reviewed offline." \
           "      --dry-run           只打印安装器会做什么，不做任何改动：不下载、不提权、\n\
                          不建目录、不写文件。取不到最新版本号时用占位值继续，\n\
                          因此在断网的机器上也能看完整个输出。"
    mw_say "      --raw               Plain output for logs and scripts: no emoji, no\n\
                          colours, ASCII progress bars. Interaction is\n\
                          unchanged; combine with --ci for unattended runs." \
           "      --raw               给日志和脚本用的输出：不带 🌊、不带颜色、进度条用\n\
                          井号刻度。交互不变；无人值守请再配 --ci。"
    mw_say "      --verbose           One line per step is the default; this adds the\n\
                          detail: every command actually run, whether each file\n\
                          was downloaded or already current, the addresses used,\n\
                          curl's own progress bar, and the notes aimed at other\n\
                          users of the machine. Banners and the closing verse\n\
                          are dropped -- this is output for diagnosis, not a\n\
                          greeting." \
           "      --verbose           默认是「一行一步」，这个旗标补上细节：实际执行的每条\n\
                          命令、每个文件是下载还是已是最新、用到的地址、curl 自己\n\
                          的进度条，以及那些讲给本机其他用户听的说明。横幅与结尾\n\
                          那句诗会去掉 —— 这是排查用的输出，不是打招呼。"
    mw_say "      --skip-probe        Do not create the temporary probe file used to decide\n\
                          whether privilege is needed; rely on the permission\n\
                          bits alone. Use it when the target must stay\n\
                          untouched -- a wrong guess only moves the failure to\n\
                          the first real write." \
           "      --skip-probe        判定是否需要提权时不在目标里建那个临时探针文件，只用\n\
                          权限位判断。适合「目标必须一点痕迹都不留」的场合 ——\n\
                          判断错了只是把失败推迟到第一次真正写入。"
    mw_say "      --zh                Print in Chinese. Auto-detected from the locale or\n\
                          the macOS preferred language; --zh forces it." \
           "      --zh                用中文输出。语言本来就会按 locale 与系统首选语言\n\
                          自动识别，--zh 是强制指定。"
    mw_say "      --en                Print in English (overrides auto-detection)." \
           "      --en                用英文输出（压过自动识别）。"
    mw_say "  -h, --help              Show this help and stop. May only be combined with\n\
                          --dry-run (print the usage, then walk the install)." \
           "  -h, --help              显示本帮助后停止。只能单独用，或与 --dry-run 连用\n\
                          （先打用法，再走一遍流程）。"
    mw_say "      --print-usage       Show this help, then continue (install or dry run)." \
           "      --print-usage       显示本帮助后继续（真的安装，或继续试运行）。"
    mw_say ""
    # 这里不能用安装根变量（PREFIX）：用法在参数解析阶段就打，那时它还没算出来。
    mw_say "Install target: fixed per platform — /opt/macwave on macOS,\n\
                          /home/linuxwave/.linuxwave on Linux." \
           "安装位置：按平台写死 —— macOS 是 /opt/macwave，\n\
                           Linux 是 /home/linuxwave/.linuxwave。"
    mw_say ""
    mw_say "Examples:" "示例："
    mw_say "  install.sh --ci" "  install.sh --ci"
    mw_say "  install.sh --CI --raw" "  install.sh --CI --raw"
    mw_say ""
    mw_say "Running it straight from the repository (options go after '--'):" \
           "直接从仓库运行（选项放在 '--' 之后）："
    mw_say '  /bin/bash -c "$(curl -fsSL <url>)" -- --ci' \
           '  /bin/bash -c "$(curl -fsSL <url>)" -- --ci'
}

# 参数在这里**一次**解析完。以前要扫两遍：一遍为了让 --raw 赶在第一条输出之前
# 生效，一遍为了让 --zh/--dry-run 赶在「读版本号」之前生效 —— 那是因为取版本号的
# 网络请求被放在了解析之前。现在取版本在后面，扫一遍就够。
#
# 留一份原始参数：下面的 while 会一路 shift 把 "$@" 掏空，而 --help 的连用规则
# 要在解析之后回头检查「用户到底还给了什么」。
CLI_ARGV=("$@")
PARSE_ERROR_OPT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ci|--CI)
            CLI_CI=true
            ;;
        --dry-run|--DRY-RUN)
            CLI_DRY_RUN=true
            ;;
        --raw|--RAW)
            CLI_RAW=true
            ;;
        --verbose|--VERBOSE)
            CLI_VERBOSE=true
            ;;
        --skip-probe|--SKIP-PROBE)
            CLI_SKIP_PROBE=true
            ;;
        --zh|--ZH)
            MW_LANG="zh"
            ;;
        --en|--EN)
            MW_LANG="en"
            ;;
        -h|--help)
            CLI_HELP=true
            ;;
        --print-usage|--PRINT-USAGE)
            CLI_PRINT_USAGE=true
            ;;
        *)
            # 不在这里打印：此刻还没有装上 --raw 的过滤器、也没定语言。
            # 记下来，等输出环境就绪再报（见下面「报告解析错误」）。
            PARSE_ERROR_OPT="$1"
            break
            ;;
    esac
    shift
done

# ==========================================
# 装上 --raw 的过滤器，并确定语言
# ==========================================
#
# 到这里参数已经解析完：--raw / --zh 都有结论了，而**还没有输出过任何东西**。
# 所以过滤器只需要装一次、也只需要扫一遍参数 —— 解析在前、取版本在后，正是为此。
#
# 但解析可能在第一处未知选项就停下（那时 --raw 还没被读到）。所以这里从**原始
# 参数**再认一次呈现类旗标，保证「未知选项 + --raw」报出来的错也是干净的。
_PRESENTATION_APPLIED=false
mw_apply_presentation() {
    [[ "$_PRESENTATION_APPLIED" == "true" ]] && return 0
    local arg
    for arg in ${CLI_ARGV[@]+"${CLI_ARGV[@]}"}; do
        case "$arg" in
            --raw|--RAW) CLI_RAW=true ;;
            --verbose|--VERBOSE) CLI_VERBOSE=true ;;
            --zh|--ZH) MW_LANG="zh" ;;
            --en|--EN) MW_LANG="en" ;;
        esac
    done
    if mw_raw; then
        RED_BOLD=""; RED=""; GREEN=""; YELLOW=""; SKY_BLUE=""; RESET=""
        exec > >(mw_raw_filter) 2>&1
    fi
    _PRESENTATION_APPLIED=true
}
mw_apply_presentation

# 参数没认出来：现在才报（语言与 --raw 都已就绪）。
if [[ -n "$PARSE_ERROR_OPT" ]]; then
    mw_say_err "${RED_BOLD}🌊 Error: unknown option '$PARSE_ERROR_OPT'. Try --help.${RESET}" \
        "${RED_BOLD}🌊 错误：未知选项 '$PARSE_ERROR_OPT'。可试 --help。${RESET}"
    exit 1
fi

# ==========================================
# --help 的连用规则
# ==========================================
#
# --help 只回答「怎么用」，不安装。所以它只允许两种出现方式：
#
#   install.sh --help                 打用法，停
#   install.sh --help --dry-run       打用法，然后照 --dry-run 走一遍流程（不安装）
#
# 与其它安装参数连用一律报错：`--help --ci` 读起来像是「按这些参数装」，
# 实际却只打帮助 —— 把它拦下来，比让用户以为装过了强。
# --zh / --raw / --verbose 例外：它们只改呈现（语言、输出格式、细节多少），
# 不是安装参数。
#
# --print-usage 才是「打用法然后继续安装」的那个开关。
if [[ "$CLI_HELP" == "true" ]]; then
    _bad=""
    for _arg in ${CLI_ARGV[@]+"${CLI_ARGV[@]}"}; do
        case "$_arg" in
            -h|--help|--dry-run|--DRY-RUN|--zh|--ZH|--en|--EN|--raw|--RAW|--verbose|--VERBOSE) ;;
            *) _bad="$_arg"; break ;;
        esac
    done
    if [[ -n "$_bad" ]]; then
        mw_say_err "${RED_BOLD}🌊 Error: --help cannot be combined with '$_bad'.${RESET}" \
            "${RED_BOLD}🌊 错误：--help 不能和 '$_bad' 连用。${RESET}"
        mw_say_err "🌊 --help only prints the usage and stops. Two ways to go further:" \
            "🌊 --help 只打用法、不安装。想再往下走有两条路："
        mw_say_err "🌊   install.sh --help --dry-run    print the usage, then walk the install" \
            "🌊   install.sh --help --dry-run    先打用法，再走一遍流程（不安装）"
        mw_say_err "🌊   install.sh --print-usage       print the usage, then install for real" \
            "🌊   install.sh --print-usage       先打用法，再真的安装"
        exit 1
    fi
fi

if [[ "$CLI_PRINT_USAGE" == "true" ]]; then
    usage
fi

if [[ "$CLI_HELP" == "true" ]]; then
    usage
    # 与 --dry-run 连用时继续往下走；单独出现时到此为止。
    [[ "$CLI_DRY_RUN" == "true" ]] || exit 0
fi

# 通过管道安装时，选项很容易被当成脚本名传进来：
#   bash -c "$(curl ...)" --ci         ← --ci 变成 $0，被静默丢掉
# 这里明确提示，避免「静默模式没生效、脚本却卡在交互上」。
case "$0" in
    --) ;;              # 正确写法：`--` 之后的参数才轮到脚本
    -*)
        echo -e "${YELLOW}🌊 Warning: '$0' was treated as the script name, not as an option.${RESET}" >&2
        echo -e "${YELLOW}🌊 Put installer options after '--', which ends bash's own options.${RESET}" >&2
        echo "🌊   /bin/bash -c \"\$(curl -fsSL <url>)\" -- $0" >&2
        ;;
esac

# -------------------- 平台守卫：只装 macOS 与 Linux --------------------
#
# 两个平台的运行时布局完全一致（Shore/<名>/<版本>/），所以同一份安装器都管；
# 不同的只有安装根（见上面「安装位置」）与各自的权限模型。
#
# 客户端**不需要** otool / install_name_tool / codesign / patchelf：Mach-O 与 ELF
# 的路径改写全在打包时做完（scripts/relocate_rpath.py），客户端只下载 + 解包。
mw_fail_unsupported_platform() {
    # 未知平台：安装脚本唯一的出口。**不猜安装根** —— 猜出来的一边是
    # /opt/macwave、一边是 /home/linuxwave/.linuxwave，同一台机器会落到两棵树。
    mw_say_err "🌊 Summerwave runs on macOS and Linux; this platform was not recognised." \
               "🌊 Summerwave 只装 macOS 与 Linux —— 认不出这个平台。"
    mw_say_err "🌊 uname -s says: $(uname -s 2>/dev/null || echo unknown)" \
               "🌊 uname -s 报的是：$(uname -s 2>/dev/null || echo unknown)"
    mw_say_err "🌊 Nothing was changed on this machine; this is an environment mismatch, not a half-install." \
               "🌊 这台机器上什么都没改 —— 这是环境不对，不是装了一半。"
    if [[ -z "$MW_TEST_ROOT" ]]; then
        mw_say_err "🌊 Set SUMMERWAVE_TEST=<dir> (or SUMMERWAVE_TEST_ROOT) if you meant to run this in a sandbox." \
                   "🌊 如果是想在沙箱里跑，设置 SUMMERWAVE_TEST=<目录>（或 SUMMERWAVE_TEST_ROOT）。"
    fi
    # 2 = 环境不满足，见文件头的退出码说明
    exit 2
}

# 支持范围（对外承诺）：Apple Silicon 要 Sequoia 15，Intel 要 Ventura 13。
#
# 与 config/platforminfo.py 的 MIN_SUPPORTED_OS 是同一张表 —— 那边给客户端与构建侧读，
# 这边给「还没装任何东西」的安装脚本读（这时树都还不存在，导入不了 python 常量）。
# test/install/install_flags_test.bash 会核对两边是不是同一组值。
#
# 为什么按架构分而不是全库一个值：任何 Apple Silicon Mac 都跑得动 15，所以这个地板
# 排除不了任何硬件，只排除「能升但不升」的人。
#
# Intel 侧定在 13 而不是 12：索引里 54 条 amd64 记录写着 min_os >= 13（fzf、gh、yq、
# age、shfmt、vhs、kubecolor、kustomize …… 几乎就是最常用的那批），留在 12 会得到
# 「装得上、常用的都装不了」的割裂体验。定 13 之后 324/348 条可用。
MW_MIN_MACOS_ARM64="15.0"
MW_MIN_MACOS_X86_64="13.0"

# 读不到版本号时不判：宁可放行，也不要在读不出信息时把一台正常机器挡在门外。
MACWAVE_OLD_MACOS=""

mw_min_macos_for_arch() {
    case "${ARCH:-$(uname -m)}" in
        arm64|aarch64) echo "$MW_MIN_MACOS_ARM64" ;;
        *)             echo "$MW_MIN_MACOS_X86_64" ;;
    esac
}

mw_version_ge() {
    # $1 >= $2，按点分数字比较。不用 sort -V：老的 BSD sort 没有它，
    # 而这条判断要在一台「可能很老」的机器上跑。
    #
    # 注意 `local IFS=.` 不会影响同一行里的 `x=($1)` —— 展开先于赋值，
    # 那样 14.6.1 会被当成一个整体、去掉点后变成 1461 去跟 150 比。
    # 必须用 read -a 在 IFS 生效之后切。
    local IFS=.
    local -a left right
    read -r -a left <<< "$1"
    read -r -a right <<< "$2"
    local index a b
    for index in 0 1 2; do
        a="${left[index]:-0}"; b="${right[index]:-0}"
        a="${a//[^0-9]/}"; b="${b//[^0-9]/}"
        ((10#${a:-0} > 10#${b:-0})) && return 0
        ((10#${a:-0} < 10#${b:-0})) && return 1
    done
    return 0
}

mw_macos_version_ok() {
    local raw floor
    raw="$("${MACWAVE_SW_VERS:-/usr/bin/sw_vers}" -productVersion 2>/dev/null || true)"
    if [[ -z "$raw" ]]; then
        return 0
    fi
    [[ "$raw" =~ ^[0-9]+(\.[0-9]+)*$ ]] || return 0
    floor="$(mw_min_macos_for_arch)"
    if mw_version_ge "$raw" "$floor"; then
        return 0
    fi
    MACWAVE_OLD_MACOS="$raw"
    return 1
}

# 测试根（MW_TEST_ROOT）下不判：那是在「把某个目录当作 /」的沙箱里跑同一份脚本。
mw_require_supported_platform() {
    if [[ -n "$MW_TEST_ROOT" ]]; then
        return 0
    fi
    local platform
    platform="$(mw_platform)"
    case "$platform" in
        macos)
            # 版本地板只在 macOS 有意义（Linux 那边看的是 glibc，交给发行版自己保证）。
            if ! mw_macos_version_ok; then
                mw_say "🌊 macOS ${MACWAVE_OLD_MACOS} on ${ARCH} is too old — Apple Silicon needs macOS ${MW_MIN_MACOS_ARM64} (Sequoia), Intel needs macOS ${MW_MIN_MACOS_X86_64} (Ventura)." \
                       "🌊 ${ARCH} 上的 macOS ${MACWAVE_OLD_MACOS} 版本过低 —— Apple Silicon 需要 macOS ${MW_MIN_MACOS_ARM64}（Sequoia），Intel 需要 macOS ${MW_MIN_MACOS_X86_64}（Ventura）或更高。"
                mw_say "🌊 Nothing was changed. Upgrade macOS, then run this installer again." \
                       "🌊 什么都没改。升级 macOS 之后再跑一次这个安装脚本。"
                exit 2
            fi
            return 0
            ;;
        linux)
            return 0
            ;;
    esac

    mw_fail_unsupported_platform
}

mw_require_supported_platform

# -------------------- 测试根（隔离） --------------------
# MW_TEST_ROOT（SUMMERWAVE_TEST 或 SUMMERWAVE_TEST_ROOT）指向一个目录时，把它当作 /：
# HOME 和所有系统路径都挂到它下面，
# 整条链路都落在那个目录里，完全不碰真实系统。
# 没设置时 SYS_ROOT 为空，下面 "$SYS_ROOT/opt/..." 就还是 "/opt/..."，行为不变。
SYS_ROOT=""
if [[ -n "$MW_TEST_ROOT" ]]; then
    _mw_root="$MW_TEST_ROOT"
    if [[ "$_mw_root" == "~"* ]]; then
        _mw_root="${HOME}${_mw_root#\~}"
    fi
    mkdir -p "$_mw_root"
    # 物理路径：macOS 上 /var 是指向 /private/var 的符号链接，这里若用逻辑路径，
    # 与下面比较用的 HOME（configpaths 已经 resolve 过）对不上，前缀判断就会失效。
    SYS_ROOT="$(cd "$_mw_root" && pwd -P)"
    # 幂等：config/configpaths.py 也会把 HOME 搬进测试根。从 wave.py 一路调用下来时
    # HOME 已经被改过一次，这里再套一层就会变成 "<根><根>/Users/<你>"，配置目录于是
    # 永远找不到。两边都取物理路径再比较，才不会被 /var 与 /private/var 骗过去。
    _mw_home_real="$(cd "$HOME" 2>/dev/null && pwd -P)" || _mw_home_real="$HOME"
    case "$_mw_home_real" in
        "$SYS_ROOT"|"$SYS_ROOT"/*) ;;
        *) export HOME="$SYS_ROOT${HOME}" ;;
    esac
    mkdir -p "$HOME"
    # 用 mw_say：现在它已经定义好了（参数解析更早），并行输出也走同一个闸门。
    # 这行带 🌊，--raw 时会被过滤器剥掉。
    mw_say "🌊 Test root: $SYS_ROOT" "🌊 测试根：$SYS_ROOT"
fi

# ==========================================
# 升级模式（selfupdate 调起来的那一次）
# ==========================================
#
# `wave selfupdate` 不再自己维护一套「下载 + 迁移 + 写凭据 + 建 venv」的流程：
# 它取目标版本的 lib/install.sh，带着下面这组变量执行本文件。于是「怎么装」只有
# 一份实现 —— 全新安装与升级跑的是同一个脚本，区别只在几个开关。
#
# 为什么不是「下载一段代码去 bash」：本文件就是**目标 tag 的发布资产**，版本号与
# 逐文件清单都内嵌在它自己头部，审计时读这一个文件就够；调用方（`wave selfupdate`）
# 会先验它的 `.sig` 再执行。
#
# 变量契约（全部可选；缺哪个就退回默认值）：
#
#   MACWAVE_SELFUPDATE=1        我在升级一棵已有的树（装哪棵树不传 —— 位置写死）
#   MACWAVE_NEED_SUDO=1|0       提权结论沿用调用方的，不重新探测
#
# 0.3.12 及更早的 selfupdate 只设置了 MACWAVE_UPDATE_*，没有 MACWAVE_SELFUPDATE；
# 同样按升级处理，否则从旧版本 selfupdate 上来会多打印一段首次安装的 PATH 指引。
SELFUPDATE_MODE=false
if [[ "${MACWAVE_SELFUPDATE:-}" == "1" || -n "${MACWAVE_UPDATE_VERSION:-}" ]]; then
    SELFUPDATE_MODE=true
fi

# ==========================================
# 安装根：写死的一处（见上面「安装位置」）
# ==========================================
#
# 升级模式与全新安装走同一条路：都装到 /opt/macwave。调用方（wave selfupdate）
# 传不传 MACWAVE_INSTALL_DIR 都一样 —— 位置不是参数。

case "$(mw_platform)" in
    macos) DEFAULT_PREFIX="$SYS_ROOT/opt/macwave" ;;
    linux) DEFAULT_PREFIX="$SYS_ROOT/home/linuxwave/.linuxwave" ;;
    *)     mw_fail_unsupported_platform ;;
esac

if [[ "$SELFUPDATE_MODE" == "true" ]]; then
    if [[ -n "${MACWAVE_INSTALL_DIR:-}" && "${MACWAVE_INSTALL_DIR}" != "$DEFAULT_PREFIX" ]]; then
        echo -e "${RED_BOLD}🌊 Error: MACWAVE_INSTALL_DIR='${MACWAVE_INSTALL_DIR}' is not supported: the install directory is fixed at $DEFAULT_PREFIX.${RESET}" >&2
        exit 1
    fi
    PREFIX="$DEFAULT_PREFIX"
    mw_say "🌊 Updating the installation at $PREFIX" "🌊 正在更新 ${PREFIX} 这棵安装树"
elif [[ "$CLI_CI" == "true" ]]; then
    PREFIX="$DEFAULT_PREFIX"
    mw_say "🌊 --ci: installing into $DEFAULT_PREFIX (needs passwordless sudo or root)." \
        "🌊 --ci：装到 ${DEFAULT_PREFIX}（需要免密 sudo 或以 root 运行）。"
else
    PREFIX="$DEFAULT_PREFIX"
fi

DISPLAY_DIR=$(home_to_tilde "$PREFIX")

# ==========================================
# 不检测旧的安装
# ==========================================
#
# Summerwave 是一个新软件，不是 MacWave / LinuxWave 的升级版：它不猜旧版本装在
# 哪里，不迁移旧目录，也不为旧版本留兼容分支。装到写死的位置，用新布局重来。
#
# 曾经这里有一段「发现 MacWave 2.x/3.x/4.x 就拒绝安装」的判定。删掉的理由：MacWave 4.6 允许
# `--dir-option=N=DIR` 装到任意目录，写死几个候选位置永远扫不全，而扫不到的后果
# 就是「以为拦住了、其实两套并行」。既然没有存量用户，这一整类问题不值得维护。

# ==========================================
# 动手之前确认：装到这个位置，继续吗？
# ==========================================
#
# 为什么把确认放在这里、而不是结尾：此刻磁盘上一个字节都还没改，用户说不装就是
# 干净退出，不需要回滚；而回滚要删安装树、删配置、清 rc 里的 PATH —— 升级场景还
# 可能把用户原来那棵能用的树一起毁掉。问一句便宜得多。
#
# 谁该被打断：
#   - 升级（SELFUPDATE_MODE）：调用方是 `wave selfupdate`，人已经做了选择；
#   - --ci：无人值守，不确认也不提问，按写死的位置装；
#   - --dry-run：只打印、什么都不改，没什么可确认的；
#   - 测试根（MW_TEST_ROOT）或拿不到 /dev/tty（curl | bash 的 stdin 是脚本本身）：不问，
#     按写死的位置继续 —— 安装不破坏已有数据，在这里卡死反而更需要 `--ci` 的形状。
if [[ "$SELFUPDATE_MODE" == "true" ]]; then
    :
elif [[ "$CLI_CI" == "true" ]]; then
    mw_detail "🌊 --ci: the user agreement is accepted automatically (${AGREEMENT_URL})." \
        "🌊 --ci：自动接受用户协议（${AGREEMENT_URL}）。"
elif mw_dry_run; then
    mw_plan "🌊 Dry run: the install target and the agreement are not asked about." \
        "🌊 试运行：不会询问安装位置，也不会询问用户协议。"
elif [[ -z "$MW_TEST_ROOT" ]] && [[ -r /dev/tty ]]; then
    # 安装位置与用户协议**合成一次**确认：两件事都必须在动手之前说清，
    # 分成两次提问只会让人以为「后面还有一轮」。
    #
    # 默认模式压成两行（位置 + 协议地址一行，问句一行）：这两件事必须被看见，
    # 但不值得占六行。「需要一次管理员密码」归 --verbose —— 它只在真的提权时
    # 才成立，而那时用户会看到 sudo 自己的提示。
    echo ""
    mw_say "🌊 Install to ${DISPLAY_DIR} · agreement ${AGREEMENT_URL}" \
           "🌊 安装到 ${DISPLAY_DIR} · 用户协议 ${AGREEMENT_URL}"
    mw_detail "🌊 This asks for an administrator password once, and writes only to ${DISPLAY_DIR}." \
        "🌊 过程中需要一次管理员密码，且只写 ${DISPLAY_DIR}。"
    echo ""
    mw_say "🌊 Continue? [Y/n]" "🌊 继续吗？[Y/n]"
    _answer=""
    # 没人应答（EOF）按同意处理：能走到这里说明有终端，回车就是默认值。
    read -r _answer < /dev/tty || _answer=""
    _answer="$(printf '%s' "$_answer" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    case "$_answer" in
        ""|y|yes) ;;
        n|no)
            mw_say "🌊 You did not accept the agreement — nothing was changed." \
                   "🌊 你未接受用户协议 —— 什么都没有改动。"
            exit 0
            ;;
        *)
            mw_say "🌊 Unrecognised answer, so nothing was changed." \
                   "🌊 无法识别的回答，什么都没有改动。"
            exit 0
            ;;
    esac
fi

# ==========================================
# 版本号（来自脚本自己）
# ==========================================
#
# 0.1.0 起**没有自更新数据仓库**：这个脚本是某个 tag 的发布产物，版本号与逐文件清单
# 都内嵌在它自己的头部（见 scripts/build_installer.py）。所以这里不联网、不读 TOML，
# 只做两件事：确认「我确实是发布产物」，以及把 tag 拆成渠道与构建号。
#
# 拿模板（lib/install.sh）直接跑会在这一步退出 —— 模板里没有 MACWAVE_MANIFEST_VERSION，
# 那意味着它不知道这一版该装哪些文件，硬跑只会装出一棵半成品。

# 是不是模板（仓库里那份 lib/install.sh）？模板没有清单，只能在「真的要装」时拒绝，
# 不能在这里就退出 —— --print-usage、平台守卫、--dry-run 这些路径根本不下载文件，
# 却都要先跑这段。
MW_IS_TEMPLATE=false
[[ -n "${MACWAVE_MANIFEST_VERSION:-}" ]] || MW_IS_TEMPLATE=true
if [[ -z "${MACWAVE_VERSION:-}" ]]; then
    if mw_dry_run; then
        MACWAVE_VERSION="unknown"
    else
        # 必须显式赋值：下面几处 `case "$MACWAVE_VERSION"` 没有 `:-` 兜底，
        # 而脚本是 `set -u` 跑的 —— 不赋值就变成「unbound variable」，
        # 把这句「这是模板，别在这儿装」的提示顶掉。
        MACWAVE_VERSION=""
        MW_IS_TEMPLATE=true
    fi
fi

# 渠道与构建号都从 tag 里来：`<版本>[-rc.N|-beta.N][@YYYY-MM-DDTHHMMZ]`。
# tag 协议的唯一解释口是 lib/taginfo.py；这里是它在 bash 里的最小镜像（只有发布号
# 与渠道两件事），改动时必须两边一起动 —— test/index/taginfo_test.bash 盯着。
MW_CHANNEL="stable"
case "$MACWAVE_VERSION" in
    *-rc.*|*-beta.*)
        MW_CHANNEL="preview" ;;
esac
BUILD_NUMBER=""
case "$MACWAVE_VERSION" in
    *@*) BUILD_NUMBER="${MACWAVE_VERSION##*@}" ;;
esac

# 取件用的 ref 与「版本号」不是同一个东西，不能互相顶替：
#   * 版本号是给人看、给比较用的 —— 0.1.0；
#   * ref 是发布 tag 名 —— v0.1.0（lib/taginfo.py 要求 v 前缀，而 git 的 tag
#     名里又不许出现 `:`，所以带构建时刻的那种写法根本打不成 tag）。
# 构建时由 scripts/build_installer.py 注入 MACWAVE_CORE_REF；模板直接跑时回落到
# 版本号，保持「没注入就按版本号取」的老行为。
MW_CORE_REF="${MACWAVE_CORE_REF:-$MACWAVE_VERSION}"

BASE_URL="$CORE_URL/$MW_CORE_REF"

# 整包地址。内嵌清单里的 90 条 sha256 照样逐条校验，所以「一次拿全部」不降低
# 安全性 —— 整包里的任何一个文件被换掉都会在 sync_tree 里被拦下。
#
# 两条路，形状不同：
#   官方：codeload.github.com 的 /tar.gz/<ref>，由 GitHub 现场打包；
#   镜像：<core>/<ref>/archive.tar.gz，由镜像在同步时预先打好。
#
# 镜像也要能整包的**原因**是延迟而不是带宽：一次安装原本要发 90 个请求，每个多
# 70 ms 的往返就白等 6 秒 —— 镜像本来是为了更快，结果比直连还慢。镜像上还没这个
# 文件时（老镜像），下载失败会打印一行警告并退回逐文件，功能不受影响。
#
# 为什么不是 raw.githubusercontent.com 逐文件：那条链路在校园网与家宽上十次有
# 三次连不上，而安装要发 90 次请求 —— 一次失败整装就失败。codeload 一直通。
if [[ "$CORE_URL" == "https://raw.githubusercontent.com/SummerwaveOrg/Summerwave" ]]; then
    CORE_ARCHIVE_URL="https://codeload.github.com/SummerwaveOrg/Summerwave/tar.gz/$MW_CORE_REF"
else
    CORE_ARCHIVE_URL="$BASE_URL/archive.tar.gz"
fi

# ==========================================
# 显示欢迎信息
# ==========================================
# WAVE 艺术字。与语言无关，两种语言都打 —— 它只是装饰，不值得为它写两份。
#
# --raw 与 --verbose 都整段跳过：前者是给日志和 grep 看的输出，后者要的是证据；
# 六行块字符只会把真正的内容顶出屏幕。装饰不参与「装得成不成」这件事，
# 去掉它不影响任何断言。
if mw_deco; then
    echo ""
    echo -e "${SKY_BLUE}██╗    ██╗ █████╗ ██╗   ██╗███████╗${RESET}"
    echo -e "${SKY_BLUE}██║    ██║██╔══██╗██║   ██║██╔════╝${RESET}"
    echo -e "${SKY_BLUE}██║ █╗ ██║███████║██║   ██║█████╗  ${RESET}"
    echo -e "${SKY_BLUE}██║███╗██║██╔══██║╚██╗ ██╔╝██╔══╝  ${RESET}"
    echo -e "${SKY_BLUE}╚███╔███╔╝██║  ██║ ╚████╔╝ ███████╗${RESET}"
    echo -e "${SKY_BLUE} ╚══╝╚══╝ ╚═╝  ╚═╝  ╚═══╝  ╚══════╝${RESET}"
    echo ""
fi
mw_say "🌊 Welcome to Summerwave $MACWAVE_VERSION!" "🌊 欢迎使用 Summerwave ${MACWAVE_VERSION}！"

if mw_dry_run; then
    echo ""
    mw_say "${YELLOW}🌊 Dry run: the whole install is walked through, nothing is changed.${RESET}" \
        "${YELLOW}🌊 试运行：完整走一遍安装流程，但不做任何改动。${RESET}"
fi

if [[ "$CORE_URL" != "https://raw.githubusercontent.com/SummerwaveOrg/Summerwave" ]]; then
    mw_say "🌊 Install from mirror: $(mw_redact "$CORE_URL")" "🌊 从镜像安装：$(mw_redact "$CORE_URL")"
fi

echo ""

mw_say "🌊 Detected architecture: $ARCH" "🌊 检测到架构：$ARCH"

# ==========================================
# 判断是否需要 sudo
# ==========================================

CURRENT_USER=$(whoami)

# ==========================================
# 系统级安装的所有权
# ==========================================
#
# 为什么不是 chown -R 给当前用户：那会把 /opt/macwave 变成「第一个安装者私有」的，
# 同一台机器上别的管理员 `wave install` 会 Permission denied —— 而 /opt 这类目录的
# 本意恰恰是共享安装。
#
# 为什么不是 chmod -R 777：任何本地用户都能替换 /opt/macwave/bin/jq，而它可能
# 被别的用户、脚本甚至 root 执行 —— 那是教科书式的本地提权路径。
#
# 采用的模型：root:<管理员组> 775，目录带 setgid。把写权限收窄到「管理员」这一层，
# 与「谁能 sudo」是同一个人群 —— 组可写并不会让权限变大（管理员本来就能 sudo 成
# root），却换掉了一整类日常摩擦：
#
#   所有人              可读、可执行（能运行已装的包）
#   管理员组（admin）   可写（wave install / 升级**不需要 sudo**）
#   其他人              只读
#
# MacWave 4.3.0 / 4.3.1 用的是 755（只有 root 可写），代价是每次装包都要 `sudo wave
# install`。那条路要求用户亲手提权，而且 `sudo` 有自己的 PATH、HOME 也变成
# /var/root；对一个「系统级共享安装」来说，摩擦与收益不成比例。
#
# setgid 必须加在目录上：否则组员（管理员）新建的文件会落回他自己的主组，
# 下一个管理员就写不进去了 —— 与 LinuxWave 的共享安装同一条理由。
# -------------------- Linux：共享安装账户 --------------------
#
# Linux 的安装根是 /home/linuxwave/.linuxwave —— 路径里就有个账户名，所以那棵树
# 必须属于它，否则「家目录」只是个普通目录，而 root 拥有一个别人的家目录会让
# ssh、scp、备份工具全部困惑。
#
# 做法沿用 LinuxWave 4.x（那份实现是踩过坑的，改动前先读这里的注释）：
#
#   1. 建 linuxwave 账户与同名组（系统账户：`useradd --system`，shell 是 nologin）；
#   2. 树交给 linuxwave:linuxwave，打开组写位，目录加 setgid；
#   3. 把调用者加进 linuxwave 组 —— 于是 `wave install` 不需要 sudo。
#
# 与 macOS 的 root:<管理员组> 是同一个心智（「谁能写这棵树」= 一个组），只是
# macOS 那侧没人为这个组命名，Linux 这侧正好有个现成的账户名。
linux_shared_user() {
    echo "linuxwave"
}

# 共享账户不是给人登录的：它存在的唯一目的是「拥有一棵共享的树」。
# 用 /bin/bash 意味着这个身份是一个合法登录身份（能 su、能配 ssh key 进来），
# 而它的家目录又是全机可读的安装树 —— 没有任何理由让它可登录。
linux_nologin_shell() {
    local shell
    for shell in /usr/sbin/nologin /sbin/nologin /usr/bin/nologin /bin/false /usr/bin/false; do
        [[ -x "$shell" ]] && { echo "$shell"; return 0; }
    done
    echo /bin/false
}

# 系统账户的号段（login.defs 的 SYS_UID_MIN..SYS_UID_MAX，一般 100-999）。
# 1000 以上是「人」的号段：useradd 顺位分配会把共享账户塞进 1001 这种位置，
# 于是它和另一台机器上的**真人**同号 —— 同一个数字在两处代表两个主体，
# 权限、备份、审计全都跟着含糊。共享账户该待在自己的号段里。
linux_system_id_range() {
    local min=100 max=999
    if [[ -r /etc/login.defs ]]; then
        min=$(awk '$1 == "SYS_UID_MIN" { print $2 }' /etc/login.defs 2>/dev/null || true)
        max=$(awk '$1 == "SYS_UID_MAX" { print $2 }' /etc/login.defs 2>/dev/null || true)
        [[ "$min" =~ ^[0-9]+$ ]] || min=100
        [[ "$max" =~ ^[0-9]+$ ]] || max=999
    fi
    echo "$min $max"
}

# getent 在 glibc 系统上有，BusyBox/Alpine 上不一定有 —— 没有就直接读 /etc/passwd。
linux_passwd_entry() {
    local user="$1" entry
    entry=$(getent passwd "$user" 2>/dev/null || true)
    if [[ -z "$entry" ]]; then
        entry=$(awk -F: -v u="$user" '$1 == u { print }' /etc/passwd 2>/dev/null || true)
    fi
    echo "$entry"
}

linux_id_taken() {
    local id="$1"
    getent passwd "$id" >/dev/null 2>&1 && return 0
    getent group "$id" >/dev/null 2>&1 && return 0
    awk -F: -v i="$id" '$3 == i { found = 1 } END { exit !found }' /etc/passwd 2>/dev/null && return 0
    awk -F: -v i="$id" '$3 == i { found = 1 } END { exit !found }' /etc/group 2>/dev/null && return 0
    return 1
}

# 找一个 UID 与 GID 都没被占用的系统号（从大往小，避开 100 附近的常用号）。
linux_free_system_id() {
    local min max candidate
    read -r min max <<<"$(linux_system_id_range)"
    for (( candidate = max; candidate >= min; candidate-- )); do
        linux_id_taken "$candidate" && continue
        echo "$candidate"
        return 0
    done
    return 1
}

# 老安装留下的共享账户可能是 `useradd -m -s /bin/bash` 建的：可登录、UID 在
# 人的号段里。这里只修这两条属性，别的一概不动（家目录、组、树都不重建）。
linux_repair_shared_account() {
    local user="$1" home="$2" entry uid gid shell target new_id
    entry=$(linux_passwd_entry "$user")
    [[ -n "$entry" ]] || return 0

    IFS=: read -r _ _ uid gid _ home shell <<<"$entry"
    target=$(linux_nologin_shell)

    if [[ "$shell" != "$target" && "$shell" != "/bin/false" && "$shell" != "/usr/bin/false" ]]; then
        mw_plan "🌊 Dry run: would set the '$user' account shell to $target (it is $shell)." \
            "🌊 试运行：将把 '$user' 账户的登录 shell 改成 ${target}（当前是 ${shell}）。"
        if ! mw_dry_run; then
            mw_say "🌊 The '$user' account is not a login account: setting its shell to $target." \
                "🌊 '$user' 账户不是给人登录的：把它的登录 shell 改成 ${target}。"
            as_privileged usermod -s "$target" "$user" || true
        fi
    fi

    # 只迁移 1000 以上的号（人的号段）；100 以下的包管理/守护进程号不动。
    if [[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 )); then
        new_id=$(linux_free_system_id || true)
        if [[ -z "$new_id" ]]; then
            mw_say "${YELLOW}🌊 No free system UID for '$user'; leaving it at $uid.${RESET}" \
                "${YELLOW}🌊 没有空闲的系统 UID 给 '$user'，先保留 ${uid}。${RESET}"
            return 0
        fi
        mw_plan "🌊 Dry run: would move the '$user' account from UID/GID $uid/$gid into the system range (UID $new_id), then re-own $home." \
            "🌊 试运行：将把 '$user' 账户从 UID/GID ${uid}/${gid} 迁到系统号段（UID ${new_id}），再把 ${home} 重新归它所有。"
        if ! mw_dry_run; then
            mw_say "🌊 Moving the '$user' account out of the human ID range ($uid → $new_id, system account)..." \
                "🌊 正在把 '$user' 账户从人的号段迁出去（${uid} → ${new_id}，系统账户）……"
            # 组号跟着走：树是 linuxwave:linuxwave，两个号必须一起变，否则
            # 一半文件归新 UID、一半归旧 GID，属主看起来正常却互相写不进去。
            as_privileged groupmod -g "$new_id" "$user" 2>/dev/null || true
            as_privileged usermod -u "$new_id" "$user" || return 0
            [[ -d "$home" ]] && as_privileged chown -R "$user:$user" "$home" || true
        fi
    fi
    return 0
}

prepare_linux_shared_account() {
    [[ "$(mw_platform)" == "linux" ]] || return 0
    local user home
    user="$(linux_shared_user)"
    home="$SYS_ROOT/home/$user"

    if mw_dry_run; then
        mw_plan "🌊 Dry run: would create the '$user' account (if missing) and open $home to all users." \
            "🌊 试运行：将创建 '$user' 账户（如果不存在），并把 ${home} 开放给所有用户。"
        # 账户已存在时把「属性要修什么」也提前说清楚 —— 这一条不写进计划，试运行就
        # 看不出老安装（可登录、UID 1001）会被怎么处理。
        linux_repair_shared_account "$user" "$home"
        return 0
    fi

    # 组先建（幂等）。两件事都依赖它：
    #   * 老安装留下的同账户主组未必叫 linuxwave（可能是 users），
    #     而后面 chown -R linuxwave:linuxwave 在组不存在时会直接失败；
    #   * 组已存在、账户不存在时，`useradd -m` 会报
    #     "group 'linuxwave' exists - if you want to add this user to that group, use -g" 并退出 9。
    as_privileged groupadd -f "$user" || true

    if id "$user" >/dev/null 2>&1; then
        mw_say "🌊 Account '$user' already exists." "🌊 账户 '$user' 已存在。"
        linux_repair_shared_account "$user" "$home"
    else
        mw_say "🌊 Creating the '$user' account..." "🌊 正在创建账户 '$user'……"
        if command -v useradd >/dev/null 2>&1; then
            # --system：号段落在 SYS_UID_MIN..MAX（默认 100-999），不占人的号段。
            # -s nologin：它只负责「拥有一棵树」，不需要能登录。
            as_privileged useradd --system -m -d "$home" -s "$(linux_nologin_shell)" -g "$user" "$user" || return 1
        else
            # Alpine 这类只有 BusyBox 的 adduser，没有 useradd
            as_privileged adduser -S -D -h "$home" -s "$(linux_nologin_shell)" -G "$user" "$user" || return 1
        fi
    fi

    # useradd -m 建出的家目录默认 750，别的用户连进都进不去。
    #
    # 这一步**不能**当成致命错误：账户可能是老安装留下的，家目录归 root:linuxwave
    # 而当前用户不是它的属主 —— 非属主 chmod 得到的是 EPERM（Operation not
    # permitted，注意不是 Permission denied），而安装本身并不需要 root（树已经可写）。
    # 于是降级成警告：装得成，只是「本机其他用户」暂时进不去，给一条能自己补的命令。
    if ! as_privileged chmod 755 "$home" 2>/dev/null; then
        mw_say "${YELLOW}🌊 Could not open $home to other users: you do not own it.${RESET}" \
               "${YELLOW}🌊 没能把 ${home} 开放给其他用户：它不是你的属主。${RESET}"
        mw_say "🌊 Run this once if other users should be able to run the packages:" \
               "🌊 如果本机其他用户也要能运行已装的包，手工执行一次："
        echo -e "${YELLOW}    sudo chmod 755 $home${RESET}"
    fi
    return 0
}

hand_over_linux_install() {
    # Linux 的最终属主：linuxwave:linuxwave，775（目录 setgid）。
    local dir="$1" user gid
    user="$(linux_shared_user)"

    if mw_dry_run; then
        mw_plan "🌊 Dry run: would hand $dir over to $user:$user with mode 775 (directory setgid), and add $CURRENT_USER to the '$user' group." \
            "🌊 试运行：将把 ${dir} 交给 ${user}:${user}，权限 775（目录带 setgid），并把 ${CURRENT_USER} 加进 '$user' 组。"
        return 0
    fi
    [[ -d "$dir" ]] || return 0

    # 组先补齐再 chown：`chown -R linuxwave:linuxwave` 在组缺失时报的是
    # "invalid user" / "invalid group"，而那正是「账户在、组不在」这种老安装的状态。
    as_privileged groupadd -f "$user" || true
    gid="$(getent group "$user" 2>/dev/null | cut -d: -f3 || true)"

    as_privileged chown -R "$user:$user" "$dir" || return 1
    as_privileged chmod -R u+rwX,g+rwX,o+rX,o-w "$dir" || return 1
    # setgid 只给目录：文件上的 setgid 是强制锁，含义完全不同。
    as_privileged find "$dir" -type d -exec chmod g+s {} + || return 1
    # 上面的 chmod -R 会把 sudo 包的 0700 一并放宽；交还整棵树之后要补回来。
    restore_sudo_packages || return 1

    # 组共享。三个坑（都是 LinuxWave 实测过的）：
    #   * `groupadd -f` 幂等 —— useradd -m 通常已经建了同名组，但装到已有账户的
    #     机器上时组可能不在；
    #   * 拿 gid 用 getent，非 glibc（Alpine/musl）没有它，所以必须 `|| true`，
    #     否则在 `set -eE` 下会把「查不到组」报成「安装失败」；
    #   * `id -G <用户名>` 查的是 /etc 数据库（要不要 usermod），不带参数的 `id -G`
    #     读的是**当前会话**的进程组（要不要重新登录）—— 两者混用会把「已写进
    #     /etc/group、但这个 shell 还没有该组」谎报成已生效。
    if [[ "$CURRENT_USER" != "$user" ]]; then
        if [[ -n "$gid" ]] && grep -qx "$gid" < <(id -G "$CURRENT_USER" 2>/dev/null | tr ' ' '\n'); then
            : # 已经在组里，什么都不用做
        else
            # usermod 失败不该让整个安装失败：树已经装好、也仍然可用，用户只是
            # 还得按提示用 sudo 装包。说清楚，不吞掉。
            if as_privileged usermod -aG "$user" "$CURRENT_USER" 2>/dev/null; then
                :
            else
                mw_say "${YELLOW}🌊 Could not add '$CURRENT_USER' to '$user' automatically.${RESET}" \
                       "${YELLOW}🌊 没能自动把 '$CURRENT_USER' 加进 '$user' 组。${RESET}"
                mw_say "🌊 Run it by hand: sudo usermod -aG $user $CURRENT_USER" \
                       "🌊 请手工执行：sudo usermod -aG ${user} ${CURRENT_USER}"
                return 0
            fi
        fi
        # 权限位立即生效，只有「个人的组身份」要等新的登录会话
        if ! grep -qx "$gid" < <(id -G 2>/dev/null | tr ' ' '\n'); then
            mw_say "${YELLOW}🌊 Group '$user' is set up; re-login (or run 'newgrp $user') so that" \
                   "${YELLOW}🌊 installing packages no longer needs sudo.${RESET}" \
                   "${YELLOW}🌊 '$user' 组已配置好；重新登录（或执行 newgrp ${user}）之后装包就不再需要 sudo。${RESET}"
            if linux_linger_enabled "$CURRENT_USER"; then
                mw_say "${YELLOW}🌊 Linger is enabled for '$CURRENT_USER': logging back in is not enough here --" \
                       "${YELLOW}🌊 reboot, or run: loginctl terminate-user $CURRENT_USER${RESET}" \
                       "${YELLOW}🌊 '$CURRENT_USER' 开启了 lingering：这台机器上仅重新登录不会刷新组身份，请重启，或执行：loginctl terminate-user ${CURRENT_USER}${RESET}"
            fi
        fi
    fi
    return 0
}

# lingering：systemd 的用户管理器跨登录存活（/var/lib/systemd/linger/<user>）。
# 它会一直带着「改组之前」启动时拿到的附加组，于是这台机器上「重新登录」并不
# 刷新组身份 —— 得结束整个用户会话或重启。这种时候只说「重新登录」是误导。
linux_linger_enabled() {
    local user="$1"
    [[ -f "/var/lib/systemd/linger/$user" ]] && return 0
    command -v loginctl >/dev/null 2>&1 || return 1
    [[ "$(loginctl show-user "$user" -p Linger --value 2>/dev/null || true)" == "yes" ]]
}

admin_group() {
    # 只在「当前用户确实是这个组的成员」时才用它。
    #
    # 走到这里说明安装已经成功 sudo 过（写 /opt、/usr/local 都要密码），所以当前
    # 用户是管理员这一点无需怀疑；把组设成管理员组，等于把「谁能改这个安装树」
    # 定义为「所有管理员」，而不是「当初装它的那个人」。
    #
    # 但仍要验证成员资格：有些环境（root 直接跑、容器里的非标准用户）不在这几个
    # 组里，那时退回当前用户的主组，免得 chown 到一个自己都不属于的组。
    local candidate
    for candidate in admin sudo wheel; do
        if ! grep -qx "$candidate" < <(id -Gn "$CURRENT_USER" 2>/dev/null | tr ' ' '\n'); then
            continue
        fi
        if dscl . -read "/Groups/$candidate" >/dev/null 2>&1 \
           || grep -qE "^${candidate}:" /etc/group 2>/dev/null; then
            echo "$candidate"
            return 0
        fi
    done
    id -gn "$CURRENT_USER"
}

lend_tree_to_user() {
    # 安装期间把树**暂时**交给调用者。**这不是最终属主**：装完由
    # hand_over_system_install 收回去，变成 root:<管理员组> 775（目录带 setgid）。
    #
    # 为什么需要它：自带 Python 与私有 venv 都是以**普通用户**身份写的
    # （ensure_portable_python 里的 mkdir/curl/tar、以及 `python -m venv`），
    # 树若已经是 root 所有，这些步骤会全部失败 —— 而且失败得很安静：自带
    # Python 只打一句「可能是网络」，venv 只打一句警告，最后依赖被 pip --user
    # 装进安装者自己的 site-packages，别的用户就用不了这套安装。
    #
    # MacWave 4.3.0 之前这两处是 `chown -R "$CURRENT_USER"`，语义正确；改成本函数之前
    # 请确认「还有没有以用户身份写树的步骤」，否则会重演上面那次退化。
    local dir="$1"
    [[ "$NEED_SUDO" == "true" ]] || return 0
    [[ -n "$dir" ]] || return 0
    if mw_dry_run; then
        mw_plan "🌊 Dry run: would lend $dir to $CURRENT_USER while the bundled Python and the venv are written." \
            "🌊 试运行：写自带 Python 与 venv 期间，将把 ${dir} 暂时交给 ${CURRENT_USER}。"
        return 0
    fi
    [[ -d "$dir" ]] || return 0
    sudo chown -R "$CURRENT_USER": "$dir" || return 1
    return 0
}

hand_over_system_install() {
    # 系统级安装（$PREFIX 不在家目录下）才需要动手；用户级本来就是自己的。
    #
    # mode：u+rwX,g+rwX,o+rX,o-w = 目录 2775（含 setgid）、普通文件 664、
    # 原有的可执行文件 775。o-w 不能省 —— 少了它就回到「任何本地用户都能替换
    # bin/ 里的链接」。
    local dir="$1" group
    [[ -n "$dir" ]] || return 0

    # Linux 走自己的那一套：属主是 linuxwave 账户，不是 root。
    if [[ "$(mw_platform)" == "linux" ]]; then
        hand_over_linux_install "$dir"
        return $?
    fi

    if mw_dry_run; then
        # 目录此刻还不存在（试运行不建），所以判断要放在 -d 检查之前。
        mw_plan "🌊 Dry run: would hand $dir over to root:$(admin_group) with mode 775 (directory setgid)." \
            "🌊 试运行：将把 ${dir} 交给 root:$(admin_group)，权限 775（目录带 setgid）。"
        return 0
    fi
    [[ -d "$dir" ]] || return 0
    group="$(admin_group)"
    # 调用方（NEED_HANDOVER）已经确保「要么需要提权、要么本来就是 root」。
    as_privileged chown -R "root:$group" "$dir" || return 1
    as_privileged chmod -R u+rwX,g+rwX,o+rX,o-w "$dir" || return 1
    # 只给目录加 setgid：文件上的 setgid 是另一种含义（强制锁），不该乱设。
    as_privileged find "$dir" -type d -exec chmod g+s {} + || return 1
    # 上面的 chmod -R 会把 sudo 包的 0700 一并放宽；交还整棵树之后要补回来。
    restore_sudo_packages || return 1
    return 0
}

restore_sudo_packages() {
    # hand_over_* 的 chmod -R 会让 sudo 包重新变成 775/664。每次交还整棵树后，
    # 按 .needs_sudo 标记把目标收回 root:wheel 0700。
    local marker pkg protected file
    [[ -d "$SHORE_DIR" ]] || return 0

    for marker in "$SHORE_DIR"/*/*/.needs_sudo; do
        [[ -e "$marker" ]] || continue
        pkg="${marker%/.needs_sudo}"
        as_privileged chown -R 0:0 "$pkg" || return 1

        if [[ -d "$pkg/bin" && -f "$pkg/.is_a_tree" ]]; then
            as_privileged chmod 700 "$pkg/bin" || return 1
        else
            # 单文件包：顶层就是那个可执行文件（Note/_DEPS 等不是可执行位）。
            while IFS= read -r file; do
                as_privileged chmod 700 "$file" || return 1
            done < <(find "$pkg" -maxdepth 1 -type f -perm -0100 -print)
        fi
    done

    if [[ -d "$SBIN_DIR" ]]; then
        as_privileged chown 0:0 "$SBIN_DIR" || return 1
        as_privileged chmod 755 "$SBIN_DIR" || return 1
    fi
    return 0
}

# 状态文件的权限：管理员组要能写。
#
# 安装会把树交给 root:<管理员组> 775，管理员组成员因此不用 sudo 就能装包；
# 而自更新写的是树内 <prefix>/var/config.sh，同一个组要是写不进去，每次升级都会
# 退回去要密码（2026-11-24 在 /opt 上实测）。让管理员组写状态文件不扩大权限面 ——
# 他们本来就能改整棵树。
state_file_mode() {
    echo 664
}

# 文件权限已经是 mode 就不动它：共享树里文件常归别的管理员（或 linuxwave 账户），
# 非属主 chmod 拿到的是 EPERM —— 权限本来就对的时候，那一步纯属自找失败。
file_mode_is() {
    local file="$1" want="$2" actual
    case "$(mw_platform)" in
        linux) actual="$(stat -c '%a' "$file" 2>/dev/null)" || return 1 ;;
        macos) actual="$(stat -f '%Lp' "$file" 2>/dev/null)" || return 1 ;;
        *) return 1 ;;
    esac
    [[ "$actual" == "$want" ]]
}

ensure_file_mode() {
    local file="$1" mode="$2"
    file_mode_is "$file" "$mode" && return 0
    run_cmd chmod "$mode" "$file"
}

state_file_mode_is_current() {
    file_mode_is "$1" "$(state_file_mode)"
}

ensure_state_file_mode() {
    ensure_file_mode "$STATE_FILE" "$(state_file_mode)"
}

mw_can_write() {
    # 能写这个路径吗？返回 0 可写 / 1 需要提权 / 2 写不进去但不是权限问题。
    #
    # 两步，先「猜」再「问」：
    #   1. `test -w` —— 权限位与 ACL 的静态判断，够快，也够挡住「/opt 属于 root」
    #      这类绝大多数情形；
    #   2. 真写一个空文件再删掉 —— `test -w` 只是读权限位，遇到目录上带 uchg 之类的
    #      标志、或者 ACL 与位掩码不一致时，它说能写而实际写不进去。既然安装的第一件
    #      事就是往里写，那就先写一次试试：探针失败与真安装失败是同一件事，只是早了几步。
    #
    # 探针失败要分两类，不能一律当成「需要提权」：
    #   Permission denied   → 提权能解决，返回 1；
    #   其它（只读文件系统、磁盘满、路径太深…）→ 提权也没用，返回 2 并留下原因，
    #   由调用方当场报出来。否则用户会先被要一次密码，然后在同一条路上再失败一次。
    #
    # 不存在的路径沿祖先往上找第一个存在的目录 —— 直接对不存在的路径 test -w 恒为假，
    # 会让每一次新装都判定成需要提权。
    local path="$1" probe errfile reason
    MW_WRITE_ERROR=""
    MW_WRITE_ERROR_PATH=""
    [[ -n "$path" ]] || return 1
    while [[ ! -e "$path" && "$path" != "/" ]]; do
        path="$(dirname "$path")"
    done
    [[ -d "$path" ]] || return 1
    [[ -w "$path" ]] || return 1

    # --dry-run 的承诺是「不写文件」，所以试运行只用上面那步静态判断；
    # --skip-probe 是用户显式要求跳过这次写探针（例如目标目录在别人的地盘上，
    # 不想留下任何痕迹，宁可事后由真正的写入报错）。
    if mw_dry_run || [[ "${CLI_SKIP_PROBE:-false}" == "true" ]]; then
        return 0
    fi

    errfile="$(mw_mktemp macwave-write-probe)"
    if probe="$(mktemp "$path/.macwave-write-probe.XXXXXX" 2>"$errfile")"; then
        rm -f "$probe" "$errfile"
        return 0
    fi
    reason="$(cat "$errfile" 2>/dev/null)"
    rm -f "$errfile"
    case "$reason" in
        *"Permission denied"*) return 1 ;;
    esac
    MW_WRITE_ERROR="$reason"
    MW_WRITE_ERROR_PATH="$path"
    return 2
}

mw_write_state() {
    # 两个目标都要能写；任何一处返回 2 都直接报错退出（提权解决不了）。
    local status=0
    mw_can_write "$1" || status=$?
    if [[ "$status" -eq 2 ]]; then
        mw_say_err "${RED_BOLD}🌊 Error: cannot create files in '$MW_WRITE_ERROR_PATH'.${RESET}" \
            "${RED_BOLD}🌊 错误：无法在 '$MW_WRITE_ERROR_PATH' 里创建文件。${RESET}"
        mw_say_err "🌊 ${MW_WRITE_ERROR}" "🌊 ${MW_WRITE_ERROR}"
        mw_say_err "🌊 This is not a privilege problem: sudo would fail the same way." \
            "🌊 这不是权限问题：提权也会一样失败。"
        mw_say_err "🌊 Fix the filesystem (read-only mount, full disk, …) or choose another directory." \
            "🌊 请处理文件系统本身（只读挂载、磁盘已满等），或者换一个目录。"
        exit 1
    fi
    return "$status"
}

# 升级模式下用调用方的结论：`wave selfupdate` 已经做过写探测（它自己那次就是
# 判据），这里再探测一遍只会在「组可写的共享安装」上问一次多余的密码。
if [[ "$SELFUPDATE_MODE" == "true" && -n "${MACWAVE_NEED_SUDO:-}" ]]; then
    if [[ "$MACWAVE_NEED_SUDO" == "1" ]]; then
        NEED_SUDO=true
    else
        NEED_SUDO=false
    fi
    mw_say "🌊 Privilege: $([ "$NEED_SUDO" = "true" ] && echo "administrator access (from selfupdate)" || echo "none needed (from selfupdate)")" \
           "🌊 提权：$([ "$NEED_SUDO" = "true" ] && echo "需要管理员权限（沿用自更新判定）" || echo "不需要（沿用自更新判定）")"
else
# `|| var=$?` 而不是直接取 $?：set -e 下裸调一个返回非零的函数会当场退出。
base_state=0
mw_write_state "$PREFIX" || base_state=$?
if [[ "$base_state" -eq 0 ]]; then
    NEED_SUDO=false
else
    NEED_SUDO=true
fi

# Linux 上还有一处只有 root 能改：共享账户的家目录 /home/linuxwave（useradd 建的
# 是 750，属主 root）。树本身可能已经可写（组成员、目录 setgid），于是上面的探针
# 说「不用提权」，可紧接着 prepare_linux_shared_account 的 chmod 就会拿到
# EPERM —— 安装在前几步莫名其妙地停下。这一类必须并进判定：需要根就一次问清密码。
#
# 升级（SELFUPDATE_MODE）不跑 prepare_linux_shared_account（见下方的调用点），
# 所以这条判据也不适用于升级 —— 否则 /home/linuxwave 是 755、组无写位时，每次
# selfupdate 都会为一次早已做完的 chmod 索要密码，而树本身是可写的。
if [[ "$SELFUPDATE_MODE" != "true" ]] && [[ "$NEED_SUDO" == "false" ]] && [[ "$(mw_platform)" == "linux" ]] && [[ "$(id -u)" != "0" ]]; then
    _shared_home="$SYS_ROOT/home/$(linux_shared_user)"
    if [[ -d "$_shared_home" ]] && [[ ! -w "$_shared_home" ]]; then
        NEED_SUDO=true
    fi
fi
fi

# 以 root 身份跑（`sudo bash install.sh`、容器里的 `--ci`）时 NEED_SUDO 为假 ——
# 但系统级安装仍要把属主/权限收尾成 root:<管理员组> 775，否则别的管理员就不能
# `wave install` 了（那正是 MacWave 4.3.2 起采用的共享安装模型）。
IS_ROOT=false
[[ "$(id -u)" == "0" ]] && IS_ROOT=true

# /opt/macwave 永远是共享安装：收了尾（root:<管理员组> 775）别的管理员才能装包。
NEED_HANDOVER=false
if [[ "$NEED_SUDO" == "true" ]] || [[ "$IS_ROOT" == "true" ]]; then
    NEED_HANDOVER=true
fi

# 需要动属主/权限时用它：普通用户走 sudo，本来就以 root 跑就直接执行
# （容器里未必装了 sudo）。**不要**在别处硬写 sudo —— 那会让 root 场景也依赖它。
as_privileged() {
    if [[ "$NEED_SUDO" == "true" ]]; then
        sudo "$@"
    else
        "$@"
    fi
}

run_cmd() {
    # 试运行只把命令打出来 —— 但默认模式打的是「一行一步」，命令清单归 --verbose。
    if mw_dry_run; then
        mw_verbose || return 0
        if [[ "$NEED_SUDO" == "true" ]]; then
            echo -e "${YELLOW}    sudo $*${RESET}"
        else
            echo -e "${YELLOW}    $*${RESET}"
        fi
        return 0
    fi
    # --verbose：把真正执行的命令打出来（+ 前缀与 mw_run 的写法一致，一眼能认出
    # 这行是命令而不是说明）。默认模式不打 —— 用户要看的是「装好了」。
    if mw_verbose; then
        if [[ "$NEED_SUDO" == "true" ]]; then
            echo -e "${YELLOW}    + sudo $*${RESET}"
        else
            echo -e "${YELLOW}    + $*${RESET}"
        fi
    fi
    if [[ "$NEED_SUDO" == "true" ]]; then
        sudo "$@"
    else
        "$@"
    fi
}

if [[ "$NEED_SUDO" == "true" ]]; then
    if mw_dry_run; then
        mw_plan "${YELLOW}🌊 Dry run: installing to $PREFIX needs administrator access; no password is asked now.${RESET}" \
            "${YELLOW}🌊 试运行：装到 ${PREFIX} 需要管理员权限，现在不会索取密码。${RESET}"
    elif [[ "$CLI_CI" == "true" ]]; then
        # --ci 不能停下来等密码：要么已经是 root，要么已有免密 sudo
        if ! sudo -n true 2> /dev/null; then
            echo -e "${RED_BOLD}🌊 Error: this install needs privilege, but --ci cannot ask for a password.${RESET}" >&2
            echo -e "${RED_BOLD}🌊 Run as root, or configure passwordless sudo for the install user.${RESET}" >&2
            exit 1
        fi
    else
        mw_say "${YELLOW}🌊 Granting temporary administrator access for installation...${RESET}" "${YELLOW}🌊 正在申请临时管理员权限以完成安装……${RESET}"
        sudo -v
        # 保活。整个安装过程会调用几十次 sudo（写文件、chown、chmod、建目录），
        # 而 sudo 的凭据缓存默认只有 5 分钟 —— 一旦下载某一步（比如 36 MB 的便携
        # Python）超过这个时间，下一次 sudo 会重新要密码，而那时它拿不到终端，
        # 结果就是 `sudo: timed out`，整次安装以 exit 1 结束，看起来像别的地方坏了。
        # 真机踩到过：15 分钟的 Python 下载之后，写启动器那一步卡死在这里。
        start_sudo_keepalive
    fi
fi

# ==========================================
# 文件清单（内嵌在脚本头部）
# ==========================================
#
# 这一版的安装树该长什么样，只写在脚本开头那一段 heredoc 里：每行
#
#     <仓库内路径> <0|1 是否 +x> <sha256>
#
# 为什么跟着脚本走而不是再下一个清单文件：装什么由**一份被签名的文件**说了算，
# 读一个脚本就能完整审计；顺带少一次网络往返。清单与「怎么装」因此永远是同一个
# 版本的 —— 以前它们分居两处，漂移只会在某一条路径上出错。
#
# 清单的生成在服务端（scripts/build_installer.py），它同时把版本号写进脚本。
# 这里只负责把它落到临时文件，好让下面的 sync_tree 用同一套 `while read` 逻辑。

read_toml_string() {
    # read_toml_string <文本> <键> —— 取平铺的字符串值，去掉引号与行尾注释。
    # 只剩 Python 引导那一步在用（pythondata/latest.toml），见文件末尾。
    printf '%s\n' "$1" \
        | sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" \
        | head -n 1
}

MANIFEST_TMP=""
MANIFEST_COUNT=0

cleanup_manifest() {
    if [[ -n "$MANIFEST_TMP" ]]; then
        rm -f "$MANIFEST_TMP"
    fi
}
cleanup_on_exit() {
    stop_sudo_keepalive
    cleanup_manifest
}
trap cleanup_on_exit EXIT

prepare_manifest() {
    # 把内嵌清单写进临时文件。校验只有一件事：格式对不对（路径 + 0/1 + 64 位哈希）。
    # 内容不需要额外校验 —— 它就在正在被执行的这个脚本里。

    if [[ "$MW_IS_TEMPLATE" == "true" ]]; then
        echo -e "${RED_BOLD}🌊 Error: this install.sh carries no file list.${RESET}" >&2
        echo -e "${YELLOW}🌊 It is a template, not a release artifact. Download the installer from:${RESET}" >&2
        echo -e "${YELLOW}🌊   https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh${RESET}" >&2
        echo -e "${YELLOW}🌊 Nothing was installed.${RESET}" >&2
        exit 1
    fi
    if ! grep -qE '^[^ ]+ [01] [0-9a-f]{64}$' <<<"$MANIFEST"; then
        echo -e "${RED_BOLD}🌊 Error: the embedded file list is malformed.${RESET}" >&2
        echo -e "${RED_BOLD}🌊 Nothing was installed. Please report this to the administrator.${RESET}" >&2
        exit 1
    fi

    MANIFEST_TMP="$(mktemp)"
    printf '%s\n' "$MANIFEST" > "$MANIFEST_TMP"
    MANIFEST_COUNT="$(grep -c . "$MANIFEST_TMP" || true)"
    mw_detail "🌊 Manifest: $MANIFEST_COUNT file(s)" "🌊 清单：${MANIFEST_COUNT} 个文件"
}

# -------------------- 新轨（MacWave 4.7 起）--------------------

CORE_TREE=""

stage_core_tree() {
    # 一次性把整棵 tag 取回来。成功则 CORE_TREE 指向解开的树，sync_tree 里逐个文件
    # 从它拷贝；失败就留空，退回逐文件下载。
    #
    # 两个条件都要满足才试整包：
    #   * BASE_URL 就是「$CORE_URL/${ref}」—— 有人把它换成别处（sandbox_test 用
    #     file:// 指向一棵现成的树）时，那里没有 archive.tar.gz，去试只会多打一行
    #     「整包取不到」的警告、让测试输出变脏；
    #   * 而且是 http(s) —— file:// 没有意义。
    CORE_TREE=""
    if mw_dry_run; then
        mw_plan "🌊 Dry run: would fetch the whole $MACWAVE_VERSION tree as one archive." \
            "🌊 试运行：会把 ${MACWAVE_VERSION} 的整棵代码树当一个压缩包取回。"
        return 0
    fi
    [[ "$BASE_URL" == "$CORE_URL/$MW_CORE_REF" ]] || return 0
    case "$BASE_URL" in
        http://*|https://*) ;;
        *) return 0 ;;
    esac

    local work archive
    work="$(mktemp -d)"
    archive="$work/core.tar.gz"
    mw_say "🌊 Fetching the $MACWAVE_VERSION tree" "🌊 正在取 ${MACWAVE_VERSION} 的代码树"
    mw_detail "🌊   one archive, not 90 requests: $(mw_redact "$CORE_ARCHIVE_URL")" \
              "🌊   一个压缩包，不是 90 次请求：$(mw_redact "$CORE_ARCHIVE_URL")"
    if mw_download "$CORE_ARCHIVE_URL" "$archive" 300 \
       && mkdir -p "$work/tree" \
       && tar -xzf "$archive" -C "$work/tree" --strip-components=1 2>/dev/null; then
        rm -f "$archive"
        CORE_TREE="$work/tree"
        return 0
    fi
    rm -rf "$work"
    mw_say "${YELLOW}🌊 Could not fetch the archive; falling back to per-file download.${RESET}" \
           "${YELLOW}🌊 整包取不到，退回逐文件下载。${RESET}"
    return 0
}

sync_tree() {
    # 按清单把安装树拉齐。**只下不一致的那些** —— 本地已有且 sha256 对得上的直接跳过，
    # 这就是「增量更新」：以前靠生成两张差异表（full / delta），现在靠比对。
    #
    # 每一条都必须是「下到了、校验过了、权限对了」才继续；任何一条失败就 exit，
    # 因为清单不齐的树会让 wave 起不来，而版本凭据还没写（写在那之后）。
    local path exec_flag expect_sha destination url digest
    local downloaded=0 kept=0 total=0 planned=0
    # CORE_TREE 非空 = 整包已经解开，逐个文件从本地拷，不再发 90 次 HTTP。

    stage_core_tree

    while read -r path exec_flag expect_sha; do
        [[ -n "$path" ]] || continue
        total=$((total + 1))
        # 清单里的空格是 \  转义的（格式先定死，现无这种路径）
        path="${path//\\ / }"
        destination="$PREFIX/$path"
        # BASE_URL 就是「这一版的代码在哪」（= CORE_URL/${版本 tag}）。用它而不是
        # 自己拼：sandbox_test 只改 BASE_URL 这一行来指向离线镜像。
        url="$BASE_URL/$path"

        if [[ -f "$destination" && "$expect_sha" != "-" ]]; then
            digest="$(mw_sha256 "$destination")"
            if [[ "$digest" == "$expect_sha" ]]; then
                kept=$((kept + 1))
                mw_detail "🌊   = $path (already current)" "🌊   = ${path}（已是最新）"
                # 已存在的文件也要确认权限：上一版可能把它当成数据文件发下来的
                if [[ "$exec_flag" == "1" && ! -x "$destination" ]]; then
                    run_cmd chmod +x "$destination"
                fi
                continue
            fi
        fi

        if mw_dry_run; then
            planned=$((planned + 1))
            mw_detail "🌊   would download $path" "🌊   将下载 ${path}"
            continue
        fi

        # 安装根是提权建的（属 root），所以建目录、落文件都必须走 as_privileged。
        # 下载先写用户可写的临时文件再 mv 就位 —— curl 没法直接往 root 目录写。
        if ! as_privileged mkdir -p "$(dirname -- "$destination")"; then
            echo -e "${RED_BOLD}🌊 Error: cannot create $path in the install directory.${RESET}" >&2
            echo -e "${RED_BOLD}🌊 错误：无法在安装目录里创建 ${path}。${RESET}" >&2
            install_failure_notice 1
            exit 1
        fi
        if [[ -n "$CORE_TREE" && -f "$CORE_TREE/$path" ]]; then
            # 整包那条路上不打 90 行「Downloading x」—— 没有信息量，只是噪音。
            if ! as_privileged cp "$CORE_TREE/$path" "$destination"; then
                echo -e "${RED_BOLD}🌊 Error: cannot write $path (from the core archive).${RESET}" >&2
                echo -e "${RED_BOLD}🌊 错误：无法写入 ${path}（来自整包）。${RESET}" >&2
                install_failure_notice 1
                exit 1
            fi
        else
            mw_detail "🌊 Downloading $path..." "🌊 正在下载 ${path}……"
            mw_detail "🌊     $(mw_redact "$url")" "🌊     $(mw_redact "$url")"
            local tmp_dl=""
            tmp_dl="$(mw_mktemp summerwave-dl)" || tmp_dl=""
            if [[ -z "$tmp_dl" ]] || ! mw_download "$url" "$tmp_dl" 60; then
                [[ -n "$tmp_dl" ]] && rm -f "$tmp_dl"
                echo -e "${RED_BOLD}🌊 Error: cannot download $path.${RESET}" >&2
                echo -e "${RED_BOLD}🌊   $(mw_redact "$url")${RESET}" >&2
                echo -e "${RED_BOLD}🌊 If every file fails like this, the mirror has not synced $MACWAVE_VERSION yet.${RESET}" >&2
                echo -e "${RED_BOLD}🌊 Run scripts/mirror-sync/mirror-sync.sh on the mirror (see docs/MIRROR-SETUP.md).${RESET}" >&2
                install_failure_notice 1
                exit 1
            fi
            if ! as_privileged mv -f "$tmp_dl" "$destination"; then
                rm -f "$tmp_dl"
                echo -e "${RED_BOLD}🌊 Error: cannot write $path into the install directory.${RESET}" >&2
                echo -e "${RED_BOLD}🌊 错误：无法把 ${path} 写进安装目录。${RESET}" >&2
                install_failure_notice 1
                exit 1
            fi
        fi

        if [[ "$expect_sha" != "-" ]]; then
            digest="$(mw_sha256 "$destination")"
            if [[ "$digest" != "$expect_sha" ]]; then
                echo -e "${RED_BOLD}🌊 Error: $path does not match the published file list.${RESET}" >&2
                echo -e "${RED_BOLD}🌊   expected $expect_sha${RESET}" >&2
                echo -e "${RED_BOLD}🌊   got      ${digest:-<unreadable>}${RESET}" >&2
                echo -e "${RED_BOLD}🌊 The mirror copy is probably stale; re-run the mirror sync.${RESET}" >&2
                install_failure_notice 1
                exit 1
            fi
        fi

        if [[ "$exec_flag" == "1" ]]; then
            run_cmd chmod +x "$destination"
        fi
        downloaded=$((downloaded + 1))
    done < "$MANIFEST_TMP"

    if mw_dry_run; then
        mw_say "🌊 Dry run: $planned of $total file(s) would be downloaded, $kept already up to date." \
               "🌊 试运行：共 ${total} 个文件，将下载 ${planned} 个，${kept} 个已是最新。"
    elif [[ "$kept" -gt 0 || "$downloaded" -gt 0 ]]; then
        mw_say "🌊 $downloaded file(s) downloaded, $kept already up to date (of $total)." \
               "🌊 已下载 ${downloaded} 个文件，${kept} 个已是最新（共 ${total} 个）。"
    fi

    prune_tree
}

# 清单管理的目录：只有这些目录里的文件会被 prune 删掉。
#
# 为什么要一张**写死在脚本里**的名单，而不是从清单里推：改名（lib/ → core/）之后
# 旧目录已经不在新清单里了，从清单推就永远推不到它 —— 而那正是必须删掉的东西。
# 加一个组件/资源目录时这里要跟着加一行；test/meta/structure_test.bash 会盯着。
MANAGED_ROOTS="cli config lib net pkg surfboard man info Keys"

prune_tree() {
    # 声明式收敛：清单里没有的、但躺在清单管理目录里的文件，删掉。
    #
    # 为什么必须有这一步：`sync_tree` 只会覆盖与新增，从不删除。升级到文件集合
    # **变小**的版本（改名的模块、拆分的文件、换了目录）时，旧文件会留在原地。
    # 旧模块留在 lib/ 里就是「同一份代码有两个副本」，sys.path 一变就会跑到旧代码
    # 上 —— 这类故障看起来像「升级没生效」，实际是两份都在。
    #
    # 边界（宁可漏删，不可越界）：
    #   * 只碰上面 MANAGED_ROOTS 里的目录；Shore/（已装包）、var/（状态）、
    #     venv/、python/、downloads/ 一律不动。
    #   * 只删**不在清单里**的普通文件与符号链接；目录留着（空的也没关系）。
    #   * 清单里有的路径一律不删，哪怕哈希对不上（那是下面下载阶段的事）。
    local root keep line rest removed=0 file relative
    [[ -f "$MANIFEST_TMP" ]] || return 0

    keep="$(mktemp)"
    # 清单每行是 `<路径> <0|1> <sha 或 ->`。路径里若含空格，在清单里写成 `\ `，
    # 所以不能按空格切三段 —— 从**右边**剥两个字段，剩下的整体就是路径。
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        line="${line% }"
        line="${line% *}"          # 去掉 sha
        rest="${line% *}"          # 去掉 exec 标志
        [[ -n "$rest" ]] || continue
        printf '%s\n' "${rest//\\ / }"
    done < "$MANIFEST_TMP" | sort -u > "$keep"

    for root in $MANAGED_ROOTS; do
        [[ -d "$PREFIX/$root" ]] || continue
        while IFS= read -r file; do
            [[ -n "$file" ]] || continue
            relative="${file#"$PREFIX"/}"
            if grep -qxF -- "$relative" "$keep"; then
                continue
            fi
            if mw_dry_run; then
                mw_detail "🌊   would remove $relative (no longer shipped)" \
                          "🌊   将删除 ${relative}（新版本已不再提供）"
                removed=$((removed + 1))
                continue
            fi
            if rm -f -- "$file"; then
                removed=$((removed + 1))
            else
                rm -f "$keep"
                echo -e "${RED_BOLD}🌊 Error: cannot remove $relative, which this version no longer ships.${RESET}" >&2
                echo -e "${RED_BOLD}🌊 Leaving it would let the old copy shadow the new one.${RESET}" >&2
                install_failure_notice 1
                exit 1
            fi
        done < <(find "$PREFIX/$root" \( -type f -o -type l \) 2>/dev/null)
    done
    rm -f "$keep"

    if [[ "$removed" -gt 0 ]]; then
        if mw_dry_run; then
            mw_say "🌊 Dry run: would remove $removed file(s) this version no longer ships." \
                   "🌊 试运行：将删除 ${removed} 个新版本不再提供的文件。"
        else
            mw_say "🌊 Removed $removed file(s) this version no longer ships (renamed or dropped)." \
                   "🌊 已删除 ${removed} 个新版本不再提供的文件（改名或已移除）。"
        fi
    fi
    return 0
}

# 清单只有一条来源：脚本自带的那些行。落到临时文件，供下面 sync_tree 逐条比对。
if ! mw_dry_run; then
    prepare_manifest
else
    mw_plan "🌊 Dry run: would download only the files that differ from the embedded list, and prune what this version no longer ships (--verbose lists each)." \
        "🌊 试运行：只下载与内嵌清单不一致的文件，并清掉新版本不再提供的文件（--verbose 会逐条列出）。"
fi

# ==========================================
# 创建目录
# ==========================================

# 0.1.0 起：bin/ 只放无版本号的软链接（MacWave 4.x 的 links/ 并进来了），
# 解开的包与依赖都在 Shore/<名>/<版本>/，靠 Note 区分。
INSTALL_DIR="$PREFIX/bin"
LINKS_DIR="$INSTALL_DIR"
SHORE_DIR="$PREFIX/Shore"
REPO_DIR="$PREFIX/pkg"
SURFBOARD_DIR="$PREFIX/surfboard"
LIB_DIR="$PREFIX/lib"
NET_DIR="$PREFIX/net"
CLI_DIR="$PREFIX/cli"
# 程序代码目录。与 <prefix>/var（状态）不是一回事，变量名必须能一眼分开。
CONFIG_CODE_DIR="$PREFIX/config"
# 文档资源：装进安装树，但不进 sys.path（见 scripts/assets.txt）
MAN_DIR="$PREFIX/man"
INFO_DIR="$PREFIX/info"
# 发布签名用的公钥。装进来之后 <prefix>/Keys/*.asc 就是验签的信任根，
# 用户不必再去官网另找一份（那一步恰恰最容易被换掉）。
KEYS_DIR="$PREFIX/Keys"
DEPS_DIR="$SHORE_DIR"
DOWNLOAD_DIR="$PREFIX/downloads/tmp"
# 自带 curl：网络能力的一部分，不是软件包。绝对路径 <prefix>/libexec/curl，
# 不链接 Shore/ —— 卸载任何包都不该把下载能力一起卸掉。
# sbin/ 从 0.3.3 起留给「需要 sudo 的用户命令」；内部工具放 libexec/。
SBIN_DIR="$PREFIX/sbin"
LIBEXEC_DIR="$PREFIX/libexec"

# 状态：一棵树一份，就在树里。<prefix>/var/config.sh 记版本号与构建号，
# 没有 config.json、没有外部配置目录（见 config/configpaths.py）。
STATE_DIR="$PREFIX/var"
STATE_FILE="$STATE_DIR/config.sh"
MW_OPTIONAL_RESULT=""

mw_try() {
    # mw_try <命令...>：跑一个「失败也无所谓」的命令，stdout 存进 MW_OPTIONAL_RESULT。
    # 失败时不惊动 ERR trap —— 否则用户会先看到「Installation did not finish」，
    # 几百行之后再看到「Installation complete!」，比不提示更糟。
    #
    # 旗标必须在**命令替换的整个生命周期内**保持设置：`set -E` 让 ERR trap 传进
    # 子 shell，而子 shell 退出时如果那条命令返回非零，trap 照样会响。所以赋值写进
    # 本函数内部，而不是让调用方写 `X="$(mw_try ...)"`。
    local output
    MW_FAILURE_HANDLED=1
    output="$("$@")" && MW_OPTIONAL_RESULT="$output" || MW_OPTIONAL_RESULT=""
    unset MW_FAILURE_HANDLED
    return 0
}

# 中途失败时给出明确指引。刻意**不自动删除**已下载的内容：升级安装时
# 删掉安装树会把用户原有的可用安装一起毁掉，重跑安装器才是安全的做法。
install_failed() {
    local code=$?

    # 有些失败是**预期之内**的：自带解释器取不到时会回落到系统 python3，
    # 安装照常完成。那些地方用 mw_optional 包着，会临时立这个旗标，
    # 于是这里不报「安装未完成」—— 否则用户看到的是「安装失败」接着
    # 「Installation complete!」，比没有提示更糟。
    if [[ -n "${MW_FAILURE_HANDLED:-}" ]]; then
        return 0
    fi

    install_failure_notice "$code"
}
trap install_failed ERR

# Linux 上先把 /home/linuxwave 准备好（建账户、开权限），再往里建树 ——
# 反过来的话 mkdir -p 会以 root 建出一个属主不对的家目录。
#
# 升级不跑：账户与家目录在首次安装时就已经配好，重跑只剩 `chmod 755 /home/linuxwave`
# 这一条要 root 的动作（它归 linuxwave 账户、组无写位），于是每次 selfupdate 都会
# 为此索要密码 —— 而升级只写那棵已经可写的安装树，本来不需要提权。
if [[ "$SELFUPDATE_MODE" != "true" ]]; then
    prepare_linux_shared_account
fi

# 一次建齐。mkdir -p 是幂等的，拆成十五条命令只会让 --verbose 的命令清单变长；
# 而 $LINKS_DIR 与 $INSTALL_DIR、$DEPS_DIR 与 $SHORE_DIR 本来就是同一个目录
# （MacWave 1.0 把 links/、deps/ 并掉了），原先那两条重复的 mkdir 只是历史的残留。
mw_plan "🌊 Dry run: would create the installation tree under $DISPLAY_DIR (--verbose lists every directory)." \
    "🌊 试运行：将在 ${DISPLAY_DIR} 下建出安装树（--verbose 会列出每个目录）。"
run_cmd mkdir -p "$INSTALL_DIR" "$SHORE_DIR" "$REPO_DIR" "$SURFBOARD_DIR" "$LIB_DIR" \
    "$NET_DIR" "$CLI_DIR" "$CONFIG_CODE_DIR" "$MAN_DIR/man1" "$INFO_DIR" "$KEYS_DIR" \
    "$DOWNLOAD_DIR" "$STATE_DIR" "$SBIN_DIR" "$LIBEXEC_DIR"
# sbin 必须可遍历，否则 sudo 的 PATH 查找/command -v 会失败；真正的 root-only
# 限制在包的目标文件上（depsmanager.sh 的 0700 root:wheel）。
#
# 但「可遍历」是目的，755 只是手段。升级场景里这棵树往往还是上一次用 sudo 建的
# （属主 root、组可写），而这一次不需要提权 —— 非属主 chmod 拿到的是 EPERM
# （Operation not permitted），在 `set -e` 下会把一次本来能成的升级整个中断：
#
#   chmod: Unable to change file mode on /opt/macwave/libexec: Operation not permitted
#   🌊 Installation did not finish (exit 1).
#
# 所以改不动数字时退一步只要求「已经能遍历」；连遍历都不行才是真问题（那种情况
# 通常是 0700 root:wheel，要给的是「用 sudo 重跑」而不是一句 chmod 报错）。
ensure_traversable() {
    local dir=$1
    # chmod 自己的报错在这里没有信息量：下面会给出「跳过」或「用 sudo 重跑」的结论。
    if run_cmd chmod 755 "$dir" 2>/dev/null; then
        return 0
    fi
    if [[ -x "$dir" && -r "$dir" ]]; then
        mw_say "🌊 $dir is not ours to chmod; keeping its current mode (already traversable)." \
            "🌊 $dir 的属主不是当前用户，chmod 跳过（它已经可遍历，不影响使用）。"
        return 0
    fi
    mw_say_err "🌊 Error: $dir is not traversable and cannot be fixed without privilege." \
        "🌊 错误：$dir 不可遍历，且不提权改不动。"
    mw_say_err "🌊 Re-run the installer with sudo." "🌊 请用 sudo 重新运行安装程序。"
    return 1
}
ensure_traversable "$SBIN_DIR"
ensure_traversable "$LIBEXEC_DIR"

# 自带 curl 的来源，按优先级：
#   1. 发布树里的 libexec/curl（构建流水线放置）；
#   2. 已经装好的 <prefix>/libexec/curl（升级时保留）；
#   3. 从 Runtime 下载 curl@<version>.<platform>（按平台校验 sha256）。
# 复制失败不阻断安装：普通下载仍走 requests，只有显式 --http-version/--proto/
# --tls-* 时才需要它，那时缺了会给出明确错误。
install_libexec_curl() {
    local source="" tag="$MW_OS_TAG-$MW_ARCH_TAG" sha="" url tmp
    case "$tag" in
        macos-arm64) sha="3680e78c807e4ad5d24b22b315cfa4ad2f1abb5a50d7cb65654299b93fb8c728" ;;
        macos-amd64) sha="5bdb920bd2f2ef9b71fdc9064b7f50bea0ec57475045fa85e32aa15c83cc9e3d" ;;
        linux-amd64) sha="e883d42260aa1f928df4fe95003192984eb14a94f14aadc99cbbb22b2e96b04e" ;;
        linux-arm64) sha="1957db60d935cdf7ad1755a8c72df11dfaf7c68f89e6f76a11b48faa4c8aa01f" ;;
    esac

    if [[ -n "${CORE_TREE:-}" && -x "$CORE_TREE/libexec/curl" ]]; then
        source="$CORE_TREE/libexec/curl"
    elif [[ -x "$LIBEXEC_DIR/curl" ]]; then
        mw_detail "🌊   Bundled curl kept: $LIBEXEC_DIR/curl" \
                  "🌊   保留自带 curl：$LIBEXEC_DIR/curl"
        return 0
    elif [[ -n "$sha" ]]; then
        url="$RUNTIME_URL/curl-$CURL_VERSION/curl@$CURL_VERSION.$tag"
        tmp="$(mw_mktemp summerwave-curl)"
        mw_plan "🌊   Bundled curl: $LIBEXEC_DIR/curl" "🌊   自带 curl：$LIBEXEC_DIR/curl"
        if ! mw_dry_run; then
            if mw_download "$url" "$tmp" 120; then
                if [[ "$(mw_sha256 "$tmp")" == "$sha" ]]; then
                    run_cmd cp "$tmp" "$LIBEXEC_DIR/curl.new" || { rm -f "$tmp"; return 0; }
                    run_cmd chmod 755 "$LIBEXEC_DIR/curl.new" || { rm -f "$tmp"; return 0; }
                    run_cmd mv "$LIBEXEC_DIR/curl.new" "$LIBEXEC_DIR/curl" || { rm -f "$tmp"; return 0; }
                else
                    mw_note "🌊 Bundled curl failed its sha256 check; keeping the system one"
                fi
            fi
            rm -f "$tmp"
        fi
        return 0
    else
        # 不要复制系统 curl：macOS 上复制出来的二进制一旦发起网络请求会被
        # 系统杀掉（SIGKILL），而且版本也不受控。
        mw_note "🌊 No bundled curl for $tag; --http-version/--proto/--tls-* are unavailable" \
                "🌊 $tag 没有自带 curl；--http-version/--proto/--tls-* 不可用"
        return 0
    fi

    mw_plan "🌊   Bundled curl: $LIBEXEC_DIR/curl" "🌊   自带 curl：$LIBEXEC_DIR/curl"
    if mw_dry_run; then
        return 0
    fi
    run_cmd cp "$source" "$LIBEXEC_DIR/curl.new" || return 0
    run_cmd chmod 755 "$LIBEXEC_DIR/curl.new" || return 0
    run_cmd mv "$LIBEXEC_DIR/curl.new" "$LIBEXEC_DIR/curl" || return 0
}

# 内置 openssl：安装器用它算每个下载文件的 sha256，`wave selfupdate` 用它验
# 安装器签名。**必须在 sync_tree 之前就位** —— 那之后每次校验都会优先用它。
#
# 与 curl 的差别只有一点：curl 缺了不影响装包（只是没有 --http-version 那些），
# openssl 缺了就没有哈希工具可用了，所以这里失败要明确说清楚，而不是静默跳过。
install_libexec_openssl() {
    local source="" tag="$MW_OS_TAG-$MW_ARCH_TAG" sha="" url tmp
    case "$tag" in
        macos-arm64) sha="78460a8893664133b91b44f3f75bf79e93ec36cd2fbab12b61573ba70586b80f" ;;
        macos-amd64) sha="fe3e40afe667870438cee7bf9b5af139826b49b8dae4aa1b712ecd9f34f81cc8" ;;
        linux-amd64) sha="461b24c7933d444c1b91f119f567debc9ca204e1df2de61de6d2be9d724d5ff0" ;;
        linux-arm64) sha="f17384670e0f71dd1804b156cd98cd3b514eec3a482bc1b1f19ccc15bd9420ad" ;;
    esac

    if [[ -n "${CORE_TREE:-}" && -x "$CORE_TREE/libexec/openssl" ]]; then
        source="$CORE_TREE/libexec/openssl"
    elif [[ -x "$LIBEXEC_DIR/openssl" ]]; then
        mw_detail "🌊   Bundled openssl kept: $LIBEXEC_DIR/openssl" \
                  "🌊   保留自带 openssl：$LIBEXEC_DIR/openssl"
        return 0
    elif [[ -n "$sha" ]]; then
        url="$RUNTIME_URL/openssl-$OPENSSL_VERSION/openssl@$OPENSSL_VERSION.$tag"
        tmp="$(mw_mktemp summerwave-openssl)"
        mw_plan "🌊   Bundled openssl: $LIBEXEC_DIR/openssl" "🌊   自带 openssl：$LIBEXEC_DIR/openssl"
        if ! mw_dry_run; then
            if ! mw_download "$url" "$tmp" 120; then
                rm -f "$tmp"
                mw_note "🌊 Could not fetch the bundled openssl for $tag; will use a system one if present" \
                        "🌊 取不到 $tag 的自带 openssl；有系统那份就先用着"
                return 0
            fi
            if [[ "$(mw_sha256 "$tmp")" != "$sha" ]]; then
                rm -f "$tmp"
                mw_note "🌊 Bundled openssl failed its sha256 check; keeping the system one" \
                        "🌊 自带 openssl 校验不符，继续用系统那份"
                return 0
            fi
            run_cmd cp "$tmp" "$LIBEXEC_DIR/openssl.new" || { rm -f "$tmp"; return 0; }
            run_cmd chmod 755 "$LIBEXEC_DIR/openssl.new" || { rm -f "$tmp"; return 0; }
            run_cmd mv "$LIBEXEC_DIR/openssl.new" "$LIBEXEC_DIR/openssl" || { rm -f "$tmp"; return 0; }
            rm -f "$tmp"
            # 刚装好的这份立刻接管后续所有哈希，别再回到 PATH 上去
            _MW_SHA256_TOOL="$LIBEXEC_DIR/openssl"
            _MW_SHA256_KIND=openssl
        fi
        return 0
    fi

    mw_plan "🌊   Bundled openssl: $LIBEXEC_DIR/openssl" "🌊   自带 openssl：$LIBEXEC_DIR/openssl"
    if mw_dry_run; then
        return 0
    fi
    run_cmd cp "$source" "$LIBEXEC_DIR/openssl.new" || return 0
    run_cmd chmod 755 "$LIBEXEC_DIR/openssl.new" || return 0
    run_cmd mv "$LIBEXEC_DIR/openssl.new" "$LIBEXEC_DIR/openssl" || return 0
    _MW_SHA256_TOOL="$LIBEXEC_DIR/openssl"
    _MW_SHA256_KIND=openssl
}

# 状态文件（<prefix>/var/config.sh）不在这里写：它是「装好了」的凭据，必须等
# 文件真的下完才落盘 —— 见下面「写入版本凭据」一节。

# ==========================================
# ==========================================
# 同步文件
# ==========================================
#
# 按清单里逐条的 sha256 比对，只下不一致的那些 —— 这就是「增量更新」：以前靠生成
# 两张差异表（full / delta），现在靠比对。逻辑全在本文件里，没有「下载一段代码去
# 执行」这回事。

# 先落 openssl：下面 sync_tree 的每个文件都要算 sha256，第一步就该用自带那份。
mw_try install_libexec_openssl

if ! mw_dry_run; then
    sync_tree
fi

# 自带 curl 不属于 sync_tree 的清单（那是 Python/资源目录），单独落地。
mw_try install_libexec_curl

# ==========================================
# 写入版本凭据（必须在文件全部到位之后）
# ==========================================
# 顺序不能反：这份文件是客户端判断「装没装好、要不要再修」的唯一依据。先写它、
# 后下载，中途失败就会留下「版本号前进、文件还是旧的」这种最难查的状态 ——
# `wave selfupdate` 比完版本号就说已是最新，永远不会再修。
#
# 一棵树只有这一份状态：<prefix>/var/config.sh。用 .sh 而不是 JSON 的理由见
# config/configpaths.py 里 STATE_FILE_NAME 那段注释：shell 写它是一行 heredoc。
# MACWAVE_INSTALLED_AT 只给人看（排查「这台机器什么时候装的」），代码不读它。
if ! mw_dry_run; then
    run_cmd tee "$STATE_FILE" > /dev/null << EOF
# Summerwave state file —— 由 install.sh / selfupdate.sh 生成，会被覆盖。
# 不要手工编辑：版本号在这里，升级用 wave selfupdate。
MACWAVE_VERSION='$MACWAVE_VERSION'
$( [[ -n "$BUILD_NUMBER" ]] && printf "MACWAVE_BUILD='%s'\n" "$BUILD_NUMBER" )
MACWAVE_CHANNEL='$MW_CHANNEL'
MACWAVE_INSTALLED_AT='$(date -u +%Y-%m-%dT%H:%M:%SZ)'
EOF
    ensure_state_file_mode
    mw_say "🌊 Version saved to $STATE_FILE" "🌊 版本信息已保存到 $STATE_FILE"

    if [[ "$NEED_HANDOVER" == "true" ]]; then
        hand_over_system_install "$PREFIX"
    fi
fi

# ==========================================
# Python 运行环境（私有 venv + 启动器）
# ==========================================

# 为什么不用 PATH 上的 python3 直接当入口：
#   macOS 上 `python3` 可能指向 Homebrew 管理的版本，升级一次就换了路径，
#   而第三方依赖仍留在旧版本的 site-packages 里。入口写死 `#!/usr/bin/env python3`
#   就会在升级后全线报错（MacWave 3.0.5 之前真实发生过）。
#
# 做法：
#   1. 在安装根目录建私有 venv，把 requests / packaging / rich 装进去；
#   2. lib/wave 变成一个 sh 启动器，按「venv → 安装时的解释器 → PATH」顺序挑选，
#      并且只有能真正 import 到三个依赖时才使用。
#
# 这样系统 Python 怎么升都不会影响已安装的 Summerwave。

# 再交一次：上面那段更新脚本是带 sudo 跑的，可能又留下 root 属主的文件。
if [[ "$NEED_SUDO" == "true" ]]; then
    lend_tree_to_user "$PREFIX"
fi

# ==========================================
# 便携 Python（自带解释器）
# ==========================================
#
# 为什么自带：用户机器上的 python3 由 Homebrew / pyenv / 系统自带的版本轮流接管，
# 升级一次就可能换掉解释器，而第三方依赖仍留在旧版本里 —— MacWave 3.0.5 之前真实发生过
# 一次「系统 Python 从 3.14 升到 3.15，所有命令都报模块缺失」。
#
# 自带之后，「用哪个解释器」由 Summerwave 自己决定，报错也就能稳定复现。
# 版本、文件名、sha256 与 asset id 都由 build_installer.py 注入（config/portable_python.toml）。
# 下载失败（网络问题）时回退到系统 python3，安装不会因此中断。

portable_python_arch() {
    case "$(uname -m)" in
        arm64|aarch64) echo "arm64" ;;
        x86_64|amd64)  echo "amd64" ;;
        *)             echo "" ;;
    esac
}

portable_python_binary() {
    # 不同构建产物的目录布局不同，这里按常见位置逐个试探。
    local root="$1" candidate
    for candidate in \
        "$root/install/bin/python3" \
        "$root/bin/python3" \
        "$root/python/install/bin/python3" \
        "$root/python/bin/python3"
    do
        if [[ -x "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done
    candidate="$(find "$root" -maxdepth 4 -type f \( -name 'python3' -o -name 'python3.*' \) -perm -u+x 2>/dev/null | head -n 1)"
    if [[ -n "$candidate" ]]; then
        echo "$candidate"
        return 0
    fi
    return 1
}

normalize_portable_python() {
    # 把各种布局归一化成 <target>/bin/python3。
    #
    # 启动器只认 python/current/bin/python3，而上游 install_only 产物把解释器放在
    # python/install/bin/python3 —— 不归一化的话，自带解释器在启动器第 2 层永远命中不了，
    # 只有第 1 层的私有 venv 能救场；venv 一旦坏掉就等于没有自带解释器。
    local target="$1"
    local py="$2"
    local link="$target/bin/python3"
    local relative

    mkdir -p "$target/bin" 2>/dev/null || return 0
    if [[ "$py" == "$link" ]]; then
        return 0
    fi
    if [[ "$py" != "$target"/* ]]; then
        return 0
    fi

    # 用相对链接：整个 python/ 目录搬走以后仍然有效
    relative="../${py#"$target"/}"
    ln -sfn "$relative" "$link" 2>/dev/null || true
    return 0
}

portable_python_asset() {
    # 按 <os>-<arch> 输出「asset_id sha256 文件名」三件套。
    #
    # 三个值都是构建 install.sh 时注入的：scripts/build_installer.py 现查一次
    # GitHub Release 拿到 asset id（那个值不稳定，重建 Release 会换一批），再连同
    # sha256 与文件名写进脚本。运行时因此不解析 JSON、也不发第二次请求。
    # 数据来源是 config/portable_python.toml —— 便携解释器的唯一来源。
    case "$1" in
        macos-arm64) echo "${MACWAVE_PYTHON_MACOS_ARM64_ID:-} ${MACWAVE_PYTHON_MACOS_ARM64_SHA256:-} ${MACWAVE_PYTHON_MACOS_ARM64_NAME:-}" ;;
        macos-amd64) echo "${MACWAVE_PYTHON_MACOS_AMD64_ID:-} ${MACWAVE_PYTHON_MACOS_AMD64_SHA256:-} ${MACWAVE_PYTHON_MACOS_AMD64_NAME:-}" ;;
        linux-arm64) echo "${MACWAVE_PYTHON_LINUX_ARM64_ID:-} ${MACWAVE_PYTHON_LINUX_ARM64_SHA256:-} ${MACWAVE_PYTHON_LINUX_ARM64_NAME:-}" ;;
        linux-amd64) echo "${MACWAVE_PYTHON_LINUX_AMD64_ID:-} ${MACWAVE_PYTHON_LINUX_AMD64_SHA256:-} ${MACWAVE_PYTHON_LINUX_AMD64_NAME:-}" ;;
        *) return 1 ;;
    esac
}

ensure_portable_python() {
    # 成功时把解释器路径打到 stdout，失败返回 1（调用方回退系统 python3）。
    #
    # 只从 api.github.com 的 Release 资产取，不走 raw.githubusercontent.com ——
    # 那个域名在校园网与家宽上十次有三次连不上，而这里是 25–35 MB 的一次性下载，
    # 挂掉就等于整套依赖退回系统 site-packages。api 那条路会 302 到 CDN，
    # 实测 5 MB/s。
    local prefix="$1"
    local arch="$2"
    local platform version id sha filename url target current archive actual py

    [[ -n "$arch" ]] || return 1
    version="${MACWAVE_PYTHON_VERSION:-}"
    # 模板（沙箱里跑的那份）没有注入，直接让调用方回退系统 python3
    [[ -n "$version" ]] || return 1

    platform="$(mw_platform)-$arch"
    read -r id sha filename <<<"$(portable_python_asset "$platform")" || return 1
    [[ -n "$id" && -n "$sha" && -n "$filename" ]] || return 1

    target="$prefix/python/$version"
    current="$prefix/python/current"

    # 已经有一份能跑的同版本解释器：一个字节都不下
    if py="$(portable_python_binary "$target" 2>/dev/null)" \
       && "$py" -c 'import sys; sys.exit(0)' >/dev/null 2>&1; then
        echo "$py"
        return 0
    fi

    archive="$prefix/downloads/tmp/portable-python-$version.tar.gz"
    mkdir -p "$prefix/downloads/tmp" 2>/dev/null || true

    mw_say_err "🌊 Downloading the bundled Python $version (about 26 MB)..." \
        "🌊 正在下载自带 Python ${version}（约 26 MB）……"
    mw_detail_err "🌊   into $(basename "$target")" "🌊   落点：$(basename "$target")"

    # 两种寻址，不能合并：GitHub 的资产接口只认 asset id（还要 octet-stream
    # 那个 header），而静态镜像只认文件名。设了 SUMMERWAVE_PYTHON_DOMAIN 就走
    # <域名>/<文件名>，镜像站把四个 tar.gz 摊平放好即可。
    # 没设就**不要**拿去校验：mw_domain 对空值会报错（它会 exit，但在 $() 里
    # 只是让赋值拿到空串），于是安装日志里冒出一句莫名其妙的 "must be an https://
    # address, got: " —— 真机上第一次装就看到它了。
    python_domain=""
    if [[ -n "${SUMMERWAVE_PYTHON_DOMAIN:-}" ]]; then
        python_domain="$(mw_domain SUMMERWAVE_PYTHON_DOMAIN "$SUMMERWAVE_PYTHON_DOMAIN")"
    fi

    if [[ -n "$python_domain" ]]; then
        url="$python_domain/$filename"
        # 36 MB 的包在慢镜像上要十几分钟：给 30 分钟，并且打进度条 ——
        # 这一步是整个安装里唯一「静默十几分钟」的地方，没有进度条就会被当成卡死。
        if ! MW_PROGRESS=1 mw_download "$url" "$archive" 1800; then
            echo -e "${YELLOW}🌊 Could not download the bundled Python from $(mw_redact "$url")${RESET}" >&2
            return 1
        fi
    else
        url="https://api.github.com/repos/${MACWAVE_PYTHON_REPO:-SummerwaveOrg/Python}/releases/assets/$id"
        # Accept: application/octet-stream 是必须的：少了它 api 会返回 JSON 元数据
        if ! MW_PROGRESS=1 mw_download "$url" "$archive" 1800 "Accept: application/octet-stream"; then
            echo -e "${YELLOW}🌊 Could not download the bundled Python from $(mw_redact "$url")${RESET}" >&2
            return 1
        fi
    fi

    actual="$(mw_sha256 "$archive")"
    if [[ "$actual" != "$sha" ]]; then
        rm -f "$archive"
        echo -e "${RED_BOLD}🌊 Error: the bundled Python download failed its checksum check.${RESET}" >&2
        return 1
    fi

    mkdir -p "$target" 2>/dev/null || true
    if ! tar -xzf "$archive" -C "$target" 2>/dev/null; then
        rm -f "$archive"
        return 1
    fi
    rm -f "$archive"

    py="$(portable_python_binary "$target" 2>/dev/null)" || return 1
    if ! "$py" -c 'import sys; sys.exit(0)' >/dev/null 2>&1; then
        return 1
    fi
    normalize_portable_python "$target" "$py"

    mkdir -p "$prefix/python" 2>/dev/null || true
    ln -sfn "$version" "$current" 2>/dev/null || true
    echo "$py"
    return 0
}

VENV_DIR="$PREFIX/venv"
VENV_PY=""
PYTHON_BIN=""
PYTHON_SOURCE=""

if mw_dry_run; then
    # 试运行不联网：直接给出「本该由哪一份解释器来跑」，让输出与真实安装同形。
    PYTHON_BIN="<bundled python>"
    PYTHON_SOURCE="bundled"
    mw_plan "🌊 Dry run: would check the bundled Python and download it when missing (about 26 MB)." \
        "🌊 试运行：将检查自带 Python，缺失时下载（约 26 MB）。"
    mw_plan "🌊   Destination: $PREFIX/python/<version>/bin/python3" \
        "🌊   目标位置：${PREFIX}/python/<版本>/bin/python3"
else
    mw_try ensure_portable_python "$PREFIX" "$(portable_python_arch)"
    BUNDLED_PY="$MW_OPTIONAL_RESULT"
    if [[ -n "$BUNDLED_PY" ]]; then
        PYTHON_BIN="$BUNDLED_PY"
        PYTHON_SOURCE="bundled"
        mw_say "🌊 Using the bundled Python: ${BUNDLED_PY#"$PREFIX"/}" "🌊 使用自带的 Python：${BUNDLED_PY#"$PREFIX"/}"
    else
        PYTHON_BIN="$(command -v python3 || true)"
        PYTHON_SOURCE="system"
        if [[ -z "$PYTHON_BIN" ]]; then
            echo -e "${RED_BOLD}🌊 Error: no Python 3 interpreter is available.${RESET}"
            echo -e "${RED_BOLD}🌊 The bundled Python could not be downloaded and python3 is not in PATH.${RESET}"
            exit 1
        fi
        echo -e "${YELLOW}🌊 Warning: could not prepare the bundled Python; using $PYTHON_BIN instead.${RESET}"
        echo -e "${YELLOW}🌊 Re-run the installer when the network is available to make this installation self-contained.${RESET}"
    fi
fi

# 自带解释器拿不到时（离线安装、下载失败）会回退到系统 python3。**如果它本来就能
# import 三个依赖，就不该再建 venv 去 pip 一遍** —— 那一步只会因为没网而失败，而失败
# 之后我们仍然要用这个解释器：白白把一次能成的安装变成 exit 1（离线机器上必然如此）。
# 跳过 venv 之后，启动器会落到第二选择（安装时烘进去的解释器），行为一致。
SKIP_VENV=false
if [[ "$PYTHON_SOURCE" == "system" ]] \
    && "$PYTHON_BIN" -c 'import requests, packaging, rich' >/dev/null 2>&1; then
    SKIP_VENV=true
fi

if mw_dry_run; then
    mw_plan "🌊 Dry run: would create the private Python environment at $VENV_DIR." \
        "🌊 试运行：将在 ${VENV_DIR} 创建独立的 Python 环境。"
elif [[ "$SKIP_VENV" == "true" ]]; then
    mw_say "🌊 Using $PYTHON_BIN directly (it already has requests, packaging, rich)." \
        "🌊 直接使用 ${PYTHON_BIN}（它已自带 requests、packaging、rich）。"
    mw_say "🌊 No private environment is created; the bundled Python was not available." \
        "🌊 未创建独立环境：自带 Python 没能就位。"
else
    mw_say "🌊 Creating the private Python environment..." "🌊 正在创建独立的 Python 环境……"
    mkdir -p "$VENV_DIR" 2>/dev/null || true

    # 复用上一版留下的 venv 会失败：里面每个文件都属 root（收尾时改的），
    # 而 `venv` 要 chmod 它们 —— 普通用户对别人的文件 chmod 得到的是
    # EPERM（Operation not permitted），比 Permission denied 更难认。
    # 清空再来：删除只看目录写权限，安装根是 root:<管理员组> 2775，所以能删。
    venv_ok=false
    if "$PYTHON_BIN" -m venv "$VENV_DIR" >/dev/null 2>&1; then
        venv_ok=true
    else
        rm -rf "$VENV_DIR" 2>/dev/null || true
        mkdir -p "$VENV_DIR" 2>/dev/null || true
        "$PYTHON_BIN" -m venv "$VENV_DIR" >/dev/null 2>&1 && venv_ok=true
    fi

    if [[ "$venv_ok" == "true" ]]; then
        VENV_PY="$VENV_DIR/bin/python3"
        [[ -x "$VENV_PY" ]] || VENV_PY="$VENV_DIR/bin/python"
        mw_say "🌊 Private Python environment ready: ${VENV_DIR#"$PREFIX"/}" "🌊 独立 Python 环境已就绪：${VENV_DIR#"$PREFIX"/}"
    else
        echo -e "${YELLOW}🌊 Warning: could not create a private virtualenv; using the ${PYTHON_SOURCE} interpreter directly.${RESET}"
    fi
fi

# pip 的公共参数。--index-url 指向 MACWAVE_PIP_INDEX（默认官方 PyPI）；
# 国内直连 pypi.org 常超时，用户可以把它换成本地镜像。
PIP_DEPS=(requests packaging urllib3 rich)
PIP_FLAGS=(--quiet --disable-pip-version-check --timeout 30 --retries 2
           --index-url "$PIP_INDEX_URL")

if mw_dry_run; then
    mw_plan "🌊 Dry run: would install ${PIP_DEPS[*]} into the private environment (index: $PIP_INDEX_URL)." \
        "🌊 试运行：将把 ${PIP_DEPS[*]} 装进独立环境（索引：${PIP_INDEX_URL}）。"
elif [[ "$SKIP_VENV" == "true" ]]; then
    # 依赖已经在用着的解释器里，pip 这一步没有意义（离线时还会失败）。
    mw_say "🌊 Python dependencies already available; nothing to install." \
        "🌊 Python 依赖已就绪，无需安装。"
elif [[ -n "$VENV_PY" && -x "$VENV_PY" ]]; then
    # pip 默认会无限等下去，网络不好时看上去就是卡死。给它超时与重试，
    # 并在这一句里说明可能要一会儿，免得用户以为程序挂了。
    # （以前这里连着两句几乎一样的「正在安装依赖」，第二句才带「可能要一分钟」。）
    mw_say "🌊 Installing Python dependencies into the private environment (this can take a minute)..." \
           "🌊 正在向独立环境安装 Python 依赖（可能需要一分钟）……"
    mw_detail "🌊   $(basename "$VENV_PY") -m pip install --upgrade pip && ... ${PIP_DEPS[*]}" \
              "🌊   $(basename "$VENV_PY") -m pip install --upgrade pip && ... ${PIP_DEPS[*]}"
    "$VENV_PY" -m pip install "${PIP_FLAGS[@]}" --upgrade pip >/dev/null 2>&1 || true
    if ! "$VENV_PY" -m pip install "${PIP_FLAGS[@]}" "${PIP_DEPS[@]}"; then
        echo -e "${RED_BOLD}🌊 Error: failed to install the Python dependencies.${RESET}"
        echo -e "${RED_BOLD}🌊 Index used: $PIP_INDEX_URL${RESET}"
        echo -e "${RED_BOLD}🌊 Set MACWAVE_PIP_INDEX to a reachable mirror and try again,${RESET}"
        echo -e "${RED_BOLD}🌊 or install them manually into $VENV_PY.${RESET}"
        exit 1
    fi
else
    mw_say "🌊 Installing Python dependencies into $PYTHON_BIN..." "🌊 正在向 $PYTHON_BIN 安装 Python 依赖……"
    if ! "$PYTHON_BIN" -m pip install "${PIP_FLAGS[@]}" "${PIP_DEPS[@]}" 2>/dev/null; then
        if ! "$PYTHON_BIN" -m pip install "${PIP_FLAGS[@]}" --user --break-system-packages "${PIP_DEPS[@]}"; then
            echo -e "${RED_BOLD}🌊 Error: failed to install the Python dependencies.${RESET}"
            echo -e "${RED_BOLD}🌊 Index used: $PIP_INDEX_URL${RESET}"
            echo -e "${RED_BOLD}🌊 Set MACWAVE_PIP_INDEX to a reachable mirror and try again.${RESET}"
            exit 1
        fi
    fi
fi

# 生成入口启动器：把当前解释器路径烘进去，作为 venv 失效时的第二选择。
write_launcher() {
    local prefix="$1"
    local recorded="$2"
    local target="$prefix/lib/wave"
    local tmp

    if mw_dry_run; then
        mw_plan "🌊 Dry run: would write the launcher $target." \
            "🌊 试运行：将写入启动器 ${target}。"
        return 0
    fi

    tmp="$(mw_mktemp macwave-launcher)"

    cat > "$tmp" <<'LAUNCHER'
#!/bin/sh
# Summerwave launcher
# 由 install.sh / selfupdate.sh 生成，会被覆盖，请不要手工编辑。
#
# 选择一个**真正能 import 到依赖**的解释器来运行 lib/wave.py：
#   1. 安装根目录下的私有 venv（与系统 Python 升级完全解耦）
#   2. 生成这个启动器时的解释器路径
#   3. PATH 上的 python3（最后兜底，wave.py 会给出缺少哪个依赖）

set -u

# 解析自身真实路径（可能经由 PATH 上的符号链接调用）
self="$0"
while [ -L "$self" ]; do
    link="$(readlink "$self")"
    case "$link" in
        /*) self="$link" ;;
        *)  self="$(dirname "$self")/$link" ;;
    esac
done
lib_dir="$(cd -- "$(dirname -- "$self")" && pwd)" || exit 1
root_dir="$(cd -- "$lib_dir/.." && pwd)" || exit 1
entry="$lib_dir/wave.py"

# `wave shellenv` 由 shell 直接回答，不启动 Python：这一行会被写进 ~/.zprofile，
# 每次开终端都要跑（走 Python 那条路实测 160ms，这里 2ms）。
# 输出必须与 lib/shellenv.py **逐字一致** —— test/cli/shellenv_test.bash 会比对两份。
if [ "$#" -eq 1 ] && [ "$1" = "shellenv" ]; then
    _mw_bin="$root_dir/bin"
    _mw_sbin="$root_dir/sbin"
    printf '_mw_add=""\n'
    printf 'case ":$PATH:" in\n  *":%s:"*) ;;\n  *) _mw_add="%s" ;;\nesac\n' \
        "$_mw_bin" "$_mw_bin"
    printf 'case ":$PATH:" in\n  *":%s:"*) ;;\n  *) _mw_add="${_mw_add:+$_mw_add:}%s" ;;\nesac\n' \
        "$_mw_sbin" "$_mw_sbin"
    printf 'if [ -n "$_mw_add" ]; then export PATH="$_mw_add${PATH:+:$PATH}"; fi\n'
    printf 'unset _mw_add\n'
    printf 'case ":${MANPATH:-}:" in\n  *":%s:"*) ;;\n  *) export MANPATH="%s${MANPATH:+:$MANPATH}" ;;\nesac\n' \
        "$root_dir/man" "$root_dir/man"
    exit 0
fi

# `wave -V` / `wave --version` 同样不启动 Python：图形界面和脚本拿它探活，
# 只要版本文件可读就直接回答。输出必须与 cli/help.py 的 print_version **逐字一致**。
if [ "$#" -eq 1 ] && { [ "$1" = "-V" ] || [ "$1" = "--version" ]; }; then
    _mw_version="$(sed -n "s/^MACWAVE_VERSION='\\([^']*\\)'$/\\1/p" "$root_dir/var/config.sh" 2>/dev/null | head -n 1)"
    if [ -n "$_mw_version" ]; then
        printf '🌊 Summerwave %s\n' "$_mw_version"
        exit 0
    fi
fi

# 双语错误输出。启动器里没有 install.sh 的 mw_say/mw_say_err，所以自带一个最小实现：
# 之前 install.sh 生成的启动器直接调用 mw_say_err，一旦真的落到这个分支就是
# 「mw_say_err: command not found」，真正的错误信息反而看不见。
mw_say_err() {
    printf '%s\n' "$1" >&2
    printf '%s\n' "$2" >&2
}

#__MACWAVE_PYTHON__

deps_ok() {
    [ -x "$1" ] || return 1
    "$1" -c 'import requests, packaging, rich' >/dev/null 2>&1
}

# 1. 私有 venv（正常情况下就是它；由自带 Python 创建）
if deps_ok "$root_dir/venv/bin/python3"; then
    exec "$root_dir/venv/bin/python3" "$entry" "$@"
fi
if deps_ok "$root_dir/venv/bin/python"; then
    exec "$root_dir/venv/bin/python" "$entry" "$@"
fi

# 2. 自带的便携 Python（venv 坏掉时的第一选择；它自己也可以带依赖）
if [ -x "$root_dir/python/current/bin/python3" ] && deps_ok "$root_dir/python/current/bin/python3"; then
    exec "$root_dir/python/current/bin/python3" "$entry" "$@"
fi

# 3. 安装时记录的系统解释器
if [ -n "${MACWAVE_PYTHON:-}" ] && deps_ok "$MACWAVE_PYTHON"; then
    exec "$MACWAVE_PYTHON" "$entry" "$@"
fi

# 4. 最后才用 PATH 上的 python3（wave.py 会明确指出缺哪个依赖）
if command -v python3 >/dev/null 2>&1; then
    exec python3 "$entry" "$@"
fi

mw_say_err "🌊 Error: no usable Python 3 interpreter was found." "🌊 错误：找不到可用的 Python 3 解释器。"
mw_say_err "🌊 Reinstall Summerwave with lib/install.sh." "🌊 请用 lib/install.sh 重新安装 Summerwave。"
exit 1
LAUNCHER

    local escaped rendered
    escaped="$(printf '%s' "$recorded" | sed 's/[\\"`$]/\\&/g')"

    # 内容先在普通权限下生成，只有落地那几步才可能需要提权。
    # 调用本函数时**不能**写 run_cmd write_launcher：sudo 无法执行 shell 函数，
    # 会遇到 "sudo: write_launcher: command not found"。
    rendered="$(mw_mktemp macwave-launcher-out)"
    sed "s|#__MACWAVE_PYTHON__|MACWAVE_PYTHON=\"$escaped\"|" "$tmp" > "$rendered"
    rm -f "$tmp"

    run_cmd mkdir -p "$(dirname "$target")"
    run_cmd cp "$rendered" "$target"
    ensure_file_mode "$target" 755
    rm -f "$rendered"
}

write_launcher "$PREFIX" "$PYTHON_BIN"
if ! mw_dry_run; then
    # PATH 上只保留 bin/ 与 sbin/：wave 通过 bin/wave 这条链接进入 PATH，
    # 不再需要把 lib/（代码目录）放进 PATH。
    run_cmd mkdir -p "$PREFIX/bin"
    run_cmd ln -sfn ../lib/wave "$PREFIX/bin/wave"
    mw_say "🌊 Launcher written: lib/wave (bin/wave → ../lib/wave)" \
        "🌊 启动器已写入：lib/wave（bin/wave → ../lib/wave）"
fi

# ==========================================
# 把所有权交还给用户（下载后再次确保）
# ==========================================

if [[ "$NEED_HANDOVER" == "true" ]]; then
    hand_over_system_install "$PREFIX"
fi

# ==========================================
# PATH：只给方法，不改用户的 shell 配置
# ==========================================
#
# 以前这里是直接把 PATH 行 append 进 rc 文件。改成「只打印、不动手」，理由：
#   - 卸载要把它摘掉，只能靠字符串匹配去猜，猜错就是删掉别人的行；
#   - 安装目录变了、版本升级了，用户文件里留的是旧路径，而安装器没法判断
#     那一行还是不是自己写的；
#   - Homebrew / MacPorts 都是「一行 eval 归用户自己管」，升级与卸载都不用碰
#     别人的文件。
#
# 推荐写 ~/.zprofile 而不是 ~/.zshrc：PATH 是**登录**级的东西。.zprofile 每个
# 登录 shell 跑一次（新开一个终端窗口就是一次），.zshrc 每个交互 shell 都跑
# 一次 —— 套一层 `zsh -l` 就会再 prepend 一遍，PATH 一路堆叠。而且 .zshrc 在
# 非交互 shell 里根本不读，所以只写 .zshrc 的 PATH 对 `ssh host cmd`、
# cron、部分编辑器/IDE 起的子进程是看不见的。
# bash 的对应文件是 ~/.bash_profile —— 注意**不是** ~/.bashrc：
# macOS 的 bash 登录 shell 从不读 .bashrc（旧版这里写的就是 .bashrc，等于没写）。

# 按**登录** shell 选择它真正会读的那个文件（macOS 终端默认起登录 shell）：
#
#   zsh             → ~/.zprofile
#   bash            → ~/.bash_profile
#   sh/dash/ksh     → ~/.profile
#   csh/tcsh        → ~/.login
#
# 这四条都在本机逐壳实测过（`<shell> -l -c true` 看它读了哪个文件）。
# csh 系绝不能落到 ~/.profile —— 它根本不读那个文件，写了等于没写。
SHELL_FAMILY=posix
case "${SHELL:-}" in
    *zsh*)  RC_FILE="$HOME/.zprofile" ;;
    *bash*) RC_FILE="$HOME/.bash_profile" ;;
    *csh*)
        # macOS 的 /bin/csh 其实是 tcsh，登录时读 ~/.tcshrc 再读 ~/.login
        RC_FILE="$HOME/.login"
        SHELL_FAMILY="csh"
        ;;
    *)      RC_FILE="$HOME/.profile" ;;
esac

# 旧版本写进 rc 的完整 PATH 行；现在只用于两件事：识别用户文件里是否已有旧写法，
# 以及回滚时把指向已删除目录的那一行摘掉。
PATH_LINE="export PATH=\"$INSTALL_DIR:$LINKS_DIR:$LIB_DIR:\$PATH\""

# 建议用户自己加进 rc 的那一行 —— 与 Homebrew 同形：
#
#   eval "$(/opt/homebrew/bin/brew shellenv)"
#
# 路径里没有空格时**不加内层引号**，与 Homebrew 逐字同形；含空格（自定义目录
# 允许空格）时才加，否则那一行会被拆成两条命令。
#
# 家目录写成 ~（Linux 的安装根 /home/linuxwave/.linuxwave 就在家目录下）。`$( )` 里是新的引号上下文，
# 所以 `eval "$(~/…/wave shellenv)"` 里的 ~ 会正常展开；写成 `"~/…"` 则不会。
#
# 去掉 MacWave 4.3 之前的 `test -r ... &&` 守卫：代价是安装目录被删掉后每次登录报一次
# "no such file or directory"，Homebrew 一直如此，换来的是用户只需照抄一行。
#
# csh/tcsh 走另一条分支：它们没有 `$(...)`，也没有 POSIX 的 case…esac，
# `wave shellenv` 的输出它们吃不下（实测报 "Too many )'s"），所以给等价的
# csh 写法。守卫改成 `!~` 模式匹配，作用相同 —— 已在 csh 与 tcsh 上实测连跑
# 三次不堆叠。
#
# 这里的字符串会被用户原样复制，所以 ~ 后面含空格的片段要写成 ~/"a b"。
INSTALL_DIR_DISPLAY=$(home_to_tilde_arg "$INSTALL_DIR")
LINKS_DIR_DISPLAY=$(home_to_tilde_arg "$LINKS_DIR")
LIB_DIR_DISPLAY=$(home_to_tilde_arg "$LIB_DIR")
SBIN_DIR_DISPLAY=$(home_to_tilde_arg "$SBIN_DIR")
if [[ "$SHELL_FAMILY" == "csh" ]]; then
    # csh 的双引号里 ~ 不展开，而守卫模式又必须对展开后的 $PATH 生效，只能写 $HOME
    # （它在双引号内会展开）：输出里没有绝对家目录，只是用 $HOME 代替了 ~。
    SHELLENV_DISPLAY="if ( \"\$PATH\" !~ *\"$(home_to_homevar "$INSTALL_DIR")\"* ) setenv PATH \"$(home_to_homevar "$INSTALL_DIR"):$(home_to_homevar "$SBIN_DIR"):\$PATH\""
else
    SHELLENV_DISPLAY="eval \"\$($LIB_DIR_DISPLAY/wave shellenv)\""
fi

# 从 rc 文件里摘掉**旧版本**写进去的 PATH 行（连同标记行）。
# 现在安装不再写 rc，这个函数只剩两个用途：升级时清理旧写法、回滚时清掉
# 指向已删除目录的那一行。
#
# 标记行必须**整行相等**才算：旧实现用 `grep -F "# MacWave"` 做子串匹配，
# 会把用户自己的 `# MacWave mirror` 注释行一起删掉 —— 那是读者的配置，不是我们的。
remove_lw_path_entries() {
    local rc="$1"
    [[ -f "$rc" ]] || return 0
    grep -qF -e "$PATH_LINE" -e "# MacWave" "$rc" 2>/dev/null || return 0
    grep -v -F -e "$PATH_LINE" "$rc" | grep -v -x -F -e "# MacWave" > "$rc.macwave.tmp" || true
    cat "$rc.macwave.tmp" > "$rc"
    rm -f "$rc.macwave.tmp"
    mw_say "🌊 Removed old PATH entries from $rc" "🌊 已从 $rc 移除旧版留下的 PATH 条目"
}

# 当前进程的 PATH 里是否已经有 MacWave。看运行环境而不是解析 rc 文件：
# rc 里的写法五花八门（手写 export、shellenv、别名），解析必然漏。
path_has_macwave() {
    case ":$PATH:" in
        *":$LINKS_DIR:"*|*":$SBIN_DIR:"*) return 0 ;;
    esac
    return 1
}

# 用户自己的 shell 配置里是否还留着**旧版本**写进去的条目。
#
# 只认两行：整行等于 `# MacWave` 标记行，或整行等于旧写法的那条 export。
# 不能拿 `$LIB_DIR` 做子串匹配 —— 新的 `eval "$(... shellenv)"` 里也有这个路径，
# 那会把「已经迁移好的用户」误判成「还需要迁移」。
#
# 找到只用于**生成一条迁移命令**，安装器自己不动那个文件。
EXISTING_RC=""
for _rc in "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile" "$HOME/.zprofile" "$HOME/.profile"; do
    [[ -f "$_rc" ]] || continue
    if grep -qxF -e "# MacWave" -e "$PATH_LINE" "$_rc" 2>/dev/null; then
        EXISTING_RC="$_rc"
        break
    fi
done

# ==========================================
# 完成信息
# ==========================================

echo ""
if mw_dry_run; then
    mw_say "${GREEN}🌊 Dry run finished. Nothing was installed or changed.${RESET}" \
        "${GREEN}🌊 试运行结束。没有安装或修改任何内容。${RESET}"
    mw_say "🌊 Summerwave would be installed to: $DISPLAY_DIR" "🌊 Summerwave 将被安装到：$DISPLAY_DIR"
    # 装饰与艺术字同一条规矩：--raw 与 --verbose 都逐字去掉。
    if mw_deco; then
        echo ""
        echo -e "${SKY_BLUE}~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~${RESET}"
        echo ""
        echo -e "${SKY_BLUE}                  (DRY_RUN)The tide rises, the tide falls...                    ${RESET}"
        echo ""
        echo -e "${SKY_BLUE}~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~${RESET}"
    fi
elif [[ "$SELFUPDATE_MODE" == "true" ]]; then
    # 升级：不重复「安装完成」那套说明（PATH、其他用户、管理员权限都没变），
    # 只报一句结果。这些提示是第一次装的人要看的，升级时纯属噪音。
    mw_say "🌊 Updated Summerwave to $MACWAVE_VERSION in $DISPLAY_DIR" \
           "🌊 已把 Summerwave 更新到 ${MACWAVE_VERSION}，位置 ${DISPLAY_DIR}"
    exit 0
else
    mw_say "🌊 Installed Summerwave $MACWAVE_VERSION to $DISPLAY_DIR" \
           "🌊 已装好 Summerwave ${MACWAVE_VERSION}，位置 ${DISPLAY_DIR}"
    # 打印诗句（--raw / --verbose 时同样跳过）
    if mw_deco; then
        echo -e "${SKY_BLUE}~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~${RESET}"
        echo ""
        echo -e "${SKY_BLUE}                       The tide rises, the tide falls...                        ${RESET}"
        echo ""
        echo -e "${SKY_BLUE}~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~${RESET}"
    fi
fi

RC_DISPLAY=$(home_to_tilde_arg "$RC_FILE")
APPEND_CMD="echo '$SHELLENV_DISPLAY' >> $RC_DISPLAY"

# 有旧条目时，把「删旧」和「追加新行」拼成**一条**命令：用户复制一次就够。
#
# 删旧的判据与 remove_lw_path_entries 一致 —— 整行相等（-x -F），不是子串匹配；
# 旧实现用 `grep -F "# MacWave"` 做子串，会把用户自己写的 `# MacWave mirror`
# 注释一并删掉。
#
# 先写临时文件再 `cat >` 回写，而不是 `mv` 或 `sed -i`：~/.zshrc 常是指向
# dotfiles 仓库的符号链接，rename 会把它变成普通文件，链接就断了。
MIGRATE_CMD=""
if [[ -n "$EXISTING_RC" ]]; then
    EXISTING_DISPLAY=$(home_to_tilde_arg "$EXISTING_RC")
    # 这一条里的旧 PATH 行是 **grep 的匹配模式**，必须与 rc 文件里那行逐字相等，
    # 所以不能写 ~（引号内不展开），改用双引号包起来让 $HOME 自己展开。
    PATH_LINE_DISPLAY=$(printf 'export PATH=\\"%s:%s:%s:\\$PATH\\"' \
        "$(home_to_homevar "$INSTALL_DIR")" "$(home_to_homevar "$LINKS_DIR")" "$(home_to_homevar "$LIB_DIR")")
    MIGRATE_CMD="grep -vxF -e '# MacWave' -e \"$PATH_LINE_DISPLAY\" $EXISTING_DISPLAY > $EXISTING_DISPLAY.macwave && cat $EXISTING_DISPLAY.macwave > $EXISTING_DISPLAY && rm -f $EXISTING_DISPLAY.macwave && $APPEND_CMD"
fi

# ==========================================
# 下一步：PATH 由用户自己加
# ==========================================
# 安装器不写 rc 文件。这里只给一条命令，别的不说。

echo ""
mw_say "🌊 Run this once to add wave to your PATH:" \
    "🌊 执行下面这一行，把 wave 加进 PATH："
echo ""
if [[ -n "$MIGRATE_CMD" ]]; then
    # 一行做完两件事：删掉旧版写进去的两行，再追加新的 eval 行。
    echo -e "${YELLOW}    $MIGRATE_CMD${RESET}"
else
    echo -e "${YELLOW}    $APPEND_CMD${RESET}"
fi
echo ""

# 必须 source **刚追加进去的那个文件**（${RC_FILE}），不是「碰巧存在的」那个：
# zsh 的行加在 ~/.zprofile，此时 source ~/.zshrc 并不会把它加载进来。
mw_say "🌊 Then run this (or just open a new terminal window):" \
    "🌊 然后执行下面这一行（或者直接开个新终端窗口）："
echo ""
echo -e "${YELLOW}    source $RC_DISPLAY${RESET}"
echo ""

# /opt/macwave 是一棵共享的树：管理员（admin 组）直接管理，其他用户只能运行。
# PATH 那行现在由用户自己加 —— 别人不加就找不到 wave，只能靠绝对路径执行。
#
# 这三段是给「装完之后还要在这台机器上协作」的人看的，第一次装的人此刻只想知道
# 怎么让 wave 能跑。所以它们归 --verbose：默认输出到 `source` 那一行为止。
if mw_verbose; then
    mw_detail "🌊 Other users on this machine can run the installed packages," \
        "🌊 本机的其他用户可运行已装的软件包，"
    mw_detail "🌊 but each of them needs to run this once:" \
        "🌊 但每个用户需要执行："
    echo -e "${YELLOW}    $SHELLENV_DISPLAY${RESET}"
    mw_detail "🌊 Administrators can install and remove packages without sudo:" \
        "🌊 管理员装包、卸包都不需要 sudo："
    echo -e "${YELLOW}    wave install <package>${RESET}"
    mw_detail "🌊 A user who is not in the '$(admin_group)' group can still run the packages," \
        "🌊 不在 '$(admin_group)' 组里的用户仍然能运行已装的包，"
    mw_detail "🌊 but changing them needs the full path (sudo has its own PATH):" \
        "🌊 但改动它们要用全路径（sudo 用的是它自己的 PATH）："
    echo -e "${YELLOW}    sudo $PREFIX/bin/wave install <package>${RESET}"
    echo ""
fi

if mw_dry_run; then
    mw_say "🌊 Drop --dry-run and run the installer again to install for real." \
        "🌊 去掉 --dry-run 再运行一次，才会真正安装。"
fi

# -------------------- 收尾：删掉自己 --------------------
#
# 安装器是一次性的：下载到某个路径跑完就留在那儿，下次用到的还是旧版本。
#
# 只删**真实文件**：`bash -c "$(curl …)"` 的 $0 是 `--` / `--ci`，`<( )` 的是
# /dev/fd/63，二者都不是文件；仓库里的 lib/install.sh 是源码，也不能删。
# 试运行不删 —— 用户还要去掉 --dry-run 再跑一次；失败路径也到不了这里（ERR trap
# 先退出），把文件留给排查。
if ! mw_dry_run; then
    _self_path="$0"
    case "$_self_path" in
        /dev/fd/*|/proc/self/fd/*) ;;
        */lib/install.sh) ;;
        *)
            if [[ -f "$_self_path" ]]; then
                rm -f -- "$_self_path" 2>/dev/null || true
                mw_detail "🌊 Removed the installer script: $_self_path" \
                    "🌊 已删除安装脚本：$_self_path"
            fi
            ;;
    esac
fi
