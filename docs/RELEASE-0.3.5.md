# Summerwave 0.3.5

> 2026-12-05 · 0.3.4 的 PATH 补丁。
> 上一版：[0.3.4](https://github.com/SummerwaveOrg/Summerwave/releases/tag/v0.3.4%402026-12-05T1411Z)

## 一、`sbin/` 现在一定会进 PATH

0.3.4 的 `wave shellenv` 用同一个 `case` 同时判断 `bin/` 和 `sbin/`：

```sh
case ":$PATH:" in
  *":/opt/macwave/bin:"*) ;;          # 只要 bin 在，就整段跳过
  *) export PATH=".../bin:.../sbin:$PATH" ;;
esac
```

于是旧 shell 里已经有 `bin/`、只缺 `sbin/` 时，`eval "$(wave shellenv)"`
什么也不做，`sudo checkra1n` 仍然找不到命令。

0.3.5 改成每个目录单独判断：缺哪个补哪个；两个都在时仍然不重复插入。

## 二、旧 `lib/` 残留

`lib/` 从 0.3.3 起不再进 PATH，但旧 shell 里可能还留着。重新登录或执行：

```bash
eval "$(/opt/macwave/bin/wave shellenv)"
```

后如果仍有旧条目，可以显式清掉：

```bash
export PATH="$(printf '%s' "$PATH" | tr ':' '\n' | grep -vx '/opt/macwave/lib' | paste -sd: -)"
```

`wave shellenv` 本身不会删除用户已有的路径，只负责补 `bin/` 与 `sbin/`。

## 三、升级

```bash
wave selfupdate
```

## 四、.pkg

同时提供 `Summerwave-0.3.5@2026-12-05T1527Z.pkg`。
