# AB Disk Analyzer

**Version:** 1.2.1 in development (production release: 1.2.0) · **Publisher:** ABServers · <https://abservers.com> · **Platform:** Windows x64 · **License:** Freeware

AB Disk Analyzer is a portable disk space analysis utility. It shows you where disk space
is actually going — per folder, per file type, per age — and, since v1.1.0, it can delete
individual files you explicitly select and confirm (Recycle Bin or permanent deletion,
guarded by Read-Only Mode, which is ON by default). Since v1.2.0 it can also keep itself
up to date: a signature-verified update check (RSA-3072/PSS-SHA256, fail closed) offers
signed releases from <https://abservers.com>, installed portably and without elevation.
It never modifies, moves or re-protects anything on your own.

## What it does

- **Directory Explorer** — flattened, virtualized grid of the whole scanned tree with
  logical size, allocated size, % of parent, % of total, file/folder counts and timestamps.
  Handles millions of rows without creating a UI element per file. Since v1.2.1 the grid
  draws hierarchy-preserving tree connector lines next to folder names (theme-aware,
  toggleable via the "Show folder connection lines" setting), sorting keeps every child
  beneath its actual parent, and Right/Left arrow keys expand, collapse and move between
  parents and children.
- **Treemap** — squarified treemap of the scan, drawn with a single custom control.
- **Largest Files / Largest Folders** — ranked lists with percentage bars.
- **File Types** — files grouped by extension category (count, total size, largest file).
- **File Age** — space grouped by last-modified age bucket.
- **Duplicate Files** — size pre-filter, content hashing, hard-link awareness
  (volume serial + file index) so hard links are not reported as duplicates.
- **Scan Comparison** — load two `.abscan` snapshots and see per-path deltas.
- **Scan Errors** — every per-path failure is classified (access denied, not found,
  locked, invalid path) and collected; a scan never aborts on one failure.
- **Headless CLI** — scan, export and snapshot from the command line (see below).
- **File & folder deletion (v1.1.0, opt-in)** — right-click "Delete (to Recycle Bin)" /
  "Permanently Delete" (or Del / Shift+Del) on individual files in Directory Explorer,
  Largest Files, Duplicate Files, File Types, File Age and the treemap. Selected folders
  can also be deleted from the Directory Explorer tab (user authorization 2026-12-16):
  drive/share roots and reparse points are always refused. Standard deletion
  uses the Windows Recycle Bin when the volume supports it; permanent deletion always
  asks for explicit confirmation. Read-Only Mode (ON by default) blocks everything until
  you turn it off in Settings.
- **Application updates (v1.2.0, opt-in).** Automatic check after startup (default ON,
  every 24 hours; configurable in Settings → Updates), fully anonymous — the check
  transmits nothing beyond the HTTPS request itself. An update is offered only when the
  signed manifest at `abservers.com/updates/disk-analyzer/latest.json` verifies
  (RSA-3072/PSS-SHA256 signature over the exact manifest bytes, verified before any field
  is trusted) and carries a strictly newer version. Installation is portable and
  elevation-free, with a recoverable backup and automatic rollback if the new version
  fails to start. See UPDATE-SYSTEM.md for the full security model.
- **Dark and light themes**, per-monitor DPI awareness, portable settings stored as JSON
  next to the executable (with in-memory fallback + notification when the directory is
  read-only).

## Logical size vs. allocated size

Every file in a scan carries two size measurements, and they are not the same
thing:

- **Logical size** is the file size the filesystem reports for the file — the
  number Windows Explorer shows. For an ordinary file it is the file's actual
  length; for special files it is the *apparent* size, i.e. the size the file
  presents to applications.
- **Allocated size** is how many bytes the file actually occupies on the
  volume. AB Disk Analyzer queries this from the filesystem
  (`GetCompressedFileSizeW`) for files flagged compressed, sparse, reparse or
  offline. For ordinary files the two measurements are identical.

The two diverge whenever the filesystem stores less data on disk than the file's
apparent length:

- **Sparse files** — regions of zeros are never allocated. A sparse file can be
  dramatically smaller on disk than its logical size, because the "holes" consume
  no clusters at all.
- **Compressed files** — NTFS-compressed files occupy fewer clusters than their
  logical size (typically around half; the actual ratio depends on content).
- **Virtual disk images** — thin-provisioned VHD/VHDX images (and other
  dynamically growing disk images) are sparse by design: the guest operating
  system sees a large virtual disk, while the host only allocates the blocks that
  have actually been written to.

**Example.** A 512 GiB virtual disk image that is mostly empty — a typical
thin-provisioned VHD for a virtual machine — reports a *logical* size of 512 GiB
but consumes only about **2.9 GiB** of *allocated* disk space. Nothing is missing:
the remaining ~509 GiB of zeros were never written to the volume in the first
place, so they never occupied any clusters.

