#!/bin/bash

# flags_test.bash
# cli/flags.py has two halves, each tested on its own:
#
#   Decomposition (the parsing primitives): flag_name / tokens / short_cluster / remove_short --
#       silent, upgrader, latest and parse_flags all depend on their return shapes.
#   Registry: the full flag set for diagnostics, not a whitelist for validation. Validation
#       stays in each command's own whitelist, so the two lists must coexist -- those sections
#       make sure they do not drift apart.
#
# Why a dedicated test: flags.py is only reached on the "wrong command name" path, so it is
# not exercised normally. Missing a new flag does not crash -- it just drops the hint that
# should have been printed, and nobody notices. So compare item by item with the real
# whitelists.
#
# Fully offline; touches neither the network nor an installed MacWave.

# Language: wave switches to Chinese based on locale / system preferred language, so
# English assertions drift with the developer's system language (everything goes red on
# a Chinese Mac). Pin it to English here; uilang_test.bash explicitly sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

set -eEuo pipefail
set -x

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"

TEST_DIR="/tmp/sw_flags"
RESULTS="$TEST_DIR/results/flags.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WAVE_MARK=$'\360\237\214\212'

section "flags.py registry and decomposition rules match the contract"

# Compare item by item with the real whitelists. Python only reads source constants here,
# so no installed MacWave is needed.
rc=0
python3 - "$REPO_DIR" <<'PY' || rc=$?
import re, sys
from pathlib import Path

repo = Path(sys.argv[1])
components = [line.split("#", 1)[0].strip()
              for line in (repo / "scripts" / "components.txt").read_text().splitlines()]
sys.path[:0] = [str(repo / name) for name in components if name]
import flags

problems = []

def add(msg):
    problems.append(msg)

# 1) pkginstaller's three tables
src = (repo / "pkg" / "pkginstaller.py").read_text()
for name in ("ALLOWED_FLAGS", "UPGRADE_ONLY_FLAGS"):
    m = re.search(rf"^{name} = (\{{.*?\}})", src, re.S | re.M)
    if not m:
        add(f"pkginstaller.{name} not found")
        continue
    for flag in re.findall(r'"([^"]+)"', m.group(1)):
        if flag not in flags.ALL:
            add(f"{flag} in pkginstaller.{name} is not in flags.ALL")

m = re.search(r"^OTHER_COMMAND_FLAGS = (\{.*?\})", src, re.S | re.M)
if m:
    for flag in re.findall(r'^\s*"([^"]+)":', m.group(1), re.M):
        if flag not in flags.ALL:
            add(f"key {flag} in pkginstaller.OTHER_COMMAND_FLAGS is not in flags.ALL")

# 2) mirrorinfo's FLAGS
src = (repo / "lib" / "mirrorinfo.py").read_text()
m = re.search(r"^FLAGS = (\{.*?\}|\{.*?\})", src, re.S | re.M)
if m:
    for flag in re.findall(r'"([^"]+)"', m.group(1)):
        if flag not in flags.ALL:
            add(f"{flag} in mirrorinfo.FLAGS is not in flags.ALL")

# 3) Output format flags accepted by latest and info must not be conflated.
#    Conflating them makes `wave install jq --json` hint that --json also applies to latest,
#    while latest rejects --json -- pointing the user at a command that also fails.
for flag in ("--all", "-a"):
    if flag not in flags.ALL:
        add(f"{flag} accepted by latest is not in flags.ALL")
    if flag not in flags.COMMAND_FLAGS["latest"]:
        add(f"{flag} accepted by latest is not in flags.COMMAND_FLAGS['latest']")

for flag in ("--json", "--yaml", "--toml", "--raw"):
    if flag not in flags.ALL:
        add(f"{flag} accepted by info is not in flags.ALL")
    if flag not in flags.COMMAND_FLAGS["info"]:
        add(f"{flag} accepted by info is not in flags.COMMAND_FLAGS['info']")
    if flag in flags.COMMAND_FLAGS["latest"]:
        add(f"{flag} is recorded under latest, but latest does not accept it")

extra = flags.COMMAND_FLAGS["latest"] - {"--all", "-a"}
if extra:
    add(f"flags.COMMAND_FLAGS['latest'] has flags latest does not accept: {sorted(extra)}")

