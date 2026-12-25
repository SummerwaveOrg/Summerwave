#!/bin/bash

# configpath_test.bash
# Install root resolution regression (offline: no network, no real /opt or ${HOME}):
#   the install root is hard-wired (config/platforminfo.py's default_prefix()),
#   there is no config file, no candidate directory and no environment override;
#   MACWAVE_TEST does one thing only: map that absolute path into the test root.
#   The version is read only from <prefix>/var/config.sh inside the tree.
#
# Language: wave picks Chinese from the locale / system preferred language, so
# English assertions drift with the developer's system language. Pin English
# here; the language-specific uilang_test.bash sets its own value.

set -eEuo pipefail
set -x

unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8

TEST_DIR="/tmp/sw_configpath_test"
RESULTS="$TEST_DIR/results/configpath_test.log"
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
CONFIGPATHS_PY="$REPO_DIR/config/configpaths.py"

if [[ ! -f "$CONFIGPATHS_PY" ]]; then
    log "Error: configpaths.py not found at $CONFIGPATHS_PY"
    exit 1
fi

section "Install root resolution"

TMP_ROOT="$(mktemp -d)"
cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

if MACWAVE_TEST="$TMP_ROOT" python3 - "$CONFIGPATHS_PY" << 'PYEOF'
import importlib.util
import sys
from pathlib import Path

# configpaths imports envvar / platforminfo from the same directory, so that
# directory must be on sys.path -- in production lib/wave.py does this.
sys.path.insert(0, str(Path(sys.argv[1]).parent))

spec = importlib.util.spec_from_file_location('configpaths_module', sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

import platforminfo

# 1) hard-wired path; MACWAVE_TEST only maps it into the test root
root = module.TEST_ROOT
assert root is not None
expected = root / platforminfo.default_prefix().lstrip("/")
assert module.load_prefix() == expected, (module.load_prefix(), expected)

# 2) the whole candidate-directory and config-file machinery no longer exists
for gone in ("SYSTEM_CONFIG_DIR", "USER_CONFIG_DIR", "config_dir_candidates",
             "find_config_dir", "CONFIG_FILE_NAME", "VERSION_FILE"):
    assert not hasattr(module, gone), gone

# 3) a config file anywhere does not change the install root
(root / "opt" / "macwave_config").mkdir(parents=True)
(root / "opt" / "macwave_config" / "config.json").write_text('{"prefix": "/tmp/elsewhere"}')
assert module.load_prefix() == expected

# 4) state dir: var/config.sh present means it is that dir, absent means none
base = expected
assert module.internal_state_dir() is None
(base / "var").mkdir(parents=True)
(base / "var" / "config.sh").write_text(
    "# comment\nMACWAVE_VERSION='1.2.3'\nMACWAVE_BUILD='9ABC'\n")
assert module.internal_state_dir() == base / "var"
assert module.installed_version() == "1.2.3"
assert module.installed_build() == "9ABC"

# 5) without a version in the state file the result is None, not "unknown"
(base / "var" / "config.sh").write_text("MACWAVE_INSTALLED_AT='2026-01-01T00:00:00Z'\n")
assert module.installed_version() is None
assert module.installed_build() is None

print('install root is fixed and state is read from var/config.sh')
PYEOF
then
    pass "fixed install root / test root mapping / state reading"
else
    fail "install root resolution"
fi

section "Test root: SUMMERWAVE_TEST and SUMMERWAVE_TEST_ROOT are synonyms"

# Within one prefix _TEST takes priority over _TEST_ROOT; legacy prefixes
# (MACWAVE_ / LINUXWAVE_) are recognised in both spellings.
if python3 - "$CONFIGPATHS_PY" << 'PYEOF'
import importlib.util
import os
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]).parent))


