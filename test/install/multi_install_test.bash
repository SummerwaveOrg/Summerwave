#!/bin/bash

# multi_install_test.bash
# `wave install a, b, c@ver` -- comma-separated multi-package install.
#
# Why it has its own test:
#   * "no space after the comma" is a parser convention; `jq,yq` and `jq, yq` are
#     different argv shapes in the shell (one word vs two), and both must be
#     accepted;
#   * one failed package must not drag the rest down -- the summary must show
#     which succeeded and which failed;
#   * flags (--no-link / --proxy / --ver) must not get misaligned by multiple
#     packages, especially value-taking flags, whose values must not be taken
#     for package names.
#
# Fully offline: fake index and fake artifacts on 127.0.0.1, install tree under
# a MACWAVE_TEST temporary root.

# Pin the language so wave speaks English instead of following the developer locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8


TEST_DIR="/tmp/sw_multi_install_test"
RESULTS="$TEST_DIR/results/multi_install_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

# The index is split into arm64 / amd64 directories, and the CI Linux runner is
# x86_64 -- hardcoding arm64 would make artifact names differ from what the
# client asks for (platform.machine() decides). Pick by host.
case "$(uname -m)" in
    arm64|aarch64) ARCH=arm64 ;;
    *) ARCH=amd64 ;;
esac

# shellcheck source=../../scripts/components.sh
source "$REPO_DIR/scripts/components.sh"

# 0.1.0 artifact tag: <os>-<arch>, written into the version record name (matches
# bottle_tag() in config/platforminfo.py).
BOTTLE_TAG="$(host_bottle_tag)"

WORK=$(mktemp -d)
PORT=$((18000 + RANDOM % 1000))
SERVER_PID=""
cleanup() {
    if [ -n "$SERVER_PID" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

MIRROR="$WORK/mirror"
ROOT="$WORK/root"
BASE="$(sandbox_prefix "$ROOT")"

section "Build a local mirror (three fake packages)"
mkdir -p "$MIRROR/infosource" "$MIRROR/bottle" "$BASE/var"
copy_components "$BASE/" >/dev/null
printf "MACWAVE_VERSION='4.5.0'\n" > "$BASE/var/config.sh"

make_pkg() {
    local name="$1" alias="${2:-}" alias2="${3:-}" dir
    dir="$WORK/src-$name"
    mkdir -p "$dir" "$MIRROR/bottle/$name" "$MIRROR/infosource/$name"
    printf '#!/bin/sh\necho %s\n' "$name" > "$dir/$name"
    chmod 755 "$dir/$name"
    tar cjf "$MIRROR/bottle/$name/$name@1.0.$BOTTLE_TAG.tar.bz2" -C "$dir" "$name"

    local sha
    sha=$(shasum -a 256 "$MIRROR/bottle/$name/$name@1.0.$BOTTLE_TAG.tar.bz2" | cut -d' ' -f1)
    cat > "$MIRROR/infosource/$name/_$name@common" <<EOF
bin_name: "$name"
des: "multi-install probe"
hom: "https://example.invalid/"
lic: "MIT"
aut: "probe"
EOF
    if [[ -n "$alias" ]]; then
        echo "aliases: \"$alias\"" >> "$MIRROR/infosource/$name/_$name@common"
        if [[ -n "$alias2" ]]; then
            echo "         \"$alias2\"" >> "$MIRROR/infosource/$name/_$name@common"
        fi
    fi
    cat > "$MIRROR/infosource/$name/_$name@1.0.$BOTTLE_TAG" <<EOF
sha256: "$sha"
file: "${name}_${ARCH}.tar.bz2"
url: "http://127.0.0.1:$PORT/bottle/$name/$name%401.0.$BOTTLE_TAG.tar.bz2"
min_os: "12.0"
EOF
}

for name in test_x test_y test_z; do
    make_pkg "$name"
done
make_pkg test_a test_alias test_alias2

"$PYTHON" "$REPO_DIR/scripts/build_versions_index.py" \
    --infosource "$MIRROR/infosource" --mirror "$MIRROR" >/dev/null 2>&1

(cd "$MIRROR" && exec "$PYTHON" -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID=$!
sleep 1

if curl -s -o /dev/null -w '%{http_code}' \
        "http://127.0.0.1:$PORT/infosource/versions" | grep -q 200; then
    pass "local mirror is up (${PORT})"
else
    fail "local mirror did not start; later cases would be false failures"
    exit 1
fi

export MACWAVE_TEST="$ROOT"
export SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT/infosource"
export SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:$PORT/bottle"

run_wave() { "$PYTHON" "$REPO_DIR/lib/wave.py" "$@" </dev/null; }

section "Comma-separated list with one bad name"
RC=0
OUT=$(run_wave install "test_x, test_zzz" 2>&1) || RC=$?
if [ "$RC" -ne 0 ]; then
    pass "a failing package makes the exit code non-zero"
else
    fail "a package failed but the exit code is 0: $OUT"
fi
case "$OUT" in
    *"Installed 1 of 2"*) pass "the summary says 1 of 2 installed" ;;
    *) fail "the summary line is wrong: $(printf '%s' "$OUT" | tail -3)" ;;
esac
case "$OUT" in
    *"failed test_zzz"*) pass "the summary names test_zzz as the failure" ;;
    *) fail "the failed package is not named" ;;
