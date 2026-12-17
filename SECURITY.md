# Security Policy

## Reporting a vulnerability

**Do not open a public issue for a security problem.**

Use GitHub's private reporting: go to
[Security → Advisories → Report a vulnerability](https://github.com/MacWaveOrg/MacWave/security/advisories/new).
That channel is visible only to the maintainers.

If you cannot use it, email **hi@macwave.org** with `SECURITY` in the subject.

What helps us most:

- the version (`wave -V`) and macOS version
- the command you ran, with **credentials removed** — that means replacing
  `https://user:password@mirror/...` with `https://user:***@mirror/...`
- what you expected versus what happened

We aim to acknowledge within three working days. We will tell you whether we
agree it is a security issue, and keep you informed until it is fixed. Please
give us a reasonable window before publishing.

## What counts as a security issue here

MacWave downloads executable software and then runs it. Its security model
rests on a small number of guarantees; a break in any of these is a
vulnerability:

| Guarantee | Where it lives |
|---|---|
| **The download matches what the index says.** Every payload is verified against the `sha256` in `SeaLane` before it is unpacked. A record without a checksum is refused, not trusted. | `pkg/pkginstaller.py`, `lib/domains.py` |
| **Only the mirror is contacted.** The `url` field in the index is not followed during a normal install — payloads come from MacWave's own store, which the mirror serves. The one exception is described under "Falling back to the upstream release" below: it needs an explicit `y` at a prompt (or `--yes`), and it is the only code path that installs bytes without a checksum. | `lib/domains.py` (`resolve_payload`), `pkg/pkginstaller.py` |
| **Package-controlled names cannot escape their directory.** Package names, versions and `bin_name` come from remote data but are used as path components, so they pass a whitelist and a containment check. | `lib/configpaths.py` |
| **Credentials do not appear in output.** Mirror URLs carry a user and password; anything printed or logged is redacted first. | `lib/domains.py` (`redact_url`) |
| **Extraction stays inside the target directory.** `.conda` payloads go through Python's `filter='tar'`, which is explicit; plain `.zip` / `.tar.*` rely on `unzip` and `tar` themselves refusing `../` entries. | `pkg/unarchive.sh` |
| **A payload's links cannot leave the install root.** After extraction, every symbolic link in the tree is resolved and rejected if it lands outside `prefix`, except the exempt system locations listed below. A refusal removes the extracted tree, so nothing half-installed is left behind. | `lib/configpaths.py` (`assert_links_inside`), `surfboard/depsmanager.sh` |

### The verifier ships with the installer

Signature checking (`wave selfupdate`) and the per-file sha256 checks
(`install.sh`) run a **bundled** `openssl` at `<install root>/libexec/openssl`
before they will look at anything on `PATH`. The reasons are the same ones
MacPorts has for `/opt/local/libexec/openssl3` and `xz-bootstrap`:

- one machine can easily have four `openssl` binaries (the SeaLane package,
  Homebrew, MacPorts, Apple's LibreSSL) and which one runs depends on `PATH`
  ordering;
- a minimal Linux container may have none at all;
- self-update is a bootstrap path: if the verifier is a system binary that
  disappears, no update can repair it. The bundled copy is a single static
  file (no dylibs), built from a pinned source tarball by
  `SummerwaveOrg/Ports` (`openssl-cli/build.sh`).

`install.sh` prefers, in order: the tree it just downloaded, the copy already in
`<install root>/libexec/`, a download from `SummerwaveOrg/Runtime`. If none of
those exist it accepts `/usr/bin/openssl`, `/usr/bin/shasum` or `sha256sum`, and
if even those are missing it **stops** rather than comparing against an empty
digest. `wave doctor` reports a missing bundled openssl as a problem.

Checksums for the shipped binaries live in `config/runtime.toml` and in
`lib/install.sh`; `scripts/check_runtime_shas.py` fails if the two disagree.

### Why there is no raw curl passthrough

`wave` does not accept `--curl "<arbitrary flags>"`. The flags it does accept
(`--retry`, `--retry-delay`, `-4`, `-6`, `--interface`, `--resolve`, `--ciphers`,
`--tls13-ciphers`, plus the existing `--http-version` / `--proto*` / `--tls-*`)
are parsed, validated and translated by `net/curl.py`, for four reasons:

- **`-k` would bypass the `--skip-ssl` confirmation.** That consent prompt is
  the only place the tool asks before lowering a safeguard; `net/tls.py`
  enables `-k` only after it.
- **`-o` / `--output-dir` would defeat the temp-file check.** Downloads land in
  `<prefix>/downloads/tmp` under a computed name and are then checked with
  `assert_inside`; a user-supplied `-o` wins over ours and writes wherever it
  points.
- **`-K` / `--config` would re-enable `~/.curlrc`.** `net/curl.py` passes `-q`
  precisely so a stray rc file cannot change behaviour.
- **`--trace-ascii` / `--dump-header` would write credentials to a file.**
  Mirror credentials live in the URL userinfo and are redacted everywhere we
  print them; a curl-written trace file is outside that.

If a flag you need is missing, open an issue — adding it as a named flag is a
small change with validation and a regression test attached, and it keeps the
error messages ("Did you mean `--retry-delay`?") working.

### Falling back to the upstream release

When a mirror keeps only the newest few versions of each package, an older
version can be missing from it. The client then offers to fetch that version
from the `url` recorded in the index. This is a deliberate, bounded exception:

- it only happens when a **mirror** is configured (`SUMMERWAVE_BOTTLE_DOMAIN`
  pointing somewhere other than the built-in default) and the record carries an
  **https** upstream address;
- it only happens on an explicit **404** from the mirror, and after a warning;
- it requires a `y` at the prompt, or `--yes` up front. Without a terminal and
  without `--yes` it is refused (`--no` refuses it too);
- **the download cannot be verified.** Our payloads are repacked (relocated,
  recompressed), so their bytes differ from the upstream file and the index
  checksum does not apply. The install stage prints both the actual and the
  indexed digest instead of comparing them.

Because of that last point this path is the only one that installs unverified
bytes, and it is why the prompt is not suppressible by `-s`. If you would rather
never take it, pass `--no`.

### Symbolic links: the rule and its one exception

**If a package contains symbolic links, every link must be checked for whether it
escapes `prefix`. A link that resolves outside the install root is a defect and
must be refused.**

The threat is two-sided, and both halves matter:

| What a malicious package could do with an escaping link | Why it is a vulnerability |
| --- | --- |
| Point a link at a private file (`~/.ssh/id_rsa`, `~/Library/Messages/…`) and ship a binary that reads through it | Exfiltrates data the user never granted access to |
| Point a link at a path MacWave later **writes** through — the `install_name_tool` rewrite in `surfboard/transfer.sh`, the `.part` → `mv` rename, an uninstall `rm -rf` | Writes or deletes files outside the install tree, as the user |

**Status: two layers, enforced from MacWave 4.2 onward (hard links added later).**

1. **During extraction** (`pkg/unarchive.sh` → `tar_guard()`), for the two Python paths
   (`.conda`, `.tar.zst`): every link member is checked before it is written. A rejected
   archive aborts with nothing on disk. This closes the *write-through* window — a
   symlink `x -> /etc` followed by a member `x/passwd`.
2. **After extraction, before anything is installed** (all formats, both install shapes):
   the extracted tree is scanned. This also covers `unzip` / `tar`, which cannot take a
   hook, and **hard links**.

| Path | Escaping symlink reaches disk | Hard link to outside | Then |
| --- | --- | --- | --- |
| `.zip` / `.tar.*` via `unzip` / `tar` | yes | refuses absolute targets itself | ✓ refused by layer 2 |
| `.conda` / `.tar.zst` via `tarfile` | **no — blocked in flight** | **no — blocked in flight** | ✓ refused by layer 1 |
| any | write-through (`x` then `x/f`) | — | ✓ blocked by the tools and by layer 1 |

`filter='data'` would refuse absolute link targets by itself, but it also refuses
what conda packages legitimately need, so the check cannot be delegated to it.
Both layers read the same policy from `config/configpaths.py` (`escaping_links` /
`assert_links_inside` / `tar_guard`); layer 2 is called from
`surfboard/depsmanager.sh` right after extraction. On refusal the extraction
directory is removed, so a rejected payload does not stay on disk.

**Hard links** deserve their own note: they have no target path to resolve, and
`is_symlink()` is false. The only evidence they leave is a count — if `st_nlink`
exceeds the number of paths inside the tree holding that inode, another name lives
outside. That cannot be undone after the fact, which is why layer 1 exists.

This is separate from the "`../` entries in an archive" check above. An archive can
contain a perfectly legal member whose *name* stays inside the destination while its
*link target* points anywhere:

```
lib/innocent.dylib -> /Users/someone/.ssh/id_rsa
```

`../` filtering does not see that. Neither does `tar`'s.

**System library locations are exempt.** A link landing under the system locations
below is not refused:

```
/bin   /sbin   /usr/bin   /usr/sbin   /usr/lib   /usr/libexec
/System   /Library/Apple      (and subdirectories)
```

Two reasons, and both are needed:

1. **SIP protects them.** System Integrity Protection (SIP) refuses writes to these
   paths even from root, so the "write through the link" half of the threat does not
   apply. A link into `/usr/bin` is also how some upstream payloads legitimately
   reference the system tools they expect.
2. **They hold no private files.** The read half does not apply either: these trees
   contain only operating-system binaries and libraries, nothing user-specific.

Everything else stays inside the rule. `/Users`, `/Applications`, `/Library` outside
`Apple/`, `/private`, `/opt`, `/etc`, `/var` are **not** exempt — those hold user data,
and SIP does not protect most of them.

Also in scope:

- bypassing the cross-major guard in `selfupdate.sh`
- making `wave selfupdate` fetch code from somewhere other than the configured source
- a crafted index record that makes the client delete files outside its own tree
- leaking the mirror password through an error message, a log, or a `-v` trace
- a payload whose symbolic link resolves outside `prefix`, other than into the
  exempt system locations listed above
- a system-wide install whose tree is writable by a normal user —
  `install.sh` **and** `selfupdate` must both leave it at `root:<admin group>` 775
  (directory setgid), and `uninstall.sh` must never `rm -rf` a directory that is not a
  MacWave install

### Ownership of a system-wide tree

A system-wide install puts executables on the system `PATH`, so the tree must not be
writable by a normal user: whoever can replace `links/<name>` can usually get it executed
by another account, or by root. The rule is `root:<admin group>` with mode **775** and
setgid on directories:

| Who | Permission |
| --- | --- |
| Everyone | read + execute → can run the installed packages |
| Administrators (`admin` group) | write → install / upgrade / remove without `sudo` |
| Everyone else | no write |

Writing is limited to the same group that can already `sudo`, so the group bit does not
grant anyone new power; it removes the need to re-authenticate for every package. The
`o-w` bit is what keeps other local accounts out — dropping it would be the
local-privilege-escalation defect this rule exists to prevent.

It holds on all entry points:

| Entry point | Where |
| --- | --- |
| Fresh install | `install.sh` (`hand_over_system_install`) |
| `wave selfupdate` | `selfupdate.sh` (`hand_over_system_install`, after all writes) |
| `wave uninstall` | `uninstall.sh` (`skip_reason`: refuses system directories, `$HOME`, and anything without `lib/wave.py`) |

Regression: `scripts/dir_guard_test.sh`.

## Not security issues

- **A package is malicious.** MacWave verifies that a payload matches the index,
  not that the software is benign. Report that to the upstream project.
- **The `test_*` packages in `SeaLane` have wrong checksums.** They are
  negative test fixtures and are supposed to be broken. `test_no_sha256` has no
  checksum; `test_wrong_sha256` has a wrong one.
- **You ran `--install-from-source` and got an upstream file.** That flag
  deliberately bypasses the mirror.
- **`--skip-ssl` accepted a bad certificate.** The flag says it is insecure, in
  its own help text.

## Supported versions

Fixes land on the current release line and are published through
`wave selfupdate`. Older major versions do not receive security backports —
crossing a major version requires reinstalling from
[summerwave.org](https://summerwave.org), by design.

| Version | Supported |
| --- | --- |
| MacWave 4.3.x | ✅ |
| MacWave 4.2.x | ❌ |
| MacWave 4.1.x | ❌ |
| MacWave 4.0.x | ❌ |
| MacWave 3.x and older | ❌ |

## For maintainers

If a mirror password is exposed (in an issue, a log, a screenshot, a release
asset), rotate it first and investigate second — assume it is already
harvested. The rotation script is `deploy/rotate-mirror-password.sh`; it never
prints the new value.
