#!/usr/bin/env zsh

set -eEuo pipefail
set -x

TEST_DIR="/tmp/sw_test"

rm -rf "$TEST_DIR"
mkdir -p "$TEST_DIR/results"

# 返回 124 = 超时；否则是命令自己的退出码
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
foreach i (1 2 3)
  rc=0
  get_version_out=$(run_timeout 5 /bin/bash $HOME/Projects/SummerwaveOrg/Summerwave/lib/wave -V --raw --test 2>/dev/null) || rc=$?

if (( rc == 124 )); then
  echo -e "===Test get wave version===\nError: Timeout during no.${i} test\n" > "$TEST_DIR/results/wave_version_test.log"
  break
elif (( rc != 0 )); then
  echo -e "===Test get wave version===\nError: wave_version_test exited with unknown code ${rc} during no.${i} test\n" > "$TEST_DIR/results/wave_version_test.log"
  break
elif ! [[ "$get_version_out" =~ ^Summerwave\ [0-9]+\.[0-9]+\.[0-9]+@[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{4}Z$ ]]; then
  echo -e "===Test get wave version===\nError: unknown output '${get_version_out}' during no.${i} test\n" > "$TEST_DIR/results/wave_version_test.log"
  break
else
  echo -e "===Test get wave version===\nSuccess: wave_version_test passed." > "$TEST_DIR/results/wave_version_test.log"
fi > "$TEST_DIR/results/wave_version_test.log"
end
