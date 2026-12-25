#!/bin/bash

# versioncompare_test.bash
# 版本比较只有一份实现：lib/versioncompare.py。这个脚本钉住它的语义，以及「确实只有一份」。
#
# 为什么需要它：版本号不是数字串，错法又只在特定串上显形 ——
#   * 预发布必须排在正式版**之下**（4.4.0-beta1 < 4.4.0）。按数字段比会得到相反
#     的结论，装过 beta 的人于是永远等不到正式版，平时怎么测都看不出来。
#   * 两段与三段等价（2.3 == 2.3.0），否则同一个包会因为写法不同被当成两个版本。
#   * 没编号的预发布要补 0（1.0.0-rc -> rc0），否则直接是 InvalidVersion。
#   * 社区后缀（procursus / macwaveteam / Xteam）先归一化成 X.Y.Z.N 再比，
#     否则它们会退化成「读不出数字 = 0」，排序把最高版本判成最旧。
#   * 读不出来的串不许抛异常：上层要给的是「版本无效」这种能看懂的提示。
#
# 另外钉住合并本身：pkg/pkgversionparser.py 与 surfboard/depsversionparser.py 已经
# 并进来，仓库里不该再有它们；两者的公开名字仍要能从 versioncompare 取到，依赖引用
# 解析搬到 querier.py 后行为不变。
#
# 全程离线，不碰安装目录。

# 语言：wave 会按 locale / 系统首选语言自动切中文，英文断言因此会随开发者的
# 系统语言漂（中文 Mac 上整片红）。这里钉成英文；专测语言的 uilang_test.bash
# 自己显式给值。
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

TEST_DIR="/tmp/sw_versioncompare"
RESULTS="$TEST_DIR/results/versioncompare.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

set +x
WORK=$(mktemp -d)
set -x
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0
HARD_FAIL=0

# Report every PASS/FAIL/NOTE line from captured python output into the log
report_lines() {
    local line
    while IFS= read -r line; do
        case "$line" in
            PASS:*|FAIL:*|NOTE:*) log "$line" ;;
        esac
    done <<< "$1"
}

count_lines() {
    printf '%s\n' "$1" | grep -c "$2" || true
}

