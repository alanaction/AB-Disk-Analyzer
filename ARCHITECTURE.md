# ARCHITECTURE.md — AB Disk Analyzer 1.1.0

## Layout

```
src/ABDiskAnalyzer/
  Models/            ScanModels, AnalysisModels, AppSettings (plain data; no WPF types)
  Infrastructure/    ObservableObject, RelayCommand, AppServices, ThemeService,
                     AppLogger, NativeMethods, Converters
  Services/
    Scanning/        ScanEngine — UI-independent enumeration + aggregation
    Analysis/        AnalysisService, DuplicateFinder, FsLogixAnalyzer
    Reporting/       ExportService (CSV / HTML / JSON)
    Settings/        SettingsService — portable JSON beside the exe (D-005)
    Snapshots/       SnapshotService — .abscan save/load/compare (D-004)
    Deletion/        FileDeletionService, DeletionModels, DeletionNative,
                     ScanResultUpdater — v1.1.0 file deletion (D-008)
  ViewModels/        MainViewModel, DirectoryExplorerViewModel, DrivePickerViewModel,
                     AnalysisViewModels
  Views/             MainWindow, AboutWindow, SettingsWindow, DrivePickerWindow, PromptWindow,
                     DeleteConfirmationWindow, DeletionProgressWindow, DeletionResultsWindow
  Controls/          TreemapControl (D-003), PercentBar
  Cli/               CliRunner — headless mode, documented exit codes
  Resources/Branding/ DarkTheme.xaml, LightTheme.xaml, Controls.xaml (theme-agnostic Brush.* keys)
tests/ABDiskAnalyzer.Tests/   dependency-free console harness (D-001)
```

Rule enforced by review: **no WPF types in `Services/`** — the scanning engine is pure
.NET and usable from the CLI and the test harness.

## Scan pipeline

1. `ScanEngine.ScanAsync(ScanOptions, IProgress<ScanProgress>)` starts N worker tasks
   (N = `MaxParallelism`, default = processor count) pulling directory paths from a
   `ConcurrentQueue<string>`.
   **Do not replace this with `Parallel.ForEach` over the queue** — the queue's enumerator
   dies permanently once it sees an empty tail, silently dropping every directory the loop
   body enqueues (found via testing; see TEST-RESULTS.md).
