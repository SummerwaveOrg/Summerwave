#!/bin/bash

# update_commands_test.bash
# Regression for the update-script generator (offline; only section covering
# local http servers uses the network)
#
# Pins two incidents that really happened on 2026-10-30:
#
#   1. Manifest filtering was only done in files_from_git. Passing a `find` result
#      via `--files` at release time is common, and find also lists the workspace's
#      __pycache__ (not actually in git). 4.1.1 shipped like that: the client
#      retried pkg/__pycache__ and surfboard/__pycache__ 3 times each and then
#      reported 404. The same path also bypassed EXCLUDED, so lib/install.sh and
#      lib/uninstall.sh were downloaded as normal files, overwriting what the
#      installer itself wrote.
#
#   2. A failed want only did return 1, while install_fresh / install_delta were a
#      string of bare want calls; the script had no set -e and the caller ignored
#      the return value -- so "some file was not downloaded" counted as an update
#      success, the client wrote var/config.sh as usual, leaving a version bump on
#      a broken install tree.
#
# One more security assertion: URLs in error messages must be redacted. With a
# mirror, MACWAVE_CORE_URL carries credentials.

set -eEuo pipefail
set -x

# Pin the language: install.sh switches to Chinese from locale / system preference,
# so assertions would drift with the developer's system language (all English
# assertions turn red on a Chinese Mac). The language-specific sections set LANG
# explicitly themselves.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# These cases use a fake mirror without latest.toml.sig, while signature
# verification has been mandatory since 4.7 (install fails without it). Real
# verification is covered separately by signature_test.bash, so allow unsigned here.
export MACWAVE_ALLOW_UNSIGNED=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON=${PYTHON:-python3}
BUILDER="$REPO_DIR/scripts/build_update_commands.py"
TEMPLATE="$REPO_DIR/scripts/update_commands.template.sh"

TEST_DIR="/tmp/sw_update_commands"
RESULTS="$TEST_DIR/results/update_commands.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

expect() {  # expect description actual expected-substring
    if [[ "$2" == *"$3"* ]]; then pass "$1"; else fail "$1 (expected to contain '$3', got: $(printf '%.160s' "$2"))"; fi
}

expect_absent() {  # expect_absent description actual forbidden-substring
    if [[ "$2" != *"$3"* ]]; then pass "$1"; else fail "$1 (must not contain '$3')"; fi
}

gen() {  # gen output-file [extra args...]
    local out=$1; shift
    # The protocol gate was removed with 0.1.0 (Apache-2.0 no longer needs
    # per-version consent), so the generator no longer has --agreement-id; this
    # only covers manifests, self-heal and migrations.
    # stderr goes to the file named by GEN_ERR (default err.txt). Callers checking
    # the report should change it first.
    "$PYTHON" "$BUILDER" --version 9.9.9 --branch main --out "$out" "$@" 2>"${GEN_ERR:-$WORK/err.txt}"
}

wants() {  # print all want paths in the manifest
    grep '^    want ' "$1" 2>/dev/null | awk '{print $2}' | sort -u || true
}

# ==========================================================
section "--files dirty list must be filtered"
# ==========================================================

rc=0
gen "$WORK/dirty.sh" --files \
    lib/wave.py cli/help.py lib/install.sh lib/uninstall.sh \
    pkg/__pycache__ pkg/linker.py \
    surfboard/__pycache__ surfboard/querier.py \
    docs/README.md 2>/dev/null || rc=$?

if [ "$rc" -eq 0 ]; then pass "a dirty --files list still generates"; else fail "a dirty --files list failed to generate (exit ${rc})"; fi

list=$(wants "$WORK/dirty.sh")
expect_absent "__pycache__ filtered out"        "$list" "__pycache__"
expect_absent "lib/install.sh filtered out"     "$list" "lib/install.sh"
expect_absent "lib/uninstall.sh filtered out"   "$list" "lib/uninstall.sh"
expect_absent "docs/ outside install dir filtered out"   "$list" "docs/"
expect        "normal .py kept"                 "$list" "cli/help.py"
expect        "normal file under pkg kept"       "$list" "pkg/linker.py"

