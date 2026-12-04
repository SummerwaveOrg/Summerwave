# pyenv 2.8.15

- 上游：<https://github.com/pyenv/pyenv>
- 源码：`https://github.com/pyenv/pyenv/archive/refs/tags/v2.8.15.tar.gz`
- 许可：MIT（`LICENSE` 随包）
- 产物：`pyenv@2.8.15.<os>-<arch>.tar.bz2`，整树、纯 Bash 脚本，不需要编译

## 为什么自建

上游只发源码，没有 macOS/Linux 二进制；GitHub 自动生成的源码包根目录是
`pyenv-<版本>/`，与 Summerwave 的整树布局（归档根 = 版本目录内容）不一致。
这个端口只做裁剪、换启动器、重新打包三件事。

## 启动器做了什么

`bin/pyenv` 不是上游那个指向 `libexec/pyenv` 的软链接，而是 Summerwave 的包装器：

1. 按 pyenv 自己的目录约定，把 `<安装根>/Shore/<包>/<版本>/bin/python3` 登记成
   `$PYENV_ROOT/versions/summerwave-<包>-<版本>`；
2. 删除指向已卸载/已升级树的旧链接；
3. 有变化时跑一次 `pyenv rehash`；
4. `exec` 上游的 `libexec/pyenv`。

扫描规则是通用的：任何带 `bin/python3` 的已装包都会被登记，没有 `python3` 专用分支。
`PYENV_ROOT` 默认是 `<安装根>/var/pyenv`（可写时；多用户共享），不可写时退回
`$HOME/.pyenv`；用户显式设置 `PYENV_ROOT` 时完全尊重。

## 注意

- 新装的 Python 版本在下一次运行 `pyenv` 时自动出现，不需要重打 pyenv。
- 卸载 Python 后链接会被清理；如果共享的 `global` 指向被删版本，会回退到 `system`。
- 这个包只解决「让 pyenv 看见 Summerwave 的 Python」，不改变 Summerwave 自己的
  解释器选择：`wave` 仍然使用 `<安装根>/venv`。

## PATH 与多用户

- `PYENV_ROOT` 默认落在 `<安装根>/var/pyenv`，所以同一台机器上的所有用户共用同一套
  `global` 选择与 shims；没有写权限的用户会自动退回 `$HOME/.pyenv`。
- pyenv 的版本选择只有在 `$PYENV_ROOT/shims` 排在 `/opt/macwave/bin` 前面时才会影响
  裸 `python3`。`wave shellenv` 把 `/opt/macwave/bin` 放前面；要让 `pyenv global/local`
  真正决定 `python3`，按 pyenv 的常规做法执行 `eval "$(pyenv init -)"` 并保证它的
  PATH 顺序在 `wave shellenv` 之后。`wave` 自己不受影响（它用 `<安装根>/venv`）。