# 4) -a --all for upgrade / link / unlink, --no-link for install / uninstall
for flag in ("-a", "--all"):
    if flag not in flags.ALL:
        add(f"{flag} accepted by link-family commands is not in flags.ALL")
    # upgrade also accepts -a (batch upgrade); missing it makes the "-a used on the wrong
    # command" hint omit upgrade
    if flag not in flags.COMMAND_FLAGS["upgrade"]:
        add(f"{flag} accepted by upgrade is not in flags.COMMAND_FLAGS['upgrade']")
for flag in flags.NO_LINK:
    if flag not in flags.ALL:
        add(f"{flag} accepted by install / uninstall is not in flags.ALL")
# Aliases must point at one of our own: --unlink is the old spelling of --no-link, and
# losing the mapping means nobody recognizes it anymore
if flags.ALIASES.get("--unlink") != "--no-link":
    add("flags.ALIASES should map --unlink to --no-link")

# 5) The four handled before dispatch
for flag in ("-h", "--help", "-V", "--version"):
    if flag not in flags.EARLY:
        add(f"{flag} is not in flags.EARLY")

# The short form -x of --proxy is a global flag every command accepts
for flag in ("-x", "--proxy"):
    if flag not in flags.GLOBAL:
        add(f"{flag} is not in flags.GLOBAL (global flags must be accepted by every command)")
    if flag not in flags.ALL:
        add(f"{flag} is not in flags.ALL")
if "-x" not in flags.VALUE_FLAGS:
    add("-x is not in flags.VALUE_FLAGS (would be treated as a boolean flag, value becomes a package name)")

# 6) split() decomposition must match pkginstaller.parse_flags
cases = {
    "--name=value": ["--name"],
    "-abc": ["-a", "-b", "-c"],
    "-sX": ["-s", "-X"],
    "jq": [],
    "--skip-ssl": ["--skip-ssl"],
}
for token, want in cases.items():
    got = flags.split(token)
    if got != want:
        add(f"split({token!r}) = {got}, expected {want}")

# 7) Positive and negative cases for unknown_flags
if flags.unknown_flags(["jq", "--unkown-flag"]) != ["--unkown-flag"]:
    add("unknown_flags did not detect --unkown-flag")
if flags.unknown_flags(["jq", "-s", "--proxy", "http://x"]) != []:
    add("unknown_flags judged a valid flag illegal")
if flags.unknown_flags(["-sX"]) != []:
    add("unknown_flags judged the combined form -sX illegal")
if flags.unknown_flags(["-qz"]) != ["-q", "-z"]:
    add("unknown_flags did not split the combined form -qz")
if flags.unknown_flags(["jq", "-x", "http://127.0.0.1:8080"]) != []:
    add("unknown_flags judged the valid flag -x illegal")

# 8) Decomposition primitives. This section is for whoever "wants to optimize later":
#    the return shapes of these functions are depended on by silent.strip /
#    upgrader.split_input / latest.split_arguments / parse_flags in four places; changing
#    the shape would not make any end-to-end test red, it would only make a command
#    silently fail to recognize a flag.
if flags.flag_name("--max-time=1min") != "--max-time":
    add("flag_name did not normalize --max-time=1min")
if flags.flag_name("jq") != "jq":
    add("flag_name touched the package name")

if flags.tokens(["jq", "-sX", "--max-time=1min"]) != ["-s", "-X", "--max-time"]:
    add("tokens did not split the mixed form correctly")
if flags.tokens(["jq", "-", "--proxy", "x"]) != []:
    add("tokens did not stop at the standalone - (the --proxy after it belongs to the package name)")

# -x is the only short flag that takes a value: both spellings must consume the next
# word, and must not treat the URL as a flag
if flags.tokens(["jq", "-x", "http://127.0.0.1:8080", "--http2"],
                value_flags=flags.VALUE_FLAGS) != ["-x", "--http2"]:
    add("tokens did not skip the value of -x")
if flags.tokens(["jq", "-vx", "http://127.0.0.1:8080", "--http2"],
                value_flags=flags.VALUE_FLAGS) != ["-v", "-x", "--http2"]:
    add("tokens did not recognize -x at the end of a short cluster")
