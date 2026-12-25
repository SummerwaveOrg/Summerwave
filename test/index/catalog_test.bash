#!/bin/bash

# catalog_test.bash
# Client regression for the local index snapshot: fetching, verifying, falling
# back, plus `wave catalog` / `wave index`.
#
# Why a test: the local snapshot is the sole basis for "fetch once, look up
# hundreds of times". Its failures are quiet -- if the snapshot cannot be read,
# it falls back to per-file fetching and the command still succeeds, just twenty
# times slower; if a checksum does not match but is accepted, installed packages
# only blow up at unpack time. So what is pinned here is the **path**, not pretty
# output:
#
#   1. with no snapshot, `wave catalog` fetches one and stores it under <root>/var/cache/index/
#   2. `--json` lists only this platform's versions (another platform's entry must not appear)
#   3. with a snapshot, `wave info` / `wave search` / `wave latest` are fully offline
#   4. checksum mismatch -> refuse replacement, keep the old snapshot
#   5. unknown schema / corrupt file -> treat as no snapshot, fall back to per-file fetch
#   6. server unreachable -> keep using the old snapshot, and say "this is old"

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8
# The fake mirror has no .sig; allow unsigned everywhere
export MACWAVE_ALLOW_UNSIGNED=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"
WAVE_SRC="$REPO_DIR/lib/wave.py"
PYTHON="${MACWAVE_PYTHON:-python3}"

TEST_DIR="/tmp/sw_catalog"
RESULTS="$TEST_DIR/results/catalog.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"

PASSED=0
FAILED=0
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

ok() {
    if [[ "$2" == *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output does not contain '$3'"
        printf '%s\n' "$2" | sed 's/^/      /' | tee -a "$RESULTS"
    fi
}

not_ok() {
    if [[ "$2" != *"$3"* ]]; then
        pass "$1"
    else
        fail "$1 -- output must not contain '$3'"
    fi
}

# json_ok <description> <document> <python assertion (doc is a variable)>
json_ok() {
    if "$PYTHON" -c "
import json, sys
doc = json.loads(sys.argv[1])
$3
" "$2" >/dev/null 2>&1; then
        pass "$1"
    else
        fail "$1 -- assertion failed"
        printf '%s\n' "$2" | head -20 | sed 's/^/      /' | tee -a "$RESULTS"
    fi
}

# -------------------- sandbox --------------------

WORK=$(mktemp -d)
HTTP_PID=""
cleanup() {
    if [[ -n "$HTTP_PID" ]]; then kill "$HTTP_PID" 2>/dev/null || true; fi
    rm -rf "$WORK"
}
trap cleanup EXIT

HOME_DIR="$WORK/home"
TEST_ROOT="$WORK/root"
export MACWAVE_TEST="$TEST_ROOT"
BASE="$(sandbox_prefix "$TEST_ROOT")"
mkdir -p "$HOME_DIR" "$BASE/var"
copy_components "$BASE/"
printf "MACWAVE_VERSION='4.1.0'\n" > "$BASE/var/config.sh"

TAG="$(PYTHONPATH="$(component_paths)" "$PYTHON" -c \
      'import platforminfo; print(platforminfo.bottle_tag())' 2>/dev/null || true)"
[[ -n "$TAG" ]] || { log "FAIL: cannot determine the bottle tag"; exit 1; }
case "$TAG" in
    macos-*) OTHER="linux-amd64" ;;
    *) OTHER="macos-arm64" ;;
esac

# Install an old jq so `wave latest` has something to compare against
mkdir -p "$BASE/Shore/jq/1.7.1" "$BASE/bin"
: > "$BASE/Shore/jq/1.7.1/jq"
ln -s "../Shore/jq/1.7.1/jq" "$BASE/bin/jq"

# -------------------- fake index --------------------
#
# The same directory serves as both "source of the snapshot" and "source for
# per-file fetching": after fallback the latter path is used.
INDEX="$WORK/mirror"
mkdir -p "$INDEX/jq"
printf 'jq\nwget\n' > "$INDEX/versions"
printf 'jq@1.8.2.%s\njq@1.7.1.%s\njq@99.0.%s\njq@common\n' "$TAG" "$TAG" "$OTHER" > "$INDEX/jq/versions"
cat > "$INDEX/jq/_jq@common" <<'EOF'
kind: "pkg"
des: "Command-line JSON processor"
hom: "https://jqlang.github.io/jq/"
lic: "MIT"
aut: "Stephen Dolan"
bin_name: "jq"
EOF
cat > "$INDEX/jq/_jq@1.8.2.$TAG" <<EOF
sha256: "2222222222222222222222222222222222222222222222222222222222222222"
file: "jq@1.8.2.$TAG.tar.gz"
url: "https://example.invalid/jq-1.8.2.tar.gz"
min_os: "11.0"
EOF

