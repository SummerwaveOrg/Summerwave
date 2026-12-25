#!/usr/bin/env python3

# args.py
# 顶层命令行处理：早期参数、公共旗标、命令分发、未知输入。
#
# wave.py 只做入口该做的事（定位安装树、注入 sys.path、环境与依赖自检），
# argv 怎么认、命令怎么分派都在这里。
#
# 分层（不要越界）：
#   cli/flags.py   词法：一个词怎么拆成旗标名（纯函数，不打印、不退出）
#   cli/args.py    ★ 本文件：早期参数（-V / --prefix）、分发、未知输入
#   cli/common.py  公共旗标的解析与校验（由本文件在分发前调用）
#   cli/silent.py  -s / -S 的剥离与应用
#   各 handler      只解析自己的业务参数与白名单

import importlib
import sys

import flags as flags_module
import silent
import suggest as suggest_module


ARGUMENTS = {
    "-h":          "help",
    "--help":      "help",
    "--help-all":  "help",
    "help-all":    "help",
    "-V":          "help",
    "--version":   "help",
}


def verbose_requested(argv):
    # 只能按 argv 判断：check_dependencies 与顶层 import 都在分发之前，
    # 那时 common.parse 还没跑，拿不到 options.verbose。
    try:
        found = flags_module.tokens(argv, flags_module.VALUE_FLAGS)
        return "-v" in found or "--verbose" in found
    except Exception:
        return "-v" in argv or "--verbose" in argv


def handle_keyboard_interrupt(exc_type=None, exc=None, tb=None, argv=None):
    words = sys.argv[1:] if argv is None else argv
    if verbose_requested(words):
        import traceback
        if exc_type is not None:
            traceback.print_exception(exc_type, exc, tb)
        else:
            traceback.print_exc()
    else:
        print()
        print("🌊 Operation cancelled by user.")
    sys.exit(130)


def install_interrupt_handler():
    # SIGINT 可能落在 main() 之前（顶层 import、check_dependencies 里的
    # `import requests` 等），那条路径到不了 __main__ 里的 try。
    # 在启动最前面装一层钩子，把栈回溯收起来；只有 -v/--verbose 时才打印。
    def _excepthook(exc_type, exc, tb):
        if issubclass(exc_type, KeyboardInterrupt):
            handle_keyboard_interrupt(exc_type, exc, tb)
        sys.__excepthook__(exc_type, exc, tb)

    sys.excepthook = _excepthook


def without_test_flag(words):
    """把 `--test` 从 argv 里摘掉。

    `--test` 是开发 / 测试开关，只影响 configerror 的「这是不是 git 检出」检查
    （它自己看 sys.argv，见 config/configerror.py 的 check_environment）。
    各命令的旗标白名单里没有它，留着会被当成未知旗标。
    """
    return [word for word in words if word != "--test"]


def handle_early(argv):
    # `-V` / `--version` 是图形界面的探活命令：它不需要语言、网络或第三方依赖。
    # 必须在分发时的 detect_lang() 之前返回 —— 那条路会调用 `defaults`，而
    # cfprefsd 偶发卡住时，`wave -V` 会跟着一起卡住。也不走 check_dependencies：
    # 版本号本身只需要标准库，依赖坏了反而更应该能报出版本。
    words = without_test_flag(argv)
    lead, _silent_flag, _show_error = silent.strip(words)
    if lead and lead[0] == "--raw":
        # `--raw` 放前面与放后面等价（`wave --raw -V` == `wave -V --raw`）。
        lead = lead[1:]
    first_word = lead[0] if lead else (words[0] if words else "")
    if first_word in ("-V", "--version"):
        if "--raw" in words:
            # 与其它命令的 --raw 同一条规则：不带表情符号、不带颜色。
            silent.set_raw(True)
            silent.raw_output()
        from help import print_version
        print_version(" ".join(words))
        sys.exit(0)

    # `--prefix` 与 Homebrew 的 `brew --prefix` 对齐：由 prefix.py 直接处理并退出。
    if first_word == "--prefix":
        if "--raw" in words:
            silent.set_raw(True)
            silent.raw_output()
        from prefix import handle_prefix
        sys.exit(handle_prefix(" ".join(words)))


