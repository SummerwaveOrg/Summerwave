#!/bin/bash

# doctor_test.bash
# `wave doctor` health check: finds what it should, does not report what it shouldn't,
# exit code = number of problems, and is **read-only**.
#
# Why it is needed: doctor's whole value is "reporting accurately". A false report makes
# someone delete something fine; a missed report is as good as not running. Both are
# pinned: broken tree -> must report that line and give a repair command; healthy tree ->
# must be all green. Also pins "read-only": after doctor, every mtime and every byte of
# the tree must be unchanged.
#
# Fully offline: only directories and symlinks, no downloads, never touches a real
# install tree.

# Language: wave switches to Chinese based on locale / system preferred language, so
# English assertions drift with the developer's system language (everything goes red on
# a Chinese Mac). Pin it to English here; uilang_test.bash explicitly sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
# sandbox_prefix (platform-specific install root) comes from here
source "$REPO_DIR/scripts/components.sh"
PYTHON=${PYTHON:-python3}

TEST_DIR="/tmp/sw_doctor"
RESULTS="$TEST_DIR/results/doctor.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/doctor_test.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WAVE_MARK=$'\360\237\214\212'

SANDBOX="$WORK/sandbox"
BASE="$(sandbox_prefix "$SANDBOX")"
mkdir -p "$BASE"/{bin,Shore,downloads/tmp,var}
printf "MACWAVE_VERSION='4.99.0'\n" > "$BASE/var/config.sh"
for component in cli config lib net pkg surfboard; do
    ln -sfn "$REPO_DIR/$component" "$BASE/$component"
done

doctor() {  # output in OUT, exit code in RC
    set +x
    RC=0
    OUT=$(MACWAVE_TEST="$SANDBOX" "$PYTHON" "$BASE/lib/wave.py" doctor "$@" 2>&1) || RC=$?
    set -x
}

# Build a tree: healthy / broken shape
build_tree() {  # build_tree healthy|broken
    rm -rf "${BASE:?}/bin" "$BASE/Shore"
    mkdir -p "$BASE/Shore/jq/1.8.2" "$BASE/Shore/yq/2.0" "$BASE/Shore/gcc/13" "$BASE/bin"
    # Bundled runtime: they must be present in a healthy tree (doctor's runtime check watches them).
    # They are never executed, just need to be executable files.
    mkdir -p "$BASE/libexec"
    printf '#!/bin/sh\ntrue\n' > "$BASE/libexec/openssl"
    printf '#!/bin/sh\ntrue\n' > "$BASE/libexec/curl"
    chmod +x "$BASE/libexec/openssl" "$BASE/libexec/curl"
    printf '#!/bin/sh\ntrue\n' > "$BASE/Shore/jq/1.8.2/jq"
    printf '#!/bin/sh\ntrue\n' > "$BASE/Shore/yq/2.0/yq"
    chmod +x "$BASE/Shore/jq/1.8.2/jq" "$BASE/Shore/yq/2.0/yq"
    # Dependency trees look identical to packages; receipt "requested" tells them apart
    : > "$BASE/Shore/gcc/13/.depped_pkg_jq@1.8.2"
    printf '{"schema": 1, "name": "gcc", "version": "13", "requested": false}\n' \
        > "$BASE/Shore/gcc/13/Note"
    printf '{"schema": 1, "name": "jq", "version": "1.8.2", "requested": true}\n' \
        > "$BASE/Shore/jq/1.8.2/Note"
    printf '{"schema": 1, "name": "yq", "version": "2.0", "requested": true}\n' \
        > "$BASE/Shore/yq/2.0/Note"
    ln -s ../Shore/jq/1.8.2/jq "$BASE/bin/jq"
    ln -s ../Shore/yq/2.0/yq "$BASE/bin/yq"

    if [ "${1:-healthy}" = "broken" ]; then
        : > "$BASE/Shore/jq/1.8.2/README"        # main executable replaced
        rm -f "$BASE/Shore/jq/1.8.2/jq"
        rm -f "$BASE/bin/yq"                      # yq installed but not linked
        ln -s ../Shore/gone/9/gone "$BASE/bin/gone"   # dangling link
        # Dead link left by an auxiliary command of an older version after a whole-tree
        # package upgrade: the suggestion must point at the package name, not the command name
        mkdir -p "$BASE/Shore/python3/3.15.3/bin"
        printf '#!/bin/sh\ntrue\n' > "$BASE/Shore/python3/3.15.3/bin/python3"
        chmod +x "$BASE/Shore/python3/3.15.3/bin/python3"
        printf '{"schema": 1, "name": "python3", "version": "3.15.3", "requested": true}\n' \
            > "$BASE/Shore/python3/3.15.3/Note"
        ln -s ../Shore/python3/3.15.3/bin/python3 "$BASE/bin/python3"
        ln -s ../Shore/python3/3.15.2/bin/macho_dump "$BASE/bin/macho_dump"
        mkdir -p "$BASE/Shore/old/1"              # dependency tree nobody references
        printf '{"schema": 1, "name": "old", "version": "1", "requested": false}\n' \
            > "$BASE/Shore/old/1/Note"
        mkdir -p "$BASE/Shore/broken/1.0.bak"     # backup directory left by an interruption
        printf 'x' > "$BASE/downloads/tmp/a.partial"
        mkdir -p "$BASE/Shore/gitui"              # halfway installed, no version directory
        mkdir -p "$BASE/downloads/tmp/extract_1234"   # extraction scratch not cleaned up
        printf 'x' > "$BASE/downloads/tmp/leftover.tar.bz2"   # downloaded but never installed
    fi
}

