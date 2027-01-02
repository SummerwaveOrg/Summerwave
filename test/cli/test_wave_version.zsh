#!/usr/bin/env zsh

set -eEuo pipefail
set -x

TEST_DIR="/tmp/sw_test"
RESULTS="$TEST_DIR/results/wave_version_test.log"

mkdir -p "$TEST_DIR/results"

log() { printf '%s\n' "$1" | tee -a "$RESULTS"; }
section() { log "=== $1 ==="; }

PASSED=0
FAILED=0
pass() { log "PASS: $1"; PASSED=$((PASSED + 1)); }
fail() { log "FAIL: $1"; FAILED=$((FAILED + 1)); }

# Return 124 on timeout; otherwise the command's own exit code
run_timeout() {
  local secs=$1; shift

  if (( $+commands[timeout] )); then
    timeout "$secs" "$@"

  elif (( $+commands[gtimeout] )); then
    gtimeout "$secs" "$@"

  elif (( $+commands[perl] )); then
    perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
    local rc=$?
    (( rc == 142 )) && return 124
    return $rc

  else
    local pid watcher rc
    "$@" & pid=$!
    ( sleep "$secs"; kill -TERM $pid 2>/dev/null ) & watcher=$!
    wait $pid; rc=$?
    kill $watcher 2>/dev/null
    wait $watcher 2>/dev/null
    (( rc == 143 )) && return 124
    return $rc
  fi
}

# macOS 实际使用时经常遇到 `wave -V` 很长时间都不返回结果，
# 所以这里测试看看什么情况
section "wave -V --raw --test"
foreach i (1 2 3)
  rc=0
  set +x
  get_version_out=$(run_timeout 5 /bin/bash $HOME/Projects/SummerwaveOrg/Summerwave/lib/wave -V --raw --test 2>/dev/null) || rc=$?
  set -x

  if (( rc == 124 )); then
    fail "Timeout during iteration ${i} test"
    break
  elif (( rc != 0 )); then
    fail "wave_version_test exited with unknown code ${rc} during iteration ${i} test"
    break
  elif ! [[ "$get_version_out" =~ ^Summerwave\ [0-9]+\.[0-9]+\.[0-9]+@[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{4}Z$ ]]; then
    fail "unknown output '${get_version_out}' during iteration ${i} test"
    break
  else
    pass "wave_version_test passed (iteration ${i})"
  fi
end

section "Summary"
log "Passed: $PASSED"
log "Failed: $FAILED"

if (( FAILED != 0 )); then
  exit 1
fi

# 特例：exit 2 是低速度警告（未超时）
if (( SECONDS >= 3 )); then
  log "Low speed: $SECONDS seconds!"
  exit 2
fi

log "All wave version checks passed"
