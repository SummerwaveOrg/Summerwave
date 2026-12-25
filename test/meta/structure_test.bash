#!/bin/bash

# structure_test.bash
# Project structure self-check -- "runtime component list" has a single source
# and everything must agree with it.
#
# Background: adding a top-level component directory (for example splitting the
# transport layer out of lib/ into net/) meant changing four places at once:
# the install tree manifest, lib/wave.py's sys.path, the test sandbox copy and
# the CI working directory. Each used to be hard-coded; missing one did not
# error, it just produced an install tree with a missing directory -- an
# ImportError in some command on user machines, or an unrelated test suddenly
# failing locally.
#
# So two things are pinned:
#   1. every directory in scripts/components.txt is prepared by wave.py and
#      install.sh;
#   2. scripts and CI must no longer hand-write a "lib pkg surfboard" triple
#      (that would be a second list).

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

TEST_DIR="/tmp/sw_structure_test"
RESULTS="$TEST_DIR/results/structure_test.log"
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

section "Project structure"

REPORT="$(mktemp "${TMPDIR:-/tmp}/macwave-structure.XXXXXX")"
trap 'rm -f "$REPORT"' EXIT

# A crash in the self-check script (KeyError, deleted file) must not count as
# a pass: previously the heredoc died without producing a single CHECK and the
# summary still showed 0 failures -- such a silent green is more expensive than
# a red.
SELF_CHECK_RC=0
python3 - "$REPO_DIR" > "$REPORT" <<'PY' || SELF_CHECK_RC=$?
import pathlib
import re
import sys

repo = pathlib.Path(sys.argv[1]).resolve()
components_file = repo / "scripts" / "components.txt"
assets_file = repo / "scripts" / "assets.txt"

def listing(path):
    lines = path.read_text(encoding="utf-8").splitlines()
    return [name for name in (line.split("#", 1)[0].strip() for line in lines) if name]

components = listing(components_file)
assets = listing(assets_file)

wave_py = repo / "lib" / "wave.py"
install_sh = repo / "lib" / "install.sh"
workflow = repo / ".github" / "workflows" / "format-test.yml"

checks = []


def report(name, title, problems):
    # One line per problem: bash reads line by line, and stuffing multiple
    # lines into one DETAIL would make the later lines be dropped as unknown
    # records (only the first remains visible).
    for problem in problems:
        print(f"DETAIL\t{problem}")
    print(f"CHECK\t{name}\t{title}\t{'0' if problems else '1'}")


problems = []
if not components:
    problems.append(f"{components_file} is empty: no component directories")
for name in components:
    if not (repo / name).is_dir():
        problems.append(f"{name}: listed in the manifest but missing from the repository")
report("exists", "every component directory in the manifest exists", problems)

problems = []
wave_text = wave_py.read_text(encoding="utf-8")
for name in components:
    if f'PREFIX / "{name}"' not in wave_text:
        problems.append(f"lib/wave.py has no path for component {name} (PREFIX / \"{name}\")")
report("wave", "lib/wave.py builds a sys.path entry for every component", problems)

# Asset directories are the reverse: they must **not** enter sys.path. If they
# do, someone treated man/ as a module directory, and imports would then look
# there for a .py that never exists.
problems = []
for name in assets:
    if not (repo / name).is_dir():
        problems.append(f"{name}: in assets.txt but missing from the repository")
    if f'PREFIX / "{name}"' in wave_text:
        problems.append(f"{name} is an asset directory and must not appear in lib/wave.py's sys.path")
report("assets-not-importable", "asset directories stay out of sys.path", problems)

problems = []
install_text = install_sh.read_text(encoding="utf-8")
for name in components + assets:
    if f"$PREFIX/{name}" not in install_text:
        problems.append(f"lib/install.sh does not prepare {name} ($PREFIX/{name})")
report("install", "lib/install.sh prepares a directory for every component and asset", problems)