section "Healthy tree: all green, exit code 0"

build_tree healthy
doctor
if [[ "$RC" -eq 0 ]]; then pass "healthy tree exit code 0"; else fail "healthy tree exit code is ${RC}: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" == *"No problems found"* ]]; then pass "says all green"; else fail "no all-green message: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" != *"Error"* ]]; then pass "no false errors in healthy tree"; else fail "healthy tree reported problems: $(printf '%.400s' "$OUT")"; fi

section "Broken tree: every item must be reported"

build_tree broken
doctor
if [[ "$RC" -gt 0 ]]; then pass "nonzero exit code when problems exist (currently ${RC})"; else fail "returned 0 despite problems"; fi
if [[ "$OUT" == *"jq@1.8.2 has no jq"* ]]; then pass "reports missing executable in version directory"; else fail "missed missing executable: $(printf '%.400s' "$OUT")"; fi
if [[ "$OUT" == *"wave reinstall jq@1.8.2"* ]]; then pass "and suggests wave reinstall"; else fail "missing executable got no repair command"; fi
if [[ "$OUT" == *"bin/gone points at something that is gone"* ]]; then pass "reports dangling link"; else fail "missed dangling link"; fi
if [[ "$OUT" == *"wave unlink gone"* ]]; then pass "dangling link of an uninstalled package suggests wave unlink gone"; else fail "dangling link repair command is wrong"; fi
if [[ "$OUT" == *"bin/macho_dump points at something that is gone"* ]]; then pass "reports dead link of old whole-tree package auxiliary command"; else fail "missed auxiliary command dead link"; fi
if [[ "$OUT" == *"wave link python3"* ]]; then pass "auxiliary command repair command points at owning package name"; else fail "auxiliary command dead link does not point at owning package name"; fi
if [[ "$OUT" != *"wave link macho_dump"* ]]; then pass "does not treat auxiliary command as package name"; else fail "treated auxiliary command as package name and gave wrong repair command"; fi
if [[ "$OUT" == *"yq is installed but has no unversioned link"* ]]; then pass "reports installed-but-not-linked"; else fail "missed installed-but-not-linked"; fi
if [[ "$OUT" == *"wave link yq"* ]]; then pass "and suggests wave link yq"; else fail "no wave link suggestion"; fi
if [[ "$OUT" == *"Shore/old/1 is not referenced"* ]]; then pass "reports orphan dependency tree"; else fail "missed orphan dependency tree"; fi
if [[ "$OUT" == *"leftover backup directory Shore/broken/1.0.bak"* ]]; then pass "reports .bak left by an interruption"; else fail "missed .bak directory"; fi
if [[ "$OUT" == *"unfinished download(s)"* ]]; then pass "mentions unfinished .partial"; else fail "did not mention .partial"; fi
if [[ "$OUT" == *"empty package directory Shore/gitui"* ]]; then pass "reports empty package directory left by an interruption"; else fail "missed empty package directory: $(printf '%.400s' "$OUT")"; fi
if [[ "$OUT" == *"rm -rf"*"Shore/gitui"* ]]; then pass "and suggests an executable cleanup command"; else fail "empty package directory got no repair command"; fi
if [[ "$OUT" == *"leftover extraction directory"*"extract_1234"* ]]; then pass "reports uncleaned extract_*"; else fail "missed extract_* scratch directory: $(printf '%.400s' "$OUT")"; fi
if [[ "$OUT" == *"no installed package uses"*"leftover.tar.bz2"* ]]; then pass "reports unreferenced downloaded archive"; else fail "missed uninstalled archive: $(printf '%.400s' "$OUT")"; fi

section "notes do not count toward the exit code"

# With only .partial (a note), the exit code should be 0
build_tree healthy
printf 'x' > "$BASE/downloads/tmp/b.partial"
# An archive still referenced by a receipt is not leftover
printf '{"schema": 1, "name": "jq", "version": "1.8.2", "requested": true, "bottle": {"file": "kept.tar.bz2"}}\n' \
    > "$BASE/Shore/jq/1.8.2/Note"
