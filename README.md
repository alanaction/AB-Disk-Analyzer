# AB Disk Analyzer

**Version:** 1.1.0 · **Publisher:** ABServers · <https://abservers.com> · **Platform:** Windows x64 · **License:** Freeware

AB Disk Analyzer is a portable disk space analysis utility. It shows you where disk space
is actually going — per folder, per file type, per age — and, since v1.1.0, it can delete
individual files you explicitly select and confirm (Recycle Bin or permanent deletion,
guarded by Read-Only Mode, which is ON by default). It never modifies, moves or
re-protects anything on your own.

## What it does

- **Directory Explorer** — flattened, virtualized grid of the whole scanned tree with
  logical size, allocated size, % of parent, % of total, file/folder counts and timestamps.
  Handles millions of rows without creating a UI element per file.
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
- **Dark and light themes**, per-monitor DPI awareness, portable settings stored as JSON
  next to the executable (with in-memory fallback + notification when the directory is
  read-only).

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
- [CHANGELOG.md](CHANGELOG.md) · [ROADMAP.md](ROADMAP.md) · [PROGRESS.md](PROGRESS.md)

## Copyright

Copyright © 2026 ABServers. Developed by ABServers — <https://abservers.com>. Freeware.