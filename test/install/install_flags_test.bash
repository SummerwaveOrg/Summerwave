#!/bin/bash

# install_flags_test.bash
# Division of labour between `--help` and `--print-usage`, plus the combination
# rules for --help.
#
# The two commands look alike but do different things:
#
#   --help          print usage and stop there (no install)
#   --print-usage   print usage and then continue (really install, or continue --dry-run)
#
# --help may only appear alone or together with --dry-run (print usage, then
# walk the flow). Combining it with other install options must error: `--help
# --ci` reads like "install with these options", but actually only prints help
# -- silently ignoring it is more likely to make people think it installed.
#
# A later section also tests the platform guard: only macOS and Linux are
# allowed; anything else reports the raw uname -s value and exits 2 (without
# even starting the install).
#
# Fully offline, isolated test root, using only --dry-run (or doing nothing).

# Pin the language so install.sh speaks English instead of following the
# developer locale; the language-specific sections set LANG explicitly.
set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# These cases use a fake mirror without latest.toml.sig, while signature
# verification is mandatory since 4.7 (install is refused without it). Real
# verification is covered by signature_test.bash; allow unsigned here.
export MACWAVE_ALLOW_UNSIGNED=1


TEST_DIR="/tmp/sw_install_flags_test"
RESULTS="$TEST_DIR/results/install_flags_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

# Literal byte sequences for characters the installer prints, kept as escapes so
# the test source stays plain ASCII and free of emoji.
WAVE_MARK="$(printf '\360\237\214\212')"
ESC_CHAR="$(printf '\033')"
BANNER_MARK="$(python3 -c 'print("\u2588\u2588\u2557", end="")')"
ZH_USAGE="$(python3 -c 'print("\u7528\u6cd5\uff1a", end="")')"
ZH_ZH_OUTPUT="$(python3 -c 'print("\u7528\u4e2d\u6587\u8f93\u51fa", end="")')"
ZH_INSTALL_LOC="$(python3 -c 'print("\u5b89\u88c5\u4f4d\u7f6e", end="")')"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
INSTALL_SH="$REPO_DIR/lib/install.sh"

if [[ ! -f "$INSTALL_SH" ]]; then
    log "FAIL: install.sh not found at $INSTALL_SH"
    exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

has() { case "$1" in (*"$2"*) return 0 ;; (*) return 1 ;; esac; }
hasnt() { case "$1" in (*"$2"*) return 1 ;; (*) return 0 ;; esac; }

count_wave_prefix() {
    printf '%s\n' "$1" | LC_ALL=C grep -c "^$WAVE_MARK" || true
}
count_ansi() {
    printf '%s\n' "$1" | grep -c "$ESC_CHAR" || true
}

# Version data must be readable: the installer fetches it before parsing
# arguments, and exits directly when it cannot read it, so even --help would
# never run. Point file:// at a minimal latest.toml: offline, and it does not
# go red when the live version changes.
SELFUPDATE_DIR="$WORK/selfupdate"
mkdir -p "$SELFUPDATE_DIR/macwavedata"
printf 'version = "9.9.9"\nrelease_date = "2026-01-01"\nbuild_number = "TEST"\nbranch = "9.9"\n' \
    > "$SELFUPDATE_DIR/macwavedata/latest.toml"

# run_install <test root name> [arguments...]: output in ${OUT}, rc in ${RC}.
run_install() {
    local root="$WORK/$1"; shift
    mkdir -p "$root"
    RC=0
    OUT=$(MACWAVE_TEST="$root" \
          SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
          /bin/bash "$INSTALL_SH" "$@" < /dev/null 2>&1) || RC=$?
}

section "--help alone: prints usage and stops"

run_install help-alone --help
if [[ "$RC" -eq 0 ]] && has "$OUT" "Usage:" && hasnt "$OUT" "Dry run"; then
    pass "--help: prints only usage, rc=0"
else
    fail "--help behaved wrongly (rc=${RC})"
fi