printf 'x' > "$BASE/downloads/tmp/kept.tar.bz2"
doctor
if [[ "$RC" -eq 0 ]]; then pass "exit code 0 when only notes exist"; else fail "note counted as a problem (rc=${RC})"; fi
if [[ "$OUT" == *"unfinished download(s)"* ]]; then pass "but still printed"; else fail "note not printed"; fi
if [[ "$OUT" == *"leftover extraction"* ]]; then pass "extract_* leftovers are also notes"; else fail "extract_* not printed: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" == *"no installed package uses"* ]]; then pass "uninstalled archive is also a note"; else fail "uninstalled archive not printed: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" != *"kept.tar.bz2"* ]]; then pass "archive referenced by a receipt is not reported"; else fail "archive with an owner reported as leftover: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" == *"note(s)"* ]]; then pass "summary says how many notes"; else fail "summary did not mention notes"; fi
rm -f "$BASE/downloads/tmp/b.partial" "$BASE/downloads/tmp/kept.tar.bz2"

section "--raw: one per line, greppable, no wave mark"

build_tree broken
doctor --raw
if [[ "$RC" -gt 0 ]]; then pass "--raw exit code is also nonzero"; else fail "--raw exit code is 0"; fi
if [[ "$OUT" != *"$WAVE_MARK"* ]]; then pass "--raw has no wave mark"; else fail "--raw still has the wave mark"; fi
if [[ "$OUT" == *"problem"$'\t'* ]]; then pass "--raw first column is severity (tab-separated)"; else fail "--raw format is wrong: $(printf '%.300s' "$OUT")"; fi

section "Running a single check"

doctor links
if [[ "$RC" -gt 0 ]]; then pass "running links alone reports problems"; else fail "running links alone reported nothing"; fi
if [[ "$OUT" != *"Shore/old"* ]]; then pass "results from other checks are not included"; else fail "running links alone reported dependency problems: $(printf '%.400s' "$OUT")"; fi

doctor prefix
if [[ "$RC" -eq 0 ]]; then pass "running prefix alone is all green"; else fail "prefix reported problems: $(printf '%.300s' "$OUT")"; fi

section "--list-checks / unknown flag"

doctor --list-checks
if [[ "$RC" -eq 0 ]]; then pass "--list-checks exit code 0"; else fail "--list-checks returned ${RC}"; fi
for name in prefix tree installed missed links unwaved dependencies arch downloads runtime; do
    if [[ "$OUT" != *"$name"* ]]; then fail "--list-checks is missing ${name}"; fi
done
pass "--list-checks lists all ten"

doctor --bogus
if [[ "$RC" -ne 0 ]]; then pass "unknown flag is rejected"; else fail "unknown flag was accepted"; fi
if [[ "$OUT" == *"--list-checks"* ]]; then pass "error points at the right usage"; else fail "error gave no usage"; fi

section "Read-only: not a byte changes after running"

build_tree broken
# GNU stat first: on Linux `stat -f %m` means "file system status" and prints volatile
# free-block counts before failing over, which would make the snapshot differ by itself.
set +x
BEFORE=$(cd "$BASE" && find bin Shore downloads var -exec sh -c 'printf "%s %s\n" "$1" "$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1")"' _ {} \; 2>/dev/null | sort) || true
set -x
doctor > /dev/null
set +x
AFTER=$(cd "$BASE" && find bin Shore downloads var -exec sh -c 'printf "%s %s\n" "$1" "$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1")"' _ {} \; 2>/dev/null | sort) || true
set -x
if [[ "$BEFORE" == "$AFTER" ]]; then pass "doctor did not modify the install tree (including mtime)"; else fail "doctor changed something: $(diff <(echo "$BEFORE") <(echo "$AFTER") | head -5)"; fi

section "Missing component directory"

# Only target surfboard/: it is pure shell and wave.py does not import it, so after
# removal Python can still start and the check gets a chance to report "component(s)
# missing". Removing net/ or similar would make wave itself hit ImportError first.
build_tree healthy
rm -rf "$BASE/surfboard"
doctor
if [[ "$OUT" == *"component(s) missing"*"surfboard"* ]]; then pass "reports missing component directory"; else fail "missed missing component directory: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" == *"wave selfupdate"* ]]; then pass "and gives a repair (rerun self-update)"; else fail "missing component got no repair command"; fi
ln -sfn "$REPO_DIR/surfboard" "$BASE/surfboard"

section "Moved tree: architecture different from this machine must be reported"

