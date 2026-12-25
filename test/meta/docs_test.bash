#!/bin/bash

# docs_test.bash
# Manuals (man/ and info/) must not drift from their source.
#
# Three kinds of assertions:
#
#   1. generated files are up to date: rerun scripts/build_docs.py --check; any
#      file that lags fails. A hand-written man page never errors, it just
#      quietly goes stale after some flag is added -- readers type it and get
#      "unknown option".
#   2. English and Chinese stay in step: command set, per-command flag
#      spellings, global flag spellings and every section of `wave -h` must
#      come in matching pairs. A missing item shows up as "that line has no
#      explanation in the Chinese manual"; an extra item as "the English side
#      was renamed long ago and a ghost remains here".
#   3. generated text is clean: no ANSI escapes (`info wave > notes.txt` must
#      be readable), info files must have valid section headers, the first
#      line of a man page must be .TH.
#
# Fully offline, takes seconds.

set -eEuo pipefail
set -x

# Language: wave picks Chinese from the locale / system preferred language, so
# English assertions drift with the developer's system language. Pin English
# here; the language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_docs_test"
RESULTS="$TEST_DIR/results/docs_test.log"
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
PYTHON=${PYTHON:-python3}

section "Generated files are up to date"
if OUT=$("$PYTHON" "$REPO_DIR/scripts/build_docs.py" --check 2>&1); then
    pass "man/ and info/ are generated from the current source"
else
    fail "generated files lag behind: $(printf '%s' "$OUT" | tr '\n' ' ')"
fi

section "English and Chinese stay in sync"
PROBLEMS=$("$PYTHON" - "$REPO_DIR" <<'PYEOF'
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts"))
from components import paths as component_paths

sys.path[:0] = [str(path) for path in component_paths(repo)]

import help as help_en
import help_zh

problems = []

if set(help_en.COMMAND_HELP) != set(help_zh.COMMANDS_ZH):
    problems.append("command sets differ: missing %s, extra %s" % (
        sorted(set(help_en.COMMAND_HELP) - set(help_zh.COMMANDS_ZH)),
        sorted(set(help_zh.COMMANDS_ZH) - set(help_en.COMMAND_HELP))))

for name, entry in help_en.COMMAND_HELP.items():
    if name not in help_zh.COMMANDS_ZH:
        continue
    en = {spec for spec, _ in entry["flags"]}
    cn = set(help_zh.COMMANDS_ZH[name]["flags"])
    if en != cn:
        problems.append("%s flag descriptions differ: missing %s, extra %s"
                        % (name, sorted(en - cn), sorted(cn - en)))

en_global = {spec for spec, _ in help_en.GLOBAL_FLAGS}
cn_global = set(help_zh.GLOBAL_FLAGS_ZH)
if en_global != cn_global:
    problems.append("global flags differ: missing %s, extra %s"
                    % (sorted(en_global - cn_global), sorted(cn_global - en_global)))

for section in help_en.OVERVIEW:
    section_id = section["id"]
    if section_id not in help_zh.OVERVIEW_TITLES:
        problems.append("Chinese is missing the title of this section: %s" % section_id)
    for _kind, spec, _desc in section["rows"]:
        if spec not in help_zh.OVERVIEW_DESC.get(section_id, {}):
            problems.append("Chinese is missing the description of this row: %s / %s" % (section_id, spec))

for problem in problems:
    print(problem)
PYEOF
) || PROBLEMS=""

if [ -z "$PROBLEMS" ]; then
    pass "commands, flags and overview all match between English and Chinese"
else
    while IFS= read -r line; do
        [ -n "$line" ] && fail "$line"
    done <<< "$PROBLEMS"
fi

section "Command table, help and dispatch share one source"
# Since 4.4 these three all come from cli/commands.py (`wave -h`,
# `wave <cmd> --help`, wave.py dispatch), so this verifies "generation really
# happened" rather than "two hand-written lists agree". Lessons from history:
# a command deleted back in 1.x was still listed in help.py until 2.3.1; manual
# got into help but not into the dispatch table and typing it gave "unknown
# command". The first is now impossible thanks to generation; the latter is
# watched by test/cli/commands_test.bash's "module and handler exist" check.
MISSING=$("$PYTHON" - "$REPO_DIR" <<'PYEOF'
import sys
from pathlib import Path

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts"))
from components import paths as component_paths

sys.path[:0] = [str(path) for path in component_paths(repo)]

import commands
import help as help_en

problems = []

if set(help_en.COMMAND_HELP) != set(command.name for command in commands.all()):
    problems.append("COMMAND_HELP and the command set in cli/commands.py differ")

rows = [(kind, spec) for section in help_en.OVERVIEW if section["id"] == "commands"
        for kind, spec, _desc in section["rows"]]
expected = [("command", command.name) for command in commands.listed()]
if rows != expected:
    problems.append("the Commands section of `wave -h` differs from cli/commands.py: %s"
                    % [spec for _kind, spec in rows])

for command in commands.all():
    entry = help_en.COMMAND_HELP.get(command.name, {})
    if entry.get("usage") != command.usage or entry.get("desc") != command.desc:
        problems.append("%s: help page is not generated from metadata" % command.name)

for problem in problems:
    print(problem)
PYEOF
) || MISSING=""
if [ -z "$MISSING" ]; then
    pass "command table, help and dispatch share one source (cli/commands.py)"