def root_name(environ):
    """Ask test_root_name() under the given environment (module state is reset)."""
    saved = dict(os.environ)
    try:
        for key in list(os.environ):
            if key.endswith("_TEST") or key.endswith("_TEST_ROOT"):
                del os.environ[key]
        os.environ.update(environ)
        spec = importlib.util.spec_from_file_location('configpaths_module', sys.argv[1])
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module.test_root_name(), module.TEST_ROOT
    finally:
        os.environ.clear()
        os.environ.update(saved)


def box():
    return Path(tempfile.mkdtemp(prefix="mwc-root-")).resolve()


a, b, c, d, e, f, g, h = (box() for _ in range(8))
cases = [
    ({"SUMMERWAVE_TEST": str(a)}, "SUMMERWAVE_TEST", a),
    ({"SUMMERWAVE_TEST_ROOT": str(b)}, "SUMMERWAVE_TEST_ROOT", b),
    ({"MACWAVE_TEST_ROOT": str(c)}, "MACWAVE_TEST_ROOT", c),
    ({"LINUXWAVE_TEST_ROOT": str(d)}, "LINUXWAVE_TEST_ROOT", d),
    # within one prefix _TEST wins
    ({"SUMMERWAVE_TEST": str(e), "SUMMERWAVE_TEST_ROOT": str(f)}, "SUMMERWAVE_TEST", e),
    # the new prefix wins over the old one
    ({"SUMMERWAVE_TEST_ROOT": str(g), "MACWAVE_TEST": str(h)}, "SUMMERWAVE_TEST_ROOT", g),
    # neither set: default name, TEST_ROOT is None
    ({}, "SUMMERWAVE_TEST", None),
]
for environ, expected_name, expected_root in cases:
    name, resolved = root_name(environ)
    assert name == expected_name, (environ, name, expected_name)
    assert resolved == expected_root, (environ, resolved, expected_root)

print("test root aliases ok")
PYEOF
then
    pass "SUMMERWAVE_TEST / SUMMERWAVE_TEST_ROOT (including legacy prefixes) are recognised"
else
    fail "test root alias resolution is wrong"
fi

section "Unknown platform: no install root guess"

if python3 - "$CONFIGPATHS_PY" << 'PYEOF'
import importlib.util
import sys
from pathlib import Path

sys.path.insert(0, str(Path(sys.argv[1]).parent))

# Simulate an unknown platform: platforminfo reads sys.platform at import time
sys.platform = "freebsd12"
import platforminfo

assert not platforminfo.supported()
for fn in (platforminfo.host_os_name, platforminfo.default_prefix, platforminfo.bottle_tag):
    try:
        fn()
    except platforminfo.UnsupportedPlatform:
        pass
    else:
        raise AssertionError(f"{fn.__name__} did not raise")

spec = importlib.util.spec_from_file_location('configpaths_module', sys.argv[1])
module = importlib.util.module_from_spec(spec)
try:
    spec.loader.exec_module(module)
except platforminfo.UnsupportedPlatform:
    pass
else:
    raise AssertionError("configpaths did not raise on an unknown platform")

print("platform errors ok")
PYEOF
then
    pass "unknown platform: platforminfo / load_prefix raise, no install root is chosen"
else
    fail "unknown platform was silently mapped to some install root"
fi

RC=0
OUT=$(MACWAVE_TEST="$TMP_ROOT" python3 - "$REPO_DIR/lib/wave.py" << 'PYEOF' 2>&1
import runpy
import sys

wave_py = sys.argv[1]
sys.platform = "freebsd12"
sys.argv = ["wave", "--prefix"]
runpy.run_path(wave_py, run_name="__main__")
PYEOF
) || RC=$?
if [[ "$RC" -eq 2 ]] && [[ "$OUT" == *"not recognised"* ]]; then
    pass "CLI (wave): unknown platform prints an error and exits 2"
else
    fail "wave behaves wrongly on an unknown platform (rc=${RC}): $OUT"
fi

log "===CONTENT==="
log "Passed: $PASSED"
log "Failed: $FAILED"
if [[ "$FAILED" -ne 0 ]]; then
    exit 1
fi
