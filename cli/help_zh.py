#!/usr/bin/env python3

# help_zh.py
# 中文手册的**说明文字**（`info wave-zh` / `man wave-zh` / `wave manual --zh`）。
#
# 只放翻译，不放结构：命令名、旗标写法、`<占位符>`、示例命令行全是代码片段，
# 一律从 cli/help.py 原样取用，不在这里重复一遍 —— 重复就会走散。
#
# 键必须与 help.py 里的**逐字相同**（`GLOBAL_FLAGS[i][0]` 与
# `COMMAND_HELP[cmd]["flags"][i][0]`）。test/meta/docs_test.bash 会逐项比对：
#
#   少一条  → 中文手册里那个旗标没有解释，读者以为是漏印
#   多一条  → 英文那边已经改名或删掉了，这里留着的是幽灵
#
# 所以加旗标时改两处，测试会拦。

# 与 help.GLOBAL_FLAGS 的旗标写法一一对应
GLOBAL_FLAGS_ZH = {
    "-s, --silent": "完全不输出，只靠退出码表达结果（压过 -v；适用于 install / upgrade / uninstall / link / unlink / selfupdate）",
    "-S, --show-error": "与 -s 同用时，命令失败仍打印错误（不带 🌊，方便脚本解析）",
    "--yes": "所有询问都答「是」（低于声明版本照装、跳过 --skip-ssl 的提醒、删旧版本、试官方源、回退上游）",
    "--no": "所有询问都答「不」：绝不降低任何安全措施",
    "-C, --continue": "断点续传",
    "-x, --proxy <string>": "HTTP/HTTPS 代理（例如 http://127.0.0.1:8080）",
    "--skip-ssl": "跳过 SSL 证书校验（不安全）",
    "--limit-rate <string>": "限速（例如 200K、1M、5M；不输入单位默认 B）",
    "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
    "--connect-timeout <string>": "握手最大时长",
    "--content-time <string>": "接收数据的最大时长",
    "--http-version <string>": "强制 HTTP 版本：auto、1.0、1.1、2、2-prior（需要自带 curl）",
    "--proto <list>": "curl 风格的协议白名单（例如 =https、-all,+https）",
    "--proto-redir <list>": "重定向后重新应用的协议白名单",
    "--proto-default <string>": "URL 未写 scheme 时使用的协议",
    "--tls-version <string>": "最低 TLS 版本：1.0、1.1、1.2、1.3",
    "--tls-max <string>": "最高 TLS 版本：1.0、1.1、1.2、1.3",
    "--retry <n>": "传输失败时重试几次（默认 2，最多 20；0 表示不重试）",
    "--retry-delay <string>": "两次重试之间等多久：5s、1min（默认 2s，最多 5min）",
    "-4, -6": "下载时强制使用 IPv4 或 IPv6",
    "--interface <string>": "把下载绑到某块网卡或某个源地址（例如 en0、utun3）",
    "--resolve <string>": "把一个主机名钉到指定地址：host:port:addr（可重复，curl 语法）",
    "--ciphers <string>": "TLS 1.2 及以下的 OpenSSL 密码套件列表",
    "--tls13-ciphers <string>": "TLS 1.3 的 OpenSSL 密码套件列表",
    "--ver <string>": "安装指定版本（仅 install；`--ver=1.0` 这种写法也认）",
    "-F, --force": "当前 macOS 版本低于软件包声明要求时仍继续安装",
    "SUMMERWAVE_PIP_INDEX": "环境变量。Python 依赖的 pip 源，默认 pypi.org/simple"
                            "（旧的 MACWAVE_ / LINUXWAVE_ 写法仍然认）",
    "SUMMERWAVE_CACERT": "环境变量。额外的根证书（PEM），用于企业网络重签或私有 CA 的镜像；"
                         "不设则用系统证书库",
}