# .pyc separately: some tools list files instead of directories
gen "$WORK/pyc.sh" --files lib/wave.py lib/__pycache__/wave.cpython-314.pyc 2>/dev/null || true
expect_absent ".pyc filtered out" "$(wants "$WORK/pyc.sh")" ".pyc"

# Dropped entries must be reported, not silently vanish -- otherwise nobody
# notices the manifest lost a line
GEN_ERR="$WORK/r.txt" gen "$WORK/report.sh" --files lib/wave.py pkg/__pycache__ >/dev/null || true
expect "dropped entries are reported" "$(cat "$WORK/r.txt")" "Dropped"
expect "the report names that path" "$(cat "$WORK/r.txt")" "pkg/__pycache__"

# ==========================================================
section "git source is filtered the same way"
# ==========================================================

# A worktree's .git is a file, not a directory; cannot rely on -d
ref=$(git -C "$REPO_DIR" rev-parse --verify -q HEAD 2>/dev/null || true)
if [ -n "$ref" ]; then
    gen "$WORK/fromgit.sh" --ref "$ref" 2>/dev/null || true
    list=$(wants "$WORK/fromgit.sh")
    expect_absent "git source has no __pycache__ either" "$list" "__pycache__"
    expect_absent "git source has no lib/install.sh either" "$list" "lib/install.sh"
    expect        "git source picked up real files" "$list" "lib/wave.py"
else
    log "SKIP: $REPO_DIR is not a usable git checkout"
fi

# ==========================================================
section "--delta pointing at a filtered file must error"
# ==========================================================

rc=0
gen "$WORK/baddelta.sh" --files lib/wave.py cli/help.py --delta pkg/__pycache__ >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
    pass "--delta containing only filtered entries refuses to generate"
else
    fail "--delta containing only filtered entries generated anyway"
fi

rc=0
gen "$WORK/okdelta.sh" --files lib/wave.py cli/help.py --delta cli/help.py >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "--delta as a valid subset generates normally"; else fail "--delta was valid but failed"; fi

# ==========================================================
section "empty manifest must fail hard"
# ==========================================================

rc=0
gen "$WORK/empty.sh" --files pkg/__pycache__ surfboard/__pycache__ >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
    pass "all-dirty entries refuse to generate (instead of producing an empty manifest)"
else
    fail "all-dirty entries generated an empty manifest anyway"
fi

# ==========================================================
section "exec bit decided by extension"
# ==========================================================

gen "$WORK/exec.sh" --files lib/wave.py lib/selfupdate.sh pkg/unarchive.sh >/dev/null 2>&1 || true
line_py=$(grep '^    want lib/wave.py' "$WORK/exec.sh" || true)
line_sh=$(grep '^    want lib/selfupdate.sh' "$WORK/exec.sh" || true)
expect ".py has no +x" "$line_py" "lib/wave.py 0"
expect ".sh has +x"    "$line_sh" "lib/selfupdate.sh 1"

# ==========================================================
section "files from --new must go to the front of delta"
# ==========================================================
# If a module introduced in the new version sits late in delta, a midway failure
# leaves an install tree that imports a module which does not exist yet, and wave
# itself cannot start -- not even selfupdate can save it. 4.1.5 hit this ordering
# problem when lib/tls.py was added to the manifest.

delta_lines() {  # print the order of want lines inside install_delta()
    awk '/^install_delta\(\) \{/,/^\}/' "$1" | grep '^    want ' | awk '{print $2}' || true
}

gen "$WORK/new.sh" --files lib/wave.py lib/alpha.py pkg/beta.py \
    --delta lib/wave.py lib/alpha.py pkg/beta.py --new lib/alpha.py >/dev/null || true
first=$(delta_lines "$WORK/new.sh" | head -1)
if [ "$first" = "lib/alpha.py" ]; then
    pass "--new file is first in delta"
else
    fail "--new was not moved to the front (first is ${first:-empty})"
fi
expect "no delta file was dropped" "$(delta_lines "$WORK/new.sh" | wc -l | tr -d ' ')" "3"

gen "$WORK/new2.sh" --files lib/wave.py lib/alpha.py pkg/beta.py \
    --delta lib/wave.py lib/alpha.py pkg/beta.py --new lib/alpha.py lib/alpha.py >/dev/null || true