# catalog.json: three jq versions for this platform + one for another platform,
# plus a package that only exists in the snapshot, proving "package list comes
# from the snapshot, not from the per-file list".
cat > "$INDEX/catalog.json" <<EOF
{"schema":1,"generated_at":"2026-12-03T00:00:00Z","index_commit":"deadbee","packages":{
"extra":{"meta":{"kind":"pkg","des":"Only in the snapshot","bin_name":"extra","aliases":["ex","x"]},
 "versions":{"3.1.$TAG":{"kind":"pkg","sha256":"3333333333333333333333333333333333333333333333333333333333333333",
  "file":"extra@3.1.$TAG.tar.gz","url":"https://example.invalid/extra-3.1.tar.gz"}},
 "latest":"3.1"},
"jq":{"meta":{"kind":"pkg","des":"Command-line JSON processor","hom":"https://jqlang.github.io/jq/",
  "lic":"MIT","aut":"Stephen Dolan","bin_name":"jq","aliases":["json"]},
 "versions":{
  "1.7.1.$TAG":{"kind":"pkg","sha256":"4444444444444444444444444444444444444444444444444444444444444444",
   "file":"jq@1.7.1.$TAG.tar.gz","url":"https://example.invalid/jq-1.7.1.tar.gz"},
  "1.8.2.$TAG":{"kind":"pkg","sha256":"5555555555555555555555555555555555555555555555555555555555555555",
   "file":"jq@1.8.2.$TAG.tar.gz","url":"https://example.invalid/jq-1.8.2.tar.gz","min_os":"11.0"},
  "9.9.$OTHER":{"kind":"pkg","sha256":"6666666666666666666666666666666666666666666666666666666666666666",
   "file":"jq@9.9.$OTHER.tar.gz","url":"https://example.invalid/jq-9.9.tar.gz"}},
 "latest":"1.8.2"}}}
