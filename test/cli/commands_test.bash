#!/bin/bash

# commands_test.bash
# Contract test for subcommand metadata (cli/commands.py).
#
# Why this test exists: a command that was removed in 1.x stayed in `wave -h` until
# 2.3.1, when a user noticed -- because the help text was a hand-written list, nobody
# remembered to update it when deleting a command, and nothing turned red. Help, manual
# and distribution are now generated from cli/commands.py (so zombie entries cannot
# reappear), leaving only three places that can go wrong, all watched here:
#
#   1. The module / handler referenced by the table really exists (a typo means
#      ImportError as soon as the command is run)
#   2. The flags written in help are known to MacWave (typos like `--unlk` would slip by)
#   3. Every command appears in the README command table (README is another hand-written
#      list -- it once missed shellenv and manual)
#
# Fully offline: reads source and parses AST only; handlers are never imported (they
# need an install tree and the request library).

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

TEST_DIR="/tmp/sw_commands"
RESULTS="$TEST_DIR/results/commands.log"
rm -rf "$TEST_DIR"; mkdir -p "$TEST_DIR/results"
log() { echo -e "$1" | tee -a "$RESULTS"; }
section() { log "===CONTENT==="; log "$1"; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

run_check() {   # run_check <title> <python snippet>: snippet prints problems => fail, empty => pass
    local title="$1" body="$2" problems
    set +x
    problems=$(python3 - "$REPO_DIR" <<PY
$body
PY
) || true
    set -x
    if [ -z "$problems" ]; then
        pass "$title"
    else
        while IFS= read -r line; do
            if [ -n "$line" ]; then fail "$line"; fi
        done <<< "$problems"
    fi
}

section "Modules and handlers referenced by metadata exist"

run_check "Every module.handler is found in the source" '
import ast
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts"))
from components import names

component_names = names()

sys.path[:0] = [str(repo / name) for name in component_names]
import commands

# Component directories are where module names live: pkg/pkginstaller.py, lib/selfupdate.py ...
sources = {}
for name in component_names:
    for path in sorted((repo / name).glob("*.py")):
        sources[path.stem] = path

problems = []
for command in commands.all():
    path = sources.get(command.module)
    if path is None:
        problems.append("%s: module %s.py is not in any component directory" % (command.name, command.module))
        continue
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    defined = {node.name for node in tree.body
               if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef))}
    if command.handler not in defined:
        problems.append("%s: %s has no %s()" % (command.name, command.module, command.handler))
    for field in ("summary", "usage", "desc"):
        if not getattr(command, field).strip():
            problems.append("%s: %s is empty (wave -h / --help would print a blank)" % (command.name, field))
    if not command.examples:
        problems.append("%s: has no examples" % command.name)

# Module names must be unique: with the same module name in two component directories
# only one gets imported, and which one wins depends on components.txt order -- metadata
# pointing at it becomes a game of chance.
seen = {}
for name in component_names:
    for path in sorted((repo / name).glob("*.py")):
        seen.setdefault(path.stem, []).append(name)
for stem, owners in sorted(seen.items()):
    if len(owners) > 1:
        problems.append("module name %s.py appears in multiple component directories: %s" % (stem, ", ".join(owners)))

print("\n".join(problems))
'

section "Flags written in help are known to MacWave"

run_check "Every command's --help flag is in the flag superset" '
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts"))
from components import paths as component_paths

sys.path[:0] = [str(path) for path in component_paths(repo)]
import commands
import flags

problems = []
for command in commands.all():
    for spec, _desc in command.flags:
        # "-C, --continue" -> ["-C", "--continue"]; "--proxy <string>" -> ["--proxy"]
        for spelling in [part.strip() for part in spec.split(",")]:
            name = spelling.split(" ")[0]
            if name not in flags.ALL:
                problems.append("%s: %s in help is not a flag known to MacWave" % (command.name, name))

print("\n".join(problems))
'

section "README command table matches metadata"

run_check "README.md / README.zh-Hans.md list every command" '
import re
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts"))
from components import paths as component_paths

sys.path[:0] = [str(path) for path in component_paths(repo)]
import commands

LISTED = [command.name for command in commands.listed()]

def readme_commands(path):
    text = path.read_text(encoding="utf-8")
    # Commands section: from "Commands:" to the first non-command line after a blank line
    block = re.search(r"^Commands:\n(.*?)\n\n", text, re.S | re.M)
    if not block:
        return None
    found = []
    for line in block.group(1).splitlines():
        match = re.match(r"\s{2}([a-z]+)\s", line)
        if match:
            found.append(match.group(1))
    return found

problems = []
for name in ("README.md", "README.zh-Hans.md"):
    path = repo / name
    if not path.exists():
        problems.append("%s does not exist" % name)
        continue
    found = readme_commands(path)
    if found is None:
        problems.append("%s has no Commands: section" % name)
        continue
    missing = [command for command in LISTED if command not in found]
    stale = [command for command in found if command not in LISTED]
    if missing:
        problems.append("%s is missing commands: %s" % (name, ", ".join(missing)))
    if stale:
        problems.append("%s lists commands `wave -h` no longer has: %s" % (name, ", ".join(stale)))

print("\n".join(problems))
'

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"
if [ "$FAILED" -gt 0 ]; then
    log "Command metadata contract is broken"
    exit 1
fi
log "All command metadata contracts hold"