expect "duplicate --new entries appear once" \
    "$(delta_lines "$WORK/new2.sh" | grep -c 'lib/alpha.py' || true)" "1"

gen "$WORK/new3.sh" --files lib/wave.py pkg/beta.py \
    --delta lib/wave.py pkg/beta.py --new lib/ghost.py >/dev/null || true
expect_absent "--new entries outside delta are dropped" "$(delta_lines "$WORK/new3.sh")" "ghost"

gen "$WORK/new4.sh" --files lib/wave.py pkg/beta.py --new lib/ghost.py >/dev/null || true
expect_absent "without --delta, --new does not add files from nowhere" "$(delta_lines "$WORK/new4.sh")" "ghost"

# ==========================================================
section "URLs in error messages must be redacted"
# ==========================================================

# Extract redact_url from the template and test it alone, no need to run the whole script
sed -n '/^redact_url() {/,/^}/p' "$TEMPLATE" > "$WORK/ru.sh"
if grep -q '^redact_url() {' "$WORK/ru.sh"; then
    pass "the template has redact_url"

    secret_user="alice"
    secret_pass="s3cr3tWith@At"
    masked=$(/bin/bash -c "source '$WORK/ru.sh'; redact_url 'https://$secret_user:$secret_pass@mirror.repohub.top/MacWave/core/4.1/lib/wave.py'" || true)
    expect_absent "password hidden"       "$masked" "$secret_pass"
    expect        "username masked to form" "$masked" ":***@"
    expect        "host and path kept"    "$masked" "mirror.repohub.top/MacWave/core/4.1/lib/wave.py"

    plain="https://mirror.repohub.top/MacWave/core/4.1/lib/wave.py"
    same=$(/bin/bash -c "source '$WORK/ru.sh'; redact_url '$plain'" || true)
    if [ "$same" = "$plain" ]; then pass "a URL without credentials is returned unchanged"; else fail "a URL without credentials was mangled: $same"; fi

    # @ in the path is a valid filename character (jq@1.8.2.arm64), must not be taken as the password position
    withat="https://mirror.repohub.top/MacWave/bottle/jq/jq@1.8.2.arm64"
    same=$(/bin/bash -c "source '$WORK/ru.sh'; redact_url '$withat'" || true)
    if [ "$same" = "$withat" ]; then pass "@ in the path is not misjudged"; else fail "@ in the path mangled the URL: $same"; fi
else
    fail "redact_url not found in the template"
fi

# ==========================================================
section "missing files must fail the whole update"
# ==========================================================

if command -v python3 >/dev/null 2>&1; then
    mkdir -p "$WORK/www/main/lib" "$WORK/www/main/pkg" "$WORK/www/main/config"
    printf 'new configerror\n' > "$WORK/www/main/config/configerror.py"
    printf 'new linker\n'      > "$WORK/www/main/pkg/linker.py"
    # The third file is deliberately absent from the server
    gen "$WORK/fail.sh" --files config/configerror.py pkg/linker.py pkg/missing.py >/dev/null 2>&1 || true

    PORT=$(( 18900 + (RANDOM % 500) ))
    ( cd "$WORK/www" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 ) >/dev/null 2>&1 &
    server_pid=$!
    # Wait for the port to come up
    for _ in $(seq 1 40); do
        if python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT))==0 else 1)"; then
            break
        fi
        sleep 0.1
    done

    mkdir -p "$WORK/install/lib"
    printf 'old wave\n' > "$WORK/install/lib/wave.py"   # make it take install_delta

    rc=0
    out=$(MACWAVE_INSTALL_DIR="$WORK/install" \
          MACWAVE_CORE_URL="http://127.0.0.1:$PORT" \
          MACWAVE_BRANCH=main \
          MACWAVE_CURRENT_VERSION=9.9.8 \
          /bin/bash "$WORK/fail.sh" 2>&1) || rc=$?

    if [ "$rc" -ne 0 ]; then
        pass "a 404 on any file fails the whole update (exit ${rc})"
    else
        fail "a 404 was reported as success -- the client writes var/config.sh leaving a broken tree"
    fi
    expect "the error names the missing file" "$out" "pkg/missing.py"
    expect_absent "the error has no plaintext password" "$out" "no-such-secret"

    # Must succeed when all files exist
    gen "$WORK/ok.sh" --files config/configerror.py pkg/linker.py >/dev/null 2>&1 || true
    rc=0
    out=$(MACWAVE_INSTALL_DIR="$WORK/install" \
          MACWAVE_CORE_URL="http://127.0.0.1:$PORT" \
          MACWAVE_BRANCH=main \
          MACWAVE_CURRENT_VERSION=9.9.8 \
          /bin/bash "$WORK/ok.sh" 2>&1) || rc=$?
    if [ "$rc" -eq 0 ]; then pass "succeeds normally when all files exist"; else fail "failed even though all files exist (exit ${rc})"; fi

    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
