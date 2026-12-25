#!/bin/bash

# minos_test.bash
# min_os (experimental, promoted in 4.3): version parsing, pre-install warning,
# info display. Since 4.5 the same section also covers min_client_version -- both
# are "install gates in the version record" sharing the spoken/ask helpers; the
# only semantic difference is that min_os asks, min_client_version hard-blocks.
#
# Why needed: the logic is narrow, but failure modes are hard to reproduce on a
# real machine:
#   * comparing different component counts (10.15 vs 10.15.7, 14 vs 14.0, 26.6.2 vs 26.6.3)
#   * a missing field must stay **silent**: most records do not have it yet, false
#     positives would make everyone think things are broken
#   * below the declared version only warns, **never blocks**: jq declares 14.0 yet
#     runs fine on 12.7.6, blocking would be a false positive; so this pins
#     "warn as usual, install as usual"
#   * -s silences the warning too (its semantics is "print nothing")
#   * in info's json / yaml / toml output the line must not appear when undeclared
#
# Runs real modules, no mocks -- the lesson from earlier randomized tests is that
# assumptions must be deterministically falsifiable.
# Fully offline, no requests.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}

TEST_DIR="/tmp/sw_minos"
RESULTS="$TEST_DIR/results/minos.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

# Log every non-empty line of captured output (verdicts and section markers)
log_output() {
    local line
    while IFS= read -r line; do
        if [[ -n "$line" ]]; then log "$line"; fi
    done <<< "$1"
}

count_lines() {
    printf '%s\n' "$1" | grep -c "^$2" || true
}

# The install root is fixed (config/platforminfo.default_prefix()); this test does
# not touch an install tree, so no config file is needed.
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

RC=0
OUTPUT=$("$PYTHON" - "$REPO_DIR" <<'PYEOF'
import io
import sys
from contextlib import redirect_stdout

repo = sys.argv[1]
components = [line.split("#", 1)[0].strip()
              for line in open(f"{repo}/scripts/components.txt", encoding="utf-8")]
sys.path[:0] = [f"{repo}/{name}" for name in components if name]

import pkginstaller as inst
import pkginfohelper as info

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


def record(min_os=None):
    text = 'sha256:"' + "a" * 64 + '"\nurl: "https://example.invalid/x"\n'
    if min_os is not None:
        text += f'min_os: "{min_os}"\n'
    return text


def spoken(fn):
    """Run once, return only what it writes to stdout (steplog goes to stderr)."""
    buf = io.StringIO()
    with redirect_stdout(buf):
        value = fn()
    return buf.getvalue(), value


# -------------------- version parsing --------------------
print("===CONTENT===")
print("Version parsing")
for text, want in [
    ("12.1", (12, 1)),
    ("14", (14,)),
    ("10.15.7", (10, 15, 7)),
    ("7.10", (7, 10)),
    (" 12.1 ", (12, 1)),
    ("", None),
    ("a.b", None),
    ("1.2.3.4", None),
    ("12..1", None),
]:
    check(f"_parse_dotted_version({text!r})", inst._parse_dotted_version(text), want)

# comparison direction when component counts differ
check("10.15 < 10.15.7",
      inst._parse_dotted_version("10.15") < inst._parse_dotted_version("10.15.7"), True)
check("7.10 > 7.9",
      inst._parse_dotted_version("7.10") > inst._parse_dotted_version("7.9"), True)

# -------------------- what must pass through, silently --------------------
print("===CONTENT===")
print("Silent pass-through")
for label, text in [
    ("no min_os field", record()),
    ("lower than local", record("10.9")),
    ("invalid version string", record("abc")),
    ("empty version string", record("")),
]:
    said, ret = spoken(lambda t=text: inst.confirm_min_os(t, "jq", "1.8.2"))
    check(f"{label}: pass through", ret, True)
    check(f"{label}: prints nothing", said, "")


def ask(reply, text, *args):
    """Replace sys.stdin with the given reply, run once, return (printed, result).

    A direct call would block on a real terminal waiting for input -- that would
    make a local run look hung.
    """
    said, ret = "", None
    old = sys.stdin
    sys.stdin = io.StringIO(reply)
    try:
        said, ret = spoken(lambda: inst.confirm_min_os(text, *args))
    finally:
        sys.stdin = old
    return said, ret


# -------------------- below declared: warn + ask, only y/Y continues --------------------
print("===CONTENT===")
print("Warn and ask")
running = inst.current_macos_version()
if running is None:
    print("SKIP: not macOS, skipping the 'higher than local' group")
else:
    # Build a legal declaration "higher than local": last component +1, same component count.
    # Do not use running + (0,) -- a two-component machine then gets a legal three-component
    # version, but a three-component machine like macOS 26.6.2 builds "26.6.2.0", which
    # _parse_dotted_version rejects and then silently passes through, so assertions look
    # green without testing anything. CI is exactly this combination.
    bumped = list(running)
    bumped[-1] += 1
    declared = ".".join(str(part) for part in bumped)
    actual = ".".join(str(part) for part in running)
    higher = record(declared)

    said, ret = ask("y\n", higher, "jq", "1.8.2")
    check("prints the declared requirement", declared in said, True)
    check("prints the local version", actual in said, True)
    check("says 'may still work'", "may still work" in said, True)
    check("prompt has default [y/N]", "[y/N]" in said, True)
    check("is yellow", chr(27) + "[33m" in said and chr(27) + "[0m" in said, True)
    check("answer y: continue", ret, True)

    check("answer Y: continue", ask("Y\n", higher, "jq", "1.8.2")[1], True)
    check("answer n: abort", ask("n\n", higher, "jq", "1.8.2")[1], False)
    check("bare Enter (default N): abort", ask("\n", higher, "jq", "1.8.2")[1], False)
    check("answer yes: abort (only a single y counts)", ask("yes\n", higher, "jq", "1.8.2")[1], False)
    check("non-interactive (no answer): abort", ask("", higher, "jq", "1.8.2")[1], False)

    # -F / --force: skip the prompt, but still warn
    said, ret = ask("", higher, "jq", "1.8.2", True)
    check("--force: no prompt, continue directly", ret, True)
    check("--force: no prompt text", "[y/N]" not in said, True)
    check("--force: still warns", declared in said, True)

    # -s: no prompt, reject directly. The reason is printed by the caller's steplog.fail
    # (with plain -s fd points to /dev/null so nothing escapes; -sS keeps the error).
    inst.silent.set_silent(True)
    said, ret = ask("y\n", higher, "jq", "1.8.2")
    check("-s: prints nothing", said, "")
    check("-s: no prompt, reject directly (answer ignored)", ret, False)

    # -s + -F: force wins, still force installs
    said, ret = ask("", higher, "jq", "1.8.2", True)
    check("-s + --force: still force installs", ret, True)
    check("-s + --force: prints nothing either", said, "")

    # -sS: same as -s, only errors stay in output (decided by steplog; this function prints nothing)
    inst.silent.set_silent(True, show_error=True)
    said, ret = ask("", higher, "jq", "1.8.2")
    check("-sS: also no prompt, reject directly", ret, False)
    check("-sS: the function itself prints nothing", said, "")
    inst.silent.set_silent(False)


# min_client_version was removed together with the version reset: its only job
# was blocking old clients that did not understand `install: tree`, and those
# pre-4.5 clients can no longer read the new index anyway.
PYEOF
) || RC=$?

