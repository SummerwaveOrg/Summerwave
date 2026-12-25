#!/bin/bash

# multi_uninstall_test.bash
# Positional-argument forms for `wave uninstall` and `-a`:
#
#   - comma-separated multiple packages (with or without spaces);
#   - multiple versions of the same package chained with `@`, or `@all` / `@*`
#     for all versions;
#   - `wave uninstall <package> -a` removes every version; without a version and
#     without `-a`, an install with several versions prompts;
#   - full-width commas (U+FF0C, U+3001) must be explicitly refused, and the
#     half-width form given directly.
#
# Fully offline: fake index and fake artifacts on 127.0.0.1, install tree under
# a MACWAVE_TEST temporary root.

# Pin the language so wave speaks English instead of following the developer locale.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8


TEST_DIR="/tmp/sw_multi_uninstall_test"
RESULTS="$TEST_DIR/results/multi_uninstall_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

# Full-width comma, kept as an escape so this source stays plain ASCII.
FULLWIDTH_COMMA="$(python3 -c 'print("\uff0c", end="")')"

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
PORT=$((19000 + RANDOM % 1000))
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

section "Local mirror: three packages, with two versions of one"
mkdir -p "$MIRROR/infosource" "$MIRROR/bottle" "$BASE/var"
copy_components "$BASE/" >/dev/null
printf "MACWAVE_VERSION='4.5.0'\n" > "$BASE/var/config.sh"

make_pkg() {
    local name="$1" version="$2" dir
    dir="$WORK/src-$name-$version"
    mkdir -p "$dir" "$MIRROR/bottle/$name" "$MIRROR/infosource/$name"
    printf '#!/bin/sh\necho %s %s\n' "$name" "$version" > "$dir/$name"
    chmod 755 "$dir/$name"
    tar cjf "$MIRROR/bottle/$name/$name@$version.$BOTTLE_TAG.tar.bz2" -C "$dir" "$name"

    local sha
    sha=$(shasum -a 256 "$MIRROR/bottle/$name/$name@$version.$BOTTLE_TAG.tar.bz2" | cut -d' ' -f1)
    [ -f "$MIRROR/infosource/$name/_$name@common" ] || cat > "$MIRROR/infosource/$name/_$name@common" <<EOF
bin_name: "$name"
des: "multi-uninstall probe"
hom: "https://example.invalid/"
lic: "MIT"
aut: "probe"
EOF
    cat > "$MIRROR/infosource/$name/_$name@$version.$BOTTLE_TAG" <<EOF
sha256: "$sha"
file: "${name}_${ARCH}.tar.bz2"
url: "http://127.0.0.1:$PORT/bottle/$name/$name%40$version.$BOTTLE_TAG.tar.bz2"
min_os: "12.0"
EOF
}

make_pkg one 1.0
make_pkg one 2.0
make_pkg two 1.0
make_pkg three 1.0

"$PYTHON" "$REPO_DIR/scripts/build_versions_index.py" \
    --infosource "$MIRROR/infosource" --mirror "$MIRROR" >/dev/null 2>&1

(cd "$MIRROR" && exec "$PYTHON" -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1) &
SERVER_PID=$!
sleep 1
if curl -s -o /dev/null -w '%{http_code}' \
        "http://127.0.0.1:$PORT/infosource/versions" | grep -q 200; then
    pass "local mirror is up (${PORT})"
else
    fail "local mirror did not start"
    exit 1
fi

export MACWAVE_TEST="$ROOT"
export SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT/infosource"
export SUMMERWAVE_BOTTLE_DOMAIN="http://127.0.0.1:$PORT/bottle"

run_wave() { "$PYTHON" "$REPO_DIR/lib/wave.py" "$@" </dev/null; }

# Install everything at once: both versions of one + two + three.
run_wave install "one@1.0, one@2.0, two, three" >/dev/null 2>&1 || true
installed() { run_wave list 2>/dev/null; }

section "Full-width comma: refused, with the half-width form offered"
RC=0
OUT=$(run_wave uninstall "one@1.0${FULLWIDTH_COMMA}two" 2>&1) || RC=$?
case "$OUT" in
    *"full-width comma"*) pass "the full-width comma is explicitly called out" ;;
    *) fail "the full-width comma was not recognised (rc=${RC}): $(printf '%s' "$OUT" | tail -3)" ;;
esac
case "$OUT" in
    *"Try: wave uninstall one@1.0,two"*) pass "the error directly offers the half-width form" ;;
    *) fail "no copy-pasteable half-width form was offered" ;;
esac
if [ "$RC" -ne 0 ]; then
    pass "the full-width comma exits non-zero"
else
    fail "the full-width comma returned 0"
fi
case "$(installed)" in
    *one@1.0*) pass "nothing was deleted when refused" ;;
    *) fail "something was deleted even though it was refused" ;;
esac

section "Multiple versions chained on one package + another package (@all)"
RC=0
OUT=$(run_wave uninstall "one@1.0@2.0, two" 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "one@1.0@2.0, two uninstalls in one go"
else
    fail "chained versions failed (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi
LIST=$(installed)
case "$LIST" in
    *one@*) fail "one still has versions left: $LIST" ;;
    *) pass "both versions of one are gone" ;;
esac
case "$LIST" in
    *two@*) fail "two was not uninstalled: $LIST" ;;
    *) pass "two is gone too" ;;
