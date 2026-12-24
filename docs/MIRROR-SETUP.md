# 搭建 Summerwave 镜像站（宝塔 + 香港轻量服务器）

面向国内用户。**为什么要做镜像**：从大陆访问 `github.com` 极不稳定 —— 实测连测三次，两次在 20 秒内连 TCP 都没建立；同一时刻国内镜像站 37~78 ms 就返回了。Summerwave 的产物又偏大（pandoc 40 MB、ollama 172.9 MB），这种链路基本下不完。

## 整体链路

```
上游（jqlang/jq、conda-forge…）
   │  ① GitHub Actions 抓取（Runner 就在 GitHub 机房内，不受大陆出口影响）
   ▼
SummerwaveOrg/Bottle · Releases      每个包一个 tag，资产名 <包名>@<版本>.<架构><扩展名>
   │  ② 香港服务器同步（国际链路，正常）
   ▼
mirror.repohub.top/Summerwave       宝塔 + nginx，纯静态文件树
   │  ③ 大陆用户下载（20~50 ms）
   ▼
用户机器
```

三段的职责不能混：**抓上游只在 Actions 里做**，香港只负责「复制 + 服务」，用户的机器只读镜像。

## 每一个联网的地方都能指向镜像

客户端只从这几处取东西，每一处都有一个环境变量，设了就整体改道——没有哪一处
偷偷回落到 GitHub（`scripts/check_domain_defaults.py` 会盯着 shell 里内联的那两份）。

| 取什么 | 环境变量 | 镜像上放成 |
|---|---|---|
| 索引记录（`_<名>@<版本>`、`_<名>@common`） | `SUMMERWAVE_API_DOMAIN` | 与 Sealane 仓库根同构 |
| 列包名 / 列版本 | 同上 | `<api>/versions`、`<api>/<名>/versions` |
| 包载荷 | `SUMMERWAVE_BOTTLE_DOMAIN` | `<包名>/<文件名>` |
| 依赖载荷 | `SUMMERWAVE_DEPS_DOMAIN` | `<依赖名>/<文件名>` |
| Summerwave 自身的文件 | `SUMMERWAVE_CORE_DOMAIN` | `<版本>/<路径>` |
| 自更新（发布列表、install.sh 与其签名） | `SUMMERWAVE_RELEASE_DOMAIN` | `…/releases/latest`、`…/releases/tags/<tag>`、`…/releases/assets/<id>` |
| 自带 CPython | `SUMMERWAVE_PYTHON_DOMAIN` | `<文件名>`（摊平放四个 tar.gz） |
| 内置运行时（自带 curl） | `SUMMERWAVE_RUNTIME_DOMAIN` | `curl-<版本>/<文件名>` |
| pip | `MACWAVE_PIP_INDEX` | 一个 PEP 503 索引 |

### 只装一两个包：在本机摊一份小镜像

镜像站不可达（校园网出口被丢包、服务器维护）时，不必等它恢复 —— `wave` 只认
「地址 + 索引 + 产物」，这三样恰好就是一份静态目录树。`scripts/mirror-local.sh`
把想要的包从 GitHub 取下来摆好，然后本机起一个静态服务器：

```bash
scripts/mirror-local.sh hamc            # 取记录 + 产物，校验 sha256，起在 127.0.0.1:8712
# 另一个终端：
wave mirror set --all http://127.0.0.1:8712
wave install hamc                        # 之后想装什么，先把它加进这份小镜像
```

三个容易踩的坑，脚本已经处理：

- **目录结构必须是 `<root>/sealane/HEAD/<包>/…` 与 `<root>/bottle/<包>/…`** —— 这是
  `wave mirror set --all <url>` 拼出来的路径，多一层或少一层都会 404。
- **必须有 `<api>/versions` 与 `<api>/<包>/versions`** —— 安装不带版本号时要先查版本
  列表，缺这一份会停在「cannot reach the package list」。
- 回环 `http://` 是白名单里的例外（`net/domains.py` 的 `LOOPBACK_HOSTS`），不需要
  https；`set --all` 写进用户级设置文件，所以 GUI 也生效。

撤销用 `wave mirror unset <name>`（逐个键），或 `wave mirror` 看当前来源再改回去。


### 每一个 URL 是怎么拼出来的

镜像站只要按这张表把文件摆好，客户端不需要任何额外配置。**域名之后的部分都是固定的**，
换镜像只换环境变量。

| 变量 | 客户端拼出的 URL | 镜像上放成 |
|---|---|---|
| `SUMMERWAVE_API_DOMAIN` | `<api>/<包名>/_<包名>@<版本>.<os>-<arch>` | 与 Sealane 仓库根同构 |
| | `<api>/<包名>/_<包名>@common` | 同上 |
| | `<api>/versions`（列包名） | 一行一个包名 |
| | `<api>/<包名>/versions`（列版本） | 一行一个版本号 |
| `SUMMERWAVE_BOTTLE_DOMAIN` | `<bottle>/<包名>/<文件名>`（文件名里的 `@` 编码成 `%40`） | 普通目录树 |
| `SUMMERWAVE_DEPS_DOMAIN` | `<deps>/<依赖名>/<文件名>` | 同上 |
| `SUMMERWAVE_CORE_DOMAIN` | `<core>/<ref>/<仓库内路径>` | 与仓库树同构 |
| `SUMMERWAVE_PYTHON_DOMAIN` | `<python>/<文件名>`（如 `cpython-3.14.9-macos-amd64.tar.gz`） | 四个 tar.gz 摊平 |
| `SUMMERWAVE_RUNTIME_DOMAIN` | `<runtime>/curl-<版本>/<文件名>` | 按组件版本分目录 |
| `SUMMERWAVE_RELEASE_DOMAIN` | `<release>/releases/latest` | GitHub 那份 JSON 的副本 |
| | `<release>/releases?per_page=N` | 同上（预览渠道） |
| | `<release>/releases/tags/<tag>` | 同上 |
| | `<release>/releases/download/<tag>/install.sh` 与 `.sig` | 两个文件 |
| `MACWAVE_PIP_INDEX` | PEP 503 索引 | 任意 PyPI 镜像 |

`runtime/` 是内置运行时仓库的 Release 资产，`mirror-sync.sh` 目前只同步
`bottle/` 与 `deps/`；curl 这类内置组件升级时，按上面的路径手动 `rsync`
一次即可。它变化很少，不值得为它把同步脚本再加一条网络依赖。

### 为什么有些地方以前设不了

只有一类原因：**URL 里带着 GitHub 分配的 asset id**（`/releases/assets/<id>`）。
id 是递增整数，静态站无法对应，所以那些地方只能连 GitHub。已经全部改成双路：

| 位置 | GitHub 模式 | 镜像模式（按文件名） |
|---|---|---|
| 自带 CPython | `<api.github.com>/repos/…/releases/assets/<id>` | `<python>/<文件名>` |
| 自更新的 `install.sh` | 同上 | `<release>/releases/download/<tag>/install.sh` |

判据是**域名形状**：`https://api.github.com/` 开头走 asset id，其余一律按文件名。
所以镜像与 GitHub 的差别对客户端是透明的。

另有两处走 GitHub 的 contents API（列包名、列版本），镜像顶不了那台机器；设了
`SUMMERWAVE_API_DOMAIN` 之后客户端改读镜像自己产出的 `<api>/versions` 与
`<api>/<名>/versions`（一行一个名字）。

## 为什么根目录是 `Summerwave/` 而不是整个域名

域名顶层留给别的产品。LinuxWave 很可能也要镜像站，那时它用 `mirror.repohub.top/LinuxWave`，
两套互不干扰：

```
/www/wwwroot/mirror.repohub.top/
├── Summerwave/          ← 本项目
│   ├── bottle/
│   ├── deps/
│   └── selfupdate/
└── LinuxWave/        ← 预留，现在不用创建
```

`LinuxWave/` 只是**预留位置**，知道有这回事即可，本文任何一步都不需要建它。将来 LinuxWave
要镜像时，它用 `mirror.repohub.top/LinuxWave`，与这里互不干扰。

所以本文所有路径都带 `Summerwave/` 这一层，环境变量的值也要带上。
**注意大小写**：目录名是 `Summerwave`，首字母大写，与仓库名一致。Linux 上无所谓，但保持一致省得以后混。

## 前置条件

| 项 | 说明 |
| --- | --- |
| 服务器 | 香港轻量应用服务器，1 核 1G 起，**30 Mbps 峰值带宽**，Ubuntu 22.04 / Debian 12 |
| 域名 | 一条 A 记录指向服务器公网 IP |
| 备案 | **不需要**。备案只针对中国大陆境内的服务器 |
| SSL | 宝塔里用 Let's Encrypt 免费申请 |

**不要买大陆节点**：那需要 ICP 备案，而备案要求域名在工信部批复的注册服务机构注册 —— 在 NameSilo 这类海外注册商注册的域名通常过不了。

**带宽是重点**。轻量服务器标的都是峰值带宽：

| 带宽 | 实际速度 | 下 ollama（172.9 MB） |
| --- | --- | --- |
| 5 Mbps | ~0.6 MB/s | 约 5 分钟 |
| 30 Mbps | ~3.7 MB/s | 约 47 秒 |

