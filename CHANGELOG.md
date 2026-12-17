# CHANGELOG.md — AB Disk Analyzer

## [Unreleased]

### Added
- Documentation: VERSIONING.md (semantic versioning policy and synchronization), RELEASE-AUTOMATION.md (toolchain, pipeline and natural-language commands), DEPLOYMENT.md (production deployment architecture and the human-only boundary). Documents that 1.1.0 predates the update system, so the first 1.2.0 installation must be obtained manually.
- Release-management toolchain (tools\): semantic version management (Update-Version.ps1), changelog management (Update-Changelog.ps1), candidate preparation with full test-suite gate and mandatory win-x64 publish (Prepare-Release.ps1), human-operated production signing (Sign-PreparedRelease.ps1), SFTP staging with unique temp names, remote size verification and no-clobber rename (Stage-Release.ps1), read-only status reporting (Get-ReleaseStatus.ps1), self-test harness (Test-ReleaseAutomation.ps1) and shared configuration (ReleaseConfiguration.ps1). Pending version state is tracked in tools\pending-release.json (committed; stays 1.2.0 until a human approves the next increment). See VERSIONING.md, RELEASE-AUTOMATION.md and DEPLOYMENT.md.

### Changed
- Update E2E channel gate hardened: test T46 added - the gate now also rejects structurally weak or malformed test-origin key material (update-system hardening; production trust key untouched).

### Fixed

### Security

### Performance

### Removed

## 1.2.0 — 2026-12-16

Application update system — added by explicit user authorization (an intentional,
spec-amending change; see PROJECT_SPECIFICATION.md Addendum 3 and UPDATE-SYSTEM.md).
Publisher ABServers; update endpoint https://abservers.com/updates/disk-analyzer/latest.json
(+ .sig detached RSA-3072/PSS-SHA256 signature). Version bumped 1.1.0 → 1.2.0.

### Added
- Signed update checks: the RSA-PSS signature over the exact manifest bytes is verified
  BEFORE any field is trusted; unsigned/malformed manifests are rejected (fail closed, no
  insecure fallbacks). The embedded PUBLIC trust key is the permanent production key
  (keyOrigin="prod", RSA-3072, installed 2026-12-17); builds without usable key material
  or with a test-origin key fail closed.
- Automatic startup check (default ON, every 24 h; options Every launch / 24 h / 7 d /
  30 d), run after the main window renders, fully async, 5 s metadata timeout, single
  in-flight guard, silent failure handling, full offline functionality, never runs in
  CLI/headless mode. Update checks are anonymous — no computer names, usernames, paths,
  scan results, disk info, hardware IDs, installation identifiers or analytics are ever
  transmitted; no credentials/API tokens are embedded.
- Themed update notification dialog (UpdateWindow): current/available version, release
  date, download size, scrollable plain-text changelog, release-notes link, Update Now /
  Remind Me Later (24 h) / Skip This Version / Cancel. Nothing installs without explicit
  approval; no mandatory-update enforcement in this release.
- Settings: new Updates panel (current version, latest known version, last successful
  check, startup toggle, frequency dropdown, Check for updates now, Reset skipped
  versions, View release notes); About window gained a Check for updates button. State
  persists in the existing portable settings file (no registry, no AppData, no services).
- Secure download: unique staging directory, free-space check, manual redirect loop with
  per-hop trust re-validation, announced + streaming size caps, SHA-256 and size
  verification against the authenticated manifest, live progress (bytes/total/speed/ETA),
  cancellation.
- Portable self-update (no elevation, no permanent updater): an INDEPENDENT helper copy of
  the executable is run from a fresh `%TEMP%\ABDiskAnalyzer-update-<guid>` directory with
  `--ab-update-helper <statePath>` — it never runs from the exe being replaced. The helper
  re-verifies the signed-manifest bundle against its own EMBEDDED public key before
  installing (fail closed on any mismatch), derives the replacement target from the
  kernel-reported parent process image path (never blindly trusting paths in the writable
  state file), cross-checks that state file against the parent, performs a readiness
  handshake with the updating instance (the helper signals the still-alive parent that the
  fail-closed guard passed; the parent waits before exiting, closing the
  exit/self-extraction race that would otherwise defeat the guard), waits for the updating
  instance, creates a recoverable `.abrollback` backup, replaces the exe via File.Replace,
  relaunches the new version and monitors its startup health (exit codes 0–15, documented
  in UpdateInstallationService.cs). The exe filename is preserved even if renamed.
  Read-only directories and network shares refuse installation and offer the verified
  manual download.