# Scenario: a Mac moved from Intel to Apple Silicon, the whole /opt/macwave moved along.
# Paths do not depend on architecture, so wave is still there and list works -- but every
# package is for the other architecture, which fails with "Bad CPU type" at runtime. This
# check surfaces that far-away symptom on the spot.
set +x
HOST_ARCH=$(python3 -c 'import platform; m = platform.machine().lower(); print("arm64" if m in ("arm64", "aarch64") else "amd64")')
set -x
if [[ "$HOST_ARCH" == "arm64" ]]; then FOREIGN_ARCH="amd64"; else FOREIGN_ARCH="arm64"; fi

build_tree healthy
printf '{"schema": 1, "name": "yq", "version": "2.0", "requested": true, "arch": "%s"}\n' \
    "$FOREIGN_ARCH" > "$BASE/Shore/yq/2.0/Note"
doctor
if [[ "$RC" -gt 0 ]]; then pass "nonzero exit code on architecture mismatch (currently ${RC})"; else fail "architecture mismatch returned 0"; fi
if [[ "$OUT" == *"different CPU"* ]]; then pass "reports package built for another CPU"; else fail "missed architecture mismatch: $(printf '%.400s' "$OUT")"; fi
if [[ "$OUT" == *"yq@2.0"* ]]; then pass "names which package"; else fail "did not name the package"; fi
if [[ "$OUT" == *"wave reinstall -a"* ]]; then pass "and suggests wave reinstall -a"; else fail "no repair command"; fi

# A receipt for this machine's architecture must not be reported (or every machine is red)
build_tree healthy
printf '{"schema": 1, "name": "yq", "version": "2.0", "requested": true, "arch": "%s"}\n' \
    "$HOST_ARCH" > "$BASE/Shore/yq/2.0/Note"
doctor
if [[ "$OUT" != *"different CPU"* ]]; then pass "same-architecture package is not reported"; else fail "same-architecture package was reported: $(printf '%.300s' "$OUT")"; fi

section "unwaved: things that are not Summerwave's"

build_tree healthy
printf '#!/bin/sh\ntrue\n' > "$BASE/bin/handmade"      # executable dropped in by the user
chmod +x "$BASE/bin/handmade"
ln -s /usr/bin/true "$BASE/bin/outside"                # link pointing outside the tree
mkdir -p "$BASE/Shore/foreign/1.0"                     # manually unpacked package, no receipt
printf 'x' > "$BASE/Shore/foreign/1.0/foreign"
doctor unwaved
if [[ "$RC" -eq 0 ]]; then pass "unwaved is only a note, not counted toward exit code"; else fail "unwaved counted as a problem (rc=${RC})"; fi
if [[ "$OUT" == *"not created by wave"*"bin/handmade"* ]]; then pass "reports manually placed executable"; else fail "did not report bin/handmade: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" == *"bin/outside"* ]]; then pass "reports link pointing outside the tree"; else fail "did not report bin/outside: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" == *"without a receipt"*"Shore/foreign"* ]]; then pass "reports package directory with no receipt"; else fail "did not report Shore/foreign: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" != *"bin/jq"* && "$OUT" != *"bin/yq"* ]]; then pass "links created by wave are not reported"; else fail "reported wave's own links as foreign: $(printf '%.300s' "$OUT")"; fi

build_tree healthy
doctor unwaved
if [[ "$OUT" != *"not created by wave"* && "$OUT" != *"without a receipt"* ]]; then
    pass "healthy tree has no unwaved"
else
    fail "healthy tree reported unwaved: $(printf '%.300s' "$OUT")"
fi

section "missed: recorded in receipt but command is gone"

build_tree healthy
printf '{"schema": 1, "name": "yq", "version": "2.0", "requested": true, "commands": ["yq"]}\n' \
    > "$BASE/Shore/yq/2.0/Note"
doctor missed
if [[ "$OUT" != *"records"* ]]; then pass "no missed reported while links exist"; else fail "false missed report: $(printf '%.300s' "$OUT")"; fi

rm -f "$BASE/bin/yq"
doctor missed
if [[ "$RC" -eq 0 ]]; then pass "missed is only a note, not counted toward exit code"; else fail "missed counted as a problem (rc=${RC})"; fi
if [[ "$OUT" == *"yq@2.0 records 1 command gone from bin/"* ]]; then pass "reports command in receipt that is gone"; else fail "did not report missed: $(printf '%.300s' "$OUT")"; fi
if [[ "$OUT" == *"wave reinstall yq@2.0"* ]]; then pass "and suggests wave reinstall"; else fail "missed got no repair command"; fi

# Dependency trees (requested=false) are never linked; must not be reported as missed
build_tree healthy
rm -f "$BASE/bin/yq"
printf '{"schema": 1, "name": "gcc", "version": "13", "requested": false, "commands": ["gcc"]}\n' \
    > "$BASE/Shore/gcc/13/Note"
doctor missed
if [[ "$OUT" != *"gcc@13"* ]]; then pass "dependency tree receipt is not reported as missed"; else fail "dependency tree reported as missed: $(printf '%.300s' "$OUT")"; fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