另外留意月流量包（通常 1 TB）。那是给**用户下载**算的，超出会限速或另计费。

## 第一步：服务器与宝塔

购买后记下**公网 IP** 和 root 密码，SSH 登录，按宝塔官网给出的对应系统命令安装面板。

装完先做三件安全事：

1. 面板设置里改掉默认端口 8888（该端口被全网扫描）；
2. 开启「面板 SSL」；
3. 软件商店只装 **Nginx**，**不装 PHP、不建数据库** —— 镜像站没有任何后端逻辑，少一个攻击面。

## 第二步：DNS

加一条 A 记录：

```
mirror.repohub.top    A    <服务器公网 IP>
```

生效判断：`ping mirror.repohub.top` 返回的正是那个 IP。**必须在下一步之前生效**，否则 SSL 申请会失败。

## 第三步：建站

宝塔 → 网站 → 添加站点：

| 项 | 值 |
| --- | --- |
| 域名 | `mirror.repohub.top` |
| 根目录 | `/www/wwwroot/mirror.repohub.top`（站点根；Summerwave 的数据在它下面的 `Summerwave/`） |
| PHP 版本 | **纯静态** |
| 数据库 | 不创建 |

## 第四步：放入文件

最终必须是这个结构……

> **`ROOT` 必须等于 nginx 里 `alias` 指的那棵树。** 本文下面所有路径都以
> `/www/wwwroot/mirror.repohub.top` 为例，但**服务器上未必是这个目录** —— 实测
> `mirror.repohub.top` 的 nginx 把它指到了 `/srv/mirror/`：
>
> ```nginx
> location ^~ /Summerwave/infosource/ {
>     alias /srv/mirror/Summerwave/infosource/;
> }
> ```
>
> 同步脚本默认往 `/www/wwwroot/mirror.repohub.top/Summerwave` 写。**两棵树对不上时，
> 同步照样「成功」，日志全绿，而客户端读的是另一棵没人更新的树** —— 症状是某个
> 新发布的包在客户端「不在索引里」，其余包一切正常，排查时最容易被误判成上游数据
> 没同步。两行命令先确认现场：
>
> ```bash
> nginx -T 2>/dev/null | grep -A2 'location .*Summerwave' | grep -E 'location|alias'
> curl -sI https://mirror.repohub.top/Summerwave/sealane/HEAD/README.md | grep -i content-length
> ls -l "$ROOT/Summerwave/sealane/HEAD/README.md"    # 大小要与上一条一致
> ```
>
> 自查一律走 `https://` 或带 `Host` 头：`http://127.0.0.1/…` 在开了「强制 HTTPS」的
> 站点上只返回 301，拿到的不是内容（见第七步）。
>
> 对不上就二选一：把 cron 里的 `ROOT` 改成 `alias` 那个目录，或者让 `alias` 指向
> `ROOT`（例如把 `/srv/mirror` 换成指向同一棵树的符号链接，注意先迁移数据）。
>
> 还有一种常见的历史包袱：**站点被一个个 `location` 手工拼出来**，于是同一台机器上
> 同时存在 `Summerwave/Summerwave/`（放着 `bottle`、`deps`）、`Summerwave/infosource/`、
> `Summerwave/core/` 等不同的树。这种情况下 `DEST=$ROOT/Summerwave` 里没有 `bottle/`，
> 清单重建会在最后一步失败。两条路：
>
> - 用 `MIRROR_ROOT` 指到真正有 `bottle/` 的那一层（不必搬数据）：
>   `ROOT=/srv/mirror MIRROR_ROOT=/srv/mirror/Summerwave/Summerwave ./mirror-sync.sh --no-payloads`
>   （`ls` 一下确认哪一层有 `bottle/`：`ls -d /srv/mirror/Summerwave/*/bottle`）
> - 或者一次搬干净，让站点只剩一层：
>
>   ```
>   /srv/mirror/Summerwave/{bottle,deps,infosource/HEAD,core,selfupdate,python}
>   ```
>
>   然后把 nginx 收成一条 `location ^~ /Summerwave/ { alias /srv/mirror/Summerwave/; }`。
>   这条最省事：客户端的六类地址全都落在这一个前缀下面。

结构：

```
/www/wwwroot/mirror.repohub.top/
└── Summerwave/
    ├── infosource/
    │   └── HEAD/                     ← ref 那一层，客户端默认地址里就有
    │       ├── README.md
    │       ├── versions              ← 包名清单（build_versions_index.py 生成）
    │       └── pkg/pkginfo/
    │           ├── versions          ← 版本号清单（同上）
    │           └── jq/
    │               └── versions
    ├── selfupdate/
    │   └── macwavedata/latest.toml   ← 没有 ref 层
    ├── python/
    │   └── pythondata/…
    ├── core/
    │   └── 4.4/…                     ← 分支就是那一层
    ├── bottle/
    │   └── jq/
    │       └── jq@1.7.1.macos-arm64
    └── deps/
        └── libidn2/
            └── libidn2@2.3.7.macos-arm64.tar.gz
```

**只有 `infosource/` 在地址里多一层 ref，其余都没有。** 这不是设计不一致而是跟着上游
地址走的：`SeaLane` 的默认地址是 `…/SummerwaveOrg/SeaLane/HEAD`（`HEAD` 是默认分支的
别名），`selfupdate` / `python` 的默认地址以 `/main` 结尾、客户端拼路径时不再接 ref，
`core` 拼的是分支名。

磁盘上那层 `HEAD` 有两种做法，**选一种并保证客户端拿到的就是同步脚本写的那棵树**：

| 做法 | 做法细节 |
| --- | --- |
| A. 铺进真实目录（**`mirror-sync.sh` 从 4.4 起默认这么做**） | `rsync` 目标就是 `$DEST/sealane/HEAD/`，站点只写一条 `alias /…/Summerwave/infosource/` 即可 |
| B. nginx 别名 / 符号链接 | 数据放 `$DEST/infosource/`，用 `location ~ ^/Summerwave/sealane/HEAD/(.*)$ { alias …/Summerwave/infosource/$1; }` 顶上（早先的服务器是这么做的） |

两种都能用，**但别名指错地方的后果很隐蔽**：客户端照样 200、`wave install` 却发现
某个新包「不在索引里」，因为 `/HEAD` 指向的是一份没人再更新的旧拷贝。判断办法是比
`README.md` 的 `content-length` / `Last-Modified` 与磁盘上的那份：

```bash
curl -sI "$SUMMERWAVE_API_DOMAIN/README.md" | grep -iE 'content-length|last-modified'
ls -l /www/wwwroot/mirror.repohub.top/Summerwave/SeaLane/README.md
# 两行不一致 = /HEAD 没有指向同步出来的那棵树
```

而少了 `HEAD` 那一层（或别名指错），**所有**包的「列出版本」都会 404 —— 症状是
`wave install` 说「读不到版本清单」，`wave search`、`wave latest` 一起失灵。

**这一步最容易出错**：很多压缩工具会在外面多包一层目录，解出来变成 `.../mirror/bottle/...`，于是 URL 里凭空多出 `/mirror`，全部 404。

检查方法：

```bash
ls /www/wwwroot/mirror.repohub.top/Summerwave/
# 必须直接看到 bottle 和 deps，不能再多一层 Summerwave/Summerwave/
```

文件怎么来，两种方式：

**方式 A（推荐，从 GitHub Releases 拉）**

在服务器上执行，它按索引里的清单逐个下载并校验 sha256：

```bash
git clone --depth 1 https://github.com/SummerwaveOrg/Summerwave /tmp/summerwave-src
git clone --depth 1 https://github.com/SummerwaveOrg/SeaLane /tmp/infosource

python3 /tmp/macwave-src/scripts/sync_payloads.py \
  --infosource /tmp/infosource \
  --out /www/wwwroot/mirror.repohub.top/Summerwave \
  --source payload \
  --jobs 6
```

`--source payload` 表示「从我们自己的 Release 取」而不是打扰上游。首次全量约 1.5 GB，之后重复运行只补新增（已存在且校验通过的文件会跳过）。

**方式 B（少量文件）**：从 Release 页面手动下载附件，用宝塔「文件」上传。

## 第四步补充：给每个 core 分支打一个整包

`mirror-sync.sh` 会在同步完 core 之后，往每个分支目录里再放一个 `archive.tar.gz`。

**这一步省的是延迟，不是带宽。** 客户端装一次要取整棵代码树（约 90 个文件）。逐文件下载在
70 ms 往返的网络下，光延迟就白等 6 秒——镜像本来是为了更快，结果比直连还慢。有了整包，
一次请求就拿全，而且**整包里的每个文件仍然逐条对 sha256**，打包不降低安全性。

```
<ROOT>/Summerwave/core/<分支>/
├── lib/  cli/  config/  …     ← 逐文件（备份路径，整包失效时用）
└── archive.tar.gz             ← 整包，顶层目录是 <分支>/
```

客户端取的是 `<CORE>/<分支>/archive.tar.gz`，解包用 `tar --strip-components=1`
（所以包里必须有一层 `<分支>/` 顶层目录，`mirror-sync.sh` 已经这么打了）。

