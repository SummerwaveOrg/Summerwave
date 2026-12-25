#!/usr/bin/env python3

# commands.py

# 子命令的元数据 —— **唯一来源**。
#
# 一张表同时喂四个地方：
#
#   1. cli/args.py          命令分发（名字 → 模块 / 处理函数 / 要不要传命令行）
#   2. `wave -h`            Commands 一节的每一行（名字 + 一句话）
#   3. `wave <cmd> --help`  用法 / 说明 / 旗标 / 示例
#   4. man/ 与 info/        由 scripts/build_docs.py 从 2、3 生成
#
# 为什么合成一处：这几份以前各写一遍，删掉一条命令要记得改两个字典 + 一条
# if/elif 分支，漏一处的症状又各不相同 —— 帮助里挂着一条敲下去是 unknown
# command 的僵尸命令（`wave -h` 从 MacWave 1.x 一直残留到 MacWave 2.3.1 才被发现），或者命令
# 能分发但没有任何帮助。现在删除即删除：一张表里没有，四个地方都没有。
#
# 加一条命令要动的只有这里 + 处理函数本身。test/cli/commands_test.bash 盯三件事：
# 表里的模块与函数真的存在、帮助里列出的旗标是处理函数真接受的、README 里有它。
#
# 字段：
#   name          命令名（argv 里的第一词，也是 `wave <name> --help` 的键）
#   module        处理函数所在的模块（组件目录之一里的模块名）
#   handler       处理函数名；标准签名是 handler(input_string)
#   takes_input   False 表示无参调用 handler()（shellenv / version）
#   listed        False 表示它不出现在 `wave -h` 的 Commands 一节（version 走 -V）
#   summary       一句话，`wave -h` 里那一行
#   usage/desc/flags/examples    `wave <cmd> --help` 与手册的正文
#
# 这个文件**不 import 任何东西**：`wave -h` 会在没有安装树、依赖也没装全的
# 环境里被调用，能早退就早退。校验放在测试里，不放在启动路径上。


class Command:
    """一条子命令。字段含义见文件头。"""

    __slots__ = ("name", "module", "handler", "takes_input", "listed",
                 "summary", "usage", "desc", "flags", "examples")

    def __init__(self, name, module, handler, takes_input, listed,
                 summary, usage, desc, flags, examples):
        self.name = name
        self.module = module
        self.handler = handler
        self.takes_input = takes_input
        self.listed = listed
        self.summary = summary
        self.usage = usage
        self.desc = desc
        self.flags = flags
        self.examples = examples

    def __repr__(self):
        return f"Command({self.name!r} -> {self.module}.{self.handler})"


