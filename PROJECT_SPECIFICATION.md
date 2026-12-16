# AB Disk Analyzer — Complete Project Specification (saved copy)

This file is the authoritative saved specification for the project, captured at
session start (2026-12-15). If conversation context is lost, read this file plus
CLAUDE.md and PROGRESS.md before continuing. Do not restart the project from
scratch.

## 1. Project information
- Name: AB Disk Analyzer; Publisher: ABServers; Website: https://abservers.com
- Version 1.0.0; Executable ABDiskAnalyzer.exe; Windows x64; Freeware; portable standalone exe.
- Comparable to TreeSize/WizTree but original interface, original branding, independently written source. No proprietary assets copied.

## 2. Technology
C#, .NET 8, WPF, MVVM, async + CancellationToken, native Windows APIs where
appropriate, XAML resource dictionaries, VS-compatible solution, x64. Prefer
built-in functionality; external dependencies require approval. No Electron/Python/web.

## 3. Portability
Single distributable exe; self-contained; no installer/runtime/DLLs/registry/services/
scheduled tasks/startup/telemetry/ads/accounts/internet/auto-update/admin.
Runs from local, USB, external, network paths. Optional portable JSON settings
alongside exe; if directory read-only run with in-memory settings and notify.
No AppData persistence by default. Document .NET single-file temp extraction.
Single-file self-contained publish profile; no trimming (WPF risk).

## 4. Branding / design system
Part of ABServers Utilities family. Reusable XAML resource dictionaries for colors,
typography, buttons, icons, navigation, grids, trees, context menus, dialogs,
tooltips, scrollbars, progress, status, dark+light themes. Do not modify ABSystemMonitor.
Dark: bg #0F172A, secondary #111827, panel #1E293B, elevated #263449, border #334155,
text #F8FAFC, text2 #94A3B8, accent #3B82F6, hover #60A5FA, success #22C55E,
warning #F59E0B, critical #EF4444.
Light: bg #F1F5F9, secondary #F8FAFC, panel #FFFFFF, elevated #F8FAFC, border #CBD5E1,
text #0F172A, text2 #475569, accent #2563EB.
App-specific accent: purple #8B5CF6 (used selectively for disk-analysis visuals).
Blue = shared ABServers interaction color.
Typography: Segoe UI Variable w/ Segoe UI fallback; semibold headings; monospace for paths.
Style: professional Windows 11 look, compact/information-dense, subtle rounded corners,
borders, restrained shadows, smooth hover/selection, vector icons (no emoji icons),
no oversized dashboard cards. Support 100/125/150/200% scaling, multi-monitor.
Original app icon: segmented storage disk with ABServers identity; multi-res ICO; embedded.
About dialog: name / Version 1.0.0 / Developed by ABServers / https://abservers.com /
Copyright © 2026 ABServers. Branding assets replaceable.

## 5. Main layout
Toolbar: Select ▾ drop-down (Select Drive / Select Folder / UNC Path nested in one menu,
user request 2026-12-16), Start, Pause, Resume, Stop,
Refresh, Compare Scans, Export, Search, Settings, Theme toggle, About. All functional.
Drive info bar: path, volume name, file system, total/used/available, % used, capacity bar.
Workspace: resizable panels — hierarchical tree, storage details, treemap; hide/expand/resize;
option to maximize tree. Bottom tabs: Directory Explorer, Treemap, Largest Files,
Largest Folders, File Types, File Age, Duplicate Files, Scan Comparison, Scan Errors.
Status bar: current location, files found, folders found, data analyzed, duration, rate,
error count, status. No placeholder buttons.

## 6. Scanning engine
Independent from UI. Async enumeration, bounded parallelism (configurable), efficient
memory, incremental aggregation, responsive cancellation, pause/resume, partial results,
incremental throttled UI updates, progress, large files, long paths, Unicode, 64-bit counters,
millions of files. Avoid per-file UI elements; virtualize. Evaluate FindFirstFileExW/FindNextFileW.
Support NTFS/FAT32/exFAT/ReFS, local/removable/mapped network, UNC, mounted volumes.
No reparse point/junction following by default; prevent loops/cross-volume traversal.
Handle: access denied, locked files, deleted-during-scan, disconnected shares, invalid
paths, corrupt metadata, offline files, cloud placeholders (do not hydrate). Never change
ownership/permissions/attributes. Continue on errors.

