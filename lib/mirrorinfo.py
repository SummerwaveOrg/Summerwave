#!/usr/bin/env python3

# mirrorinfo.py
# `wave mirror` —— 打印当前生效的镜像配置。
#
# 存在的理由：装了镜像之后，用户真正想知道的是「这次用的是镜像还是官方地址」。
# 以前只能靠 echo 一堆环境变量，默认值、哪些没设、哪些带凭据全靠自己分辨。
#
# 几条硬性约定：
#   - 未设置也要打印默认值，不能留空 —— 空值看不出「没设」还是「设成了空」。
#   - 密码一律打印固定 6 个星号，与真实长度无关，否则星号个数会泄露长度。
#   - --show-password 才打印真实密码；--hide-user 把用户名也盖掉。
#     这两个旗标只对「带凭据的地址」有意义，其余行原样输出。
#   - 输出格式互斥：同时给两个就报错，避免「哪个生效」靠猜。

import json
import os
import sys

import domains
import envfile
import envvar
import steplog


# -------------------- 颜色定义 --------------------

RED_BOLD = '\033[1;31m'
GREEN = '\033[32m'
YELLOW = '\033[33m'
PURPLE = '\033[35m'
RESET = '\033[0m'

# 固定 6 个：不随密码长度变化，避免从星号个数推断长度
MASK = "******"

PIP_ENV = envvar.PIP_INDEX
PIP_DEFAULT = envvar.PIP_DEFAULT
PIP_NAME = "pip"

NOT_CONFIGURED = "(not configured)"

FORMATS = ("json", "yaml", "toml", "raw")


# -------------------- 地址拆解 --------------------

def split_userinfo(value):
    # 把 https://user:pass@host/path 拆成 (基础地址, 用户名, 密码)。
    # 没有 userinfo 时返回 (原值, None, None)，调用方据此判断「是否需要认证」。
    scheme, sep, rest = value.partition("://")
    if not sep:
        return value, None, None
    userinfo, at, host = rest.rpartition("@")
    if not at:
        return value, None, None
    user, colon, password = userinfo.partition(":")
    return f"{scheme}://{host}", user, (password if colon else "")


def rebuild(base, user, password):
    scheme, _, host = base.partition("://")
    return f"{scheme}://{user}:{password}@{host}"


def masked_url(value, show_password=False, hide_user=False):
    base, user, password = split_userinfo(value)
    if user is None:
        return value
    shown_user = MASK if hide_user else user
    shown_password = password if show_password else MASK
    return rebuild(base, shown_user, shown_password)


# -------------------- 收集 --------------------

def collect(show_password=False, hide_user=False):
    # 返回每一行的信息。value 已经是「该打印成什么」，调用方不必再判断脱敏。
    rows = []

    for kind in envvar.kinds():
        value = domains.domain(kind)
        base, user, password = split_userinfo(value) if value else ("", None, None)

        if not value:
            source = "unset"
        elif domains.is_custom(kind):
            # 文件里的值也被 apply() 补进了环境变量；说清它来自文件而不是这一行的
            # shell —— 排查「我明明 export 了」时这一格是关键。
            from_file = envfile.read().get(envvar.name(kind))
            source = "file" if from_file and from_file == envvar.raw(kind) else "env"
        else:
            source = "default"

        rows.append({
            "name": kind,
            "env": envvar.name(kind),
            "source": source,
            "requires_auth": user is not None,
            "user": (MASK if hide_user else user) if user is not None else None,
            "value": masked_url(value, show_password, hide_user) if value else NOT_CONFIGURED,
        })

    pip = (os.environ.get(PIP_ENV) or "").strip()
    rows.append({
        "name": PIP_NAME,
        "env": PIP_ENV,
        "source": "env" if pip else "default",
        "requires_auth": False,
        "user": None,
        "value": pip or PIP_DEFAULT,
    })

    return rows


# -------------------- 渲染 --------------------

def as_table(rows):
    # 标签与来源两列按最宽的内容对齐，地址列自然跟随 —— 与 help 的做法一致。
    name_width = max(len(row["name"]) for row in rows)
    source_width = max(len(row["source"]) for row in rows)
    lines = []
    for row in rows:
        auth = f" {YELLOW}(auth){RESET}" if row["requires_auth"] else ""
        lines.append(
            f"  {row['name']:<{name_width}}  {row['source']:<{source_width}}  {row['value']}{auth}")
    return "\n".join(lines)


