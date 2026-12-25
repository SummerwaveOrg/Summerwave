#!/bin/bash

# release_candidate_test.bash
# "Which release should be installed" is now read from GitHub releases, not from
# latest.toml in the Selfupdate repo. This test drives that decision chain with
# fake JSON, fully offline.
#
# Why a dedicated test: choosing the wrong version does not error, it silently
# installs the wrong thing -- an older version, or a prerelease for a stable
# channel user.

set -eEuo pipefail
set -x

# Pin the language: wave switches to Chinese from locale / system preference, so
# English assertions would drift with the developer's system language (all red on
# a Chinese Mac). The language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# The assertions use the default hosts (api.github.com / github.com). Developer
# machines often point SUMMERWAVE_*_DOMAIN at a mirror in .zshrc, which causes
# "red locally, green in CI" -- the reverse trap works too. This test checks where
# requests go when no variable is set, so clear them all.
unset SUMMERWAVE_API_DOMAIN SUMMERWAVE_BOTTLE_DOMAIN SUMMERWAVE_DEPS_DOMAIN \
      SUMMERWAVE_CORE_DOMAIN SUMMERWAVE_RELEASE_DOMAIN SUMMERWAVE_PYTHON_DOMAIN \
      SUMMERWAVE_SELFUPDATE_DOMAIN

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
PYTHON="${MACWAVE_PYTHON:-python3}"

TEST_DIR="/tmp/sw_release_candidate"
RESULTS="$TEST_DIR/results/release_candidate.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected $3, got $2)"; fi; }

section "Release candidate selection"

OUT="$("$PYTHON" - "$REPO_DIR" <<'PYEOF'
import sys, importlib.util, json, pathlib

repo = pathlib.Path(sys.argv[1])
# Same as the client: lib / config / net must be on the path (selfupdate imports domains)
sys.path.insert(0, str(repo / "lib"))
sys.path.insert(0, str(repo / "config"))
sys.path.insert(0, str(repo / "net"))

spec = importlib.util.spec_from_file_location("selfupdate", repo / "lib/selfupdate.py")
su = importlib.util.module_from_spec(spec)
spec.loader.exec_module(su)

RELEASES = [
    {"tag_name": "v2026.11.26-15:52:43@2026-11-26T1552Z", "prerelease": False, "draft": False},
    {"tag_name": "v2026.11.20-10:00:00@2026-11-20T1000Z", "prerelease": False, "draft": False},
    {"tag_name": "v2026.11.27-09:00:00-rc.1@2026-11-27T0900Z", "prerelease": True, "draft": False},
    {"tag_name": "v2026.11.28-00:00:00@2026-11-28T0000Z", "prerelease": False, "draft": True},
]

def with_payload(payload):
    su.fetch_text = lambda url, budget, raws=(): json.dumps(payload)
    return su

# Stable channel: reads /releases/latest (single object). The newest draft is not counted --
# the API does not return it, this is an extra guard.
data, url = with_payload(RELEASES[0]).release_candidate("stable", {}, ())
print("stable:", data["version"], "|", data["build_number"], "|", data["prerelease"], "|", url)

# Preview channel: reads the list, takes the newest prerelease
data, _ = with_payload(RELEASES).release_candidate("preview", {}, ())
print("preview:", data["version"], "|", data["prerelease"])

# Stable channel given a list (in reality /latest returns one object): must still ignore prereleases and drafts
data, _ = with_payload(RELEASES).release_candidate("stable", {}, ())
print("stable_from_list:", data["version"], "|", data["prerelease"])

# No releases at all
su.fetch_text = lambda url, budget, raws=(): json.dumps([])
data, _ = su.release_candidate("preview", {}, ())
print("empty:", data)

# Unreachable (network error returns None)
su.fetch_text = lambda url, budget, raws=(): None
data, url = su.release_candidate("stable", {}, ())
print("unreachable:", data, "|", url)
PYEOF
)"

g() { printf '%s\n' "$OUT" | grep -F "$1: " | head -1 | cut -d' ' -f2-; }

check "stable channel takes the newest release" "$(g stable)" "2026.11.26-15:52:43 | 2026-11-26T1552Z | False | https://api.github.com/repos/SummerwaveOrg/Summerwave/releases/latest"
check "preview channel takes the newest prerelease" "$(g preview)" "2026.11.27-09:00:00 | True"
check "a list still only yields the stable release" "$(g stable_from_list)" "2026.11.26-15:52:43 | False"
check "no release yields None" "$(g empty)" "None"
check "unreachable is reported as None" "$(g unreachable)" "None | https://api.github.com/repos/SummerwaveOrg/Summerwave/releases/latest"

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ $FAILED -eq 0 ]] || exit 1
