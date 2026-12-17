# ARCHITECTURE.md — AB Disk Analyzer 1.2.0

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
    Updates/         UpdateService, UpdateManifest, UpdateVerificationService,
                     UpdateDownloadService, UpdateInstallationService, UpdateRollbackService,
                     UpdateSettings, UpdateConfiguration, UpdateVersion, UpdateState,
                     UpdateResult — v1.2.0 update system (D-010)
  ViewModels/        MainViewModel, DirectoryExplorerViewModel, DrivePickerViewModel,
                     AnalysisViewModels, UpdateViewModel
  Views/             MainWindow, AboutWindow, SettingsWindow, DrivePickerWindow, PromptWindow,
                     DeleteConfirmationWindow, DeletionProgressWindow, DeletionResultsWindow,
                     UpdateWindow
  Controls/          TreemapControl (D-003), PercentBar
  Cli/               CliRunner — headless mode, documented exit codes
  Resources/Branding/ DarkTheme.xaml, LightTheme.xaml, Controls.xaml (theme-agnostic Brush.* keys)
  Resources/UpdateTrust/ update-trust-key.xml — embedded PUBLIC trust key (currently the
                     permanent production key, keyOrigin="prod", RSA-3072; builds without
                     usable key material or with a test-origin key fail closed)
tools/               New-UpdateSigningKey.ps1, New-UpdateManifest.ps1, Sign-UpdateManifest.ps1,
                     Test-UpdateManifest.ps1, UpdateSigningCommon.ps1, Push-ClaudeChanges.ps1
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

## Update pipeline (v1.2.0, D-010)

Full security model: UPDATE-SYSTEM.md; release workflow: RELEASE-PROCEDURE.md; keys:
SIGNING-KEY-MANAGEMENT.md. All update code is UI-independent (`Services/Updates/`);
app-specific configuration is isolated in `UpdateConfiguration` so the engine is reusable
by other ABServers utilities.

1. **Check (`UpdateService.CheckAsync`).** Triggered post-render (automatic, gated by the
   user's frequency setting) or manually (Settings / About). Single in-flight guard
   (`Interlocked`). Fetches `latest.json` + `latest.json.sig` over HTTPS only (manual
   redirect loop, max 5, every hop re-validated against the trust rules: trusted host
   abservers.com, download path prefix `/downloads/disk-analyzer/`, size caps). The
   RSA-PSS signature is verified against the embedded PUBLIC trust key BEFORE any field is
   parsed; then `UpdateManifest.Validate` enforces field rules; then a numeric per-segment
   version compare (`UpdateVersion`; 1.10.0 > 1.9.0; never downgrade). Suppression rules:
   skipped-version suppresses only that version from AUTOMATIC notification (manual checks
   always show it); remind-later suppresses the automatic notification for 24 h. No
   identity of any kind is transmitted; failures are silent for automatic checks, explicit
   for manual ones.
2. **Download (`UpdateDownloadService`).** URL trust check → unique staging directory →
   free-space check (2× file size + 64 MiB) → manual redirect loop (per-hop validation) →
   announced + streaming size caps → SHA-256 and size verification against the
   authenticated manifest. Live progress (bytes, total, speed, ETA); cancellable;
   interrupted transfers and insufficient space handled.
3. **Install (`UpdateInstallationService`).** Portable, elevation-free: state file
   (`ABDiskAnalyzer.update-state.json`) → revalidate the staged file (size, SHA-256,
   reparse points, path containment) → recoverable backup (`<exe>.abrollback`) → replace
   the running exe via `File.Replace` semantics → relaunch the SAME exe path with
   `--ab-update-helper <statePath>`. The helper mode is intercepted in `App.OnStartup`
   BEFORE any UI/CLI/settings work: it verifies via a Win32 process snapshot that its
   parent process IS the application executable and fails closed otherwise (exit code 2 —
   covered end-to-end by T44), waits for the updating instance to exit (10 min timeout),
   replaces the image, relaunches and cleans up. The executable filename is preserved even
   if the user renamed the file. Read-only directory / network share → installation
   refused, verified manual download offered. Busy guard: installing during an active
   scan/export/deletion asks first; "No" waits.
4. **Rollback (`UpdateRollbackService.AuditStartup`).** Runs before the main window is
   created. Process creation alone is NOT success — startup health is confirmed only after
   the window renders, settings load and no fatal error occurred (`ConfirmStartupHealth`;
   the `.abrollback` backup is deleted only then). A stale `Installed` record (never
   confirmed) triggers backup restore + relaunch of the previous version with a user
   notice; `RollbackCount >= 2` stops automatic rollback loops; a stale `Pending` record
   is cleaned. Every audit path never blocks startup.
5. **Settings (`UpdateSettings`).** Thin facade over the existing portable `AppSettings`
   (no second persistence mechanism): check-on-startup, frequency (Every launch / 24 h /
   7 d / 30 d), last successful check (UTC), skipped version, remind-later, latest known
   version.

Tests T35–T44 exercise every stage with an injected fake HTTP handler and in-memory
disposable RSA keys (no network, no production keys).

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
- **D-010** Application update system (v1.2.0, user authorization 2026-12-16): signed
  manifest checks (signature verified before any field is trusted; fail closed), portable
  elevation-free self-update via the same exe relaunched with `--ab-update-helper`
  (parent-process guard), `.abrollback` backup + startup health audit + rollback loop
  guard, anonymous checks (nothing beyond the HTTPS GET is ever transmitted), settings
  facade over the existing portable settings. See the Update pipeline section above and
  UPDATE-SYSTEM.md.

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