esac
if [ ! -e "$BASE/bin/one@1.0" ] && [ ! -e "$BASE/bin/one@2.0" ] \
        && [ ! -e "$BASE/bin/two@1.0" ]; then
    pass "uninstall cleaned up the versioned links too"
else
    fail "versioned links are still left in bin/ after uninstall"
fi
case "$LIST" in
    *three@*) pass "the untouched three was not affected" ;;
    *) fail "three was deleted by mistake" ;;
esac

section "@all and the old @* both mean every version"
run_wave install "one@1.0, one@2.0" >/dev/null 2>&1 || true
RC=0
OUT=$(run_wave uninstall one@all 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave uninstall one@all succeeds"
else
    fail "one@all failed (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi
case "$(installed)" in
    *one@*) fail "one still has leftovers after @all" ;;
    *) pass "@all uninstalled every version of one" ;;
esac

run_wave install "one@1.0, one@2.0" >/dev/null 2>&1 || true
RC=0
OUT=$(run_wave uninstall one@\* 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "the old one@* still works"
else
    fail "one@* broke (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi
case "$(installed)" in
    *one@*) fail "one still has leftovers after @*" ;;
    *) pass "@* cleaned up too" ;;
esac

section "-a uninstalls every version"
run_wave install "one@1.0, one@2.0" >/dev/null 2>&1 || true
RC=0
OUT=$(run_wave uninstall one -a 2>&1) || RC=$?
if [ "$RC" -eq 0 ]; then
    pass "wave uninstall one -a succeeds"
else
    fail "uninstall -a failed (rc=${RC}): $(printf '%s' "$OUT" | tail -3)"
fi
case "$(installed)" in
    *one@*) fail "one still has leftovers after -a" ;;
    *) pass "-a uninstalled every version of one" ;;
esac

section "-a and an explicit version are mutually exclusive"
RC=0
OUT=$(run_wave uninstall "one@1.0" -a 2>&1) || RC=$?
case "$OUT" in
    *"cannot be combined with a version"*) pass "-a with @version is explicitly refused" ;;
    *) fail "-a with @version was not refused (rc=${RC}): $(printf '%s' "$OUT" | tail -3)" ;;
esac
if [ "$RC" -ne 0 ]; then
    pass "mixing them exits non-zero"
else
    fail "mixing them returned 0"
fi

section "No version, multiple versions: prompts (refuses when stdio is not a terminal)"
run_wave install "one@1.0, one@2.0" >/dev/null 2>&1 || true
RC=0
OUT=$(run_wave uninstall one 2>&1) || RC=$?
case "$OUT" in
    *"Multiple versions found"*|*"has 2 installed versions"*)
        pass "multiple versions without -a enters the prompt/refusal branch" ;;
    *) fail "multiple versions did not enter the prompt branch (rc=${RC}): $(printf '%s' "$OUT" | tail -3)" ;;
esac
case "$(installed)" in
    *one@1.0*) pass "nothing was deleted when the prompt went unanswered" ;;
    *) fail "versions were deleted when the prompt went unanswered" ;;
esac

section "The prompt branch can really choose: number, empty, out of range"
answer() { printf '%s\n' "$1" | "$PYTHON" "$REPO_DIR/lib/wave.py" uninstall one 2>&1; }

# The list is descending (newest first), so number 1 is the newest version --
# this pins that order.
run_wave install "one@1.0, one@2.0" >/dev/null 2>&1 || true
RC=0
OUT=$(answer 1) || RC=$?
case "$OUT" in
    *"1. 2.0"*) pass "number 1 is the newest version 2.0" ;;
    *) fail "the version list is not descending: $(printf '%s' "$OUT" | head -3)" ;;
esac
case "$OUT" in
    *"Successfully uninstalled one@2.0"*) pass "answering 1 uninstalled 2.0" ;;
    *) fail "answering 1 did not uninstall 2.0: $(printf '%s' "$OUT" | tail -3)" ;;
esac
case "$(installed)" in
    *one@1.0*) pass "1.0 is still there after answering 1" ;;
    *) fail "1.0 was lost too when answering 1" ;;
esac
case "$(installed)" in
    *one@2.0*) fail "2.0 was not deleted after answering 1" ;;
    *) pass "2.0 is gone after answering 1" ;;
esac

run_wave install "one@1.0, one@2.0" >/dev/null 2>&1 || true
RC=0
OUT=$(answer "") || RC=$?
case "$OUT" in
    *"Nothing selected"*) pass "an empty line clearly says 'nothing selected'" ;;
    *) fail "an empty line gave no clear message: $(printf '%s' "$OUT" | tail -3)" ;;
esac
case "$(installed)" in
    *one@1.0*one@2.0*|*one@2.0*one@1.0*) pass "an empty line deletes nothing" ;;
    *) fail "an empty line deleted a version" ;;
esac

RC=0
OUT=$(answer 9) || RC=$?
case "$OUT" in
    *"Invalid selection"*) pass "an out-of-range number is refused" ;;
    *) fail "an out-of-range number was not refused: $(printf '%s' "$OUT" | tail -3)" ;;
esac
if [ "$RC" -ne 0 ]; then
    pass "an out-of-range number exits non-zero"
else
    fail "an out-of-range number returned 0"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [ "$FAILED" -eq 0 ]; then
    log "All multi-uninstall checks passed"
    exit 0
else
    log "multi-uninstall checks failed"
    exit 1
fi
