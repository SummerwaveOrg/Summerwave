#!/bin/bash

# taginfo_test.bash
# Offline regression for the release tag protocol: `v1.2.3[@2026-11-26T1123Z]`,
# prereleases carry `-rc.N` / `-beta.N`.
#
# Why a dedicated test: since 0.1.0 the Selfupdate repo is gone, and "which
# release to install" is decided entirely by tags. A parsing error does not
# error out, it picks the wrong version -- which only shows up on a user's
# machine.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"

TEST_DIR="/tmp/sw_taginfo"
RESULTS="$TEST_DIR/results/taginfo.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

section "Tag parsing and selection"

OUT="$("$PYTHON" - "$REPO_DIR" <<'PYEOF'
import sys, importlib.util
repo = sys.argv[1]
spec = importlib.util.spec_from_file_location("taginfo", f"{repo}/lib/taginfo.py")
taginfo = importlib.util.module_from_spec(spec)
spec.loader.exec_module(taginfo)

def show(tag):
    info = taginfo.parse(tag)
    return f"{info.version}|{info.channel or 'stable'}|{info.channel_seq}|{info.stamp or '-'}"

print("plain:", show("v1.2.3"))
print("stamped:", show("v1.2.3@2026-11-26T1123Z"))
print("rc:", show("v1.2.3-rc.1@2026-11-26T1123Z"))
print("beta:", show("v1.2.3-beta.2@2026-11-26T1123Z"))
print("special:", show("v2.1.5-procursus@2026-01-02T0304Z"))
print("stamp_version:", show("v2026.11.26-15:52:43@2026-11-26T1552Z"))
print("stamp_rc:", show("v2026.11.26-15:52:43-rc.1@2026-11-26T1552Z"))
print("roundtrip:", taginfo.format_tag("1.2.3", "2026-11-26T1123Z", "rc", 1))

tags = ["v1.0.0@2026-11-01T0000Z", "v1.2.3@2026-11-26T1123Z", "v1.3.0-rc.1@2026-11-27T0900Z"]
print("latest_stable:", taginfo.pick_latest(tags)[0])
print("latest_any:", taginfo.pick_latest(tags, include_prerelease=True)[0])
print("latest_rc_only:", taginfo.pick_latest(["v1.3.0-rc.1@2026-11-27T0900Z"])[0])

# Same version republished: the newer timestamp wins
print("republish:", taginfo.pick_latest(["v1.2.3@2026-11-20T0000Z", "v1.2.3@2026-11-26T1123Z"])[0])

# Anything unknown must raise, never guess
for bad in ["1.2.3", "v", "v1.2.3@2026-11-26", "v1.2.3@2026-11-26T11:23+08:00", "v1.2.3-dev.1"]:
    try:
        taginfo.parse(bad)
        print(f"reject[{bad}]: accepted")
    except ValueError:
        print(f"reject[{bad}]: rejected")
PYEOF
)"

# Keys contain [ ] . @ which must not enter sed regexes; match fixed strings and cut the prefix
g() { printf '%s\n' "$OUT" | grep -F "$1: " | head -1 | cut -d' ' -f2-; }

check "plain version" "$(g plain)" "1.2.3|stable|0|-"
check "with build timestamp" "$(g stamped)" "1.2.3|stable|0|2026-11-26T1123Z"
check "rc channel" "$(g rc)" "1.2.3|rc|1|2026-11-26T1123Z"
check "beta channel" "$(g beta)" "1.2.3|beta|2|2026-11-26T1123Z"
check "special version still parses" "$(g special)" "2.1.5-procursus|stable|0|2026-01-02T0304Z"
check "timestamp version (the real 0.1.0 shape)" "$(g stamp_version)" "2026.11.26-15:52:43|stable|0|2026-11-26T1552Z"
check "timestamp version + rc" "$(g stamp_rc)" "2026.11.26-15:52:43|rc|1|2026-11-26T1552Z"
check "roundtrip matches" "$(g roundtrip)" "v1.2.3-rc.1@2026-11-26T1123Z"
check "latest only picks stable" "$(g latest_stable)" "v1.2.3@2026-11-26T1123Z"
check "prerelease wins when explicitly requested" "$(g latest_any)" "v1.3.0-rc.1@2026-11-27T0900Z"
check "falls back to prerelease when only prereleases exist" "$(g latest_rc_only)" "v1.3.0-rc.1@2026-11-27T0900Z"
check "same version republished takes the newer stamp" "$(g republish)" "v1.2.3@2026-11-26T1123Z"
check "rejects a missing v prefix" "$(g 'reject[1.2.3]')" "rejected"
check "rejects a bare v" "$(g 'reject[v]')" "rejected"
check "rejects a stamp without Z" "$(g 'reject[v1.2.3@2026-11-26]')" "rejected"
check "rejects a non-UTC timezone" "$(g 'reject[v1.2.3@2026-11-26T11:23+08:00]')" "rejected"
check "rejects an unknown channel" "$(g 'reject[v1.2.3-dev.1]')" "rejected"

echo ""

# -------------------- generated tag must be accepted by git --------------------
#
# Regression guard: the protocol originally used ISO 8601 `T11:23Z`, pretty but
# containing a colon, which `git tag` rejects -- so the tag could not be created
# and the client could not address it. After fixing it once, git itself is the
# gate here, more reliable than eyeballing regexes.

section "Generated tag must be accepted by git"

TAG_SAMPLE=$("$PYTHON" - "$REPO_DIR" <<'PYEOF2'
import sys, importlib.util
spec = importlib.util.spec_from_file_location("taginfo", f"{sys.argv[1]}/lib/taginfo.py")
taginfo = importlib.util.module_from_spec(spec)
spec.loader.exec_module(taginfo)
print(taginfo.format_tag("0.1.0", "2026-11-28T1554Z", "rc", 1))
PYEOF2
)
GIT_TMP=$(mktemp -d)
if git -C "$GIT_TMP" init -q 2>/dev/null \
   && git -C "$GIT_TMP" -c user.email=t@t -c user.name=t commit -q --allow-empty -m x 2>/dev/null \
   && git -C "$GIT_TMP" tag "$TAG_SAMPLE" 2>/dev/null; then
    pass "the generated tag is accepted by git (${TAG_SAMPLE})"
else
    fail "the generated tag was rejected by git: $TAG_SAMPLE -- did it use an illegal ref character again (colon / space / ~ ^ : ? * [ \\)"
fi
rm -rf "$GIT_TMP"

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
