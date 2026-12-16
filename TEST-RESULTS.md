# TEST-RESULTS.md — AB Disk Analyzer

## Functional test suite (dependency-free console harness)

- **Run date:** 2026-12-16 (UTC) — final v1.1.0 release confirmation (incl. folder
  deletion in the Directory Explorer tab, user authorization 2026-12-16)
- **Command:** `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`
- **Result:** **Passed: 37 — Failed: 0 — Skipped: 0 — Elapsed: 4.9 s**
- **Stability:** consistent across repeated runs during the v1.1.0 bring-up; T01–T24
  additionally verified stable across three consecutive runs during the v1.0.0 bring-up
- **Runtime:** .NET 8.0.34, 64-bit, Windows 11 Pro (10.0.26300), x64
- **Test data:** all fixtures created under the harness's dedicated test directory; no
  user data touched; no full-computer scans performed during development. Deletion tests
  (T25–T32, T33a folder tests) create and destroy disposable files/folders inside that
  dedicated directory only — never personal/production files, system paths or network
  shares.

| ID | Test | Result |
|----|------|--------|
| T01 | Recursive size aggregation (logical sizes, tree sub-node totals) | PASS |
| T02 | File and folder counts (result + per-node FolderCount/FileCount) | PASS |
| T03 | Empty directories | PASS |
| T04 | Zero-byte files | PASS |
| T05 | Large file (64 MiB) size accuracy | PASS |
| T06 | Unicode paths and file names | PASS |
| T07 | Long paths (>260 chars) | PASS |
| T08 | Access-denied directory reported, scan continues | PASS |
| T09 | Junction skipped by default, followed when enabled | PASS |
| T10 | Hard-link recognition and duplicate grouping | PASS |
| T11 | Sparse file flagged, allocated size queried | PASS |
| T12a | Pre-cancelled token yields Cancelled result, 0 files | PASS |
| T12b | Mid-scan cancellation graceful; engine reusable afterwards | PASS |
| T12c | Pause then Stop terminates gracefully; engine reusable | PASS |
| T13 | Duplicate groups by size, content and threshold | PASS |
| T14 | Directory and extension exclusions | PASS |
| T15 | Hidden and system attribute filtering | PASS |
| T16 | Snapshot save/load round-trip and format guards (.abscan) | PASS |
| T17 | Snapshot comparison states | PASS |
| T18 | CSV export: BOM, formula guard, quoting | PASS |
| T19 | HTML export: entity encoding, self-contained | PASS |
| T20 | JSON export: parseable structure | PASS |
| T21 | Portable settings: round-trip, read-only fallback, recents | PASS |
| T22 | CLI headless mode: exit codes, snapshot, export | PASS |
| T23 | Size formatting | PASS |
| T24 | AnalysisService: categorize, group-by-type, group-by-age, top files | PASS |
| T25 | Read-Only Mode blocks deletion at the service layer (ReadOnlyModeException) | PASS |
| T26 | Permanent deletion of single and multiple files | PASS |
| T27 | Recycle Bin deletion moves files to the Recycle Bin | PASS |
| T28 | Mixed batch: stale, folder, changed, locked and read-only files handled | PASS |
| T29 | Cancellation stops the batch; remainder marked skipped | PASS |
| T30 | Duplicate paths within one request are de-duplicated | PASS |
| T31 | Network (UNC / mapped drive) path classification | PASS |
| T32 | Scan-result aggregation updated in place after removal (no rescan) | PASS |
| T33 | Squarified treemap layout never yields negative dimensions (4000 adversarial datasets) | PASS |
| T33a | Folder deletion: permanent, recycle bin, root/junction refusal, stale identity | PASS |
| T34 | Scan-result updater: folder removal detaches nodes, fixes aggregates, collapses nested selections | PASS |

Note: T28 was extended during the folder-deletion work (2026-12-16) to include a real
folder in the mixed batch (recycled via SHFileOperationW, contents verified gone); the
folder-specific coverage is T33a (service layer: permanent recursive removal, Recycle Bin
via SHQueryRecycleBinW count delta, drive-root refusal, junction refusal with target
untouched, stale folder identity skipped) and T34 (ScanResultUpdater: node detachment,
aggregate deltas, nested-selection collapse, scan-root guard).

## Root causes found and fixed during test bring-up (2026-12-15)

1. **Scan driver dropped enqueued directories.** `Parallel.ForEach` over a
   `ConcurrentQueue<T>` consumes the queue's enumerator, which terminates permanently once
   it observes an empty tail — every directory enqueued by the loop body itself was silently
   dropped (proved deterministically: 5/5 trials processed 1 of 4 items). Replaced with N
   worker tasks pulling via `TryDequeue` + an `inFlight` completion counter. Fixed 8 failing
   tests and cut suite runtime from ~123 s to ~4.7 s.