2. Each directory is enumerated with `FindFirstFileW`/`FindNextFileW` on a `\\?\`-prefixed
   extended path (long-path support). The find loop uses skip flags, never `continue` —
   a `continue` would skip `FindNextFileW` and spin forever on "." / ".." entries that the
   extended-path prefix surfaces.
3. Files: logical size from the find data; allocated size via `GetCompressedFileSizeW`
   only for files flagged Compressed/Sparse/Reparse/Offline (D-006).
4. Aggregation into `DirectoryNode` trees; the engine owns the canonical node instance and
   registers it with its parent (`TryRegisterChild`) — never create a second instance.
5. Errors are classified per Win32 code (5 → access denied, 2/3 → not found, 32 → locked,
   123 → invalid path, else other), counted (capped at 10 000 records) and never abort the
   scan.
6. Progress is reported at most every 200 ms (~5 Hz) through `IProgress<T>`; the UI layer
   marshals to the Dispatcher. No UI element is created per discovered file.
7. Cancellation: cooperative `CancellationTokenSource` (linked with the app shutdown
   token). `Pause`/`Resume` gate workers; `Stop` cancels. The engine remains reusable
   after a cancelled scan (verified by T12b/T12c).

## Deletion pipeline (v1.1.0, D-008)

Flow: view selection → `MainViewModel.RequestDeletion(entries, disposition)` →
`FileDeletionService.Execute` (background task) → progress window → results window →
`ScanResultUpdater` applies removals to the live `ScanResult` in place.

1. **Orchestration (MainViewModel).** Empty selection → no-op. Read-Only Mode ON →
   status-bar notice, no dialog. Recycle-bin requests are split into local vs network
   batches (`FileDeletionService.IsNetworkPath`: UNC prefix or `DriveType.Network`);
   network files cannot be recycled and are offered as a separate explicitly authorised
   permanent-deletion operation (spec §5). The themed `DeleteConfirmationWindow` always
   asks first (Cancel default, Escape cancels; permanent variant states irrecoverability,
   count, combined logical size, scrollable path list).
2. **Service layer (FileDeletionService) — the security boundary.** Throws
   `ReadOnlyModeException` when Read-Only Mode is on, so no UI path can bypass it.
   Per file: de-duplicate in-flight requests (`ConcurrentDictionary`), require existence,
   reject directories and reparse points (directory deletion is not implemented by
   design), revalidate path identity against the scan-time entry (size + modified time,
   2 s tolerance) — stale/changed selections are SKIPPED, never deleted. Network paths
   are refused for the Recycle-Bin disposition. Locked/read-only/permission errors are
   reported per file; the batch never aborts on one failure. The service never takes
   ownership, modifies ACLs/attributes, kills locking processes or elevates.
3. **Mechanism.** Recycle Bin: `SHFileOperationW` `FO_DELETE` + `FOF_ALLOWUNDO`
   (+SILENT|NOCONFIRMATION|NOERRORUI|NOCONFIRMMKDIR), one call per file, double-null-
   terminated path buffer. Permanent: `File.Delete`. Every outcome is verified by
   re-checking `File.Exists` — the API return code alone is never trusted. Cancellation
   marks the remainder skipped.
4. **In-place refresh (ScanResultUpdater).** Successful removals update the current scan
   result without a rescan: rows removed from the bound collections, parent aggregates /
   percentage bars / counts / disk-capacity bar recomputed, treemap and analysis views
   re-derived. Sorting, filtering and scroll position are preserved. Failed/skipped files
   remain visible in the interface.
5. **Views.** `DeleteConfirmationWindow` (themed, IsCancel on Cancel),
   `DeletionProgressWindow` (current file, completed/remaining, cancel-remaining),
   `DeletionResultsWindow` (recycled / deleted / failed / skipped, logical sizes,
   per-file errors). Context menus are built in `MainWindow.AddDeletionItems` with
   vector trash-can icons and are disabled while Read-Only Mode is on.

Known caveat: `FOF_ALLOWUNDO` defers to the volume — where the Recycle Bin is disabled
or the file exceeds bin capacity, the shell may remove the file permanently even for a
"Recycle Bin" request. The app reports the verified outcome but cannot force bin
behaviour on the volume.

## Key decisions (see also CLAUDE.md)

- **D-001** No external NuGet packages; tests use a dependency-free console harness.
- **D-002** Directory tree = flattened row list in a virtualized DataGrid, not a TreeView.
- **D-003** Treemap = single FrameworkElement drawing visuals into a DrawingContext.
- **D-004** `.abscan` = "ABSNAP1" magic + GZip-compressed JSON (portable, diff-friendly).
- **D-005** Portable settings JSON beside the exe; in-memory fallback with user
  notification when the directory is read-only.
- **D-006** Allocated size queried only for suspicious attribute flags (halves syscalls).
- **D-007** Hard-link identity via volume serial + file index
  (`GetFileInformationByHandle`) in the duplicate-detection stage.
- **D-008** File deletion (v1.1.0): UI → `RequestDeletion` orchestration →
  `FileDeletionService` (service-layer Read-Only enforcement + per-target revalidation) →
  `SHFileOperationW`/`File.Delete`/`Directory.Delete` with filesystem-verified outcomes →
  `ScanResultUpdater` in-place refresh (no rescan). Snapshots, comparison results and
  aggregated categories are never deletion targets.
- **D-009** Folder deletion (user authorization 2026-12-16, Directory Explorer only):
  folders are path-based targets through the same D-008 pipeline. Service guardrails:
  drive/share roots refused, reparse points refused, folder identity via creation time
  (±2 s), scanned root excluded by the orchestrator. `ScanResultUpdater` detaches the
  node and subtracts the subtree from every ancestor; nested folder selections collapse
  into the outermost removal.

## Threading model

- Enumeration: worker tasks (CPU/IO bound), 64-bit counters via `Interlocked`.
- UI thread: only receives throttled progress and completed results; `ObservableCollection`
  swaps happen on the Dispatcher.
- Deletion: runs on a background task with per-file `IProgress` reporting; confirmation
  dialogs are modal `ShowDialog` on the UI thread. `ScanResultUpdater` is pure .NET (no
  WPF types in Services/) — `MainViewModel` marshals to the Dispatcher before applying
  removals to the live scan result.
- Native interop: `NativeMethods` P/Invoke declarations (`FindFirstFileW`, `FindNextFileW`,
  `GetCompressedFileSizeW`, `GetFileInformationByHandle`, volume serial). `INVALID_HANDLE_VALUE`
  is `(IntPtr)(-1)` on x64 — not `new IntPtr(0xFFFFFFFF)`.

## CLI

`CliRunner.TryRunHeadless` activates only when an explicit `--` flag is present; otherwise
the GUI launches. Exit codes: 0 success, 1 usage, 2 path error, 3 scan-with-errors,
4 unexpected failure. Documented in README.md and `--help`.

## Portability

- Single self-contained exe (win-x64), no installer, no registry, no services, no admin.
- Settings: `ABDiskAnalyzer.settings.json` beside the exe; window position may be NaN
  (never positioned) — serialized via `JsonNumberHandling.AllowNamedFloatingPointLiterals`.
- Logs: `AppLogger` writes only on demand; no telemetry.