# -------------------- version comparison itself --------------------
section "Version comparison itself"
rc=0
set +x
OUTPUT=$("$PYTHON" - "$REPO_DIR" <<'PYEOF'
import sys

repo = sys.argv[1]
components = [line.split("#", 1)[0].strip()
              for line in open(f"{repo}/scripts/components.txt", encoding="utf-8")]
sys.path[:0] = [f"{repo}/{name}" for name in components if name]

import versioncompare as vc

passed = 0
failed = 0


def check(label, got, want):
    global passed, failed
    if got == want:
        passed += 1
        print(f"PASS: {label}")
    else:
        failed += 1
        print(f"FAIL: {label} -> got {got!r}, want {want!r}")


# ----- 基本序：数字段按数值比，不是按字典序 -----
check("2.10 > 2.9", vc.compare("2.10", "2.9"), 1)
check("2.10.0 > 2.9.0", vc.compare("2.10.0", "2.9.0"), 1)
check("equal strings", vc.compare("1.2.3", "1.2.3"), 0)
check("two segments equal three segments", vc.compare("2.3", "2.3.0"), 0)
check("sort_key: two segments equal three segments", vc.sort_key("2.3") == vc.sort_key("2.3.0"), True)

# ----- 预发布：一律低于同号正式版 -----
for text in ("4.4.0-beta1", "4.4.0b1", "4.4.0rc1", "4.4.0a1", "4.4.0.dev1"):
    check(f"{text} < 4.4.0", vc.sort_key(text) < vc.sort_key("4.4.0"), True)
check("dev1 < a1", vc.sort_key("4.4.0.dev1") < vc.sort_key("4.4.0a1"), True)
check("a1 < b1", vc.sort_key("4.4.0a1") < vc.sort_key("4.4.0b1"), True)
check("b1 < rc1", vc.sort_key("4.4.0b1") < vc.sort_key("4.4.0rc1"), True)
check("4.4.0 < 4.4.1", vc.sort_key("4.4.0") < vc.sort_key("4.4.1"), True)

# ----- 没编号的预发布补 0 -----
check("1.0.0-rc parses and is below 1.0.0", vc.sort_key("1.0.0-rc") < vc.sort_key("1.0.0"), True)
check("1.0.0-beta is below 1.0.0", vc.sort_key("1.0.0-beta") < vc.sort_key("1.0.0"), True)
check("1.0.0-alpha is below 1.0.0-beta", vc.sort_key("1.0.0-alpha") < vc.sort_key("1.0.0-beta"), True)
check("1.0.0-rc1 is below 1.0.0", vc.sort_key("1.0.0-rc1") < vc.sort_key("1.0.0"), True)

# ----- 社区后缀：归一化成 X.Y.Z.N -----
check("2.1.5-procursus7 > 2.1.5-procursus2",
      vc.sort_key("2.1.5-procursus7") > vc.sort_key("2.1.5-procursus2"), True)
check("procursus suffix does not degrade (2.1.5-procursus7 > 2.1.4)",
      vc.sort_key("2.1.5-procursus7") > vc.sort_key("2.1.4"), True)
check("1.0-Xteam2 == 1.0.0.2", vc.sort_key("1.0-Xteam2") == vc.sort_key("1.0.0.2"), True)
check("1.0-macwaveteam1 == 1.0.0.1", vc.sort_key("1.0-macwaveteam1") == vc.sort_key("1.0.0.1"), True)
check("suffix is case-insensitive (XTEAM == Xteam)",
      vc.sort_key("1.0-XTEAM3") == vc.sort_key("1.0-Xteam3"), True)
check("underscore separator is recognized too (1.0_procursus2 == 1.0-procursus2)",
      vc.sort_key("1.0_procursus2") == vc.sort_key("1.0-procursus2"), True)
check("is_special_version recognizes the suffix", vc.is_special_version("1.0-Xteam1"), True)
check("a normal version is not special", vc.is_special_version("1.2.3"), False)

# ----- 读不出来的串不抛异常 -----
check("1.8.2_1 degrades to 1.8.2", vc.compare("1.8.2_1", "1.8.2"), 0)
check("all letters treated as 0", vc.version("abc") == vc.version("0"), True)
check("empty string treated as 0", vc.version("") == vc.version("0"), True)
check("leading/trailing whitespace is ignored", vc.compare(" 1.2 ", "1.2.0"), 0)

# ----- is_prerelease / is_newer -----
for text, want in [("4.4.0-beta2", True), ("4.4.0rc1", True), ("4.4.0.dev1", True),
                   ("4.4.0", False), ("1.2.3", False)]:
    check(f"is_prerelease({text})", vc.is_prerelease(text), want)
check("is_newer: never installed counts as new", vc.is_newer("1.0", None), True)
check("is_newer: empty string also means not installed", vc.is_newer("1.0", ""), True)
check("is_newer: newer version", vc.is_newer("1.1", "1.0"), True)
check("is_newer: older version", vc.is_newer("1.0", "1.1"), False)
check("is_newer: prerelease is below release", vc.is_newer("4.4.0-beta1", "4.4.0"), False)

# ----- sort_versions / get_max_version -----
versions = ["1.0.0-rc", "1.0.0", "2.1.5-procursus7", "1.0-Xteam1",
            "1.0.0-alpha", "1.0.0-beta", "1.0.0-rc1"]
check("sort_versions defaults to high to low",
      vc.sort_versions(versions),
      ["2.1.5-procursus7", "1.0-Xteam1", "1.0.0", "1.0.0-rc1", "1.0.0-rc",
       "1.0.0-beta", "1.0.0-alpha"])
check("sort_versions can be reversed", vc.sort_versions(["1.0", "2.0"], reverse=False), ["1.0", "2.0"])
check("get_max_version", vc.get_max_version(versions), "2.1.5-procursus7")
check("get_max_version empty input", vc.get_max_version([]), None)
check("two and three segments have the same order",
      vc.get_max_version(["2.3.0", "2.3"]) in ("2.3.0", "2.3"), True)

# ----- 合并后公开名字仍然齐 -----
for name in ("version", "sort_key", "compare", "is_prerelease", "is_newer",
             "sort_versions", "get_max_version", "safe_parse_pkg_version",
             "is_special_version", "handle_pre_release", "extract_special_info",
             "safe_parse_special_version"):
    check(f"versioncompare.{name} exists", callable(getattr(vc, name, None)), True)

print(f"# summary {passed} {failed}")
PYEOF
) || rc=$?
set -x

if [[ $rc -ne 0 ]]; then
    HARD_FAIL=$((HARD_FAIL + 1))
    log "FAIL: version comparison section python exited abnormally"