- Backup and rollback: startup health audit (health confirmed only after the window
  renders, settings load and no fatal error — process creation alone is not success);
  failed updates restore the backup and relaunch the previous version with a notice;
  RollbackCount >= 2 stops automatic rollback loops; diagnostics preserved beside the exe.
- Release signing tooling in tools\: New-UpdateSigningKey.ps1 (encrypted ABUPRK2 private
  key — encrypt-then-MAC container: AES-256-CBC ciphertext + independent HMAC-SHA256 key,
  two PBKDF2-HMAC-SHA256-derived keys from a random salt, constant-time MAC verification
  before decryption; interactive password — never stored), New-UpdateManifest.ps1
  (checksum/size computed from the actual package), Sign-UpdateManifest.ps1,
  Test-UpdateManifest.ps1, UpdateSigningCommon.ps1 (ABUPRK2 format; legacy ABUPRK1 still
  readable with a warning), Assert-UpdateTrustKey.ps1 (production publish gate — wired
  into the csproj as a BeforeTargets="Publish" MSBuild target; fails the publish if the
  embedded trust key is missing, malformed or test-originated; bypassed only with
  -p:AllowTestUpdateTrust=true for disposable E2E builds), Test-EndToEndUpdate.ps1
  (isolated end-to-end update test on two separately published disposable builds with
  fresh in-memory signing keys — no production credentials, no live server). Private keys
  must live outside the repository and outside the web server; the production key pair was
  generated by the user 2026-12-17 (public trust key embedded, private key secured
  outside the repository).
- Documentation: UPDATE-SYSTEM.md (architecture + security model + limitations),
  RELEASE-PROCEDURE.md (build/sign/publish workflow), SIGNING-KEY-MANAGEMENT.md (key
  generation, embedding, rotation, compromise); PROJECT_SPECIFICATION.md Addendum 3;
  CLAUDE.md scope rules + decision D-010.
- Tests T35–T45 (version comparison, manifest validation, signature verification with
  disposable in-memory keys, check flow via mocked HTTP, suppression rules, settings
  persistence, download verification, state/rollback auditing, config trust rules,
  real-process helper parent-guard, E2E channel fail-closed gate). Suite: 48 passed /
  0 failed (see TEST-RESULTS.md).

### Notes
- Positive end-to-end self-update between two separately versioned builds HAS been
  performed in full isolation (tools\Test-EndToEndUpdate.ps1, 2026-12-16): two separately
  published disposable builds (99.0.0 / 99.0.1), a disposable TEST trust key, local feed
  replacing only the HTTP transport. All scenarios passed — successful update + settings
  preservation, invalid-signature rejection, modified-download rejection, and automatic
  rollback on failed startup (restore + rollbackCount=1 + .failed diagnostics). E2E
  iteration also fixed two harness bugs and one product bug (settings never loaded on the
  E2E-channel startup path). Full results in TEST-RESULTS.md. Still untested by design:
  the live abservers.com endpoint leg (requires the release to be published — explicit
  user approval).
- Production trust key installed (2026-12-17): the user generated, cryptographically
  verified and embedded the permanent production PUBLIC trust key (keyOrigin="prod",
  RSA-3072). T45 was corrected for the real key — it now verifies the embedded resource
  contains valid RSA-3072 material with keyOrigin="prod" and covers every E2E-gate
  condition independently (empty test-origin material, malformed material, injected
  non-test origin, unknown origin → gate shut; valid disposable TEST key → gate open).
  No security protection was weakened; no private key was accessed. Suite: 48/48.
- The negative path remains covered by a real process test (T44: foreign parent →
  fail-closed exit code 2) and by the isolated E2E scenarios B/C (invalid signature /
  modified download rejected with no side effects).
- Fixed (2026-12-16, review finding): the signing tools' password confirmation
  (tools\UpdateSigningCommon.ps1 Read-SecurePasswordOnce) compared two independently
  encrypted ConvertFrom-SecureString results. DPAPI wraps each SecureString in its own
  envelope with a fresh random session key, so identical passwords produced different
  ciphertexts and every correct confirmation was rejected. Confirmation now compares the
  secret CONTENTS directly (Test-SecureStringEqual — constant-time XOR comparison in
  unmanaged memory, buffers zero-freed in finally), and empty passwords are rejected.
  Verified with disposable in-memory credentials only (15/15 checks; the isolated E2E
  suite re-run passed — see TEST-RESULTS.md). No production keys generated; the embedded
  trust key remains the intentional empty placeholder.

## 1.1.0 — 2026-12-16

File deletion — the first intentionally destructive feature, added by explicit user
authorization (see PROJECT_SPECIFICATION.md addendum). Everything else keeps its v1.0.0
behavior; Read-Only Mode (default ON) blocks all deletion until the user turns it off.