def as_json(rows):
    return json.dumps({"mirrors": rows}, indent=2, ensure_ascii=False)


def as_toml(rows):
    blocks = []
    for row in rows:
        lines = ["[[mirror]]"]
        for key, value in row.items():
            if value is None:
                continue
            if isinstance(value, bool):
                lines.append(f"{key} = {'true' if value else 'false'}")
            else:
                lines.append(f'{key} = "{value}"')
        blocks.append("\n".join(lines))
    return "\n\n".join(blocks)


def as_yaml(rows):
    lines = ["mirrors:"]
    for row in rows:
        first = True
        for key, value in row.items():
            if value is None:
                continue
            rendered = ('true' if value else 'false') if isinstance(value, bool) \
                else json.dumps(value, ensure_ascii=False)
            lines.append(f"{'  - ' if first else '    '}{key}: {rendered}")
            first = False
    return "\n".join(lines)


def as_raw(rows, only_set=False):
    # 逐行写全地址，不用 $B 之类的前缀变量：
    # 这样任何一行都能单独替换（例如只把 bottle 指向另一台机器），
    # 也不会因为改漏了前缀而让所有行一起错。
    #
    # only_set=True 时只导出用户真的设过的项。区别在于「默认值要不要钉死」：
    # 全写的话，官方将来换默认地址，这份配置仍停在旧地址上；只写设过的项，
    # 没设的部分继续跟着官方默认走。两种都合理，所以做成开关而不是替用户选。
    lines = ["# Summerwave mirror"]
    for row in rows:
        if row["source"] in ("env", "file"):
            lines.append(f'export {row["env"]}="{row["value"]}"')
        elif only_set:
            continue
        elif row["source"] == "unset":
            # 空值 export 会把变量清掉，用注释占位更安全
            lines.append(f'# {row["env"]}  {NOT_CONFIGURED}')
        else:
            lines.append(f'export {row["env"]}="{row["value"]}"')

    if only_set and len(lines) == 1:
        lines.append("# Nothing is overridden; every source uses its built-in default.")
    return "\n".join(lines)


RENDERERS = {
    "table": as_table,
    "json": as_json,
    "yaml": as_yaml,
    "toml": as_toml,
    "raw": as_raw,
}


# -------------------- 参数解析 --------------------

FLAGS = {"--show-password", "--hide-user", "--only-set",
         *[f"--{name}" for name in FORMATS]}


def parse_args(words):
    for word in words:
        if word.startswith("-") and word not in FLAGS:
            print(f"{RED_BOLD}🌊 Error: unknown option {word}{RESET}")
            steplog.hint_line(f"{GREEN}wave mirror --help{RESET} lists the flags it accepts", first=True)
            sys.exit(1)

    chosen = [name for name in FORMATS if f"--{name}" in words]
    if len(chosen) > 1:
        given = ", ".join(f"--{name}" for name in chosen)
        print(f"{RED_BOLD}🌊 Error: choose one output format, got: {given}{RESET}")
        steplog.hint_line("--json, --yaml, --toml and --raw are mutually exclusive", first=True)
        sys.exit(1)

    only_set = "--only-set" in words
    if only_set and chosen and chosen[0] != "raw":
        print(f"{RED_BOLD}🌊 Error: --only-set only applies to --raw{RESET}")
        steplog.hint_line(f"{GREEN}wave mirror --raw --only-set{RESET}", first=True)
        sys.exit(1)

    return {
        "format": chosen[0] if chosen else "table",
        "show_password": "--show-password" in words,
        "hide_user": "--hide-user" in words,
        "only_set": only_set,
    }


# -------------------- set / unset / get --------------------
#
# 镜像地址与凭据以前只活在 shell 环境里，从 Finder 启动的图形界面一个都读不到。
# 现在它们可以写进用户级设置文件（config/envfile.py），命令行自己读 ——
# 于是「双击就能用」不再要求用户先去改 ~/.zshrc。
#
# 入口仍然是 `wave mirror`：它已经是「各类数据从哪取」的唯一去处，另起一条 config
# 命令只会让同一张表出现两份。