2. **`System.Text.Json` rejects `double.NaN` by default.** `AppSettings.WindowLeft/Top`
   default to NaN, so `SettingsService.Save()` threw and its catch-all swallowed it — the
   settings file was never written (T21). Fixed with `JsonNumberHandling.AllowNamedFloatingPointLiterals`.
3. **Duplicate `DirectoryNode` instances.** `TryRegisterChild` created its own node for the
   tree while aggregation updated a different instance, so tree nodes showed FolderCount 0.
   Fixed: engine owns the canonical instance and registers it.
4. **Test-data bug (T14):** file was *named* `tmp.txt` (extension `.txt`) instead of having
   extension `.tmp`. Engine behaviour was correct; test data fixed.
5. **Test-data bug (T15):** Hidden attribute never applied to the hidden test directory.
   Fixed in test.
6. **TwoWay binding on read-only `DuplicatesViewModel.Progress` (user-reported launch
   failure).** WPF's built-in `ProgressBar.Value` DP is registered with
   `BindsTwoWayByDefault`, so the Duplicate Files tab binding threw
   "A TwoWay or OneWayToSource binding cannot work on the read-only property 'Progress'"
   and the app refused to start. `Duplicates.Progress` is engine-owned (private setter),
   so the binding in `MainWindow.xaml` now declares `Mode=OneWay` explicitly. All other
   `Value` bindings audited: custom `PercentBar.Value` DP is OneWay-by-default (safe),
   `DrivePickerWindow` already used `Mode=OneWay`.

## Root causes found and fixed during the v1.1.0 bring-up (2026-12-15/16)

Application bugs:

7. **Dual MainViewModel instances.** App.xaml.cs created VM instance A (bound via object
   initializer) while the MainWindow constructor created a second instance B; commands
   and state were split across the two. Fixed: MainWindow resolves the VM from its
   DataContext, so exactly one instance exists.
8. **Stale progress overwrote the completion status.** The scan progress reporter kept
   writing StatusText after completion, clobbering "Scan completed" — fixed with a
   `_scanDone` guard.
9. **UpdateTotalSize early-return.** An early-return guard in the aggregation path
   prevented totals from updating after in-place removal; the guard was removed.
10. **Uncompressed single-file bundle crashes at startup.** The manual publish command
    (no profile) produced a ~137 MB uncompressed single-file exe that threw
    System.DllNotFoundException (WPF HwndSubclass) on startup. The publish profile
    (`EnableCompressionInSingleFile` + `IncludeNativeLibrariesForSelfExtract`) produces
    the working ~66 MB exe. CLAUDE.md now mandates `-p:PublishProfile=win-x64`.

Verification-harness / environment findings (Windows 11 Pro 10.0.26300, this machine):

11. **UIA ShowDialog nesting.** Windows opened with `ShowDialog()` (Settings,
    confirmation, results) appear in the UIA tree nested UNDER the owner window's
    element — not as children of the desktop root. `root.FindAll(Children)` never sees
    them; search the whole desktop tree for Window-typed elements filtered by ProcessId.
12. **Posted-key channels.** PostMessage WM_KEYDOWN/UP (0x100/0x101) reaches the app
    only when keyboard focus is inside the target control (DataGrid `SetFocus()` first).
    Posted WM_SYSKEYDOWN/UP (0x104/0x105) for VK_DELETE surfaces in WPF as
    `e.Key == Key.System` + `e.SystemKey == Key.Delete` — the Shift+Del permanent-delete
    channel. Posted plain VK_SHIFT modifier messages do NOT register (the keyboard state
    table is fed by the real input pipeline, not posted messages).
13. **Input injection blocked.** `mouse_event`/`keybd_event` injection never reached the
    app (suspect AV anti-injection — Aura) and posted mouse messages were ignored, so
    right-click context menus could not be opened by the harness. The Del/Shift+Del key
    paths exercise the same `RequestDeletion` chain; menu construction is covered by code
    review plus T25–T32 at the service layer.
14. **UIA transient zombies.** Immediately after a window closes, its elements can
    briefly remain in the tree (the Settings description text also contains the phrase
    "Read-Only Mode"), which made one-shot queries false-positive. Fix: poll with a
    timeout and/or filter matches by ancestor window.
15. **PowerShell 5.1 traps.** `$pid` is a read-only automatic variable; `.ps1` files
    must be ASCII-only; `SelectionItem.Select()` has replace semantics — the harness can
    only drive single-row selection, so multi-file deletion batches are covered by
    T26/T30 at the service layer instead.
16. **Timing facts.** Cold start ~19 s; the app rewrites the portable settings file
    mid-run (window position NaN); the Deletion results window title carries an em-dash
    suffix (prefix matching required).
