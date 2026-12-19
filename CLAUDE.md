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
- No telemetry, no AppData persistence by default, no admin requirement.
- v1.2.0 (user authorization 2026-12-16) AMENDS the original "no auto-update" rule: an
  application update system is permitted, strictly bounded — HTTPS only from
  abservers.com; RSA-3072/PSS-SHA256 detached signature verified BEFORE any field is
  trusted; embedded PUBLIC trust key only (never a private key, never a key fetched from
  the update endpoint); no insecure fallbacks of any kind; update checks transmit nothing
  beyond the anonymous GET (no computer name, username, paths, scan results, disk info,
  hardware IDs, installation identifiers or analytics); no credentials/API tokens in the
  app; no elevation, registry, scheduled tasks or services; portable state only (settings
  file + update state + .abrollback backup beside the exe); private signing keys live
  OUTSIDE the repository and outside the web server and are NEVER committed; production
  signing keys require explicit user approval; no mandatory-update enforcement in 1.2.0.
  See UPDATE-SYSTEM.md, RELEASE-PROCEDURE.md, SIGNING-KEY-MANAGEMENT.md and D-010.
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
- D-010: Application update system (v1.2.0, user authorization 2026-12-16). Engine in
  Services/Updates (UI-independent; app-specific config isolated in UpdateConfiguration
  so the engine is reusable by other ABServers utilities). Flow: UpdateService check
  (manifest + .sig fetched over HTTPS, size-capped; RSA-PSS signature verified BEFORE any
  field is parsed; manifest field validation; numeric per-segment version compare;
  suppression rules) → UpdateDownloadService (staging dir, free-space check, manual
  redirect loop with per-hop trust re-validation, announced + streaming size caps,
  SHA-256/size verification) → UpdateInstallationService (portable self-update: state
  file, .abrollback backup, File.Replace of the running exe, relaunch of the SAME exe via
  `--ab-update-helper <statePath>`; helper verifies its parent process is the application
  and fails closed otherwise) → UpdateRollbackService (startup health audit: process
  creation is not success — health is confirmed post-render; stale Installed triggers
  backup restore + relaunch; RollbackCount >= 2 stops loops). Settings facade over the
  existing portable AppSettings (no second persistence). Tests T35–T45 use injected fake
  HTTP handlers and in-memory disposable keys; the permanent production PUBLIC trust key
  (keyOrigin="prod", RSA-3072) is embedded — installed by the user 2026-12-17; builds
  without usable key material or with a test-origin key fail closed.

## Documentation duty
After every completed component update PROGRESS.md. Update TEST-RESULTS.md with real
results only — never claim untested compatibility or benchmarks.

## Release automation (permanent instructions — added 2026-12-17 by user request)
The release-management toolchain lives in tools\ (see RELEASE-AUTOMATION.md for the full
map, VERSIONING.md for the versioning policy, DEPLOYMENT.md for the production topology):
- Version changes go through tools\Update-Version.ps1 — never edit versions by hand. It
  enforces numeric per-segment comparison, refuses downgrades and duplicate increments,
  gates MAJOR behind -ConfirmMajor, and keeps csproj/app.manifest/tools\pending-release.json
  consistent. The pending version stays 1.2.1 until a human approves the next increment.
- CHANGELOG.md changes go through tools\Update-Changelog.ps1 (entry validation refuses
  drive paths and credential-like strings; never add AI commentary or private paths).
- Candidate preparation: tools\Prepare-Release.ps1 (preflight + full test-suite gate +
  mandatory win-x64 publish profile). It refuses to overwrite an existing candidate and
  refuses any version not strictly newer than the authenticated production baseline.
- Production signing is HUMAN-OPERATOR ONLY (tools\Sign-PreparedRelease.ps1). Claude must
  never run it, never request or handle production passwords, and never generate or
  replace production keys.