# Evidence of "no install": no install tree and no config written.
# Note MACWAVE_TEST's test root first creates an empty <root><HOME> directory
# (that is the isolation mechanism itself), so check install artifacts, not
# whether the directory is empty.
if [[ ! -e "$WORK/help-alone/base" ]] \
   && [[ -z "$(find "$WORK/help-alone" -name config.json 2>/dev/null)" ]]; then
    pass "--help: no install tree and no config written"
else
    fail "--help produced install artifacts"
fi

# --help must not touch the network: version requests come after argument
# parsing, so it must print usage even when the version source is unreachable.
# This is structural, not a coincidence -- the old order fetched the version
# before parsing arguments, so `--help` failed with "cannot read version" on an
# offline machine.
RC=0
OUT=$(MACWAVE_TEST="$WORK/help-offline" \
      SUMMERWAVE_RELEASE_DOMAIN="http://127.0.0.1:1" \
      /bin/bash "$INSTALL_SH" --help < /dev/null 2>&1) || RC=$?
if [[ "$RC" -eq 0 ]] && has "$OUT" "Usage:" && hasnt "$OUT" "Cannot read the latest version"; then
    pass "--help does not need the network: prints usage even when the version source is unreachable"
else
    fail "--help still depends on the version source (rc=${RC})"
fi

section "--help with presentation flags"

run_install help-zh --help --zh
if [[ "$RC" -eq 0 ]] && has "$OUT" "$ZH_USAGE"; then
    pass "--help --zh: Chinese usage"
else
    fail "--help --zh did not print Chinese (rc=${RC})"
fi

run_install help-raw --help --raw
# Note: the help body *mentions* the wave emoji (the --raw description), so only
# check whether a line starts with it.
if [[ "$RC" -eq 0 ]] && [[ "$(count_wave_prefix "$OUT")" -eq 0 ]] \
   && [[ "$(count_ansi "$OUT")" -eq 0 ]]; then
    pass "--help --raw: no wave prefix at line start, no ANSI"
else
    fail "--help --raw output is not clean"
fi

section "--help with --dry-run: usage first, then walk the flow"

run_install help-dry --help --dry-run
if hasnt "$OUT" "cannot be combined" && has "$OUT" "Usage:" && has "$OUT" "Dry run"; then
    pass "--help --dry-run: allowed, prints usage then does the dry run"
else
    fail "--help --dry-run was rejected or did not continue (rc=${RC})"
fi

section "--help with other options: must error"

run_install help-ci --help --ci
if [[ "$RC" -eq 1 ]] && has "$OUT" "cannot be combined with '--ci'"; then
    pass "--help --ci: errors and names --ci"
else
    fail "--help --ci did not error (rc=${RC})"
fi

run_install help-ci --help --ci
if [[ "$RC" -eq 1 ]] && has "$OUT" "cannot be combined with '--ci'"; then
    pass "--help --ci: errors and names the option"
else
    fail "--help --ci did not error (rc=${RC})"
fi

if has "$OUT" "--print-usage"; then
    pass "the error points to --print-usage as the way out"
else
    fail "the error does not mention --print-usage"
fi

section "--print-usage: print usage and continue"

run_install pu-dry --print-usage --dry-run
if [[ "$RC" -eq 0 ]] && has "$OUT" "Usage:" && has "$OUT" "Dry run"; then
    pass "--print-usage --dry-run: usage first, then the dry run"
else
    fail "--print-usage --dry-run behaved wrongly (rc=${RC})"
fi

run_install pu-zh-raw --print-usage --zh --raw --dry-run
if [[ "$RC" -eq 0 ]] && has "$OUT" "$ZH_USAGE" \
   && [[ "$(count_wave_prefix "$OUT")" -eq 0 ]] \
   && [[ "$(count_ansi "$OUT")" -eq 0 ]]; then
    pass "--print-usage also honours --zh and --raw"
else
    fail "--print-usage --zh --raw did not follow the rules (rc=${RC})"
fi

section "An unknown option still errors (regression)"

run_install unknown --bogus-flag
if [[ "$RC" -eq 1 ]] && has "$OUT" "unknown option"; then
    pass "an unknown option still errors"
