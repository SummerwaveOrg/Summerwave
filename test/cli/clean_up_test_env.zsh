#!/usr/bin/env zsh

# clean_up_test_env.zsh
# 删掉手工测试环境（SUMMERWAVE_TEST_ROOT 指向的目录，或命令行给的那个）。
#
# 为什么只认 /tmp：这个路径由调用方随便 export，手滑成 $HOME 或 / 时 rm -rf 的
# 代价不可逆。判断必须在**规范化之后**做 —— /tmp 在 macOS 上是 /private/tmp 的
# 符号链接，而 `/tmp/../etc` 这种写法按原样字符串看「也在 /tmp 里」。
#
# 用法：
#   clean_up_test_env.zsh [--dry-run] [ROOT]
#
#   ROOT 缺省取 $SUMMERWAVE_TEST_ROOT；两种都没给就报错退出。

set -eEuo pipefail

usage() {
  cat <<'EOF'
Usage: clean_up_test_env.zsh [--dry-run] [ROOT]

Remove the manual test environment directory. ROOT defaults to
$SUMMERWAVE_TEST_ROOT. Only directories under /tmp are ever removed.

Options:
  -n, --dry-run   print what would be removed, remove nothing
  -h, --help      show this help
EOF
}

dry_run=false
root=""

while (( $# > 0 )); do
  case $1 in
    -n|--dry-run)
      dry_run=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      print -u2 -- "Unknown option: $1"
      usage >&2
      exit 2
      ;;
    *)
      if [[ -n $root ]]; then
        print -u2 -- "Error: only one root may be given"
        exit 2
      fi
      root=$1
      ;;
  esac
  shift
done

if (( $# > 0 )); then
  print -u2 -- "Error: unexpected argument: $1"
  exit 2
fi

if [[ -z $root ]]; then
  root=${SUMMERWAVE_TEST_ROOT:-}
fi
if [[ -z $root ]]; then
  print -u2 -- "Fatal: no test root given (pass ROOT or set SUMMERWAVE_TEST_ROOT)"
  exit 1
fi

# :A resolves the path: absolute, symlinks followed, ".." folded. Any check on the
# raw string can be fooled by /tmp/../etc, so decide on the resolved path only.
real=${root:A}
case $real in
  /tmp/?*|/private/tmp/?*)
    ;;
  *)
    print -u2 -- "Refusing: not a directory under /tmp: $root (resolved: $real)"
    exit 1
    ;;
esac

if [[ ! -e $real ]]; then
  print -- "Nothing to remove: $real"
  exit 0
fi

if [[ ! -d $real ]]; then
  print -u2 -- "Refusing: not a directory: $real"
  exit 1
fi

if $dry_run; then
  print -- "Would remove: $real"
  exit 0
fi

print -- "Removing: $real"
rm -rf -- "$real"
print -- "Removed: $real"
