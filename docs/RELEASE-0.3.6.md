# Summerwave 0.3.6

> 2026-12-05 · 手册补丁。
> 上一版：[0.3.5](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.5%402026-12-05T1527Z)

## 一、`man wave` 里的 PATH 示例

0.3.0 起安装根已经固定为：

- macOS：`/opt/macwave`
- Linux：`/home/linuxwave/.linuxwave`

但 `wave shellenv` 的示例还停留在 4.x 的 `~/.local/macwave`。0.3.6 把手册、
`wave manual` 和 `wave shellenv --help` 统一改成：

```bash
eval "$(/opt/macwave/bin/wave shellenv)"
```

Linux 上对应 `/home/linuxwave/.linuxwave/bin/wave`。

## 二、升级

```bash
wave selfupdate
```

## 三、.pkg

同时提供 `Summerwave-0.3.6@2026-12-05T1746Z.pkg`。