fi

report_lines "$OUTPUT"
PASSED=$((PASSED + $(count_lines "$OUTPUT" '^PASS: ')))
FAILED=$((FAILED + $(count_lines "$OUTPUT" '^FAIL: ')))

# -------------------- only one implementation remains --------------------
section "Only one implementation remains"
for stale in pkg/pkgversionparser.py surfboard/depsversionparser.py lib/versioncmp.py; do
    if [[ -e "$REPO_DIR/$stale" ]]; then
        FAILED=$((FAILED + 1))
        log "FAIL: $stale is still in the repo (version logic should only live in lib/versioncompare.py)"
    else
        PASSED=$((PASSED + 1))
        log "PASS: $stale has been removed"
    fi
done

# 出货代码里不许再 import 这几个模块名（注释里提到历史不算：只查 import 语句）
COMPONENT_DIRS=()
while read -r dir; do
    if [[ -n "$dir" ]]; then COMPONENT_DIRS+=("$REPO_DIR/$dir"); fi
done < <(sed -e 's/#.*//' "$REPO_DIR/scripts/components.txt" | tr -d ' ' | grep -v '^$')
COMPONENT_DIRS+=("$REPO_DIR/scripts")

set +x
STALE_HITS=$(grep -rn "^[[:space:]]*\(import\|from\) \(pkgversionparser\|depsversionparser\|versioncmp\)" \
    "${COMPONENT_DIRS[@]}" 2>/dev/null) || true
set -x
if [[ -n "$STALE_HITS" ]]; then
    FAILED=$((FAILED + 1))
    log "FAIL: some code still imports deleted modules:"
    log "$STALE_HITS"
else
    PASSED=$((PASSED + 1))
    log "PASS: no code imports deleted version modules"
fi

# -------------------- dependency reference parsing (moved from depsversionparser to querier) --------------------
# `import querier` 在模块级就会调 load_prefix()，而安装根已写死，不再需要任何配置文件。

section "Dependency reference parsing"
rc=0
set +x
OUTPUT=$("$PYTHON" - "$REPO_DIR" <<'PYEOF'
import sys

repo = sys.argv[1]
components = [line.split("#", 1)[0].strip()
              for line in open(f"{repo}/scripts/components.txt", encoding="utf-8")]
sys.path[:0] = [f"{repo}/{name}" for name in components if name]

from querier import parse_dep_ref, parse_dep_refs

passed = 0
failed = 0


def check(label, got, want):
    global passed, failed
    if got == want:
        passed += 1
        print(f"PASS: {label}")
    else:
        failed += 1
        print(f"FAIL: {label} -> got {got!r}, want {want!r}")


check("name@version", parse_dep_ref("openssl@3.0.15"), ("openssl", "3.0.15"))
check("strips quotes and whitespace", parse_dep_ref('  "openssl@3.0.15" '), ("openssl", "3.0.15"))
check("dots and dashes in the name are valid", parse_dep_ref("libfoo-dev@1.2.3.4"), ("libfoo-dev", "1.2.3.4"))
check("batch parsing skips empty lines",
      parse_dep_refs(["a@1", "", "   ", "b@2"]), [("a", "1"), ("b", "2")])
check("batch parsing keeps the original order", parse_dep_refs(["z@1", "a@2"]), [("z", "1"), ("a", "2")])

print(f"# summary {passed} {failed}")
PYEOF
) || rc=$?
set -x

if [[ $rc -ne 0 ]]; then
    HARD_FAIL=$((HARD_FAIL + 1))
    log "FAIL: dependency reference section python exited abnormally"
fi

report_lines "$OUTPUT"
PASSED=$((PASSED + $(count_lines "$OUTPUT" '^PASS: ')))
FAILED=$((FAILED + $(count_lines "$OUTPUT" '^FAIL: ')))