### Added
- Right-click "Delete (to Recycle Bin)" and "Permanently Delete" (red accent, vector
  trash-can icons) plus Del / Shift+Del shortcuts in every view that lists individual
  files: Directory Explorer, Largest Files, Duplicate Files, File Types, File Age and
  Treemap file selections. Deletion is never offered for snapshots, comparison results
  or aggregated categories.
- **Folder deletion in the Directory Explorer tab** (user authorization 2026-12-16):
  right-click / Del / Shift+Del on selected folder rows offers the same Recycle Bin and
  permanent-deletion actions. Guardrails: drive/share roots and reparse points (junctions,
  symlinks) are refused, folder identity is revalidated via creation time before removal,
  the scanned root itself can never be deleted from within the scan, and Read-Only Mode
  blocks folders exactly like files. Permanent folder deletion is recursive; Recycle Bin
  folder deletion uses the same path-based shell call as files. The live scan updates in
  place: the removed node is detached and its whole subtree subtracted from every ancestor,
  with nested folder selections collapsing into the outermost removal.
- Standard deletion moves files to the Recycle Bin via the Windows shell
  (SHFileOperationW + FOF_ALLOWUNDO) when the destination volume supports it; it never
  silently falls back to permanent deletion.
- Permanent deletion always requires an explicit themed confirmation stating the files
  cannot be recovered, showing count, combined logical size and the full scrollable path
  list; Cancel is the default and confirmations cannot be suppressed.
- Network shares (UNC / mapped drives): network paths are classified as non-recyclable
  and need separate explicit authorization for permanent deletion; no credentials stored,
  no permission bypass.
- Per-file safety enforced at the service layer: existence revalidated, path identity
  rechecked against the scan-time entry (size + modified time), directories/reparse
  points rejected, stale selections skipped, duplicate in-flight requests de-duplicated,
  locked/read-only/permission errors reported per file. The app never takes ownership,
  changes NTFS permissions or attributes, removes read-only flags, kills locking
  processes or elevates.
- In-place results refresh after deletion (grid rows, parent aggregates, percentage
  bars, counts, disk-capacity bar, treemap and analysis views) — no rescan required;
  sorting/filtering/scroll preserved.
- Progress window with current file, completed/remaining counts and a cancel-remaining
  action; results report with recycled / permanently deleted / failed / skipped counts,
  logical sizes and per-file errors. Failed and skipped files stay in the interface.
- Read-Only Mode: settings toggle (default ON at first launch) with a title-bar badge;
  while ON, deletion menu items and shortcuts are disabled and the service layer throws
  ReadOnlyModeException — no UI path can bypass it.
- New tests T25–T34 (service-layer enforcement, permanent/single+multi deletion, Recycle
  Bin, mixed stale/folder/changed/locked/read-only batches, cancellation, de-dup, network
  path classification, in-place aggregation updates, folder deletion incl. drive-root /
  junction / stale-identity refusal, folder updater semantics): suite now 37/37.
- 42/42 UI Automation checks against the published exe (verify/uiA-verify.ps1).

### Fixed
- **Intermittent treemap crash — "Width and Height must be non-negative."** User-reported:
  after scanning and drilling down through the treemap, ~20 error dialogs appeared and the app
  force-closed. Root cause: the squarified treemap's strip-shrink accumulates double rounding
  error, so a strip thickness can overshoot the remaining dimension by ~1 ulp, producing a
  negative width/height that WPF's `Rect` constructor rejects. Because it depends on the exact
  float values (dataset sizes / viewport / value count), it only fired on some scans — hence
  "sometimes, hard to reproduce". The layout now clamps every shrunk dimension to ≥ 0 and stops
  when the rect degenerates, and the algorithm moved to a WPF-free, unit-tested
  `SquarifiedTreemap` class. The crash no longer occurs; regression test T33 added (suite 35/35).
- **Treemap blocks rendered outside the panel boundary and did not scale with the window
  size (user report 2026-12-16).** The squarified layout transposed each strip's advancing
  axis (horizontal-strip cells advanced along Y instead of X; vertical-strip cells along X
  instead of Y), so the union of cells was never the source rectangle: blocks clipped at the
  panel edge with dead space opposite, and the block shape ignored resizes. Cells now advance
  along their strip's own axis; the union tiles the treemap area exactly at any window size.
  T33 strengthened with a tiling invariant (union extent == source rect); suite 37/37.
- **Dark-theme menu legibility.** Right-click and button pop-up menus were hard to read in the dark
  theme: the framework default ContextMenu template painted an opaque system-color light band over
  the popup, hiding the first characters of every item. The app's ContextMenu style now supplies its
  own theme-driven template, so popups follow the active theme in both dark and light; menu
  shortcut hints ("Del"/"Shift+Del") were also raised from Brush.TextMuted to Brush.TextSecondary
  (~4.9:1 contrast on the dark popup) and switch to the on-accent colour on hover.