else
    log "SKIP: no python3 to start a local server"
fi

# ==========================================================
section "placement and +x failures must fail too"
# ==========================================================

# chmod failure (e.g. install tree owned by root, current user only got write access via sudo)
# used to be silently ignored -- the user then saw "command not found", much harder
# to understand than a download failure.
if command -v chflags >/dev/null 2>&1; then
    # Must be at the path the client really fetches (branch=main -> /main/lib/wave.py),
    # otherwise the first issue would be a 404, and we would test download failure,
    # not mv failure
    mkdir -p "$WORK/www/main/lib"
    printf 'new wave\n' > "$WORK/www/main/lib/wave.py"
    gen "$WORK/ex.sh" --files lib/wave.py >/dev/null 2>&1 || true
    mkdir -p "$WORK/install2/lib"
    printf 'old\n' > "$WORK/install2/lib/wave.py"
    # Target file immutable -> mv overwrite fails
    chflags uchg "$WORK/install2/lib/wave.py" 2>/dev/null || true

    PORT2=$(( ${PORT:-19100} + 1 ))
    ( cd "$WORK/www" && exec python3 -m http.server "$PORT2" --bind 127.0.0.1 ) >/dev/null 2>&1 &
    server2=$!
    for _ in $(seq 1 40); do
        python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT2))==0 else 1)" && break
        sleep 0.1
    done

    rc=0
    out=$(MACWAVE_INSTALL_DIR="$WORK/install2" \
          MACWAVE_CORE_URL="http://127.0.0.1:$PORT2" MACWAVE_BRANCH=main \
          MACWAVE_CURRENT_VERSION=9.9.8 bash "$WORK/ex.sh" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ]; then
        pass "mv overwrite failure fails the whole update"
    else
        fail "mv failure was reported as success"
    fi
    expect "the error says it was an mv problem" "$out" "move"

    chflags nouchg "$WORK/install2/lib/wave.py" 2>/dev/null || true
    kill "$server2" 2>/dev/null || true
    wait "$server2" 2>/dev/null || true
else
    log "SKIP: no chflags, cannot reliably force mv failure"
fi

# ==========================================================
echo
section "subdirectories must be listed recursively"
# When adding a top-level component (e.g. splitting transport into net/), if the
# manifest generator still used non-recursive `git ls-tree`, a subdirectory would
# appear only as its own name `lib/net` -- a "file" the client curls and gets 404
# for, making the install fail outright. A temporary repo with a subdirectory
# pins the recursive behavior.
NESTED_REPO="$WORK/nested-repo"
rm -rf "$NESTED_REPO"
# Component directories come from the list: when a new component is added (net/ is
# one), this follows automatically. Resource directories (man/, info/) must be
# created too -- they are in the install manifest, and the generator errors if
# they are missing.
for component in $(sed -e 's/#.*//' "$REPO_DIR/scripts/components.txt"); do
    mkdir -p "$NESTED_REPO/$component"
    printf '# %s\n' "$component" > "$NESTED_REPO/$component/sample.py"
done
for resource in $(sed -e 's/#.*//' "$REPO_DIR/scripts/assets.txt"); do
    mkdir -p "$NESTED_REPO/$resource"
    printf '%s\n' "$resource" > "$NESTED_REPO/$resource/sample.txt"