## 7. Directory tree
Columns: Name, Allocated, Logical, %Parent, %Total, FileCount, FolderCount, LastModified,
Created, FullPath, Attributes. In-column percentage bars. Default sort: largest first.
Expand/collapse, expand-to-depth, collapse all, auto-expand largest, resizable/reorderable/
hideable columns, multi-select, copy values/paths, search/filter. Units B/KiB/MiB/GiB/TiB/PiB
+ auto; configurable decimals. Logical vs allocated separately (GetCompressedFileSizeW for
compressed/sparse). Hard-link dedup when enabled. Indicate incomplete/estimated data.
Explain scan-vs-volume discrepancies (never fabricate).

## 8. Treemap
Native WPF rendering (DrawingVisual/DrawingContext), squarified layout, proportional rects,
color by file type / by directory, hover highlight, tooltips, click select, double-click zoom,
breadcrumb nav, legend, min rect size, sync with tree selection, efficient for large data.

## 9. Largest files/folders
Top 100/500/1000 files, largest folders, largest files in selected dir, by extension.
Columns: name, path, size, allocated, modified, extension, %total. Min-size filter +
quick filters 100MB/500MB/1GB/5GB/10GB/custom.

## 10. File types
Group by extension + category (Documents, Images, Videos, Audio, Archives, Applications,
System, Databases, VirtualDisks, Logs, Temporary, Other). Columns: ext, count, total,
average, largest file, %total. Bar charts + distribution chart, synchronized selection/filter.

## 11. File age
Buckets: <24h, 1-7d, 7-30d, 30-90d, 90-180d, 180-365d, 1-2y, >2y. Custom ranges.
Use last-modified default; distinguish modified/created/accessed. Never imply old = deletable.