**镜像上没有这个文件也没关系**：客户端下载失败会打印一行黄色提示，然后自动退回逐文件
下载，功能完全不受影响。所以老镜像不用急着升级。

自检：

```bash
# 1) 文件在、大小合理（约 1–2 MB）
ls -lh /srv/mirror/Summerwave/core/<分支>/archive.tar.gz

# 2) 顶层目录必须是 <分支>/
tar -tzf /srv/mirror/Summerwave/core/<分支>/archive.tar.gz | head -3

# 3) 能被客户端的解包参数正确吃掉
mkdir -p /tmp/chk && tar -xzf /srv/mirror/Summerwave/core/<分支>/archive.tar.gz \
    -C /tmp/chk --strip-components=1 && ls /tmp/chk   # 应直接看到 lib cli config
```

## 第五步：nginx 缓存头

文件永不覆盖（要改就发新的版本后缀，例如 `1.7.1-1`），所以可以放心让客户端长期缓存。

宝塔 → 网站 → 设置 → 配置文件，在 `server { }` 内加入：

```nginx
# 文件名里带 @（URL 中是 %40），nginx 会自动解码，这里只加缓存头
location ~ @ {
    add_header Cache-Control "public, max-age=31536000, immutable";
}

location ~* \.(tar\.gz|tgz|zip|tar\.bz2|tar\.xz|conda)$ {
    add_header Cache-Control "public, max-age=31536000, immutable";
}
```

改完在宝塔里重载 nginx。

