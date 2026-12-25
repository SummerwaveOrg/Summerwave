#!/usr/bin/env zsh

set -eEuo pipefail
set -x

SUMMERWAVE_TEST_ROOT="/tmp/sw_test"

rm -rf /tmp/sw_test

# macOS 实际使用时经常遇到 `wave -V` 很长时间都不返回结果，
# 所以这里测试看看什么情况
foreach test_get_wave_version (1 2 3)
    get_version_out=$(wave -V)
    