esac
if [ -L "$BASE/bin/test_x" ]; then
    pass "the failed one did not prevent test_x from installing"
else
    fail "test_x was not installed (one bad name dragged the whole batch down)"
fi
if [ -L "$BASE/bin/test_x@1.0" ]; then
    pass "install also created the versioned link bin/test_x@1.0"
else
    fail "install did not create the versioned link bin/test_x@1.0"
fi
if [ -x "$BASE/bin/test_x@1.0" ] && [[ "$("$BASE/bin/test_x@1.0")" == "test_x" ]]; then
    pass "test_x@1.0 can be invoked directly"
else
    fail "test_x@1.0 cannot be invoked directly"
fi

section "Comma without a following space"
RC=0
OUT=$(run_wave install "test_y,test_z" 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "test_y,test_z (no space) installs successfully"
else
    fail "the no-space form failed (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi
for name in test_y test_z; do
    if [ -L "$BASE/bin/$name" ]; then
        pass "the link for $name is there"
    else
        fail "$name was not installed"
    fi
done
LIST_OUT=$(run_wave list 2>&1)
case "$LIST_OUT" in
    *test_x*) pass "wave list shows test_x" ;;
    *) fail "wave list is missing test_x: $LIST_OUT" ;;
esac
case "$LIST_OUT" in
    *test_z*) pass "wave list shows test_z" ;;
    *) fail "wave list is missing test_z: $LIST_OUT" ;;
esac

section "A value-taking flag is not taken for a package name"
RC=0
OUT=$(run_wave install --ver 1.0 "test_x, test_y" 2>&1) || RC=$?
case "$OUT" in
    *"--ver cannot be used when installing several packages"*)
        pass "multiple packages + --ver is explicitly refused" ;;
    *) fail "multiple packages + --ver did not give a clear refusal (rc=${RC}): $(printf '%s' "$OUT" | tail -3)" ;;
esac
if [ "$RC" -ne 0 ]; then
    pass "multiple packages + --ver exits non-zero"
else
    fail "multiple packages + --ver returned 0"
fi

section "Space-separated packages (no comma) are accepted too"
# This is the "user slipped / habit" path: apt and brew use space separation, so
# accept it too instead of dropping the second word as noise -- silently
# ignoring an argument is more dangerous than an error.
RC=0
OUT=$(run_wave install test_x test_y 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave install a b c (space-separated) is treated as multiple packages too"
else
    fail "space separation was not treated as multiple packages (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi
case "$OUT" in
    *"Installed 2 of 2"*) pass "the space-separated summary is 2 of 2 too" ;;
    *) fail "the space-separated summary is wrong: $(printf '%s' "$OUT" | tail -3)" ;;
esac

section "The old single-package form is unaffected"
RC=0
OUT=$(run_wave install test_y 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave install <single package> still works"
else
    fail "single-package install broke (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi

section "--no-link really creates no link"
# Links are created by pkginstaller.sh; previously only the Python step knew
# this flag -- so `wave install --no-link` still left a link in bin/ (format-test
# kept reporting it).
run_wave uninstall test_y >/dev/null 2>&1 || true
if [ -L "$BASE/bin/test_y" ]; then
    rm -f "$BASE/bin/test_y"
fi
RC=0
OUT=$(run_wave install test_y --no-link 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "--no-link install succeeds"
else
    fail "--no-link install failed (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi
if [ -L "$BASE/bin/test_y" ]; then
    fail "--no-link still created bin/test_y"
else
    pass "--no-link created no bin/test_y"
fi
if [ -L "$BASE/bin/test_y@1.0" ]; then
    pass "--no-link still created the versioned link bin/test_y@1.0"
else
    fail "--no-link did not create the versioned link either"
fi
case "$OUT" in
    *"Link created at"*) fail "--no-link still claims it created a link" ;;
    *) pass "--no-link does not claim it created a link" ;;
esac

section "Misspelled value option: reported once, value not taken for a package name"
# In `--limit-rte 10k`, 10k is a value, not a second package name. Validation
# must come before splitting package names, otherwise the same argument error is
# printed twice and there is an extra "failed 10k".
RC=0
OUT=$(run_wave install test_x --limit-rte 10k 2>&1) || RC=$?
if [ "$RC" -ne 0 ]; then
    pass "a misspelled value option exits non-zero"
