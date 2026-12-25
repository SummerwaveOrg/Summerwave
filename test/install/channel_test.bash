#!/bin/bash

# channel_test.bash
# Isolation of the two channels: if a preview build is installed it follows the
# prerelease tag, and a stable client never sees prereleases; when the preview
# channel has no newer build, a stable update switches over as a full install.
#
# Why this deserves a test: this logic only runs for people following the
# preview channel, and that is a minority. When it breaks it looks bad either
# way -- stable users get dragged into an RC (channel leakage), or RC users get
# stuck on one version forever (build number not compared). Both are only
# discovered after a release.
#
# The data shape is 0.1.0: no Selfupdate repository, no latest.toml; the
# candidate versions are the release list itself. In mirror mode (non-GitHub)
# the path convention is
#   <domain>/latest       the latest stable release on the stable channel
#   <domain>/list/<N>     the latest N releases; the preview channel picks a
#                         prerelease from here
#
# Fully offline: start a local http.server as the mirror and run once with
# --dry-run. The last assertion wants "a stable client does not request the
# release list"; that can only be seen from the server log.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_channel_test"
RESULTS="$TEST_DIR/results/channel_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=../scripts/components.sh
source "$REPO_DIR/scripts/components.sh"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

WORK="$(mktemp -d)"
cleanup() {
    if [[ -n "${HTTP_PID:-}" ]]; then
        kill "$HTTP_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

SITE="$WORK/srv"
HOME_DIR="$WORK/home"
TEST_ROOT="$WORK/root"
TREE="$(sandbox_prefix "$TEST_ROOT")"
mkdir -p "$SITE/list" "$HOME_DIR" "$TREE/var"
copy_components "$TREE"
printf "MACWAVE_VERSION='0.1.2'\nMACWAVE_BUILD='2026-11-28T0100Z'\nMACWAVE_CHANNEL='preview'\n" \
    > "$TREE/var/config.sh"

USER_SITE=$(python3 -c 'import site; print(site.getusersitepackages())' 2>/dev/null) || USER_SITE=""
PYTHONPATH="$(component_paths)"
export PYTHONPATH
if [[ -d "$USER_SITE" ]]; then
    export PYTHONPATH="$PYTHONPATH:$USER_SITE"
fi

PORT=$(python3 - <<'PY'
import socket

s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)
( cd "$SITE" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 > "$WORK/http.log" 2>&1 ) &
HTTP_PID=$!
for _ in $(seq 1 40); do
    if curl -sf -o /dev/null "http://127.0.0.1:$PORT/latest"; then
        break
    fi
    sleep 0.1
done

# Release data: three parameters are the prerelease tag ("-" means none), the
# stable tag, and whether the stable tag should also appear in the release list
# (it does by default, mimicking a real mirror). Omitting the stable release
# from the list is the "preview wind-down" scene: the preview channel finds no
# newer prerelease in the list and only then falls back to /latest to look at
# the stable release.
publish() {
    python3 - "$SITE" "$1" "$2" "${3:-yes}" <<'PY'
import json
import pathlib
import sys

site = pathlib.Path(sys.argv[1])
rc, stable, with_stable = sys.argv[2], sys.argv[3], sys.argv[4]
items = []
if rc != "-":
    items.append({"tag_name": rc, "prerelease": True, "draft": False, "body": ""})
if with_stable == "yes":
    items.append({"tag_name": stable, "prerelease": False, "draft": False, "body": ""})
(site / "list" / "30").write_text(json.dumps(items), encoding="utf-8")
(site / "latest").write_text(
    json.dumps({"tag_name": stable, "prerelease": False, "draft": False, "body": ""}),
    encoding="utf-8")
PY
}

# What is installed locally (the channel must be written too: the version is a
# release moment and the channel cannot be derived from it).
installed() {
    printf "MACWAVE_VERSION='%s'\nMACWAVE_BUILD='%s'\nMACWAVE_CHANNEL='%s'\n" "$1" "$2" "${3:-preview}" \
        > "$TREE/var/config.sh"
}

wave() {
    env -u SUMMERWAVE_API_DOMAIN -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        -u SUMMERWAVE_CORE_DOMAIN -u SUMMERWAVE_PYTHON_DOMAIN \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        SUMMERWAVE_RELEASE_DOMAIN="http://127.0.0.1:$PORT" \
        python3 "$TREE/lib/wave.py" selfupdate --dry-run 2>&1
}

RC_NEW="v0.2.0@2026-12-01T1200Z"
STABLE="v0.1.3@2026-11-29T1146Z"

section "A preview client only looks at prereleases"

installed "0.1.2" "2026-11-28T0100Z"
publish "$RC_NEW" "$STABLE"
OUT=$(wave) || true
if grep -q "Channel: preview" <<< "$OUT" && grep -q "0\.2\.0" <<< "$OUT"; then
    pass "a preview client follows the prerelease tag in the release list"
else
    fail "a preview client did not pick the prerelease: $OUT"
fi

section "Same version and build number means up to date"

installed "0.2.0" "2026-12-01T1200Z"
OUT=$(wave) || true
if grep -q "already up to date" <<< "$OUT"; then
    pass "same version and same build number means up to date (no repeated reinstall)"
else
    fail "must not update on the same build number: $OUT"
fi

section "Preview wind-down: switch to stable as a full install"

# The list only has one prerelease that is older than local, while the stable
# release is newer -- exactly the "prerelease line winding down" shape: the
# preview channel has no update, the way out is switching to stable, and it
# must replace the whole tree.
installed "0.2.0" "2026-12-01T1200Z"
publish "v0.2.0@2026-11-30T1000Z" "v0.2.1@2026-12-02T0900Z" no
OUT=$(wave) || true
if grep -q "Moving to it as a full install" <<< "$OUT"; then
    pass "preview has no newer version and stable is newer: full switch"
else
    fail "preview wind-down did not switch as a full install: $OUT"
fi

section "A stable client never looks at prereleases"

installed "0.1.3" "2026-11-29T1146Z" stable
publish "$RC_NEW" "$STABLE"
: > "$WORK/http.log"
OUT=$(wave) || true
if grep -q "already up to date" <<< "$OUT"; then
    pass "a stable client is unaffected by a newer RC"
else
    fail "a stable client was affected by an RC: $OUT"
fi
if grep -q "/list/" "$WORK/http.log"; then
    fail "a stable client requested the release list (channel isolation broken): $(grep '/list/' "$WORK/http.log" | head -2)"
else
    pass "a stable client never requested the release list"
fi

section "A missing release list does not crash"

installed "0.2.0" "2026-12-01T1200Z"
publish "-" "v0.2.1@2026-12-02T0900Z"
rm -f "$SITE/list/30"          # list is 404, only /latest remains
OUT=$(wave) || true
if grep -q "Moving to it as a full install" <<< "$OUT" && grep -q "0\.2\.1" <<< "$OUT"; then
    pass "on a list 404 it falls back to stable and still switches as a full install"
else
    fail "wrong behavior when the release list is missing: $OUT"
fi

section "A local version stored in synthetic form (as a real install writes config.sh)"

# A real install never writes a bare version like MACWAVE_VERSION='0.1.2':
# install.sh / selfupdate.sh write `0.1.1@2026-11-29T0500Z`, with the build
# number stored separately. The probe, however, returns "version + build number"
# as two fields -- the two sides have different shapes. Before 2026-12-03,
# newer_release compared the two sides directly, so a local version with epoch
# 99 was always greater than a probe version with epoch 0 and `wave selfupdate`
# always said "already up to date", unable to move even several versions
# behind. The cases above all used bare versions and happened to bypass it.
installed "0.1.1@2026-11-29T0500Z" "2026-11-29T0500Z"
publish "$RC_NEW" "$STABLE"
OUT=$(wave) || true
if grep -q "already up to date" <<< "$OUT"; then
    fail "a newer prerelease was not recognized after storing the local version in synthetic form: $OUT"
else
    pass "a synthetic-form version is still recognized as newer"
fi

installed "0.1.3@2026-11-29T1146Z" "2026-11-29T1146Z" stable
OUT=$(wave) || true
if grep -q "already up to date" <<< "$OUT"; then
    pass "the same version (synthetic form) is still judged up to date"
else
    fail "the same version was treated as newer: $OUT"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"

if [[ "$FAILED" -eq 0 ]]; then
    log "Channel isolation is intact"
    exit 0
else
    exit 1
fi
