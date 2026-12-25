#!/bin/bash

# message_test.bash
# 两条「说清楚该怎么办」的回归：
#   1. 命令打错（wave update …）-> 提示正确的命令，并把其余参数原样带出来
#   2. 包名打错（wave upgrade treee）-> 从索引的名字清单里猜出最接近的包名
#
# 全程离线：假镜像用 python3 -m http.server 起在 localhost，
# 假安装目录用临时 HOME，不碰真实安装、不发外网请求。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
WAVE_SRC="$REPO_DIR/lib/wave.py"

TEST_DIR="/tmp/sw_message"
RESULTS="$TEST_DIR/results/message.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

if [[ ! -f "$WAVE_SRC" ]]; then
    log "Error: wave.py not found at $WAVE_SRC"
    exit 1
fi

FAILED=0
PASSED=0

pass()  { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail()  { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WAVE_MARK=$'\360\237\214\212'

# ok <description> <command output> <fragment that should be present>
ok() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output does not contain \"$3\""
        printf '%s\n' "$2" | sed 's/^/      /'
    fi
}

# not_ok <description> <command output> <fragment that should not appear>
not_ok() {
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output should not contain \"$3\""
    fi
}

# strip_ansi <text>: drop colour codes.
# Assertions compare what the user sees, not terminal escapes: highlighting which word
# is a presentation detail that can change at any time and should not break assertions.
strip_ansi() {
    printf '%s\n' "$1" | python3 -c 'import re, sys; sys.stdout.write(re.sub(chr(27) + r"\[[0-9;]*m", "", sys.stdin.read()))'
}

# sgr_present <text> <params>: does text contain ESC[<params>m?
sgr_present() {
    printf '%s' "$1" | python3 -c 'import sys; d = sys.stdin.read(); sys.exit(0 if (chr(27) + "[" + sys.argv[1] + "m") in d else 1)' "$2"
}

# sgr_has <text> <params> <needle>: does text contain ESC[<params>m followed by needle?
sgr_has() {
    printf '%s' "$1" | python3 -c 'import sys; d = sys.stdin.read(); needle = chr(27) + "[" + sys.argv[1] + "m" + sys.argv[2]; sys.exit(0 if needle in d else 1)' "$2" "$3"
}

# -------------------- sandbox --------------------
#
# 安装根写死成 /opt/macwave，所以用 MACWAVE_TEST 把它映射进临时根；
# wave.py 从这棵树里加载 lib/ pkg/ surfboard/。HOME 也指到临时目录。

set +x
WORK=$(mktemp -d)
set -x
HTTP_PID=""
cleanup() {
    if [[ -n "$HTTP_PID" ]]; then
        kill "$HTTP_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

HOME_DIR="$WORK/home"
TEST_ROOT="$WORK/root"
set +x
BASE="$(sandbox_prefix "$TEST_ROOT")"
set -x
mkdir -p "$HOME_DIR" "$BASE/var"
copy_components "$BASE"
printf "MACWAVE_VERSION='4.1.0'\n" > "$BASE/var/config.sh"

# -------------------- fake mirror --------------------
#
# 只放三个包的名字清单，用来测「猜包名」。列表格式与 build_versions_index.py 的
# 输出一致：一行一个包名 / 一行一条 <包名>@<版本>。

MIRROR="$WORK/mirror"

set +x
BOTTLE_TAG="$(host_bottle_tag)"
set -x

# 0.1.0 起索引不再按架构分目录，平台与架构编在记录名里。
mkdir -p "$MIRROR/tree" "$MIRROR/jq" "$MIRROR/nolist"
# nolist：名字在清单里、但没有它的 <包名>/versions —— 用来区分「拼错」与「镜像缺数据」
printf 'bat\njq\nnolist\ntree\nwget\n' > "$MIRROR/versions"
printf '_tree@2.2.1.%s\n_tree@2.1.0.%s\n' "$BOTTLE_TAG" "$BOTTLE_TAG" > "$MIRROR/tree/versions"
printf '_jq@1.8.2.%s\n' "$BOTTLE_TAG" > "$MIRROR/jq/versions"

set +x
PORT=$(python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)
set -x
( cd "$MIRROR" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
HTTP_PID=$!

for _ in {1..40}; do
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT/versions"; then break; fi
    sleep 0.1
done

# wave <args> —— 全部在沙箱里跑，索引指向假镜像
wave() {
    env -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
        python3 "$BASE/lib/wave.py" "$@" </dev/null
}

# 依赖装在本机解释器里；HOME 换了之后 --user 目录也跟着换，补回真实路径。
# 用 site.getusersitepackages()，它算的就是 HOME 改掉之后会丢的那个目录。
set +x
USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())')
set -x
if [[ -d "$USER_SITE" ]]; then
    export PYTHONPATH="$USER_SITE"
fi

section "Misspelled command: remove -> uninstall"
# 曾经用 update -> upgrade 做这个例子。0.3.9 起 `wave update` 是真命令（刷新索引），
# 这个例子会变成「真命令 + 不认的旗标」，测的就不是命令名建议了 —— 换 remove。

set +x
out=$(wave remove jq -Xv --max-time=120s 2>&1) || true
set -x
ok     "gives the full fix (arguments and flags kept as is)" "$(strip_ansi "$out")" "wave uninstall jq -Xv --max-time=120s"
ok     "says which word was wrong"                   "$out" "is not a command"
# 猜到该敲什么时不再展开整篇帮助：那五六十行会淹掉唯一有用的那一句。
# 但也得留一个自查入口，否则用户想知道还有哪些命令就没地方去了。
not_ok "does not print the whole help when the guess succeeds" "$out" "Commands:"
ok     "points at wave -h instead"                    "$(strip_ansi "$out")" "wave -h"

RC=0
wave remove jq >/dev/null 2>&1 || RC=$?
if [[ $RC -eq 1 ]]; then pass "exit code is 1"; else fail "exit code should be 1"; fi

set +x
out=$(wave remove jq --all 2>&1) || true
set -x
ok "remove -> uninstall" "$(strip_ansi "$out")" "wave uninstall jq --all"

set +x
out=$(wave ls 2>&1) || true
set -x
ok "ls -> list" "$(strip_ansi "$out")" "wave list"

section "Typo missing a letter: guess by spelling; on no guess, no full help"

# 以前只查一张语义误用表（updates->upgrade 之类），手滑完全不管：`wave instal jq`
# 会打一整篇帮助，把唯一有用的那句淹掉，而且连「Did you mean」都没有。
set +x
out=$(wave instal jq 2>&1) || true
set -x
plain=$(strip_ansi "$out")
ok     "instal -> install"        "$plain" "wave install jq"
not_ok "no full help when a guess is found"      "$plain" "Commands:"
ok     "says which word was misspelled"        "$plain" "instal is not a command"
if [[ "$plain" == *"^^^^"* ]]; then
    pass "caret points at the wrong word"
else
    fail "caret did not appear in the output"
fi

set +x
out=$(wave upgrad jq 2>&1) || true
set -x
ok "upgrad -> upgrade" "$(strip_ansi "$out")" "wave upgrade jq"

set +x
out=$(wave lst 2>&1) || true
set -x
ok "lst -> list" "$(strip_ansi "$out")" "wave list"

# 语义误用要优先于拼写：`updates` 与 `selfupdate` 的相似度是 0.75，
# 先跑拼写会把它猜成 selfupdate，而用户想的是 upgrade。
# （`update` 本身已经不在这张表里了 —— 它现在是一条真命令。）
set +x
out=$(wave updates jq 2>&1) || true
set -x
plain=$(strip_ansi "$out")
ok     "updates still points at upgrade (not stolen by spelling)" "$plain" "wave upgrade jq"
not_ok "updates does not point at selfupdate"              "$plain" "wave selfupdate jq"

# 半截词不该被当成笔误：`inst` 与 `list` 的相似度有 0.75，
# 会把它猜成 list —— 而它显然是 install 的缩写。首字母约束挡掉这一类。
for word in inst li xyzzy; do
    set +x
    out=$(wave "$word" 2>&1) || true
    set -x
    not_ok "\"${word}\" does not guess wildly" "$(strip_ansi "$out")" "Did you mean"
done

# 猜不到时也**不能**倒一整篇帮助：那五六十行会把仅有的两行有效信息推出屏幕。
# 只留一条指向 `wave -h` 的提示。这四条覆盖四种结局（猜得到 / 猜不到 / 只有坏旗标 / 空）。
for word in xyzzy instal "instal jq"; do
    set +x
    out=$(wave $word 2>&1) || true
    set -x
    plain=$(strip_ansi "$out")
    not_ok "\"${word}\" does not print the whole help" "$plain" "Commands:"
    ok     "\"${word}\" points at wave -h" "$plain" "wave -h"
done

set +x
out=$(wave instal jq 2>&1) || true
set -x
lines=$(printf '%s\n' "$(strip_ansi "$out")" | wc -l | tr -d ' ')
if [[ "$lines" -le 10 ]]; then
    pass "output is at most 10 lines when a guess is found (actual ${lines})"
else
    fail "output is ${lines} lines when a guess is found, too long"
fi

section "Unrelated nonsense word: no wild guessing"

set +x
out=$(wave frobnicate xyz 2>&1) || true
set -x
plain=$(strip_ansi "$out")
not_ok "does not give Did you mean" "$plain" "Did you mean"
ok     "still reports an unknown command"      "$plain" "Unknown command or argument"

# 猜不到该敲什么时，**仍然要指出是哪个词有问题** —— 否则整段输出里没有任何
# 定位信息，用户只能自己盯着命令行找。caret 长度必须与那个词等长。
ok     "echoes the command line even with no suggestion" "$plain" "wave frobnicate xyz"
if [[ "$plain" == *"^^^^^^^^^^"* ]]; then
    pass "uses ^ to point at the wrong word even with no suggestion"
else
    fail "did not use ^ to point at the wrong word when there is no suggestion"
fi
# caret 必须落在 frobnicate 底下，而不是行首
if printf '%s\n' "$plain" | grep -qE '^ +\^{10}$'; then
    pass "caret is on its own line with indentation"
else
    fail "caret line shape is wrong (should be only indentation and ^)"
fi

section "Only the flag is wrong: point at it with ^^^ too"

# `wave --h` 这行里唯一的词就是写错的旗标。以前只在 words[1:] 里查坏旗标，
# 于是首词怎么写错都查不到任何东西 —— 既没有回显命令行，也没有 ^^^，
# 用户只看到一句「For the full list: wave -h」，看不出错在哪个词。
set +x
out=$(wave --h 2>&1) || true
set -x
plain=$(strip_ansi "$out")
ok     "names the wrong flag"   "$plain" "Unknown flag: --h"
ok     "echoes the whole command line"   "$plain" "wave --h"
if printf '%s\n' "$plain" | grep -qE '^ +\^{3}$'; then
    pass "uses ^^^ to point at that flag"
else
    fail "did not use ^^^ to point at that flag"
fi

section "Misspelled package name: treee -> tree"

set +x
out=$(wave upgrade treee 2>&1) || true
set -x
ok "guesses the similar package name" "$out" 'did you mean `tree`?'
ok "gives a directly runnable command" "$out" "try: wave info tree"
set +x
tree_info=$(wave info tree 2>&1) || true
set -x
ok "lists real versions without an architecture suffix" "$tree_info" "Available versions: 2.2.1"

set +x
out=$(wave upgrade zzzznonsense 2>&1) || true
set -x
not_ok "stays silent when no guess is possible" "$out" 'did you mean'

section "Installing a nonexistent package: do not send people to the mirror"

# 输出里有「HTTP 404」时，人的第一反应是「GitHub / 镜像挂了」。
# 但名字清单读得到、只是没有这个名字时，那是拼写问题 —— 报错必须先说清这一点，
# 否则用户会去查网络、换镜像、找管理员，全都白费。
set +x
out=$(wave install abc 2>&1) || true
set -x
plain=$(strip_ansi "$out")
ok     "names that the package is not in the index"       "$plain" "no package named 'abc' in the index"
ok     "explicitly rules out network/mirror problems"          "$plain" "not a network or mirror problem"
ok     "offers some real names for reference"      "$plain" "some names in the index"
not_ok "no longer mentions SUMMERWAVE_API_DOMAIN"      "$plain" "SUMMERWAVE_API_DOMAIN"
not_ok "no longer mentions versions lists"          "$plain" "no versions lists yet"

set +x
out=$(wave install treee 2>&1) || true
set -x
plain=$(strip_ansi "$out")
# 断言里的反引号用单引号包：双引号里它会变成命令替换，把 `tree` 真跑一遍，
# 输出变成目录树，测试于是莫名其妙地红 —— 实测踩过。
ok     "gives a similar name for a typo"                 "$plain" 'did you mean `tree`?'
ok     "and gives a directly runnable command"            "$plain" "try: wave info tree"
ok     "also rules out network/mirror problems"           "$plain" "not a network or mirror problem"

# 名字确实在清单里、只是镜像没提供它的版本清单：这时候才该指向镜像。
set +x
out=$(wave install nolist 2>&1) || true
set -x
plain=$(strip_ansi "$out")
ok     "when the name is right but the list is missing, it is a data problem"   "$plain" "the index has no version list for nolist"
ok     "and says the name itself is right"              "$plain" "the package name is right"
ok     "gives the administrator the fix action"            "$plain" "build_versions_index.py"

section "Normal usage is unaffected"

set +x
out=$(wave -V 2>&1) || true
set -x
not_ok "-V does not trigger correction" "$out" "Did you mean"
ok     "-V prints the version"   "$out" "Summerwave"

set +x
out=$(wave upgrade --help 2>&1) || true
set -x
ok "upgrade --help is still the usage text" "$out" "wave upgrade <package>"

set +x
out=$(wave search tre 2>&1) || true
set -x
ok "search matches by fragment" "$out" "tree"

section "Misspelled flag: give candidates only when there really are some"

# --connect-time 是 --connect-timeout 少了三个字母。只说 "illegal option"
# 等于让用户回去翻 --help。
#
# 少几个字母与拼错是两回事：长旗标不缩写（不像 git），所以这里走的是
# "unsafe short prefix" 那条分支，而不是 "Did you mean …?" —— 后者会让人以为
# 下次少写几个字母就叫对了。
set +x
out=$(wave install jq --connect-time=1min 2>&1) || true
set -x
# 出错的那个旗标被标红，所以「you ran:」那一行里夹着转义序列。
plain=$(strip_ansi "$out")
ok     "gives the full spelling"       "$plain" "You probably meant: --connect-timeout"
ok     "says it is a prefix, not a typo"  "$plain" "unsafe short prefix --connect-time"
ok     "still echoes the whole command"   "$plain" "you ran: wave install jq --connect-time=1min"
ok     "keeps --help for self-check"   "$plain" "wave install --help"
# 高亮只落在出错的旗标上：整行唯一的红色片段应当就是它
# 颜色按「未知命令」那块的配色来：旗标与 ^ 用普通红（31），不用加粗红。
if sgr_has "$out" "31" "--connect-time"; then
    pass "the wrong flag is highlighted in red on its own"
else
    fail "the wrong flag is not highlighted in red"
fi

# Next 那几行不该再是黄字 —— 与「Did you mean:」保持一致：黑色正文，该敲的就是绿的。
if ! sgr_present "$out" "33"; then
    pass "usage errors no longer use yellow"
else
    fail "usage errors are still yellow"
fi

# --skip-ssl 是全工具唯一一处「用户主动要求降低安全性」的提示，必须与普通询问
# 区分开：用粗红（1;31），与下面那个 retry 询问同一种红。
# 故意用一个**不存在的包名**：提示在取版本列表之前就打出来，所以这一段全程只碰
# 本地假镜像，不会真的去下载。
rc=0
set +x
out=$(wave install no_such_pkg_for_skip_ssl --skip-ssl </dev/null 2>&1) || rc=$?
set -x
plain=$(strip_ansi "$out")
ok     "the hint names the flag"     "$plain" "--skip-ssl"
ok     "the hint states the consequence"     "$plain" "skip SSL certificate verification"
ok     "the hint asks a question"       "$plain" "Are you sure?"
ok     "the hint gives the default answer"   "$plain" "[y/N]"
if sgr_has "$out" "1;31" "${WAVE_MARK} You selected --skip-ssl"; then
    pass "the --skip-ssl safety hint is red"
else
    fail "the --skip-ssl safety hint is not red (should be bold red)"
fi

# 白名单语义：读不到答复（EOF）就算拒绝，而且**拒绝要中止**。
# 以前这里只「不跳过校验」然后继续装 —— 用户看到的是「写了旗标却报 SSL 错」。
if [[ $rc -eq 1 ]]; then
    pass "exit code is 1 after declining"
else
    fail "exit code should be 1 after declining, actually $rc"
fi
ok     "explains the reason when declining"   "$plain" "confirmation was declined"
not_ok "does not continue installing after declining" "$plain" "Successfully installed"

# 只有 y/Y 才放行：'yes' 这种「像肯定但不是 y」的答复同样按拒绝处理。
rc=0
set +x
out=$(printf 'yes\n' | wave install no_such_pkg_for_skip_ssl --skip-ssl 2>&1) || rc=$?
set -x
if [[ $rc -eq 1 ]] && [[ "$(strip_ansi "$out")" == *"confirmation was declined"* ]]; then
    pass "answering yes does not count as consent (whitelist only accepts y/Y)"
else
    fail "answering yes should be declined, actual exit code $rc"
fi

set +x
out=$(wave install jq --limt-rate=10M 2>&1) || true
set -x
ok     "a typo in the rate-limit flag also gives a suggestion" "$(strip_ansi "$out")" "Did you mean --limit-rate?"

# 没有任何接近的候选时不要瞎猜 —— 编一个坏建议比不给建议更伤人。
set +x
out=$(wave install jq --unkown-flag 2>&1) || true
set -x
not_ok "does not invent a suggestion when there is no candidate"   "$out" "Did you mean"
ok     "still offers --help"      "$out" "wave install --help"

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All message tests passed"