17. **Stale hardcoded product version.** Literal "1.0.0" strings in `CliRunner`
    (console banner, usage, export AppVersion), `ExportService` (default + HTML footer)
    and `SnapshotService` (snapshot AppVersion) silently survived the version bump —
    T20's assertion caught it the moment the app-side strings were corrected. Fixed with
    `Utilities\AppInfo.cs`: one source of truth that reads the csproj `<Version>` via
    `AssemblyInformationalVersionAttribute`; `app.manifest` identity bumped to 1.1.0.0;
    T20 now asserts against `AppInfo.Version` instead of a literal.

## Treemap crash fix — "Width and Height must be non-negative." (2026-12-16)

**User-reported bug (intermittent, hard to reproduce):** after scanning and drilling down
through the treemap, the app showed ~20 error dialogs reading "Width and Height must be
non-negative." and then force-closed.

**Root cause.** `TreemapControl.Layout()` ran the squarified strip-shrink in raw doubles. In
exact arithmetic the strips tile the source rect perfectly (the final shrunk dimension is exactly
0), but accumulated double rounding can make a strip thickness overshoot the remaining dimension by
~1 ulp, so `rect.Height - t` / `rect.Width - t` went slightly negative. `new Rect(...)` throws
`ArgumentException` on ANY negative width or height, so a single negative dimension raised the
exception; the WPF dispatcher surfaced one dialog per exception (the ~20-message flood) and the app
terminated. Because the overshoot depends on the exact float values (dataset sizes, viewport, value
count), it fired only for some scans — hence "sometimes, hard to reproduce". A dependency-free replica
of the exact arithmetic (`verify\wpf-probe\Sim.cs`) confirmed it: the OLD arithmetic throws on
**46.69 %–50.02 %** of realistic datasets across 7 shapes (20 000 datasets/shape, seed 12345); worst
negative dimension ~−1.2e−12 (≈1 ulp).

**Fix.** The layout algorithm was extracted into a WPF-free `Controls\SquarifiedTreemap.cs` (`Layout`
returns plain `Box` structs carrying the source index). Each shrunk dimension is clamped to ≥ 0
(`Math.Max(0.0, …)`) and the loop stops as soon as the rect degenerates, so a negative width/height can
never reach a caller. `TreemapControl.Layout()` delegates to it and maps boxes back to items via
`SourceIndex`; source-order summation is preserved (float addition is non-associative).

**Verification (all real runs, this machine).**
- **Unit regression T33** (`tests\…\TestsTreemap.cs`): 4000 adversarial datasets (seed 20261216,
  6 shapes, viewports 2×2..1280×800) — zero negative dimensions/positions, every positive value laid
  out (0 dropped datasets), box area conserves the viewport to < 1.0 px². Suite now **35/35**.
- **Simulation OLD vs FIXED** (`verify\wpf-probe`, 20 000 datasets/shape, seed 12345): OLD throws
  46.69 %–50.02 % per shape; **FIXED throws 0 on every shape**.
- **End-to-end treemap smoke test** (`verify\treemap-smoke.ps1`): built a 40-subdir / 1 096-file /
  190.3 MiB fixture, launched the published exe, selected the fixture root, scanned to completion,
  switched to the Treemap tab, confirmed the app stayed alive, the diagnostic log had **0** exception /
  "Width and Height" lines, and captured a screenshot showing the treemap cells rendered and the status
  bar "Scan completed … Errors: 0". **9/9 checks PASS.**
- **UIA functional pass** re-run against the fixed exe: **42/42 PASS**, app alive throughout, log empty.

## Portable executable verification — v1.0.0 (historical; artifacts superseded by 1.1.0)