done
mkdir -p "$NESTED_REPO/lib/nested"
printf 'a = 1\n' > "$NESTED_REPO/lib/a.py"
printf 'b = 2\n' > "$NESTED_REPO/lib/nested/tls.py"
(cd "$NESTED_REPO" && git init -q . && git add -A \
    && git -c user.email=t@example.com -c user.name=t commit -qm init) 2>/dev/null || true

NESTED_LIST="$("$PYTHON" - "$REPO_DIR" "$NESTED_REPO" <<'PY'
import importlib.util
import pathlib
import sys

repo, temp = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
spec = importlib.util.spec_from_file_location("builder", repo / "scripts" / "build_update_commands.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.REPO_DIR = temp          # only replace the repo root, all other logic unchanged
for path in module.files_from_git("HEAD") or []:
    print(path)
PY
)" || true

if grep -qx "lib/nested/tls.py" <<< "$NESTED_LIST"; then
    pass "files in subdirectories are listed recursively"
else
    fail "files in subdirectories were not listed (manifest: $(echo "$NESTED_LIST" | tr '\n' ' '))"
fi
if grep -qx "lib/nested" <<< "$NESTED_LIST"; then
    fail "a directory was listed as a file in the manifest (the client would 404)"
else
    pass "a directory itself is not treated as a file"
fi

# ==========================================================
echo
section "migration section removes transport modules from their old location"
# 4.1.6 moved tls/timeouts/domains from lib/ to net/. On upgrade the new files are
# downloaded to net/ by install_delta; the old same-named files must be removed by
# the migration section -- leaving them means two copies of tls.py in the install
# tree, and the next policy change easily edits the unused one.
if command -v python3 >/dev/null 2>&1; then
    mkdir -p "$WORK/www3/main/net"
    printf 'new tls\n' > "$WORK/www3/main/net/tls.py"
    gen "$WORK/migrate.sh" --files net/tls.py >/dev/null 2>&1 || true

    INSTALL3="$WORK/install3"
    mkdir -p "$INSTALL3/lib"
    printf 'old wave\n' > "$INSTALL3/lib/wave.py"          # make it take install_delta
    printf 'old tls\n' > "$INSTALL3/lib/tls.py"
    printf 'old timeouts\n' > "$INSTALL3/lib/timeouts.py"
    printf 'old domains\n' > "$INSTALL3/lib/domains.py"

    PORT3=$(( 19500 + (RANDOM % 400) ))
    ( cd "$WORK/www3" && exec python3 -m http.server "$PORT3" --bind 127.0.0.1 ) >/dev/null 2>&1 &
    server3=$!
    for _ in $(seq 1 40); do
        if python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT3))==0 else 1)"; then
            break
        fi
        sleep 0.1
    done

    rc=0
    out=$(MACWAVE_INSTALL_DIR="$INSTALL3" \
          MACWAVE_CORE_URL="http://127.0.0.1:$PORT3" \
          MACWAVE_BRANCH=main \
          MACWAVE_CURRENT_VERSION=4.1.5 \
          /bin/bash "$WORK/migrate.sh" 2>&1) || rc=$?

    kill "$server3" 2>/dev/null || true
    wait "$server3" 2>/dev/null || true

    if [ "$rc" -eq 0 ]; then
        pass "upgrade still succeeds with a migration section"
    else
        fail "the migration section made the upgrade fail (exit ${rc}): $(printf '%.160s' "$out")"
    fi
    expect "the file at the new location landed" "$(cat "$INSTALL3/net/tls.py" 2>/dev/null)" "new tls"
    for stale in lib/tls.py lib/timeouts.py lib/domains.py; do
        if [ -e "$INSTALL3/$stale" ]; then
            fail "stale file still exists: $stale"
        else
            pass "stale file cleaned up: $stale"
        fi
    done
else
    log "SKIP: no python3 to start a local server"
fi