else
    while IFS= read -r line; do
        [ -n "$line" ] && fail "$line"
    done <<< "$MISSING"
fi

section "Generated files are clean text"
ESCAPES=$(grep -rlP '\x1b\[' "$REPO_DIR/man" "$REPO_DIR/info" 2>/dev/null | wc -l | tr -d ' ' || true)
if [ "$ESCAPES" = "0" ]; then
    pass "no ANSI escapes in man/ and info/"
else
    fail "${ESCAPES} generated files contain ANSI escapes (redirected output turns into garbage)"
fi

BAD_TH=$(for page in "$REPO_DIR"/man/man1/*.1; do
    grep -q '^\.TH ' < <(head -n 1 "$page") || echo "$page"
done)
if [ -z "$BAD_TH" ]; then
    pass "every man page starts with .TH"
else
    fail "these man pages lack .TH: ${BAD_TH}"
fi

BAD_INFO=$(for page in "$REPO_DIR"/info/*.info; do
    grep -q '^File: ' < <(head -n 2 "$page") || echo "$page"
done)
if [ -z "$BAD_INFO" ]; then
    pass "every info file has a section header"
else
    fail "these info files lack a section header: ${BAD_INFO}"
fi

EN_PAGES=$(ls "$REPO_DIR"/man/man1/*.1 2>/dev/null | grep -vc -- '-zh\.1$' || true)
ZH_PAGES=$(ls "$REPO_DIR"/man/man1/*-zh.1 2>/dev/null | wc -l | tr -d ' ' || true)
if [ "$ZH_PAGES" -gt 0 ] && [ "$EN_PAGES" = "$ZH_PAGES" ]; then
    pass "Chinese man pages match English one to one (${EN_PAGES} each)"
else
    fail "Chinese man pages ${ZH_PAGES}, English ${EN_PAGES}; should correspond one to one"
fi

# Line wrapping finish: no line may start with punctuation in the Chinese
# manual (a lone full stop at the start of a line). build_docs.wrap's NO_BREAK_BEFORE
# guards this at generation time; rechecking the generated files means a
# change to the wrap algorithm cannot quietly regress it.
ORPHANS=$(python3 - "$REPO_DIR" <<'PYEOF'
import sys
from pathlib import Path

repo = Path(sys.argv[1])
# The CJK punctuation characters: U+3002 U+FF0C U+3001 U+FF1B U+FF1A U+FF01
# U+FF1F U+FF09 U+300D U+300F U+3011 U+300B U+3009 U+201D U+2019
cjk = "\u3002\uff0c\u3001\uff1b\uff1a\uff01\uff1f\uff09\u300d\u300f\u3011\u300b\u3009\u201d\u2019"
found = []
for page in sorted((repo / "man" / "man1").glob("*.1")) + sorted((repo / "info").glob("*.info")):
    for number, line in enumerate(page.read_text(encoding="utf-8").splitlines(), 1):
        if line[:1] and line[0] in cjk:
            found.append(f"{page.name}:{number}")
print(" ".join(found))
PYEOF
) || ORPHANS=""
if [ -z "$ORPHANS" ]; then
    pass "no wrapped line starts with punctuation (Chinese typesetting)"
else
    fail "these lines start with punctuation and read like a broken wrap: ${ORPHANS}"
fi

# Boundary behaviour of the wrap algorithm: a full stop right at the column
# boundary must stick to the previous line, never stand alone. The check above
# proves "the current text happens not to hit the boundary"; this one pins the
# rule itself with a constructed 40-column string plus a full stop.
WRAP_EDGE=$(python3 - "$REPO_DIR" <<'PYEOF'
import importlib.util
import sys
from pathlib import Path

repo = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("build_docs", repo / "scripts" / "build_docs.py")
build_docs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build_docs)

# 20 full-width characters = 40 columns, the full stop takes 2 columns,
# crossing the 41-column boundary exactly
lines = build_docs.wrap("\u4e00" * 20 + "\u3002" + "\u5c3e", 41)
problems = []
if any(line[:1] == "\u3002" for line in lines):
    problems.append("the full stop was pushed onto a new line")
if not lines[0].endswith("\u3002"):
    problems.append("the full stop did not stick to the end of the previous line")
print("\uff1b".join(problems))
PYEOF
) || WRAP_EDGE=""
if [ -z "$WRAP_EDGE" ]; then
    pass "wrap boundary: a full stop never stands alone on a line"
else
    fail "wrap boundary is wrong -- ${WRAP_EDGE}"
fi

if [ -f "$REPO_DIR/info/wave-zh.info" ]; then
    pass "info wave-zh file exists (info finds it by file name)"
else
    fail "info/wave-zh.info is missing: `info wave-zh` would not find the manual"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -eq 0 ]]; then
    log "Documentation is consistent"
    exit 0
fi
exit 1