> 缓存头解决的是「重复下载不再回源」。**限速、防爆破、以及校园网 NAT 下怎么限才
> 不误伤自己人**，见后面的[「别被打穿」](#别被打穿限速防爆破与校园网)一节。

### 宝塔的「敏感文件」规则会误杀 `core` 树

宝塔建的 vhost 末尾自带一条按**文件名**一刀切的规则，把 `LICENSE`、`README.md`、
`pyproject.toml`、`*.log`、`.gitignore`、`go.mod` 之类的名字一律 `return 404`。它防的是
「误传到站点根目录的源码文件」，但 `Summerwave/core/<分支>/` 本来就是**整棵源码树**，
更新清单会逐文件下载，其中就有 `info/LICENSE`：

```
🌊 Downloading info/LICENSE...
curl: (56) The requested URL returned error: 404
```

2026-11-24 发 MacWave 4.6.0 时客户端就卡在这一个文件上（`info/LICENSE` 是 MacWave 4.6 新加进安装树的）。
症状极具误导性：之前几十个文件都是 200，只有最后一个失败，看着像文件没同步。

放行 `core` 树（**必须用正则 location，且写在按文件名规则之前** —— 正则 location 按
出现顺序取第一个命中；宝塔的敏感文件规则在 vhost 里靠近末尾，把这段放进
`/www/server/panel/vhost/nginx/extension/<站点>/*.conf` 就自然排在它前面）：

```nginx
# /Summerwave/core/<分支>/ 是整棵源码树，info/LICENSE 这类名字必须能取到；
# auth_basic 不写 off，仍然要密码。
location ~* ^/Summerwave/core/[^/]+/ {
    add_header Cache-Control "public, max-age=300";
}
```

`deps/`、`bottle/` 的路径不受影响（它们有自己的 `location` 与后缀规则，且不含这些文件名）。

**`/Summerwave/runtime/` 还要单独放行一次。** 宝塔的「敏感目录」规则里有
`runtime` 这一段：

```nginx
location ~* /(…|node_modules|runtime)/ { return 404; }
```

它是大小写不敏感的正则，会把 `SUMMERWAVE_RUNTIME_DOMAIN` 的默认路径整个吃掉。
用 `^~` 前缀 location 压过正则（`^~` 命中后不再看正则），`auth_basic` 不写
`off`，仍然要密码：

```nginx
location ^~ /Summerwave/runtime/ {
    try_files $uri =404;
}
```

症状是产物文件全都在服务器上、`ls` 看得到，HTTP 却一律 404；`manifest.json`
和 `curl@…` 都一样。

改完 `nginx -t && nginx -s reload`，然后**带凭据**抽查三个点：

```bash
# 1) 被误杀的那个文件：应为 200，字节数与服务器上 ls 一致
curl -sS -u '<用户>:<密码>' -o /dev/null -w '%{http_code} %{size_download}\n' \
     https://mirror.repohub.top/Summerwave/core/4.6/info/LICENSE
# 2) 普通代码文件：应为 200
curl -sS -u '<用户>:<密码>' -o /dev/null -w '%{http_code}\n' \
     https://mirror.repohub.top/Summerwave/core/4.6/cli/silent.py
# 3) 不带凭据：应为 401（放行不等于公开）
curl -sS -o /dev/null -w '%{http_code}\n' \
     https://mirror.repohub.top/Summerwave/core/4.6/info/LICENSE
```

顺手确认敏感名字在**别处**仍然被挡：在站点根目录临时 `touch zz-probe.gitignore`，
带凭据请求应得 404，验完删掉。

## 第六步：SSL

宝塔 → 网站 → 设置 → SSL → Let's Encrypt，申请后打开「强制 HTTPS」。

## 第七步：验证

浏览器直接打开（注意 `@` 在 URL 里写作 `%40`）：

```
https://mirror.repohub.top/Summerwave/bottle/jq/jq%401.7.1.macos-arm64
```

能下载就说明镜像站可用。再量一下速度：

```bash
curl -o /dev/null -w '速度 %{speed_download} B/s\n' \
  https://mirror.repohub.top/Summerwave/bottle/jq/jq%401.7.1.macos-arm64
```

**在服务器上自查时不要用 `http://127.0.0.1/…`。** 站点开了「强制 HTTPS」，这个地址
返回的是 **301**，不是内容；`curl` 不加 `-L` 时拿到的 301 页面正文只有 7 行，
`wc -l` 数出来就是 7 —— 看着像「清单只剩 7 个包」，其实一个包都没读到。三种正确写法：

```bash
# A. 带 Host 头，让 nginx 用对 server 块（http 会 301，所以用 https）
curl -sk --resolve mirror.repohub.top:443:127.0.0.1 \
     https://mirror.repohub.top/Summerwave/sealane/HEAD/pkg/pkginfo/versions | wc -l

# B. 直接走域名（最省事）
curl -s https://mirror.repohub.top/Summerwave/sealane/HEAD/pkg/pkginfo/versions | wc -l

# C. 只看状态码时记得跟随跳转
curl -sL -o /dev/null -w '%{http_code}\n' \
     https://mirror.repohub.top/Summerwave/sealane/HEAD/pkg/pkginfo/columbula/versions
```

另外 `nginx -T` 里还有一个 `server_name 127.0.0.1` 的监控块（只放 `nginx_status`），
它没有 Summerwave 那套 `alias` —— 用 `127.0.0.1` 自查时容易被它或 301 误导。

同时确认校验值没被中间环节改坏：

```bash
curl -fsSL https://mirror.repohub.top/Summerwave/bottle/jq/jq%401.7.1.macos-arm64 | shasum -a 256
# 与 infosource 里 _jq@1.7.1.macos-arm64 的 sha256 应当逐字相同
```

## 第八步：首次安装就走镜像

前面几节假设 Summerwave 已经装好了。但首次安装时用户还没有 `~/.zshrc` 里的那几行，所以要把变量
写在**同一条命令的前面**：

```bash
SUMMERWAVE_CORE_DOMAIN=https://mirror.repohub.top/Summerwave/core \
SUMMERWAVE_SELFUPDATE_DOMAIN=https://mirror.repohub.top/Summerwave/selfupdate \
SUMMERWAVE_PYTHON_DOMAIN=https://mirror.repohub.top/Summerwave/python \
SUMMERWAVE_RUNTIME_DOMAIN=https://mirror.repohub.top/Summerwave/runtime \
/bin/bash -c "$(curl -fsSL https://mirror.repohub.top/Summerwave/core/lib/install.sh)"
```

**注意 `install.sh` 那一行本身也要能取到。** 如果镜像开了 HTTP 基本认证（401），
上面这条命令会停在 `curl` 那一步 —— 而 `MACWAVE_*_DOMAIN` 只管 Summerwave 自己发的
请求，管不到外层的 `curl`。三条出路，按推荐顺序：

1. **给这一条路径开匿名只读**（推荐）。`install.sh` 是 Apache-2.0 的公开代码，挡它没有
   意义；二进制与索引继续要认证即可：

   ```nginx
   location = /Summerwave/core/lib/install.sh {
       auth_basic off;
       alias /www/wwwroot/mirror.repohub.top/Summerwave/core/lib/install.sh;
   }
   ```

   分支目录同理，若客户端按 `<CORE>/<分支>/lib/install.sh` 取：
   `location ~ ^/Summerwave/core/[^/]+/lib/install\.sh$ { auth_basic off; }`

2. **把凭据写进 URL**（只适合自己人，且要当成口令保管）：

   ```bash
   /bin/bash -c "$(curl -fsSL https://USER:TOKEN@mirror.repohub.top/Summerwave/core/lib/install.sh)"
   ```

3. **先把脚本存到本机再跑**（校园网 / 内网最省事，也便于逐字核对）：

   ```bash
   curl -fsSL -o /tmp/mw-install.sh https://mirror.repohub.top/Summerwave/core/lib/install.sh
   less /tmp/mw-install.sh          # 看一眼再执行
   SUMMERWAVE_CORE_DOMAIN=… /bin/bash /tmp/mw-install.sh
   ```

这里出现了另外两个变量，含义与前面不同：

| 变量 | 取什么 | 镜像要承载 |
| --- | --- | --- |
| `SUMMERWAVE_API_DOMAIN` | 软件包索引与「列出版本」清单 | `<根>/Summerwave/infosource/<ref>/…` |
| `SUMMERWAVE_CORE_DOMAIN` | Summerwave 自身的代码（`lib/`、`pkg/`、`surfboard/`） | `<根>/Summerwave/core/<分支>/…` |
| `SUMMERWAVE_PYTHON_DOMAIN` | 自带 CPython（独立仓库） | `<根>/Summerwave/python/pythondata/…` |
| `SUMMERWAVE_RUNTIME_DOMAIN` | 内置运行时（独立仓库） | `<根>/Summerwave/runtime/curl-<版本>/…` |

`infosource/` 底下那层 ref **必须写在变量值里**（Summerwave 用 `HEAD`）：

```
export SUMMERWAVE_API_DOMAIN=https://<根>/Summerwave/sealane/HEAD   ← 正确
export SUMMERWAVE_API_DOMAIN=https://<根>/Summerwave/infosource        ← 错误，全部 404
```

与下面 `core/` 的分支层是同一类坑，但后果更广：少了 ref 不是某个包出问题，
而是**所有**包都装不上 —— `wave install` 停在「读不到版本清单」，`wave search`
与 `wave latest` 同样失败。`bottle/`、`deps/` 不是 git 仓库，没有这一层。

`core/` 的形状有个坑：客户端按 **`<CORE_DOMAIN>/<分支>/<路径>`** 取文件
（`BASE_URL="$CORE_URL/$BRANCH"`），所以分支名必须是一层真实目录：

```
Summerwave/core/4.0/lib/wave.py        ← 正确
Summerwave/core/lib/wave.py            ← 错误，缺了分支这一层，会 404
```

在镜像服务器上按分支铺：

```bash
for branch in 4.0 3.2; do
  git clone --depth 1 --branch "$branch" https://github.com/SummerwaveOrg/Summerwave \
    "/www/wwwroot/mirror.repohub.top/Summerwave/core/$branch"
  rm -rf "/www/wwwroot/mirror.repohub.top/Summerwave/core/$branch/.git"
done
```

⚠️ 但这里有个现实问题：**Summerwave 自身的代码更新频率高**，而 `core/` 是 git 克隆的副本，
不会自动跟着走。镜像它意味着你要定期重新拉取，否则用户拿到的是旧代码。

**所以我的建议是：`core` 保持官方地址，不去镜像它。** 它只有几百 KB、只在下
载 Summerwave 本身时请求一次，不是慢的主要来源——真正大的是 `bottle` 的几十到几百 MB。
绝大多数用户只需要镜像 `bottle` 和 `deps`。

## 第九步：让已装好的 Summerwave 用它

已经装好、只是下载慢的情况。三行写进 `~/.zshrc`：

```bash
export SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.repohub.top/Summerwave/bottle
export SUMMERWAVE_DEPS_DOMAIN=https://mirror.repohub.top/Summerwave/deps
export SUMMERWAVE_RUNTIME_DOMAIN=https://mirror.repohub.top/Summerwave/runtime
export SUMMERWAVE_SELFUPDATE_DOMAIN=https://mirror.repohub.top/Summerwave/selfupdate
```

写进 `~/.zshrc` 长期生效，然后 `source ~/.zshrc`。

前两个变量的值里带 `/bottle` 与 `/deps`，因为镜像根目录下就是这两棵子树。想再镜像自更新数据的话，把 `SummerwaveOrg/Selfupdate` 的内容放到 `.../selfupdate/`，第三个变量才需要设。

验证真的走了镜像：

```bash
curl -sI "$SUMMERWAVE_BOTTLE_DOMAIN/jq/jq%401.8.2.macos-arm64" | head -1
# 期望 HTTP/2 200
wave install jq
```

## 第十步：切回官方地址

**用户迟早会问这个。** 两种方式，效果不同：

| 方式 | 命令 | 何时失效 |
| --- | --- | --- |
| **改配置（推荐）** | 从 `~/.zshrc` 删掉那几行 `export`，再 `source ~/.zshrc` | 永久 |
| **临时关掉** | `unset SUMMERWAVE_BOTTLE_DOMAIN SUMMERWAVE_DEPS_DOMAIN SUMMERWAVE_SELFUPDATE_DOMAIN` | 只影响当前终端，新开窗口又回来 |

确认已切回：

```bash
echo "${SUMMERWAVE_BOTTLE_DOMAIN:-(未设置 → 用官方地址)}"
```

**一个变量都不设 = 与 MacWave 3.x 完全相同的地址。** 这就是默认值仍指向官方源的原因：不设就是原样。

**可以只镜像一部分。** 三个变量互相独立，没设的那个继续用官方地址。例如只镜像二进制、自更新仍走官方：

```bash
export SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.repohub.top/Summerwave/bottle
export SUMMERWAVE_DEPS_DOMAIN=https://mirror.repohub.top/Summerwave/deps
# 不设 SUMMERWAVE_SELFUPDATE_DOMAIN
```

## 哪些操作受这些变量影响

| 操作 | 受镜像变量影响 | 说明 |
| --- | --- | --- |
| `wave install <包>` | ✅ | 二进制走 `BOTTLE` / `DEPS` |
| `wave upgrade <包>` | ✅ | 同上 |
| `wave selfupdate` | ✅ | 版本数据与文件清单走 `SELFUPDATE` |
| `wave search` / `wave info` | ⚠️ 部分 | 索引走 `API`；但「列版本」目前仍走 `api.github.com` |
| `curl … install.sh` 首次安装 | ❌ | 除非按第十步把变量写在命令前 |
| `git clone` 源码 | ❌ | git 不认这些变量 |

最后一行最容易误会：**`MACWAVE_*_DOMAIN` 只管 Summerwave 自己发的请求**，管不到 `git` 和 `curl` 的下载。

## 可选的第三块：自更新数据与解释器

这两块不是二进制，体积很小（解释器归档除外，每架构约 26 MB），直接从仓库复制即可：

```bash
git clone --depth 1 https://github.com/SummerwaveOrg/Selfupdate \
  /www/wwwroot/mirror.repohub.top/Summerwave/selfupdate
rm -rf /www/wwwroot/mirror.repohub.top/Summerwave/selfupdate/.git

git clone --depth 1 https://github.com/SummerwaveOrg/Python \
  /www/wwwroot/mirror.repohub.top/Summerwave/python
rm -rf /www/wwwroot/mirror.repohub.top/Summerwave/python/.git
```

目录形状与每类数据的确切规则见 [DATA-LAYER.md](DATA-LAYER.md)。

## 让镜像自己跟上上游（自动同步）

手动 rsync 的问题是**会忘**：发了新版、镜像还是旧的，而客户端拿到 404 只会说「下载失败」，
没人会来告诉你。所以同步也交给服务器自己。

`Summerwave/` 下五类东西来源不同，脚本按来源分别处理：

| 目标 | 来源 | 处理 |
| --- | --- | --- |
| `infosource/HEAD/` | `SummerwaveOrg/SeaLane` 的 `main` | 浅克隆 + `rsync --delete`，铺进一层 `HEAD/`（客户端地址里就有这层；见第四步） |
| `selfupdate/` | `SummerwaveOrg/Selfupdate` 的 `main` | 同上 |
| `python/` | `SummerwaveOrg/Python` 的 `main` | 同上 |
| `core/<分支>/` | `SummerwaveOrg/Summerwave` 的对应分支 | 同上；分支表 = `configdata` 的当前发布线 + `KEEP_BRANCHES` |
| `python/pythondata/<版本>/*.tar.gz` | `python_url.toml` 里记的**上游**地址 | 自己下载并校验 sha256；仓库里没有二进制 |
| `bottle/` `deps/` | 我们自己的 Bottle / Deps **Release** | `sync_payloads.py --source payload`，只增不删；坏记录按 `scripts/known-bad-records.txt` 跳过 |

最后再跑一次 `build_versions_index.py` 重建 `versions` 清单 —— 客户端的「列出版本」
靠它，漏了会表现为「没有版本可装」。

三个文件在 [scripts/mirror-sync/](../scripts/mirror-sync/)：

| 文件 | 作用 |
| --- | --- |
| `mirror-sync.sh` | 同步本体 |
| `sync-run.sh` | cron 包装：记 `history.log`，失败建 `ALERT`、通过删 `ALERT` |
| `sync-install.sh` | 落地 cron 行并试跑一次 |

```bash
# Mac 上
# known-bad-records.txt 也要一起传：脚本优先读它旁边那份
rsync -a -e "ssh -o ControlPath=$HOME/.ssh/cm-lw" \
  scripts/mirror-sync/ scripts/known-bad-records.txt \
  root@<服务器>:/root/mirror-sync/

# 服务器上
/bin/bash /root/mirror-sync/sync-install.sh
```

cron 定在 **03:23**，排在巡检（04:17）之前 —— 先同步再体检，体检看到的就是同步后的状态。
（线上这台实际是 `17 */6 * * *`，每 6 小时一次；两者都行，`sync-run.sh` 自带互斥锁。）

**工具从哪条分支取：`1.0`，不是 `main`。** 第 1 步会把 `/root/mirror-src/tools`
强制 `reset --hard` 到 `1.0`（`TOOLS_REF` 可改）。这意味着**合并进 `main` 的同步侧改动
不会自动到镜像上** —— 只要 `1.0` 落后，服务器就一直在跑旧脚本，而且是静默的：
表现成「某一步凭空不存在」，比如 `runtime.toml` 缺了就说「工具克隆是旧的」然后跳过。
发版流程里记得把 `1.0` 快进到 `main`：

```bash
git push origin origin/main:refs/heads/1.0     # 1.0 是 main 的祖先时是纯快进
```

### 发版之后主动触发一次

cron 一天只跑一次（03:23），所以**发完版要自己踢一脚**，别等第二天：

```bash
# Mac 上一条命令：复用已有的 ssh 连接（ControlPath），跑完把结论打出来
ssh -o ControlPath=$HOME/.ssh/cm-lw root@<服务器> \
  '/bin/bash /root/mirror-sync/sync-run.sh; tail -3 /root/mirror-sync/history.log'

# 先看一眼会动哪些树、不写文件
ssh -o ControlPath=$HOME/.ssh/cm-lw root@<服务器> \
  '/bin/bash /root/mirror-sync/mirror-sync.sh --dry-run'
```

`sync-run.sh` 是 cron 用的那个包装：跑 `mirror-sync.sh` → 往 `history.log` 记一行 →
失败建 `ALERT`、成功删 `ALERT`。直接调 `mirror-sync.sh` 也可以，只是不留 `history.log`。

**同步完怎么自检**（镜像开了 `auth_basic`，裸 `curl` 一律 401，别拿它当失败 ——
2026-11-19 实测 `mirror.repohub.top` 上七条客户端路径匿名全是 401）

最省事的是在服务器上直接看文件 —— 不经过认证层：

```bash
ssh -o ControlPath=$HOME/.ssh/cm-lw root@mirror.repohub.top \
  'M=/www/wwwroot/mirror.repohub.top/Summerwave
   grep ^version $M/selfupdate/macwavedata/latest.toml
   grep ^version $M/selfupdate/prerelease/latest.toml
   ls -l $M/core/4.4/lib/selfupdate.sh $M/selfupdate/macwavedata/latest.toml.sig'
```

要验「外面能不能取到」，就带凭据（`curl -u 用户名` 会**交互式问口令**，别把口令写进命令行，
那会留在 shell 历史里）：

```bash
for u in selfupdate/macwavedata/latest.toml selfupdate/prerelease/latest.toml \
         core/4.4/lib/selfupdate.sh; do
  printf '%-46s ' "$u"
  curl -u '<账号>' -s -o /dev/null -w '%{http_code}\n' "https://mirror.repohub.top/Summerwave/$u"
done
```

**更要紧的是验客户端那条路**：客户端（`install.sh` / `wave selfupdate`）不带凭据，
所以它要读的那几个地址必须能匿名 200 —— 靠 nginx 的 `auth_basic off` 例外，或者
把凭据写进 `MACWAVE_*_DOMAIN`（`https://user:pass@host`，客户端支持，日志里会打码）。

```bash
for u in selfupdate/macwavedata/latest.toml selfupdate/macwavedata/latest.toml.sig \
         selfupdate/macwavedata/4.4.0/update_commands.sh core/4.4/lib/install.sh; do
  printf '%-52s ' "$u"
  curl -s -o /dev/null -w '%{http_code}\n' "https://mirror.repohub.top/Summerwave/$u"   # 不加 -u
done
```

四条都得是 `200`。出现 `401` 说明那个路径没有例外规则，客户端走镜像会失败 ——
例外清单见本文件前面「注意 `install.sh` 那一行本身也要能取到」那一节。

### 三种跑法

```bash
/bin/bash /root/mirror-sync/mirror-sync.sh --dry-run       # 只看会动哪些树，不写文件
/bin/bash /root/mirror-sync/mirror-sync.sh --no-payloads   # 只同步 git 树与清单（快）
/bin/bash /root/mirror-sync/mirror-sync.sh                 # 全量，含产物
```

### 内置运行时（`runtime/`）

`libexec/` 里的两个可执行文件也由镜像提供，路径与 GitHub Release 同形：

```text
<镜像根>/Summerwave/runtime/curl-8.23.0/curl@8.23.0.<平台>
<镜像根>/Summerwave/runtime/openssl-3.5.10/openssl@3.5.10.<平台>
```

同步脚本读 `config/runtime.toml`（版本与四个平台的 sha256 的唯一来源），
逐个下载、校验、就地放置；校验不过就丢弃，不在镜像里留坏文件。

为什么必须同步：`openssl` 是安装器算 sha256、`wave selfupdate` 验签用的。
镜像上没有它时，客户端会退回到系统那份（`/usr/bin/openssl`、`shasum`、
`sha256sum`），精简 Linux 容器里可能一份都没有 —— 那时安装与自更新都会失败。

`config/runtime.toml` 与 `lib/install.sh` 里硬编码的那份必须一致，
`scripts/check_runtime_shas.py` 盯着；`--online` 还会核对四个平台的资产是否都发上去了。

### 保留策略：只留最新 N 个版本（可选）

`bottle/` 只增不删，所以镜像会随每次索引更新一直长（实测每个更新日 0.7–1 GB）。
而流量恰恰相反：绝大多数历史版本从来没人下载。保留策略把盘和实际需求对齐：

```bash
/bin/bash /root/mirror-sync/mirror-sync.sh --keep-versions 3   # 每包每平台留最新 3 个
KEEP_VERSIONS=3 /bin/bash /root/mirror-sync/mirror-sync.sh     # 环境变量等价写法
```

**只在命令行上给不够** —— cron 那一行不带这个变量，下一轮就按「不剪」跑。
要让策略真正生效并留得住，把变量写进 cron 行，`sync-install.sh` 会照办：

```bash
/bin/bash /root/mirror-sync/sync-install.sh --keep-versions 3
```

不带参数重跑 `sync-install.sh` 时会**沿用** crontab 里已有的 `KEEP_VERSIONS`，
不会把手改过的策略覆盖回 0。

| 参数 | 行为 |
| --- | --- |
| 不写 / `--keep-versions 0` | 全部保留（默认，历史行为） |
| `--keep-versions N`（N ≥ 1） | 每 `(包, os, 架构)` 只留最新 N 个产物，其余删掉 |

几条边界：

- **只删产物，不删索引记录。** 版本清单仍然完整，客户端才知道那个版本存在；
  取不到产物时它会提示，并询问是否回退到上游（见下）。
- **`deps/` 不动。** 依赖通常只有一个版本，删了会让已装好的东西没法重装。
- **版本号按 `versioncompare` 排序**，不是字符串序；畸形版本号退回字符串序。
- 策略写进 `<mirror root>/mirror.json`（纯说明，客户端不读），`--keep-versions 0`
  会把它删掉。不写进 `<api>/` 那一层 —— 那里会被 `rsync --delete` 对齐回 git 树。
- 剪过产物的镜像，第 6 步会带 `--keep-missing` 生成清单：记录照列，缺产物是**预期**。

实测收益（16.1 GiB / 1349 个产物）：

| 保留 | 占用 | 省下 |
| --- | --- | --- |
| 全部 | 16.13 GiB | — |
| 5 | 14.00 GiB | 2.1 GiB |
| 3 | 11.49 GiB | 4.6 GiB |
| 2 | 8.98 GiB | 7.2 GiB |
| 1 | 5.75 GiB | 10.4 GiB |

线上 2026-12-10 实跑（`--keep-versions 3`，bottle 17 GiB / 1382 个）：
删 281 个产物、13 GiB / 1101 个，`/` 空闲从 9.9 G 变成 15 G。

### 剪掉之后客户端怎么办：回退上游

镜像上没有某个版本的产物时（被保留策略剪掉，或镜像压根没同步到），客户端会：

1. 先用一个 `Range: bytes=0-0` 的小请求确认镜像真的没有（只有 404 才算没有；
   其它错误一律按「有」处理，照常下载、让下载自己去报错）；
2. 打印警告，说明是哪个包、哪个版本、以及要回退到哪个地址；
3. **问一句 `[y/N]`**。同意就改从索引记录里的上游地址下载。

必须问的原因是**回退来的字节与索引里的 sha256 不是同一份**（服务端重打包过），
这条路上没有完整性校验 —— 这是本工具唯一一处「装没有校验的内容」，所以：

- `--yes` 事先同意，不再提问（CI、图形界面用它）；
- `--no` 事先拒绝，不再提问，直接中止；
- `-s` / `--json-progress` / 没有 tty 又没给 `--yes` → 按拒绝处理，报错里给出 `--yes`。

产物确实在镜像上时，走的是原来的路（校验 sha256），一个字节都不变。

### 镜像没有这个软件包时：改试官方源

镜像可能只同步了一部分软件包（或者还没生成 `versions` 清单）。客户端发现
**镜像索引里没有用户要的包**（列版本 404 且名字不在镜像清单里，或 `@common` /
版本记录 404）时，会问一句：

```
🌊 Warning: jq is not on the mirror.
🌊          Try the official source instead? [Y/n]
```

- 回车 / `y`：这一次安装的索引、产物与依赖都临时改走内置的**官方地址**
  （`SUMMERWAVE_*_DOMAIN` 的默认值）。官方源同样是重打包产物，sha256 照常校验；
  一个包装完就恢复，多个包安装时下一个包仍然先看镜像。
- `n` / `no`：不切换，按原来的「索引里没有这个包」报错。
- `--yes` 事先同意（不再提问）；`--no` 事先拒绝；`-s` / `--json-progress` /
  读不到答复（重定向 stdin）按拒绝处理。
- 本来就在用官方源时不会问；官方源也没有这个名字时仍按「拼错了」报错。

退出码 0 表示全部成功，1 表示有任何一步失败。`cron` 里默认带 `--no-payloads`：
产物体积大、变动少，先确认 git 树这条路稳了，再决定要不要把产物也交给它。

### 几条「故意做坏」的记录

索引里有 4 条记录是**负向测试夹具**，本来就取不到：`test_001` 上游 404、
`test_no_sha256` 缺校验值、`test_wrong_sha256` 校验值故意不符、`ldid` 上游不可用。

不跳过它们，每次同步都会报同样的失败 —— 而真正的问题会淹没在同一批报错里。名单放在
`scripts/known-bad-records.txt`，**CI 与同步脚本共用同一份**，免得两边走散。
脚本优先读它旁边那份（部署时一起传上去），再读工具克隆里的 —— 后者要等改动进了 `main`
才有，而镜像不该等一次合并才能正确工作。

### 为什么解释器压缩包要单独一步

`SummerwaveOrg/Python` 里只有 toml，没有那两个约 26 MB 的压缩包 —— 二进制不进 git。
但客户端默认不是回上游取，而是取镜像上那份：

```python
def python_archive_url(version, filename):
    return f"{python_data_domain()}/pythondata/{version}/{filename}"
```

所以镜像必须自己把它们放在 `pythondata/<版本>/` 下。同步脚本在 git 树同步完之后
读 `latest.toml` 与 `python_url.toml`，两个架构都补（与这台服务器是什么架构无关，
镜像要同时服务两种 Mac），逐字节校验，**验不过就丢弃**：宁可少一个文件，也不要
在镜像里留一份校验不符的。

### 必须记住的几点

| 点 | 为什么 |
| --- | --- |
| **nginx 的「敏感文件」规则会误杀 `core` 树** | 宝塔自带的规则按 basename 一律 404（`LICENSE`、`README.md`、`pyproject.toml`…），而 `core/<分支>/` 是整棵源码树，更新清单里就有 `info/LICENSE`。必须用正则 location 提前放行，见[第五步](#宝塔的敏感文件规则会误杀-core-树)。2026-11-24 发 4.6.0 时客户端就死在这一个文件上 |
| **`versions` 不能跟着 `--delete` 消失** | 它是本地生成的，上游没有。rsync 里 `--exclude versions` 保它，第 5 步再重建 |
| **`infosource/.git` 不该留在站点里** | 索引是 `git clone` 来的，`.git` 会一并被服务；nginx 的 `location ~ /\.` 挡住它，但没必要留。同步末尾直接删 |
| **同步失败时不能清理旧分支目录** | 发布线刚切到 MacWave `4.5`、而 `4.5` 分支还没建时，清理会把仍在服务的 `4.1` 删掉 —— 一次上游打嗝变成镜像全站不可用。脚本里只要有一个 core 分支没同步成功就跳过清理 |
| **`pythondata/*.tar.gz` 必须排除在 `--delete` 之外** | 它们在仓库里不存在，rsync 的 `--delete` 会当成「上游删了」而清掉。实测确认：不排除时两个压缩包会被删，镜像从此装不了自带解释器 |
| **`bottle/deps` 只增不删** | 上游删掉一个旧包时，镜像里已有的文件不该跟着消失：客户端的索引缓存可能还指着它 |
| **代码树与产物树可以在两个根下** | 历史机器上出现过 `/www/…/Summerwave/bottle`（产物）+ `/srv/mirror/Summerwave/infosource`（代码树）。这时 `ROOT` 填代码树那个根，`MIRROR_ROOT` 指向有 `bottle/` 的那一层 |

另外，产物那一步走的是 `--source payload`，即从**我们自己的 Release** 取，不打扰上游。
它依赖 `domains.py` 的内置默认值，所以脚本开头会显式 `unset MACWAVE_*_DOMAIN` ——
否则这台机器上残留的镜像变量会把路径指到别处，变成「从镜像同步镜像」。

> **LinuxWave 暂未纳入**：它的客户端还没定稿，且缺少与之配套的 `sync_payloads`。
> 等那边统一处理时，`mirror-sync.sh` 的结构可以直接照搬，只有 `ORG` 与产物来源要换。

## 旧布局怎么清（会用到一次）

镜像跑过一阵之后，站点上常会留下**没人再读的副本**：早先手工铺的目录、脚本改过落点
之后的旧位置、按仓库名建的大写目录。它们的害处不是占空间，而是**排查时对着错误的
那份看**（这次的 columbula 就是对着停在两天前的旧拷贝查了半天）。

清理原则：**先移到隔离目录，确认一周没问题再删**，不要 `rm -rf` 上线。

> **按名字猜哪棵树在服务，一定会错。** 实测遇到过这样的站点：同一个 `/Summerwave/`
> 前缀下，`location ^~ /Summerwave/infosource/` 指向 `/srv/mirror/…`，而
> `core`、`selfupdate`、`python`、`bottle`、`deps` 根本没有自己的 location ——
> 它们落到通用的 `location /`，由它的 `root` 从 `/www/wwwroot/…` 取。
> 于是「把 `/www` 下那几份没人读的代码树挪走」直接让 `wave install` 全线 404，
> 而 `SeaLane` 照旧 200，看着像只坏了一半。
>
> 所以动手前**逐条**核对，两件事都要做：
>
> ```bash
> # a) 每个 location 的 alias / root 是什么
> nginx -T 2>/dev/null | grep -A3 'location' | grep -E 'location|alias|root' \
>   | grep -iE 'macwave|core|bottle|deps|python|selfupdate'
>
> # b) 有没有人真的在读某个前缀（读访问日志，不靠感觉）
> grep -cE 'Summerwave/(Selfupdate|Python|Summerwave)/' /www/wwwlogs/*.log 2>/dev/null
> ```
>
> 只看 (a) 还不够：`core`/`deps`/`bottle` 这类**没有自己的 location** 的前缀，
> 靠 `(b)` 才能确认访问量。

```bash
# 0) 先给现状留个底
STAMP=$(date +%F)
ls -la /srv/mirror/Summerwave > /root/macwave-mirror-$STAMP.txt
du -sh /www/wwwroot/mirror.repohub.top/Summerwave/* /srv/mirror/Summerwave/* 2>/dev/null

# 1) 看清每个 location 到底指向哪棵树（决定哪些目录能删）
nginx -T 2>/dev/null | grep -A2 'location .*Summerwave' | grep -E 'location|alias'
```

**真正被服务的那棵树**要留下；其余都可以挪走。典型的两类废数据：

```bash
QUAR=/root/trash-macwave-$STAMP
mkdir -p "$QUAR"

# A. /www 下只留 bottle 与 deps —— 代码树现在只写 /srv
for d in infosource core selfupdate python Summerwave; do
    [ -d "/www/wwwroot/mirror.repohub.top/Summerwave/$d" ] || continue
    mv "/www/wwwroot/mirror.repohub.top/Summerwave/$d" "$QUAR/www-$d"
done

# B. /srv 下按仓库名建的大写目录（客户端用的是小写 selfupdate/python）
for d in Selfupdate Python; do
    [ -d "/srv/mirror/Summerwave/$d" ] || continue
    mv "/srv/mirror/Summerwave/$d" "$QUAR/srv-$d"
done
```

挪完再验一遍。三个前提，缺一个结论就会反过来：

1. **必须 `https://`**（或带 `Host` 头）：`http://127.0.0.1` 只给 301；
2. **必须带凭据**：`selfupdate`、`python`、`core`、`bottle`、`deps` 这些路径都开了
   HTTP 基本认证，**认证在碰文件系统之前发生** —— 不带 `-u` 时永远是 `401`，
   哪怕目录被删光了也还是 `401`，等于什么都没验；只有 `SeaLane` 是公开的；
3. 口令从密码文件读进变量，**不要 `echo`**：

```bash
MP=$(awk '$1=="REPOHUBUSER1"{print $2; exit}' /root/macwave-passwords.txt)
for u in \
  /Summerwave/sealane/HEAD/pkg/pkginfo/versions \
  /Summerwave/selfupdate/macwavedata/latest.toml \
  /Summerwave/python/pythondata/latest.toml \
  /Summerwave/core/4.4/lib/wave.py \
  /Summerwave/core/4.0/lib/wave.py \
  /Summerwave/bottle/jq/jq%401.8.2.macos-arm64 ; do
    printf '%s  %s\n' \
      "$(curl -s -o /dev/null -w '%{http_code}' -u "REPOHUBUSER1:$MP" "https://mirror.repohub.top$u")" "$u"
done
unset MP
```

全是 `200` 就说明废数据确实没人读；一周后 `rm -rf "$QUAR"`。
有一条变成 `404`，就把它 `mv` 回去，并去 `nginx -T` 里找那条指错方向的 `alias`。

## 让服务器自己盯着（日常巡检）

镜像站是外部依赖：它坏了不会有任何人主动告诉你。用户那边只会看到「下载失败」，
多半也不会来反馈 —— 等你发现时可能已经坏了一周。

所以装一个每天跑一次的体检。三个文件，都放服务器 `/root/mirror-check/`，
源文件在仓库 [scripts/mirror-check/](../scripts/mirror-check/)：

| 文件 | 作用 |
| --- | --- |
| `check.sh` | 体检本体，只读。退出码 = 失败项数，0 表示全绿 |
| `run.sh` | cron 包装：跑 `check.sh` → 记一行到 `history.log`（留 120 行）→ 失败建 `ALERT`、通过删 `ALERT` |
| `install.sh` | 落地：`chmod +x`、写 cron 行、立刻试跑一次 |

```bash
# Mac 上（ControlPath 指向已有的 ssh 连接，一轮只输一次密码）
rsync -a -e "ssh -o ControlPath=$HOME/.ssh/cm-lw" \
  scripts/mirror-check/ root@<服务器>:/root/mirror-check/

# 服务器上
/bin/bash /root/mirror-check/install.sh
```

装完 cron 里多一行，每天 04:17 跑。**时间刻意不取整点**，避开全网都在打 GitHub 的时刻。

### 它查什么

| 段 | 内容 | 为什么必须查 |
| --- | --- | --- |
| 0 | 三棵树各自的文件数下限（886 / 69 / 30） | 目录被清空时，「有文件」类断言会**全部真空真** |
| 1 | 六个公开页与图片 200 | 页面 401 或 404 都意味着首页打不开 |
| 2 | 数据目录无凭据 401 | 公开可下 = 镜像被白嫖 |
| 3–4 | 两边账号交叉访问（各自 200、对方 401） | 隔离失效时最容易出的事故 |
| 5 | 两边 `realm` 必须不同 | realm 相同会导致浏览器把一方的凭据发给另一方 |
| 6 | 8 种路径归一化绕过（大小写、`//`、`./`、`%57`、`%2F`…） | 写错一条就是免费下载 |
| 7 | 三个真实产物的 `content-length` 与磁盘一致 | 挡「200 但内容是 404 页」这种空壳 |

### 怎么读结果

```bash
tail -5  /root/mirror-check/history.log   # 最近几次的结论
cat      /root/mirror-check/last-run.log  # 本次完整输出
ls       /root/mirror-check/ALERT         # 存在 = 当前有故障
```

`rc` 就是失败项数。**没有邮件通道** —— 服务器没装 MTA，`mail` 必然失败，所以报警只落在
`ALERT` 文件里。要真正「有人知道」，得靠外部监控盯这个文件，或者自己每天看一眼 `history.log`。

### 写这类脚本的五个坑（都踩过）

| 坑 | 后果 | 做法 |
| --- | --- | --- |
| `find … \| sort \| head -1` 配 `set -o pipefail` | `head` 读完一行就退出，`sort` 继续写吃 SIGPIPE，管道返回 141。**输出有值但函数返回非零** —— 大目录（886 个文件、路径约 62 KB，正好塞满管道）必失败，小目录（69 个）正常，极难查 | 先全量捕获再在 bash 里取首行：`all=$(… \| sort); all=${all%%$'\n'*}` |
| 挑靶子挑到点文件 | nginx 的 `location ~ /\.` 在认证**之前**返回 404，断言「应 401」必然假红 | 排除含点段的路径；客户端本来就不取这类文件 |
| 挑靶子挑到目录 | 目录请求返回 404 而不是 401，同样假红 | 只挑 `-type f` |
| 空目录静默通过 | 目录被清空时检查全绿 | 先断言数量下限 |
| 报完不销账 | 一次故障后 `ALERT` 永远存在，之后就没人看了 | 失败建、通过删，**双向** |

另外两条与 bash 3.2 有关，写任何服务器脚本都要注意：变量紧贴中文必须写 `${var}`（否则
locale 会把中文首字节吃进变量名）；`"${ARR[@]}"` 在空数组上会报 unbound，改用单一变量。

## 别被打穿：限速、防爆破，与校园网

镜像一旦对外，就要面对两件不同的事：**流量成本**与**误伤自己人**。这一节只讲这两件，
配置都落在宝塔的 nginx 上。

### 先看体量，判断该防什么

拿 Bottle 仓库实测（2026-11）：

| 指标 | 数值 |
| --- | --- |
| 资产数 | 217 个 |
| 总体积 | 2.2 GB |
| 平均 | 10.4 MB |
| 最大单文件 | `ollama@0.40.11.macos-arm64.tgz` **172.9 MB** |
| 超 50 MB 的 | 6 个（全是 ollama），合计 0.9 GB = 全站 **40%** |

所以「被刷」的最坏画像是**有人循环拉 ollama**：一次 172.9 MB。月流量 1 TB 的话，
5800 次就打满。5 MB 的小包反而不值得防。

### 威胁模型：认证已经挡掉了大半

Bottle 全路径需要 HTTP 基本认证，所以：

| 威胁 | 能否发生 | 对策 |
| --- | --- | --- |
| 陌生人匿名刷 | ❌ 401 | 不用管 |
| 爆破口令 | ✅ 会一直试 | fail2ban |
| 凭据泄露 / 被共享 | ✅ **主要风险** | 换口令、按人发凭据、看流量曲线 |
| 一个用户开多线程拉大包 | ✅ | `limit_conn` + `limit_rate` |

### 关键：不要按 IP 限

**校园网是 NAT 出口**：几百个用户共用一个公网 IP。按 IP 限连接等于
「整个校区同时只能下 6 个文件」，正常用户会被自己的同学挤掉。

已经开了 `auth_basic` 的话，nginx 认证后会填 `$remote_user`。**同一个 NAT 后面，
每个用户的用户名不同** —— 按它限，就是每人一份独立配额：

| 限制对象 | 校园网 NAT 下 | 挡得住滥用吗 |
| --- | --- | --- |
| `limit_rate`（按**连接**） | ✅ 无影响 | 挡住单连接吃满带宽 |
| `limit_conn $remote_user` | ✅ 各算各的 | 挡住一个人开几十线程 |
| `limit_conn $binary_remote_addr` | ❌ 全校共用一个配额 | — |
| `limit_req $remote_user` | ✅ | 挡住脚本循环 |

### 配置

`limit_*_zone` 必须写在 `http { }` 里。宝塔的 http 段在
`/www/server/nginx/conf/nginx.conf`（面板：软件商店 → Nginx → 配置修改），
加三行：

```nginx
limit_conn_zone $remote_user zone=bottle_per_user:10m;
limit_req_zone  $remote_user zone=bottle_rate:10m rate=60r/m;
```

然后在**站点**的 `server { }` 里（宝塔：网站 → 设置 → 配置文件）加：

```nginx
location /Summerwave/bottle/ {
    limit_conn bottle_per_user 4;      # 每个用户名同时 4 个连接
    limit_req  zone=bottle_rate burst=20 nodelay;

    # 按连接限速，与 IP 无关 —— 校园网下这条最该留
    limit_rate 20m;

    sendfile on;
    tcp_nopush on;
}

# 大包单独再压一档：装一次就很少重装，慢一点没关系
location ~ /Summerwave/bottle/ollama/ {
    limit_rate 2m;
}
```

缓存头在[第五步](#第五步nginx-缓存头)已经写过，不用重复。

**Bottle 不要加 `limit_req` 的紧阈值**：一次带依赖的安装本来就是连续几次请求，
卡太紧会伤到自己人。上面的 `60r/m` 只用来挡脚本循环。

### fail2ban：阈值必须放宽

默认模板的 `maxretry = 6` 在校园网下是灾难 —— 网关后面只要有一个人爆破，
**整栋楼都被封**：

```ini
# /etc/fail2ban/jail.d/nginx-auth.conf
[nginx-http-auth]
enabled  = true
maxretry = 20        # 放宽：NAT 后面人多，撞上同一桶
findtime = 300
bantime  = 600       # 封短一点：误封时等 10 分钟就能重试
```

认证成功不计入失败次数，所以正常用户不受影响。

### 宝塔的两个坑

- 面板里的**「限速」开关**是按 `$binary_remote_addr` 实现的，与上面的
  `$remote_user` 方案冲突，别同时开。
- 面板保存配置时会重写站点 `.conf`。要改就在面板的「配置文件」页改，
  直接编辑 `/www/server/panel/vhost/nginx/<站点>.conf` 有被覆盖的风险。

改完：

```bash
nginx -t && nginx -s reload
```

### 完全匿名开放：能，但限流必须整套换掉

决定全站匿名（`auth_basic off`）是可以的，理由很实在：**镜像里没有一个字节需要保密**，
全是公开仓库里的开源产物。而口令对客户端的伤害是持续的 —— 要把它塞进 URL、要跟用户解释、
企业代理会剥掉 `Authorization` 头、日志里还会出现明文。

> 本文前面几节（含[「别被打穿」](#别被打穿限速防爆破与校园网)）是按「有口令」写的。
> **一旦匿名，那套配置不能照抄** —— 下面先讲为什么，再给替换版。

#### 先拆掉这个雷：`$remote_user` 会变成空字符串

前面的限流是这么写的：

```nginx
limit_conn_zone $remote_user zone=bottle_per_user:10m;
limit_conn bottle_per_user 4;
```

它的正确性完全依赖 `auth_basic` 填上 `$remote_user`。匿名之后 `$remote_user` 恒为空串，
**所有请求落进同一个桶** —— `limit_conn 4` 就变成「整个站点同时只允许 4 个连接」。
症状是上线几分钟后全站 503，而且看起来像「服务器性能不行」，极难往限流上想。

所以匿名化的第一步，是把**全部** `$remote_user` 限流换成按 IP，并且按 NAT 的现实调阈值。

#### 分层：先按体积分开，再谈限流

一次安装要发几十个请求，其中绝大多数是**小文件**（索引记录、`latest.toml`、清单）。这些
不能挡 —— 挡了就是「装不上」，而且它们加起来才几 MB，挡它省不下钱。

真正吃流量的是大产物。拿 Bottle 实测（2026-11，872 个资产 ≈ 2.5 GB）：

| 档位 | 典型文件 | 单次安装量 | 策略 |
| --- | --- | --- | --- |
| 索引/记录 | `versions`、`_jq@1.8.2.macos-arm64` | 几百 KB | **不限** |
| 普通产物 | `jq@1.8.2.macos-arm64.tar.gz`（2–20 MB） | 10–50 MB | 温和限 |
| 大包 | `ollama@*.tar.gz`（**172 MB**，占全站 40%） | 172 MB | 严限 + 降速 |

`http { }` 里换掉那两行（宝塔：软件商店 → Nginx → 配置修改）：

```nginx
limit_conn_zone $binary_remote_addr zone=mw_conn:10m;
limit_req_zone  $binary_remote_addr zone=mw_rate:10m rate=180r/m;
limit_req_status 429;
```

站点 `server { }` 里：

```nginx
# 索引与记录：客户端启动必经，一个连接都不限
location ~ ^/Summerwave/(sealane|core/.+/info)/ {
    auth_basic off;
    add_header Cache-Control "public, max-age=300";
}

# 普通产物
location ~* \.(tar\.gz|tgz|zip|tar\.bz2|tar\.xz|conda)$ {
    auth_basic off;
    limit_conn mw_conn 16;                    # 单 IP 16 条并发（NAT 出口要留量）
    limit_req  zone=mw_rate burst=80 nodelay; # 突发 80，挡脚本循环但不伤正常安装
    limit_rate_after 32m;                     # 前 32 MB 全速：一次正常安装不受影响
    limit_rate 4m;                            # 超过之后降到 4 MB/s
    add_header Cache-Control "public, max-age=31536000, immutable";
}

# 大包再压一档：装一次能用很久，慢点没关系
location ~ /Summerwave/bottle/(ollama|docker-compose|ipsw)/ {
    limit_conn mw_conn 2;
    limit_rate 2m;
}
```

`limit_rate_after 32m` 是这套里最要紧的一行。它把「正常用户」和「循环刷」分开：正常装一次
几十 MB，全程满速；而有人反复拉 172 MB 的 ollama，第一次之后每次都只有 2 MB/s，
拉满一小时也才 7 GB。

#### 按 IP 限流的代价，与怎么减轻

校园网是 NAT 出口，几百人共用一个公网 IP。上面 `limit_conn 16` 意味着**整个校区共享 16 条**。
如果镜像的主要用户群体就是校园网，把它抬到 64；如果主要是分散的个人宽带，16 足够。

没有两全的算法，只有权衡：**匿名 + 按 IP** 本身就意味着「NAT 后面的人互相影响」。
真要彻底解决，就只能把静态文件挪出源站 —— 见下一节。

#### 真正的解法：让源站不承载大文件

带宽是一次性资源，自己的机器再怎么限也是有限的。872 个产物、2.5 GB，放到对象存储后
源站只出索引（几百 KB）：

| 方案 | 出口费用 | 国内速度 | 备注 |
| --- | --- | --- | --- |
| **Cloudflare R2** | **0 元**（只收存储 $0.015/GB/月） | 一般 | 2.5 GB ≈ **$0.04/月**；Class B 读请求 $0.36/百万次 |
| Backblaze B2 + Cloudflare | 0 元（10 GB 内） | 一般 | 与 R2 类似，配置略繁琐 |
| 国内 OSS/COS + CDN | 按 GB 计费 | **快** | 需备案 + 实名，流量费实在 |
| jsDelivr（仅适合小文件） | 0 元 | 快 | 已用于 `install.sh`；有单文件 20 MB 上限，产物放不了 |

**务实的组合**：索引与 `install.sh` 留在自己服务器（快、可控），`bottle/`、`deps/`
的下载地址指向 R2。client 侧不需要改 —— 镜像本来就是「域名根 + 固定路径」，
换一个域名即可。

#### 客户端要能被认出来：UA

匿名之后日志里会混进所有人。如果客户端不自报家门，日志里全是 `Python-urllib/3.x` 和
`curl/8.x`，**真用户和爬虫长得一模一样**，出事时无从下手。

所以客户端所有请求都带：

```
User-Agent: Summerwave/<版本> (<os>-<arch>)
```

它的用途是**统计与取证**，不是门槛 —— 不要写成「只放行 Summerwave」，否则用户拿
`curl` 手动下载就失败，而手动下载恰恰是排查问题时最常用的一步。

有了 UA 就可以做「宽松配额 + 日志审计」：

```bash
# 今天有多少流量不是客户端发的
grep "/Summerwave/bottle/" /www/wwwlogs/<站点>.log \
  | grep -vc "Summerwave/" 
```

#### 上线后必须做的一件事

匿名站点的成本不会自己暴露。每天算一次出口流量，超预算就自动降档：

```bash
# 宝塔「任务计划」→ Shell 脚本，每天 03:00
BYTES=$(grep "/Summerwave/" /www/wwwlogs/<站点>.log | awk '{s+=$10} END {print s+0}')
if [ "$BYTES" -gt $((80*1024*1024*1024)) ]; then
    sed -i 's/^    limit_rate .*/    limit_rate 512k;/' /www/server/panel/vhost/nginx/extension/<站点>/mw.conf
    nginx -s reload
fi
```

限速只能让单个人慢下来，**发现不了「两百个人在用同一个地址」** —— 只有流量曲线能。

### 最后一道：看流量曲线

口令泄露不会自己暴露，只有流量会：

```bash
# 按月看各路径实际发出去多少
grep "/Summerwave/bottle/" /www/wwwlogs/<站点>.log \
  | awk '{sum += $10} END {printf "%.1f GB\n", sum/1024/1024/1024}'
```

超过预算就报警（宝塔的任务计划里写个 cron 即可）。这比任何限速都更能发现异常 ——
限速只能让单个人慢下来，发现不了「有 200 个人在用同一个口令」。

## 常见问题

**404，但文件确实在。** 按顺序查这三条：

1. 目录是不是多套了一层（`Summerwave/Summerwave/bottle`）：
   `ls /www/wwwroot/mirror.repohub.top/Summerwave/` 应当直接列出 `bottle`、`deps`；
2. 环境变量是不是漏了 `Summerwave`：
   要写 `https://mirror.repohub.top/Summerwave/bottle`，不是 `https://mirror.repohub.top/bottle`；
3. 环境变量是不是又漏了 `bottle` / `deps` 后缀（客户端只往后再接 `/<包名>/<文件名>`）。

**`@` 到底要不要编码。** 两种形式 nginx 都接受：`jq%401.7.1.macos-arm64` 与 `jq@1.7.1.macos-arm64` 指向同一个文件。客户端拼地址时会编码（与 GitHub 给出的规范地址一致）。

**下载是 200 但内容是 404 页面。** 宝塔的「伪静态」或默认站点配置接管了请求。镜像站不需要任何 rewrite 规则，把伪静态设为「无」。

**速度慢。** 先确认带宽档位（5 Mbps 与 30 Mbps 差 6 倍）；再看是不是撞上月流量包上限被限速了。

**服务器要同步很久。** 首次全量 1.5 GB。`sync_payloads.py` 可以重复运行，中断后再跑会从已完成的继续（同名同校验值的直接跳过）。