- Staging: tools\Stage-Release.ps1 (SFTP to /staging/disk-analyzer/; uploads under unique
  temp names, then remote size + download-back SHA-256 verification, no-clobber rename,
  final + trigger download-back verification; local backup of any replaced remote finals;
  -Rehearse uploads NOTHING except DEPLOY-DRYRUN and requires the artifacts to be already
  staged; it hard-refuses to create VALIDATE or DEPLOY without explicit human invocation).
  SFTP success proves transfer only — never claim server validation succeeded. Windows
  OpenSSH listing output (command echoes, masked permissions, absolute remote paths) is
  normalized to exact child names by one shared fail-closed parser used for the initial
  pre-inspection AND every recovery inspection; unrecognized/foreign/traversal output
  always fails closed.
- Status: tools\Get-ReleaseStatus.ps1 — report rows verbatim; unknown is never success.
- Central entry point: tools\Manage-Release.ps1 (interactive menu 01–16 + -Action <name>;
  guided 20-stage workflow with safe resume; approval gates refuse non-interactive
  sessions; structured release-history.jsonl). The guided workflow FAILS CLOSED: a
  successful SFTP transfer proves transfer only, external-confirmation stages
  (server-validation / rehearsal-request / rehearsal-confirm) record a de-duplicated
  PENDING request and PAUSE the workflow with exit code 3 (halted-pending-external-
  confirmation) — never Verified/Completed, and no upload/trigger is ever repeated
  automatically because a result is pending; resume revalidates recorded identities
  (pending version, source commit, production baseline, EXE/manifest/signature/ZIP
  SHA-256) and dependency-aware drift invalidates every affected downstream stage
  including earlier authorizations. Read-only production HTTPS verification:
  tools\Test-ProductionRelease.ps1 (size caps; signature verified before any field is
  trusted; canonical portable-ZIP download URL contract; bounded ZIP decompression;
  never executes downloads). See RELEASE-MANAGER-GUIDE.md; the ZIP-trust and
  website-metadata contracts remain PROPOSED in SERVER-INTEGRATION-CONTRACT.md.
  STEP 69B.1 (2026-12-18): the protected server status architecture is DESIGNED and
  the Windows CLIENT side is implemented — request correlation (unique 32-hex
  requestId bound to the exact manifest/signature/exe/zip identity), disabled-by-
  default integration gate (absent/malformed/not-explicitly-true = disabled;
  enablement is a human action, Manage-Release -Action enable-server-integration),
  durable staging-operation journal (unresolved journal blocks staging; INTENT clears
  only on positive remote proof), human-confirmed reconciliation (actions 17–21).
  Server-side infrastructure (protected results area, restricted abresults identity,
  systemd templates in server\linux\systemd\) is PROPOSED and NOT INSTALLED; nothing
  connects to production unless a human explicitly enables the gate. Server-side Python
  components live in server\linux\ (contract library, intake classification, result
  store); production scripts in /opt/abservers/scripts/ are NOT in the repository and
  their contents are deliberately not invented. The owner's READ-ONLY production
  assessment (2026-12-18) confirmed M-1 for the validation service (User=abdeploy;
  signed-validation drop-in override 10-signed-validation.conf; ProtectSystem=strict
  with empty ReadWritePaths), the root:root 0755 scripts directory, the root:root 0644
  public trust key /opt/abservers/keys/disk-analyzer.xml, and single-filesystem
  capacity (24 GB free); recorded in server\linux\INSTALLATION-PLAN.md §§2-3, 7-8 with
  preservation requirements (the override and the public key are never replaced).
  Production was NOT modified; M-4/M-5 and the script contents remain open.
  M-2 is RESOLVED (owner inventory 2026-12-18, STEP 69B.1.1): chroot root is
  root:root 0755; staging/ and staging/disk-analyzer/ are abdeploy:abdeploy 0750
  with artifacts generally 0640 — the restrictive staging modes are PRESERVED by
  design (never loosened), and protected-area read access for abdeploy is granted
  through a dedicated read-only group abrelease-read (results dir abresults:
  abrelease-read 2750, published result files 0640, umask-proof publication
  policy in ab_result_store.py), never world bits. The protected results processor
  (production path /opt/abservers/scripts/ab-disk-results-process.py) is now
  IMPLEMENTED IN THIS REPOSITORY as server\linux\ab_disk_results_process.py (66
  regression checks) but is NOT INSTALLED on any server; installation remains a
  future human-executed action (interface contract + production-script collection
  list: server\linux\INSTALLATION-PLAN.md §12/§15). The production script itself
  is deliberately not fabricated.