Run 2026-12-16 against the v1.0.0 `Release\ABDiskAnalyzer.exe` (self-contained,
single-file, win-x64, 66,040,613 bytes; SHA-256
`51BDE93B501551A7D4A4C90F9DB44873165406C75B09C32C111D5D3BDCB3B1DB`, zipped as
`ABDiskAnalyzer-1.0.0-win-x64.zip`, 60,464,090 bytes, zip SHA-256
`F6F121614A003C598CEE8B5D2551550FC8FA6F71C8C5A94587B39165EA8619EE` — v1.0.0
artifacts have since been deleted from `Release\`; hashes recorded here for the record):

- **Headless CLI scan** of a dedicated fixture (`tests\PortableFixture`, 4 files / 6,500
  bytes): reported Files 4, Folders 2, Logical 6.3 KiB, Errors 0; wrote
  `verify-report.csv` (correct header/summary rows) and `verify.abscan` (333 bytes). PASS
- **Read-only execution directory**: exe run with its directory marked ReadOnly still
  completed the scan correctly (settings fell back to in-memory per D-005; no crash). PASS
- **GUI smoke test**: window realised with title "AB Disk Analyzer 1.0.0 — ABServers",
  process responding (243–250 MB working set), stopped by PID; no residual processes; no
  Application event-log errors attributable to the run. PASS
- **Full tab click-through (UI Automation)**: all 9 tabs selected in sequence
  (Directory Explorer → Scan Errors) including the Duplicate Files tab that previously
  triggered the binding failure; app stayed alive and responsive throughout, no error
  dialog windows appeared. PASS

## Dark-theme menu legibility fix (2026-12-16, later build — current release artifacts)

**User-reported:** in the dark theme, right-click menus and button pop-up menus ("Recent ▾")
were hard to read.

**Root cause.** The app's implicit `ContextMenu` style in `Resources\Branding\Controls.xaml`
set properties (Background/Foreground/BorderBrush) but no `Template`, so WPF still applied the
*framework default* ContextMenu template, which paints system-color chrome over the popup: a
28×83 opaque `#F1F1F1` light band plus 1×83 `#FFE2E3E3`/`#FFFFFFFF` hairlines — an opaque light
column down the popup's left edge that covered the first characters of every item (white-on-white
→ invisible) and glared in the dark theme. The app's own MenuItem styles did reach popup content
(proved with a temporary in-app visual-tree dump, since removed): MenuItem bg/fg from our style
were present, but the framework Rectangles painted on top.

**Fix.** The app's ContextMenu style now supplies its own `ControlTemplate` (Brush.SurfaceElevated
Border + Brush.Border wrapping a ScrollViewer/ItemsPresenter) — popups are fully theme-driven, no
system-color chrome in either theme. Additionally the MenuItem input-gesture hints ("Del"/
"Shift+Del") moved from Brush.TextMuted to Brush.TextSecondary (contrast on dark SurfaceElevated
~2.6:1 → ~4.9:1, meeting WCAG AA for normal text) and are forced to Brush.OnAccent when the item
is highlighted, so hints stay legible on the blue hover background.