else
    fail "an unknown option did not error (rc=${RC})"
fi

section "Platform guard: macOS and Linux are allowed"
#
# Both platforms share the same runtime layout (Shore/<name>/<version>/), so the
# installer continues on Linux too, only with install root
# /home/linuxwave/.linuxwave. A stub uname presents a Linux host.
#
# Deliberately do NOT set MACWAVE_TEST here -- that is the condition that
# bypasses the platform check.

STUB_BIN="$WORK/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/uname" <<'STUB'
#!/bin/sh
case "$1" in
    -s) echo Linux ;;
    *) exec /usr/bin/uname "$@" ;;
esac
STUB
chmod +x "$STUB_BIN/uname"

mklinux() {
    # mklinux [arguments...]: run once under a "Linux host", output in OUT, rc in RC.
    RC=0
    OUT=$(PATH="$STUB_BIN:$PATH" \
          SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
          /bin/bash "$INSTALL_SH" "$@" < /dev/null 2>&1) || RC=$?
}

mklinux --dry-run
if [[ "$RC" -eq 0 ]] && has "$OUT" "/home/linuxwave/.linuxwave"; then
    pass "Linux is allowed and the install root switches to /home/linuxwave/.linuxwave (rc=0)"
else
    fail "Linux was not allowed or the install root is wrong (rc=${RC}): $(printf '%s' "$OUT" | head -2)"
fi

if hasnt "$OUT" "/opt/macwave"; then
    pass "Linux output does not mention /opt/macwave"
else
    fail "Linux still reports /opt/macwave"
fi

mklinux --zh --dry-run
if [[ "$RC" -eq 0 ]] && has "$OUT" "$ZH_INSTALL_LOC"; then
    pass "Linux --zh: the prompt is Chinese"
else
    fail "Linux --zh did not print Chinese (rc=${RC})"
fi

mklinux --raw --dry-run
if [[ "$RC" -eq 0 ]] && [[ "$(count_wave_prefix "$OUT")" -eq 0 ]]; then
    pass "Linux --raw: no wave prefix at line start (same filter)"
else
    fail "Linux --raw output is not clean (rc=${RC})"
fi

mklinux --help
if [[ "$RC" -eq 0 ]] && has "$OUT" "Usage:"; then
    pass "Linux --help: prints usage normally, not blocked by the platform guard"
else
    fail "Linux --help was blocked (rc=${RC})"
fi

# A Linux host inside the sandbox is perfectly normal: once MACWAVE_TEST is set
# the guard lets it through.
RC=0
OUT=$(MACWAVE_TEST="$WORK/linux-sandbox" \
      SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
      PATH="$STUB_BIN:$PATH" \
      /bin/bash "$INSTALL_SH" --dry-run < /dev/null 2>&1) || RC=$?
if [[ "$RC" -eq 0 ]] && has "$OUT" "Dry run"; then
    pass "MACWAVE_TEST does not judge the platform (a Linux host inside the sandbox still runs)"
else
    fail "MACWAVE_TEST was blocked by the platform guard (rc=${RC})"
fi

section "Output language: auto-detected Chinese, overridden by --zh/--en"
#
# Auto-detection looks only at the environment: MACWAVE_LANG / LC_ALL /
# LC_MESSAGES / LANG; when none is set, macOS's preferred language. Tests always
# pass LANG explicitly, otherwise results drift with the developer's locale.
run_lang() {
    # run_lang <LANG value> [arguments...]: run once in a clean environment.
    local lang="$1"; shift
    RC=0
    OUT=$(env -u MACWAVE_LANG -u LC_ALL -u LC_MESSAGES LANG="$lang" \
          MACWAVE_TEST="$WORK/lang-$lang" \
          SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
          /bin/bash "$INSTALL_SH" "$@" < /dev/null 2>&1) || RC=$?
}

run_lang zh_CN.UTF-8 --help
if [[ "$RC" -eq 0 ]] && has "$OUT" "$ZH_ZH_OUTPUT"; then
    pass "LANG=zh_CN.UTF-8: automatically Chinese"