def _resolve_lang(words):
    """界面语言：--zh / --en 强制；否则按 locale 探测。

    探测要读 macOS 的 `defaults`，cfprefsd 偶发卡住时它会长时间不返回。
    所以只在真要打印帮助/报错时才调用 —— `-V`、`wave version`、`install`
    这些不需要语言。
    """
    if "--zh" in words:
        return "zh"
    if "--en" in words:
        return "en"
    from uilang import detect_lang
    return detect_lang()


def dispatch(argv):
    import commands as commands_module

    words = list(argv)
    commands = commands_module.dispatch_table()

    # 1. 无任何输入
    if not words:
        from help import print_custom_help
        print_custom_help(_resolve_lang(words))
        sys.exit(0)

    # 先算一次静默状态：下面「命令不存在」的分支也要用它，
    # 而 words 的正式剥离发生在 commands 分支内（那里的 words 才是给 handler 的）。
    #
    # 取首词也从剥离后的副本里取：`wave -s update jq` 里的 -s 是全局旗标，
    # 不该被当成命令名报「unknown command: -s」。
    lead, is_silent, _show_error = silent.strip(words)
    if lead and lead[0] == "--raw":
        # 与 handle_early 同一条规则：`--raw` 放前面与放后面等价（`wave --raw prefix`）。
        lead = lead[1:]
    FirstWord = lead[0] if lead else words[0]

    # 2. 参数优先
    if FirstWord in ARGUMENTS:
        if FirstWord in ("-h", "--help", "--help-all", "help-all"):
            from help import print_custom_help, wants_help_all
            show_all = (FirstWord in ("--help-all", "help-all")
                        or wants_help_all(words))
            print_custom_help(_resolve_lang(words), show_all=show_all)
        elif FirstWord in ("-V", "--version"):
            # `wave -V --json` 与 `wave version --json` 是同一份输出：
            # 图形界面多半是拿 `-V` 探活的，它也该能一次问全。
            from help import print_version
            if "--raw" in words:
                silent.set_raw(True)
                silent.raw_output()
            print_version(" ".join(words))
        sys.exit(0)

    # 3. 命令分发
    if FirstWord in commands:
        # 公共旗标（--proxy / --skip-ssl / 三档超时 / -v / -C …）只解析一次，
        # 入口是 cli/common.py —— 各 handler 拿到的值、报错文案与退出码因此一致。
        # 解析放在分发之前：取值不合法时，任何命令都是同一句错，而不是「install 报错、
        # selfupdate 当作没写」。handler 里再 parse 一次是幂等的。
        import common
        options = common.parse(words)

        # `--proxy` 必须对这条命令的**所有**请求生效，不只是下载包体那一步。
        # 做法是把值写进进程环境（HTTPS_PROXY 等），因为 requests（trust_env 默认开）、
        # urllib 与 bash 子脚本里的 curl 都读环境变量 —— 一处生效，全部覆盖。
        # 这一步放在分发之前：任何 handler 及其子进程都继承这份环境。
        common.apply_proxy(options)

        # `-y / --yes`：三处询问统一按「同意」处理。设置点只有这里一处，
        # 各 handler 一律问 cli/consent.py，不自己再看命令行（见那个模块的说明）。
        import consent
        consent.configure(options.assume_yes, refuse=options.assume_no)

        # 用户级设置文件（`wave mirror set …` 写的那份）在这里补进环境变量：
        # 之后的每个模块、每个 bash 子脚本、每个 curl 都从环境变量读地址，一处生效。
        # 真正的环境变量优先 —— apply() 只补空缺。放在分发之前、任何请求之前。
        import envfile
        envfile.apply()

        # 用户设置文件里可能写的还是旧名（MACWAVE_API_DOMAIN）；再对齐一次，
        # 让「文件里一个名字、环境里另一个名字」也能同时生效。
        from envcompat import apply as apply_env_aliases
        apply_env_aliases()

        # `--skip-ssl` 在这里只**记录**，真正生效要等确认之后（见 net/tls.py）。
        # install / upgrade 会先弹一句安全询问，用户答否时不能跳过校验；
        # 其余命令没有那道询问，直接授权。
        import tls
        tls.configure(options.skip_ssl)
        if FirstWord not in ("install", "upgrade"):
            tls.grant()

        # `-s / --silent`（含 `-sS`）：剥掉旗标并落到运行期开关。细节与理由在
        # cli/silent.py 的 A 段 —— 主程序只负责「剥完继续分发」。
        words = silent.apply(words, FirstWord)

        # `wave <command> -h|--help|--help-all`：打印该命令自己的用法后退出。
        # 必须在这里拦下：各 handler 的旗标白名单里没有 --help，
        # 否则它会被当作未知旗标忽略（selfupdate 甚至直接开始自更新）。
        if any(word in ("-h", "--help", "--help-all") for word in words[1:]):
            from help import print_command_help, wants_help_all
            show_all = ("--help-all" in words
                        or wants_help_all(words, short_a=False))
            print_command_help(FirstWord, _resolve_lang(words), show_all=show_all)
            sys.exit(0)

        # 处理函数也来自元数据：命令表里写的是 `模块.函数`，这里只负责 import 与调用。
        # 没有第二条 if/elif 链要维护，也就没有「表里有、链上没有」这种静默成功。
        entry = commands_module.get(FirstWord)
        full_input = "wave " + " ".join(words)
        handler = getattr(importlib.import_module(entry.module), entry.handler)
        result = handler(full_input) if entry.takes_input else handler()
        # 处理函数自己的 sys.exit 照旧优先；走到这里说明它正常返回了，
        # 返回值就是退出码（shellenv / manual 会用它）。
        sys.exit(result)

    # 4. 未知输入
    #
    # 静默模式下不能印整篇帮助（那是噪音，而且脚本要的是可匹配的一行）。
    # 但命令写错必须让人知道 —— 否则 `wave update jq -s` 会一声不响地失败。
    # 注意这里要先剥掉 -s 再取词，否则 `wave -s update` 会把 -s 当成命令名。
    # 命令名写错时，旗标根本轮不到校验 —— 于是 `wave update jq --unkown-flag`
    # 只会说「update 不是命令」，把那条拼错的旗标一起吞了。而「建议」还会把
    # 它原样抄进去，用户照着改仍然错。所以这里单独查一遍：
    # 不在任何命令白名单里的旗标，一并报出来。
    #
    # 首词也要查：`wave --h` 这行里唯一的词就是写错的旗标，跳过 words[0] 就一条
    # 旗标都查不到，于是既没有回显命令行、也没有 ^^^ 指住它 —— 只剩下
    # 「For the full list: wave -h」这句，用户看不出错在哪。
    bad_flags = flags_module.unknown_flags(words)

    if is_silent:
        silent.unknown("command", FirstWord)
        sys.exit(1)

    # 建议里不能留着坏旗标 —— 否则「Did you mean: wave upgrade jq --unkown-flag」
    # 抄给用户一条还是错的命令，他照着改会再撞一次同样的错。
    hint = suggest_module.command(words, commands)
    if hint and bad_flags:
        fixed, wrong, right = hint
        kept = [w for w in fixed.split() if not set(flags_module.split(w)) & set(bad_flags)]
        hint = (" ".join(kept), wrong, right)

    from help import print_error_help
    print_error_help(hint, unknown_flags=bad_flags, argv=["wave"] + words)
    sys.exit(1)


def main(argv=None):
    words = without_test_flag(list(sys.argv[1:] if argv is None else argv))
    try:
        dispatch(words)
    except KeyboardInterrupt:
        # 各子模块只在 __main__ 里捕获 KeyboardInterrupt，而 wave 是 import 它们再调用，
        # 那条路径捕获不到，于是 Ctrl+C 会甩出 Python 栈回溯。这里兜一层。
        handle_keyboard_interrupt(argv=words)