WRITE_ACTIONS = ("set", "unset", "get")


def _resolve_kind(name):
    # 既认代号（api / bottle / deps …），也认环境变量名（SUMMERWAVE_API_DOMAIN）
    for kind in envvar.kinds():
        if name == kind or name == envvar.name(kind):
            return kind
    print(f"{RED_BOLD}🌊 Error: unknown setting {name!r}{RESET}")
    steplog.hint_line(f"known settings: {', '.join(envvar.kinds())}", first=True)
    sys.exit(1)


# 一个镜像站点下各类数据的固定位置。`wave mirror set --all <base>` 用它把
# 「一个地址」摊成七条设置 —— 这正是给「不想一条条敲」的人用的：
# 站点布局是我们自己定的（mirror-sync 铺出来的那棵树），所以可以推导。
MIRROR_PATHS = {
    "api": "sealane/HEAD",
    "bottle": "bottle",
    "deps": "deps",
    "core": "core",
    "release": "release",
    "python": "python",
    "runtime": "runtime",
}


def expand_base(base):
    """`https://user:pass@host/Summerwave` → {kind: 完整地址}。

    末尾若是已知后缀（用户直接把 api 的地址粘进来），先退回到站点根再摊开 ——
    否则会得到 `…/sealane/HEAD/bottle` 这种东西。
    """
    trimmed = base.rstrip("/")
    for suffix in MIRROR_PATHS.values():
        if trimmed.endswith("/" + suffix):
            trimmed = trimmed[: -(len(suffix) + 1)]
            break
    return {kind: f"{trimmed}/{path}" for kind, path in MIRROR_PATHS.items()}


def _value_for_storage(kind, value):
    # 写进去之前先过一遍校验：错的地址存下来，之后每条命令都会失败，而报错位置
    # 离用户动手的地方很远。domains.domain() 是「什么样的地址算合法」的唯一实现，
    # 但那读的是环境变量 —— 这里临时设上再问它。
    import os
    variable = envvar.name(kind)
    previous = os.environ.get(variable)
    os.environ[variable] = value
    try:
        domains.domain(kind)
    finally:
        if previous is None:
            os.environ.pop(variable, None)
        else:
            os.environ[variable] = previous
    return value