else
    fail "a Chinese locale did not switch to Chinese (rc=${RC})"
fi

run_lang en_US.UTF-8 --help
if [[ "$RC" -eq 0 ]] && hasnt "$OUT" "$ZH_ZH_OUTPUT"; then
    pass "LANG=en_US.UTF-8: stays English"
else
    fail "an English locale was switched to Chinese (rc=${RC})"
fi

# Non-UTF-8 Chinese locales such as LANG=zh_CN.eucCN would turn Chinese text
# into question marks, so give English instead.
run_lang zh_CN.eucCN --help
if [[ "$RC" -eq 0 ]] && hasnt "$OUT" "$ZH_ZH_OUTPUT"; then
    pass "a non-UTF-8 Chinese locale: falls back to English (avoid mojibake)"
else
    fail "a non-UTF-8 Chinese locale still gave Chinese (rc=${RC})"
fi

run_lang en_US.UTF-8 --zh --help
if [[ "$RC" -eq 0 ]] && has "$OUT" "$ZH_ZH_OUTPUT"; then
    pass "--zh overrides an English locale"
else
    fail "--zh did not override the English locale (rc=${RC})"
fi

run_lang zh_CN.UTF-8 --en --help
if [[ "$RC" -eq 0 ]] && hasnt "$OUT" "$ZH_ZH_OUTPUT"; then
    pass "--en overrides a Chinese locale"
else
    fail "--en did not override the Chinese locale (rc=${RC})"
fi

# MACWAVE_LANG is supplied by the caller (CI / user) and has the highest priority.
RC=0
OUT=$(env -u LC_ALL -u LC_MESSAGES LANG=en_US.UTF-8 MACWAVE_LANG=zh \
      MACWAVE_TEST="$WORK/lang-env" \
      SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
      /bin/bash "$INSTALL_SH" --help < /dev/null 2>&1) || RC=$?
if [[ "$RC" -eq 0 ]] && has "$OUT" "$ZH_ZH_OUTPUT"; then
    pass "MACWAVE_LANG=zh overrides LANG=en_US.UTF-8"
else
    fail "MACWAVE_LANG did not override LANG (rc=${RC})"
fi

section "Platform detection: kernel only"
#
# iOS / iPadOS / Android / ChromeOS are not recognised individually -- whether
# they can install is up to the user (see config/platforminfo.py header). This
# pins three things: Darwin is allowed, Linux is allowed with the install root
# switched to /home/linuxwave/.linuxwave, and anything else reports the raw
# uname -s value.
write_uname() {
    # write_uname <sys> [machine]: -m must be fakeable too, or the
    # per-architecture floor cannot be tested.
    printf '#!/bin/sh
case "$1" in
  -s) echo %s ;;
  -m) echo %s ;;
  *) exec /usr/bin/uname "$@" ;;
esac
' \
        "$1" "${2:-$(/usr/bin/uname -m)}" > "$STUB_BIN/uname"
    chmod +x "$STUB_BIN/uname"
}
write_sw_vers() {
    # write_sw_vers <productName> [productVersion]; default to a new-enough version.
    printf '#!/bin/sh\ncase "$1" in\n  -productName) echo "%s" ;;\n  -productVersion) echo "%s" ;;\n  *) exit 1 ;;\nesac\n' \
        "$1" "${2:-15.5}" > "$STUB_BIN/sw_vers"
    chmod +x "$STUB_BIN/sw_vers"
}
run_bare() {
    # run_bare [arguments...]: do not set MACWAVE_TEST, so platform detection really runs.
    RC=0
    OUT=$(PATH="$STUB_BIN:$PATH" MACWAVE_SW_VERS="$STUB_BIN/sw_vers" \
          SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
          /bin/bash "$INSTALL_SH" "$@" < /dev/null 2>&1) || RC=$?
}

write_uname Darwin
write_sw_vers macOS
run_bare --dry-run
if [[ "$RC" -eq 0 ]] && has "$OUT" "Dry run"; then
    pass "Darwin: allowed"
else
    fail "a normal macOS was wrongly blocked by the platform guard (rc=${RC})"