- **Dark-theme checkbox label legibility + spelling.** On the Duplicate Files tab the labels
  "Verify candidates byte-by-byte (slower, exact)" and "Recognise hard links" rendered black-on-dark
  in the dark theme: a CheckBox's content sits directly on the window background, and with no
  implicit CheckBox style the framework-default black foreground was used. Controls.xaml now carries
  an implicit CheckBox style themed with Brush.TextPrimary, fixing every checkbox in both themes
  (Duplicate Files tab and Settings window); the second label was also corrected to
  "Recognize hard links".

### Changed
- Spelling (user request 2026-12-16): the Settings label "Treemap colour mode" was
  corrected to "Treemap color mode" (US spelling) for consistency with the rest of the
  UI. Display-text only; no behavioural change.
- Toolbar decluttered (user request): the "Select Drive", "Select Folder" and "UNC Path"
  toolbar buttons were nested into a single "Select ▾" drop-down menu; the menu items
  invoke exactly the commands the former buttons used. Toolbar-only change — no behavioural,
  scanning or deletion-pipeline change.
- Dark-theme bar legibility and padding (user-reported): `Brush.Track` darkened to #131C2C
  so the percentage bars' unused groove reads as recessed against every row background; and
  `PercentBar` now insets track + fill by 4 DIU per side, so the visual bars in the
  "% of parent" / "% of total" (and all other percentage) columns no longer touch the column
  boundaries. Both themes benefit; no behavioural change.
- Version 1.0.0 → 1.1.0 (window title, About, export metadata, release artifacts).
- Release\ artifacts regenerated: ABDiskAnalyzer-1.1.0-win-x64.zip + SHA-256 (local
  only — nothing uploaded). The 1.0.0 ZIP/checksum were superseded.

### Documentation
- README.md: new "Logical size vs. allocated size" section — explains the two size
  measurements (including sparse files, NTFS-compressed files and thin-provisioned
  virtual disk images), with the example of a 512 GiB logical disk image consuming
  only ~2.9 GiB of allocated space, and guidance that allocated size is the measurement
  to prioritize when identifying reclaimable disk space. Documentation-only change; no
  application behaviour modified.

### Security / scope notes
- Deletion is opt-in per session-by-default via Read-Only Mode ON; only files the user
  explicitly selects and confirms are removed. Cleanup, compression, moving, registry,
  permission/ownership changes remain out of scope.
- Known shell caveat: FOF_ALLOWUNDO defers to the volume — on volumes where the Recycle
  Bin is disabled or the file exceeds bin capacity, the shell may remove the file
  permanently even though a "Recycle Bin" deletion was requested. The app verifies the
  file is gone and reports the outcome, but cannot force bin behavior on the volume.

## 1.0.0 — 2026-12-15

First release. Freeware, portable, Windows x64.

### Features
- Read-only disk space analysis: Directory Explorer (flattened virtualized grid),
  Treemap, Largest Files, Largest Folders, File Types, File Age, Duplicate Files,
  Scan Comparison, Scan Errors.
- Scanning engine: parallel Win32 enumeration (`\\?\` extended paths), allocated-size
  queries for compressed/sparse/reparse files, hard-link recognition (volume serial +
  file index), per-path error classification with graceful continuation, pause/resume/stop,
  throttled progress (~5 Hz).
- Snapshots: portable `.abscan` (versioned, GZip-compressed JSON) with save/load/compare.
- Reports: CSV (BOM, formula-guard, quoting), self-contained HTML, JSON export.
- Headless CLI: `--scan`, `--export`, `--snapshot`, `--concurrency`, documented exit codes
  (0/1/2/3/4).
- Portable settings JSON beside the exe with in-memory fallback + notification when the
  directory is read-only.
- Dark and light themes (theme-agnostic `Brush.*` keys), Per-Monitor v2 DPI awareness,
  asInvoker (no admin required).
- UNC / network path scanning support; reparse points and junctions not followed by
  default (opt-in).
- FSLogix container analysis service (unit-level coverage; no live FSLogix environment
  tested — see TEST-RESULTS.md).

### Testing
- 26 functional tests, all passing (see TEST-RESULTS.md for the real run).

### Security / scope notes
- v1.0 never deletes, cleans up, compresses, moves files, changes ownership/permissions
  or the registry. Only intentional writes: settings, reports, exports, snapshots, logs.
- No telemetry, no auto-update, no external NuGet dependencies.