**Verification (all real runs, this machine).**
- Visual probe `verify\menu-visual.ps1` (full virtual-screen capture, 4× nearest-neighbour zoom
  crop): dark popup renders as #263449 with high-contrast white items ("E:\", "C:\", separator,
  "Clear recent locations") — the #F1F1F1 band is gone; light-theme regression check clean (light
  popup, dark legible text). Right-click menus could not be opened by automation (mouse injection
  is blocked in this environment, see finding #13), but they use the same implicit ContextMenu/
  MenuItem styles proven here via the Recent button menu.
- Functional test suite: 35/35 (see top of file).
- Released single-file exe smoke test: window "AB Disk Analyzer 1.1.0 — ABServers" realised
  (~15.5 s to first window, including single-file self-extraction and AV scan); process stopped
  by PID; no residual processes.
- The 42/42 UIA deletion checks in the next section were run against the previous 1.1.0 build;
  this build differs from it only in the ContextMenu/MenuItem resource dictionaries and the
  removed temporary diagnostic, which do not touch the deletion pipeline.
- New release artifacts (these supersede the hashes recorded in the next section):
  ABDiskAnalyzer.exe 66,057,526 bytes, SHA-256
  `E026671FFE58AA308F233AFEB7CF3A1D96671AAB865A4DA94173C932007E6BCE`;
  ABDiskAnalyzer-1.1.0-win-x64.zip 60,480,820 bytes, SHA-256
  `BAD0C2C2CEE0FB9AFE6EE066D0A8D7DD9AEAD11083D614606138D72FB193DD4B` (contains
  ABDiskAnalyzer.exe 66,057,526 → 60,480,686 compressed).

## Folder deletion in Directory Explorer — release verification (2026-12-16, later build — superseded)

Feature: right-click context menu + Del / Shift+Del on selected folders in the Directory
Explorer tab (user authorization 2026-12-16). Guardrails: drive/share roots, reparse
points and the scanned root always refused; Read-Only Mode blocks at UI and service layer.

- **Unit suite:** **Passed: 37 — Failed: 0 — Skipped: 0 — Elapsed: 4.9 s** (T33a folder
  deletion, T34 scan-result updater, T28 extended with a real folder; see table above).
- **UI Automation functional pass** (`verify\uiA-verify.ps1`) against the new published
  exe: **42/42 PASS** (same coverage as the section below: Read-Only blocking, themed
  confirmation, cancellation, real recycle-bin deletion with in-place refresh, Shift+Del
  permanent confirmation). File-only batches keep the original wording/titles, so the
  folder-aware changes are wording-only for this path.
- **Headless CLI of the new exe:** exit code 0; fixture scan reported Files 5, Folders 0,
  Logical 6.2 MiB, Errors 0; wrote `verify\cli-newreport.csv` and
  `verify\cli-newscan.abscan` (292 bytes). PASS
- **Release artifacts (these supersede all hashes recorded elsewhere in this file):**
  ABDiskAnalyzer.exe 66,061,863 bytes, SHA-256
  `4897E1ED83574F225DD6C0A5A1356DC8A6453219542AD8611AA7B86179141033`;
  ABDiskAnalyzer-1.1.0-win-x64.zip 60,485,019 bytes, SHA-256
  `F0B49FA8E547B72691795E3B2E12914A5D44111F9EEB65362E06027CC32777AF`.
  The 42/42 UIA run above was performed against this exact build.
- Not re-driven through automation: the Directory Explorer grid Del / Shift+Del and
  right-click menu paths (mouse injection blocked, see finding #13). They invoke the same
  `RequestDeletion` chain verified via the Largest Files grid; folder handling itself is
  covered by T33a/T34 at the service layer.

## Dark-theme PercentBar track legibility (2026-12-16, later build — superseded)

**User-reported:** in the dark theme, the unused (track) area of the visual bars in the
Directory Explorer "% of parent" / "% of total" columns was the same colour as some row
backgrounds, so the bars blended into the grid.

**Root cause.** `Brush.Track` (#26334A) was within 1/255 of `Brush.SurfaceElevated`
(#263449), the DataGrid `AlternatingRowBackground` — the two were indistinguishable, and
only marginally lighter than the base row background (#1E293B).

**Fix.** `Brush.Track` darkened to #131C2C in DarkTheme.xaml (a recessed groove, darker
than every row background: base #1E293B, alternating #263449, hover #2C3A52, selection
#1D4ED8). One resource key feeds PercentBar (all grid columns), ProgressBar and the
deletion progress window, so all three benefit consistently. Light theme untouched
(track #E2E8F0 vs rows #F8FAFC was already distinguishable).

**Verification (real run, this machine).** `verify\track-visual.ps1` launches the shipped
exe, scans a 6-subdir fixture (64/32/16/8/4/1 MiB), selects the Directory Explorer tab and
captures `verify\track-run\explorer-dark.png`. Pixel-sampled from that screenshot: row
backgrounds #1E293B / #263449, bar track #131C2C, fill #3B82F6 — the groove is now
clearly distinguishable from both row shades (see screenshot). Diagnostic log: 0 error
lines. Unit suite unaffected (resource-only change): 37/37.

**Release artifacts (these supersede all hashes recorded elsewhere in this file):**
ABDiskAnalyzer.exe 66,061,873 bytes, SHA-256
`8DF563256948FBAEE4C5F21F21343997799F4AEDA774E3BA75FD2368A932133C`;
ABDiskAnalyzer-1.1.0-win-x64.zip 60,485,118 bytes, SHA-256
`06547247CE8FB567E4DF0310950CC692F5FA0C7A5023F1C874FC610B036142C8`.

Note: the 42/42 UIA pass recorded above was run against the immediately preceding build
(which differs only in this one resource colour); the track-visual probe exercised the new
exe end-to-end (launch, scan, tab selection, 0 log errors).

## Percent-bar column padding (2026-12-16, later build — superseded)

**User-reported:** the visual bars in the Directory Explorer "% of parent" / "% of total"
columns spanned the entire column width, touching the column boundaries; a small amount of
padding between the column and the bar edges was requested.

**Root cause / fix.** `PercentBar.OnRender` drew the track and fill across the full control
width (`Rect(0, 0, w, h)`), and the default `DataGridCell` template does not apply the
style's `Padding`, so the bar filled the cell edge to edge. The control now insets track and
fill by 4 DIU horizontally per side, with the fill kept proportional to the inset width.
This is a single control-level change, so every PercentBar usage (Directory Explorer, File
Types, File Age, Duplicate Files grids, drive picker, volume header bar) gains the same
consistent padding in both themes; no XAML or theme files changed.

**Verification (real runs, this machine).**
- Pixel A/B against the same probe flow (`verify\track-visual.ps1`, now with TVA_EXE /
  TVA_RUNDIR overrides): the previous release exe rendered the 100 % fill spanning
  x 416..539 (touching the column separators); the new exe renders it 420..535 — exactly
  the 4 px inset per side. Zoomed crop: `verify\track-run\crop-bars.png`.
- Unit suite: **Passed: 37 — Failed: 0 — Skipped: 0 — Elapsed: 5.2 s**.
- track-visual probe against the new published exe: scan completed, Directory Explorer tab
  selected, diagnostic log 0 error lines.

**Release artifacts (these supersede all hashes recorded elsewhere in this file):**
ABDiskAnalyzer.exe 66,061,938 bytes, SHA-256
`0D156E3FFF6C99F173E7670DF7448C34939B6A212CB4DE6053CD96B60D3CF832`;
ABDiskAnalyzer-1.1.0-win-x64.zip 60,485,172 bytes, SHA-256
`82EE29FEE7C34DDCA47687983784FAB604229EA9296C171695B8BC49EFB9D807`.

## Dark-theme checkbox legibility + spelling (2026-12-16, later build — superseded)

**User-reported:** in the dark theme, on the Duplicate Files tab the labels "Verify candidates
byte-by-byte (slower, exact)" and "Recognise hard links" were black-on-dark (illegible); spelling
"Recognise" also corrected to "Recognize".

**Root cause.** A CheckBox's content sits directly on the window background — there is no themed
chrome behind it. Controls.xaml had no implicit CheckBox style, so Foreground fell back to the
WPF framework default (black), invisible on the dark AppBackground (#0F172A). ComboBox/ListBox
were unaffected (they draw their own light chrome), which is why only the two Duplicate Files
checkboxes showed the problem on that tab; the Settings window's seven checkboxes had the same
latent defect in the dark theme.

**Fix.** One implicit `CheckBox` style added to `Resources\Branding\Controls.xaml` (FontFamily /
FontSize 13 / Foreground `DynamicResource Brush.TextPrimary` / hand cursor; the box glyph keeps the
framework template). Because Controls.xaml is merged at application level, every checkbox in both
themes inherits it — including the Settings window. MainWindow.xaml label corrected to
"Recognize hard links".

**Verification (real runs, this machine).**
- Visual probe (`verify\track-visual.ps1` with `TVA_TAB="Duplicate Files*"`): screenshot
  `verify\dup-run\explorer-dark.png` shows both labels in the light Brush.TextPrimary foreground on
  the dark background, spelling "Recognize hard links"; diagnostic log 0 error lines.
- Unit suite: **Passed: 37 — Failed: 0 — Skipped: 0**.

**Release artifacts (these supersede all hashes recorded elsewhere in this file):**
ABDiskAnalyzer.exe 66,062,000 bytes, SHA-256
`E5134338D733827812FEDA95510FB346F18125EC10B53B1B6D2973D17B56FAF7`;
ABDiskAnalyzer-1.1.0-win-x64.zip 60,485,191 bytes, SHA-256
`7F5E208E10EC97D0B84CB8F4A1B3EA15258157056FFC7FD0339BD55F7BB895EF` (verified by extraction:
the zipped exe's SHA-256 matches the standalone exe).

## Toolbar location-picker drop-down (2026-12-16, later build — superseded)

**User request:** nest the "Select Drive", "Select Folder" and "UNC Path" toolbar buttons
into one drop-down menu to keep the interface cleaner.

**Change.** The three toolbar buttons were replaced by a single "Select ▾" button whose
drop-down (same themed ContextMenu style as the Recent menu) offers the three entries; each
menu item invokes exactly the command the former button used (`SelectDriveCommand`,
`SelectFolderCommand`, `EnterUncCommand`). Toolbar-only change; no engine, service or
deletion-pipeline change.

**Verification (real runs, this machine).**
- New probe `verify\dropdown-visual.ps1` against the published exe: UIA Invoke on the
  drop-down opens a menu with exactly the three items [Select Drive | Select Folder |
  UNC Path…]; invoking "Select Drive" opens the drive picker window (proves the menu item
  fires the former command); diagnostic log 0 error lines. Evidence:
  `verify\dropdown-run\toolbar.png` + `menu.png`.
- Unit suite: **Passed: 37 — Failed: 0 — Skipped: 0 — Elapsed: 4.9 s**.
- The 42/42 UIA deletion pass and headless CLI runs were not re-driven against this build;
  the change touches only the toolbar XAML/code-behind, not the deletion pipeline the UIA
  pass covers.

**Release artifacts (these supersede all hashes recorded elsewhere in this file):**
ABDiskAnalyzer.exe 66,062,150 bytes, SHA-256
`22E04B7C6237515225C493805A1F6CB052B11A6E9B18B596041585823DAF03C3`;
ABDiskAnalyzer-1.1.0-win-x64.zip 60,485,290 bytes, SHA-256
`6AC0E419D1DB16D71ED96151676B0CE40FC2B75EE7B3DF69F32696770691B057` (verified by
extraction: the zipped exe's SHA-256 matches the standalone exe).

## Treemap block geometry fix — transposed strip axes (2026-12-16, later build — superseded)

**User report:** the Treemap tab's blocks rendered outside the application boundary and did
not scale with the window size.

**Root cause.** `SquarifiedTreemap.Layout` transposed each strip's advancing axis: the
horizontal-strip branch placed cells at `(rx, pos)` — `pos` advancing along Y instead of X —
and the vertical branch the mirror-image mistake (`(pos, ry, t, …)`). A transposition
conserves area, so T33's non-negative-dimension and area-conservation invariants passed;
but the union of cells was not the source rectangle (its extent was max-cell-length along
one axis and stacked strip thickness along the other), independent of the control's size.
On screen: blocks clipped at the panel edge ("outside the boundary"), dead space on the
opposite edge, and a block shape that never followed resizes.

**Fix.** Horizontal strips now advance cells along X from `rx` (y=ry, height t); vertical
strips advance along Y from `ry` (x=rx, width t); the `pos` initialisation was flipped to
match. The cell union now tiles the control rect exactly at any size.

**Verification (real runs, this machine).**
- Scratch repro of the pure algorithm (`verify\scratch-tm`, deleted after diagnosis):
  before the fix, `Layout` returned extent 520.7×886 for a 716×191.7 rect and
  988.8×1737.9 for 1236×520.9; after the fix both extents equal the input rect exactly
  (716×191.7 / 1236×520.9) with contiguous cells.
- T33 strengthened: per-box containment in the source rect plus union-extent == w×h
  (relative deviation < 1e-9) over the same 4000 adversarial datasets; suite **37/37**.
- Visual probe `verify\treemap-visual.ps1` against the published exe (seeded 760×520 →
  MoveWindow 1280×800 → 520×380 → full-screen capture). Before the fix, blocks covered
  only ~525 px of the treemap area at 760×520 with the right side dead, and the box union
  did not match the control rect at any size. After the fix, blocks tile the full treemap
  area at both sizes and scale with the window; nothing drawn outside the window in the
  full-screen capture; diagnostic log 0 error lines. Evidence:
  `verify\treemap-run\treemap-760x520.png`, `treemap-1280x800.png`,
  `treemap-520x380.png`, `treemap-fullscreen.png`. (At a 520×380 window the treemap area
  legitimately collapses to 0 height — no space remains after the fixed chrome; nothing is
  drawn and nothing overflows.)
- The 42/42 UIA deletion pass and the headless-CLI run were not re-driven against this
  build; the change is confined to `Controls\SquarifiedTreemap.cs` layout arithmetic and
  the test, not the deletion pipeline they cover.

**Release artifacts (these supersede all hashes recorded elsewhere in this file):**
ABDiskAnalyzer.exe 66,062,111 bytes, SHA-256
`B3A9FB6E7D6F9DE28B67AB7207A3B585E79F466B67CC51E9DDD12DC5E55A5D30`;
ABDiskAnalyzer-1.1.0-win-x64.zip 60,485,277 bytes, SHA-256
`413D517F242933723FCA230EDDCACC1D86EBB8A781711F82EFE2EAC12A45C2A7` (verified by
extraction: the zipped exe's SHA-256 matches the standalone exe).

## Settings label spelling — "Treemap colour mode" → "Treemap color mode" (2026-12-16, CURRENT artifacts)

**User request:** correct the spelling of the Settings label "Treemap colour mode" to
"Treemap color mode".

**Change:** `src\ABDiskAnalyzer\Views\SettingsWindow.xaml` line 49 — display text only;
no binding, settings key, or behaviour change. The adjacent Settings checkbox
"Alternating row colours in grids" also uses the British spelling but was NOT part of the
request and was left unchanged.

**Verification (real runs, this machine).**
- Build: 0 warnings, 0 errors. Unit suite: **37/37** (text-only change; no test asserts
  this label).
- UIA probe `verify\settings-labels.ps1` against the published exe (scratch run dir,
  seeded settings without a Theme key): Settings window opens, the label reads exactly
  "Treemap color mode"; the only remaining "colour" string in the window is the
  unrequested "Alternating row colours in grids" checkbox.
- The 42/42 UIA deletion pass and the headless-CLI run were not re-driven against this
  build; the change is one XAML display string, not the deletion pipeline or CLI they cover.

**Release artifacts (these supersede all hashes recorded elsewhere in this file):**
ABDiskAnalyzer.exe 66,062,134 bytes, SHA-256
`5F603071B73563AAF93D8E081EA72C07F4B8D4962E028BFEF684C2131632E8FB`;
ABDiskAnalyzer-1.1.0-win-x64.zip 60,485,354 bytes, SHA-256
`6FCF7147768E5F3C3E828CCABE070509C8D75DD834FC1BE8B9910254366EDEED` (verified by
extraction: the zipped exe's SHA-256 matches the standalone exe).

## Portable executable verification — v1.1.0 (release artifacts, hashes superseded above)

Run 2026-12-16 against `Release\ABDiskAnalyzer.exe` (self-contained, single-file,
win-x64 via `-p:PublishProfile=win-x64`, 66,057,414 bytes; SHA-256
`88D68F164CA8F033AFC32BD2D00F614B3F732C6052C55F1C575A8C27BB271DFA`; zipped as
`ABDiskAnalyzer-1.1.0-win-x64.zip`, 60,480,731 bytes, zip SHA-256
`3C4D4EE83BBF6A405C9EF0C1EF526D581CD3277A813C98A5CE2440A7DF2071CE`, containing
ABDiskAnalyzer.exe 66,057,414 → 60,480,597 compressed). This build carries the treemap
crash fix documented above and supersedes the earlier 1.1.0 build (exe SHA-256
`B0FDD15EC92BD8AB888E8CFED2DDE08CDFDEE65DD6085260F83210179BB6A06D`):

- **UI Automation functional pass** (`verify\uiA-verify.ps1`): **42/42 PASS**,
  reproduced across consecutive full runs (re-confirmed after the version-string fix,
  root cause #17). Coverage: main window title "AB Disk Analyzer 1.1.0 — ABServers";
  Read-Only badge shown while Read-Only Mode is ON; Del key BLOCKED while Read-Only
  Mode is ON (nothing removed, 6 fixture files remain); Settings round-trip toggling
  Read-Only Mode off (badge disappears); Del opens the themed Recycle Bin confirmation
  with the standard question, count + logical-total summary, Cancel holding initial
  focus, Escape cancels and removes nothing; an actual deletion runs to completion
  (results window reports the recycled count, exactly one file removed from disk,
  grid refreshed in place 6 → 5 rows with no rescan, status bar reports the outcome);
  Shift+Del opens the permanent-deletion confirmation carrying the irrecoverable
  warning, Escape cancels and removes nothing; app stayed alive and responsive
  throughout; only the harness's own process was stopped.
- **Headless CLI of the published exe**: exit code 0; console banner "AB Disk Analyzer
  1.1.0 — headless scan"; fixture scan reported Files 5, Folders 0, Logical 6.2 MiB,
  Errors 0; wrote `verify\cli-110-report.csv` (correct header/summary rows) and
  `verify\cli-110.abscan` (292 bytes, magic "ABSNAP1"); stderr empty. PASS
- **Unit suite against the same sources**: 35/35 (see top of file), including the
  deletion tests T25–T32, the treemap regression T33, and T20 now asserting the version
  via `AppInfo.Version`.
- **Read-only execution directory (D-005 fallback)**: verified at unit level by T21 in
  this build; the directory-level check was performed on the v1.0.0 build (the settings
  fallback code path is unchanged apart from the added ReadOnlyMode flag).

## Not performed (honest status)

- **Windows Server OS compatibility** — not tested; no claims made.
- **Real FSLogix container environment** — the FsLogixAnalyzer service logic exists and its
  unit-level behaviour is covered by T24; no live FSLogix profile was available.
- **Network share (UNC) performance benchmarks** — no benchmarks claimed; UNC correctness is
  covered only insofar as the harness exercises local paths.
- **Visual rendering quality of every view** — all 9 tabs were selected via UI Automation
  without errors (see above), but no pixel-level/visual inspection of each view was done.
- **Live network-share deletion** — T31 verifies UNC/mapped-drive path classification and
  the service-layer refusal of Recycle-Bin disposition for network paths at unit level;
  no real UNC share deletion was exercised (no test share available). The app stores no
  credentials and performs no permission bypass.
- **UI multi-selection batches via injection** — UIA `SelectionItem.Select()` has
  replace semantics in this environment, so Ctrl/Shift multi-row selection could not be
  driven end-to-end through the UI; multi-file batch handling is covered by T26/T30 at
  the service layer, and the single-row Del / Shift+Del UI paths are covered by UIA
  checks 30–42.
- **Right-click context menus opened by automation** — mouse input injection is blocked
  in this environment (suspected AV anti-injection), so the menus themselves could not
  be opened programmatically; they invoke the same `RequestDeletion` chain as the
  verified Del/Shift+Del key paths, and menu construction is covered by code review +
  T25–T34.
- **Live folder-deletion UI walk-through** — folder deletion is covered at the service
  layer by T33a/T34 and T28; the Directory Explorer right-click menu and Del/Shift+Del
  keys could not be driven through UI Automation in this environment (mouse injection is
  blocked, see finding #13; the Del key path on the Directory Explorer grid uses the same
  `RequestDeletion` chain as the verified Largest Files path).
- **"Administrative Analysis" view** — no such view exists in the application; deletion
  availability follows wherever individual files are actually displayed.
- **Digital signing / distribution** — none performed; the release is local only and was
  never uploaded anywhere.