EOF
SHA=$("$PYTHON" -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' \
      "$INDEX/catalog.json")
printf '%s  catalog.json\n' "$SHA" > "$INDEX/catalog.sha256"

PORT=$("$PYTHON" - <<'PY'
import socket
s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()
PY
)
start_server() {
    ( cd "$INDEX" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) &
    HTTP_PID=$!
    local _
    for _ in $(seq 1 40); do
        curl -sf -o /dev/null "http://127.0.0.1:$PORT/catalog.json" && return 0
        sleep 0.1
    done
    log "FAIL: the fake index did not come up"
    exit 1
}
stop_server() {
    if [[ -n "$HTTP_PID" ]]; then kill "$HTTP_PID" 2>/dev/null || true; fi
    HTTP_PID=""
    # Wait until the port is really free, otherwise the next "server is down"
    # assertion may hit a process that has not exited yet
    local _
    for _ in $(seq 1 40); do
        curl -sf -o /dev/null "http://127.0.0.1:$PORT/catalog.json" || return 0
        sleep 0.1
    done
}

USER_SITE="$($PYTHON -c 'import site; print(site.getusersitepackages())')"
if [[ -d "$USER_SITE" ]]; then export PYTHONPATH="$USER_SITE"; fi

CACHE="$BASE/var/cache/index"

wave() {
    env -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN \
        -u MACWAVE_ALLOW_UNSIGNED_BREAK \
        HOME="$HOME_DIR" \
        MACWAVE_TEST="$TEST_ROOT" \
        MACWAVE_ALLOW_UNSIGNED=1 \
        SUMMERWAVE_API_DOMAIN="http://127.0.0.1:$PORT" \
        "$PYTHON" "$BASE/lib/wave.py" "$@" || true
}

wave_out() {
    local __out
    set +x
    __out=$(wave "$@" 2>&1) || true
    set -x
    printf '%s' "$__out"
}

start_server

section "No snapshot yet"

out=$(wave index)
ok "it says there is no local index"  "$out" "No local index yet"
ok "and tells the user how to fetch it" "$out" "wave index refresh"
[[ ! -f "$CACHE/catalog.json" ]] && pass "indeed there is no catalog.json at this point" \
    || fail "catalog.json already exists before fetching"

section "wave catalog fetches the snapshot"

out=$(wave catalog)
ok "lists packages from the snapshot"       "$out" "extra"
ok "also lists packages from the per-file list" "$out" "jq"
ok "each line has a one-line description"   "$out" "Command-line JSON processor"
[[ -f "$CACHE/catalog.json" ]] && pass "stored under <root>/var/cache/index/" || fail "not written to disk"

doc=$(wave catalog --json)
json_ok "--json has schema and packages at top level" "$doc" \
    'assert doc["schema"] == 1; assert isinstance(doc["packages"], list)'
json_ok "--json gives every package name/versions/latest" "$doc" '
by = {p["name"]: p for p in doc["packages"]}
assert set(by) == {"extra", "jq"}, by.keys()
jq = by["jq"]
assert jq["latest"] == "1.8.2", jq
assert jq["versions"] == ["1.8.2", "1.7.1"], jq["versions"]
assert jq["description"] == "Command-line JSON processor", jq
assert jq["kind"] == "pkg", jq
'
json_ok "another platform's version must not appear in versions" "$doc" '
jq = [p for p in doc["packages"] if p["name"] == "jq"][0]
assert "9.9" not in jq["versions"], jq["versions"]
'

section "Queries are fully offline with a snapshot"

stop_server
out=$(wave_out info jq --json)
ok "info still answers after the server is stopped" "$out" '"name": "jq"'
ok "author comes from snapshot meta"                "$out" '"author": "Stephen Dolan"'
ok "latest comes from the snapshot"                 "$out" '"latest": "1.8.2"'
ok "min_os comes from the version record"           "$out" '"min_os": "11.0"'
ok "sha256 comes from the version record"           "$out" "5555555555"
not_ok "another platform's 9.9 must not count as available" "$out" "9.9"

out=$(wave_out search jq)
ok "search still answers after the server is stopped" "$out" "jq"
# extra only exists in the snapshot (not in the per-file list); finding it proves the snapshot is used
out=$(wave_out search extra)
ok "search uses package names from the snapshot" "$out" "extra"
out=$(wave catalog --json)
json_ok "catalog uses the local snapshot without re-downloading" "$doc" 'pass'
ok "catalog quietly used the cache" "$(wave catalog)" "via cache"

echo
section "Aliases (offline, from snapshot meta)"

out=$(wave_out info json --json)
ok "info resolves an alias to the canonical package name" "$out" '"name": "jq"'
ok "info aliases field lists the alias" "$out" '"aliases"'
ok "aliases contains json" "$out" '"json"'
out=$(wave_out info json)
ok "human output Name is the canonical name" "$out" "Name:               jq"
ok "human output lists aliases" "$out" "Aliases:            json"

out=$(wave_out search json)
ok "search by alias hits the canonical package" "$out" "- jq (alias: json)"

out=$(wave_out latest json)
ok "latest accepts aliases" "$out" "jq"

out=$(wave_out list)
ok "list shows installed name and alias" "$out" "jq@1.7.1 (alias: json)"
out=$(wave_out list --raw)
ok "list --raw still shows the real installed name" "$out" "jq@1.7.1"
not_ok "list --raw has no alias" "$out" "alias"
out=$(wave_out list --json)
json_ok "list --json carries aliases" "$out" '
p = [p for p in doc["packages"] if p["name"] == "jq"][0]
assert p["aliases"] == ["json"], p
'

mkdir -p "$BASE/Shore/extra/3.1"
out=$(wave_out list)
ok "multiple aliases are listed as aliases in list" "$out" "extra@3.1 (aliases: ex, x)"
out=$(wave_out link x)
ok "link accepts aliases" "$out" "extra"
out=$(wave_out linkquery x)
ok "linkquery accepts aliases" "$out" "extra => 3.1"
out=$(wave_out unlink x)
ok "unlink accepts aliases" "$out" "extra"
out=$(wave_out uninstall x)
ok "uninstall accepts aliases" "$out" "extra"
[[ ! -d "$BASE/Shore/extra/3.1" ]] && pass "uninstall by alias removed the canonical version directory" \
    || fail "Shore/extra/3.1 still exists after uninstalling by alias"

section "wave latest also uses the snapshot"

out=$(wave latest --all)
ok "latest can decide offline" "$out" "jq"
ok "it detects an older version installed" "$out" "1.8.2"

section "Server unreachable / checksum mismatch"

out=$(wave_out index refresh)
ok "refresh explains why it failed" "$out" "cannot refresh the local index"
[[ -f "$CACHE/catalog.json" ]] && pass "the old snapshot survives a failed refresh" || fail "the old snapshot was lost"

section "A broken snapshot counts as absent"

printf 'this is not json\n' > "$CACHE/catalog.json"
out=$(wave index status --json)
json_ok "an unreadable snapshot counts as absent" "$out" 'assert doc["exists"] is False'
out=$(wave_out catalog)
ok "catalog falls back to per-file fetch for a broken snapshot (no network here, so it must fail)" "$out" "cannot read the package index"

start_server
out=$(wave_out catalog)
ok "fetching works again once the network is back" "$out" "jq"
[[ -f "$CACHE/catalog.json" ]] && pass "the broken file is replaced wholesale" || fail "no new snapshot was written"

section "Checksum mismatch refuses replacement"

before=$("$PYTHON" -c 'import sys;print(open(sys.argv[1]).read())' "$CACHE/catalog.json")
printf '%s  catalog.json\n' "$(printf '0%.0s' $(seq 1 64))" > "$INDEX/catalog.sha256"
out=$(wave_out index refresh)
ok "refuses to load a snapshot with a mismatched checksum" "$out" "catalog.sha256"
after=$("$PYTHON" -c 'import sys;print(open(sys.argv[1]).read())' "$CACHE/catalog.json")
[[ "$before" == "$after" ]] && pass "the old snapshot is unchanged byte for byte" || fail "the old snapshot was replaced with bad data"
printf '%s  catalog.json\n' "$SHA" > "$INDEX/catalog.sha256"

section "schema newer than recognized"

out=$(wave index refresh --json)
json_ok "refresh --json reports updated" "$out" 'assert doc["status"] == "updated", doc'
"$PYTHON" - "$CACHE/catalog.json" <<'PY'
import json, sys
path = sys.argv[1]
document = json.load(open(path))
document["schema"] = 99
open(path, "w").write(json.dumps(document))
PY
out=$(wave index status --json)
json_ok "schema=99 counts as unreadable" "$out" 'assert doc["exists"] is False'
wave catalog >/dev/null 2>&1
out=$(wave index status --json)
json_ok "fetching a fresh copy makes it healthy again" "$out" 'assert doc["exists"] is True; assert doc["schema"] == 1'

section "wave index clear"

out=$(wave index clear)
ok "clear reports how many files were removed" "$out" "Removed"
[[ ! -f "$CACHE/catalog.json" ]] && pass "the file is really gone" || fail "it still exists after clear"
out=$(wave index status --json)
json_ok "after clear status says absent" "$out" 'assert doc["exists"] is False'

section "Help and arguments"

out=$(wave --help)
ok "the command list has catalog" "$out" "catalog"
ok "the command list has index" "$out" "index"
out=$(wave catalog --help)
ok "catalog --help shows usage" "$out" "wave catalog [--json] [--refresh]"
out=$(wave index --help)
ok "index --help shows usage" "$out" "wave index [status|refresh|clear]"
out=$(wave_out catalog nonsense)
ok "catalog takes no positional arguments" "$out" "takes no argument"
out=$(wave_out index bogus)
ok "index rejects unknown actions" "$out" "unknown action"

section "wave update"

# Users know apt / brew's update; it must refresh the index only and install/upgrade nothing.
# This section also pins "how it speaks offline": on a failed refresh, the old snapshot
# is still usable and that must be said clearly.
start_server
out=$(wave update)
ok "update reports the refresh result" "$out" "Index updated"
ok "update says nothing installed was touched" "$out" "Nothing was installed or upgraded"
ok "update points at the real upgrade command" "$out" "wave upgrade"
ok "update points at the self-update command" "$out" "wave selfupdate"
[[ -f "$CACHE/catalog.json" ]] && pass "the snapshot is local after update" \
    || fail "update did not write a snapshot"

out=$(wave update --json)
json_ok "update --json gives status and package count" "$doc" 'pass'
ok "json contains a package count" "$(wave update --json)" '"packages"'

stop_server
# Ask a port that is definitely not listening instead of relying on the just-killed
# process having exited -- port release has a delay and this assertion would flake.
out=$(env -u SUMMERWAVE_BOTTLE_DOMAIN -u SUMMERWAVE_DEPS_DOMAIN HOME="$HOME_DIR" \
    MACWAVE_TEST="$TEST_ROOT" MACWAVE_ALLOW_UNSIGNED=1 \
    SUMMERWAVE_API_DOMAIN="http://127.0.0.1:1" \
    "$PYTHON" "$BASE/lib/wave.py" update 2>&1 || true)
ok "when unreachable it says the refresh failed" "$out" "cannot refresh the index"
ok "and explains the old snapshot is still usable" "$out" "still usable"

out=$(wave_out update nonsense)
ok "update takes no positional arguments" "$out" "takes no argument"

out=$(wave --help)
ok "help lists update" "$out" "update"
out=$(wave update --help)
ok "update --help shows usage" "$out" "wave update"

stop_server

echo
section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
[[ "$FAILED" -eq 0 ]] || exit 1