if flags.tokens(["jq", "-x=http://127.0.0.1:8080", "--http2"],
                value_flags=flags.VALUE_FLAGS) != ["-x", "--http2"]:
    add("tokens treated the value in -x=URL as a flag")
if not flags.takes_next_word("-x", flags.VALUE_FLAGS):
    add("takes_next_word(-x) should be True")
if flags.takes_next_word("-x=http://127.0.0.1:8080", flags.VALUE_FLAGS):
    add("takes_next_word should not treat -x=value as consuming the next word")
if flags.takes_next_word("--proxy=http://127.0.0.1:8080", flags.VALUE_FLAGS):
    add("takes_next_word should not treat --proxy=value as consuming the next word")

if flags.short_cluster("-sX") != "sX":
    add("short_cluster(-sX) is wrong")
if flags.short_cluster("--skip-ssl") is not None:
    add("short_cluster treated a long flag as a cluster")
if flags.short_cluster("jq") is not None:
    add("short_cluster treated a package name as a cluster")

# What the three return values mean, see flags.remove_short's documentation
if flags.remove_short("-s", "sS") != "":
    add("remove_short should return an empty string when it empties the whole cluster")
if flags.remove_short("-sX", "sS") != "-X":
    add("remove_short did not keep the remaining letters")
if flags.remove_short("-v", "sS") is not None:
    add("remove_short should return None when it changed nothing")
if flags.remove_short("--silent", "sS") is not None:
    add("remove_short should not touch long flags")
# -x takes a value: must not strip the s in -x=https://... as if it were -s
if flags.remove_short("-x=https://proxy.example:8443", "sS") is not None:
    add("remove_short stripped the s from the -x=URL value")
if flags.remove_short("-sx=https://proxy.example:8443", "sS") != "-x=https://proxy.example:8443":
    add("remove_short did not keep the full URL in -sx=URL")
if flags.short_cluster_head("-vx=https://proxy.example:8443") != "v":
    add("short_cluster_head did not cut at -x")

# 9) "Which commands can be silent" must be a single source of truth. The authority is
#    silent.SILENT_COMMANDS; the silent group in the registry only lets describe("-s") talk --
#    drifting apart is quiet: a new read-only command still accepts -s, or a new silent
#    command is missing from the hint.
import silent

owners = set(flags.owner_commands("-s"))
if owners != set(silent.SILENT_COMMANDS):
    add(f"-s command list differs from SILENT_COMMANDS: "
        f"registry={sorted(owners)} code={sorted(silent.SILENT_COMMANDS)}")

expected = "-s only applies to wave install, wave link, wave reinstall, wave relink, " \
           "wave selfupdate, wave uninstall, wave unlink, wave upgrade"
if flags.describe("-s") != expected:
    add(f"describe(-s) changed: {flags.describe('-s')!r}")
if flags.describe("-S") != expected.replace("-s only", "-S only", 1):
    add(f"describe(-S) does not follow -s: {flags.describe('-S')!r}")

# silent.strip must not treat -x=https://... as -s, nor alter the URL
strip_words = ["wave", "install", "jq", "-x=https://proxy.example:8443"]
kept_words, was_silent, _show = silent.strip(strip_words)
if was_silent or kept_words != strip_words:
    add(f"silent.strip damaged -x=URL: {kept_words!r} silent={was_silent}")

# Being in GLOBAL means "every command accepts it", which is what this hint denies
for flag in ("-s", "--silent", "-S", "--show-error"):
    if flag in flags.GLOBAL:
        add(f"{flag} is back in GLOBAL -- that means every command accepts it")
    if flag not in flags.ALL:
        add(f"{flag} is not in flags.ALL (would be treated as a nonexistent flag)")

# No read-only command may take -s
for read_only in ("list", "search", "info", "latest", "mirror", "linkquery"):
    if read_only in owners:
        add(f"{read_only} should not be in the -s command list (its purpose is to print)")

# 10) -y / --yes must really be accepted by the install commands.
#     Help says `-y, --yes`, while cli/common.parse() only reads it as assume_yes and does
#     not strip it from the command line -- if the whitelist misses it, the GUI (which
#     passes --yes on every install) cannot even get through the first install, and the
#     error is "illegal option".
import pkginstaller