# 不合法的引用必须退出 1，并说清期望的格式
for bad in "noseparator" "@1.0" "openssl@"; do
    RC=0
    set +x
    OUT=$("$PYTHON" - "$REPO_DIR" "$bad" <<'PYEOF' 2>&1
import sys

repo, bad = sys.argv[1], sys.argv[2]
components = [line.split("#", 1)[0].strip()
              for line in open(f"{repo}/scripts/components.txt", encoding="utf-8")]
sys.path[:0] = [f"{repo}/{name}" for name in components if name]

from querier import parse_dep_ref
parse_dep_ref(bad)
print("NOT-REJECTED")
PYEOF
) || RC=$?
    set -x
    if [[ $RC -eq 1 && "$OUT" == *"Expected format"* && "$OUT" != *"NOT-REJECTED"* ]]; then
        PASSED=$((PASSED + 1))
        log "PASS: rejects invalid dependency reference '$bad' (exit 1 and gives the expected format)"
    else
        FAILED=$((FAILED + 1))
        log "FAIL: invalid dependency reference '$bad' was not rejected correctly (exit ${RC}) -> $OUT"
    fi
done

FAILED=$((FAILED + HARD_FAIL))

section "Channels and build numbers"
# 渠道只有两条流；客户端版本是发布时刻（见 versioncompare 的说明）
rc=0
set +x
OUTPUT=$("$PYTHON" - "$REPO_DIR" <<'PYEOF' 2>&1
import sys

repo = sys.argv[1]
components = [line.split("#", 1)[0].strip()
              for line in open(f"{repo}/scripts/components.txt", encoding="utf-8")]
sys.path[:0] = [f"{repo}/{name}" for name in components if name]

from versioncompare import (client_key, client_is_newer, is_release_stamp,
                            normalize_channel, build_key, is_newer_build, newer_release, stamped)

passed = 0
failed = 0


def check(label, got, want):
    global passed, failed
    if got == want:
        passed += 1
        print(f"PASS: {label}")
    else:
        failed += 1
        print(f"FAIL: {label} -> got {got!r}, want {want!r}")


check("channel has two levels: stable", normalize_channel("stable"), "stable")
check("channel has two levels: preview", normalize_channel("preview"), "preview")
check("case-insensitive", normalize_channel("PREVIEW"), "preview")
check("empty value defaults to stable", normalize_channel(""), "stable")
check("unrecognized value defaults to stable (fail-open)", normalize_channel("rc"), "stable")
check("old beta field also defaults to stable", normalize_channel("beta"), "stable")

# ---- 客户端版本：发布时刻 ----
check("release stamp is recognized", is_release_stamp("2026.11.26-15:52:43"), True)
check("a normal version with a date is not a release stamp", is_release_stamp("4.4.1"), False)
check("second-level order", client_key("2026.11.26-15:52:44") > client_key("2026.11.26-15:52:43"), True)
check("same second is equal", client_key("2026.11.26-15:52:43") == client_key("2026.11.26-15:52:43"), True)
check("across days", client_key("2026.11.27-00:00:00") > client_key("2026.11.26-23:59:59"), True)
check("across years", client_key("2027.01.01-00:00:00") > client_key("2026.12.31-23:59:59"), True)
check("release stamp always greater than old version numbers", client_key("2026.11.26-15:52:43") > client_key("4.7.0"), True)
check("old version numbers still compare per PEP 440", client_key("4.7.0") > client_key("4.6.1"), True)
check("never installed counts as old", client_is_newer("2026.11.26-15:52:43", "") == True, True)
check("an earlier release stamp is not newer",
      client_is_newer("2026.01.01-00:00:00", "2026.12.31-23:59:59"), False)
check("build number parsing (R in RC)", build_key("323R1250"), (323, 1250))
check("build number parsing (weekday in release)", build_key("323D1250"), (323, 1250))
check("bad build number returns None", build_key("323X"), None)
check("one minute later is newer", is_newer_build("323R1251", "323R1250"), True)
check("the same is not newer", is_newer_build("323R1250", "323R1250"), False)
check("across days compares by day count", is_newer_build("324R0001", "323R2359"), True)
check("when this machine has no build number, accept the probe", is_newer_build("323R1250", ""), True)
check("a broken probe build number is not accepted", is_newer_build("", "323R1250"), False)
check("when the version is newer, ignore the build number",
      newer_release("2026.11.26-15:52:43", "320D0900", "2026.11.20-10:00:00", "323R1250"), True)
check("only within the same second compare build numbers",
      newer_release("2026.11.26-15:52:43", "323R1300", "2026.11.26-15:52:43", "323R1250"), True)
check("same second and same build number = no update",
      newer_release("2026.11.26-15:52:43", "323R1250", "2026.11.26-15:52:43", "323R1250"), False)
check("a later release stamp is newer",
      newer_release("2026.11.26-15:52:44", "323D1250", "2026.11.26-15:52:43", "323R1250"), True)
check("an earlier release stamp is not newer",
      newer_release("2026.11.26-15:52:42", "323R1250", "2026.11.26-15:52:43", "323D1250"), False)

# ----- 0.1.0 起：版本号 + 构建时刻（`<版本>@<时刻>`） -----
# 同一个版本号会重发，只靠版本号分不出新旧；时刻必须参与排序，否则自更新认为
# 「一样新」而静默不升级。
check("the new format recognizes the release stamp", is_release_stamp("0.1.0@2026-11-29T0247Z"), True)
check("same version, later publish is greater",
      client_key("0.1.0@2026-11-29T0300Z") > client_key("0.1.0@2026-11-29T0247Z"), True)
check("same version, same time is equal",
      client_key("0.1.0@2026-11-29T0247Z") == client_key("0.1.0@2026-11-29T0247Z"), True)
check("changed time, bigger version still updates (version beats time)",
      client_key("0.1.1@2026-11-01T0000Z") > client_key("0.1.0@2026-11-29T0247Z"), True)
check("new format always greater than old version numbers", client_key("0.1.0@2026-11-29T0247Z") > client_key("4.7.0"), True)
check("without a time in the version number, it is older than the same with time",
      client_key("0.1.0@2026-11-29T0247Z") > client_key("0.1.0"), True)
check("early time-only format is older than the new format (people on early designs can upgrade)",
      client_key("0.1.0@2026-11-29T0247Z") > client_key("2026.11.26-15:52:43"), True)
check("republish is recognized as newer",
      client_is_newer("0.1.0@2026-11-29T0300Z", "0.1.0@2026-11-29T0247Z"), True)
check("the same one is not newer",
      client_is_newer("0.1.0@2026-11-29T0247Z", "0.1.0@2026-11-29T0247Z"), False)

# ---- 探针与本机的形状不一样（2026-12-03 真实事故） ----
# 探针（GitHub 发布 tag）给的是「版本 + 构建时刻」两个字段，本机 config.sh 存的是
# 合成过的 `<版本>@<时刻>`。不归一就直接比，会把发布标志那条规则用反：
# 本机 epoch 99 的 `0.1.1@…` 永远大于探针 epoch 0 的 `0.1.3`，于是
# `wave selfupdate` 明明落后两个版本却报「已是最新」。
check("old local + new probe: recognized as newer",
      newer_release("0.1.3", "2026-11-29T1146Z",
                    "0.1.1@2026-11-29T0500Z", "2026-11-29T0500Z"), True)
check("old local + same version later time: recognized as newer",
      newer_release("0.1.1", "2026-11-29T0600Z",
                    "0.1.1@2026-11-29T0500Z", "2026-11-29T0500Z"), True)
check("same version: not newer",
      newer_release("0.1.1", "2026-11-29T0500Z",
                    "0.1.1@2026-11-29T0500Z", "2026-11-29T0500Z"), False)
check("probe version older: not newer",
      newer_release("0.1.0", "2026-11-29T0247Z",
                    "0.1.1@2026-11-29T0500Z", "2026-11-29T0500Z"), False)
check("4.x old local (build number not a time) can also upgrade",
      newer_release("0.1.3", "2026-11-29T1146Z", "4.7.0", "323R1250"), True)
check("comparing works even when neither side has a time",
      newer_release("4.8.0", "330R0900", "4.7.0", "323R1250"), True)
check("stamp: version + time combined", stamped("0.1.3", "2026-11-29T1146Z"), "0.1.3@2026-11-29T1146Z")
check("stamp: 4.x week-number build is not combined", stamped("4.7.0", "323R1250"), "4.7.0")
check("stamp: already combined form is kept as is",
      stamped("0.1.1@2026-11-29T0500Z", "2026-11-29T0500Z"), "0.1.1@2026-11-29T0500Z")

print(f"# summary {passed} {failed}")
PYEOF
) || rc=$?
set -x

if [[ $rc -ne 0 ]]; then
    HARD_FAIL=$((HARD_FAIL + 1))
    log "FAIL: channel/build section python exited abnormally"
fi
report_lines "$OUTPUT"
PASSED=$((PASSED + $(count_lines "$OUTPUT" '^PASS: ')))
FAILED=$((FAILED + $(count_lines "$OUTPUT" '^FAIL: ')))

FAILED=$((FAILED + HARD_FAIL))

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All version comparison tests passed"
