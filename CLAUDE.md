# CLAUDE.md — Permanent development instructions for AB Disk Analyzer

## Recovery procedure (read this first in any new session)
1. Read this file.
2. Read PROGRESS.md (current phase, last successful build, next action).
3. Read PROJECT_SPECIFICATION.md for the full requirements.
4. Continue from the "Next action" recorded in PROGRESS.md. Never restart from scratch.

## Scope rules
- v1.0.0 was a READ-ONLY disk analysis utility. v1.1.0 adds USER-AUTHORIZED FILE DELETION
  (Recycle Bin / permanent) — an intentional, spec-amending change. Deletion applies to
  FILES, and — per the user authorization of 2026-12-16 — to FOLDERS selected in the
  Directory Explorer tab (Recycle Bin via SHFileOperationW/FOF_ALLOWUNDO, or permanent
  recursive removal). Never delete historical snapshots / comparison results / aggregated
  categories. Drive/share roots, reparse points and the scanned root itself are always
  refused. Read-Only Mode (default ON at first launch) must block all deletion at BOTH
  the UI and the service layer.
- Never implement cleanup, permission/ownership changes, compression, moving files, or
  registry cleanup. Deletion must never take ownership, modify NTFS permissions or file
  attributes, terminate locking processes, or elevate. No command-line deletion.
- Only intentional writes: user-requested settings, reports, exports, snapshots, logs,
  and user-requested file deletions.
- Never modify the sibling project E:\Claude\ABSystemMonitor (read-only reference).
- No telemetry, no auto-update, no AppData persistence by default, no admin requirement.
- No external NuGet dependencies without explicit user approval.

## Coding standards
- C# / .NET 8 / WPF / MVVM. net8.0-windows, x64.
- Scanning engine must be UI-independent: pure services, no WPF types in Services/.
- All file I/O and scanning on background threads; UI updates throttled (max ~5 Hz)
  via Dispatcher; never create a UI element per discovered file.
- 64-bit counters everywhere for sizes/counts. CancellationToken on all long ops.
- Handle errors per-file/per-dir; never abort a scan on one failure; collect in ScanErrors.
- Do not follow reparse points/junctions by default.
- XAML: use shared resource dictionaries in Resources/Branding; no inline magic colors
  in views; theme-agnostic keys (Brush.*).
- Keep classes small and focused; one responsibility per service.

## Build commands
- Build:      dotnet build ABDiskAnalyzer.slnx -c Release   (solution file is .slnx)
- Test:       dotnet run --project tests/ABDiskAnalyzer.Tests -c Release
- Publish:    dotnet publish src/ABDiskAnalyzer -c Release -p:PublishProfile=win-x64
              (profile: src/ABDiskAnalyzer/Properties/PublishProfiles/win-x64.pubxml).
              ALWAYS use the profile — the manual single-file command (no profile) produces
              an UNCOMPRESSED ~137 MB exe that CRASHES at startup (WPF HwndSubclass
              DllNotFoundException). The profile sets EnableCompressionInSingleFile +
              IncludeNativeLibrariesForSelfExtract, yielding a working ~66 MB exe.
- No trimming (WPF compatibility unverified).

## Key architectural decisions (record changes here)
- D-001: No external NuGet packages. Tests use a dependency-free console harness.
- D-002: Directory tree UI = flattened row list in a virtualized DataGrid (not TreeView),
  giving real columns, sorting and virtualization for millions of rows.
- D-003: Treemap rendered with a single FrameworkElement drawing DrawingContext visuals.
- D-004: Snapshot format .abscan = versioned JSON (readable, portable, diff-friendly).
- D-005: Portable settings JSON next to exe (ABDiskAnalyzer.settings.json); in-memory
  fallback with user notification when the directory is read-only.
- D-006: Allocated size via GetCompressedFileSizeW only for files flagged
  Compressed/Sparse/Reparse to halve syscalls; logical size from find data.
- D-007: Hard-link recognition happens in the duplicate-detection stage via
  GetFileInformationByHandle (volume serial + file index), not during enumeration.
- D-008: File deletion (v1.1.0) flows UI → MainViewModel.RequestDeletion (orchestration:
  splits recyclable vs network batches, themed confirmation, background execution with
  progress + cancel-remaining, in-place results refresh) → FileDeletionService (service
  layer enforcement: Read-Only Mode throw, per-target revalidation, dedupe, no privilege
  escalation) → SHFileOperationW/FO_DELETE (+FOF_ALLOWUNDO for Recycle Bin) or File.Delete
  / Directory.Delete(recursive) for permanent; ScanResultUpdater applies successful removals
  to the live scan in place (no rescan). Every outcome is verified by re-checking the
  filesystem, never trusted from the API return code alone.
- D-009: Folder deletion (user authorization 2026-12-16, Directory Explorer right-click /
  Del key) reuses the D-008 pipeline: folders are path-based targets like files, so
  SHFileOperationW handles both. Service-layer guardrails: drive/share roots refused,
  reparse points refused, folder identity checked via creation time (±2 s), network
  targets non-recyclable as always. The orchestrator refuses to delete the scanned root.
  ScanResultUpdater detaches the removed node and subtracts the whole subtree from every
  ancestor; nested folder selections collapse into the outermost removal (no double count).

## Documentation duty
After every completed component update PROGRESS.md. Update TEST-RESULTS.md with real
results only — never claim untested compatibility or benchmarks.