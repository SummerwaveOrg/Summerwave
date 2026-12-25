#!/usr/bin/env zsh

# run.zsh
# 人工与 CI 共用的测试入口：按选择器挑出 test/** 下的脚本，逐个起进程跑，汇总结果。
#
# 面向人工：默认只跑你点名的那些；日志只在失败时保留；可以 -v 实时看输出。
# 面向 CI：加 --ci（--CI 也认）——不给选择器就全跑、超时放宽到 420s、日志总是保留、
# 失败时打 GitHub Actions 注解、标准输入接 /dev/null。
#
# 输出无颜色、无 emoji；退出码 0 = 全过，1 = 有失败，2 = 用法或选择器错误。

set -eEuo pipefail

REPO_DIR=${0:A:h:h}
TEST_DIR=$REPO_DIR/test

usage() {
  cat <<'EOF'
Usage: test/run.zsh [options] <selector>...

Selectors:
  cli/doctor            exact script (extension optional)
  doctor                unique substring of a script name
  cli        cli/       whole group
  install/*reinstall*   glob under test/
  all                   every test script

Options:
  --[cC][iI]           CI mode: no selector means all, timeout 420s, keep logs,
                       GitHub annotations, stdin from /dev/null
  -l, --list           list matching scripts and exit
  -t, --timeout SEC    per-script timeout (default 300, CI 420; 0 = none)
  -x, --stop           stop at the first failure (ignored in CI mode)
  -v, --verbose        stream each script's output
  -L, --logs DIR       log directory (CI default: ${RUNNER_TEMP:-/tmp/sw_run}/ci)
      --keep           keep logs even when everything passes
      --no-skip        do not skip macOS-only scripts on Linux
  -p, --python PATH    Python interpreter (default $PYTHON or python3)
      --env KEY=VALUE  extra environment variable (repeatable)
      --args...        everything after `--` is passed to every selected script
  -h, --help
EOF
}

ci=false
list_only=false
verbose=false
stop_early=false
keep_logs=false
no_skip=false
timeout_sec=""
logs_dir=""
python_bin=${PYTHON:-python3}
typeset -a extra_env extra_args selectors

while (( $# > 0 )); do
  case $1 in
    --[cC][iI]) ci=true ;;
    -l|--list) list_only=true ;;
    -x|--stop) stop_early=true ;;
    -v|--verbose) verbose=true ;;
    --keep) keep_logs=true ;;
    --no-skip) no_skip=true ;;
    -t|--timeout) shift; timeout_sec=${1:-} ;;
    --timeout=*) timeout_sec=${1#--timeout=} ;;
    -L|--logs) shift; logs_dir=${1:-} ;;
    --logs=*) logs_dir=${1#--logs=} ;;
    -p|--python) shift; python_bin=${1:-} ;;
    --python=*) python_bin=${1#--python=} ;;
    --env) shift; extra_env+=("${1:-}") ;;
    --env=*) extra_env+=("${1#--env=}") ;;
    -h|--help) usage; exit 0 ;;
    --) shift; extra_args=("$@"); break ;;
    -*) print -u2 -- "Unknown option: $1"; usage >&2; exit 2 ;;
    *) selectors+=("$1") ;;
  esac
  shift
done

if [[ -z $timeout_sec ]]; then
  if $ci; then timeout_sec=420; else timeout_sec=300; fi
fi
if [[ ! $timeout_sec =~ ^[0-9]+$ ]]; then
  print -u2 -- "Error: --timeout needs a non-negative integer: $timeout_sec"
  exit 2
fi

setopt null_glob
typeset -a all_tests
# ** recurses; macOS ships zsh 5.9 (bash 3.2 has no globstar, which is why the
# bash tests do not use this and the runner is zsh).
all_tests=(
  $TEST_DIR/**/(*_test|test_*).(bash|zsh|py)
)
all_tests=(${(o)all_tests})
all_tests=(${(u)all_tests})

