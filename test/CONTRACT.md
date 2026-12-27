# test/ CONTRACT

Rules every file under `test/` follows. They exist so that test output can be
read by scripts and by AI agents without filtering.

## 1. Layout and naming

- Tests live in `test/<group>/`, grouped by the component under test:
  `cli/`, `config/`, `net/`, `install/`, `index/`, `release/`, `security/`, `meta/`.
- Shell scripts carry the interpreter in the extension:
  shell tests use `*.bash` (for `/bin/bash`) or `*.zsh` (for zsh); Python tests use `*.py`.
### Running tests

`test/run.zsh` is the entry point for humans and CI alike:

```
test/run.zsh cli/doctor          # one script (extension optional)
test/run.zsh -l 'install/*'      # list what matches, run nothing
test/run.zsh --ci                # CI mode: all scripts, timeouts, keep logs
```

It discovers `test/<group>/*_test.{bash,zsh,py}` and `test/<group>/test_*.zsh`.

- Shared helpers stay in `scripts/` (`components.sh`, `testlib.sh`,
  `components.txt`, `assets.txt`, `components.py`, `assets.py`).
- `REPO_DIR` is resolved from the script's own location, two levels up:
  `REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"`.

## 2. Preamble (bash)

```bash
#!/bin/bash

set -eEuo pipefail
set -x
```

`set -eEuo pipefail` first, `set -x` directly after it. (The trace goes to
stderr; the test log file stays clean.)

## 3. Language

- Output is in English: messages, test names, echoes, PASS/FAIL lines.
- Comments may be written in Chinese (comments only: anything that is printed
  or asserted on must be English).
- Locale is pinned at the top so wave speaks English:

```bash
unset MACWAVE_LANG LC_ALL LC_MESSAGES
export LANG=en_US.UTF-8
```

### bash 3.2 note

`/bin/bash -n` (macOS ships bash 3.2, and CI/shell_lint run it) mis-parses a
heredoc that sits inside `$(...)` when its body contains a backtick or an
apostrophe. Build such characters at runtime (`chr(96)`, `chr(39)`) or avoid
them in the heredoc body. The same bash 3.2 fails to parse `case ... esac`
written on one line inside `$(...)`: use an `if ... then ... else ... fi` or
set the variable in a plain `case` statement.

### pipefail note (`... | grep -q`)

With `set -o pipefail`, `writer | grep -q pattern` is a race: `grep -q` exits
on the first match, the writer may get SIGPIPE (141), and the pipeline then
fails even though the pattern matched. shellcheck 0.12 reports this as SC2337.
Use `grep -q pattern <<<"$var"` for captured output and
`grep -q pattern < <(command)` for a command's output; for multi-stage checks
use a non-`-q` grep into `/dev/null` or an `[[ ... == *...* ]]` test.

## 4. No emoji, no colours

- No emoji (no U+1F300-U+1FAFF, no U+2600-U+27BF; no wave/check/cross marks).
- No ANSI colour escapes and no colour variables (`RED_BOLD`, `GREEN`,
  `YELLOW`, `RESET`, ...). Plain text only.

## 5. Results and log format

- Verdict lines are plain text: `PASS: ...` / `FAIL: ...`.
- The log is written to a file (`$RESULTS`), optionally mirrored with `tee`.
- A block starts with a marker line that carries the block's own title:
  exactly three `=` on each side, one space inside, and the title between
  them:

  ```
  === Writable target: no elevation ===
  PASS: ...
  ```

  `section "<title>"` emits exactly that line. Do not use a fixed placeholder
  such as `===CONTENT===`; the title is the block's English heading.
- Do not number sections or blocks (`========== 1. ... ==========`, `no.1`,
  `Step 1:` ... are all out).
- End with a final block titled `totals` carrying the totals
  (`Passed: N` / `Failed: N`):

  ```
  === totals ===
  Passed: 12
  Failed: 0
  ```

- Exit code: `0` when every assertion passed, non-zero otherwise.

## 6. Assertions

- Assert behaviour, not wording. Test logic must not change while reformatting.
- Tests that install/uninstall must build their own sandbox (`MACWAVE_TEST` /
  `SUMMERWAVE_TEST`), never touch a real install tree.
- Offline unless the test is explicitly a network test.