def handle_write(action, words):
    """`wave mirror set/unset/get`。words 已经去掉动词，只剩它自己的参数。"""
    as_json = "--json" in words
    operands = [word for word in words if not word.startswith("-")]
    for word in words:
        if word.startswith("-") and word not in ("--json", "--all"):
            print(f"{RED_BOLD}🌊 Error: unknown option {word}{RESET}")
            steplog.hint_line(f"{GREEN}wave mirror {action} [--json]{RESET}", first=True)
            sys.exit(1)

    if action == "get":
        rows = collect(show_password=False, hide_user=False)
        wanted = [row for row in rows
                  if row["name"] in operands or row["env"] in operands] if operands else rows
        if operands and not wanted:
            _resolve_kind(operands[0])
        if as_json:
            print(json.dumps({"mirrors": wanted}, indent=2, ensure_ascii=False))
        else:
            print(as_table(wanted))
        sys.exit(0)

    if action == "set":
        if "--all" in words:
            if len(operands) != 1:
                print(f"{RED_BOLD}🌊 Error: wave mirror set --all takes one base address{RESET}")
                steplog.hint_line(
                    f"{GREEN}wave mirror set --all https://user:pass@mirror.example.cn/Summerwave{RESET}",
                    first=True)
                sys.exit(1)
            # 一次把七条都写进去。先全部校验，再落盘：一条不合法就一条都不写，
            # 免得留下「api 指着新镜像、bottle 还指着默认」这种半截状态。
            wanted = expand_base(operands[0])
            for kind, value in wanted.items():
                _value_for_storage(kind, value)
            written = {}
            for kind, value in wanted.items():
                error = envfile.set_value(envvar.name(kind), value)
                if error:
                    print(f"{RED_BOLD}🌊 Error: cannot write {envfile.path()}: {error}{RESET}")
                    sys.exit(1)
                written[kind] = masked_url(value)
            if as_json:
                print(json.dumps({"changed": written, "file": str(envfile.path())},
                                 indent=2, ensure_ascii=False))
            else:
                for kind in MIRROR_PATHS:
                    print(f"🌊 {kind} is now {written[kind]}")
                print(f"🌊 Saved in {envfile.path()}")
            sys.exit(0)

        if len(operands) != 2:
            print(f"{RED_BOLD}🌊 Error: wave mirror set takes a name and a value{RESET}")
            steplog.hint_line(f"{GREEN}wave mirror set api https://mirror.example.cn/Summerwave/sealane/HEAD{RESET}",
                              first=True)
            steplog.hint_line(f"{GREEN}wave mirror set --all https://user:pass@mirror.example.cn/Summerwave{RESET}")
            sys.exit(1)
        kind = _resolve_kind(operands[0])
        value = _value_for_storage(kind, operands[1])
        error = envfile.set_value(envvar.name(kind), value)
        if error:
            print(f"{RED_BOLD}🌊 Error: cannot write {envfile.path()}: {error}{RESET}")
            sys.exit(1)
        if as_json:
            print(json.dumps({"changed": kind, "value": masked_url(value),
                              "file": str(envfile.path())}, indent=2, ensure_ascii=False))
        else:
            print(f"🌊 {kind} is now {masked_url(value)}")
            print(f"🌊 Saved in {envfile.path()}")
        sys.exit(0)

    # unset
    if len(operands) != 1:
        print(f"{RED_BOLD}🌊 Error: wave mirror unset takes one name{RESET}")
        steplog.hint_line(f"{GREEN}wave mirror unset api{RESET}", first=True)
        sys.exit(1)
    kind = _resolve_kind(operands[0])
    error = envfile.unset_value(envvar.name(kind))
    if error:            # 非空字符串 = 写盘失败；None = 本来就没有；"" = 删成功
        print(f"{RED_BOLD}🌊 Error: cannot write {envfile.path()}: {error}{RESET}")
        sys.exit(1)
    if error is None:
        # 文件里本来就没有：不是错误，但不能假装删掉了什么
        if as_json:
            print(json.dumps({"removed": None, "file": str(envfile.path())}))
        else:
            print(f"🌊 {kind} was not set in {envfile.path()}")
        sys.exit(0)
    if as_json:
        print(json.dumps({"removed": kind, "file": str(envfile.path())}, indent=2))
    else:
        print(f"🌊 {kind} is no longer set in {envfile.path()}")
    sys.exit(0)


# -------------------- 入口 --------------------

def handle_mirror(input_string=""):
    words = input_string.split()
    if words and words[0] == "wave":
        words = words[1:]
    if words and words[0] == "mirror":
        words = words[1:]

    if words and words[0] in WRITE_ACTIONS:
        handle_write(words[0], words[1:])

    options = parse_args(words)
    rows = collect(options["show_password"], options["hide_user"])

    if options["format"] == "raw":
        print(as_raw(rows, options["only_set"]))
        sys.exit(0)
    if options["format"] != "table":
        print(RENDERERS[options["format"]](rows))
        sys.exit(0)

    print(f"{PURPLE}Mirror configuration{RESET}")
    print()
    print(as_table(rows))
    print()
    print(f"{GREEN}🌊 env = set by MACWAVE_*_DOMAIN, default = built-in address, "
          f"unset = nothing to point at yet{RESET}")
    print(f"{GREEN}🌊 file = saved by `wave mirror set` ({envfile.path()}){RESET}")
    if any(row["requires_auth"] for row in rows):
        if options["show_password"]:
            print(f"{YELLOW}🌊 Passwords are shown in full (--show-password){RESET}")
        else:
            print(f"{YELLOW}🌊 Passwords are masked; --show-password prints them, "
                  f"--hide-user also masks the user name{RESET}")
    sys.exit(0)


if __name__ == "__main__":
    try:
        handle_mirror(" ".join(sys.argv[1:]))
    except KeyboardInterrupt:
        print("\n🌊 Operation cancelled by user.")
        sys.exit(130)