- Website automation roadmap (RECORDED 2026-12-18 — DESIGN ONLY; no website
  change is made before its own phase authorization): production website is static
  HTML maintained under the webadmin account (root /var/www/abservers.com/, product
  page /var/www/abservers.com/tools/disk-analyzer/index.html, public URL
  https://abservers.com/tools/disk-analyzer/; nine WebP screenshots; MiniRack
  deferred — never restored to the homepage without owner approval). Phases:
  STEP 69B.2 (authenticated ZIP validation + deployment rehearsal — DONE as
  repository development and isolated testing on 2026-12-19; server installation,
  gate enablement and end-to-end rehearsal remain human-executed and pending), 69B.3
  (version-controlled website source + auto-generated release content: version,
  date, EXE/ZIP URLs, sizes, SHA-256s, What's New, notes, history, homepage
  metadata, SEO — rendered from the SIGNED manifest per
  SERVER-INTEGRATION-CONTRACT.md §4), 69B.4 (unified production publication with
  website content in rehearsal/backup/verification/rollback), 69C (end-to-end
  release integration testing), 70 (official v1.2.1 publication). Standing rules:
  every future release includes a website review step; previous-version downloads
  preserved; screenshots NEVER fabricated (owner-provided or an approved automated
  capture with a controlled demonstration dataset); local preview before
  publication; unrelated website content protected; no unrestricted production
  website access for Claude; production publication always requires explicit human
  authorization. See ROADMAP.md + RELEASE-AUTOMATION.md §4a.
- Self-test: tools\Test-ReleaseAutomation.ps1 (184 tests — V1–V10, C1–C5, P1–P6, SG1–SG7,
  EV1–EV7 executable-version comparison, S1–S36 staging incl. failure-recovery,
  fail-closed listing, trigger preservation and Windows OpenSSH client listing shapes
  + final size-verification recovery routing, MG1–MG9 release manager, WF1–WF24
  fail-closed guided workflow (pending external stages, dependency invalidation,
  corrupt-state quarantine, strict verification, identity-evidence preservation across
  resumes, forged-state refusal, WF21–WF22 interrupted-staging crash-window recovery,
  WF23–WF24 external-stage authoritative-evidence gating — an enabled gate advances an
  external stage ONLY on a fully correlated server PASS; absence never succeeds),
  HV1–HV2 historical-updater compatibility — the ACTUAL released v1.2.0 client source is
  extracted from its historical commit and proven to tolerate the optional authenticated
  ZIP manifest fields; the harness fails closed if that commit is absent),
  RS1–RS9 signing-receipt parser fail-closed battery +
  ISE signing refusal, TP1–TP20 production HTTPS
  verification + canonical ZIP URL contract + strict-mode candidate/product-page
  evidence escalation, SR1–SR22 protected server status client (disabled-by-default
  gate, identity correlation, operation separation, malformed/oversized refusal,
  legacy informational-only, bounded polling, gate enable/disable, SR19–SR20
  independent rehearsal correlation + end-to-end IncludeZip propagation, SR21–SR22
  durable per-requestId correlation records), JR1–JR17
  interrupted staging journal (unresolved journal blocks staging, INTENT positive-
  proof clearing, human reconciliation quarantine, forged-state refusal, full
  recovery chain, JR11–JR15 evidence-based reconciliation — authoritative-result
  correlation, remote hash verification, absence/mismatch/cross-operation all stay
  UNKNOWN; JR16–JR17 reconciliation exit-code propagation — authoritative FAIL
  exits 1, a COMPLETED journal never exits 0 on local transfer alone), Z1–Z5 ZIP staging, PR1–PR3 path/CWD
  compatibility, G1–G2;
  fixture repos + disposable in-memory signing keys + mocked sftp + offline
  file:/// mock production baseline). Run it after any change to the release tooling;
  record real results in TEST-RESULTS.md.