if [[ $RC -ne 0 ]]; then
    fail "version and warning python block exited abnormally"
fi
log_output "$OUTPUT"
PASSED=$((PASSED + $(count_lines "$OUTPUT" 'PASS: ')))
FAILED=$((FAILED + $(count_lines "$OUTPUT" 'FAIL: ')))

# -------------------- info output --------------------
section "info output"
RC=0
OUTPUT=$("$PYTHON" - "$REPO_DIR" <<'PYEOF'
import json
import sys

repo = sys.argv[1]
components = [line.split("#", 1)[0].strip()
              for line in open(f"{repo}/scripts/components.txt", encoding="utf-8")]
sys.path[:0] = [f"{repo}/{name}" for name in components if name]

import pkginfohelper as info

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


remote = {"aut": "A", "des": "D", "hom": "H", "lic": "L"}

with_field = info.info_fields("jq", remote, [], ["1.8.2"], "14.0")
without = info.info_fields("jq", remote, [], ["1.8.2"])

check("info_fields carries min_os", with_field.get("min_os"), "14.0")
check("min_os field is absent when not declared", "min_os" in without, False)

as_json = json.loads(info.info_as_json(with_field))
check("json has min_os", as_json.get("min_os"), "14.0")
check("json has no min_os when undeclared", "min_os" in json.loads(info.info_as_json(without)), False)

check("yaml has min_os", 'min_os: "14.0"' in info.info_as_yaml(with_field), True)
check("yaml has no min_os when undeclared", "min_os" in info.info_as_yaml(without), False)

check("toml has min_os", 'min_os = "14.0"' in info.info_as_toml(with_field), True)
check("toml has no min_os when undeclared", "min_os" in info.info_as_toml(without), False)

print(f"# summary {passed} {failed}")
PYEOF
) || RC=$?

if [[ $RC -ne 0 ]]; then
    fail "info output python block exited abnormally"
fi
log_output "$OUTPUT"
PASSED=$((PASSED + $(count_lines "$OUTPUT" 'PASS: ')))
FAILED=$((FAILED + $(count_lines "$OUTPUT" 'FAIL: ')))

# -------------------- backfill script write rules --------------------
section "Backfill write rules"
BACKFILL="$REPO_DIR/../infosource/scripts/backfill_min_os.py"
if [[ -f "$BACKFILL" ]]; then
    # Separate directory: WORK above is taken by the temporary HOME config, do not reuse it
    BACKFILL_WORK="$WORK/backfill"
    mkdir -p "$BACKFILL_WORK"

    printf 'sha256:"%s"\nurl: "u"\n' "$(printf 'a%.0s' {1..64})" > "$BACKFILL_WORK/_pkg@1.0"
    RC=0
    OUTPUT=$("$PYTHON" - "$BACKFILL" "$BACKFILL_WORK/_pkg@1.0" <<'PYEOF'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("bf", sys.argv[1])
bf = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bf)

path = sys.argv[2]
actions = (bf.write_field(path, "12.1", False),   # first time: append
           bf.write_field(path, "12.1", False),   # rerun: untouched
           bf.write_field(path, "13.0", False))   # changed value: replace in place
ok = actions == ("added", "unchanged", "updated")
print(("PASS: " if ok else "FAIL: ")
      + f"backfill is idempotent (added/unchanged/updated) -> {actions}")

text = open(path, encoding="utf-8").read()
good = text.endswith("\n") and text.count('min_os: "13.0"') == 1
print(("PASS: " if good else "FAIL: ") + "backfill ends with a newline and has exactly one min_os line")
PYEOF
) || RC=$?
    if [[ $RC -ne 0 ]]; then
        fail "backfill python block exited abnormally"
    fi
    log_output "$OUTPUT"
    PASSED=$((PASSED + $(count_lines "$OUTPUT" 'PASS: ')))
    FAILED=$((FAILED + $(count_lines "$OUTPUT" 'FAIL: ')))
else
    log "SKIP: $BACKFILL not found (infosource and MacWave are not siblings)"
fi

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ "$FAILED" -eq 0 ]] || exit 1