# 与 help.COMMAND_HELP 一一对应：命令 → {desc, flags:{旗标写法: 说明}}
COMMANDS_ZH = {
    "install": {
        "desc": "安装一个软件包，或它的某个指定版本。一次可以装多个，用逗号分隔，"
                "每个都可以带自己的 @版本。",
        "flags": {
            "-C, --continue": "断点续传",
            "-x, --proxy <string>": "HTTP/HTTPS 代理（例如 http://127.0.0.1:8080）",
            "--skip-ssl": "跳过 SSL 证书校验（不安全）",
            "--limit-rate <string>": "限速（例如 200K、1M、5M；不输入单位默认 B）",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "--http-version <string>": "强制 HTTP 版本：auto、1.0、1.1、2、2-prior（需要自带 curl）",
            "--proto <list>": "curl 风格的协议白名单（例如 =https、-all,+https）",
            "--proto-redir <list>": "重定向后重新应用的协议白名单",
            "--proto-default <string>": "URL 未写 scheme 时使用的协议",
            "--tls-version <string>": "最低 TLS 版本：1.0、1.1、1.2、1.3",
            "--tls-max <string>": "最高 TLS 版本：1.0、1.1、1.2、1.3",
            "--retry <n>": "传输失败时重试几次（默认 2，最多 20；0 表示不重试）",
            "--retry-delay <string>": "两次重试之间等多久：5s、1min（默认 2s，最多 5min）",
            "-4, -6": "下载时强制使用 IPv4 或 IPv6",
            "--interface <string>": "把下载绑到某块网卡或某个源地址（例如 en0、utun3）",
            "--resolve <string>": "把一个主机名钉到指定地址：host:port:addr（可重复，curl 语法）",
            "--ciphers <string>": "TLS 1.2 及以下的 OpenSSL 密码套件列表",
            "--tls13-ciphers <string>": "TLS 1.3 的 OpenSSL 密码套件列表",
            "--no-link": "不动此软件包不带版本号的软链接（旧写法 --unlink 仍然可用）",
            "-F, --force": "当前 macOS 版本低于软件包声明要求时仍继续安装",
            "--raw": "给日志和脚本用的输出：不带 🌊、不带颜色、进度条用井号刻度",
            "--json-progress": "把安装过程写成 NDJSON 事件（plan / step / progress / done / error）",
            "-v, --verbose": "详细模式",
            "--yes": "所有询问都按「同意」处理：低于声明版本照装、跳过 --skip-ssl 的提醒、删掉旧版本、镜像没有这个包时试官方源、镜像上没有该版本时回退上游",
            "--no": "所有询问都按「拒绝」处理：绝不降低任何安全措施。只给长写法；`-y` 仍然接受，但不再宣传",
        },
    },
    "upgrade": {
        "desc": "把软件包升级到最新版本；使用 --all 可升级所有已装包，旧版本会被保留。"
                "使用 -X, --remove-old-versions 可升级同时移除旧版。",
        "flags": {
            "-a, --all": "升级所有有新版本的已装包",
            "-X, --remove-old-versions": "升级同时移除旧版",
            "-C, --continue": "断点续传",
            "-x, --proxy <string>": "HTTP/HTTPS 代理（例如 http://127.0.0.1:8080）",
            "--skip-ssl": "跳过 SSL 证书校验（不安全）",
            "--limit-rate <string>": "限速（例如 200K、1M、5M；不输入单位默认 B）",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "--http-version <string>": "强制 HTTP 版本：auto、1.0、1.1、2、2-prior（需要自带 curl）",
            "--proto <list>": "curl 风格的协议白名单（例如 =https、-all,+https）",
            "--proto-redir <list>": "重定向后重新应用的协议白名单",
            "--proto-default <string>": "URL 未写 scheme 时使用的协议",
            "--tls-version <string>": "最低 TLS 版本：1.0、1.1、1.2、1.3",
            "--tls-max <string>": "最高 TLS 版本：1.0、1.1、1.2、1.3",
            "--retry <n>": "传输失败时重试几次（默认 2，最多 20；0 表示不重试）",
            "--retry-delay <string>": "两次重试之间等多久：5s、1min（默认 2s，最多 5min）",
            "-4, -6": "下载时强制使用 IPv4 或 IPv6",
            "--interface <string>": "把下载绑到某块网卡或某个源地址（例如 en0、utun3）",
            "--resolve <string>": "把一个主机名钉到指定地址：host:port:addr（可重复，curl 语法）",
            "--ciphers <string>": "TLS 1.2 及以下的 OpenSSL 密码套件列表",
            "--tls13-ciphers <string>": "TLS 1.3 的 OpenSSL 密码套件列表",
            "-F, --force": "当前 macOS 版本低于软件包声明要求时仍继续安装",
            "--raw": "给日志和脚本用的输出：不带 🌊、不带颜色、进度条用井号刻度",
            "--json-progress": "把安装过程写成 NDJSON 事件（plan / step / progress / done / error）",
            "-v, --verbose": "详细模式",
            "--yes": "所有询问都按「同意」处理：低于声明版本照装、跳过 --skip-ssl 的提醒、删掉旧版本、镜像没有这个包时试官方源、镜像上没有该版本时回退上游",
            "--no": "所有询问都按「拒绝」处理：绝不降低任何安全措施。只给长写法；`-y` 仍然接受，但不再宣传",
        },
    },
    "reinstall": {
        "desc": "把已经装着的那个版本重新下载、重新装一遍，覆盖磁盘上的旧文件。"
                "适合同一个版本号下重出过产物、文件损坏，或者想把包按回已装的版本而"
                "不是升级的时候。",
        "flags": {
            "-a, --all": "重装所有已安装的软件包",
            "-C, --continue": "断点续传",
            "-x, --proxy <string>": "HTTP/HTTPS 代理（例如 http://127.0.0.1:8080）",
            "--skip-ssl": "跳过 SSL 证书校验（不安全）",
            "--limit-rate <string>": "限速（例如 200K、1M、5M；不输入单位默认 B）",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "--http-version <string>": "强制 HTTP 版本：auto、1.0、1.1、2、2-prior（需要自带 curl）",
            "--proto <list>": "curl 风格的协议白名单（例如 =https、-all,+https）",
            "--proto-redir <list>": "重定向后重新应用的协议白名单",
            "--proto-default <string>": "URL 未写 scheme 时使用的协议",
            "--tls-version <string>": "最低 TLS 版本：1.0、1.1、1.2、1.3",
            "--tls-max <string>": "最高 TLS 版本：1.0、1.1、1.2、1.3",
            "--retry <n>": "传输失败时重试几次（默认 2，最多 20；0 表示不重试）",
            "--retry-delay <string>": "两次重试之间等多久：5s、1min（默认 2s，最多 5min）",
            "-4, -6": "下载时强制使用 IPv4 或 IPv6",
            "--interface <string>": "把下载绑到某块网卡或某个源地址（例如 en0、utun3）",
            "--resolve <string>": "把一个主机名钉到指定地址：host:port:addr（可重复，curl 语法）",
            "--ciphers <string>": "TLS 1.2 及以下的 OpenSSL 密码套件列表",
            "--tls13-ciphers <string>": "TLS 1.3 的 OpenSSL 密码套件列表",
            "--no-link": "不动此软件包不带版本号的软链接（旧写法 --unlink 仍然可用）",
            "-F, --force": "当前 macOS 版本低于软件包声明要求时仍继续安装",
            "--raw": "给日志和脚本用的输出：不带 🌊、不带颜色、进度条用井号刻度",
            "--json-progress": "把安装过程写成 NDJSON 事件（plan / step / progress / done / error）",
            "--yes": "所有询问都按「同意」处理：低于声明版本照装、跳过 --skip-ssl 的提醒、删掉旧版本、镜像没有这个包时试官方源、镜像上没有该版本时回退上游",
            "--no": "所有询问都按「拒绝」处理：绝不降低任何安全措施。只给长写法；`-y` 仍然接受，但不再宣传",
        },
    },
    "prefix": {
        "desc": "打印 Summerwave 的安装根目录，可执行文件、链接与依赖都在这棵树下。"
                "这个路径是写死的（macOS 是 /opt/macwave，Linux 是"
                " /home/linuxwave/.linuxwave），没有配置文件，也搬不动。"
                "家目录下的路径写作 ~。加 --raw 只输出原样的绝对路径；"
                "`wave --prefix` 是 Homebrew 风格的简写，总是输出裸的绝对路径。"
                "`--raw` 在两种写法、任意位置都认（`wave --prefix --raw` 与"
                " `wave prefix --raw` 等价）。",
        "flags": {
            "--raw": "输出原样的绝对路径，不带 🌊 与颜色（给脚本用）",
        },
    },
    "shellenv": {
        "desc": "打印一段把 Summerwave 的目录加到 PATH 前面的 shell 代码。在 shell 配置里 "
                "eval 一次即可；它自己什么也不改。",
        "flags": {},
    },
    "mirror": {
        "desc": "显示每一类数据实际获取地址，包括仍在使用内置默认值的项。"
                "`set` 与 `unset` 把这些设置写进用户级文件，每条 wave 命令都会读它"
                "（macOS：`~/Library/Application Support/Summerwave/env.sh`，Linux："
                "`~/.config/summerwave/env.sh`）—— 从 Finder 启动的图形界面因此也拿得到"
                "镜像地址，不必先去改 shell 配置。真正的环境变量仍然优先于这个文件。",
        "flags": {
            "--all": "配合 set：一次写好站点地址（六类数据各自的路径由站点布局推导出来）",
            "--json": "以 JSON 格式输出配置",
            "--yaml": "以 YAML 格式输出配置",
            "--toml": "以 TOML 格式输出配置",
            "--raw": "输出 export 行",
            "--only-set": "配合 --raw：只导出用户改过的源（SUMMERWAVE_*_DOMAIN 变量），"
                          "其余继续走内置默认值",
            "--show-password": "输出真实密码",
            "--hide-user": "隐藏用户名",
        },
    },
    "catalog": {
        "desc": "把索引整份列出来：包名、本机能装的版本、一句话描述。"
                "底层是一份本地快照（整个索引的一个文件），`wave info` / `search` / "
                "`latest` 也用它，六小时后才回去问一次服务器有没有变。"
                "`--json` 是图形界面的浏览页要的形状，`--refresh` 强制重新下一份。",
        "flags": {
            "--json": "给机器读的输出（每个包一个对象）",
            "--refresh": "就算本地快照还新鲜，也重新下载一份",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "-v, --verbose": "详细模式",
        },
    },
    "index": {
        "desc": "查看、刷新或清空本地那几份索引快照。`wave catalog` 与 `wave info` 之所以"
                "快，靠的就是它。status 说它在哪、多大岁数、收了多少个包；refresh 重新"
                "下一次；clear 删掉，下一条命令会自己取新的。",
        "flags": {
            "--json": "给机器读的输出",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "-v, --verbose": "详细模式",
        },
    },
    "update": {
        "desc": "重新取一份包索引，让 `wave search` / `wave info` / `wave latest` 看到最新"
                "版本。不装、不升级任何已装的包（那是 `wave upgrade`），也不动 wave 自己"
                "（那是 `wave selfupdate`）。等价于 `wave index refresh` —— 单独给它一个"
                "词，是因为 apt / brew 的用户习惯敲 `update`。",
        "flags": {
            "--json": "给机器读的输出",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "-v, --verbose": "详细模式",
        },
    },
    "latest": {
        "desc": "将本机已装的版本与索引里的最新版本比较，不下载。",
        "flags": {
            "-a, --all": "检查每个已装软件包",
            "--json": "给机器读的输出（每个包一个对象）",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "-v, --verbose": "详细模式",
        },
    },
    "outdated": {
        "desc": "与 `wave latest --all` 同一次查询，但只报真的能更新的那些。不下载任何东西。"
                "`--json` 每个包一个对象，字段 name / installed / latest / status；status 取值："
                "update-available、up-to-date、local-is-newer、not-installed、not-in-index、"
                "no-version-list、index-unreadable。`--all` 连已最新的也列出来。",
        "flags": {
            "--json": "给机器读的输出（对象数组）",
            "--all": "连已经是最新的包也列出来",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "-v, --verbose": "详细模式",
        },
    },
    "doctor": {
        "desc": "只读体检：找出已经坏了、但平时不容易发现的地方 —— 版本目录里没有可执行"
                "文件、收据里记着却不在 bin/ 里的命令（missed）、悬空的链接、装了却没链接的包、"
                "bin/ 或 Shore/ 里不是 Summerwave 装的东西（unwaved）、没人引用的依赖树、"
                "还写着绝对路径的产物。什么都不会改动，每条发现都附上该跑哪条命令；"
                "退出码是发现的问题数，可以进脚本。",
        "flags": {
            "--raw": "机器可读：每条发现一行「严重程度<TAB>检查项<TAB>说明」",
            "--list-checks": "列出所有检查项及其检查内容",
        },
    },
    "uninstall": {
        "desc": "卸载某个包的一个版本。一次可以卸多个，用逗号分隔；同一个包可以用 @ 连写"
                "多个版本，或写 @all 表示它的全部版本。不带版本号的链接会自动退到剩下的"
                "最高版本，并在最后一个版本被卸载时一起消失。",
        "flags": {
            "-a, --all": "卸掉这个包的全部版本（不能与 @<版本> 混用）",
            "--no-link": "不动此软件包不带版本号的软链接（旧写法 --unlink 仍然可用）",
            "-F, --force": "即使还有别的软件包依赖它，也照删",
        },
    },
    "list": {
        "desc": "列出已安装的软件包及其版本，排成两竖列。索引里声明的别名会跟在"
                "安装名后面，例如 `java@21.0.13.1 (alias: openjdk)`。",
        "flags": {
            "--raw": "给脚本用的纯文本：一行一个，不带 🌊，不分列（只写真实安装名）",
            "--json": "以 JSON 输出：每个包只出现一次，已装版本收进数组；有别名时带 aliases",
        },
    },
    "status": {
        "desc": "读取安装树，报告装了什么、装在哪、多大、何时装的、是你显式装的还是"
                "被依赖带进来的，以及哪些软件包依赖它。不下载任何东西。",
        "flags": {
            "--json": "以 JSON 输出：一个对象，含每个已装软件包的全部字段",
            "--raw": "一行一个 name@version，与 list --raw 同形",
        },
    },
    "search": {
        "desc": "在软件包索引（线上）里搜索。--all 不要求关键词，直接列全部。",
        "flags": {
            "--all": "列出索引里的全部软件包（不需要关键词）",
            "--json": "以 JSON 输出：{query, all, packages}",
        },
    },
    "info": {
        "desc": "显示作者、简介、主页、别名，以及已安装版本与索引里的可用版本。"
                "参数也可以写索引里声明的别名。",
        "flags": {
            "--json": "以 JSON 格式输出",
            "--yaml": "以 YAML 格式输出",
            "--toml": "以 TOML 格式输出",
            "--raw": "输出原格式",
        },
    },
    "selfupdate": {
        "desc": "把 Summerwave 自身更新到自更新仓库里发布的版本。`--check` 只回答"
                "「有没有新版本」，什么都不改 —— 与 `wave update`（刷索引）和 "
                "`wave upgrade`（升级软件包）不是一回事。",
        "flags": {
            "--check": "只报告有没有新版本，不下载、不改动任何东西",
            "--json": "配合 --check：机器可读（current / latest / update_available）",
            "--max-time <string>": "单次请求最大时长（40s、1min、1min20s、2h；不输入单位默认 s）",
            "--connect-timeout <string>": "握手最大时长",
            "--content-time <string>": "接收数据的最大时长",
            "--dry-run": "只打印会更新到什么、会做什么，不做任何改动（不下载、不询问协议）",
        },
    },
    "changelog": {
        "desc": "把 GitHub Release 的发布说明打印到终端，先看清改了什么再决定要不要升级。"
                "不带版本号显示最新一版；给出版本号按 tag 的版本段匹配。",
        "flags": {
            "--zh": "只打印中文那一段",
            "--en": "只打印英文那一段",
        },
    },
    "link": {
        "desc": "创建一个不带版本号的快捷方式，或把它改指到另一个已安装版本。"
                "之后的安装与卸载会自动维护它。",
        "flags": {
            "--all, -a": "对所有已装包生效",
        },
    },
    "unlink": {
        "desc": "删掉那个不带版本号的快捷方式。之后再卸载也不会重新创建。",
        "flags": {
            "--all, -a": "对所有已装包生效",
        },
    },
    "linkquery": {
        "desc": "显示那个不带版本号的快捷方式指向哪个版本，格式是 名字 => 版本。"
                "不带包名（或加 --all）时列出所有已装包，终端够宽就排成两列。",
        "flags": {
            "--all, -a": "对所有已装包生效（不带包名时就是默认行为）",
            "--raw": "给脚本用的纯文本：一行一个 名字@版本，不带 🌊，不分列",
        },
    },
    "relink": {
        "desc": "把树里新冒出来的命令补上不带版本号的链接 —— 典型场景是 "
                "`pip install` 把脚本写进了 Shore/python3/<版本>/bin/，"
                "而 PATH 上只有 <根>/bin。已有的链接一律不动，所以它不会撤销 `wave unlink`。",
        "flags": {},
    },
    "version": {
        "desc": "打印当前安装的 Summerwave 版本。`--json` 另加协议号与这份 CLI 能做的事"
                "（capabilities）—— 图形界面据此判断对面是老版本还是新版本，"
                "不必等某条命令失败再猜。",
        "flags": {
            "--json": "给机器读的输出（version / protocol / capabilities）",
            "--raw": "给脚本用的纯文本：不带 🌊、不带颜色",
        },
    },
    "manual": {
        "desc": "显示完整手册（与 man / info 里的是同一份内容），可按命令名只看一节。",
        "flags": {
            "--zh": "输出中文版",
            "--en": "输出英文版",
            "--color": "给标题与旗标上色（默认纯文本）",
        },
    },
    "help": {
        "desc": "显示与 `wave -h` 相同的简版帮助：全部命令、旗标与示例。",
        "flags": {
            "--zh": "输出中文版",
            "--all": "显示完整列表，含高级网络旗标（也可用 --help-all）",
        },
    },
}