else
    fail "a misspelled value option returned 0: $(printf '%s' "$OUT" | tail -3)"
fi
count=$(printf '%s\n' "$OUT" | grep -c "illegal option --limit-rte" || true)
if [ "$count" -eq 1 ]; then
    pass "the same option error is reported only once"
else
    fail "the option error was reported ${count} times: $(printf '%s' "$OUT" | grep 'illegal option')"
fi
case "$OUT" in
    *"Did you mean"*)
        if printf '%s' "$OUT" | grep -q -- "--limit-rate"; then
            pass "it suggests --limit-rate"
        else
            fail "the suggestion does not include --limit-rate: $(printf '%s' "$OUT" | tail -4)"
        fi
        ;;
    *) fail "no --limit-rate suggestion: $(printf '%s' "$OUT" | tail -4)" ;;
esac
case "$OUT" in
    *"wave install test_x --limit-rate 10k"*) pass "it gives a complete copy-pasteable command" ;;
    *) fail "no complete command suggestion: $(printf '%s' "$OUT" | tail -4)" ;;
esac
case "$OUT" in
    *"[1/2]"*|*"failed 10k"*|*"Installed 0 of 2"*)
        fail "the value 10k is still treated as a package name: $(printf '%s' "$OUT" | tail -4)" ;;
    *) pass "the value 10k is not treated as a package name" ;;
esac

RC=0
OUT=$(run_wave install test_x --limit-rte=10k 2>&1) || RC=$?
case "$OUT" in
    *"wave install test_x --limit-rate=10k"*) pass "the --flag=value suggestion keeps the equals form" ;;
    *) fail "the --flag=value suggestion is wrong: $(printf '%s' "$OUT" | tail -4)" ;;
esac

RC=0
OUT=$(run_wave install test_x --limit-rte 2>&1) || RC=$?
case "$OUT" in
    *"wave install test_x --limit-rate 400K"*) pass "a missing value gets the example value 400K" ;;
    *) fail "the missing-value suggestion is wrong: $(printf '%s' "$OUT" | tail -4)" ;;
esac

RC=0
OUT=$(run_wave install test_z --limit-rate 10k 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "the correctly spelled --limit-rate still works"
else
    fail "--limit-rate was misjudged (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi

section "Aliases: wave install <alias> installs under the canonical name"
if [ -f "$MIRROR/infosource/ALIASES.toml" ]; then
    pass "the mirror generated the ALIASES.toml map file"
else
    fail "the mirror has no ALIASES.toml map file"
fi

RC=0
OUT=$(run_wave install test_alias 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave install test_alias succeeds (no snapshot, goes through ALIASES.toml)"
else
    fail "alias install failed (rc=${RC}): $(printf '%s' "$OUT" | tail -4)"
fi
if [ -d "$BASE/Shore/test_a/1.0" ]; then
    pass "installed under the canonical package directory Shore/test_a/1.0"
else
    fail "the install directory is wrong: $(ls "$BASE/Shore" 2>&1)"
fi
if [ -L "$BASE/bin/test_a" ] && [[ "$("$BASE/bin/test_a")" == "test_a" ]]; then
    pass "the link is still bin/test_a (exactly like installing test_a directly)"
else
    fail "the bin/test_a link is wrong"
fi
if [ -e "$BASE/Shore/test_alias" ] || [ -e "$BASE/bin/test_alias" ]; then
    fail "an alias should not produce a second directory or command"
else
    pass "an alias creates no second install directory and no bin/test_alias"
fi

LIST_OUT=$(run_wave list 2>&1)
case "$LIST_OUT" in
    *"test_a@1.0 (aliases: test_alias, test_alias2)"*) pass "wave list shows the installed name and multiple aliases" ;;
    *) fail "wave list does not show the aliases: $LIST_OUT" ;;
esac

RC=0
OUT=$(run_wave uninstall test_alias 2>&1) || RC=$?
if [ "$RC" -eq 0 ] && [ ! -d "$BASE/Shore/test_a/1.0" ]; then
    pass "uninstall accepts the alias (using the cached aliases map)"
else
    fail "uninstall by alias failed (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi

RC=0
OUT=$(run_wave install test_alias2 2>&1) || RC=$?
if [ "$RC" -eq 0 ] && [ -d "$BASE/Shore/test_a/1.0" ]; then
    pass "the second alias test_alias2 also resolves to test_a (multiple TOML entries)"
else
    fail "the second alias failed (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [ "$FAILED" -eq 0 ]; then
    log "All multi-install checks passed"
    exit 0
else
    log "multi-install checks failed"
    exit 1
fi