fi

section "macOS version floor: per architecture"
#
# Public promise: Apple Silicon needs Sequoia 15, Intel needs Ventura 13.
# Why different: any Apple Silicon Mac can run 15 (the floor only excludes
# people who can upgrade but have not); Intel is 13 because 54 amd64 records in
# the index declare min_os >= 13, and staying at 12 would mean "it installs but
# the commonly used ones (fzf/gh/yq/age/shfmt) do not".
#
# One table used in two places: install.sh (the tree does not exist yet, so
# Python constants cannot be imported) and config/platforminfo.py's
# MIN_SUPPORTED_OS (client and build side). This checks both agree.

ARM64_FLOOR="$(sed -n 's/^MW_MIN_MACOS_ARM64="\(.*\)"$/\1/p' "$INSTALL_SH" | head -1)"
X86_FLOOR="$(sed -n 's/^MW_MIN_MACOS_X86_64="\(.*\)"$/\1/p' "$INSTALL_SH" | head -1)"
PLATFORM_FLOORS="$("${PYTHON:-python3}" - "$REPO_DIR" <<'PYEOF'
import sys
sys.path.insert(0, f"{sys.argv[1]}/config")
import platforminfo
arm = platforminfo.MIN_SUPPORTED_OS["arm64"]
x86 = platforminfo.MIN_SUPPORTED_OS["amd64"]
print(f"{arm[0]}.{arm[1]} {x86[0]}.{x86[1]}")
PYEOF
)"
if [[ "$ARM64_FLOOR $X86_FLOOR" == "$PLATFORM_FLOORS" ]]; then
    pass "install.sh's floor table matches platforminfo.MIN_SUPPORTED_OS (${PLATFORM_FLOORS})"
else
    fail "the floor table drifted: install.sh is '${ARM64_FLOOR} ${X86_FLOOR}', platforminfo is '${PLATFORM_FLOORS}'"
fi

write_uname Darwin arm64
for old_version in 10.13.6 10.15.7 12.0 14.6.1; do
    write_sw_vers macOS "$old_version"
    run_bare --dry-run
    if [[ "$RC" -eq 2 ]] && has "$OUT" "$old_version" && has "$OUT" "15.0" && has "$OUT" "Sequoia"; then
        pass "arm64 + macOS ${old_version}: refused, and explains Apple Silicon needs 15"
    else
        fail "arm64 + macOS ${old_version} was not refused (rc=${RC})"
    fi
done

for ok_version in 15.0 15.5 26.0; do
    write_sw_vers macOS "$ok_version"
    run_bare --dry-run
    if [[ "$RC" -eq 0 ]] && has "$OUT" "Dry run" && hasnt "$OUT" "too old"; then
        pass "arm64 + macOS ${ok_version}: allowed"
    else
        fail "arm64 + macOS ${ok_version} was wrongly blocked (rc=${RC})"
    fi
done

write_uname Darwin x86_64
for old_version in 10.13.6 11.7 12.0 12.7.6; do
    write_sw_vers macOS "$old_version"
    run_bare --dry-run
    if [[ "$RC" -eq 2 ]] && has "$OUT" "$old_version" && has "$OUT" "13.0" && has "$OUT" "Ventura"; then
        pass "Intel + macOS ${old_version}: refused, and explains Intel needs 13"
    else
        fail "Intel + macOS ${old_version} was not refused (rc=${RC})"
    fi
done

for ok_version in 13.0 13.6.9 14.4 26.0; do
    write_sw_vers macOS "$ok_version"
    run_bare --dry-run
    if [[ "$RC" -eq 0 ]] && has "$OUT" "Dry run" && hasnt "$OUT" "too old"; then
        pass "Intel + macOS ${ok_version}: allowed"
    else
        fail "Intel + macOS ${ok_version} was wrongly blocked (rc=${RC})"
    fi
done

# When the version cannot be read, do not judge: allow rather than block a
# normal machine just because information is missing.
printf '#!/bin/sh\ncase "$1" in\n  -productName) echo "macOS" ;;\n  *) exit 1 ;;\nesac\n' \
    > "$STUB_BIN/sw_vers"
