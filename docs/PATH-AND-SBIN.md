# PATH、`bin/`、`sbin/`、`libexec/`

> 本项目把 `sbin/` 当作 **sudo binary** 的缩写，而不是 FHS 里泛指的
> “system binary”。名字仍沿用 Unix 习惯，但语义更窄：只有 SeaLane 记录声明
> `sudo: "true"` 的命令才进来，而且目标权限真正限制为 root。
>
> 写到这里突然想到：比起 “system binary”，`sudo binary` 似乎更适合我们的
> `sbin/` 😊

## 目录分工

| 目录 | 放什么 | 在 PATH 里？ |
| --- | --- | --- |
| `bin/` | 普通命令的裸名软链接；`bin/wave` 是 `lib/wave` 的软链接 | 是 |
| `sbin/` | 需要 root 的命令（目前只有 Linux 版 `palera1n`） | 是（但不会自动提权） |
| `libexec/` | 客户端自己用的内部程序，目前只有 `curl` | 否 |
| `lib/` | `wave` 启动器与 Python 代码 | 否 |

`wave shellenv` 只输出：

```
export PATH="<prefix>/bin:<prefix>/sbin:$PATH"
```

`<prefix>/lib` **不再进 PATH**。`wave` 从 `bin/wave` 进入 PATH，而
`bin/wave -> ../lib/wave`；启动器会解析自己的真实路径，所以仍然能找到
`lib/wave.py` 和 `lib/` 下的组件。

## 包怎么决定进 `bin/` 还是 `sbin/`

不是看文件权限，也不是看二进制里有没有 setuid，而是看 **SeaLane 版本记录里的
作者声明**：

```
sudo: "true"
```

- 缺省 / `false`：链接进 `bin/`。
- `true`：主命令和整树包 `bin/` 下的其余命令都进 `sbin/`。
- 这个字段按**平台**判断：`palera1n` 在 Linux 上官方写 `sudo palera1n -l`，所以
  Linux 记录标 `true`；macOS 官方写 `palera1n -l`，macOS 记录不标。`checkra1n`
  在 macOS 上实测也可以直接以普通用户运行，不标 `sudo`。
- 安装时 `depsmanager.sh` 在包目录根下写 `.needs_sudo`，`linker.py` 和
  `shellenv.py` 之外的链接逻辑都据此判断。
- 写错值（不是 `true` / `false` / 省略）客户端会拒绝安装；这是索引数据缺陷。

这个字段由包作者声明，因为「是否需要 root」只有上游知道。客户端不会去猜：
一个程序可以打开 `/dev` 设备、也可以只是拒绝非 root，静态扫描判断不了。

## `sbin/` 不等于自动 sudo

`sbin/` 首先是**命名约定**；真正“只有 root 能执行”还要靠权限：

- - `sbin/` 目录：`0755 root:wheel`（保证 PATH 查找、`command -v` 正常）。
- 目标的二进制：`0700 root:wheel`。
- 检查的是 **euid**，不是“是否经由 sudo 启动”。root shell、launchd、CI 直接运行
  同样允许；强行要求 `SUDO_UID` 只会破坏这些路径，不是安全边界。
- 整树包：目标包的 `bin/` 目录 `0700 root:wheel`。
- **软链接的权限位没有意义**，限制的是目标。
- 不要用 `4755` setuid：那是“普通用户执行时变 root”，正好相反。
- `sudo: "true"` 的包必须用 `sudo /opt/macwave/bin/wave install ...` 安装；
  非 root 会在下载前被拒绝，否则 owner 是安装者，`0700` 拦不住他本人。

Homebrew 和 MacPorts 的 `sbin/` 没有强制 root，只是管理命令的约定：

- Homebrew 的 `brew shellenv` 会把 `$(brew --prefix)/bin` 和
  `$(brew --prefix)/sbin` 一起加进 PATH；`nginx`、`dnsmasq` 这类守护进程/管理命令
  在 `sbin/`，但 Homebrew 不会替你加 `sudo`。
- MacPorts 的 `/opt/local/sbin` 同理，`path_helper`/用户 PATH 会包含它；
  `port` 也不自动提权。
- 真正需要 root 的程序自己会检查 `geteuid()`；`sbin/` 只是告诉用户「这是管理命令」，
  并让 `sudo /opt/macwave/sbin/<名>` 成为自然写法。

所以「必须 sudo」要拆成两层：

1. **安装层**：`sudo: "true"` 把链接放进 `sbin/`，不再放进普通命令的 `bin/`。
2. **运行层**：程序自己拒绝非 root；我们不替用户自动 `sudo`，也不改 sudoers。

`sudo` 有自己的 `secure_path`，通常不含 `/opt/macwave/sbin`，所以正确写法是：

```bash
sudo /opt/macwave/sbin/<名> -c
```

而不是 `sudo <名>`。普通用户直接跑 `/opt/macwave/sbin/<名>` 会由程序
自己报权限错误；如果它没检查，那就是上游的缺陷，客户端不冒充安全边界。

## 迁移

当前没有历史用户，**不保留旧布局兼容**：

- 自带 `curl` 只读 `<prefix>/libexec/curl`，不再读 `sbin/curl`。
- `sudo: "true"` 的包直接在 `sbin/` 建链；旧 `bin/` 链接不会自动搬。
- `bin/wave` 由安装器创建；`lib/` 从 PATH 移除后，`wave` 仍然可用。