# -------------------- `wave -h --zh` 那几节 --------------------
#
# 结构完全照 cli/help.OVERVIEW 走，这里只提供「节标题 + 每条说明」。
# 缺条目会直接抛 KeyError（而不是悄悄漏印），test/meta/docs_test.bash 也会比对。

OVERVIEW_TITLES = {
    "commands": "命令",
    "flags": "旗标",
    "global": "全局旗标（任何命令都能用）",
    "special": "特殊旗标",
    "links": "不带版本号的链接",
}

OVERVIEW_DESC = {
    "commands": {
        "install": "安装软件包（最新版本），一次可装多个",
        "upgrade": "把软件包升级到最新版本",
        "uninstall": "卸载软件包，一次可卸多个",
        "doctor": "只读体检：检查安装树有没有坏掉的地方",
        "list": "列出已安装的软件包",
        "status": "详细列出本机安装情况（只读本地）",
        "search": "在软件包索引（线上）里搜索",
        "info": "显示软件包的详细信息",
        "selfupdate": "把 Summerwave 自身更新到最新版本",
        "changelog": "打印某个 Summerwave 版本的发布说明",
        "link": "给已装软件包创建不带版本号的链接",
        "unlink": "删除那些不带版本号的链接",
        "linkquery": "查看不带版本号的链接指向哪个版本",
        "relink": "给树里新出现的命令补上链接（如 pip 装的命令）",
        "mirror": "显示各类数据实际从哪个地址取",
        "catalog": "列出索引里的所有包（一份本地快照，`--json` 给图形界面）",
        "index": "查看 / 刷新 / 清空本地的索引快照",
        "update": "刷新索引（不装包、不更新 wave 自身）",
        "latest": "显示哪些软件包有新版本",
        "outdated": "列出能更新的已装包（`--json` 给图形界面）",
        "reinstall": "重装已装的那个版本（不升级）",
        "transfer": "让已装的软件包不再依赖安装目录的绝对路径",
        "shellenv": "打印把 Summerwave 加进 PATH 的 shell 代码",
        "prefix": "打印 Summerwave 的安装根目录（prefix）",
        "manual": "显示完整手册（与 man、info 里的是同一份）",
        "help": "显示简版帮助（等同 `wave -h`）",
    },
    "flags": {
        "-h, --help": "查看任意命令的帮助",
        "--help-all": "显示完整帮助，含高级网络旗标",
        "-V, --version": "打印版本信息",
        "--prefix": "打印裸的安装前缀（等同 `wave prefix --raw`）",
        "-v, --verbose": "详细模式",
    },
    "special": {
        "wave install <pkgname>@<version>": "下载某个指定版本的软件包",
        "--no-link": "不动此软件包不带版本号的软链接（旧写法 --unlink 仍然可用）",
        "-X, --remove-old-versions": "升级同时移除旧版",
        "--all, -a": "对所有已装包生效（upgrade / link / unlink / linkquery）",
    },
    "links": {
        "wave link <name>": "把软件包链接到它已装的最高版本",
        "wave linkquery <name>": "查看 <name> 链接到了哪个版本（例如 🌊 ffmpeg@9.0）",
        "wave unlink <name>": "删掉那个链接",
        "wave relink [<name> ...]": "给树里新出现的命令补上链接"
                               "（例如 pip 装的命令，它在树里新写了可执行文件）",
    },
}
OVERVIEW_DESC["global"] = GLOBAL_FLAGS_ZH

OVERVIEW_NOTES = {
    "links": "链接在安装时创建、卸载时重新指向；--no-link 不会留下指向空的链接。",
}


def overview():
    """按 cli/help.OVERVIEW 的结构给出中文版；缺一条就抛 KeyError。"""
    import help as help_en

    sections = []
    for section in help_en.OVERVIEW:
        section_id = section["id"]
        rows = []
        for kind, spec, _english in section["rows"]:
            desc = OVERVIEW_DESC[section_id][spec]
            rows.append((kind, spec, desc))
        sections.append({"id": section_id,
                         "title": OVERVIEW_TITLES[section_id],
                         "rows": rows})
    return sections