**Which measurement should you prioritize when reclaiming disk space?** Use
**allocated size**. Deleting a file only frees the bytes that file actually
occupies on the volume, so allocated size is the honest "space you get back"
number. Sorting by logical size overstates what is reclaimable for sparse and
compressed files: removing a 512 GiB sparse disk image frees only its ~2.9 GiB
of allocated space. Logical size is still useful for understanding what an
application believes it is storing — and for spotting files whose apparent size
hides how little real data they contain — but the question that matters when
planning cleanup ("how much space is in use, and how much can I get back?") is
answered by allocated size.

## Safety guarantees (v1.1.0 scope)

- Analysis never modifies anything. Deletion (v1.1.0) happens only when you explicitly
  select files, choose an action and confirm it — and is fully blocked while Read-Only
  Mode is on (the default on first launch).
- The app never cleans up, compresses, moves files, changes ownership/permissions or
  touches the registry. It never takes ownership, clears read-only attributes, modifies
  ACLs, kills locking processes or elevates in order to delete something; files it cannot
  delete safely are reported, not forced. Folder deletion (Directory Explorer tab only)
  refuses drive/share roots, reparse points and the scanned root.
- The only writes are the ones you explicitly request: settings, exports, snapshots, logs
  and confirmed file deletions.
- No administrator privileges required (`asInvoker` manifest).
- No telemetry, no auto-update, no AppData persistence by default.
- Cloud-only/placeholder files are not hydrated merely to calculate sizes; reparse points
  and junctions are not followed by default.
- No external NuGet dependencies; no Electron, no Python, no web tech.

## Requirements

- Windows 10 or 11, x64. The published executable is self-contained — no .NET runtime
  installation needed on the target machine.

## Running

Run `ABDiskAnalyzer.exe`. Launching with no arguments opens the graphical interface.
Settings are stored in `ABDiskAnalyzer.settings.json` beside the executable; if that
directory is read-only the app keeps working with in-memory settings and tells you so.

## Command-line mode

```
ABDiskAnalyzer.exe --scan <path> [--export <file>] [--snapshot <file>] [--concurrency <n>]
ABDiskAnalyzer.exe --help
```

- `--scan <path>` — scan a local or UNC folder headlessly (no window).
- `--export <file>` — write a report; format chosen by extension: `.csv`, `.json`, `.html`.
- `--snapshot <file>` — save a portable `.abscan` snapshot for later comparison.
- `--concurrency <n>` — override the parallel worker count for this run.

Exit codes: `0` success · `1` usage error · `2` path error · `3` scan completed with
per-path errors · `4` unexpected failure.

## Building from source

Requires the .NET 8 SDK (x64). The solution file is `ABDiskAnalyzer.slnx`.

```
dotnet build ABDiskAnalyzer.slnx -c Release
dotnet run --project tests/ABDiskAnalyzer.Tests -c Release
dotnet publish src/ABDiskAnalyzer -p:PublishProfile=win-x64
```

The publish profile produces a self-contained single-file `ABDiskAnalyzer.exe`
(`src/ABDiskAnalyzer/bin/Release/net8.0-windows/win-x64/publish/`). No trimming is used
(WPF compatibility unverified). **Always publish with `-p:PublishProfile=win-x64`** —
a manual single-file publish without the profile produces an uncompressed exe that
crashes at startup (WPF HwndSubclass); the profile enables in-single-file compression,
which is what makes the ~66 MB bundle work.

## Documentation

- [PROJECT_SPECIFICATION.md](PROJECT_SPECIFICATION.md) — full requirements
- [ARCHITECTURE.md](ARCHITECTURE.md) — design, threading, scan pipeline
- [BRANDING.md](BRANDING.md) — palette, typography, icon
- [TEST-RESULTS.md](TEST-RESULTS.md) — real test results
- [VERSIONING.md](VERSIONING.md) · [RELEASE-AUTOMATION.md](RELEASE-AUTOMATION.md) ·
  [DEPLOYMENT.md](DEPLOYMENT.md) · [RELEASE-PROCEDURE.md](RELEASE-PROCEDURE.md) ·
  [UPDATE-SYSTEM.md](UPDATE-SYSTEM.md) · [SIGNING-KEY-MANAGEMENT.md](SIGNING-KEY-MANAGEMENT.md)
- [CHANGELOG.md](CHANGELOG.md) · [ROADMAP.md](ROADMAP.md) · [PROGRESS.md](PROGRESS.md)

**Note for 1.1.0 users:** version 1.1.0 predates the update system, so it cannot update
itself. The first 1.2.0 installation must be downloaded manually; from 1.2.0 onward,
updates arrive automatically through the signature-verified update check.

## Copyright

Copyright © 2026 ABServers. Developed by ABServers — <https://abservers.com>. Freeware.