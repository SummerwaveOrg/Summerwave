<div align="center">
    <img src="images/Summerwave-icon-1024.png" alt="Logo" width="160" />
    <h1>Summerwave</h1>
</div>

## 🌊 Summerwave

A package manager for macOS and Linux software developers.

**English** · [简体中文](./README.zh-Hans.md)

## 🌊 Official Website

[summerwave.org](https://summerwave.org)

## 🌊 Supported macOS Version

**Apple Silicon needs macOS Sequoia 15; Intel needs macOS Ventura 13.**

Why Intel is 13 and not lower: 54 of the 348 amd64 records in the index declare
`min_os >= 13`, and they are almost exactly the most-used command line tools
(`fzf`, `gh`, `yq`, `age`, `shfmt`, `vhs`, `kubecolor`, `kustomize` …). With the
floor at 12 you could install Summerwave but not the packages you came for.
At 13, 324 of 348 are installable.

The bundled
CPython declares `minos 10.15` on x86_64 and `11.0` on arm64, so Catalina is the
theoretical floor on Intel — but nothing below 12 has been tested end to end, so
that is what we promise. Individual packages may declare their own minimum;
`wave info <package>` shows it, and the installer asks before going ahead.

### Upgrading macOS does not break anything you installed

**Measured, not assumed.** On 2026-12-03 the maintainer upgraded this way:
macOS Sequoia 15.5 (24F74) → macOS 27.2.1 (26B131), a full installer **across two
major macOS releases** (15 → 26 Tahoe → 27 Golden Gate), with no package reinstalled. Before and after, all **105**
unversioned commands in `/opt/macwave/bin` were hashed and verified:

| Check | Result |
| --- | --- |
| SHA-256 of the resolved binaries | **105 / 105 identical** — not one byte changed |
| `codesign --verify` on the same 105 | **unchanged** — every signature still verifies |
| `python3`, `pip3`, `git`, `compression.zstd` | all run, `zstd` resolves inside the tree |

It falls out of two design choices: every dependency lives inside the package's own
tree (linked via `@loader_path`, so no Homebrew prefix is involved), and binaries are
signed at build time and never rewritten afterwards. Full method, the two cases that
*can* still break, and a copy-paste script to reproduce it on your own machine:
**[docs/UPGRADING-MACOS.md](docs/UPGRADING-MACOS.md)**.

## 🌊 Latest Version

0.4.3, released 2026-12-26

## 🌊 About Summerwave 

Summerwave is a **package manager for macOS**, built to distribute the command-line tools that macOS software developers rely on.

## 🌊 Why Summerwave

1. **Small on disk.** The installer fetches individual files rather than cloning the repository, and there is no package cache to keep in sync.
2. **One command per package.** Common tools are installed by name, without hunting for release pages.
3. **Versioned by design.** Every binary lives under `package@version`, so several versions coexist and none of them shadow a system tool.
4. **Optional unversioned links.** `wave link <package>` creates a plain `package` shortcut that points at the highest installed version and re-points itself whenever versions are installed or removed.
5. **Isolated by construction.** Everything Summerwave installs stays inside its own directories; it never overwrites or links against macOS system libraries, so even a major macOS upgrade leaves it intact.
6. **No stale metadata.** Package data is read from the `SummerwaveOrg/SeaLane` repository at request time.
7. **Ten archive formats, covered by CI.** Extensionless binaries, `.zip`, `.tar.gz`, `.tar.bz2`, `.tar.xz`, `.tar`, `.gz`, `.xz`, `.bz2`, and `.conda`.
8. **Checksum before extraction.** A package whose SHA256 is missing or does not match is refused, never installed with a warning.
9. **Resumable downloads.** An interrupted transfer continues with `-C`.
10. **Transparent implementation.** Python and Shell only. The interpreter is bundled, so no runtime has to be installed and no behaviour is hidden behind one.
11. **Dependencies handled for you.** Packages that need libraries declare them; Summerwave installs, tracks and removes those libraries by reference count.

## 🌊 Install Summerwave

In the terminal, run:

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh -o install.sh && /bin/bash install.sh
```

Installer options go straight after the script path (no `--` separator needed):

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh -o install.sh && /bin/bash install.sh --zh
```

> **Why download first instead of `bash -c "$(curl …)"`:** the latter passes the whole
> script as a **single command-line argument**, and Linux caps a single argument at
> 128 KiB (`MAX_ARG_STRLEN` — measured: 131071 bytes is the last size that works).
> The installer is already close to that, and one more paragraph would make it fail
> with `Argument list too long` — **on Linux only**, macOS is unaffected. Downloading
> first also means a failed `curl` stops at `&&` instead of running half a script.

The install location is fixed per platform — `/opt/macwave` on macOS,
`/home/linuxwave/.linuxwave` on Linux — and there is no option to change it. It says
so before it touches anything: it asks once, and answering `n` leaves the disk
exactly as it was.

`--zh` and `--en` force the installer's language; without them it follows
`LC_ALL` / `LANG` and the macOS preferred language, so a Chinese machine is
spoken to in Chinese. `--ci` asks nothing at all and installs into `/opt/macwave` like any other run (it needs passwordless sudo or root). `--dry-run` walks through the
whole install and prints every step without downloading, asking for a password,
or writing anything. `install.sh --help` lists the rest.

**Prefer to check before running?** The installer is a release asset with a detached
signature. Save the public key as `pub.pem` first — **copy the block below**, don't
download the key: anyone able to replace the script can replace the key too, which
would make the check prove nothing.

```bash
cat > pub.pem <<'EOF'
-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAjU1mGJPPTAhFrjXYtE65
xfDZtAaK8OM+uWJSTnXkLJuFWXMZsFtqVU78Hab/qYWGFbb4csY/9nDe3gChVWNe
z6gz+pevUmMBI53IaUlj/ifqHbMzINyTcVrass2D60+dzyFxwd0n58IFWsKEBq2m
tTO9o2aQWmJPHjK4mOmItXDpbjM8qcDnf6tOHBoPBJni07zE/v1b3eRuJt3m++J0
F1zKJN4PWdgyuwSQWxXHP3/zeT0oTFC25zR/4jdCI10MY9fYZk7R1u6bf65nW0dd
W/Bixk2Gn5rI1ddGn+FpLgilggVPRyF+PoLtsEDqGT2pWieEU+TrpHNWzPbYNTfj
CThk8UNi6xGfnYsok3MkS1QRG4F1JZ0hkoI2ChgefKam9xYIRcdnJ3i65/2ZUpAx
nIybx6s0ysMUITaqQOUCNBo009W9ivRuwD8Iae9t0Hwpv7Ou87fkBWvysYYRwF9l
yrQUrEHrNKHvFDhzyAHAFrSBjLATEQrNLZhwnkSjV447AgMBAAE=
-----END PUBLIC KEY-----
EOF
```

Key fingerprint (SHA-256): `8a32ff7475a1908365b8da7d50b5290a462fa639037850020e08a6fb576ebfc0`

Then one command does download → verify → run:

```bash
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh -o install.sh \
  && curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh.sig -o install.sh.sig \
  && openssl dgst -sha256 -verify pub.pem -signature install.sh.sig install.sh \
  && /bin/bash install.sh
```

> **What the signature actually stops.** It protects against `install.sh` itself being
> swapped — a compromised mirror, a replaced release asset. Everything the script
> downloads (program files, dependencies, the bundled interpreter) is checked against
> a sha256 manifest embedded inside `install.sh` before anything is written, so an
> attacker who only replaces payloads, not the installer, gets nowhere.
>
> Put differently: **without verifying, your trust boundary is "HTTPS + the GitHub
> domain"; verifying tightens it to "this key".** The first install is the only moment
> this is manual — after that `wave selfupdate` verifies every time on its own.

The installer prints one command at the end (`wave shellenv`) — run it, or just open a
new terminal, and `wave` is available. That line is generated for whichever shell you use.

**Requirements: macOS 15 on Apple Silicon, macOS 13 on Intel, plus Xcode Command Line Tools.**

**You do not need to install Python.** Summerwave ships its own CPython under
`<install-dir>/python/` and runs from a private environment beside it, so the
`python3` on your PATH (Homebrew, pyenv, the system one) never affects it.
If that bundled copy cannot be downloaded, the installer falls back to your
system `python3` and tells you so.

> **This repository holds source, not an installation.** Running `wave` from
> inside a clone, or adding directories from the clone to `PATH`, fails by
> design — see [Do Not Run From the Clone](#do-not-run-from-the-clone).

### Unattended install

For CI and batch use, the installer takes flags so it never waits for input.
Options go straight after the script path:

```bash
# script already on disk
/bin/bash install.sh --ci

# download first, then run (recommended; `curl | bash` breaks interactive prompts)
curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/install.sh -o install.sh
/bin/bash install.sh --ci
```

`--ci` (same as `--CI`) answers the agreement automatically and installs into
`/opt/macwave`, so it needs passwordless sudo or root. Run `install.sh --help` for
the full list of options.

> **Mind how the options are written.** In the `bash -c "$(curl …)"` form, the first
> argument after `-c` becomes the script name (`$0`), so options have to go after
> `--` (`-- --ci`). Downloading first removes that trap: options follow the script
> path, so `--ci` is simply `$1`.

`uninstall.sh` is scriptable in the same way: `--force` skips the confirmation,
which otherwise needs a terminal (so use `--force` in CI):

```bash
/bin/bash -c "$(curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/uninstall.sh)" -- --force
```

## 🌊 Install Directory
There is exactly one per platform, and neither is configurable:

```
macOS: /opt/macwave
Linux: /home/linuxwave/.linuxwave
```

The location is a product decision, not a preference, and having exactly one of them
per platform is what keeps every path in logs, errors and docs unambiguous.

Everything the installation knows about itself lives inside that tree (paths below are
shown for macOS; on Linux the root is `/home/linuxwave/.linuxwave`):
```bash
/opt/macwave/var/config.sh              installed version and channel (the only state)
/opt/macwave/Shore/<name>/<version>/    the unpacked thing itself, plus a Note receipt
/opt/macwave/bin/                       symlinks only: <name>@<version> and the bare name
```
Packages and dependencies share one shape, so `Shore/` is uniform: nothing in it is a
second copy of something else, and `bin/` holds no real files — which is why deleting an
entry there can never damage an installed package.
## 🌊 Using a Mirror
Every address Summerwave contacts is configurable, so switching mirrors is a set of environment variables rather than a command. To check which address is in effect, run `wave mirror` — it prints every source, whether it came from the environment or the built-in default, with passwords masked.

**This matters most in mainland China**, where `github.com` is often unreachable rather than merely slow. Measured from one such connection: two out of three attempts failed to open a TCP connection within 20 seconds, while domestic mirrors answered in 37–78 ms.

### Switch to a mirror
```bash
export SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.example.cn/Summerwave/bottle
export SUMMERWAVE_DEPS_DOMAIN=https://mirror.example.cn/Summerwave/deps
```
Everything else keeps using the official addresses, so a mirror only needs to carry what it mirrors.

Addresses can also live in your own settings file, which every command reads:

```bash
wave mirror set api https://mirror.example.cn/Summerwave/sealane/HEAD
wave mirror set bottle https://mirror.example.cn/Summerwave/bottle
wave mirror                          # the source column then says file
```

The file is `~/Library/Application Support/Summerwave/env.sh` on macOS and
`~/.config/summerwave/env.sh` on Linux, mode 0600 (credentials may be in there).
**A GUI started from the Finder sees no shell environment at all**, which is exactly why
this file exists. A real environment variable still wins: `SUMMERWAVE_API_DOMAIN=… wave
install jq` uses the value on that line.

The `Summerwave/` segment keeps a mirror's domain shareable: one host can serve several products' mirrors under distinct top-level paths without any of them owning the root.

### Mirror everything
Those two lines only cover the bulk downloads. When `github.com` and `raw.githubusercontent.com` are **blocked** rather than slow, the files that let Summerwave work at all still come from GitHub: the package index, the bundled interpreter and Summerwave's own code (the installer itself comes from a release asset). Point all of them at the mirror:

```bash
export SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.example.cn/Summerwave/bottle
export SUMMERWAVE_DEPS_DOMAIN=https://mirror.example.cn/Summerwave/deps
export SUMMERWAVE_API_DOMAIN=https://mirror.example.cn/Summerwave/sealane/HEAD
export SUMMERWAVE_PYTHON_DOMAIN=https://mirror.example.cn/Summerwave/python
export SUMMERWAVE_RUNTIME_DOMAIN=https://mirror.example.cn/Summerwave/runtime
export SUMMERWAVE_CORE_DOMAIN=https://mirror.example.cn/Summerwave/core
export MACWAVE_PIP_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple
```

`MACWAVE_PIP_INDEX` is the odd one out: it only affects the three Python dependencies (`requests`, `toml`, `colorama`) that `pip` installs once, so it can point at any PyPI mirror. The other six are paths under one mirror host, which is why a single account covers all of them.
**The trailing `/HEAD` in `SUMMERWAVE_API_DOMAIN` is required.** A mirror lays files out
as `<org>/<repo>/<ref>/…`, and `SeaLane` is a git repository, so the ref has to be a
real directory level:

```
…/Summerwave/sealane/HEAD/versions       ← correct
…/Summerwave/sealane/versions            ← wrong, 404
```

Without it **every** package fails to install (`wave install` stops at "cannot read the
version list", and so do `wave search` and `wave latest`), not just one. The other kinds
(`bottle`, `deps`) are not repositories and have no ref segment.


### Write it once, keep it

`export` lasts only until you close the terminal. Append the block to your shell's
startup file once and every later shell inherits it (zsh shown below; use `~/.bashrc`
for bash, or `set -gx` in `~/.config/fish/config.fish` for fish):

```bash
cat >> ~/.zshrc <<'MWMIRROR'

# Summerwave mirror — delete this block to go back to the official addresses
export SUMMERWAVE_BOTTLE_DOMAIN=https://mirror.example.cn/Summerwave/bottle
export SUMMERWAVE_DEPS_DOMAIN=https://mirror.example.cn/Summerwave/deps
export SUMMERWAVE_API_DOMAIN=https://mirror.example.cn/Summerwave/sealane/HEAD
export SUMMERWAVE_PYTHON_DOMAIN=https://mirror.example.cn/Summerwave/python
export SUMMERWAVE_RUNTIME_DOMAIN=https://mirror.example.cn/Summerwave/runtime
export SUMMERWAVE_CORE_DOMAIN=https://mirror.example.cn/Summerwave/core
export MACWAVE_PIP_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple
MWMIRROR
source ~/.zshrc
```

Run it once. New terminals pick it up on their own, and the trailing `source` only refreshes the terminal you ran it in. Drop the lines you do not need — a partial set works, and anything unset falls back to the official address.

Four things worth knowing:

- **Percent-encode the credentials.** A raw `@`, `:`, `/`, `"` or `$` in a password breaks either the URL or the shell. Write `%40`, `%24` and so on instead — both `curl` and `requests` decode them before the Basic Auth exchange. The project's mirror page hands you the encoded form.
- **The quotes in `<<'MWMIRROR'` are load-bearing.** Without them the shell expands `$` while writing the block, so even a `%`-free password lands in the file mangled. With them the file keeps exactly what you typed — but `$` is still expanded when `.zshrc` is read, which is the other reason to percent-encode.
- **Running it twice appends a second copy.** Both get evaluated and the last one wins, so it still works — but edit the existing block instead of adding another.
- **The file is plain text.** With the project mirror the password sits in `~/.zshrc` in the clear; `chmod 600 ~/.zshrc` if other accounts share the machine.

Whatever you end up with, `wave mirror` reports the effective address for every source and says whether it came from the environment or the built-in default.

### The project-run mirror (trusted users only)

Besides running your own, there is **a mirror hosted by the project** for users in mainland China,
listed under *Mirrors* on [summerwave.org](https://summerwave.org). Accounts are invite-only: write to
[hi@macwave.org](mailto:hi@macwave.org?subject=Request%20a%20Summerwave%20mirror%20account)
to ask for a username and password.

The credentials go straight into the URL:

```bash
export SUMMERWAVE_BOTTLE_DOMAIN="https://<user>:<password>@<mirror-host>/Summerwave/bottle"
export SUMMERWAVE_DEPS_DOMAIN="https://<user>:<password>@<mirror-host>/Summerwave/deps"
```

The same credentials go into each of the seven paths when you want the full set — the mirror serves all of them.

- Both `curl` and `requests` accept credentials embedded in a URL, so no client-side setup is needed.
- These lines end up in `~/.zshrc`, **which is plain text**: never commit it, and remember the password is readable by anyone who can read that file.
- When something fails, Summerwave replaces the password with `***` before printing the address, so pasting an error into a chat will not leak it.
- The mirror carries the seven paths, so putting the credentials into the full set above covers the "`github.com` is unreachable" case too, not just "large downloads crawl".

### The full set
| Variable | What it fetches | Default |
| --- | --- | --- |
| `SUMMERWAVE_BOTTLE_DOMAIN` | prebuilt packages | GitHub Releases |
| `SUMMERWAVE_DEPS_DOMAIN` | dependency libraries | GitHub Releases |
| `SUMMERWAVE_API_DOMAIN` | package index (**the ref segment is required**, e.g. `/HEAD`) | `SeaLane` on raw.githubusercontent |
| `SUMMERWAVE_PYTHON_DOMAIN` | the bundled interpreter | `Python` on raw.githubusercontent |
| `SUMMERWAVE_RUNTIME_DOMAIN` | built-in runtime (the bundled curl) | `Runtime` on GitHub Releases |
| `SUMMERWAVE_CORE_DOMAIN` | Summerwave's own files | `Summerwave` on raw.githubusercontent |
| `MACWAVE_PIP_INDEX` | `pip`'s index (only the three Python deps) | `https://pypi.org/simple` |

A variable's value is the part **before** the package name: the client appends `/<package>/<package>@<version>.<os>-<arch><ext>` to the bottle and deps prefixes, `/<name>/versions` to the index, and `/<tag>/<path>` to the core. Summerwave has no self-update data to point at: the installer is a release asset and the version is its tag.

The exact tree and naming rules for each kind of data are in [docs/DATA-LAYER.md](docs/DATA-LAYER.md). Trailing slashes are stripped, so either form works.

### Check it before trusting it
```bash
curl -o /dev/null -w '%{speed_download} B/s\n' \
  "$SUMMERWAVE_BOTTLE_DOMAIN/jq/jq%401.8.2.arm64"
```
If that downloads quickly and `wave install jq` succeeds, the mirror is good. Every artifact is verified against the SHA-256 recorded in the index, so a mirror that serves altered bytes fails loudly instead of installing something unexpected.

### Corporate networks
A proxy is a different problem from a slow mirror: there the connection is blocked, not distant. Pass `--proxy` and it applies to **every** request the command makes, not just the payload download:
```bash
wave install jq --proxy http://proxy.corp:3128
```
Setting `HTTPS_PROXY` in the environment has the same effect and covers commands you forget to pass the flag to.

### Running your own mirror
A mirror is a static file tree, so `nginx`, an object bucket or any file server will do — no special software and no database. Setup steps, including the two `Cache-Control` lines worth adding, are in [docs/MIRROR-SETUP.md](docs/MIRROR-SETUP.md).

## 🌊 Uninstall Summerwave

To completely remove Summerwave from your system, run the following command in your terminal:

```bash
/bin/bash -c "$(curl -fsSL https://github.com/SummerwaveOrg/Summerwave/releases/latest/download/uninstall.sh)"
```

## 🌊 Run Packages
To run a package, use its versioned name:
```
{package_name}@{version}
```
Or create an unversioned shortcut once with `wave link {package_name}`, then just run:
```
{package_name}
```
The unversioned link always points at the highest installed version, and is re-pointed automatically when you install or remove versions.

## 🌊 Symlink Management

Since MacWave 2.4, once a versionless link exists, Summerwave keeps it pointing at the right version on its own:

1. If the highest version is uninstalled, the versionless link moves to the highest version that remains, and the uninstalled version's own link goes with it.
2. An install re-points the versionless link at the version it just installed; add `--no-link` to that install to skip this.
3. If a package has no versions left at all, the versionless link is removed.
4. A versioned name is always callable, whether or not a versionless link exists.

A manual `wave unlink {package_name}` is remembered: a later uninstall will not re-create the link for that package.

`wave relink --all` backfills missing links in an existing installation (including the versioned `{command}@{version}` links introduced in this build).

## 🌊 Command Reference

```
Usage:
  wave <command> [package] [flags]

Commands:
  install     Install one or more packages (Latest Version)
  upgrade     Install a package at the latest version
  reinstall   Reinstall the version(s) already installed
  uninstall   Uninstall a package
  list        List installed packages (two columns; --raw for scripts)
  status      Detail everything installed, local only (--json for GUIs)
  search      Search for a package in the index
  info        Display detailed information about a package
  selfupdate  Update Summerwave itself
  changelog   Show the release notes for a Summerwave version
  link        Link installed packages without a version number
  unlink      Remove those unversioned links
  which       Show which version an unversioned link points to
  relink      Link commands that appeared inside an installed tree (e.g. after pip install)
  mirror      Show which address each kind of data is fetched from
  catalog     List every package in the index (one cached snapshot)
  index       Inspect or refresh that cached snapshot
  update      Refresh the cached snapshot (nothing is installed; see selfupdate)
  latest      Show which packages have a newer version available
  outdated    List installed packages that have a newer version (JSON for GUIs)
  prefix     Print Summerwave's install root (fixed at /opt/macwave)
  doctor      Check the install tree for problems (read-only)
  shellenv    Print the shell code that puts Summerwave on your PATH
  manual      Show the full manual (same text as man and info)
  help        Show the short help message (same as `wave -h`)

Flags:
  -h, --help              Show help for any command
      --help-all          Show the full help, including advanced network flags
  -V, --version           Print version information
                          (--json adds protocol and capabilities: what this build
                          can do, so a GUI can tell an old CLI from a new one)
      --prefix            Print the bare install prefix (like `brew --prefix`)
  -v, --verbose           Enable verbose output (show detailed logs)

Global Flags (can be used with any command):
  -s, --silent            Print nothing at all; the exit code is the signal
  -S, --show-error        With -s, still print the error (without the 🌊 prefix,
                          so scripts can parse it)
  -C, --continue          Resume interrupted downloads (like curl -C -)
  -x, --proxy string      Specify an HTTP/HTTPS proxy (e.g., http://127.0.0.1:8080)
      --skip-ssl          Skip SSL certificate verification (insecure)
      --limit-rate string Limit download speed (e.g., 200K, 1M, 5M)
      --max-time string   Total time limit for each request, for install and selfupdate
                          (e.g., 40s, 1min, 1min20s, 2h; bare numbers are seconds)
      --connect-timeout string
                          Give up if the TCP/TLS handshake takes longer than this
                          (like curl --connect-timeout); stops a hang before any data
      --content-time string
                          Give up if the server sends nothing for this long after
                          connecting; stops "connected but the server never replies"
      --ver string        Install a specific version of the package

Special Flags:
wave install <pkgname>@<version>   Download certain version(s) of a package
wave install a, b, c@<version>     Install several at once (commas separate them;
                                   each may carry its own @version)
wave uninstall a, b@v1@v2          Uninstall several at once; a package may list
                                   several @versions, or @all for every version
wave uninstall a -a                Remove every installed version of one package
wave upgrade <pkgname>             Take a package to the latest version
wave upgrade --all, -a             Take every installed package to the latest version
    --remove-old-version           Remove the versions older than the one just installed
    --remove-old-versions          Same as --remove-old-version
    --rov                          Same as --remove-old-version
    -X                             Same as --remove-old-version
    --raw                          Plain output for logs and scripts (install / upgrade /
                                   prefix): no emoji, no colours, ASCII progress bar
    --json-progress                Print the install as NDJSON events on stdout
                                   (plan / step / progress / package / done / error);
                                   human-readable output is suppressed
    --no-link                      Leave the unversioned link alone (install / uninstall;
                                   the old name --unlink works too)
    --all, -a                      Apply to every installed package (upgrade / link / unlink / which)
    -y, --yes                      Answer yes up front to every question (install / upgrade /
                                   reinstall): install below the declared macOS, go ahead
                                   with --skip-ssl, remove the old versions with -X

Self Update:
wave selfupdate                    Update Summerwave itself
wave selfupdate --max-time=2min    Same, but give each request two minutes
wave selfupdate --dry-run          Print what would be updated and change nothing
wave selfupdate --check            Only report whether a newer version exists; nothing changes
wave changelog                     Print the latest release notes
wave changelog 0.4.2               Print the release notes for that version

Unversioned Links:
wave link <name>                   Link a package to its highest installed version
wave which <name>                  Show what <name> is linked to (e.g. 🌊 ffmpeg@9.0)
wave relink [<name> ...]           Link commands added to a tree later (pip install writes
                                   console scripts into Shore/python3/<version>/bin/)
wave unlink <name>                 Remove that link

Mirror Configuration:
wave mirror                        Show the address each source is fetched from
wave mirror get --json             Same information, for scripts and GUIs
wave mirror set api https://…      Save an address in your own settings file
wave mirror unset api              Remove it again
    --json / --yaml / --toml       Print the same information in that format
    --raw                          Print ready-to-paste export lines
    --only-set                     With --raw: export only the sources you overrode
    --show-password                Print passwords instead of six asterisks
    --hide-user                    Mask the user name too

Search the Index:
wave search <keyword>              Find packages in the index by name
wave search --all                  List every package in the index
    --json                         Print {query, all, packages} — for GUIs and scripts

Installed Packages:
wave list                          Two columns, one 🌊 per line; an index alias is
                                   shown in parentheses, e.g. java@1.0 (alias: openjdk)
wave list --raw                    One name per line, no 🌊 — for scripts
wave list --json                   One object: each package and all its installed versions
wave which                         Where every versionless link points (name => version)
wave which --raw                   The same as name@version lines — for scripts
                                   (diff it against `wave list --raw` to find
                                   packages that are installed but not linked)

Info Output:
wave info <name>                   Show one package in a human-readable form
    --json / --yaml / --toml       Print the same fields in that format
                                   (name, author, description, homepage, license,
                                   installed, available, latest, plus min_os /
                                   bin_name / url / file / sha256 / deps when
                                   the index has them)
    --raw                          Print the index record exactly as stored

Browsing the index:
wave catalog                       Every package in the index (name, versions, one line)
    --json                         One object per package: name / description / kind /
                                   latest / versions (only the ones for this machine)
    --refresh                      Download the snapshot even if the cached one is fresh
wave index                         Where the cached index is, how old it is, how many packages
wave index refresh                 Fetch it again
wave index clear                   Delete it; the next command fetches a fresh one
wave update                        Refresh the index (same as `wave index refresh`)
    --json                         Machine-readable output (status / packages / generated_at)

Updates:
wave latest <name>                 Compare what you have with the newest in the index
wave latest --all                  Same, for every installed package
    --json                         Machine-readable output (one object per package)
    --max-time string              Timeout for each request
wave outdated                      Only the installed packages that have an update
    --json                         Array of {name, installed, latest, status}
    --all                          Keep the up-to-date rows too

```

**Aliases.** If the index declares an alias for a package (for example `openjdk`
for `java`), you can pass it anywhere a package name is accepted (`wave install
openjdk`, `wave info openjdk`, `wave uninstall openjdk`, `wave search openjdk`).
It resolves to the canonical package before anything is fetched, so the install
directory and the command link are still `Shore/java/<version>` and `bin/java`.
`wave list` shows `java@21.0.13.1 (alias: openjdk)`; `which openjdk` prints
nothing, because an alias is not a command link.

**Questions without a terminal.** Installing asks up to four things: the package declares
a newer macOS than yours, you passed `--skip-ssl`, `-X` would delete old versions, and
the mirror does not carry the package (try the official source?). `-y / --yes` answers all
four with yes. Without it, a run that cannot ask (`-s`, `--json-progress`, no tty at all)
treats every question as **no** and takes the safe path: nothing is installed,
certificate verification stays on, old versions are kept, and the mirror is not left for
the official source. That is a deliberate change from 0.1, where `-X` used to delete
everything when nobody could be asked — deleting is not undoable, keeping a version is.

Uninstalling a version re-points the link to the next highest one, and removes the link
when no version is left. `uninstall --no-link` keeps the link as-is, and **refuses to run**
when that would leave the link pointing at the version you are removing.
**Error codes.** Every failure reported through `--json-progress` carries a stable `code`
on its `error` event, so a GUI can branch without matching English sentences:

```
E_NETWORK     cannot reach the server (network, DNS, timeout, proxy)
E_TLS         the certificate was rejected (expired, self-signed, wrong host)
E_HTTP        the server answered with an error status
E_NOT_FOUND   the index or the mirror does not have this name
E_DATA        the index record is broken (missing field, bad checksum)
E_PERMISSION  not allowed to write where the install tree lives
E_DISK        out of space, or the write failed
E_LOCKED      another wave process holds the lock
E_DECLINED    declined at a prompt, or there was no terminal to ask
E_USAGE       the command line itself is wrong
E_FAILED      failed, and it does not fit any other code
```

Codes are added, never renamed; a changed meaning gets a new code. `wave version --json`
lists the capabilities this build has, so a GUI can tell an old CLI from a new one.

## 🌊 FAQ

Common questions go in [`docs/FAQ.md`](./docs/FAQ.md) — starting with "`wave -V` seems to hang, pressing Return fixes it" (not a `wave` bug: the first Return never reached the shell).

## 🌊 Demo Pictures

<p align="center">
  <img src="images/demo1.gif" alt="wave install ffmpeg running in a terminal" width="80%" style="max-width: 720px;">
</p>

## 🌊 For Developers
See [docs.macwave.org](https://docs.macwave.org/)

## 🌊 Supported Packages
(Listed in alphabetical order)

The same list appears in `SeaLane/README.md` and on [summerwave.org](https://summerwave.org). Adding a package means updating all of them — see [`docs/ADD-PACKAGE-CHECKLIST.md`](./docs/ADD-PACKAGE-CHECKLIST.md).

```

7zz              by Igor Pavlov
act              by nektos
actionlint       by rhysd
age              by FiloSottile
aria2c           by Tatsuhiro Tsujikawa
ast-grep         by ast-grep
atuin            by atuinsh
autoconf         by Free Software Foundation
bat              by David Peter
batt             by charlie0129
broot            by Denys Seguret (Canop)
btm              by Clement Tsang
btop             by Aristocratos
bun              by Oven
checkra1n        by checkra1n team
chezmoi          by twpayne
choma            by opa334
circleci         by CircleCI
cloc             by Al Danial
cloudflared      by cloudflare
cmake            by Kitware, Inc.
columbula        by Sha0huaZhang
cosign           by Sigstore
delta            by dandavison
deno             by the Deno authors
difft            by Wilfred Hughes
direnv           by direnv
dive             by wagoodman
docker-compose   by Docker
doggo            by mr-karan
dtc              by Device Tree Compiler contributors
duckdb           by duckdb
dust             by bootandy
exiftool         by Phil Harvey
eza              by Christina Sørensen and the eza community
fd               by David Peter
ffmpeg           by FFmpeg Team
fileicon         by Michael Klement
fish             by fish-shell contributors
flyctl           by superfly
fx               by antonmedv
fzf              by Junegunn Choi
gbash            by Free Software Foundation
gh               by cli
git              by Git community
git-lfs          by git-lfs
gitleaks         by gitleaks
gitui            by gitui-org
gleam            by Louis Pilfold and Gleam contributors
glow             by charmbracelet
gmakeinfo        by Free Software Foundation
go               by The Go Authors
golangci-lint    by golangci
gpatch           by Free Software Foundation
gpg              by The GnuPG Project
gping            by orf
grpcurl          by fullstorydev
gtar             by Free Software Foundation
gwget            by GNU Project
hadolint         by Hadolint
hamc             by Sha0huaZhang
helm             by helm
htop             by Hisham Muhammad and the htop team
hurl             by Orange-OpenSource
hx               by Helix contributors
hyperfine        by sharkdp
ipsw             by blacktop
java             by Eclipse Adoptium
jj               by Jujutsu contributors
jless            by Paul Julius Martinez
jq               by Stephen Dolan, Nicolas Williams, et al.
just             by Casey Rodarmor
k9s              by derailed
kind             by Kubernetes SIG Testing
kubecolor        by kubecolor
kubeconform      by yannh
kubectx          by ahmetb
kustomize        by Kubernetes SIG CLI
lazydocker       by Jesse Duffield
lazygit          by jesseduffield
ldid             by Jay Freeman (saurik) / Procursus Team
lefthook         by Evil Martians
linuxwave        by Orhun Parmaksız
lsd              by Abin Simon
m4               by Free Software Foundation
macmon           by Vlad Kens
mint             by Yonas Kolb
mise             by jdx
mkcert           by FiloSottile
mlr              by John Kerl
ncdu             by Yoran Heling
nnn              by Arun Prakash Jana
node             by OpenJS Foundation
nu               by Nushell contributors
nvim             by neovim
oh-my-posh       by Jan De Dobbeleer
ollama           by ollama
palera1n         by palera1n Team
pandoc           by John MacFarlane
pipx             by pipx contributors
protoc           by Google LLC
pwsh             by Microsoft Corporation
pyenv            by pyenv contributors
raku             by The Raku community
rclone           by rclone
restic           by restic
rg               by Andrew Gallant
robinsing        by Sha0huaZhang
ruff             by astral-sh
scala            by VirtusLab
scc              by Ben Boyter
sccache          by Mozilla
shellcheck       by koalaman
shfmt            by mvdan
sk               by skim-rs
skopeo           by the containers project
sops             by getsops
spf              by yorukot
starship         by starship
stern            by stern
syncthing        by Syncthing contributors
task             by go-task
taskwarrior-tui  by kdheepak
tectonic         by Tectonic contributors
testdisk         by Christophe Grenier
tldr             by tealdeer-rs
tmux             by Nicholas Marriott and contributors
tofu             by opentofu
tokei            by Erin P. (XAMPPRocky)
tree             by Steve Baker, Thomas Moore, et al.
trivy            by aquasecurity
trollrestore     by JJTech (@JJTech0130)
tsc              by Microsoft Corp.
ty               by Astral
typst            by typst
uv               by astral-sh
v                by The V Authors
vhs              by charmbracelet
watchexec        by Watchexec contributors
websocat         by vi
xcbeautify       by cpisciotta
xclogparser      by MobileNativeFoundation
xcodegen         by Yonas Kolb
xh               by ducaale
yazi             by sxyazi
yq               by Mike Farah
yt-dlp           by yt-dlp
zellij           by zellij-org
zig              by Zig Software Foundation
zoxide           by Ajeet D'Souza
```
## 🌊 Working on Summerwave

Summerwave is written in plain Python and Shell. There is no build step: the files
in this repository are the ones that run. Internals are documented in
[`docs/TECHNICAL-GUIDE.md`](./docs/TECHNICAL-GUIDE.md) and
[`docs/CODE-MAP.md`](./docs/CODE-MAP.md).

Clone the source to read or change it:

```bash
mkdir -p ~/src
cd ~/src
git clone https://github.com/SummerwaveOrg/Summerwave.git summerwave
cd macwave
```

Read the section below before running anything from that directory.

### Branch From the Latest Release

Start every new piece of work from the newest release branch (currently `1.0`),
not from an older one:

```bash
git switch -c <new-branch> 1.0
```

Older branches stay where they are — they are missing later fixes, so branching
off one reintroduces bugs that were already solved. Release order and branch
policy are written up in
[`docs/RELEASE-CHECKLIST.md`](./docs/RELEASE-CHECKLIST.md).

### Do Not Run From the Clone

This repository is source, not an installation. Running `wave` from inside the
clone, or adding the clone's directories to `PATH`, fails on purpose: Summerwave
needs the state file that `install.sh` writes (at the fixed install root), and that
file records which version is installed.

A full clone reports:

```
🌊 Error: Summerwave is a git clone!
```

A shallow clone reports:

```
🌊 Error: Summerwave is a shallow clone!
```

Both are followed by the same advice — install with `install.sh`, choose a
directory, and use the `wave` that installs. To exercise code you are changing,
install a throwaway copy under a temporary root, or run the scripts in
`scripts/`, which work on whatever installation is already present.

For development and the test scripts there is `--test`, a switch rather than a
command flag: it skips the clone check above (it is stripped from the command
line and never reaches a command, so it cannot collide with real flags):

```bash
python3 lib/wave.py --test prefix
```

The checkout also carries `lib/wave`, the same shell launcher an installation gets
(`bin/wave` points at it there). It is generated from the template in
`lib/install.sh` by `scripts/build_wave_launcher.py` (run it after changing the
template; `test/cli/shellenv_test.bash` checks it is not stale) and is not part of
the release manifest. Run it like the installed command:

```bash
./lib/wave --test prefix
```

### Repositories

| Repository | Holds |
| --- | --- |
| `SummerwaveOrg/Summerwave` | The program itself |
| `SummerwaveOrg/SeaLane` | The package index, one directory per package and architecture |
| `SummerwaveOrg/Bottle` | Prebuilt packages and dependency payloads, one release per package |
| `SummerwaveOrg/Python` | The bundled CPython builds |

### Source layout

| Directory | Responsibility |
| --- | --- |
| `lib/` | Entry point (`wave.py`), step tracing, telemetry-light helpers, self-update |
| `cli/` | Argument handling: help text, flag catalogue and argv tokenizer, "did you mean", `-s`/`-S` |
| `config/` | Where the install lives: config-directory resolution, environment self-check |
| `pkg/` | Install, upgrade, uninstall, links, version parsing |
| `surfboard/` | Dependency resolution, extraction, Mach-O relocation |
| `net/` | Transport policy: domains, TLS, timeouts |
| `man/` | man pages for `wave` and every subcommand, English and Chinese (generated) |
| `info/` | Info manuals `wave.info` / `wave-zh.info` — `info wave-zh` (generated) |
| `scripts/` | Tests and data audits |

`lib/`, `cli/`, `config/`, `pkg/`, `surfboard/` and `net/` are the runtime components:
`scripts/components.txt` is the single list that drives the install tree, the
`sys.path` entries in `lib/wave.py`, and the test sandboxes. `man/` and `info/` are
listed separately in `scripts/assets.txt` — installed, but never on `sys.path`.

Each command is a module with a single handler, dispatched from `lib/wave.py`.
All Mach-O rewriting is confined to `surfboard/`.

### Adding a package

Records live in `SeaLane` under `pkg/pkginfo_<arch>/<name>/`, in two forms:

- `_<name>@common` — metadata shared by every version: `des`, `hom`, `lic`,
  `aut`, and `bin_name`, the name the binary is installed as.
- `_<name>@<version>` — one file per version, carrying `url` and `sha256`, plus
  `deps` when the package needs libraries Summerwave must install as well.

`sha256` is mandatory. A record without it is rejected rather than installed
with a warning. Dependencies are written as `name@version` and are reference
counted, so removing one package does not remove a library another still uses.

### Running the tests

Each script runs end to end and reports `PASS` or `FAIL`:

```bash
/bin/bash test/config/configpath_test.bash    # configuration directory resolution
/bin/bash test/install/format_test.bash        # every supported archive format
/bin/bash test/install/deps_test.bash          # dependency install and cascade removal
/bin/bash test/install/link_test.bash          # versionless links
/bin/bash test/install/upgrade_test.bash       # wave upgrade, offline
/bin/bash test/install/selfupdate_test.bash    # self-update; ends by updating for real
/bin/bash test/prefix_set_test.sh   # wave prefix --set, confirmations via a pty
/bin/bash test/install/lock_test.bash           # one writer at a time on the install tree
python3 test/install/random_test.py     # randomised end-to-end regression, needs network
python3 scripts/audit_deps.py data # audit the index against the installed libraries
```

`random_test.py --dry-run` selects packages and prints the plan without touching
the network.

### Contributing

Every branch is merged through a pull request with at least one approval; force
pushes and branch deletion are blocked. Run the scripts above before opening
one, and state which you ran. A bug report is most useful with the output of
`wave --version`, `sw_vers`, and `uname -m`. If something is scripted around the CLI,
`wave version --json` also reports the protocol number and the list of capabilities.

## ☕️ Donation

The project requires about **¥349 CNY (about $52 USD)** per month to keep running. If you like it, please buy me a coffee ☕️. Thank you very much! No matter the amount, it's a token of your support!

*(☕️ The coffee machine is warming up. Donation links are being configured. Stay tuned!)*。

**Current Cost Breakdown:**

| Item | Type/Content | Amount CNY | Amount USD |
| :--- | :--- | :--- | :--- |
| Domains | `summerwave.org` | ¥8.39 | $1.25 |
| Server | Hong Kong cloud server (mirror/official website) | ¥56.00 | $8.34 |
| AI-assisted development (API) | DeepSeek API (usage-based, variable) | ¥285.00 | $42.45 |
| **Total** | | **¥349.39** | **$52.04** |  

## 🌊 License

Summerwave is licensed under the **Apache License 2.0** — see the [LICENSE](LICENSE) file for
the full text. Packages that Summerwave installs keep their own licenses.

## 🌊 Contact Us

Email：[hi@macwave.org](mailto:hi@macwave.org)