for spelling in ("-y", "--yes"):
    try:
        pkginstaller.parse_flags(f"wave install jq {spelling}", "install")
    except SystemExit:
        add(f"install does not accept {spelling}, but --help says it works")
    try:
        pkginstaller.parse_flags(f"wave upgrade jq {spelling}", "upgrade")
    except SystemExit:
        add(f"upgrade does not accept {spelling}, but --help says it works")

# Also confirm the whitelist is not right by "accepting everything"
try:
    pkginstaller.parse_flags("wave install jq -s", "install")
    add("install now accepts -s -- the whitelist is too loose")
except SystemExit:
    pass

# 11) A unique-prefix long flag must be rejected with the full spelling shown.
#     `--pro` looks like an abbreviation of `--proxy`, but it is just an unknown flag; a
#     plain "unknown flag" makes the user think they misspelled it, when they actually
#     dropped a few letters. This path can only be reached through parse_flags, so assert
#     its return value directly (exit code is 1, text goes to stderr).
import contextlib
import io


def prefix_verdict(token):
    """Run parse_flags once and return the full text of stderr."""
    buffer = io.StringIO()
    try:
        with contextlib.redirect_stderr(buffer), contextlib.redirect_stdout(buffer):
            pkginstaller.parse_flags(f"wave install jq {token}", "install")
    except SystemExit as exit_request:
        if exit_request.code != 1:
            add(f"{token}: exit code should be 1, got {exit_request.code}")
    else:
        add(f"{token}: should be rejected, but was accepted")
    return buffer.getvalue()


ANSI = re.compile(chr(27) + r"\[[0-9;]*m")
text = ANSI.sub("", prefix_verdict("--pro"))  # color codes would cut the sentence apart
for needle in ("short prefix matching may cause ambiguity, please output the complete option",
               "You probably meant:",
               "--proxy"):
    if needle.lower() not in text.lower():
        add(f"--pro error is missing {needle!r}")
if "^" not in text:
    add("--pro error has no ^ pointer, so the user cannot see which part is wrong")

# Full spellings must of course work; `--ver` itself is a valid flag and must not be
# caught by its own prefix check
for spelling in ("--proxy=http://127.0.0.1:8080", "--ver=1.0",
                 "-x http://127.0.0.1:8080", "-x=http://127.0.0.1:8080"):
    try:
        pkginstaller.parse_flags(f"wave install jq {spelling}", "install")
    except SystemExit:
        add(f"{spelling} is a full spelling and should not be rejected")

# Short flags are not abbreviated: -p must not be hinted as a prefix of --proxy
short = ANSI.sub("", prefix_verdict("-p"))
if "You probably meant" in short:
    add("-p was treated as a prefix of --proxy; short flags do not participate in prefix matching")

if problems:
    for p in problems:
        print(f"FAIL {p}")
else:
    print(f"OK check passed (flags.ALL has {len(flags.ALL)} flags)")

# Without this line, every FAIL above is just printed: the shell would get rc=0 and the
# "flags.py matches the whitelist" assertion would never go red -- as good as untested.
sys.exit(1 if problems else 0)
PY

if [[ "$rc" -eq 0 ]]; then
    pass "flags.py registry and decomposition rules match the contract"
else
    fail "flags.py and the whitelists drifted apart, see each item above"
fi

section "Misnamed command and misplaced flags"

# Behaviour check: with a misnamed command, a bad flag must be reported; good flags must
# not be misreported. wave.py refuses to run inside a git checkout, so copy a run tree
# without .git first.
set +x
RUN_DIR=$(mktemp -d)
set -x
trap 'rm -rf "$RUN_DIR"' EXIT
# The install root is fixed at /opt/macwave; wave.py loads modules from this tree too.
set +x
RUN_ROOT="$RUN_DIR/root"
RUN_BASE="$(sandbox_prefix "$RUN_ROOT")"
set -x
WAVE_PY="$RUN_BASE/lib/wave.py"
copy_components "$RUN_BASE/"
# Having a state file prevents an early exit during check_environment.
mkdir -p "$RUN_BASE/var"
printf "MACWAVE_VERSION='4.99.0'\n" > "$RUN_BASE/var/config.sh"

# Must run inside RUN_DIR: configerror's "git checkout" detection runs `git rev-parse` and
# looks at the **current working directory**, not the script's directory. Running in the
# repo would be misjudged as a git clone.
set +x
WAVE_OUT=$(cd "$RUN_DIR" && MACWAVE_TEST="$RUN_ROOT" \
    python3 "$WAVE_PY" updat jq --unkown-flag 2>&1) || true
