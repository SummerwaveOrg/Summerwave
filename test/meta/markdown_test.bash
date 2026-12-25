#!/bin/bash

# markdown_test.bash
# Structural problems in Markdown -- only the two that really hurt readers:
#
#   1. relative links pointing at missing files. Documents reference each
#      other, and when the referenced side is renamed or moved nothing tells
#      you. This caught a real case: docs/WHY-UPDATE.md pointed at
#      ../history/..., while that history document actually lives in another
#      repository.
#   2. unbalanced code fences. One missing ``` turns everything after the
#      fence into a continuation of the code block -- rendered as a long grey
#      slab, yet the source looks completely normal.
#
# Why not markdownlint: measured, this repository has 331 unlabelled fences
# (lots of terminal output examples, which should not carry a language) and 17
# deliberately skipped heading levels, so two core rules would have to be
# disabled. What is left (trailing whitespace, final newline) pre-commit
# already covers, with almost zero added value. One targeted check beats
# importing a rule set that is mostly disabled.

set -eEuo pipefail
set -x

# Language: wave picks Chinese from the locale / system preferred language, so
# English assertions drift with the developer's system language. Pin English
# here; the language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_markdown_test"
RESULTS="$TEST_DIR/results/markdown_test.log"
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

section "Markdown structure"

set +x
RC=0
OUT=$(python3 - "$REPO_DIR" <<'PY'
import pathlib
import re
import sys

repo = pathlib.Path(sys.argv[1])

# Early pseudocode, personal drafts, template directories: not documents for
# readers
SKIP_PARTS = {".Pseudocode", "notes", ".templates", ".git", "node_modules"}

# Only regular files: a *.md symlink pointing at a directory is not a document
files = sorted(
    p for p in repo.rglob("*.md")
    if p.is_file() and not (set(p.relative_to(repo).parts) & SKIP_PARTS)
)

problems = []

for path in files:
    text = path.read_text()
    rel = path.relative_to(repo)

    # 1) fence pairing: the count of triple-backtick and triple-tilde fences must each be even
    fences = (chr(96) * 3, chr(126) * 3)
    for marker in fences:
        count = sum(1 for line in text.splitlines() if line.strip().startswith(marker))
        if count % 2:
            problems.append(f"{rel}: '{marker}' fence count is odd ({count}), one closing marker missing")

    # 2) relative links must point at existing files
    for match in re.finditer(r"\[[^\]]*\]\(([^)]+)\)", text):
        target = match.group(1).strip()
        # external links, pure anchors and template placeholders are not files
        if re.match(r"^(https?:|mailto:|#|\{|<)", target):
            continue
        # strip anchor and query string
        candidate = target.split("#", 1)[0].split("?", 1)[0]
        if not candidate:
            continue
        # links may contain escapes or percent encoding; this repo has none,
        # so skip rather than false-positive
        if "%" in candidate:
            continue
        resolved = (path.parent / candidate).resolve()
        if not resolved.exists():
            problems.append(f"{rel}: link points at a missing file {target}")

if problems:
    for problem in problems:
        print(f"FAIL {problem}")
else:
    print(f"OK {len(files)} documents, fences paired, relative links valid")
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
    pass "documents have paired fences and all relative links open"
else
    fail "document structure has problems; see each item above"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -eq 0 ]]; then
    log "All markdown checks passed"
    exit 0
fi
exit 1