problems = []
for name, path in (("GitHub Actions", workflow),
                   ("CircleCI", repo / ".circleci" / "config.yml")):
    text = path.read_text(encoding="utf-8")
    if "components.txt" not in text:
        problems.append(f"{name} config still hand-writes the component list; it should read scripts/components.txt")
report("workflow", "both pipelines' test sandbox and lint targets read the same list", problems)

# In a YAML block scalar (`command: |`), once the indentation falls back to
# the key's level that line becomes a "key"; YAML stays valid but the command
# **silently does not run** -- an over-indented (by one line)
# versions_index_test.bash escaped every local check this way until CircleCI
# reported a config error. This does not pull in PyYAML (another third-party
# dependency to sync in six lists), it only watches for this one shape.
def escaped_block_lines(path):
    problems = []
    levels = []          # indent stack of the block scalars we are inside
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        while levels and indent <= levels[-1]:
            levels.pop()
        if re.search(r":\s*[|>][-+]?\s*$", line):
            levels.append(indent)
            continue
        if levels:
            continue
        # Fell out of the block: only the line right after the block ended
        # could be this bug; decide with "looks neither like a key nor a list
        # item"
        if indent and not re.match(r"^\s*(#|- )|^\s*[^\s:]+:(\s|$)", line):
            problems.append(f"{path.name}:{number} indent is only {indent}, looks like it fell out of the block above: {line.strip()[:60]}")
    return problems

problems = escaped_block_lines(repo / ".circleci" / "config.yml")
problems += escaped_block_lines(workflow)
report("yaml-block", "multi-line commands in CI config do not escape their block", problems)

# A hand-written "triple" = a second list. lib/wave.py may list them line by
# line (that is the runtime's self-description, watched by the check above),
# but scripts, CI and other modules must not copy it.
FORBIDDEN = [
    (r'"\$REPO_DIR/lib" "\$REPO_DIR/pkg"', "shell cp -R triple"),
    (r'str\(repo / "lib"\), str\(repo / "pkg"\)', "python sys.path triple"),
    (r'\["lib", "pkg", "surfboard"\]', "hard-coded component list"),
    (r"\('lib', 'pkg', 'surfboard'\)", "hard-coded component list"),
    (r'"\$LIB_DIR:\$REPO_DIR/pkg"', "PYTHONPATH triple"),
]
problems = []
targets = sorted(repo.glob("scripts/*.sh")) + sorted(repo.glob("scripts/*.py")) \
    + sorted(repo.glob("test/*/*.bash")) + sorted(repo.glob("test/*/*.py")) \
    + sorted(repo.glob(".github/workflows/*.yml")) + sorted(repo.glob("lib/*.py")) \
    + sorted(repo.glob("lib/*.sh")) + sorted(repo.glob("pkg/*.py")) \
    + sorted(repo.glob("surfboard/*.py"))
for path in targets:
    if path == components_file or path.resolve() == pathlib.Path(__file__).resolve():
        continue
    text = path.read_text(encoding="utf-8", errors="ignore")
    for number, line in enumerate(text.splitlines(), 1):
        for pattern, why in FORBIDDEN:
            if re.search(pattern, line):
                problems.append(f"{path.relative_to(repo)}:{number} {why}: {line.strip()[:80]}")
report("single-source", "no second hand-written component list", problems)
PY

if (( SELF_CHECK_RC != 0 )); then
    fail "structure self-check script exited with code ${SELF_CHECK_RC}"
fi

while IFS=$'\t' read -r kind rest; do
    case "$kind" in
        DETAIL)
            while IFS= read -r line; do
                log "     $line"
            done <<< "$rest"
            ;;
        CHECK)
            rest="${rest#*$'\t'}"
            title="${rest%$'\t'*}"
            ok="${rest##*$'\t'}"
            if [[ "$ok" == "1" ]]; then
                pass "$title"
            else
                fail "$title"
            fi
            ;;
    esac
done < "$REPORT"

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -eq 0 ]]; then
    log "Project structure is consistent"
    exit 0
fi
exit 1