set -x
if [[ "$WAVE_OUT" == *"Unknown flag: --unkown-flag"* ]]; then
    pass "unknown command + bad flag -> both reported"
else
    fail "bad flag not reported for an unknown command (first 120 chars: ${WAVE_OUT:0:120})"
fi
if [[ "$WAVE_OUT" == *"Did you mean"* ]]; then
    pass "still gives a command name suggestion"
else
    fail "command name suggestion disappeared"
fi

# When a flag is spelled right but used on the wrong command, do not call it unknown --
# that sends people to check the spelling. In silent mode there is a single line, and that
# line must say which command it applies to.
set +x
MISPLACED=$(cd "$RUN_DIR" && MACWAVE_TEST="$RUN_ROOT" \
    python3 "$WAVE_PY" install jq -X -sS 2>&1) || true
set -x
if [[ "$MISPLACED" == *"-X only applies to wave upgrade"* ]]; then
    pass "silent + misplaced flag -> points at the right command"
else
    fail "silent -X hint did not say which command to use (output: ${MISPLACED:0:120})"
fi
if [[ "$MISPLACED" != *"unknown flag"* ]]; then
    pass "does not call -X an unknown flag"
else
    fail "-X was misreported as unknown flag, sending users to check the spelling"
fi

# A real typo still reports unknown; the two must not be conflated
set +x
TYPO=$(cd "$RUN_DIR" && MACWAVE_TEST="$RUN_ROOT" \
    python3 "$WAVE_PY" install jq -q -sS 2>&1) || true
set -x
if [[ "$TYPO" == *"unknown flag: -q"* ]]; then
    pass "a real typo still reports unknown"
else
    fail "typo did not report unknown (output: ${TYPO:0:120})"
fi

# curl's -s / -S / -sS: a single -s prints nothing (exit code is the only signal); adding
# -S keeps errors
set +x
MUTED=$(cd "$RUN_DIR" && MACWAVE_TEST="$RUN_ROOT" \
    python3 "$WAVE_PY" install jq -q -s 2>&1) || true
set -x
if [[ -z "$MUTED" ]]; then
    pass "-s alone: not a single byte of output"
else
    fail "-s alone still has output: ${MUTED:0:120}"
fi
MUTED_RC=0
(cd "$RUN_DIR" && MACWAVE_TEST="$RUN_ROOT" python3 "$WAVE_PY" install jq -q -s >/dev/null 2>&1) || MUTED_RC=$?
if [[ "$MUTED_RC" -ne 0 ]]; then
    pass "-s alone: failure is still expressed through the exit code"
else
    fail "-s alone failure should have a nonzero exit code"
fi
if [[ "$TYPO" != *"Fetching version info"* ]]; then
    pass "-sS keeps errors only, no progress noise"
else
    fail "-sS mixed in progress noise"
fi

# -sS output is for scripts and never carries the wave mark; plain mode must keep it
# (that one is for humans)
set +x
NOSUCH=$(cd "$RUN_DIR" && MACWAVE_TEST="$RUN_ROOT" \
    python3 "$WAVE_PY" uninstall no_such_pkg -sS 2>&1) || true
set -x
if [[ -n "$NOSUCH" && "$NOSUCH" != *"$WAVE_MARK"* ]]; then
    pass "-sS output has no wave mark"
else
    fail "-sS output still has the wave mark (actual: ${NOSUCH:0:120})"
fi
if [[ "$NOSUCH" == *"Error:"* ]]; then
    pass "-sS dropped the wave mark but kept the error text"
else
    fail "-sS lost the error text too (actual: ${NOSUCH:0:120})"
fi
set +x
PLAIN=$(cd "$RUN_DIR" && MACWAVE_TEST="$RUN_ROOT" \
    python3 "$WAVE_PY" uninstall no_such_pkg 2>&1) || true
set -x
if [[ "$PLAIN" == *"$WAVE_MARK"* ]]; then
    pass "non-silent still keeps the wave mark"
else
    fail "non-silent wave mark was wrongly removed (actual: ${PLAIN:0:120})"
fi

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
log "All flag tests passed"
