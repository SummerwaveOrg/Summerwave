#!/bin/bash

# net_policy_test.bash
# Transport-layer contract -- "make a request" is only allowed to go through one
# policy.
#
# Why this is needed: `--skip-ssl` and the three timeout tiers exist in the
# library, but a missing use at a call site reads perfectly normal in code and
# only shows up against a self-signed cert or a slow network. Version 4.1.5
# fixed three "parsed but not applied" bugs at once, all of this class;
# `--skip-ssl` originally only covered payload downloads. People cannot be
# relied on to remember, and random tests do not hit it reliably, so this uses
# an AST to make "every request site carries the policy" a hard requirement.
#
# Why AST instead of grep: request calls are commonly split across lines
#
#     response = requests.get(url, timeout=...,
#                             **tls.request_kwargs())
#
# Regexes miss or misjudge these, and comments or printed text such as
# `echo "...curl..."` get picked up by grep as real calls. An AST only looks
# at real call nodes; comments, strings and printed text naturally do not
# count.
#
# Only the shipped directories (lib/pkg/surfboard) are scanned: scripts/ are
# developer tools and do not take part in `--skip-ssl` semantics on user
# machines; binding them in would only create unrelated failures.

set -eEuo pipefail
set -x

# Language: wave picks Chinese from the locale / system preferred language, so
# English assertions drift with the developer's system language. Pin English
# here; the language-specific uilang_test.bash sets its own value.
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_net_policy_test"
RESULTS="$TEST_DIR/results/net_policy_test.log"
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

section "Transport-layer contract"

REPORT="$(mktemp "${TMPDIR:-/tmp}/macwave-net-policy.XXXXXX")"
trap 'rm -f "$REPORT"' EXIT

python3 - "$REPO_DIR" > "$REPORT" <<'PY'
import ast
import pathlib
import sys

repo = pathlib.Path(sys.argv[1]).resolve()

# Single source of component directories; the scan covers "the directories
# shipped to user machines".
SHIPPED_DIRS = [line.split("#", 1)[0].strip()
                for line in (repo / "scripts" / "components.txt")
                .read_text(encoding="utf-8").splitlines()]
SHIPPED_DIRS = [name for name in SHIPPED_DIRS if name]
REQUEST_METHODS = {"get", "post", "put", "patch", "delete", "head", "request"}
SHELL_FILES = [path for directory in SHIPPED_DIRS
               for path in sorted((repo / directory).glob("*.sh"))]
SHELL_FILES.append(repo / "scripts" / "update_commands.template.sh")


def rel(path):
    return str(path.relative_to(repo))


def py_files():
    for directory in SHIPPED_DIRS:
        for path in sorted((repo / directory).rglob("*.py")):
            if "__pycache__" in path.parts:
                continue
            yield path


def parse(path):
    return ast.parse(path.read_text(encoding="utf-8"), filename=str(path))


def has_policy(keywords, want):
    """Does it have `**tls.<want>()` or `**<want>`?"""
    for keyword in keywords:
        if keyword.arg is not None:      # named args do not count, must be ** expansion
            continue
        value = keyword.value
        if isinstance(value, ast.Call):
            func = value.func
            name = func.attr if isinstance(func, ast.Attribute) else getattr(func, "id", "")
            if name == want:
                return True
        elif isinstance(value, ast.Name) and value.id.endswith(want):
            return True
    return False


def check_requests():
    problems = []
    for path in py_files():
        for node in ast.walk(parse(path)):
            if not isinstance(node, ast.Call):
                continue
            func = node.func
            if (isinstance(func, ast.Attribute) and func.attr in REQUEST_METHODS
                    and isinstance(func.value, ast.Name) and func.value.id == "requests"):
                if not has_policy(node.keywords, "request_kwargs"):
                    problems.append(f"{rel(path)}:{node.lineno} "
                                    f"requests.{func.attr}(...) lacks **tls.request_kwargs()")
    return problems