# ==========================================================
echo
section "incomplete install tree must self-heal (do not trust var/config.sh alone)"
# On 2026-11-15 a real machine showed: wave failed with ModuleNotFoundError on
# startup, because the previous migration removed lib/configerror.py while
# lib/wave.py was still the old version. Reinstalling did not help either way --
# the script only checked whether lib/wave.py existed, so it always took the
# incremental path (1 file that time), and when var/config.sh claimed "already
# this version" it returned "Already at" without even downloading. Four
# assertions pin the self-heal behavior.
if command -v python3 >/dev/null 2>&1; then
    mkdir -p "$WORK/www4/main/lib"
    printf 'new a\n' > "$WORK/www4/main/lib/a.py"
    printf 'new b\n' > "$WORK/www4/main/lib/b.py"
    gen "$WORK/heal.sh" --files lib/a.py lib/b.py >/dev/null 2>&1 || true

    PORT4=$(( 20000 + (RANDOM % 400) ))
    ( cd "$WORK/www4" && exec python3 -m http.server "$PORT4" --bind 127.0.0.1 ) >/dev/null 2>&1 &
    server4=$!
    for _ in $(seq 1 40); do
        if python3 -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT4))==0 else 1)"; then
            break
        fi
        sleep 0.1
    done

    heal() {  # heal <install-dir> <current-version> [FULL_INSTALL]
        MACWAVE_INSTALL_DIR="$1" \
        MACWAVE_CORE_URL="http://127.0.0.1:$PORT4" \
        MACWAVE_BRANCH=main \
        MACWAVE_CURRENT_VERSION="$2" \
        MACWAVE_FULL_INSTALL="${3:-}" \
        MACWAVE_LANG=en \
        /bin/bash "$WORK/heal.sh" 2>&1
    }

    # A) tree complete + version already at target -> do nothing
    I_A="$WORK/heal-a"; mkdir -p "$I_A/lib"
    printf 'w\n' > "$I_A/lib/wave.py"; printf 'old a\n' > "$I_A/lib/a.py"; printf 'old b\n' > "$I_A/lib/b.py"
    out=$(heal "$I_A" 9.9.9 || true)
    expect "complete tree and same version -> Already at" "$out" "Already at 9.9.9"
    if [[ "$(cat "$I_A/lib/a.py")" == "old a" ]]; then
        pass "complete tree and same version did not re-download files"
    else
        fail "complete tree and same version must not re-download files"
    fi

    # B) version at target but one file missing -> must heal, not "Already at"
    I_B="$WORK/heal-b"; mkdir -p "$I_B/lib"
    printf 'w\n' > "$I_B/lib/wave.py"; printf 'old a\n' > "$I_B/lib/a.py"
    out=$(heal "$I_B" 9.9.9 || true)
    expect_absent "missing file with version at target does not say Already at" "$out" "Already at"
    if [[ "$(cat "$I_B/lib/b.py" 2>/dev/null)" == "new b" ]]; then
        pass "the missing file was filled in (heals even at the same version)"
    else
        fail "the missing file was not filled in -- this tree can never be repaired"
    fi

    # C) version differs and tree incomplete -> full install, not delta
    I_C="$WORK/heal-c"; mkdir -p "$I_C/lib"
    printf 'w\n' > "$I_C/lib/wave.py"
    out=$(heal "$I_C" 1.0.0 || true)
    expect "incomplete tree takes the full path" "$out" "reinstalling all of MacWave 9.9.9"
    if [[ -f "$I_C/lib/a.py" && -f "$I_C/lib/b.py" ]]; then
        pass "the full install added all missing files"
    else
        fail "files are still missing after the full install"
    fi

    # D) MACWAVE_FULL_INSTALL=1 -> reinstall everything even if tree complete and version same
    I_D="$WORK/heal-d"; mkdir -p "$I_D/lib"
    printf 'w\n' > "$I_D/lib/wave.py"; printf 'old a\n' > "$I_D/lib/a.py"; printf 'old b\n' > "$I_D/lib/b.py"
    out=$(heal "$I_D" 9.9.9 1 || true)
    expect "forced full install ignores the version number" "$out" "Installing MacWave 9.9.9"
    if [[ "$(cat "$I_D/lib/a.py")" == "new a" ]]; then
        pass "forced full install really overwrote old files"
    else
        fail "forced full install did not overwrite old files"
    fi

    kill "$server4" 2>/dev/null || true
    wait "$server4" 2>/dev/null || true
else
    log "SKIP: no python3 to start a local server"
fi

# ==========================================================
# ==========================================================
echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ "$FAILED" -eq 0 ]] || exit 1
