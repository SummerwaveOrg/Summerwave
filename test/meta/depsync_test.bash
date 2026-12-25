#!/bin/bash

# depsync_test.bash
# Dependency list consistency: pyproject.toml and the install scripts must say
# the same thing.
#
# Why this is needed: the same list used to live in six places -- install.sh,
# selfupdate.sh, two workflows, sandbox_test and circleci. Changing one and
# missing five showed up as an "ImportError in some CI", discovered only after
# the push.
#
# pyproject.toml cannot simply become the single source: lib/install.sh is
# bash, and the Python environment may not exist yet when dependencies are
# installed (that environment is what it is installing), so it cannot read
# TOML. The approach is "keep both sides and lock them with a test" instead of
# forcing a merge.

set -eEuo pipefail
set -x

# Language: install.sh picks Chinese from the locale / system preferred
# language, so English assertions drift with the developer's system language.
# Pin English here and clear outer overrides; the language-specific sections
# set LANG explicitly themselves.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

# These cases use a fake mirror without latest.toml.sig, and signature
# verification has been mandatory since 4.7. Real verification is covered
# separately by signature_test.bash, so allow it here.
export MACWAVE_ALLOW_UNSIGNED=1

TEST_DIR="/tmp/sw_depsync_test"
RESULTS="$TEST_DIR/results/depsync_test.log"
rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
source "$REPO_DIR/scripts/components.sh"

section "Dependency declaration consistency"

set +x
RC=0
OUT=$(MACWAVE_COMPONENT_NAMES="$(components)" python3 - "$REPO_DIR" <<'PY'
import os
import re
import sys
import tomllib
from pathlib import Path

repo = Path(sys.argv[1])
problems = []


def names(requirements):
    """Take the name part out of ['requests>=2.20', 'rich>=12.0']."""
    out = []
    for item in requirements:
        match = re.match(r"[A-Za-z0-9_.\-]+", item.strip())
        if match:
            out.append(match.group(0).lower().replace("_", "-"))
    return set(out)


# source of truth: pyproject.toml
data = tomllib.loads((repo / "pyproject.toml").read_text())
project = data["project"]
declared = names(project.get("dependencies", []))
optional = set()
for extra in project.get("optional-dependencies", {}).values():
    optional |= names(extra)

if not declared:
    problems.append("pyproject.toml dependencies are empty")

# install.sh and selfupdate.sh install the union of required + optional:
# their goal is to work out of the box, and a progress bar is part of that.
expected = declared | optional

# 1) PIP_DEPS=(...) in lib/install.sh
text = (repo / "lib" / "install.sh").read_text()
match = re.search(r"^PIP_DEPS=\((.*?)\)", text, re.M)
if not match:
    problems.append("PIP_DEPS not found in lib/install.sh")
else:
    installed = names(match.group(1).split())
    if installed != expected:
        problems.append(
            f"lib/install.sh PIP_DEPS disagrees with pyproject: "
            f"script installs extra {sorted(installed - expected) or 'none'}, "
            f"misses {sorted(expected - installed) or 'none'}")

# 2) lib/selfupdate.sh -- gone since 0.1.0 (self-update goes through
#    lib/selfupdate.py, there is no "bash pip install" left to align). If the
#    file exists, check it as before.
selfupdate_sh = repo / "lib" / "selfupdate.sh"
if selfupdate_sh.is_file():
    text = selfupdate_sh.read_text()
    # The dependency list does not directly follow pip install: --timeout /
    # --index-url lines sit in between. Find the line that is indented and
    # starts with requests: that is the list itself.
    match = re.search(r"^[ \t]+(requests\b[^\n>]*)", text, re.M)
    if not match:
        problems.append("dependency list not found in lib/selfupdate.sh")
    else:
        installed = names(match.group(1).split())
        if installed != expected:
            problems.append(
                f"lib/selfupdate.sh disagrees with pyproject: "
                f"extra {sorted(installed - expected) or 'none'}, "
                f"missing {sorted(expected - installed) or 'none'}")

# 3) CI configuration files
ci_files = [
    repo / ".github" / "workflows" / "format-test.yml",
    repo / ".circleci" / "config.yml",
]
for ci in ci_files:
    if not ci.exists():
        continue
    for line in ci.read_text().splitlines():
        if "pip install" not in line:
            continue
        # Only lines installing this project's dependencies; skip --upgrade pip
        if "requests" not in line:
            continue
        installed = names(
            token for token in line.split()
            if re.match(r"^[A-Za-z]", token) and not token.startswith("-"))
        installed = {n for n in installed if n in (declared | optional) or n in {
            "requests", "packaging", "rich", "urllib3"}}
        if installed and installed != expected:
            problems.append(
                f"{ci.relative_to(repo)} pip install disagrees with pyproject: "
                f"extra {sorted(installed - expected) or 'none'}, "
                f"missing {sorted(expected - installed) or 'none'}")

# 4) module check list in sandbox_test.bash
text = (repo / "test" / "install" / "sandbox_test.bash").read_text()
match = re.search(r"for mod in ([a-z0-9_ ]+);", text)
if match:
    checked = names(match.group(1).split())
    if checked != expected:
        problems.append(
            f"test/install/sandbox_test.bash module list disagrees with pyproject: "
            f"extra {sorted(checked - expected) or 'none'}, "
            f"missing {sorted(expected - checked) or 'none'}")

# 5) third-party modules actually imported in code must all be declared
third_party = {"requests", "packaging", "rich", "urllib3"}
imported = set()
for folder in os.environ["MACWAVE_COMPONENT_NAMES"].split() + ["scripts"]:
    for path in (repo / folder).glob("*.py"):
        for line in path.read_text().splitlines():
            match = re.match(r"\s*(?:import|from)\s+([a-z0-9_]+)", line)
            if match and match.group(1) in third_party:
                imported.add(match.group(1))
missing = imported - (declared | optional)
if missing:
    problems.append(f"imported in code but not declared: {sorted(missing)}")

if problems:
    for problem in problems:
        print(f"FAIL {problem}")
else:
    print(f"OK required {sorted(declared)}, optional {sorted(optional)}, all six agree")
sys.exit(1 if problems else 0)
PY
) || RC=$?
set -x
if [[ -n "$OUT" ]]; then
    while IFS= read -r line; do
        log "$line"
    done <<< "$OUT"
fi
if [[ "$RC" -eq 0 ]]; then
    pass "pyproject.toml agrees with the six install/CI configurations"
else
    fail "dependency declarations drifted apart; see each item above"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -eq 0 ]]; then
    log "All dependency declarations agree"
    exit 0
fi
exit 1