def check_urlopen():
    problems = []
    for path in py_files():
        for node in ast.walk(parse(path)):
            if not isinstance(node, ast.Call):
                continue
            func = node.func
            is_urlopen = (isinstance(func, ast.Name) and func.id == "urlopen") or \
                         (isinstance(func, ast.Attribute) and func.attr == "urlopen")
            if is_urlopen and not has_policy(node.keywords, "urlopen_kwargs"):
                problems.append(f"{rel(path)}:{node.lineno} "
                                f"urlopen(...) lacks **tls.urlopen_kwargs()")
    return problems


def check_curl():
    problems = []
    for path in SHELL_FILES:
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            line = line.strip()
            # comments and user-facing command printouts (placeholder <url>)
            # are not real calls
            if line.startswith("#") or "curl -" not in line or "<url>" in line:
                continue
            if "--max-time" not in line and "CURL_LIMITS" not in line:
                problems.append(f"{rel(path)}:{number} curl lacks --max-time or ${{CURL_LIMITS}}")
    # curl assembled in Python (subprocess); whole statements are checked
    # because arguments often span lines. net/curl.py is the only place curl
    # arguments are assembled (base_args calls tls.curl_flags());
    # pkg/pkginstaller.py only calls that central function. Both contain the
    # string "curl", so "curl appears in the function body" cannot be used.
    centralized = {repo / "net" / "curl.py", repo / "pkg" / "pkginstaller.py"}
    for path in py_files():
        if path in centralized:
            continue
        text = path.read_text(encoding="utf-8")
        for node in ast.walk(parse(path)):
            if not isinstance(node, ast.stmt):
                continue
            segment = ast.get_source_segment(text, node) or ""
            # only statements that really launch curl: those starting a child
            # process. Mere mentions of curl (such as doctor's "bundled curl
            # is missing") are not calls and counting them would only force
            # wording changes.
            launches = "subprocess" in segment or "Popen" in segment or "check_output" in segment
            if (launches and ("'curl'" in segment or '"curl"' in segment)
                    and "curl_flags()" not in segment):
                problems.append(f"{rel(path)}:{node.lineno} assembled curl lacks tls.curl_flags()")
    return problems


def check_ssl_switch():
    problems = []
    for path in py_files():
        if path == repo / "net" / "tls.py":
            continue
        for node in ast.walk(parse(path)):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    if alias.name.split(".")[0] in ("ssl", "urllib3"):
                        problems.append(f"{rel(path)}:{node.lineno} imports {alias.name} directly; "
                                        f"the SSL switch belongs only in net/tls.py")
            elif isinstance(node, ast.ImportFrom):
                module = (node.module or "").split(".")[0]
                if module in ("ssl", "urllib3"):
                    problems.append(f"{rel(path)}:{node.lineno} imports {node.module} directly; "
                                    f"the SSL switch belongs only in net/tls.py")
            elif isinstance(node, ast.Call) and any(kw.arg == "verify" for kw in node.keywords):
                problems.append(f"{rel(path)}:{node.lineno} passes verify= directly; "
                                f"only tls.request_kwargs() may do that")
    return problems


CHECKS = [
    ("requests", "every requests call carries **tls.request_kwargs()", check_requests),
    ("urlopen", "every urlopen call carries **tls.urlopen_kwargs()", check_urlopen),
    ("curl", "every curl has a timeout, SSL flags only come from tls.curl_flags()", check_curl),
    ("ssl", "the SSL switch appears only in net/tls.py", check_ssl_switch),
]

for name, title, func in CHECKS:
    problems = func()
    for problem in problems:
        print(f"DETAIL\t{problem}")
    print(f"CHECK\t{name}\t{title}\t{'0' if problems else '1'}")
PY

while IFS=$'\t' read -r kind rest; do
    case "$kind" in
        DETAIL)
            while IFS= read -r line; do
                log "     $line"
            done <<< "$rest"
            ;;
        CHECK)
            name="${rest%%$'\t'*}"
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
    log "All transport-layer contracts hold"
    exit 0
fi
exit 1