resolve_selector() {
  local selector=$1
  local -a hits
  local cand rel
  if [[ $selector == all ]]; then
    hits=($all_tests)
  elif [[ $selector == *'*'* || $selector == *'?'* || $selector == *'['* ]]; then
    foreach cand ($TEST_DIR/${~selector}(N))
      case $cand in
        *_test.(bash|zsh|py)|*/test_*.(bash|zsh|py)) hits+=($cand) ;;
      esac
    end
  elif [[ $selector == */* ]]; then
    if [[ $selector == */ ]]; then
      hits=($TEST_DIR/${selector%/}/*(N))
      hits=(${hits:#*.DS_Store})
      # 只留下测试脚本（跳过 clean_up 之类的辅助脚本）
      local -a filtered
      foreach cand ($hits)
        case $cand in
          *_test.(bash|zsh|py)|*/test_*.(bash|zsh|py)) filtered+=($cand) ;;
        esac
      end
      hits=($filtered)
    else
      foreach cand ($all_tests)
        rel=${cand#$REPO_DIR/}
        if [[ $rel == test/$selector || $rel == test/$selector.bash ||
              $rel == test/$selector.zsh || $rel == test/$selector.py ||
              $rel == test/${selector}_test.bash || $rel == test/${selector}_test.zsh ||
              $rel == test/${selector}_test.py ]]; then
          hits+=($cand)
        fi
      end
    fi
  elif [[ -d $TEST_DIR/$selector ]]; then
    hits=($(resolve_selector "$selector/"))
  else
    foreach cand ($all_tests)
      [[ ${cand:t} == *$selector* ]] && hits+=($cand)
    end
  fi

  if (( ${#hits} == 0 )); then
    print -u2 -- "Error: no test matches selector: $selector"
    exit 2
  fi
  if (( ${#hits} > 1 )) && [[ $selector != all && $selector != *'/' &&
      $selector != *'*'* && $selector != *'?'* && $selector != *'['* &&
      ! -d $TEST_DIR/$selector ]]; then
    print -u2 -- "Error: ambiguous selector: $selector matches:"
    foreach cand ($hits)
      print -u2 -- "  ${cand#$REPO_DIR/}"
    end
    exit 2
  fi
  print -rl -- "${(@)hits}"
}

if (( ${#selectors} == 0 )); then
  if $ci; then
    selectors=(all)
  else
    print -u2 -- "Error: no selector given (try --list all, or --help)"
    exit 2
  fi
fi

typeset -a selected
foreach selector ($selectors)
  selected+=(${(f)"$(resolve_selector "$selector")"})
end
selected=(${(o)selected})
selected=(${(u)selected})

# 平台专属：与 CI 的 skip 列表同源
typeset -a skip_names
if [ "$(uname -s)" != Darwin ]; then
  skip_names=(sandbox_test.bash prepare_bottle_test.bash relocate_test.bash tls_test.bash)
fi

typeset -a run_list skipped
foreach cand ($selected)
  base=${cand:t}
  if ! $no_skip && (( ${skip_names[(Ie)$base]} > 0 )); then
    skipped+=($cand)
  else
    run_list+=($cand)
  fi
end

if $list_only; then
  foreach cand ($run_list)
    print -r -- "${cand#$REPO_DIR/}"
  end
  foreach cand ($skipped)
    print -r -- "SKIP ${cand#$REPO_DIR/}"
  end
  exit 0
fi

if [[ -z $logs_dir ]]; then
  if $ci; then
    logs_dir=${RUNNER_TEMP:-/tmp/sw_run}/ci
  else
    logs_dir=/tmp/sw_run/$(date +%Y%m%d-%H%M%S)
  fi
fi
rm -rf -- "$logs_dir"
mkdir -p -- "$logs_dir"

run_with_timeout() {
  if (( timeout_sec == 0 )); then
    "$@"
    return
  fi
  if (( $+commands[timeout] )); then
    timeout "$timeout_sec" "$@"
    return
  fi
  if (( $+commands[gtimeout] )); then
    gtimeout "$timeout_sec" "$@"
    return
  fi
  if (( $+commands[perl] )); then
    local rc=0
    perl -e 'alarm shift; exec @ARGV' "$timeout_sec" "$@" || rc=$?
    (( rc == 142 )) && rc=124
    return $rc
  fi
  "$@"
}

passed=0
failed=0
typeset -a failed_list

foreach cand ($skipped)
  print -r -- "SKIP  ${cand#$REPO_DIR/}  (macOS-only)"
end

foreach cand ($run_list)
  rel=${cand#$REPO_DIR/}
  log_file=$logs_dir/${cand:t}.log
  case $cand in
    *.bash) interp=/bin/bash ;;
    *.zsh) interp=${commands[zsh]:-zsh} ;;
    *.py) interp=$python_bin ;;
  esac
  started=$SECONDS
  rc=0
  if $verbose; then
    ( cd "$REPO_DIR" && run_with_timeout env PYTHON="$python_bin" "${extra_env[@]}" "$interp" "$cand" "${extra_args[@]}" < /dev/null ) 2>&1 | tee "$log_file" || rc=$?
  else
    ( cd "$REPO_DIR" && run_with_timeout env PYTHON="$python_bin" "${extra_env[@]}" "$interp" "$cand" "${extra_args[@]}" < /dev/null ) > "$log_file" 2>&1 || rc=$?
  fi
  elapsed=$(( SECONDS - started ))
  if (( rc == 0 )); then
    print -r -- "PASS  $rel  ${elapsed}s"
    passed=$(( passed + 1 ))
  else
    print -r -- "FAIL  $rel  ${elapsed}s  rc=$rc  log: $log_file"
    failed=$(( failed + 1 ))
    failed_list+=("$rel")
    if [[ -n ${GITHUB_ACTIONS:-} ]] && $ci; then
      print -r -- "::error title=FAIL::${rel} (rc=${rc})"
    fi
    if ! $verbose; then
      tail -n 40 -- "$log_file" | sed 's/^/    /'
    fi
    if $stop_early && ! $ci; then
      break
    fi
  fi
end

print -r -- "----------------------------------------"
print -r -- "${#run_list} selected, $passed passed, $failed failed, ${#skipped} skipped"
if (( failed > 0 )); then
  print -r -- "failed:"
  foreach rel ($failed_list)
    print -r -- "  $rel"
  end
fi

if $ci || $keep_logs || (( failed > 0 )); then
  print -r -- "logs: $logs_dir"
else
  rm -rf -- "$logs_dir"
fi

(( failed == 0 ))