- Natural-language commands ("Check the release status", "Update the version
  appropriately", "Prepare the next release", "Prepare release 1.2.0", "Prepare release
  notes", "Verify the prepared release", "Stage the signed release", "Run a deployment
  rehearsal", "Publish the release", "Verify the live release", "Generate a GitHub
  release") map to the tools above — see RELEASE-AUTOMATION.md §4. "Publish the release"
  and "Generate a GitHub release" are refused without explicit per-step human approval.
- 1.1.0 predates the update system: the first 1.2.0 installation must be obtained
  manually; document this wherever update behaviour is described (DEPLOYMENT.md §4).

## Git & GitHub workflow (permanent instructions — added 2026-12-16 by user request)
Repository: https://github.com/alanaction/AB-Disk-Analyzer.git (PRIVATE).
Remote: origin. Stable branch: main. Development branch: development.
Never recreate the repository. Never change global Git configuration.

### Mandatory workflow for every future development task
1. Verify the active Git branch (`git status`) before modifying files; be on development.
2. Perform development exclusively on the development branch.
3. Review existing uncommitted changes first (`git status`, `git diff`).
4. Preserve unrelated user modifications — never revert, reformat or "clean up" work
   this task did not author.
5. Implement the requested changes.
6. Build the application: `dotnet build ABDiskAnalyzer.slnx -c Release` (0 warnings, 0 errors).
7. Run applicable regression tests: `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`.
8. Update PROGRESS.md.
9. Update CHANGELOG.md when applicable.
10. Review all modifications (`git diff` for everything staged and unstaged).
11. Stage only files related to the completed task (explicit `git add <paths>`).
12. Check staged changes for sensitive information (credentials, tokens, live settings,
    personal data) before committing.
13. Automatically commit successfully completed work with a descriptive conventional-commit
    message (feat / fix / chore / docs / test / refactor: …).
14. Report the resulting commit hash to the user.
Never automatically commit failed or incomplete work — leave it uncommitted and report status.

### Automatic GitHub synchronization (Stop hook)
- `.claude/settings.local.json` registers a project-local Claude Code Stop hook that runs
  `tools\Push-ClaudeChanges.ps1` when Claude finishes responding. The hook file is
  git-ignored (see .gitignore) and machine-local; Claude Code reads hook configuration at
  session start — after changing hook configuration, restart the Claude Code session.
- The script pushes ONLY the development branch, and ONLY when unpushed commits exist.
  Before pushing it verifies (a) the origin remote URL is exactly
  https://github.com/alanaction/AB-Disk-Analyzer.git and (b) `gh repo view` reports the
  repository PRIVATE (fail closed: if verification cannot run, nothing is pushed).
- The script never stages, never commits, never force-pushes, never pushes to main, never
  deletes branches, never rewrites history, never stores credentials (authentication is
  Git Credential Manager / gh keyring) and never modifies Git configuration.
- Outcomes are appended to `tools\sync.log` (git-ignored via *.log). A single-instance
  named mutex prevents duplicate concurrent pushes. Failures exit non-zero so Claude Code
  surfaces them; local commits are always preserved on failure. If a push is rejected
  (non-fast-forward), fetch and report — never resolve by force or history rewrite.

### Branch protection — explicit user approval required (never do these unprompted)
- Merging development into main.
- Creating official release tags (git tag / pushing tags).
- Publishing GitHub Releases.
- Deleting any branch (local or remote).
- Changing repository visibility.
- Changing repository permissions or settings (including GitHub branch-protection rules).
- Any hard reset (`git reset --hard`), history rewrite, or other destructive Git operation.
The main branch represents the stable application; it changes only by explicit approval.

### Scope note
Git integration must never change application functionality or increment the application
version.