# 顺序即 `wave -h` 里的顺序。
COMMANDS = (
    Command(
        name="install",
        module="pkginstaller",
        handler="handle_install",
        takes_input=True,
        listed=True,
        summary="Install one or more packages (latest version)",
        usage="wave install <package>[@<version>] [, <package>[@<version>] ...] [flags]",
        desc="Install a package, or one specific version of it. Several packages can be "
             "given at once, separated by commas; each may carry its own @version. "
             "If the package (or the named version) is already installed, it asks whether "
             "to reinstall it first.",
        flags=[
            ("-C, --continue", "Resume an interrupted download"),
            ("-x, --proxy <string>", "HTTP/HTTPS proxy (e.g. http://127.0.0.1:8080)"),
            ("--skip-ssl", "Skip SSL certificate verification (insecure)"),
            ("--limit-rate <string>", "Limit download speed (e.g. 200K, 1M, 5M; a bare number means bytes)"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min, 1min20s, 2h; a bare number means seconds)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("--http-version <string>", "Force an HTTP version: auto, 1.0, 1.1, 2, 2-prior (requires bundled curl)"),
            ("--proto <list>", "curl-style protocol allowlist (e.g. =https, -all,+https)"),
            ("--proto-redir <list>", "Protocol allowlist applied after redirects"),
            ("--proto-default <string>", "Protocol used for URLs without a scheme"),
            ("--tls-version <string>", "Minimum TLS version: 1.0, 1.1, 1.2, 1.3"),
            ("--tls-max <string>", "Maximum TLS version: 1.0, 1.1, 1.2, 1.3"),
            ("--retry <n>", "Retry a failed transfer n times (default 2, max 20; 0 disables retries)"),
            ("--retry-delay <string>", "Wait between retries: 5s, 1min (default 2s, max 5min)"),
            ("-4, -6", "Force IPv4 or IPv6 for the download"),
            ("--interface <string>", "Bind the download to an interface or address (e.g. en0, utun3)"),
            ("--resolve <string>", "Pin a host to an address: host:port:addr (repeatable; curl syntax)"),
            ("--ciphers <string>", "OpenSSL cipher list for TLS 1.2 and below"),
            ("--tls13-ciphers <string>", "OpenSSL cipher list for TLS 1.3"),
            ("--no-link", "Do not touch the unversioned link (the old name --unlink "
                          "still works)"),
            ("-F, --force", "Install anyway when the running macOS is older than the package declares"),
            ("--raw", "Plain output for logs and scripts: no emoji, no colours, ASCII progress bar"),
            ("--json-progress", "Print the install as NDJSON events on stdout: plan / step / progress / done / error"),
            ("--yes", "Assume yes for every question: install below the declared macOS, reinstall a package that is already installed, skip the --skip-ssl warning, remove old versions, try the official source when the mirror lacks a package, fall back to the upstream release when the mirror lacks a version"),
            ("--no", "Assume no for every question: never lower a safeguard. Long form only; `-y` is still accepted but no longer advertised"),
            ("-v, --verbose", "Verbose mode"),
        ],
        examples=[
            "wave install jq",
            "wave install ffmpeg@6.1",
            "wave install jq, yq, fx@40.0.2",
            "wave install jq,yq",
            "wave install jq --limit-rate 1M",
            "wave install jq --max-time=1min",
        ],
    ),
    Command(
        name="upgrade",
        module="upgrader",
        handler="handle_upgrade",
        takes_input=True,
        listed=True,
        summary="Install a package at the latest version",
        usage="wave upgrade <package> | wave upgrade --all",
        desc="Upgrade a package to its latest version; with --all, every installed package. Old versions are kept — -X, --remove-old-versions removes them in the same run.",
        flags=[
            ("-a, --all", "Upgrade every installed package that has a newer version"),
            ("-X, --remove-old-versions", "Remove the older versions as part of the upgrade"),
            ("-C, --continue", "Resume an interrupted download"),
            ("-x, --proxy <string>", "HTTP/HTTPS proxy (e.g. http://127.0.0.1:8080)"),
            ("--skip-ssl", "Skip SSL certificate verification (insecure)"),
            ("--limit-rate <string>", "Limit download speed (e.g. 200K, 1M, 5M; a bare number means bytes)"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min, 1min20s, 2h; a bare number means seconds)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("--http-version <string>", "Force an HTTP version: auto, 1.0, 1.1, 2, 2-prior (requires bundled curl)"),
            ("--proto <list>", "curl-style protocol allowlist (e.g. =https, -all,+https)"),
            ("--proto-redir <list>", "Protocol allowlist applied after redirects"),
            ("--proto-default <string>", "Protocol used for URLs without a scheme"),
            ("--tls-version <string>", "Minimum TLS version: 1.0, 1.1, 1.2, 1.3"),
            ("--tls-max <string>", "Maximum TLS version: 1.0, 1.1, 1.2, 1.3"),
            ("--retry <n>", "Retry a failed transfer n times (default 2, max 20; 0 disables retries)"),
            ("--retry-delay <string>", "Wait between retries: 5s, 1min (default 2s, max 5min)"),
            ("-4, -6", "Force IPv4 or IPv6 for the download"),
            ("--interface <string>", "Bind the download to an interface or address (e.g. en0, utun3)"),
            ("--resolve <string>", "Pin a host to an address: host:port:addr (repeatable; curl syntax)"),
            ("--ciphers <string>", "OpenSSL cipher list for TLS 1.2 and below"),
            ("--tls13-ciphers <string>", "OpenSSL cipher list for TLS 1.3"),
            ("-F, --force", "Install anyway when the running macOS is older than the package declares"),
            ("--raw", "Plain output for logs and scripts: no emoji, no colours, ASCII progress bar"),
            ("--json-progress", "Print the install as NDJSON events on stdout: plan / step / progress / done / error"),
            ("--yes", "Assume yes for every question: install below the declared macOS, skip the --skip-ssl warning, remove old versions, try the official source when the mirror lacks a package, fall back to the upstream release when the mirror lacks a version"),
            ("--no", "Assume no for every question: never lower a safeguard. Long form only; `-y` is still accepted but no longer advertised"),
            ("-v, --verbose", "Verbose mode"),
        ],
        examples=[
            "wave upgrade jq",
            "wave upgrade jq -X",
            "wave upgrade --all",
            "wave upgrade jq --remove-old-versions --max-time=2min",
        ],
    ),
    Command(
        name="reinstall",
        module="reinstaller",
        handler="handle_reinstall",
        takes_input=True,
        listed=True,
        summary="Reinstall the version(s) you already have",
        usage="wave reinstall <package>[@<version>] [, ...] | wave reinstall --all",
        desc="Download and install the same version again, replacing what is on disk. "
             "Useful when a package was rebuilt under the same version number (MacWave 4.6 "
             "relocated Mach-O files to @loader_path), when files were damaged, or to "
             "pin a package back to the version already installed instead of upgrading.",
        flags=[
            ("-a, --all", "Reinstall every installed package"),
            ("-C, --continue", "Resume an interrupted download"),
            ("-x, --proxy <string>", "HTTP/HTTPS proxy (e.g. http://127.0.0.1:8080)"),
            ("--skip-ssl", "Skip SSL certificate verification (insecure)"),
            ("--limit-rate <string>", "Limit download speed (e.g. 200K, 1M, 5M; a bare number means bytes)"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min, 1min20s, 2h; a bare number means seconds)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("--http-version <string>", "Force an HTTP version: auto, 1.0, 1.1, 2, 2-prior (requires bundled curl)"),
            ("--proto <list>", "curl-style protocol allowlist (e.g. =https, -all,+https)"),
            ("--proto-redir <list>", "Protocol allowlist applied after redirects"),
            ("--proto-default <string>", "Protocol used for URLs without a scheme"),
            ("--tls-version <string>", "Minimum TLS version: 1.0, 1.1, 1.2, 1.3"),
            ("--tls-max <string>", "Maximum TLS version: 1.0, 1.1, 1.2, 1.3"),
            ("--retry <n>", "Retry a failed transfer n times (default 2, max 20; 0 disables retries)"),
            ("--retry-delay <string>", "Wait between retries: 5s, 1min (default 2s, max 5min)"),
            ("-4, -6", "Force IPv4 or IPv6 for the download"),
            ("--interface <string>", "Bind the download to an interface or address (e.g. en0, utun3)"),
            ("--resolve <string>", "Pin a host to an address: host:port:addr (repeatable; curl syntax)"),
            ("--ciphers <string>", "OpenSSL cipher list for TLS 1.2 and below"),
            ("--tls13-ciphers <string>", "OpenSSL cipher list for TLS 1.3"),
            ("--no-link", "Do not touch the unversioned link (the old name --unlink "
                          "still works)"),
            ("-F, --force", "Install anyway when the running macOS is older than the package declares"),
            ("--raw", "Plain output for logs and scripts: no emoji, no colours, ASCII progress bar"),
            ("--json-progress", "Print the install as NDJSON events on stdout: plan / step / progress / done / error"),
            ("--yes", "Assume yes for every question: install below the declared macOS, skip the --skip-ssl warning, remove old versions, try the official source when the mirror lacks a package, fall back to the upstream release when the mirror lacks a version"),
            ("--no", "Assume no for every question: never lower a safeguard. Long form only; `-y` is still accepted but no longer advertised"),
        ],
        examples=[
            "wave reinstall jq",
            "wave reinstall jq@1.8.2",
            "wave reinstall jq, yq",
            "wave reinstall --all",
        ],
    ),
    Command(
        name="doctor",
        module="doctor",
        handler="handle_doctor",
        takes_input=True,
        listed=True,
        summary="Check the install tree for problems (read-only)",
        usage="wave doctor [check ...] [--raw] [--list-checks]",
        desc="Look for things that are already broken but rarely noticed: a version "
             "directory without its executable, a command a receipt records that is no "
             "longer linked (missed), a dangling link, a package that was never linked, a "
             "bin/ entry or a Shore/ package that wave did not install (unwaved), an "
             "orphaned dependency tree, an artifact that still names an absolute install "
             "path. Nothing is changed; every finding comes with the command that fixes "
             "it. The exit status is the number of problems found, so it can be used in "
             "scripts.",
        flags=[
            ("--raw", "Machine-readable: one 'severity<TAB>check<TAB>detail' line per finding"),
            ("--list-checks", "List the check names and what each one looks at"),
        ],
        examples=[
            "wave doctor",
            "wave doctor links",
            "wave doctor --raw",
            "wave doctor --list-checks",
        ],
    ),
    Command(
        name="uninstall",
        module="uninstaller",
        handler="handle_uninstall",
        takes_input=True,
        listed=True,
        summary="Uninstall one or more packages",
        usage="wave uninstall <package>[@<version>[@<version>...]] [, ...] [flags]",
        desc="Uninstall a package version. Several packages can be given at once, "
             "separated by commas; a package may carry several @versions, or @all for "
             "every installed version. The unversioned link falls back to the highest "
             "remaining version, and goes away with the last one.",
        flags=[
            ("-a, --all", "Remove every installed version of the package "
                          "(cannot be combined with @<version>)"),
            ("--no-link", "Do not touch the unversioned link (the old name --unlink "
                          "still works)"),
            ("-F, --force", "Remove it even when another installed package still "
                            "depends on it"),
        ],
        examples=[
            "wave uninstall jq",
            "wave uninstall ffmpeg@6.1",
            "wave uninstall jq, yq",
            "wave uninstall ffmpeg@6.1@6.0, jq@all",
            "wave uninstall jq -a",
        ],
    ),
    Command(
        name="list",
        module="pkginfohelper",
        handler="handle_info_command",
        takes_input=True,
        listed=True,
        summary="List installed packages",
        usage="wave list [--raw|--json]",
        desc="List the packages you have installed, with their versions, in two "
             "columns. Index aliases are shown in parentheses after the installed "
             "name (for example `java@21.0.13.1 (alias: openjdk)`). --json prints "
             "one object instead, with every installed version of each package.",
        flags=[
            ("--raw", "Plain output for scripts: one name per line, no emoji, no columns"),
            ("--json", "Print as JSON: one object with each package and all its installed versions"),
        ],
        examples=[
            "wave list",
            "wave list --raw",
            "wave list --json",
        ],
    ),
    Command(
        name="status",
        module="pkginfohelper",
        handler="handle_status_command",
        takes_input=True,
        listed=True,
        summary="Show a detailed inventory of installed packages (local only)",
        usage="wave status [--json|--raw]",
        desc="Read the install tree and report what is installed, where, how big, "
             "when it was installed, whether you requested it or it came in as a "
             "dependency, and which packages depend on it. Nothing is downloaded.",
        flags=[
            ("--json", "Print as JSON, one object with every installed package"),
            ("--raw", "One name@version per line, like list --raw"),
        ],
        examples=[
            "wave status",
            "wave status --json",
            "wave status --raw",
        ],
    ),
    Command(
        name="search",
        module="pkginfohelper",
        handler="handle_info_command",
        takes_input=True,
        listed=True,
        summary="Search for a package in the index",
        usage="wave search <keyword> [--json] | wave search --all [--json]",
        desc="Search the online package index. With --all, list every package "
             "without a keyword; --json prints the matches as a structured object.",
        flags=[
            ("--all", "List every package in the index (no keyword needed)"),
            ("--json", "Print as JSON: {query, all, packages}"),
        ],
        examples=[
            "wave search json",
            "wave search --all",
            "wave search --all --json",
        ],
    ),
    Command(
        name="info",
        module="pkginfohelper",
        handler="handle_info_command",
        takes_input=True,
        listed=True,
        summary="Display detailed information about a package",
        usage="wave info <package> [--json|--yaml|--toml|--raw]",
        desc="Show author, description, homepage, aliases and the installed / "
             "available versions. Accepts any alias declared by the index.",
        flags=[
            ("--json", "Print as JSON"),
            ("--yaml", "Print as YAML"),
            ("--toml", "Print as TOML"),
            ("--raw", "Print as stored"),
        ],
        examples=[
            "wave info jq",
            "wave info jq --json",
            "wave info jq --raw",
        ],
    ),
    Command(
        name="selfupdate",
        module="selfupdate",
        handler="handle_selfupdate",
        takes_input=True,
        listed=True,
        summary="Update Summerwave itself to the latest version",
        usage="wave selfupdate [flags]",
        desc="Update Summerwave itself to the version published in the self-update repository.",
        flags=[
            ("--check", "Only report whether a newer version exists; never download or change anything"),
            ("--json", "With --check: machine-readable result (current / latest / update_available)"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min, 1min20s, 2h; a bare number means seconds)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("--dry-run", "Print what would be updated and change nothing (no download, no agreement prompt)"),
        ],
        examples=[
            "wave selfupdate",
            "wave selfupdate --check",
            "wave selfupdate --check --json",
            "wave selfupdate --max-time=2min",
            "wave selfupdate --dry-run",
        ],
    ),
    Command(
        name="changelog",
        module="changelog",
        handler="handle_changelog",
        takes_input=True,
        listed=True,
        summary="Show the release notes for a Summerwave version",
        usage="wave changelog [<version>] [--zh|--en]",
        desc="Print the release notes from the GitHub release, so you can see what "
             "changed before updating. Without a version it shows the latest release; "
             "with one it matches that version's tag.",
        flags=[
            ("--zh", "Print the Chinese section"),
            ("--en", "Print the English section"),
        ],
        examples=[
            "wave changelog",
            "wave changelog 0.4.2",
            "wave changelog --zh",
        ],
    ),
    Command(
        name="link",
        module="linker",
        handler="handle_link_command",
        takes_input=True,
        listed=True,
        summary="Link installed packages without a version number",
        usage="wave link <package>[@<version>] | wave link --all",
        desc="Create a versionless shortcut, or re-point it at another installed version. Installs and uninstalls keep it up to date afterwards.",
        flags=[
            ("--all, -a", "Apply to every installed package"),
        ],
        examples=[
            "wave link jq",
            "wave link ffmpeg@6.1",
            "wave link --all",
        ],
    ),
    Command(
        name="unlink",
        module="linker",
        handler="handle_unlink_command",
        takes_input=True,
        listed=True,
        summary="Remove those unversioned links",
        usage="wave unlink <package> | wave unlink --all",
        desc="Remove the versionless shortcut. A later uninstall will not re-create it.",
        flags=[
            ("--all, -a", "Apply to every installed package"),
        ],
        examples=[
            "wave unlink jq",
            "wave unlink --all",
        ],
    ),
    Command(
        name="linkquery",
        module="linker",
        handler="handle_linkquery_command",
        takes_input=True,
        listed=True,
        summary="Show which version an unversioned link points to",
        usage="wave linkquery [<package> | --all] [--raw]",
        desc="Show which version the versionless shortcut points at, as "
             "name => version. With no package (or with --all) it lists every "
             "installed package, two columns when the terminal is wide enough.",
        flags=[
            ("--all, -a", "Apply to every installed package (the default when "
                          "no package is given)"),
            ("--raw", "Plain output for scripts: one name@version per line, "
                      "no emoji, no columns"),
        ],
        examples=[
            "wave linkquery jq",
            "wave linkquery --all",
            "wave linkquery --raw",
        ],
    ),
    Command(
        name="relink",
        module="linker",
        handler="handle_relink_command",
        takes_input=True,
        listed=True,
        summary="Link commands that appeared inside an installed tree",
        usage="wave relink [<package> ...]",
        desc="Create the missing versionless shortcuts for executables that were "
             "added to an installed tree after install time — typically the console "
             "scripts a `pip install` writes into Shore/python3/<version>/bin/. "
             "Existing links are left alone, so `wave unlink` is not undone.",
        flags=[],
        examples=[
            "wave relink",
            "wave relink python3",
        ],
    ),
    Command(
        name="mirror",
        module="mirrorinfo",
        handler="handle_mirror",
        takes_input=True,
        listed=True,
        summary="Show which addresses packages are fetched from",
        usage="wave mirror | wave mirror get [<name>] | wave mirror set <name> <value> | wave mirror set --all <url> | wave mirror unset <name>",
        desc="Show the address each kind of data is fetched from, including the built-in "
             "defaults for anything not overridden. `set` and `unset` write those settings "
             "into a per-user file that every wave command reads (macOS: "
             "~/Library/Application Support/Summerwave/env.sh, Linux: "
             "~/.config/summerwave/env.sh), which is what makes a mirror reachable from a "
             "GUI started by the Finder — no shell environment involved. A real environment "
             "variable still wins over the file. "
             "`set --all <url>` takes one site address (e.g. "
             "https://user:pass@mirror.example.cn/Summerwave) and writes all six entries — "
             "the site layout is ours, so it can be derived.",
        flags=[
            ("--all", "With set: one base address for every kind at once"),
            ("--json", "Print the configuration as JSON"),
            ("--yaml", "Print the configuration as YAML"),
            ("--toml", "Print the configuration as TOML"),
            ("--raw", "Print export lines"),
            ("--only-set", "With --raw: export only the sources you overrode (the MACWAVE_*_DOMAIN variables), leaving the rest to the built-in defaults"),
            ("--show-password", "Print the real password"),
            ("--hide-user", "Hide the user name"),
        ],
        examples=[
            "wave mirror",
            "wave mirror --raw",
            "wave mirror --json",
            "wave mirror --show-password",
        ],
    ),
    Command(
        name="catalog",
        module="catalog",
        handler="handle_catalog",
        takes_input=True,
        listed=True,
        summary="List every package in the index (one snapshot, no per-package requests)",
        usage="wave catalog [--json] [--refresh]",
        desc="Print the whole index from a single cached snapshot: name, versions that "
             "run on this machine, and the one-line description. The snapshot is "
             "downloaded once and reused by `wave info`, `wave search` and `wave latest`; "
             "it is revalidated with a conditional request after six hours. --json is the "
             "shape GUIs want, --refresh forces a full download.",
        flags=[
            ("--json", "Machine-readable output (one object per package)"),
            ("--refresh", "Download the snapshot even if the cached one looks fresh"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("-v, --verbose", "Print each request as it is made"),
        ],
        examples=[
            "wave catalog",
            "wave catalog --json",
            "wave catalog --refresh",
        ],
    ),
    Command(
        name="index",
        module="catalog",
        handler="handle_index",
        takes_input=True,
        listed=True,
        summary="Inspect or refresh the cached copy of the index",
        usage="wave index [status|refresh|clear]",
        desc="The local snapshot is what makes `wave catalog` and `wave info` fast. "
             "status prints where it is, how old it is and how many packages it holds; "
             "refresh downloads it again; clear deletes it so the next command fetches "
             "a fresh one.",
        flags=[
            ("--json", "Machine-readable output"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("-v, --verbose", "Print each request as it is made"),
        ],
        examples=[
            "wave index",
            "wave index status --json",
            "wave index refresh",
            "wave index clear",
        ],
    ),
    Command(
        name="update",
        module="catalog",
        handler="handle_update",
        takes_input=True,
        listed=True,
        summary="Refresh the local copy of the index (not wave itself)",
        usage="wave update [--json]",
        desc="Fetch the package index again so `wave search`, `wave info` and `wave "
             "latest` see the newest versions. Nothing is installed or upgraded — that is "
             "`wave upgrade` — and wave itself is not touched, that is `wave selfupdate`. "
             "The package managers people come from call this `update`, so it exists as "
             "its own word rather than only as `wave index refresh`.",
        flags=[
            ("--json", "Machine-readable output"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("-v, --verbose", "Print each request as it is made"),
        ],
        examples=[
            "wave update",
            "wave update --json",
            "wave upgrade",
            "wave selfupdate",
        ],
    ),
    Command(
        name="latest",
        module="latest",
        handler="handle_latest",
        takes_input=True,
        listed=True,
        summary="Show which packages have a newer version available",
        usage="wave latest <package> | wave latest --all",
        desc="Compare what you have with the newest version in the index; nothing is downloaded.",
        flags=[
            ("-a, --all", "Check every installed package"),
            ("--json", "Machine-readable output (one object per package)"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("-v, --verbose", "Print each request as it is made"),
        ],
        examples=[
            "wave latest jq",
            "wave latest --all",
            "wave latest --all --json",
            "wave latest -a --max-time=1min",
        ],
    ),
    Command(
        name="outdated",
        module="latest",
        handler="handle_outdated",
        takes_input=True,
        listed=True,
        summary="List installed packages that have a newer version (JSON for GUIs)",
        usage="wave outdated [--json] [--all]",
        desc="Same lookup as `wave latest --all`, but only the packages that actually have "
             "an update. Nothing is downloaded. --json prints one object per package with "
             "name / installed / latest / status, where status is one of update-available, "
             "up-to-date, local-is-newer, not-installed, not-in-index, no-version-list, "
             "index-unreadable. --all keeps the up-to-date rows too.",
        flags=[
            ("--json", "Machine-readable output (array of objects)"),
            ("--all", "Also list the packages that are already up to date"),
            ("--max-time <string>", "Maximum total time for one request (40s, 1min)"),
            ("--connect-timeout <string>", "Maximum time for the handshake"),
            ("--content-time <string>", "Maximum time to receive data"),
            ("-v, --verbose", "Print each request as it is made"),
        ],
        examples=[
            "wave outdated",
            "wave outdated --json",
            "wave outdated --all --json",
        ],
    ),
    Command(
        name="prefix",
        module="prefix",
        handler="handle_prefix",
        takes_input=True,
        listed=True,
        summary="Print the directory Summerwave is installed into (also `wave --prefix`)",
        usage="wave prefix [--raw] | wave --prefix [--raw]",
        desc="Print Summerwave's install root, which is where the binaries, the links and the dependencies live. It is fixed: /opt/macwave on macOS and /home/linuxwave/.linuxwave on Linux, with no configuration file involved. A path under your home directory is shown with ~. With --raw it prints the absolute path as-is and nothing else. `wave --prefix` is the Homebrew-style shorthand and always prints the bare absolute path. `--raw` is accepted with either spelling and in any position.",
        flags=[
            ("--raw", "Print the absolute path as-is, with no emoji or colour (for scripts)"),
        ],
        examples=[
            "wave prefix",
            "wave prefix --raw",
            "wave --prefix",
            "wave --prefix --raw",
            "cd \"$(wave --prefix)\"",
        ],
    ),
    Command(
        name="shellenv",
        module="shellenv",
        handler="handle_shellenv",
        takes_input=False,
        listed=True,
        summary="Print the shell code that puts Summerwave on your PATH",
        usage="wave shellenv",
        desc="Print the shell code that prepends Summerwave's directories to PATH. You eval it once from your shell profile; it does nothing on its own.",
        flags=[
        ],
        examples=[
            "eval \"$(/opt/macwave/bin/wave shellenv)\"",
            "echo 'eval \"$(/opt/macwave/bin/wave shellenv)\"' >> ~/.zprofile",
        ],
    ),
    Command(
        name="manual",
        module="manual",
        handler="handle_manual",
        takes_input=True,
        listed=True,
        summary="Show the full manual (same text as man and info)",
        usage="wave manual [<command>] [--zh|--en] [--color]",
        desc="Show the full manual — the same text that ships as man pages and info files — or just one command's section.",
        flags=[
            ("--zh", "Print the Chinese edition"),
            ("--en", "Print the English edition"),
            ("--color", "Colour headings and flags (plain text by default)"),
        ],
        examples=[
            "wave manual",
            "wave manual install",
            "wave manual --zh",
            "wave manual install --color",
        ],
    ),
    Command(
        name="version",
        module="help",
        handler="print_version",
        takes_input=True,
        listed=False,
        summary="Print the installed Summerwave version",
        usage="wave version [--json] [--raw]",
        desc="Print the installed Summerwave version. --json adds the protocol number "
             "and the list of things this build can do, so a GUI can tell an old CLI "
             "from a new one instead of guessing from a failed command.",
        flags=[
            ("--json", "Machine-readable output (version, protocol, capabilities)"),
            ("--raw", "Plain output for scripts: no emoji, no colours"),
        ],
        examples=[
            "wave version",
        ],
    ),
    Command(
        name="help",
        module="help",
        handler="handle_help",
        takes_input=True,
        listed=True,
        summary="Show the short help message (same as wave -h)",
        usage="wave help [--zh] [--all]",
        desc="Show the same short help as `wave -h`: every command, the flags and a few examples.",
        flags=[
            ("--zh", "Print the Chinese edition"),
            ("--all", "Show the full list, including advanced network flags (also --help-all)"),
        ],
        examples=[
            "wave help",
            "wave help --zh",
            "wave help --all",
        ],
    ),
)


_BY_NAME = {command.name: command for command in COMMANDS}


def get(name):
    """按名字取一条；没有返回 None（未知命令要给出建议，不能当异常）。"""
    return _BY_NAME.get(name)


def all():
    """全部命令，按 `wave -h` 的顺序。"""
    return COMMANDS


def listed():
    """出现在 `wave -h` Commands 一节里的命令（version 不在其中）。"""
    return tuple(command for command in COMMANDS if command.listed)


def dispatch_table():
    """名字 → 模块名。`suggest.command()` 用它判断「这个错名字像哪条命令」。"""
    return {command.name: command.module for command in COMMANDS}


def module_names():
    """全部处理函数所在模块（去重，按首次出现的顺序）。"""
    seen = []
    for command in COMMANDS:
        if command.module not in seen:
            seen.append(command.module)
    return seen