chmod +x "$STUB_BIN/sw_vers"
run_bare --dry-run
if [[ "$RC" -eq 0 ]] && hasnt "$OUT" "too old"; then
    pass "unreadable macOS version: do not judge, allow"
else
    fail "the machine was blocked when the version was unreadable (rc=${RC})"
fi
write_sw_vers macOS

section "Unknown platform handling"

write_uname FreeBSD
run_bare --dry-run
if [[ "$RC" -eq 2 ]] && has "$OUT" "not recognised" && has "$OUT" "FreeBSD"; then
    pass "unknown platform: reports the raw uname -s value and refuses (rc=2)"
else
    fail "the unknown-platform message is wrong (rc=${RC})"
fi

# Unknown platforms must not guess the install root either: MACWAVE_TEST lets
# the platform guard through, but the install-root step still errors (the old
# behaviour fell through to /opt/macwave for anything not Linux).
RC=0
OUT=$(PATH="$STUB_BIN:$PATH" MACWAVE_TEST="$WORK/unknown-root" \
      SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
      /bin/bash "$INSTALL_SH" --dry-run < /dev/null 2>&1) || RC=$?
if [[ "$RC" -eq 2 ]] && has "$OUT" "not recognised"; then
    pass "unknown platform + MACWAVE_TEST: errors before choosing the install root, does not guess /opt/macwave"
else
    fail "unknown platform + MACWAVE_TEST did not error (rc=${RC}): $OUT"
fi

# uninstall.sh follows the same rule: unknown platform errors with exit 2 and
# deletes nothing.
RC=0
OUT=$(PATH="$STUB_BIN:$PATH" MACWAVE_TEST="$WORK/unknown-uninstall" \
      /bin/bash "$REPO_DIR/lib/uninstall.sh" --force < /dev/null 2>&1) || RC=$?
if [[ "$RC" -eq 2 ]] && has "$OUT" "not recognised"; then
    pass "uninstall.sh: unknown platform errors with exit 2, does not guess the install root"
else
    fail "uninstall.sh unknown-platform behaviour is wrong (rc=${RC}): $OUT"
fi

write_uname "$(uname -s)"
if [[ "$(uname -s)" == "Darwin" ]]; then
    run_install darwin-host --dry-run
    if [[ "$RC" -eq 0 ]] && hasnt "$OUT" "LinuxWave"; then
        pass "macOS host: no LinuxWave prompt"
    else
        fail "a macOS host wrongly reported LinuxWave (rc=${RC})"
    fi
fi

section "--verbose: details added, decoration removed"
#
# The default output is "one line per step"; details (actual commands, per-file
# conclusions, notes for other users) belong to --verbose. Pin both sides.
run_install v-default --dry-run
if hasnt "$OUT" "mkdir -p" && has "$OUT" "$BANNER_MARK"; then
    pass "default: no command list, banner kept"
else
    fail "default output is no longer 'one line per step' (rc=${RC})"
fi

run_install v-verbose --dry-run --verbose
if has "$OUT" "mkdir -p" && hasnt "$OUT" "$BANNER_MARK" && hasnt "$OUT" "The tide rises"; then
    pass "--verbose: command list added, banner and poem removed"
else
    fail "--verbose layering is wrong (rc=${RC})"
fi

run_install v-verbose-raw --dry-run --verbose --raw
if [[ "$(count_wave_prefix "$OUT")" -eq 0 ]] && has "$OUT" "mkdir -p"; then
    pass "--verbose --raw: same rule as --raw (no wave prefix at line start), details still present"
else
    fail "--verbose --raw combination is wrong (rc=${RC})"
fi

section "Shared account attributes (Linux)"
#
# The linuxwave account is not for humans to log in: it only owns a shared
# tree. The old installer created it with `useradd -m -s /bin/bash`, making it
# a valid login identity whose ID range landed at 1001 (the human range). Both
# must now be corrected at install time -- including for an existing account,
# and the dry run must show what will change.
#
# Stub getent/id to present an "old install" account (uid=1001, shell=/bin/bash),
# then run --dry-run and assert the plan mentions both nologin and a range move.