## 12. Duplicates
User-initiated only. Staged: group by size -> exclude unique -> partial hash -> full SHA-256
-> optional byte verify. Configurable min size. Recognize hard links (don't double-count).
Show groups, paths, sizes, copies, recoverable space. Never auto-delete.

## 13. Network shares
\\Server\Share, \\Server\Share\Dept, \\Server\C$. Current user permissions; no credential
storage. UNC entry, recent locations (opt-in), network concurrency setting, network error
reporting, timeouts, graceful disconnect handling, cancel pending work. Don't assume remote
supports NTFS metadata ops.

## 14. Administrative features (optional section)
Filters: VHD/VHDX, VM disks, ISO, large logs, databases, backups, crash dumps, ZIP/archives,
temp files. FSLogix-oriented report view: user selects profile container directory; show
profile dir name, container filename, container size, allocated size, modified, full path,
total usage, configurable age thresholds. Never mount/modify containers. Never claim
orphaned solely by mtime. Generic, publicly distributable; no org-specific names/domains/paths.

## 15. Snapshots & comparison
Portable versioned snapshots (.abscan). Compare two scans: previous/current size, delta,
% change, new/removed dirs, largest increases/decreases. Open snapshots without original
location. Warn snapshots may contain sensitive paths.

## 16. Reporting/exports
CSV, HTML, JSON. Scopes: entire scan, selected dir, largest files, largest folders, file
types, file age, duplicates, comparison, errors, virtual disk analysis. HTML: professional,
ABServers branded, self-contained, printable, offline. Include version, scan date/time,
location, duration, summary, charts, errors/exclusions. Escape HTML; CSV formula-injection guard.

## 17. Context menus
Open in Explorer / select in Explorer, copy path/name/size/row, properties, scan selected
dir, refresh, expand/collapse branch, export selection, exclude from future scans.
v1 is READ-ONLY analysis: no delete/cleanup/permission/ownership/compression/move/registry ops.
Only writes: user-requested settings, reports, logs, snapshots.

## 18. Settings
General (theme, language-ready, startup behavior, remember window position, remember
column layout). Scanning (max concurrency, network concurrency, follow reparse points
[default off], hard link handling, excluded dirs/extensions, include hidden/system).
Display (units, decimals, date format, percentage bars, alternating rows, treemap colors).
Portability/privacy (portable settings, recent locations, diagnostic logging, clear prefs).
Restore defaults.

## 19. CLI
ABDiskAnalyzer.exe --scan "C:\" --export "Report.html" (csv/json), --snapshot "Baseline.abscan",
--help. Headless without UI. Document args + exit codes. Scripts must be able to wait.

## 20. Performance
Fast startup, responsive during scan, low idle CPU, efficient memory, smooth scrolling,
virtualization, graceful cancel, no polling, no leaks. Measure; don't claim untested benchmarks.

## 21. Testing
Tests for: recursive size calc, file/folder counts, empty dirs, zero-byte files, large files,
Unicode paths, long paths, access denied, junction/symlink, hard links, sparse files,
cancellation, duplicates, snapshot load/compare, report generation, portable settings,
CLI, read-only execution dirs. Test data in dedicated test dir. Never auto-scan whole machine.
Build, resolve errors, test published exe, verify no external DLLs. Report pass/fail/not-performed.

## 22. Structure
Models/ ViewModels/ Views/ Controls/ Services/{Scanning,Analysis,Reporting,Snapshots,Settings}/
Infrastructure/ Resources/{Branding,Icons,Themes,Styles}/ Utilities/ Tests/ Documentation/ Publish/.
Separate engine/presentation/business logic; avoid oversized classes.

## 23. Documentation
README.md, CLAUDE.md, PROGRESS.md, CHANGELOG.md, ARCHITECTURE.md, BRANDING.md,
TEST-RESULTS.md, ROADMAP.md. No open-source license without approval.

## 24. Session management
PROGRESS.md before implementation; save spec; update after each component; update before
compaction; record decisions + next task; concise responses; write code to files; phases.

## 25. Phases
1 env/structure/spec/docs/branding/publish profile; 2 scan engine + accuracy tests;
3 main UI + tree + sorting/filtering + drive info + themes/settings;
4 treemap + largest + file types + file age; 5 duplicates + network + admin + FSLogix;
6 snapshots + comparison + exports + CLI; 7 quality/perf review; 8 release build/publish/verify/SHA-256.
Each phase: build, fix, test, update PROGRESS.md, continue unless blocked.

## 26. Release
Release/{ABDiskAnalyzer.exe, README.txt, CHANGELOG.txt, SHA256.txt} +
ABDiskAnalyzer-v1.0.0-win-x64.zip. No dev secrets/test data/source in package.
No signing without certificate. No publishing/uploading.

## 27. Authorization
Create/modify files in project dir, build, test, publish locally. No unrelated projects,
no system-wide installs without approval, no security setting changes, no destructive
changes outside project. Do not stop at prototype; no mock data; document real blockers.

## Addendum — v1.1.0 authorized change (2026-12-15/16): file deletion

§1–§27 above are the preserved v1.0.0 record (§17 states v1 is READ-ONLY with no delete
ops). The user then explicitly authorized and requested file deletion for v1.1.0. This
addendum records that authorized change; everything not listed here keeps its v1.0.0 rule.

Authorized v1.1.0 deletion behavior (all ten requested sections implemented):
1. Right-click context menu: "Delete (to Recycle Bin)" and "Permanently Delete" (red
   accent, vector trash-can icons, Del / Shift+Del shortcuts) wherever individual files
   are displayed: Directory Explorer, Largest Files, Duplicate Files, File Types, File
   Age, and Treemap file selections. Enabled only for existing files; NO directory
   deletion; never offered for historical snapshots, comparison results, virtual
   groupings or aggregated categories.
2. Standard deletion moves files to the Recycle Bin via the Windows shell
   (SHFileOperationW + FOF_ALLOWUNDO) when the destination supports it; it never silently
   falls back to permanent deletion as a convenience. Permanent deletion requires its own
   explicit authorization. Ctrl/Shift multi-selection and the Delete shortcut are honored.
3. Permanent deletion (Shift+Del / menu) always shows an explicit themed confirmation
   stating the files cannot be recovered from the Recycle Bin, with count, combined
   logical size and the full scrollable path list; Cancel is the default button; there is
   no option to suppress confirmations.
4. Custom themed confirmation dialogs for both dispositions (Cancel default, Escape
   cancels, no shell dialogs).
5. Network shares (UNC / mapped drives): supported for scanning; deletion classifies
   network paths as non-recyclable and requires separate explicit authorization for
   permanent deletion; warns that the network volume may not provide a Recycle Bin; no
   credentials stored, no permission bypass.
6. File safety at deletion time: existence revalidated, path identity rechecked against
   the scan-time entry (size + modified time), directories and reparse points rejected,
   stale/changed selections skipped, duplicate in-flight requests de-duplicated, locked /
   read-only / permission errors reported per file. The app NEVER takes ownership,
   modifies NTFS permissions or attributes, removes read-only flags, terminates locking
   processes, elevates, recursively deletes directories, or deletes via command line.
7. Automatic UI refresh after deletion: rows removed, parent aggregates / percentage
   bars / counts / disk-capacity bar, treemap and analysis views updated IN PLACE from
   the live scan result (no rescan); sorting, filtering and scroll position preserved.
8. Progress window (current file, completed/remaining, cancel-remaining) and a results
   report (recycled / permanently deleted / failed / skipped, logical sizes, per-file
   errors); failed and skipped files remain visible in the interface.
9. Read-Only Mode: settings toggle, default ON at first launch; when ON the deletion
   menu items and Del/Shift+Del shortcuts are disabled and the service layer throws
   ReadOnlyModeException; a title-bar badge shows while active.
10. Testing: T25–T32 added to the dependency-free harness (disposable files inside the
    dedicated test directory only — never personal/production/system files or network
    shares), plus a 42-check UI Automation verification against the published exe
    (verify/uiA-verify.ps1). Release artifacts regenerated for 1.1.0 (local only).

## Addendum 2 — v1.1.0 folder deletion (user authorization, 2026-12-16)

The user requested that the Directory Explorer right-click context menu gain the same
delete capability as the Largest Files tab, covering "files or folders". This amends
Addendum 1 items 1 and 6 as follows; every other rule is unchanged.

1. Directory Explorer rows are directories, so the tab's context menu now offers
   "Delete (to Recycle Bin)" and "Permanently Delete" (plus Del / Shift+Del) for the
   selected folder(s). Folder deletion is offered ONLY in the Directory Explorer tab —
   the Treemap keeps offering file-tile deletion only, and aggregated views (snapshots,
   comparison results, File Types, File Age, Duplicate Files) still operate on individual
   FILES, never on directories or categories.
2. Folder safety model (service layer, same enforcement point as files):
   - Drive roots and UNC share roots are refused — only their contents can be removed.
   - Reparse points (junctions, symlinks) are refused — deleting through one could
     destroy data outside the scanned tree.
   - Folder identity is revalidated via creation time (±2 s tolerance) before deletion;
     a folder deleted and recreated since the scan is treated as stale and skipped.
   - The scanned root itself is never deleted from within the scan (orchestrator guard).
   - Read-Only Mode blocks folder deletion identically (service-layer throw), and the
     network non-recyclable classification applies to folders as well.
3. Dispositions: Recycle Bin uses the same path-based SHFileOperationW + FOF_ALLOWUNDO
   call (the shell recycles folders as recoverable items where the volume supports it);
   Permanent uses Directory.Delete(path, recursive). Outcomes are verified by re-checking
   the filesystem, never trusted from the API return code.
4. In-place refresh: ScanResultUpdater detaches the removed node and subtracts the whole
   subtree (logical/allocated size, file count, folder count) from every ancestor; nested
   folder selections collapse into the outermost removal so nothing is double-counted.
5. Testing: T28 updated to the folder-allowed contract; new T33a (folder permanent /
   Recycle Bin / drive-root / junction / stale-identity) and T34 (updater folder
   semantics) added. Suite now 37/37.