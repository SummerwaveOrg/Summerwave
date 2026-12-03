# Upgrading macOS: does it break what Summerwave installed?

Short answer: **no.** A major macOS upgrade leaves `<install root>/Shore/...` byte-for-byte
untouched, and the ad-hoc signatures on those binaries keep verifying. You do not need
to reinstall anything.

That is not a guess. It was measured on a real upgrade, and the method is reproducible
if you want your own numbers.

---

## 1. The measurement

**Author's machine, 2026-12-03.** macOS Sequoia 15.5 (build 24F74) → macOS 27.2.1
(build 26B131), a full-installer upgrade **across two major macOS releases**
(15 Sequoia → 26 Tahoe → 27 Golden Gate — the jump from `15` to `27` in the version
number understates it, since Apple switched to year-based numbering in between).
No package was reinstalled; only the OS changed.

Before the upgrade, `/opt/macwave` held **105 unversioned commands** in `bin/`
(the real files live under `Shore/<name>/<version>/`). For each of the 105 the
following were recorded:

- the SHA-256 of the **resolved** file (symlinks followed, so this is the binary)
- the result of `codesign --verify` on that same file

After the upgrade, the same 105 were recorded again:

| Check | Result |
| --- | --- |
| SHA-256 of all 105 binaries | **105 / 105 identical** — not one byte changed |
| `codesign --verify` on all 105 | **unchanged** — every signature still verifies |
| `python3 --version` | `Python 3.15.2` |
| `pip3 --version` | `pip 26.2.2` |
| `python3 -c "from compression import zstd"` | imports, module resolves into the tree |
| `git --version` | `git 2.56.1` |

The only difference recorded between the two snapshots was inside a package *tree*:
`Shore/python3/3.15.2` grew from 2045 to 2049 files, because running the `zstd` test
wrote `__pycache__` there. Nothing the OS did.

### Why this is the expected result

Two properties of how Summerwave ships software make this fall out:

1. **Every dependency is inside the package's own tree.** An artifact links its
   dependencies through `@loader_path` (see [RELOCATION.md](./RELOCATION.md)), not
   through `/usr/local/lib` or a Homebrew prefix. The only absolute references left in
   a tree are Apple's own (`/usr/lib/libSystem.B.dylib`, `/System/...`), and those are
   stable across releases.
2. **Binaries are ad-hoc signed at build time and never rewritten after signing.**
   Nothing at install time touches the Mach-O headers, so an OS upgrade has no
   signature state to invalidate.

## 2. The two things that *can* still break

Being honest about the limits is more useful than a blanket "it's fine":

| What | Why it can break | What you see |
| --- | --- | --- |
| A package that links an **Apple framework Apple removed** across the versions you skipped | macOS does drop deprecated frameworks | `dyld: Library not loaded: /System/Library/Frameworks/...` |
| A package whose **own code** calls a system API that changed behaviour | same | a crash or wrong output rather than a load error |

Neither is a Summerwave packaging problem — the same binary from any other source
behaves the same way. If you hit one, `wave reinstall <name>` gets you the current
artifact, which was built against a current SDK.

Two adjacent facts worth knowing:

- **An artifact built for an older macOS runs on a newer one.** That is the direction
  Apple guarantees, and it is why Homebrew can keep serving Sequoia bottles on later
  systems. The reverse (a newer artifact on an older system) is what
  `min_os` guards against.
- **Upgrading macOS does not raise the floor of the packages you install.** The floor
  (`arm64 = 15.0`, `amd64 = 12.0`) is compiled in at build time, not derived from the
  build machine's OS. See
  [ADD-PACKAGE-CHECKLIST.md](./ADD-PACKAGE-CHECKLIST.md#二点六部署地板产物到底能跑在哪一版-macos-上).

## 3. Reproduce it yourself

Take a snapshot before you upgrade, and compare after:

```bash
# before
mkdir -p ~/sw-baseline && cd ~/sw-baseline
{ sw_vers
  for exe in /opt/macwave/bin/*; do
      target=$(python3 -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$exe")
      [ -f "$target" ] || continue
      printf '%s\t%s\t%s\n' "$(basename "$exe")" \
          "$(shasum -a 256 "$target" | cut -d' ' -f1)" \
          "$(codesign --verify --verbose=0 "$target" 2>&1 && echo ok)"
  done | sort
} > before.txt
```

Run the same block into `after.txt` once the upgrade finishes, then `diff before.txt after.txt`.
An empty diff means every byte and every signature survived.

What to do with a non-empty diff:

| Diff | Meaning |
| --- | --- |
| nothing | nothing to do |
| a hash changed | something else rewrote the file; check its signature before trusting it |
| hash same, but the command no longer runs | OS-level (dyld cache, signature policy): `wave reinstall <name>` |
| `dyld: Library not loaded: /System/...` | an Apple framework disappeared — reinstall to get an artifact built against the current SDK |

## 4. What the project checks automatically

So the claim above does not rely on one person's machine:

- **`mirror-sync.sh` step 7** runs
  [`scripts/audit_min_os.py`](../scripts/audit_min_os.py) over every artifact on the
  mirror: 407 arm64 archives + 363 amd64 archives (2881 Mach-O slices) at the time of
  writing. Any artifact that needs a newer macOS than its record declares (or than the
  floor, when the record declares nothing) fails the sync.
- **CI job `min-os-smoke`** is pinned to `runs-on: macos-15`, not `macos-latest`, and
  asserts the runner really is 15 before doing anything. `macos-latest` drifts to the
  newest release, which would silently stop testing the OS we promise.

Both exist because a wrong `minos` is invisible at install time: the package installs
fine and dies on first execution.