ACCOUNT_BIN="$WORK/account-bin"
mkdir -p "$ACCOUNT_BIN"
# Earlier cases changed $STUB_BIN/uname to another host; provide a Linux one
# here at the front of PATH (otherwise macOS would still be seen).
cat > "$ACCOUNT_BIN/uname" <<'STUB'
#!/bin/sh
case "$1" in
    -s) echo Linux ;;
    *) exec /usr/bin/uname "$@" ;;
esac
STUB
cat > "$ACCOUNT_BIN/getent" <<'STUB'
#!/bin/sh
# Answer only for linuxwave; anything else is "not taken", so 999 is chosen first
# in the system range.
case "$1 $2" in
    "passwd linuxwave") echo 'linuxwave:x:1001:1001::/home/linuxwave:/bin/bash' ;;
    passwd\ 1001|group\ 1001) echo 'linuxwave:x:1001:' ;;
    passwd\ *) exit 2 ;;
    group\ *)  exit 2 ;;
    *) exit 2 ;;
esac
STUB
cat > "$ACCOUNT_BIN/id" <<'STUB'
#!/bin/sh
case "$1" in
    -u) echo 1000 ;;
    linuxwave) echo 'uid=1001(linuxwave) gid=1001(linuxwave) groups=1001(linuxwave)' ;;
    *) exec /usr/bin/id "$@" 2>/dev/null || echo 'uid=1000' ;;
esac
STUB
chmod +x "$ACCOUNT_BIN/uname" "$ACCOUNT_BIN/getent" "$ACCOUNT_BIN/id"

RC=0
OUT=$(PATH="$ACCOUNT_BIN:$STUB_BIN:$PATH" \
      SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
      /bin/bash "$INSTALL_SH" --dry-run < /dev/null 2>&1) || RC=$?

if [[ "$RC" -eq 0 ]] && has "$OUT" "nologin"; then
    pass "old account (login shell): the dry run says the shell will become nologin"
else
    fail "the dry run did not mention changing the shell to nologin (rc=${RC}): $(printf '%s' "$OUT" | head -3)"
fi

# The exact new ID cannot be hardcoded: linux_id_taken also scans the real
# /etc/passwd and /etc/group besides asking getent (the only truth about
# whether the machine really has that ID), so on a Linux runner 999 is often
# taken and another ID is chosen. Only assert "moves away from 1001 into the
# system range (<1000)".
NEW_ID=$(printf '%s' "$OUT" | sed -n 's/.*into the system range (UID \([0-9]*\)).*/\1/p' | head -n 1)
if has "$OUT" "1001" && [[ -n "$NEW_ID" && "$NEW_ID" -lt 1000 && "$NEW_ID" != "1001" ]]; then
    pass "old account (UID 1001): the dry run says it moves into the system range (1001 -> ${NEW_ID})"
else
    fail "the dry run did not mention the ID range move (1001 -> system range), actual: ${NEW_ID:-(not found)}"
fi

section "The template must refuse politely instead of failing on an unbound variable"
#
# This lib/install.sh in the repo is a template: it has no embedded file list.
# Under `set -u` it used to hit an unbound variable at `case "$MACWAVE_VERSION"`
# -- the message was replaced by a bash internal error, so nobody could tell
# this was "downloaded the wrong file".
RC=0
OUT=$(MACWAVE_TEST="$WORK/template" \
      SUMMERWAVE_RELEASE_DOMAIN="file://$SELFUPDATE_DIR" \
      /bin/bash "$INSTALL_SH" --ci < /dev/null 2>&1) || RC=$?
if [[ "$RC" -eq 1 ]] && has "$OUT" "carries no file list" && hasnt "$OUT" "unbound variable"; then
    pass "template + --ci: refuses explicitly (carries no file list), not an unbound variable"
else
    fail "the template + --ci refusal path is wrong (rc=${RC})"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "All install flag tests passed"
    exit 0
fi
exit 1
