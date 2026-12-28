# TEST-RESULTS.md — AB Disk Analyzer

## STEP 71.1.1 — final release candidate reconciliation (unsigned v1.2.2) — 2026-12-28 (CURRENT)

Reconciliation of the STEP 71.1 unsigned candidate, which reported ProductVersion
`1.2.2+dc3fff640d10771cf1e523c6814d829547845bf5`: it was built while the tree still carried
uncommitted STEP 71.1 source changes, so its embedded revision matched no committed state. The
final Step 71.1 commit is aa11ae9c00af37b541e56ed43a571299af46b525 on development. No
application source was modified in this step; no version increment; the two green E2E harness runs
were NOT repeated (per instruction — no application source change and no verification
discrepancy once reconciled).

### Reconciliation steps and results (all verified on 2026-12-28)

1. Working state confirmed: branch development, HEAD aa11ae9c00af37b541e56ed43a571299af46b525,
   tracked tree clean (only untracked tools/_ scratch evidence files).
2. Superseded candidate preserved: all 7 files moved (not deleted) to
   `E:\ABServers\Deployment\DiskAnalyzer\Archive\1.2.2-superseded-dc3fff6-20261228-135739\`
   (old EXE SHA-256 D1527536EA7F33A9C0F159ACFBA361D9C571903ABDDE4C15D822557AB9C5664D,
   old ZIP SHA-256 67D7812C151091670323114EEF03FC02090AA554A2C5E2E262847FAFA707302D — both
   recorded in STEP 71.1 below; the archived EXE remains un-runnable as an update path).
3. Disposable E2E functionality confirmed inaccessible in production builds: the fresh candidate
   EXE was probed with both entry points — `--ab-update-e2e` exit 1 and `--ab-update-e2e-ui`
   exit 1 with the "disabled in this build" refusal; no settings file created beside the exe.
   (Same empirical result as on the archived candidate; the gate is closed because production
   builds embed keyOrigin="prod" and UpdateE2EChannel.IsEnabled requires a test-origin key.)
4. Fresh unsigned candidate prepared from the clean committed tree via
   tools\Prepare-Release.ps1 -Version 1.2.2. Attempt 1 failed exit 4 — the same transient
   Compress-Archive/ZipArchiveHelper file-lock race on the freshly published 66 MB single-file
   exe immediately after the smoke test (3rd occurrence overall: STEP 71.1 ×1, STEP 71.1.1 ×1;
   the tool cleaned all temp artifacts both times, no candidate created, no state change).
   Attempt 2 succeeded after a 90-second pause; ALL gates PASS including "[PASS] Test suite - 75
   passed / 0 failed / 0 skipped", executable metadata (product 'AB Disk Analyzer', company
   'ABServers', file version 1.2.2.0), production trust key, authenticated production baseline
   1.2.1, ZIP byte-identity (single entry ABDiskAnalyzer.exe), manifest contract, 7 artifacts.
   Evidence: tools/_7111_prepare_release_122.out (failed attempt) and
   tools/_7111_prepare_release_122_retry2.out (successful preparation).
5. Revision reconciliation VERIFIED: fresh EXE ProductVersion =
   `1.2.2+aa11ae9c00af37b541e56ed43a571299af46b525`, exactly equal to `git rev-parse HEAD`;
   RELEASE-SUMMARY.json gitCommit = aa11ae9c00af37b541e56ed43a571299af46b525, gitBranch =
   development, signed = false.
6. Integrity independently re-verified: recomputed SHA-256 EXE
   45378C1DC082EE0EABDB03AF53E73C1A78E73F3B2FC643F7AFE8135BDA332922 and ZIP
   7680B689E25B31517C8651365FF5445B45108C7F786B99A2198D18EFFA470B9D — both match the
   .sha256 sidecars, latest.json and RELEASE-SUMMARY.json byte counts/hashes exactly (EXE
   66,146,818 bytes; ZIP 60,569,931 bytes). NOTE (honest observation): the fresh EXE is 29
   bytes larger than the archived superseded candidate (66,146,818 vs 66,146,789) even though
   both embedded revision strings are the same 40-hex-char length; the difference is consistent
   with the changed embedded revision-string content affecting the compressed single-file
   bundle output. All metadata content matches the committed HEAD and every hash chain is
   self-consistent; nothing indicates a content difference beyond build metadata.
7. Application tests: 75 passed / 0 failed / 0 skipped, executed by the Prepare-Release gate on
   the committed source (evidence above). Production trust configuration verified by the gate
   (keyOrigin="prod", SPKI SHA-256 ffa87ea1…40e6, signature verified before any field trusted)
   and empirically by the closed E2E gate probe in step 3.

### DEFERRED findings (recorded, not fixed — no unnecessary infrastructure changes in this step)

- Prepare-Release.ps1 Compress-Archive file-lock race (exit 4): 3 total occurrences across two
  preparation days, always at the same point (ZIP creation immediately after the smoke test stops
  the 66 MB single-file exe); retry always succeeds. Candidate fix (deferred): retry the ZIP step
  in-tool, or hold the exe handle open until after compression.
- Update-Changelog.ps1 -Release splice defect: reproduced exactly as documented in STEP 71.1
  (empty finalized version section, bullets stranded in the fresh pending block); repaired by
  direct section editing to the `## 1.2.2 — released 2026-12-28` em-dash format. Tool fix
  remains deferred.

Outcome: reconciled UNSIGNED v1.2.2 candidate READY at
E:\ABServers\Deployment\DiskAnalyzer\1.2.2\ (7 files), fully consistent with committed source
aa11ae9c00af37b541e56ed43a571299af46b525. Production signing remains HUMAN-OPERATOR ONLY
(tools\Sign-PreparedRelease.ps1 -Version 1.2.2); no signing, staging, publication or production
modification was performed. STOPPED as instructed.

## STEP 71.1 — v1.2.2 full updater verification + unsigned release candidate — 2026-12-28 (candidate superseded by STEP 71.1.1)

All runs on the development workstation (Windows 11 Pro), 2026-12-28, branch development
(HEAD dc3fff6 + uncommitted STEP 71.1 changes). Isolated disposable infrastructure only:
in-memory disposable RSA-3072 test keys (ABUPRK2, AllowTestUpdateTrust=true builds), local
file-based E2E feed, per-run %TEMP% workspace, synthetic 99.0.0→99.0.1 versions. No production
signing keys, no production staging/downloads, no real user application data were used for any
simulated update installation. Production signature verification, trust boundaries and update
eligibility checks were NOT weakened or modified.

### E2E updater harness — tools\Test-EndToEndUpdate.ps1 (TWO consecutive fully green runs)

Run 1: tools/_711_e2e_update_ui.out — 47 PASS / 0 FAIL, exit 0, "E2E RESULT: all checks
passed." Run 2 (confirmation): tools/_711_e2e_update_ui_confirm.out — 47 PASS / 0 FAIL, exit 0,
same result; publish folder restored and workspace (incl. private key) removed after each run.
A single earlier pre-instrumentation run showed one transient G2 observation capture (empty
stdout, exit 0); it did NOT recur in either instrumented run — root cause not statically
identified; permanent diagnostics (elapsedMs/protocol-file state/orphan-process count/raw UI
lines) are embedded in the G2/H2 failure branches should it recur.

The 16-step Phase-2 contract, each with a discrete check (scenario F, real WPF UI):
1. Disposable test build launched — PASS (99.0.0 old build, seeded portable settings)
2. Newer disposable signed release discovered — PASS (signed local feed, feedRequests recorded)
3. Real UpdateWindow displayed — PASS (actual WPF window, title observed via UI protocol)
4. Current and available versions confirmed — PASS (99.0.0 → 99.0.1)
5. Release notes and download size confirmed — PASS (releaseDate=2026-12-28 recorded as NOTE)
6. Update Now enabled — PASS
7. Update Now invoked through the real WPF command path — PASS
8. Download progress verified — PASS (2 progress observations, maxValue=100)
9. Signature and executable integrity verified — PASS (SHA-256 matches the NEW build)
10. Installation helper execution verified — PASS (new discrete check: helper-only "Helper:"
    lines in ABDiskAnalyzer-update.log; the .helper-verified marker is deleted by the updater
    after the handshake and cannot serve as evidence)
11. Executable replacement verified — PASS (SHA-256 + FileVersion)
12. Automatic application restart verified — PASS
13. New version launches successfully — PASS (newVersion=99.0.1 reported post-restart)
14. Settings preservation verified — PASS
15. Post-update health confirmation verified — PASS (rollbackCount=0)
16. Obsolete temporary update artifacts cleaned — PASS with NOTE (helper deletes its copy
    best-effort; leftover directory counts recorded honestly: 1 in scenario A, 3 in scenario F)

Headless channel scenarios A–D: PASS. Skip-this-version suppression (G) and Remind-me-later
suppression (H): PASS through the real WPF command path (suppression proven: feed requested,
zero notification windows; SkippedUpdateVersion / RemindLaterUntilUtc persisted in the portable
settings file). E2E cancellation: NOT RUN — the E2E channel is deliberately non-interactive;
cancellation paths are covered by unit tests T41 (download cancellation) and T29/T38
(cancellation guards). "View release notes": NOT RUN — it launches the default browser against
the production website (UpdateViewModel.OpenReleaseNotes → Process.Start UseShellExecute on the
validated trusted HTTPS ReleaseNotesUrl); in-process command wiring is covered by T64–T70.
Human-executable procedure once 1.2.2 is published: (a) launch an installed 1.2.1 build, wait
for the update notification window, click the "View release notes" hyperlink, confirm the
default browser opens https://abservers.com/tools/disk-analyzer/ and shows the 1.2.2 notes;
(b) Settings → Updates → View release notes button (uses LastReleaseNotesUrl saved by a prior
check) — same expectation. CanSkip / CanRemindLater (UpdateViewModel): confirmed dead code —
never assigned anywhere and no XAML binding references them; left unchanged per instruction
(no functional defect).

### Application test suite

`dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` — **75 passed / 0 failed / 0
skipped** (run twice: interactive PowerShell context and again as the Prepare-Release gate;
T08 deny-ACE test passes in the PowerShell context, environment-dependent in the Bash sandbox).

### Prepare-Release 1.2.2 (unsigned candidate)

First attempt: exit 4 — artifact verification failure at ZIP creation: Compress-Archive hit a
file lock on the freshly published 66 MB executable ("being used by another process") immediately
after the smoke test stopped it; transient lock race (Defender scan suspected, not proven). The
tool cleaned all its temp artifacts; no candidate directory was created; no state changed.
Retry (tools/_711_prepare_release_122_retry.out): ALL gates PASS — version consistency 1.2.2
(csproj/app.manifest/pending-release.json), git branch development + remote, production trust
key keyOrigin=prod (SPKI SHA-256 ffa87ea1…40e6, signature verified over the exact manifest
bytes BEFORE any field was trusted), authenticated production baseline 1.2.1, target strictly
newer, changelog section 3 entries, test suite 75/0/0, win-x64 profile publish (66,146,789
bytes; FileVersion 1.2.2.0; ProductVersion 1.2.2+dc3fff6…; PE x64; embedded production trust
key), smoke test (launched, stayed alive, stopped by process id), ZIP byte-identity (single
entry), checksums, manifest contract (version/checksum/size/downloadUrl correct; mandatory=false).

**Unsigned candidate READY at E:\ABServers\Deployment\DiskAnalyzer\1.2.2\ (7 files):**
- ABDiskAnalyzer-1.2.2.exe — 66,146,789 bytes — SHA-256
  D1527536EA7F33A9C0F159ACFBA361D9C571903ABDDE4C15D822557AB9C5664D
- ABDiskAnalyzer-1.2.2-win-x64.zip — 60,569,890 bytes — SHA-256
  67D7812C151091670323114EEF03FC02090AA554A2C5E2E262847FAFA707302D
- *.sha256 (2), latest.json (1,065 bytes), RELEASE-NOTES.md (1,063), RELEASE-SUMMARY.json (1,645)

All SHA-256 values independently recomputed with Get-FileHash after preparation — matching the
.sha256 files, latest.json and RELEASE-SUMMARY.json exactly. Changelog finalisation: the
documented Update-Changelog.ps1 -Release splice defect REPRODUCED exactly as recorded (empty
`## 1.2.2 - <date>` section; the 3 bullets stranded in the fresh pending block; tool-created
headings carried trailing spaces) and repaired by direct section editing to the em-dash format
`## 1.2.2 — released 2026-12-28` (1.2.1 precedent). Fixing the tool remains a DEFERRED finding.

STOPPED at the unsigned candidate per task restrictions: no production signing (Sign-Prepared-
Release.ps1 is HUMAN-OPERATOR ONLY), no uploads/staging/publication, no website modification,
no tag/GitHub release, no production key changes, server-integration gate remains disabled.

## STEP 71 — v1.2.2 critical updater UI hotfix — 2026-12-28

Real-world v1.2.0→v1.2.1 update testing exposed a production crash in the update notification
path: `System.InvalidOperationException: A TwoWay or OneWayToSource binding cannot work on the
read-only property 'ProgressValue' of type 'ABDiskAnalyzer.ViewModels.UpdateViewModel'`,
terminating at MainViewModel.NotifyUpdateAvailable (UpdateWindow.ShowDialog). Root cause:
UpdateWindow.xaml bound `ProgressBar.Value="{Binding ProgressValue}"` with no explicit mode;
WPF binds ProgressBar.Value TwoWay by default and ProgressValue has a private setter. The
XAML binding audit found this was the ONLY instance of the defect in the application. Fixes:
explicit `Mode=OneWay` on the binding (private setter and view-model design preserved); a
SECOND critical defect found by the new regression test and fixed — UpdateViewModel.CanUpdateNow
was declared but never assigned anywhere in the repository, so UpdateNowCommand.CanExecute was
permanently false and the "Update now" button was permanently disabled in 1.2.0/1.2.1; a
Phase-3 layout defect confirmed by measurement and fixed — the actions row measured 592 px
against 480 px of usable content width in the fixed 560 px window and clipped buttons (row is
now a WrapPanel with trimmed MinWidths; measured ≤ usable width after the fix). No unrelated
refactoring; existing verification and security controls unchanged.

Recorded results (all runs on the development workstation, 2026-12-28):
- `dotnet build ABDiskAnalyzer.slnx -c Release` — **0 warnings, 0 errors**.
- BEFORE-fix proof: the six new WPF runtime regression tests (T59–T63, T63 executed twice —
  DarkTheme and LightTheme) all FAIL against the original defective binding with the exact
  production exception "A TwoWay or OneWayToSource binding cannot work on the read-only
  property 'ProgressValue'" (evidence: tools/_step71_before_fix.out). The regression tests
  construct a REAL UpdateWindow on a dedicated STA thread with the production theme resources,
  exercise actual rendering/layout through dispatcher pumping, and measure the action-button
  bounds — not static XAML inspection or view-model construction alone. Synthetic data only
  (abservers.invalid URLs, in-memory manifest); no production downloads, installations or
  settings changes.
- Application suite `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` —
  **Passed: 68 / Failed: 0 / Skipped: 0** (evidence: tools/_step71_after_fix_pwsh.out), run in
  the Windows PowerShell tool context. 62 previous tests + 6 new test executions (T59–T63).
  T08 (Access-denied directory) PASSED in this context; its deny-ACE premise is the documented
  context-dependent condition recorded throughout this file — in a Bash-tool sandbox run the
  same build reported 66/1 with T08 as the only failure (evidence: tools/_step71_after_fix.out).
  T08 was NOT weakened, modified or skipped.
- T60 additionally proved the second production defect: against committed v1.2.1 source the
  "Update now" button is permanently disabled (CanUpdateNow never assigned); after the fix it
  is enabled for an UpdateAvailable outcome and the command state raises on change.
- T60 measured the actions row: 592 px before the fix (clipped at 480 px usable), fits after
  the WrapPanel conversion and MinWidth trim. T63 verified both DarkTheme and LightTheme render
  without binding exceptions. Display scaling beyond 100% is NOT verifiable on this host —
  recorded honestly; the layout is DIP-based and the WrapPanel removes the clipping mechanism.
- Version consistency: 1.2.1→1.2.2 applied via tools/Update-Version.ps1 (owner-authorized
  PATCH; numeric per-segment comparison; authenticated production baseline 1.2.1 with the RSA
  signature verified BEFORE any field was trusted; stale classification reset on the published-
  version transition). csproj Version 1.2.2, FileVersion/AssemblyVersion 1.2.2.0; app.manifest
  assemblyIdentity 1.2.2.0; tools/pending-release.json pendingVersion 1.2.2 / baselineProduction
  1.2.1. Published v1.2.1 artifacts untouched.
- Read-only production verification `tools/Test-ProductionRelease.ps1 -ExpectedVersion 1.2.1` —
  **24 checks, 0 FAIL** (evidence: tools/_step71_prod_baseline.out): production still serves the
  authenticated 1.2.1 manifest/exe/ZIP; nothing in production was modified.
- Launch smoke test: published-profile exe reports FileVersion 1.2.2.0; the application window
  realises with title "AB Disk Analyzer 1.2.2 — ABServers"; process stopped by id (stopped only
  the process this task started).
- CHANGELOG.md: 3 Fixed entries added via tools/Update-Changelog.ps1 (owner-specified
  notification-window line; Update-now-button line; one-time manual upgrade note for users on
  1.2.0/1.2.1). No drive paths or credential-like strings in any entry.
- Server-integration gate stays DISABLED; the deferred isolated Debian installer rollback
  harness was NOT restarted; no production infrastructure, signing keys, signature verification
  or update trust configuration changed. STOPPED before release-candidate preparation, signing,
  staging, publication or website modification.

## STEP 70.1 — v1.2.1 production release preparation — 2026-12-28

Application version remains 1.2.1 (no increment); development branch only. NO application source
modified in this phase (repository reconciliation, release readiness, customer-facing release
notes and release preparation only); NO production signing; NO staging/upload; NO production
website change; NO GitHub release/tag; the server-integration gate stays DISABLED; no connection to
the isolated Debian test host; the previous session's uncommitted 69B.2.9.3 corrections were
preserved and committed (1c6814a), not discarded. The full installer rollback harness was NOT
restarted (deferred per STEP 70.1 scope); all existing tests and safety mechanisms retained.

Recorded results (all runs on the development workstation, 2026-12-28):
- `dotnet build ABDiskAnalyzer.slnx -c Release` — **0 warnings, 0 errors** (tools/_701_build.out).
- Application suite `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` —
  **Passed: 62 / Failed: 0 / Skipped: 0 — Elapsed: 8.4 s** (tools/_701_app_tests.out), run in the
  Windows PowerShell tool context. T08 (Access-denied directory) PASSED in this context; T08's
  deny-ACE premise is the documented context-dependent condition recorded throughout this file
  (the preparation session's earlier run reported 61/1 with the same single environmental T08).
  The test was NOT weakened, modified or skipped; the premise is unchanged.
- Production baseline attestation (READ-ONLY HTTPS)
  `tools/Test-ProductionRelease.ps1 -ExpectedVersion 1.2.0` — **22 checks, 0 FAIL, EXIT=0**
  (tools/_701_prod_baseline.out): signature verified over the exact manifest bytes BEFORE any
  field was trusted; production EXE SHA-256
  911A520769B6FE657F505AFA9AA28778042983CD2FBA413CA40A2FF8550205B2, size 66,135,098; portable
  ZIP byte-identical to the authenticated standalone executable; the legacy production manifest
  carries no zipSha256/zipSize pair — reported as PENDING, never claimed.
- Embedded production trust key verified unchanged: keyOrigin="prod", RSA-3072, SPKI SHA-256
  ffa87ea1d68d21f9ff3a1fe2b653b357ba59eac7a6a9f127372c845c9dcc40e6 = the approved production
  fingerprint in tools/ReleaseConfiguration.ps1.
- CHANGELOG.md customer-facing 1.2.1 section: 7 bullet entries authored (2 Added, 2 Changed,
  2 Fixed, 1 Performance); Prepare-Release preflight 4 extraction contract confirmed by code
  reading (the update-manifest changelog array will be exactly these bullets).

Finding recorded (DEFERRED — release tooling intentionally NOT modified in this phase):
tools/Update-Changelog.ps1 `-Release` splice defect — the finalised version section can end up
EMPTY with its bullets pushed into the fresh pending block (empirically confirmed on a copy in the
preparation session), which would fail Prepare-Release preflight 4; battery test C5 does not cover
it (it asserts only that the heading exists and that duplicate increments are refused). Worked
around for 1.2.1 by direct section editing (the documented 1.2.0 precedent). Fix belongs to a
future release-infrastructure phase.

Phase 5 (candidate preparation) COMPLETE — `tools\Prepare-Release.ps1 -Version 1.2.1` **EXIT=0**
(evidence: tools/_701_prepare.out), run in the Windows PowerShell tool context so the preflight-6
test-suite child process inherits the deny-ACE-enforcing context:
- All preflights PASSED: version consistency (1.2.1); git branch development + remote verified;
  embedded production trust key keyOrigin="prod" fingerprint ffa87ea1…40e6; production baseline
  1.2.0 cryptographically authenticated and the target strictly newer; changelog section yielded
  exactly 7 entries; 666,790,277,120 bytes free on the deployment drive.
- Test-suite gate: **62 passed / 0 failed / 0 skipped**.
- Publish used the MANDATORY win-x64 profile: ABDiskAnalyzer.exe 66,141,667 bytes; metadata
  product='AB Disk Analyzer' company='ABServers' file version 1.2.1.0; PE machine x64 (0x8664);
  embedded production trust configuration present; launch smoke test PASSED (executable launched,
  stayed alive, stopped by process id); ZIP byte-identity verified — single entry
  ABDiskAnalyzer.exe (66,141,667 bytes).
- Candidate assembled at E:\ABServers\Deployment\DiskAnalyzer\1.2.1 — **7 files, UNSIGNED**:
  - ABDiskAnalyzer-1.2.1.exe — 66,141,667 bytes, SHA-256
    9FC2E0FB8ED3847362B311F6E7202A9E69E6C137F39FD3CA605EAD04308550E9 (independently
    recomputed and matched against the sidecar).
  - ABDiskAnalyzer-1.2.1-win-x64.zip — 60,565,665 bytes, SHA-256
    8033284786BE509FCB518EBC78FCF98654BE37778A8F292925CCFEE1745127D6 (independently
    recomputed; entry count 1).
  - latest.json — 2,409 bytes, SHA-256
    f4A178E55BAD7CB93383550287A2F751626C95E75D8202C27F5307826B1D3F96 (per RELEASE-SUMMARY);
    UTF-8 no-BOM, strict-decode OK; changelog array = exactly the 7 customer bullets; production
    URLs only (https://abservers.com/downloads/disk-analyzer/… and
    https://abservers.com/tools/disk-analyzer/); mandatory=false.
  - *.sha256 sidecars (shasum format: lowercase hex + two spaces + exact child name).
  - RELEASE-NOTES.md — customer-facing; includes the 1.1.0-and-earlier manual-installation note.
  - RELEASE-SUMMARY.json — signed=false, staged=false, published=false,
    testSuite="62 passed / 0 failed / 0 skipped", gitCommit cb1852b…, baselineAuthenticated=true.
No overwriting occurred (the candidate directory did not exist before this run; the tool assembles
in a hidden staging directory and moves into place only after all validation). Signing, staging and
publication remain separate, explicitly authorized human-operator steps.

## STEP 69B.2.9.1 complete — Native diagnostic findings, legacy manifest compatibility and apply validation — 2026-12-22 (CURRENT)

Application version remains 1.2.1 (no increment); development branch only. NO application
functionality change (application source untouched); NO production connection; NO SSH/SCP/SFTP
execution of any kind; the interrupted ABServers-Release-Test container is left COMPLETELY
UNCHANGED (its manifest, permissions and legacy staging directory are untouched — the owner's
native read-only diagnostic was the ONLY remote contact and it was owner-executed); NO
installation or service activation; NO production signing material; NO candidate generation; NO
releases or tags; NO main-branch change; NO website change; the integration gate stays DISABLED;
Step 69B.3 NOT started. All behavioral testing was confined to disposable temporary directories
on Windows; MSYS2/Windows behaviour is NOT treated as authoritative evidence of native Debian
behaviour.

Owner-reported native diagnostic findings that drove this step (read-only, owner-executed against
ABServers-Release-Test 10.0.0.149, Debian 13, Python 3.13.5): state directory root:root 0755;
existing manifest.json from the ORIGINAL interrupted installer commit e06541f; recovery evidence
0; rollback-failure entries 0; residual staging 1 found / 0 attributable; preserved legacy staging
directory /var/tmp/ab-di-stage-20261220114028; identities abresults/abdeploy/abrelease-read all
absent; STATUS-AXIS-A: CLEAN; STATUS-AXIS-B: UNKNOWN ("manifest validation: structure INVALID:
installationComplete missing or not a boolean"); bootstrap exit 1. Root causes confirmed against
the actual code and git history: the pre-fix structural validator required installationComplete
(the genuine e06541f 18-key legacy manifest was therefore rejected); e06541f created the state
directory without chmod 0700; classify_installation accepted any existing manifest as REINSTALL
without structural validation.

Recorded results (all runs on the development workstation, 2026-12-22):
- Behavioral rollback harness tools/test_installer_rollback_behavior.py — scenarios S1–S38 (new
  this step: S36 legacy 18-key e06541f manifest status semantics — recognition reported,
  INTERRUPTED-BEFORE-ATTRIBUTION verdict, partial attribution PARTIALLY-INSTALLED, foreign host /
  malformed array / contradictory marker / unknown schemaVersion all UNKNOWN, 0755 state-directory
  shape WARNING reported-only, manifest byte-identical after status, no state files created; S37
  shared validation gate — apply REFUSES malformed / foreign-host / unknown-schemaVersion manifests
  BEFORE any mutation with residual staging survival proving validation precedes reconciliation,
  positive legacy empty-attribution recovery rc=0 with LEGACY-RECOVERY classification, residual
  reconciled, manifest-preapply.json byte-identical and create-once across repeated recovery,
  final manifest current schema with schemaVersion 2, partial attribution preserved, status
  consistency; S38 marker-less legacy residual staging directory preserved through status AND
  apply, contents byte-identical, attribution never weakened, validated recovery succeeds around
  it, repeated apply green) plus the new static check "legacy-fixture-fidelity-to-e06541f" —
  extracts the actual historical key set from commit e06541f via git and proves the harness legacy
  fixture matches it exactly (GENUINE; fails closed to SIMULATED if git is unavailable). TOTAL
  434/434 checks passed — GENUINE 375/375, SIMULATED 59/59; EXIT=0 (up from 386/386 at 69B.2.8).
  ALL existing assertions retained; none weakened. tools/_69b291_behavior_full.out.
- Installer offline plan mode tools/Install-IsolatedTestHost.ps1 -Mode plan — EXIT=0, no network
  connection opened (tools/_69b291_installer_plan.out); production-IP refusal -Mode plan
  -TargetIp 10.0.0.148 — EXIT=1 fail-closed (tools/_69b291_prodrefuse.out).
- Release-automation self-test tools/Test-ReleaseAutomation.ps1 — 184/184 PASS, EXIT=0
  (tools/_69b291_release_auto.out; baseline unchanged).
- App suite `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` — 61 passed / 1 failed /
  0 skipped (T08 environmental: elevated session cannot produce access-denied; test NOT weakened;
  unchanged known condition) (tools/_69b291_app_tests.out).
- `dotnet build ABDiskAnalyzer.slnx -c Release` — 0 warnings, 0 errors (tools/_69b291_build.out).
- Python syntax validation py_compile — OK for the harness; PowerShell tokenizer parse of the
  installer — OK (2132 tokens).
- NOT RUN on Windows by design (exit 2): POSIX permission battery and watcher functional suite —
  owner-run Linux-only on the isolated test host. Skipped/failed counts are reported separately:
  1 known environmental app failure (T08), 0 harness failures, 0 release-automation failures.

Expected diagnostic output for the actual container after this correction (owner-executed, next
read-only action): STATUS-AXIS-A: CLEAN; STATUS-AXIS-B: INTERRUPTED-BEFORE-ATTRIBUTION; exit 1
(nonzero remains appropriate — the installation is NOT complete); the 0755 state-directory shape
WARNING (reported only, never changed by a read-only diagnostic); the legacy residual staging
directory /var/tmp/ab-di-stage-20261220114028 preserved with an explicit report.

## STEP 69B.2.8 complete — Active staging protection and recovery diagnostic correctness — 2026-12-20 (CURRENT)

Application version remains 1.2.1 (no increment); development branch only. NO application
functionality change (application source untouched); NO production connection; NO SSH/SCP/SFTP
execution; the interrupted ABServers-Release-Test container is left COMPLETELY UNCHANGED; NO
installation or service activation; NO production signing material; NO candidate generation; NO
releases or tags; NO main-branch change; NO website change; the integration gate stays DISABLED;
Step 69B.3 NOT started. All behavioral testing was confined to disposable temporary directories
on Windows; MSYS2/Windows behaviour is NOT treated as authoritative evidence of native Debian
behaviour. All five findings from the independent review of STEP 69B.2.7 were independently
CONFIRMED against the actual code at ea9c08c before correction; the active-staging deletion defect
was first REPRODUCED against the unfixed implementation (tools/_69b28_repro_before.out: S31
6 genuine failures at ea9c08c using the actual embedded bootstrap and staging layout), then proven
fixed (S31 fully passing). A sixth defect (Windows stdin BOM) was discovered, root-caused with
controlled probes and fixed in the same step.

Corrections implemented this step (all in the test-only installer, the native-capture library, the
harness — see CHANGELOG.md and PROGRESS.md for detail):
(1) CRITICAL active-staging protection: remote atomic-mkdir lock with live-holder kill -0 check,
stale takeover only on proof, malformed/missing holder refuses fail-closed; the executing run's
own staging directory excluded by canonical path + filesystem identity; candidates revalidated
immediately before removal; cleanup cannot race a still-running remote bootstrap after a local SSH
timeout. (2) Strict seven-rule residual attribution with the durable .ab-stage-marker binding —
symlinks, substitutions, unexpected extra contents, cross-mount candidates and unattributable
directories are PRESERVED with an explicit report, never deleted; attribution was never weakened
to remove the existing interrupted staging directory. (3) -Mode status is now GENUINELY
READ-ONLY: the bootstrap is streamed to remote /bin/sh -s over SSH stdin — no SCP/SFTP staging, no
remote mutations, no temporary remote artifacts, no self-artifacts counted as recovery evidence;
host identification, SSH auth verification, independent stdout/stderr capture and exit codes
preserved. (4) Two-axis status verdict (Axis A CLEAN/EVIDENCE × Axis B NOT-INSTALLED /
INTERRUPTED-BEFORE-ATTRIBUTION / PARTIALLY-INSTALLED / INSTALLED-VERIFIED / UNKNOWN) with full
structural manifest validation — an interrupted installation can no longer report CONSISTENT.
(5) do_apply manifest preservation: classify_installation FRESH/RECOVERY/REINSTALL, unresolved
recovery state refused, existing manifest preserved to manifest-preapply.json (0600) before any
overwrite. (6) tools/NativeCommandCapture.ps1: Windows PowerShell 5.1 fixes the Process.StandardInput
writer encoding from [Console]::InputEncoding AT Process.Start() TIME, injecting a UTF-8 BOM
(EF BB BF) into every child's stdin; saving/setting a BOM-less encoding BEFORE Start (restored in
finally) makes -StdInFilePath delivery byte-exact.

Recorded results (all runs on the development workstation, 2026-12-20):
- Behavioral rollback harness tools/test_installer_rollback_behavior.py — scenarios S1–S35 (new
  this step: S31 active staging survives reconciliation and its files remain accessible, active +
  residual staging coexist, two concurrent installation attempts, unrelated directory with a
  matching naming convention preserved, staging dir with unexpected extra contents preserved,
  symlink/filesystem substitution refused; S32 lock fail-closed behaviour including malformed and
  live-holder refusal (live-holder SIMULATED on Windows); S33 status two-axis verdicts — empty
  manifest + residual staging reports INTERRUPTED-BEFORE-ATTRIBUTION, never INSTALLED-VERIFIED,
  repeated status inspections stable, status writes no state files; S34 malformed and
  structurally invalid manifests UNKNOWN, existing attribution preserved across reinstall,
  repeated recovery attempts idempotent; S35 read-only status makes no remote staging/cleanup and
  counts no self-artifacts). Defect reproduction against unfixed ea9c08c recorded first
  (tools/_69b28_repro_before.out). TOTAL 386/386 checks passed — GENUINE 327/327, SIMULATED
  59/59; EXIT=0 (up from 332/332 at 69B.2.7). ALL existing assertions retained; none weakened.
- Native-process capture battery tools/Test-NativeProcessHandling.ps1 — 20/20 checks, EXIT=0 (up
  from 16/16): new N7 proves child stdin is closed and empty on close-only, new N8 proves the
  -StdInFilePath payload arrives byte-exact (exact length + SHA-256) with the BOM eliminated.
- Release-automation self-test tools/Test-ReleaseAutomation.ps1 — 184/184, EXIT=0 (re-run after
  the NativeCommandCapture fix; baseline unchanged).
- Application suite (tests/ABDiskAnalyzer.Tests) — 61 passed / 1 failed (T08 AccessDenied
  environmental: elevated session bypasses the deny ACE; unchanged, not weakened).
- `dotnet build ABDiskAnalyzer.slnx -c Release` — 0 warnings, 0 errors.
- Installer offline plan mode: EXIT=0 (re-verified after the BOM fix). NOT APPLIED; no connection
  was made.
- Server-side Python suites unaffected by the PowerShell-only changes (last full runs in this
  step: contract 74/0, deployment-rehearsal 142/0, disk-results-process 72/0, zip-verify 47/0,
  watcher-dispatch 16/0, watcher-cleanup 19/0, E2E-69B.2.1 155/0/1-skipped).
- POSIX permission battery and watcher functional test NOT RUN on Windows (exit 2 by design —
  owner-run on the isolated Linux test host).

Outstanding native-Linux validation items (never faked here): real POSIX ownership/mode
enforcement (simulated on Windows via fakestat seeding), real Debian behaviour of the recovery and
lock paths against the ACTUAL interrupted container (future human-executed action — recommended
order in PROGRESS.md "Next action"), real systemd semantics and the watcher functional suite
(Linux-only), E06 POSIX check, T08 non-elevated-session condition, and the native Debian
installation of the protected-results processor (INSTALLATION-PLAN.md §12/§15).

## STEP 69B.2.7 complete — Native Debian installation failure corrections — 2026-12-20

Application version remains 1.2.1 (no increment); development branch only. NO application
functionality change (application source untouched); NO production connection; NO SSH/SCP/SFTP
execution; the interrupted ABServers-Release-Test container is left COMPLETELY UNCHANGED (it was
intentionally preserved for recovery validation, which is a future human-executed action); NO
installation or service activation; NO production signing material; NO candidate generation; NO
releases or tags; NO main-branch change; NO website change; the integration gate stays DISABLED;
Step 69B.3 NOT started. All behavioral testing was confined to disposable temporary directories
on Windows; MSYS2/Windows behaviour is NOT treated as authoritative evidence of native Debian
behaviour.

Corrections implemented this step (all in the test-only installer, the native-capture library,
the harness — see CHANGELOG.md and PROGRESS.md for detail):
(1) Deprecated naive UTC timestamps eliminated: every installer timestamp now uses
datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ') — byte-identical
format, backward-compatible manifests; no warning suppression anywhere (harness static checks
enforce both facts: no `utcnow` call, exact timezone-aware expression present, no PYTHONWARNINGS
or -W ignore). This removes the DeprecationWarning that contaminated remote stderr.
(2) ALL SSH/SCP/native execution paths in tools/Install-IsolatedTestHost.ps1 rewired to the new
tools/NativeCommandCapture.ps1 (Invoke-NativeCapture): System.Diagnostics.Process with
independently captured and asynchronously drained stdout/stderr, the ACTUAL native exit code
preserved verbatim, timeout protection (fail-closed on timeout), benign remote stderr logged as
[ssh-stderr] instead of aborting, genuine nonzero remote exits still fail, $ErrorActionPreference
never weakened, SSH host identity verification (BatchMode + StrictHostKeyChecking + positive host
identification) unchanged, no credentials exposed. New battery tools/Test-NativeProcessHandling.ps1
proves the capture semantics (16/16), including a real CRT argument round-trip through
powershell.exe.
(3) Installer state directory protection: ensure_state_dir establishes root:root 0700 BEFORE the
first manifest write, refuses symlink/non-directory substitutes, repairs unsafe pre-existing state;
the manifest is written atomically (0600 temp file + os.replace + explicit chmod 0600, now FATAL
on failure instead of best-effort).
(4) Interrupted-installation recovery: reconcile_residual_staging removes ONLY staging directories
whose ownership AND shape are attributable to this installer (name pattern ab-di-stage-<digits>,
real directory not symlink, numeric uid 0, exact bootstrap.sh/modules/tests/systemd shape);
anything unattributable is PRESERVED with a WARNING and never silently discarded; reconciliation
runs before apply, rollback and cleanup and is idempotent. New read-only installer mode `-Mode
status` reports CONSISTENT / INCOMPLETE / UNKNOWN without writing any state.

Recorded results (all runs on the development workstation, 2026-12-20):
- Behavioral rollback harness tools/test_installer_rollback_behavior.py — scenarios S1–S30 (new
  this step: S28 recovery of the OBSERVED interrupted state — empty-attribution manifest seeded
  exactly as found on the test host, plus bad-name/bad-owner/bad-shape/unrelated residual staging
  dirs; attributable residuals removed, unattributable preserved with WARNING, unrelated untouched,
  second apply idempotent, recovered manifest parseable with correct timestamp format and fully
  populated attribution, status CONSISTENT after recovery; S29 status-mode verdicts — pristine
  CONSISTENT rc=0, evidence present INCOMPLETE rc=1, malformed manifest UNKNOWN rc=1, repaired
  CONSISTENT, and status writes no state files; S30 state-dir protection — regular file at the
  state path refused with "NOT a directory", file untouched, status UNKNOWN, symlink refused where
  the platform allows, apply succeeds after removal with a real state dir and 0600 manifest) plus
  three new STATIC checks (no utcnow call, exact timezone-aware expression, no warning
  suppression). The previously failing S4 check "rollback-after-failed-apply[install:always]
  :: rc=0" now PASSES (ensure_state_dir uses mkdir -p + chown + chmod rather than the stubbed
  `install` binary, so the attribution root exists even under install:always failure injection).
  TOTAL 332/332 checks passed — GENUINE 274/274, SIMULATED 58/58; EXIT=0, un-contended (up from
  300/300 at 69B.2.6). ALL existing assertions retained; none weakened.
- Native-process capture battery tools/Test-NativeProcessHandling.ps1 — 16/16 checks, EXIT=0.
- server/linux/tests/test_watcher_dispatch.py 16/16; test_watcher_cleanup.py 19/19;
  test_contract.py suite 74 passed/0 failed; test_disk_results_process.py suite 72/0;
  test_zip_verify.py suite 47/0; test_deployment_rehearsal.py suite 142/0;
  test_end_to_end_69b21.py 155 passed/0 failed/1 skipped (E06 POSIX-publication-mode is
  Linux-only by design).
- Release-automation self-test tools/Test-ReleaseAutomation.ps1 — 184/184 (baseline unchanged).
- Application suite (tests/ABDiskAnalyzer.Tests) — 61 passed / 1 failed (T08 AccessDenied
  environmental: elevated session bypasses the deny ACE; unchanged, not weakened).
- `dotnet build ABDiskAnalyzer.slnx -c Release` — 0 warnings, 0 errors.
- Installer offline plan mode: EXIT=0 (plan output includes the new read-only post-interruption
  diagnostic command). NOT APPLIED; no connection was made.
- POSIX permission battery and watcher functional test NOT RUN on Windows (exit 2 by design —
  owner-run on the isolated Linux test host).

Outstanding native-Linux validation items (never faked here): real POSIX ownership/mode
enforcement on the state directory (simulated on Windows), real Debian behaviour of the recovery
path against the ACTUAL interrupted container (future human-executed action — see PROGRESS.md
"Next action" for the recommended recovery order), real systemd semantics and the watcher
functional suite (Linux-only), E06 POSIX check, T08 non-elevated-session condition, and the
native Debian installation of the protected-results processor (INSTALLATION-PLAN.md §12/§15).

## STEP 69B.2.6 complete — Debian account creation and ACL compatibility corrections — 2026-12-20

Application version remains 1.2.1 (no increment); development branch only. NO application
functionality change (application source untouched); NO production connection; NO test-container
connection; NO SSH/SFTP execution; NO installation or service activation; NO production signing
material; NO candidate generation; NO releases or tags; NO main-branch change; NO website change;
the integration gate stays DISABLED; Step 69B.3 NOT started. The test-only installer
(tools/Install-IsolatedTestHost.ps1) was executed in OFFLINE PLAN MODE ONLY (EXIT=0) and remains
NOT APPLIED; its production refusal was re-verified (target 10.0.0.148 → REFUSED, EXIT=1). All
behavioral testing was confined to disposable temporary directories on Windows; MSYS2/Windows
permission and ACL behaviour is NOT treated as authoritative evidence of native Debian behaviour.

Corrections implemented this step (all in the test-only installer, the behavioral harness and the
stub layer — see CHANGELOG.md and PROGRESS.md for detail):
(1) CRITICAL — Debian identity creation sequence: Debian's useradd requires an explicitly
specified primary group to PRE-EXIST (it never creates one implicitly). The bootstrap now creates
identities in dependency order — ensure the abresults primary group GID 1002 before the abresults
account UID 1002/GID 1002; ensure the abrelease-read group GID 1003; ensure a valid abdeploy
primary group; then configure supplementary memberships; validate BOTH numeric identity and names;
refuse incompatible pre-existing identities, conflicting UID/GID, wrong primary groups and unsafe
adoption; track installer-created accounts/groups so rollback removes installer-created accounts
BEFORE their installer-created primary groups while pre-existing identities survive; verify by
end-state identity checks. (2) HIGH — ACL removal syntax: setfacl -x now uses the Debian-compatible
unqualified g:name form (the previous qualified g:name:--x form is rejected by Debian's setfacl).
An audit confirmed this was the only qualified removal operation (all other removals use
setfacl -b; every setfacl -m named-group call is a grant). No dependence on POSIXLY_CORRECT.
Pre-existing named-group ACL entries are accepted only when their EFFECTIVE permissions (entry AND
mask) satisfy traverse-only. (3) Harness fidelity: simulated useradd refuses missing explicitly
requested primary groups (numeric AND named); simulated groupdel refuses removing a primary group
in use; simulated setfacl enforces standard Debian removal syntax with atomic all-spec validation;
stub stdout/stderr forced LF-only (Windows text-mode stdout emits CRLF when piped and Git Bash
command substitution strips only trailing newlines, so internal CRs contaminated installer-parsed
values and tripped the installer's CORRECT fail-closed shape checks on a simulation artifact);
identity seeding now keeps the Debian passwd/groups GID invariant; a new identity call log proves
rollback ordering.

Recorded results (all runs on the development workstation, 2026-12-20):
- Behavioral rollback harness tools/test_installer_rollback_behavior.py — scenarios S1–S27
  (new this step: S22 stub fidelity [useradd primary-group requirement, groupdel primary-in-use
  refusal, setfacl removal-syntax atomic validation], S23 conflicting primary GID refused, S24
  incorrect existing primary group — apply AND rollback both fail closed, S25 primary-group
  rollback ordering proven via the identity call log, S26/S27 invalid effective-ACL entries
  refused by the effective-permission gate): TOTAL 300/300 checks passed — GENUINE 242/242,
  SIMULATED 58/58; EXIT=0, un-contended. ALL existing assertions retained; none weakened. The S24
  rollback expectation was CORRECTED to fail-closed (do_rollback runs preflight first, so refusing
  an inconsistent identity state with preserved recovery evidence is the only safe outcome).
- server/linux/tests/test_watcher_dispatch.py 16/16; test_watcher_cleanup.py 19/19;
  test_contract.py suite 74 passed/0 failed; test_disk_results_process.py suite 72/0;
  test_zip_verify.py suite 47/0; test_deployment_rehearsal.py suite 142/0;
  test_end_to_end_69b21.py 155 passed/0 failed/1 skipped (E06 POSIX-publication-mode is
  Linux-only by design).
- Release-automation self-test tools/Test-ReleaseAutomation.ps1 — 184/184 (baseline unchanged).
- Application suite (tests/ABDiskAnalyzer.Tests) — 61 passed / 1 failed (T08 AccessDenied
  environmental: elevated session bypasses the deny ACE; unchanged, not weakened).
- `dotnet build ABDiskAnalyzer.slnx -c Release` — 0 warnings, 0 errors.
- Installer offline plan mode: EXIT=0. Production-target refusal (10.0.0.148): REFUSED, EXIT=1.
- POSIX permission battery and watcher functional test NOT RUN on Windows (exit 2 by design —
  owner-run on the isolated Linux test host).

Outstanding native-Linux validation items (never faked here): real POSIX ACL enforcement
(setfacl stubbed), real identity separation and kernel permission enforcement (fake identity DB —
including the Debian useradd/groupadd primary-group semantics now simulated by S22), real systemd
semantics and the watcher functional suite (Linux-only), E06 POSIX check, T08 non-elevated-session
condition, and the native Debian installation of the protected-results processor (future
human-executed action; INSTALLATION-PLAN.md §12/§15).

## STEP 69B.2.5 complete — fresh-installation directory initialization, ACL preservation and failure-suppression corrections — 2026-12-20

Application version remains 1.2.1 (no increment); development branch only. NO application
functionality change (application source untouched); NO production connection; NO test-container
connection; NO SSH/SFTP execution; NO installation or service activation; NO production signing
material; NO candidate generation; NO releases or tags; NO main-branch change; NO website change;
the integration gate stays DISABLED; Step 69B.3 NOT started. The test-only installer
(tools/Install-IsolatedTestHost.ps1) was executed in OFFLINE PLAN MODE ONLY (EXIT=0) and remains
NOT APPLIED; its production refusal was re-verified (target 10.0.0.148 → REFUSED, EXIT=1). All
behavioral testing was confined to disposable temporary directories on Windows; MSYS2/Windows
permission and ACL behaviour is NOT treated as authoritative evidence of native Debian behaviour.

Corrections implemented this step (all in the test-only installer, the behavioral harness and the
stub layer — see CHANGELOG.md and PROGRESS.md for detail):
(1) CRITICAL — fresh installation directory initialization: the installer bootstrap now creates
the chroot parent chain parent-first (root /srv/sftp/abdeploy root:root 0755; staging parents
abdeploy:abdeploy 0750 with 2750+default-ACL requests area), validates any PRE-EXISTING parents
without silently normalising or loosening them, fails closed on incompatible pre-existing state,
and records every installer-created directory in dirs-created for rollback. (2) Staging-parent
ACL preservation: the complete original ACL of each staging parent is captured BEFORE modification;
rollback distinguishes installer-added grants from pre-existing grants and restores the exact
original state (pre-existing traverse grants preserved, never removed). (3) Directory ownership and
permission restoration is numeric-UID/GID-first (not name-dependent), so restored ownership survives
identity-name changes. (4) Failure-suppression corrections: required restoration failures are never
silent — every phase verifies end state, records durable rollback-failures evidence naming the
failed operation, and exits nonzero; intentionally retained non-empty installer-created directories
are distinguished from genuine failures; the phase-0 baseline gate now distinguishes a VERIFIED
no-op rollback (no baseline AND no apply-recorded restoration state) from a lost/destroyed
baseline (fail closed). (5) SSH readiness documented in server/linux/INSTALLATION-PLAN.md §16 —
key-based authentication mandatory, host-key TOFU via accept-new with out-of-band fingerprint
verification, no production credential involved; no connection was established or authorized.

Recorded results (all runs on the development workstation, 2026-12-20):
- Behavioral rollback harness tools/test_installer_rollback_behavior.py — scenarios S1–S21
  (new this step: S11 fresh missing staging parents, S12 correct pre-existing parents, S13
  incompatible pre-existing fail-closed, S14 pre-existing traverse ACL grants preserved, S15
  restrictive mask restored mask-last, S16 numeric ownership (restoration SIMULATED — Windows has
  no os.chown), S17 getfacl capture failure, S18 setfacl failure after probe, S19 phase-4 directory
  removal failure, S20 two full install/rollback cycles, S21 unrelated staged artefact byte-identical
  after rollback): TOTAL 255/255 checks passed — GENUINE 227/227, SIMULATED 28/28; EXIT=0.
  No existing assertion was weakened; the S9 setfacl injection was RE-CALIBRATED (fresh tracked
  staging parents are removed as expected absence, so the injection now seeds the production M-2
  shape with pre-existing untracked parents — the exact configuration where phase 5 must revoke an
  installer-added traverse grant).
- server/linux/tests/test_watcher_dispatch.py 16/16; test_watcher_cleanup.py 19/19;
  tests/test_contract.py suite 74 passed/0 failed; test_disk_results_process.py suite 72/0;
  test_zip_verify.py suite 47/0; test_deployment_rehearsal.py suite 142/0;
  test_end_to_end_69b21.py 155 passed/0 failed/1 skipped (E06 POSIX-publication-mode is
  Linux-only by design).
- Release-automation self-test tools/Test-ReleaseAutomation.ps1 — 184/184 (baseline unchanged).
- Application suite (tests/ABDiskAnalyzer.Tests) — 61 passed / 1 failed (T08 AccessDenied
  environmental: elevated session bypasses the deny ACE; unchanged, not weakened).
- `dotnet build ABDiskAnalyzer.slnx -c Release` — 0 warnings, 0 errors.
- Installer offline plan mode: EXIT=0. Production-target refusal (10.0.0.148): REFUSED, EXIT=1.

Outstanding native-Linux validation items (never faked here): real POSIX ACL enforcement
(setfacl stubbed), real identity separation and kernel permission enforcement (fake identity DB),
real systemd semantics and the watcher functional suite (Linux-only), E06 POSIX check, T08
non-elevated-session condition, and the native Debian installation of the protected-results
processor (future human-executed action; INSTALLATION-PLAN.md §12/§15).

## STEP 69B.2.4 complete — final pre-installation corrections — 2026-12-19

Application version remains 1.2.1 (no increment), work on development only. No production
connection, upload, trigger, signing or publication occurred; no production account or
permission change was made; nothing installed, enabled or published; no permanent OS change;
no SSH/SFTP connection occurred and neither Linux server (production or test container) was
accessed; no release candidate, tag or release was created; server-integration gate stays
DISABLED (its default); no website change; Step 69B.3 NOT started. The test-only installer
(tools/Install-IsolatedTestHost.ps1) was executed in OFFLINE PLAN MODE ONLY (EXIT=0) and
remains NOT APPLIED. All behavioral testing was confined to disposable temporary directories;
MSYS2/Windows permission and ACL behaviour is NOT treated as authoritative evidence of native
Debian behaviour.

- **Corrections delivered this step (independent owner-review findings):**
  (1) CRITICAL — watcher test function dispatch: the t0_sentinel_survival_and_refusal_gate()
  signature mismatch in server/linux/tests/test_watcher_functional.py (zero parameters while
  the dispatcher calls every registered test with test_fn(timeout)) is corrected, and the NEW
  platform-independent regression suite server/linux/tests/test_watcher_dispatch.py (16
  checks) verifies EVERY registered watcher test function against the dispatcher's real call
  shape using genuine inspect.signature().bind() — not py_compile — on any platform, without
  Linux, root, systemd or installation. (2) HIGH — rollback failure handling in
  tools/Install-IsolatedTestHost.ps1 do_rollback(): required restoration failures are now
  collected and reported (durable rollback-failures state file) instead of suppressed with
  || true; independent recovery actions continue where safe; incomplete rollback exits nonzero
  with recovery evidence preserved; cleanup cannot destroy required recovery evidence (refuses
  while evidence exists); original ACLs — INCLUDING pre-existing directory ACLs destroyed by
  the apply-time normalisation — are recorded BEFORE the destructive operation, restored and
  verified by end state (new rollback phase 2b); original systemd enabled/active states and
  memberships are verified; expected absence is distinguished from actual failure;
  already-restored state remains idempotent. NEW behavioral failure-injection coverage:
  harness scenario S9 (per-restoration-operation failure injection, 5 rules + controls) and
  S10 (original ACL restoration: replaced file + pre-existing directory ACLs). (3) MEDIUM —
  artifact ownership and cleanup: watcher functional-test cleanup removes only artifacts
  demonstrably belonging to the current invocation (file identity + expected content recorded
  and verified before removal), preserves unexpectedly replaced or modified artifacts and
  reports the conflict, and final request publication uses atomic no-replace semantics; the
  NEW behavioral suite server/linux/tests/test_watcher_cleanup.py (19 checks) covers existing
  destination request, unexpected artifact replacement, unexpected artifact modification and
  successful normal cleanup.
- **Tests actually executed on this Windows host (2026-12-19):**
  - `dotnet build ABDiskAnalyzer.slnx -c Release` → **0 warnings, 0 errors**.
  - Application test suite (`dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`)
    → **61 passed / 1 failed / 0 skipped**. The single failure is **T08**, the documented
    environment-sensitive elevated-session case; reported as outstanding, test NOT weakened
    or skipped (see the T08 category below).
  - Behavioral rollback harness (`py -3 tools/test_installer_rollback_behavior.py`, run
    SEQUENTIALLY per the S5B contention lesson) → **GENUINE 158/158, SIMULATED 25/25,
    TOTAL 183/183 checks passed, EXIT=0** (scenarios S1–S10; the 106-check baseline grew by
    the new S9/S10 coverage).
  - Watcher dispatch suite → **16/16**; watcher cleanup suite → **19/19**.
  - Server contract suite → **74 / 0**; protected results processor suite → **72 / 0**;
    portable-ZIP verification suite → **47 / 0**; deployment rehearsal suite → **142 / 0**.
  - End-to-end 69B.2.1 behavioral suite → **155 passed / 0 failed / 1 skipped** (the skip
    is E06 posix-publication-mode, Linux-only by design).
  - Release-automation self-test (`tools\Test-ReleaseAutomation.ps1`) → **184 tests |
    PASS 184 | FAIL 0 | UNKNOWN 0 | SKIPPED 0**.
  - Installer offline plan mode → **EXIT=0**; production-target refusal (Web-Server /
    10.0.0.148) → **EXIT=1** as required.
- **Tests using system-command substitutes:** every installer-bootstrap check in the
  behavioral harness exercises the ACTUAL extracted bootstrap shell code, but the
  system commands it invokes are isolated disposable substitutes (systemctl, useradd/groupadd,
  userdel/groupdel, gpasswd, id/getent, setfacl/getfacl, runuser/setpriv) backed by the
  in-process fake state/identity/ACL stores (tools/rollback_harness_stubs.py). Substitute
  behaviour is reported per check (GENUINE vs SIMULATED) and is NOT authoritative evidence of
  native Debian behaviour.
- **Native Debian-only outstanding checks (never faked here, printed by the harness):** real
  POSIX ACL enforcement; real identity separation and kernel permission enforcement
  (abdeploy vs abresults); real systemd unit semantics and the REAL watcher functional suite
  (server/linux/tests/test_watcher_functional.py); the POSIX permission battery
  (server/linux/tests/test_posix_permissions.py — exit 2 on non-POSIX by design); E06
  posix-publication-mode skip; native Debian installation of the protected-results processor
  and systemd templates remains a future human-executed action (INSTALLATION-PLAN.md §12/§15).
- **Windows T08 non-elevated confirmation:** T08_AccessDenied requires a NON-elevated Windows
  session (an elevated token's membership bypasses the deny ACE the test installs); confirmed
  environmental in this elevated session — the test is unchanged and the confirmation is
  owner-executed on a non-elevated session.

## STEP 69B.2.3 complete — installer correctness, artifact preservation and rollback integrity — 2026-12-19

Application version remains 1.2.1 (no increment), work on development only. No production
connection, upload, trigger, signing or publication occurred; no production account or
permission change was made; nothing installed, enabled or published; server-integration gate
stays DISABLED (its default); no SSH/SFTP connection occurred and no Linux server (production
or test container) was accessed; the test-only installer (tools/Install-IsolatedTestHost.ps1)
was executed in OFFLINE PLAN MODE ONLY (EXIT=0; production Web-Server/10.0.0.148 correctly
refused, EXIT=1) and remains NOT APPLIED. All behavioral testing was confined to disposable
temporary directories; no Windows account, permission, service or system directory was
modified. MSYS2/Windows permission and ACL behaviour is NOT treated as authoritative evidence
of native Debian behaviour.

- **Defect corrections delivered this step (tools/Install-IsolatedTestHost.ps1 bootstrap):**
  (1) CRITICAL watcher-test scratch staging — server/linux/tests/test_watcher_functional.py
  previously staged artifacts by copying from a root-owned 0700 scratch file that abdeploy
  could never traverse; the submitting identity now creates its own artifact through an
  exclusive writer under umask 0027 + noclobber, no world-readable permissions are produced
  and the scratch area stays root-only/private. (2) HIGH artifact preservation — the first
  backup of an installation baseline is never overwritten by re-installs (baseline-pointer
  sentinel), staging writes use noclobber, and rollback verifies every replaced file still
  has a verified baseline backup before any destructive action. (3) CRITICAL rollback
  restoration ordering — full installation-state attribution tracking (pre-existing paths
  with original owner/group/mode/ACL/content-hash, original unit enabled+active states,
  membership grants); integrity verified before destructive actions; replaced files restored
  with their original ownership; only installer-created artifacts removed; original unit
  enabled states restored; only installer-added memberships revoked; repeated rollbacks are
  idempotent; any non-zero rollback writes durable recovery evidence and preserves all state;
  cleanup refuses while recovery evidence exists (repair-first resolution semantics). Backup
  entry naming additionally made drive-letter safe (Win32 rejects ':' inside file names).
- **NEW behavioral rollback harness (tools/test_installer_rollback_behavior.py +
  tools/rollback_harness_stubs.py):** exercises the ACTUAL installer bootstrap extracted
  from the installer's here-string, in disposable temporary directories, with isolated
  system-command substitutes. Scenarios S1–S8: clean install/rollback/cleanup; adoption of
  pre-existing identities; baseline-backup preservation across re-installs; six
  failure-injection rules; missing/damaged baseline backup fail-closed; unexpected-
  modification fail-closed with repair-then-succeed; cleanup refusal on unresolved evidence;
  idempotent repeated rollback. Every check is classified GENUINE / SIMULATED /
  OUTSTANDING-NATIVE-LINUX.
- **Windows-side verification of Step 69B.2.3 (2026-12-19, this host):**
  - `dotnet build ABDiskAnalyzer.slnx -c Release` → **0 warnings, 0 errors**.
  - Application test suite (`dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`)
    → **61 passed / 1 failed / 0 skipped**. The single failure is **T08**, the documented
    environment-sensitive elevated-session case (an elevated token's membership bypasses the
    deny ACE the test installs); reported as outstanding, test NOT weakened or skipped.
  - Behavioral rollback harness (`py -3 tools/test_installer_rollback_behavior.py`, run
    alone) → **GENUINE 81/81, SIMULATED 25/25, TOTAL 106/106, EXIT=0**. (One earlier run
    executed concurrently with the release-automation battery produced a single S5B apply-rc0
    failure; the scenario passes in isolation and the suite is 106/106 when run un-contended.)
  - Release-automation self-test (`tools\Test-ReleaseAutomation.ps1`) → **184 tests |
    PASS 184 | FAIL 0 | UNKNOWN 0 | SKIPPED 0** (exit 0).
  - Server contract suite → **74 / 0**; protected results processor suite → **72 / 0**;
    portable-ZIP verification suite → **47 / 0**; deployment rehearsal suite → **142 / 0**.
  - End-to-end 69B.2.1 behavioral suite → **155 passed / 0 failed / 1 skipped** (the skip
    is E06 posix-publication-mode, Linux-only by design).
  - POSIX permission battery: NOT RUN on this Windows host (exit 2 by design); remains
    owner-run Linux-only (server/linux/LINUX-TESTING.md).
  - Watcher functional test: NOT RUN on this Windows host (exit 2 by design — requires
    Linux, root and the installed isolated test host).
  - Installer offline plan mode → **EXIT=0** with the correct full plan; production-target
    refusal (Web-Server / 10.0.0.148) → **EXIT=1** as required.
- **OUTSTANDING native-Linux validation (printed by the harness, never faked here):** real
  POSIX ACL enforcement (setfacl stubbed; MSYS/NTFS ACL behaviour is not authoritative);
  real identity separation and kernel permission enforcement (fake identity DB only); real
  systemd unit semantics and the REAL watcher functional suite; E06 posix-publication-mode;
  T08 requires a non-elevated Windows session; native Debian installation of the protected
  results processor and systemd templates remains a future human-executed action
  (INSTALLATION-PLAN.md).

## STEP 69B.2.2 complete — isolated test installer readiness review and hardening — 2026-12-19

Application version remains 1.2.1 (no increment), work on development only. No production
connection, upload, trigger, signing or publication occurred; no production account or
permission change was made; nothing installed, enabled or published; server-integration gate
stays DISABLED (its default). No Linux server (production or test container) was accessed
during this step; the test-only installer (tools/Install-IsolatedTestHost.ps1) was executed
in OFFLINE PLAN MODE ONLY (-Mode plan, EXIT=0) and remains NOT APPLIED; no SSH/SFTP connection
occurred.

- **Installer corrections delivered this step (tools/Install-IsolatedTestHost.ps1):**
  systemd activation hardened — the ab-disk-results-writer.path watcher is explicitly
  enabled and started immediately after installation, any enablement/activation failure is
  fatal, the watcher is positively verified active AND enabled, and the oneshot service's
  successful completion is verified with systemd exit-status semantics (systemd Result=
  success AND ExecMainStatus=0); installation can no longer report success with an inactive
  watcher; rollback/cleanup behavior is preserved (the abresults supplementary-group
  membership grant is recorded for rollback). Readiness audit corrections: requests-area
  normalisation every run (2750 abdeploy:abrelease-read, setgid + default ACL d:g::r--),
  fatal traverse ACLs, phase-boundary manifest writes, watcher checks in the verify phase,
  test_watcher_functional.py added to the required-test list, setpriv added to the
  preflight command list. Offline plan mode verified: EXIT=0, correct plan output, correct
  refusal of production Web-Server 10.0.0.148.
- **NEW watcher functional test (server/linux/tests/test_watcher_functional.py):** proves
  AUTOMATIC processing through the actual monitored requests directory — it never invokes
  the processor manually (only read-only systemctl queries); it stages a genuine candidate
  signed with the installed disposable TEST private key AS abdeploy, submits the request
  atomically, waits a bounded timeout for the automatic terminal result, verifies requestId
  correlation, PASS state and published 0640/abrelease-read mode, reuses the full
  earned-PASS assertion, and proves a request-only submission can never yield a terminal
  PASS. Fail-closed gates: non-Linux or non-root → exit 2 (NOT RUN); missing prerequisites
  → exit 1 (listing every failure).
- **Trust-compatibility regression coverage:** the end-to-end suite now generates a FOURTH
  disposable keypair (RSA-4096) and proves key-size independence — an earned PASS under the
  4096-bit anchor, and a 4096-signed candidate is refused under a foreign 3072-bit anchor.
  No production signing material was accessed or used; all keys are disposable test keys.
- **T08 cause (documented, test NOT weakened):** T08_AccessDenied applies a deny ACE for the
  current user and asserts ErrorCount >= 1; this session runs ELEVATED (confirmed via
  `net session`), and an elevated token's membership bypasses the deny ACE, so no
  access-denied condition ever arises. The failure is environmental, not a code defect; the
  test is left exactly as written.
- **Windows-side verification of Step 69B.2.2 (2026-12-19, this host):**
  - `dotnet build ABDiskAnalyzer.slnx -c Release` → **0 warnings, 0 errors**.
  - Application test suite (`dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`)
    → **61 passed / 1 failed / 0 skipped**. The single failure is **T08**, the documented
    environment-sensitive elevated-session case (cause above). No WPF or application source
    was changed in this step (changes are tools\ + server\linux\ + docs only).
  - Release-automation self-test (`tools\Test-ReleaseAutomation.ps1`) → **184 tests |
    PASS 184 | FAIL 0 | UNKNOWN 0 | SKIPPED 0** (exit 0).
  - Server contract suite (`py -3 -I tests/test_contract.py`) → **74 / 0**.
  - Protected results processor suite (`py -3 -I tests/test_disk_results_process.py`) →
    **72 / 0**.
  - Portable-ZIP verification suite (`py -3 -I tests/test_zip_verify.py`) → **47 / 0**.
  - Deployment rehearsal suite (`py -3 -I tests/test_deployment_rehearsal.py`) → **142 / 0**.
  - End-to-end 69B.2.1 behavioral suite (`py -3 -I tests/test_end_to_end_69b21.py`) →
    **155 / 0 / 1 skipped** (the skip is E06 posix-publication-mode, Linux-only by design;
    149 → 155 checks with the new RSA-4096 section).
  - POSIX permission battery: NOT RUN on this Windows host (exit 2 by design); remains
    owner-run Linux-only (server/linux/LINUX-TESTING.md).
  - Watcher functional test: NOT RUN on this Windows host (exit 2 by design — requires
    Linux, root and the installed isolated test host); becomes executable once the owner
    installs the isolated test host.
  - Installer offline plan mode (`tools\Install-IsolatedTestHost.ps1 -Mode plan`) →
    **EXIT=0** with the correct full plan (six test suites staged including
    test_watcher_functional.py; requests-area normalisation; watcher validation; refusal of
    production Web-Server / 10.0.0.148).
- **Remaining Linux-only testing:** the POSIX permission battery; the watcher functional
  test (all three tests W01–W13); E06 posix-publication-mode; the owner-executed run of all
  suites on the isolated Debian container. Nothing here claims Linux compatibility beyond
  what has actually been executed.

## STEP 69B.2.1 complete — critical verification-integration corrections — 2026-12-19

Application version remains 1.2.1 (no increment), work on development only. No production
connection, upload, trigger, signing or publication occurred; no production account or
permission change was made; nothing installed, enabled or published; server-integration gate
stays DISABLED (its default). No Linux server (production or test container) was accessed
during this step; the test-only installer (tools/Install-IsolatedTestHost.ps1) was GENERATED
but NOT EXECUTED.

- **The original defect (STEP 69B.2, found by independent review):** a behavioral test
  created a temp request directory holding ONLY a structurally valid request JSON (no EXE,
  no ZIP, no latest.json, no .sig, no baseline) and the actual protected processor exited 0
  and published a protected PASS result for BOTH validation and rehearsal. A request-only
  result must never be authoritative.
- **Behavioral evidence the defect is fixed (end-to-end suite, real processor entry point,
  real disposable fixture bytes, isolated temp dirs):** `server/linux/tests/
  test_end_to_end_69b21.py` → **149 checks passed / 0 failed / 1 skipped** (the skip is
  E06 posix-publication-mode, Linux-only by design). The suite proves, against the REAL
  processor, that: a valid request with no artifacts CANNOT pass; a valid rehearsal request
  with no artifacts CANNOT pass; missing executable/ZIP/manifest/signature CANNOT pass; an
  invalid signature CANNOT pass; a modified artifact CANNOT pass; a request-hash mismatch
  CANNOT pass; a missing validation worker CANNOT pass; a missing rehearsal worker CANNOT
  pass; forged staging evidence CANNOT pass; a historical request-only PASS cannot authorize
  progression; a previous candidate's PASS cannot authorize another release; an actual valid
  disposable signed release CAN pass; an actual successful rehearsal CAN pass; a failed
  rehearsal invokes rollback; a failed rollback CANNOT pass; an interrupted operation CANNOT
  pass; duplicate operations do not repeat work; the service command line supplies the
  required arguments; and protected results are readable by the authorized reader. The
  actual verification and rehearsal engines are NOT mocked away in the success paths.
- **Windows-side verification of Step 69B.2.1 (2026-12-19, this host):**
  - `dotnet build ABDiskAnalyzer.slnx -c Release` → **0 warnings, 0 errors**.
  - Application test suite (`dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`)
    → **61 passed / 1 failed / 0 skipped**. The single failure is **T08** ("Access-denied
    directory is reported, scan continues — ErrorCount >= 1"), the documented
    environment-sensitive elevated-session case: this session runs elevated (IsAdmin=True),
    so no access-denied directory is ever encountered. It is NOT a regression — no WPF or
    application source was changed in this step (changes are tools\ + server\linux\ only).
  - Release-automation self-test (`tools\Test-ReleaseAutomation.ps1`) → **184 tests |
    PASS 184 | FAIL 0 | UNKNOWN 0 | SKIPPED 0** (exit 0).
  - Server contract suite (`py -3 -I tests/test_contract.py`) → **74 / 0**.
  - Protected results processor suite (`py -3 -I tests/test_disk_results_process.py`) →
    **72 / 0**.
  - Portable-ZIP verification suite (`py -3 -I tests/test_zip_verify.py`) → **47 / 0**.
  - Deployment rehearsal suite (`py -3 -I tests/test_deployment_rehearsal.py`) → **142 / 0**.
  - End-to-end 69B.2.1 behavioral suite (`py -3 -I tests/test_end_to_end_69b21.py`) →
    **149 / 0 / 1 skipped** (deterministic across three consecutive runs).
  - POSIX permission battery: NOT RUN on this Windows host (exit 2 by design); remains
    owner-run Linux-only (server/linux/LINUX-TESTING.md).
- **Corrections made in this step (all fail-closed):** request-only PASS eliminated
  (processor lifecycle PENDING → RUNNING → actual operation → authoritative evidence →
  PASS/FAIL/UNKNOWN, every missing dependency fails closed); trusted artifact validation
  (server/linux/ab_trusted_validation.py — signature verified over exact manifest bytes
  before any field is trusted; RSA-3072/PSS-SHA256 via `cryptography` or system openssl,
  fail closed if neither is available; bounded reads enforced DURING the read; symlinks
  refused; staged files never executed or imported); the processor now invokes the REAL
  deployment-rehearsal engine (a syntactically correct request is insufficient); failure-path
  rollback is exception-safe with bounded streaming copies (256 MB MemoryMax compatible) and
  bounded retry for transient OS-level locks — this also fixes a real robustness defect the
  E2E suite exposed: a freshly written EXE can be transiently locked by Windows Defender
  (`PermissionError: WinError 32`), which previously abandoned the failure-restore path
  ~27 % of runs (repro: 11/40); after the bounded-retry fix the repro is 40/40 rollback-OK
  and the E2E suite is deterministic. A lock that PERSISTS beyond the retry budget still
  yields an explicit failure note, so "a failed rollback never produces PASS" is unchanged.
  Systemd unit templates now supply every required argument (--requests-dir/--store-dir),
  the trusted interpreter path, isolated mode, all trusted modules, publication group and
  file mode. Windows Get-ExternalStageEvidence requires exact correlation (workflow identity,
  pending version, candidate hashes, request ID, expected operation, ZIP inclusion policy,
  authenticated baseline identity); historical request-only PASS records are rejected; server
  contract schemaVersion 1 → 2 (the client rejects schema-1 server results by shape).
- **Remaining Linux-only testing:** the POSIX permission battery (PP13a/PP13b transition
  from BLOCKED to PASS once the processor is installed on a test server); E06 posix-
  publication-mode (skipped on Windows); the owner-executed run of all suites on the isolated
  Debian container (commands in server/linux/LINUX-TESTING.md). Nothing here claims Linux
  compatibility beyond what has actually been executed.

## STEP 69B.2 complete — authenticated ZIP validation, protected results processing, deployment rehearsal — 2026-12-19

Application version remains 1.2.1 (no increment), work on development only. No production
connection, upload, trigger, signing or publication occurred; no production account or
permission change was made; nothing installed, enabled or published; server-integration
gate stays DISABLED (its default). No Linux server (production or test container) was
accessed during this step.

- **Windows-side verification of the Step 69B.2 tooling (2026-12-19, this host):**
  - `dotnet build ABDiskAnalyzer.slnx -c Release` → **0 warnings, 0 errors**.
  - Application test suite (`dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`)
    → **62 passed / 0 failed / 0 skipped**.
  - Server contract suite (`py -I server/linux/tests/test_contract.py`) → **73 / 0**
    (PB3/PB5 SKIP on Windows by design; the owner's Linux run records 76/0).
  - Portable-ZIP verification suite (`py -I server/linux/tests/test_zip_verify.py`) →
    **47 / 0** (ZV01–ZV15).
  - Protected results processor suite
    (`py -I server/linux/tests/test_disk_results_process.py`) → **66 / 0**.
  - Deployment rehearsal suite (`py -I server/linux/tests/test_deployment_rehearsal.py`)
    → **142 / 0**.
  - Release-automation self-test (`tools\Test-ReleaseAutomation.ps1`) → **184 / 184
    PASS** (was 180; new WF23/WF24 external-stage authoritative-evidence gating and
    HV1/HV2 historical-updater compatibility proof against the ACTUAL released v1.2.0
    updater source extracted from historical commit
    7085a129382fe567cf5e9c735fa6caa880ba2919 — the harness fails closed if that commit
    is absent; it is present locally).
  - POSIX permission battery: NOT RUN on this Windows host (exit 2 by design); remains
    owner-run Linux-only (server/linux/LINUX-TESTING.md).
  - HV1/HV2 PROVE (not assume) that the optional authenticated zipSha256/zipSize
    manifest fields are tolerated by the released client: the exact released v1.2.0
    updater source is extracted from the historical commit and exercised against the
    new manifest shape. No official production candidate was prepared during 69B.2.
- **Remaining Linux-only tests:** the POSIX permission battery (PP13a/PP13b transition
  from BLOCKED to PASS once the processor is installed on a test server) and the
  owner-executed contract/battery confirmation run on the isolated Debian container.

## Owner-executed Linux confirmation of the COMMITTED harness — 2026-12-19

- **OWNER-EXECUTED Linux results against the UNMODIFIED committed harness from 5368566
  (2026-12-19, isolated Debian container ABServers-Release-Test, IP 10.0.0.149,
  Debian 13.8, Python 3.13.5, unprivileged Proxmox LXC, ZFS-backed storage, functional
  POSIX ACL):**
  - Server contract suite, executed as an unprivileged user:
    `python3 -I server/linux/tests/test_contract.py` → **76 passed — 0 failures**.
  - POSIX permission battery, executed as root:
    `sudo -H python3 -I server/linux/tests/test_posix_permissions.py` →
    **47 passed — 0 failures — 2 BLOCKED**. The two BLOCKED lines are PP13a/PP13b: the
    production results processor (`ab-disk-results-process.py`) does not exist yet and the
    results-writer systemd unit is not installed — these are ACCURATE pre-installation
    status reports, not harness defects (INSTALLATION-PLAN.md §12 documents the processor
    as a future integration dependency, deliberately not fabricated).
  - This CONFIRMS the committed harness corrections from STEP 69B.1.4 behave correctly on
    real Linux. The earlier 44/1 result recorded below was produced on a temporarily
    corrected LOCAL copy and is preserved verbatim as history; it is superseded for
    current-state purposes by this 47/0/2-BLOCKED run of the committed harness.
- **STEP 69B.2** (authenticated portable ZIP validation, protected server results
  processing, deployment rehearsal) completed the same day as repository development and
  isolated testing only — final Windows-side results recorded in the CURRENT section
  above; no server installation occurred, version stays 1.2.1.

## Owner-executed Debian findings incorporated; protected-results infrastructure finalized (STEP 69B.1.4) — 2026-12-19

Application version remains 1.2.1 (no increment), NO application source file was modified,
work on development only. No production connection, upload, trigger, signing or
publication occurred; no production account or permission change was made; nothing
installed, enabled or published; no permanent accounts created; no website change was
made; server-integration gate stays DISABLED (its default); Step 69B.2 NOT started.

- **OWNER-EXECUTED Linux test results (2026-12-19, isolated Debian 13.8 LXC release-
  testing environment — hostname ABServers-Release-Test, IP 10.0.0.149, Python 3.13.5,
  unprivileged Proxmox LXC, ACL support confirmed, numeric UID/GID switching and
  ownership switching confirmed, clean baseline snapshot taken by the owner):**
  - Server contract suite, executed as an unprivileged user:
    `python3 -I server/linux/tests/test_contract.py` → **76 passed — 0 failures**.
  - POSIX permission battery, executed as root:
    `sudo -H python3 -I server/linux/tests/test_posix_permissions.py` →
    **44 passed — 1 failure** (PP13 results-writer systemd template verification:
    "ab-disk-results-writer.service: Command /opt/abservers/scripts/ab-disk-results-
    process.py is not executable: No such file or directory") — the owner ran a
    **TEMPORARILY corrected local copy** of the harness; the fixes below were applied
    to that copy during the owner's session.
- **Harness corrections committed by this task (owner-executed Debian findings, all
  eight task sections):**
  1. Duplicate directory creation removed (`os.makedirs(staging_root)` /
     `os.makedirs(staging)` after the recursive `os.makedirs(requests_dir)` raised
     FileExistsError on Linux before any permission assertion ran); the complete
     production-mirroring hierarchy is still created.
  2. `getfacl` initialized via `shutil.which("getfacl")` (it was referenced
     uninitialized — NameError on every ACL comparison); its absence is now a NOT RUN
     gate (exit 2), alongside the existing setfacl/setpriv gates. getfacl's own numeric
     output is preferred where the environment maps no names; named qualifiers (group AND
     user) are normalized back to numeric ids via the system databases.
  3. Staging-root ownership corrected to mirror the owner-confirmed environment exactly:
     chroot root + results parent root:root 0755; BOTH staging parents
     UID_UPLOADER:GID_UPLOADER 0750; requests UID_UPLOADER:GID_READ 2750; results area
     UID_WRITER:GID_READ 2750; published result files UID_WRITER:GID_READ 0640. ACLs are
     applied after base ownership/permissions.
  4. The unrelated application's staged artifact is now a REAL file, created AS the
     uploader with the production 0640 UID_UPLOADER:GID_UPLOADER shape; PP8h/PP8i verify
     its existence/shape and the uploader's own read access (positive control) before any
     unauthorized-access test references it. EVERY negative permission assertion
     (PP3–PP9e incl. PP8g's inner read check) now requires a specific PERMISSION denial
     (EACCES/EPERM) via `access_denied()` — a missing file, a command error or an
     unrelated execution failure can never count as a passing denial.
  5. systemd verification split into distinct checks: PP13a (static unit validation via
     `systemd-analyze verify` — findings concerning ONLY the documented missing future
     processor are reported BLOCKED, never suppressed-as-pass and never counted; ANY
     other finding is a hard failure; tool absent → BLOCKED) and PP13b (installed-service
     readiness: a probe battery proves the readiness evaluator fails on missing and on
     non-executable targets; pre-installation the absent processor is reported BLOCKED —
     it is absent BY DESIGN per INSTALLATION-PLAN.md §12 and is never fabricated; once
     the unit IS installed, an absent/non-executable ExecStart target is a hard failure).
     BLOCKED lines are reported status, never counted as passes, and never affect the exit
     code on their own. No dummy production processor was created and no executable was
     fabricated to force a result.
- **Claude-executed verification on this Windows host (2026-12-19):**
  - `dotnet build ABDiskAnalyzer.slnx -c Release` — **0 warnings, 0 errors.**
  - `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` → **62 passed — 0 failed.**
  - `py -I server/linux/tests/test_contract.py` → **73 checks passed — 0 failures**
    (PB3/PB5 correctly report SKIP on this non-POSIX host).
  - `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1`
    → **180 tests | PASS 180 | FAIL 0 | UNKNOWN 0 | SKIPPED 0** (exit 0; every retained
    scenario re-run — none removed, no security assertion weakened).
  - POSIX permission battery → **NOT RUN on this Windows host (exits 2 by design; no
    POSIX environment available).** Recorded as NOT RUN here, never as a pass.
- **IMPORTANT — the corrected COMMITTED harness has NOT yet been run on Linux.** The
  owner's 44/1 result above was produced on a temporarily corrected LOCAL copy; these
  committed corrections require a fresh owner-executed Linux run to be confirmed. Exact
  commands and expected outcomes are documented in server/linux/LINUX-TESTING.md.
- **Scope confirmation:** no production signing material touched, no production SFTP/HTTPS
  connection, no production account/permission change, nothing installed, enabled or
  published; no permanent accounts created; no website change was made; application
  version remains 1.2.1; Step 69B.2 is NOT started (assessment/planning only — see
  server/linux/INSTALLATION-PLAN.md §13).

## Linux permission harness corrections and reconciliation exit codes (STEP 69B.1.3) — 2026-12-19

Release tooling + server\linux\ tests + documentation only: application version remains
1.2.1 (no increment), NO application source file was modified, work on development only.
No production connection, upload, trigger, signing or publication occurred; no production
account or permission change was made; nothing installed or enabled; server-integration
gate stays DISABLED (its default); no website change was made; Step 69B.2 NOT started.

- **Claude-executed release-automation self-test (2026-12-19, final official run):**
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1` →
  **180 tests | PASS 180 | FAIL 0 | UNKNOWN 0 | SKIPPED 0**. Suite expanded 178 → 180
  with JR16 (authoritative correlated FAIL result → exit 1) and JR17 (a COMPLETED journal
  never exits 0 on local transfer alone, even with a correlated PASS in the result store).
  JR assertions corrected per the reconciliation exit-code contract (exit 0 is reserved
  for applicable authoritative verification success): JR2/JR3/JR5/JR10/JR13/JR14/JR15
  now expect 3 (unresolved/pending external evidence), JR12 expects 1 (confirmed SHA-256
  integrity mismatch), JR1/JR11 remain 0 (authoritative PASS). No scenario was removed
  and no security assertion was weakened.
- **Claude-executed application suite (2026-12-19):**
  `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 62 — Failed: 0 — Skipped: 0**. No application source was modified by this task.
- **Build (2026-12-19):** `dotnet build ABDiskAnalyzer.slnx -c Release` —
  **0 warnings, 0 errors.**
- **Claude-executed server contract tests (2026-12-19, Windows, Python 3.13.14):**
  `py -I server/linux/tests/test_contract.py` → **73 checks passed — 0 failures**
  (PB3/PB5 correctly report SKIP on this non-POSIX host). The owner's independent Linux
  verification of this suite (76 applicable checks, 2026-12-18) is external; not repeated here.
- **POSIX permission battery (server/linux/tests/test_posix_permissions.py) — NOT RUN
  on this Windows host (exits 2 by design; no WSL/Linux available).** The two Linux
  harness defects fixed by this task (ABDA_LIB_DIR initialization; setpriv supplementary-
  group policy) plus the ACL harness review (numeric getfacl normalization, default-ACL
  inheritance proof PP7f/PP7g/PP7h, preservation loop PP14, trusted-module provenance
  PP0g) are implemented and compile-verified; they require a POSIX host with root, setpriv
  and setfacl to actually execute. Exact Linux commands and expected outcomes are
  documented in server/linux/LINUX-TESTING.md. Recorded as NOT RUN here, never as a pass.
- **Scope confirmation:** no production signing material touched, no production SFTP/
  HTTPS connection, no production account/permission change, nothing installed, enabled
  or published; GitHub Actions NOT enabled and no workflow file created (the PROPOSED
  workflow exists only as a design block in LINUX-TESTING.md); no website change was
  made; application version remains 1.2.1.

## Linux test portability, final recovery corrections and website roadmap (STEP 69B.1.2) — 2026-12-18

Release-automation tooling + server\linux\ library/tests + documentation only: application
version remains 1.2.1 (no increment), NO application source file was modified, work on
development only. No production connection, upload, trigger, signing or publication
occurred; no production account or permission change was made; nothing installed or
enabled; server-integration gate stays DISABLED (its default); no website change was made.

- **Claude-executed release-automation self-test (2026-12-18, final official run):**
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1` →
  **178 tests | PASS 178 | FAIL 0 | UNKNOWN 0 | SKIPPED 0** (disposable fixture repos
  under an isolated temp directory). Suite expanded 174 → 178 with SR21–SR22 (durable
  per-requestId correlation records: every staging run writes its own independent,
  never-deleted record under {workspace}\correlation\ so a later operation can no longer
  destroy an earlier operation's identity; absence is never success, malformed records are
  never trusted) and WF21–WF22 (interrupted-staging crash-window recovery: a COMPLETED
  journal whose identity matches the current candidate resumes at server-validation
  WITHOUT repeating the upload; contradictory journal evidence pauses at the stage gate —
  nothing is inferred, no upload repeats automatically). All 174 pre-existing tests
  retained. One test-FIXTURE correction was made during development (not a weakening):
  the first full run scored 176/178 because WF21/WF22 seeded a 13-stage workflow state
  that claimed the 'sign' stage completed without carrying the signing-receipt evidence
  the STEP 69A.2 evidence map requires, so the fail-closed gate correctly truncated the
  state at 'sign' and masked the crash-window path under test. Both fixtures now create
  a synthetic SIGNING-RECEIPT.txt and seed its hash (mirroring the passing WF20 pattern);
  no assertion was weakened and the evidence-map enforcement is untouched. Re-run: 178/178.
- **Claude-executed application suite (2026-12-18):**
  `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 62 — Failed: 0 — Skipped: 0**. No application source was modified by this task.
- **Build (2026-12-18):** `dotnet build ABDiskAnalyzer.slnx -c Release` —
  **0 warnings, 0 errors.**
- **Claude-executed server contract tests (2026-12-18, Windows, Python 3.13.14):**
  `py -I server/linux/tests/test_contract.py` → **73 checks passed — 0 failures**
  (expanded from 68 with the PB publication-portability group; PB3/PB5 correctly report
  SKIP on this non-POSIX host — they require an unprivileged POSIX account / POSIX
  enforcement and are exercised on Linux, never fabricated as passes here).
- **POSIX permission battery (server/linux/tests/test_posix_permissions.py) — NOT RUN
  on this host (no WSL/Linux available; exits 2 by design).** The battery was reworked
  for realistic production portability: protected-area read access is demonstrated
  through POSIX ACLs (setfacl/getfacl) on the documented abrelease-read design
  (traverse-only ACL entries on the staging parents, setgid requests directory, default
  ACL on uploads), numeric identities via setpriv only, no permanent OS accounts created;
  unavailable tooling reports NOT RUN. Exact commands for the future Linux run are in the
  harness docstring. Recorded as NOT RUN, never as a pass.
- **Scope confirmation:** no production signing material touched, no production SFTP/
  HTTPS connection, no production account/permission change, no live trigger created,
  nothing installed, enabled or published; no website change was made — the website
  automation roadmap (phases 69B.2/69B.3/69B.4/69C/70) is recorded as DESIGN ONLY in
  ROADMAP.md, RELEASE-AUTOMATION.md §4a and RELEASE-MANAGER-GUIDE.md §7; Step 69B.2 is
  NOT started and requires a new explicit authorization.

## Protected results permissions, rehearsal correlation and recovery corrections (STEP 69B.1.1) — 2026-12-18

Release-automation tooling + server\linux\ library/tests + documentation only: application
version remains 1.2.1 (no increment), NO application source file was modified, work on
development only. No production connection, upload, trigger, signing or publication
occurred; no production account or permission change was made; nothing installed or
enabled; server-integration gate stays DISABLED (its default).

- **Claude-executed release-automation self-test (2026-12-18, official re-run after the
  JR13 harness-assertion correction):**
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1` →
  **174 tests | PASS 174 | FAIL 0 | UNKNOWN 0 | SKIPPED 0** (disposable fixture repos
  under an isolated temp directory). Suite expanded 166 → 174 with JR11–JR15 (evidence-
  based reconciliation: authoritative-result correlation, remote hash verification,
  absence/mismatch/cross-operation all stay UNKNOWN), MG9 (IncludeZip propagation +
  missing-ZIP refusal before remote traffic), SR19–SR20 (independent rehearsal request
  correlation; end-to-end ZIP identity propagation). All 166 pre-existing tests retained.
  One test-correctness correction was made during development (not a weakening): the
  first full run scored 173/174 because JR13's original assertion matched the substring
  "MISSING remotely" anywhere in the output — but that phrase is legitimately emitted as
  a finals note when nothing is staged, so it fired on the empty-remote case rather than
  on a foreign-result leak. The assertion was replaced with the phrase emitted ONLY on a
  confirmed authoritative identity match ("matches the journal identity exactly"); the
  intended property (a foreign requestId never authorizes) is now tested more precisely
  and all other JR13 assertions were retained. Re-run: 174/174.
- **Claude-executed application suite (2026-12-18):**
  `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 62 — Failed: 0 — Skipped: 0** in the NTFS-deny-ACE-enforcing PowerShell
  tool context (the known Bash-tool-sandbox environment artifact on T08 is unchanged;
  see the STEP 69B.1 section below). No application source was modified by this task.
- **Build (2026-12-18):** `dotnet build ABDiskAnalyzer.slnx -c Release` —
  **0 warnings, 0 errors.**
- **Claude-executed server contract tests (2026-12-18, Windows, Python 3.13.14):**
  `py -I server/linux/tests/test_contract.py` → **68 checks passed — 0 failures**
  (expanded from 52: publication permission policy, store-lock serialization and the
  concurrency lifecycle checks CC1–CC6e).
- **POSIX permission battery (server/linux/tests/test_posix_permissions.py) — NOT RUN
  on this host (no WSL/Linux available).** The harness was rewritten (correct setpriv
  invocation — the previous version duplicated `--reuid` and never configured
  supplementary groups; it now verifies the identity switch succeeded before accepting a
  negative permission test, so a setpriv launch failure can never count as a successful
  permission-denied test; no permanent OS accounts are created; unavailable root-
  dependent tests report NOT RUN). Exact commands for the future Linux run:
  `python3 -I server/linux/tests/test_posix_permissions.py` as root inside an isolated
  Linux environment (it self-skips with exit code 2 / NOT RUN otherwise). Recorded as
  NOT RUN, never as a pass.
- **Scope confirmation:** no production signing material touched, no production SFTP/
  HTTPS connection, no production account/permission change, no live trigger created,
  nothing installed, enabled or published; the protected-results architecture
  (abresults:abrelease-read 2750 directory, 0640 published files via the umask-proof
  publication policy in ab_result_store.py) remains PROPOSED — deployment is a future
  human action. M-2 is RESOLVED from the owner's production inventory (staging modes
  0750/0640 documented as PRESERVED, never loosened).
  `/opt/abservers/scripts/ab-disk-results-process.py` is documented as a FUTURE
  integration dependency (INSTALLATION-PLAN.md §12) — deliberately NOT implemented and
  no PASS-producing stub was fabricated.

## Protected server status infrastructure (STEP 69B.1) — 2026-12-18

Release tooling + new version-controlled server\linux\ components only: application
version remains 1.2.1 (no increment), NO application source file was modified, work on
development only. Every claim below was executed against the committed working-tree
state on 2026-12-18. No production connection, upload, trigger, signing or publication
occurred; production remains 1.2.0; server-side infrastructure is PROPOSED, NOT
installed; the server-integration gate stays DISABLED (its default) until a human
enables it after installation.

- **Claude-executed release-automation self-test (2026-12-18):**
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1` →
  **166 tests | PASS 166 | FAIL 0 | UNKNOWN 0 | SKIPPED 0** (disposable fixture repos
  under an isolated temp directory, cleaned after the run).
  Suite expanded 138 → 166 with SR1–SR18 (protected server status client: disabled-by-
  default gate, identity correlation, operation separation, malformed/oversized refusal,
  legacy informational-only, bounded polling) and JR1–JR10 (interrupted staging journal:
  unresolved journal blocks staging, INTENT positive-proof clearing, human reconciliation
  quarantine, forged-state refusal, full recovery chain without duplicates). All 138
  pre-existing tests retained and passing.
- **Claude-executed application suite (2026-12-18):**
  `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 62 — Failed: 0 — Skipped: 0** when run from a context that ENFORCES NTFS
  deny ACEs (Windows PowerShell tool context). **Context-dependent environment finding
  (recorded honestly, not a product defect):** when the same command is run from the
  Bash tool's sandbox context it reports 61/62 — T08 (AccessDenied scan errors) fails
  there because that context accepts deny-ACE writes but does NOT ENFORCE them
  (verified with identical probe scripts: the denied directory is BLOCKED / Win32 error 5
  via the PowerShell context, but enumeration SUCCEEDS via the Bash context; the deny ACE
  is present on disk either way). The scan engine's error path is correct (FindFirstFileW
  error 5 → ErrorCount ≥ 1); no application source was modified by this task. A second
  observation from the enforcing context, recorded as an environment note only: restoring
  an ACL with SetAccessControl(originalAcl) did not remove a previously applied deny ACE
  there (cleanup of the denied directory then failed with UnauthorizedAccessException);
  the test harness's TestData.Wipe() clears deny ACEs so no residue remains in the test
  data tree (verified clean).
- **Build (2026-12-18):** `dotnet build ABDiskAnalyzer.slnx -c Release` —
  **0 warnings, 0 errors.**
- **Claude-executed server contract tests (2026-12-18, Windows, Python 3.13.14):**
  `py -I server/linux/tests/test_contract.py` → **server-contract checks passed: 52 —
  failures: 0** (RC request contract, SP path/name safety, RS result-store lifecycle, IN
  intake classification, LG legacy trigger compatibility). Runs on Windows via the
  isolated (`-I`) flag; no third-party packages.
- **POSIX permission battery — NOT RUN on this host (no WSL/Linux available):**
  server/linux/tests/test_posix_permissions.py enforces live owner/mode access control
  and cannot execute on Windows. Exact commands for the future Linux run (also recorded
  in the test's docstring):
  `sudo python3 -m venv /tmp/abda-posix-venv` (optional; stdlib-only) then
  `python3 -I server/linux/tests/test_posix_permissions.py` as root inside an isolated
  Linux environment (it self-skips with exit code 2 / NOT RUN otherwise — verified: run
  on this Windows host it printed the NOT RUN report and exited 2, which is recorded as
  NOT RUN, never as a pass).
- **Scope confirmation:** no production signing material touched, no production SFTP/
  HTTPS connection, no live trigger created, no production service modified, no files
  deleted on any server, nothing published; the protected-results architecture
  (/srv/sftp/abdeploy/results/disk-analyzer/, proposed `abresults` UID 1002) is
  documented as PROPOSED in server/linux/INSTALLATION-PLAN.md with the permission matrix
  and M-1..M-5 missing-production-information flags; systemd templates in
  server/linux/systemd/ are NOT installed.

## Release-tooling hardening (STEP 69A.2) — 2026-12-18 (CURRENT)

Release-tooling hardening only: application version remains 1.2.1 (no increment), no
application source file was modified, work on development only. Every change below is
covered by NEW behavioral regression tests run end-to-end against fixture repos with
disposable in-memory signing keys and mocked sftp; no security assertion was weakened
and every pre-existing test was retained.

- **Claude-executed release-automation self-test (2026-12-18):**
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1` →
  **138 tests | PASS 138 | FAIL 0 | UNKNOWN 0 | SKIPPED 0.** Suite expanded 115 → 138
  with WF15–WF20 (resume identity-evidence preservation across consecutive resumes;
  candidate-exe replacement invalidating build onward; evidence-map enforcement — a
  claimed stage without its identity evidence is invalidated; IncludeZip-preference drift
  invalidating staging onward; a fully forged state file cannot establish success; the
  staging gate refusing a non-interactive session), RS1–RS9 (signing-receipt parser
  fail-closed battery — deleted / missing-field / duplicated-field / non-64-hex /
  failed-verification receipts all rejected; uppercase-hash cross-check; post-signing
  candidate change blocking; ISE-host signing refusal) and TP13–TP20 (`-Strict`
  production verification: full-positive control, tampered candidate manifest/signature
  escalating WARNING→FAIL, absent candidate escalating four NOT RUN evidence rows→FAIL,
  product-page links outside the disk-analyzer directory and missing links escalating
  WARNING→FAIL, bare relative href resolution, expected-version PENDING/FAIL semantics).
  All 115 pre-existing tests retained and passing. No production connection, upload,
  trigger or signing occurred; fixtures use file:/// and dead-port seams only.
- **Harness-fixture defect found and fixed during this cycle (not a product defect):**
  the first harness run failed 22 WF/RS tests because the new
  `New-EvidenceWorkflowFixture` helper did not return its `Args` property, so every
  managed-run test invoked Manage-Release.ps1 without -ProjectRoot/-Workspace/
  -PendingStatePath. Fixed in tools\Test-ReleaseAutomation.ps1; the re-run above is the
  authoritative result.
- **Claude-executed application suite (2026-12-18):**
  `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 62 — Failed: 0 — Skipped: 0 — Elapsed: 9.9 s** (T08 PASSED in this session).
  Build: `dotnet build ABDiskAnalyzer.slnx -c Release` — 0 warnings, 0 errors. No
  application source file was modified by this task.
- **Confirmed defects and their root causes (all corrected):**
  (1) Get-CandidateInfo invoked Test-UpdateManifest.ps1 WITHOUT -TrustKeyPath, so the
  child always failed parameter binding and EVERY candidate signature check silently
  reported FAIL (approval always blocked, readiness row always FAIL) — the trust key is
  now passed explicitly (seam-resolved), so both the production default and the
  -TrustKeyPath override work. (2) The old Get-SigningReceipt parser kept the production
  signing tool's "<-- production deployment authorization value" annotation inside the
  checksum value, so every legitimate production receipt reported a spurious MISMATCH —
  the parser now recognises the supported format exactly and fails closed (null) unless
  every required hash field appears exactly once with exactly 64 hex characters and the
  receipt's own verification line reports PASS. (3) The approval summary cross-checked
  only the manifest hash — it now cross-checks ALL FOUR receipt hashes (manifest,
  executable, ZIP, detached signature) against the artifacts on disk NOW; a missing
  artifact is a blocking MISMATCH, never a pass. (4) Test-ProductionRelease.ps1 accepted
  any well-shaped manifest ZIP URL and only filename-matched product-page links — in
  production mode the manifest ZIP URL must now BE the canonical production ZIP URL
  (exact match) and product-page links must resolve EXACTLY to the canonical EXE/ZIP
  URLs (userinfo/query/fragment/non-default-port rejected); both candidate manifest and
  candidate detached signature are now compared byte-for-byte against the downloaded
  production bytes, and all four candidate evidence rows are MANDATORY under -Strict
  (missing evidence escalates to FAIL, never silently successful). (5) Guided-workflow
  resume destroyed its own drift-detection evidence — the state rebuild zeroed every
  identity field, so the FIRST resume could never fire an invalidation check; recorded
  identity fields now survive structurally valid resumes of the same target version, an
  evidence map makes each identity-bearing stage require its identity field, external-
  confirmation stages are stripped from claimed completions on EVERY resume, and
  signing-receipt identity drift plus -IncludeZip preference drift now invalidate the
  affected stages and everything downstream. (6) Invoke-SignAction now refuses to run
  inside the Windows PowerShell ISE host (the ISE script pane cannot reliably deliver an
  interactive masked password to the child signing process) — fail closed, refusal
  recorded in release-history.jsonl, with an ABDA_SIMULATE_ISE_HOST seam exercised by
  RS9.
- **Production state:** unchanged and untouched by this task — nothing was prepared,
  signed, staged, validated, deployed, tagged, merged or published; production remains
  1.2.0.

## Release-tooling corrections (STEP 69A.1) — 2026-12-18

Release-tooling correction only: application version remains 1.2.1 (no increment), no
application source file was modified, work on development only. An independent source
review of a2d83cc confirmed defects in the release-management tooling; all were fixed
and covered by NEW behavioral regression tests (end-to-end fixture runs, never
source-text pattern matching).

- **Claude-executed release-automation self-test (2026-12-18):**
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1` →
  **115 tests | PASS 115 | FAIL 0 | UNKNOWN 0 | SKIPPED 0.** Suite expanded 96 → 115
  with WF1–WF14 (fail-closed guided workflow: pending external confirmation pauses the
  workflow and is never recorded as success; resume never repeats a completed staging
  upload or duplicates a pending trigger; dependency-aware invalidation for changed
  EXE / manifest / ZIP / signature identities, changed source commit and changed
  production baseline; corrupt-state quarantine; readiness FAIL blocking; strict
  verify-published) and TP8–TP12 (canonical portable-ZIP download URL contract,
  fail-closed URL-shape rejection, bounded ZIP decompression, embedded-exe mismatch
  rejection, positive control). All 96 pre-existing tests retained and passing. No
  production connection, upload, trigger or signing occurred; fixtures use file:/// and
  dead-port seams only.
- **Claude-executed application suite (2026-12-18):**
  `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 61 — Failed: 1 — Skipped: 0 — Elapsed: 8.3 s.** The single failure is
  **T08** ("Access-denied directory is reported, scan continues — ErrorCount >= 1 (was
  0)"), the documented environment-sensitive test: this session's token was verified
  ELEVATED (WindowsPrincipal.IsInRole(Administrator) = True) and an elevated session
  token bypasses a deny ACE, so the test's premise does not hold — the identical failure
  mode is recorded in earlier elevated-session runs below. No application source file
  was modified by this task, so the failure cannot originate from these tooling changes.
  T08 was not modified, weakened or skipped. Build: 0 warnings, 0 errors.
- **Confirmed defects and their root causes (all corrected):**
  (1) Guided workflow was NOT fail-closed for external outcomes — the server-validation,
  rehearsal-request and rehearsal-confirm stages recorded success on PENDING results;
  they now record a de-duplicated PENDING request, state the Step 69B integration
  limitation and PAUSE with exit code 3 (WF1/WF2/WF4). (2) Resume trusted saved state —
  dependency-aware invalidation now revalidates every recorded identity (pending version,
  source commit, production baseline, EXE/manifest/signature/ZIP SHA-256) and cuts the
  completed list at the EARLIEST drifted stage, invalidating downstream authorizations
  (WF5–WF10); corrupt state is quarantined and the workflow restarts fresh (WF11).
  (3) verify-candidate / verify-signed could pass with a MISSING candidate/signature —
  root cause: Get-ReleaseStatus.ps1 exits 0 when the candidate is merely PENDING (it is
  a diagnostic tool by design); the guided stages now add their own fail-closed
  existence checks (caught by WF8 during this correction cycle). (4) Standalone CLI
  actions now return meaningful exit codes (0 success / 1 failure / 2 unknown action /
  3 halted-pending-external-confirmation); readiness FAIL rows block preparation and
  production-verification failure propagates (WF12). (5) Production ZIP verification had
  no canonical URL contract — one shared URL builder now produces exactly
  https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-<v>-win-x64.zip and
  rejects every non-approved shape fail-closed; ZIP decompression is bounded and the
  embedded exe must match the authenticated standalone executable's size + SHA-256
  (TP8–TP12). (6) verify-published now resolves the intended target version itself and
  verifies STRICTLY: an older or unexpected production baseline cannot count as success
  (WF13/WF14). (7) Child-process stdout buffering could hide interactive prompts —
  Invoke-ChildTool now streams child output so prompts and exit codes stay separate.
- **Production state:** unchanged and untouched by this task — the authenticated
  production manifest reports 1.2.0 over read-only HTTPS; nothing was prepared, signed,
  staged, validated, deployed, tagged, merged or published.

## Release-management consolidation (STEP 69A) — 2026-12-18 (CURRENT)

- **Owner-executed application suite (project owner, NON-ELEVATED session — NOT executed
  by Claude):** `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 60 — Failed: 0 — Skipped: 0 — Elapsed: 8.2 s.** T08 PASSED in the owner's
  session (the documented environment-sensitive deny-ACE premise holds in a non-elevated
  session). This run predates the addition of T58 (version-banner regression), which is
  why it counts 60 rather than 62. Recorded accurately as owner-reported; the historical
  environment-sensitive runs below are preserved unchanged.
- **Owner manual validation (project owner):** confirmed 13 feature areas successful —
  hierarchy display, connector lines, chevrons, hierarchy-preserving sorting, filtering,
  both themes, root Created column, connection-line preference, settings persistence,
  About update button, friendly update-frequency labels, update version comparison.
- **Claude-executed application suite (2026-12-18, after T58 was added):**
  `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 62 — Failed: 0 — Skipped: 0 — Elapsed: 9.2 s.** T58 renders as two PASS
  lines (banner version matches authoritative assembly + manifest identity; harness banner
  source contains no hardcoded version literal). Build: 0 warnings, 0 errors.
- **Claude-executed release-automation self-test (2026-12-18):**
  `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1` →
  **96 tests | PASS 96 | FAIL 0 | UNKNOWN 0 | SKIPPED 0.** Suite expanded 73 → 96 with
  MG1–MG8 (Manage-Release.ps1 manager surface, approval gates, history, guided-workflow
  resume), TP1–TP7 (Test-ProductionRelease.ps1 HTTPS verification, fail-closed
  authentication, size caps, temp-dir cleanup), Z1–Z5 (Stage-Release.ps1 -IncludeZip ZIP
  preflight and upload) and PR1–PR3 (path/CWD compatibility: spaces in path, System32
  working directory, isolated history). All 73 pre-existing tests retained and passing.
  No production connection, upload, trigger or signing occurred.
- **Defects found and fixed by the new tests (all real, all corrected):**
  (1) Manage-Release.ps1 `Invoke-ChildTool` leaked the child process's stdout into its
  return value (PowerShell function-output accumulation), so exit-code comparisons and
  `[int]` casts misbehaved — child stdout is now captured, echoed to the host, and only
  the exit code is returned; (2) `Manage-Release.ps1 -ListActions` printed menu KEYS
  (01–16) instead of the working `-Action` NAMES — it now prints both; (3)
  ReleaseConfiguration.ps1 overwrote `$script:RepoRoot` unconditionally, silently
  defeating the `-ProjectRoot` isolation seam of callers that pre-set it (Manage-Release,
  Test-ProductionRelease) — the library now honors a caller-provided root
  (`if (-not $script:RepoRoot)`). The fixture harness (MG8) caught defect (3) by
  reporting the REAL repository's version/branch inside a fixture run.
- **Owner-reported production state cross-checked read-only:** the authenticated
  production manifest reports version 1.2.0 over HTTPS; the repository csproj version is
  1.2.1 (pending). No production artifact was modified, staged, signed or deployed by
  any Step 69A activity.

## v1.2.1 hierarchy, connector lines and UI fixes — unit suite (2026-12-18)

- **Command:** `dotnet build ABDiskAnalyzer.slnx -c Release` → **0 warnings, 0 errors.**
- **Command:** `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release` →
  **Passed: 59 — Failed: 1 — Skipped: 0 — Elapsed: 8.6 s** (after the connector/chevron
  visual refinement pass added T57; the earlier same-day run before T57 existed was
  58/1 with the same single T08 failure).
- The single failure is **T08** ("Access-denied directory is reported, scan continues —
  ErrorCount >= 1 (was 0)"), the documented environment-sensitive test: an elevated
  session token bypasses a deny ACE, so the test's premise does not hold. T08 was not
  modified, weakened or skipped.
- New hierarchy regression tests added in this cycle (tests\ABDiskAnalyzer.Tests\TestsHierarchy.cs):
  - **T47** Hierarchy-preserving sorting (§16 A–E, H, J, U): root stays at top, children
    under actual parents, sibling groups sorted independently, duplicate names under
    different parents stay distinct, node identity stable across sorts. PASS
  - **T48** Continuation-flag invariant (§16 F, G) across default/expanded/filtered/
    collapsed/depth-limited/descending states. PASS
  - **T49** Collapsed folders hide descendants; expanding restores exactly them (§16 I). PASS
  - **T50** Filtering keeps ancestor context; clearing restores expansion state (§16 K, L). PASS
  - **T51** Folder removal updates the live tree in place (§16 M). PASS
  - **T52** Root creation timestamp real; unknown dates render as em dash (§16 N, O). PASS
  - **T53** Connection-line setting persists; legacy settings default to enabled (§16 P, Q). PASS
  - **T54** Update-frequency friendly labels; enum serialization stays numeric (§16 R). PASS
  - **T55** About window Check-for-updates action initialization (§12/§16 S). PASS
  - **T56** Large deep synthetic structure (8 801 nodes): invariants hold, rebuilds stay
    responsive (§16 T). PASS
  - **T57** Connector/chevron rendering contract (added by the visual refinement pass):
    real pixels via RenderTargetBitmap on an STA thread — chevron stroke ink present for
    collapsed (right-facing apex) and expanded (down-facing apex) rows, absent for
    childless rows; every guide stroke composites to the source alpha once (a doubled
    stroke would be ~112 vs 64 — the old defect); T-junction row composites once; guide
    columns sit on the parent-chevron lattice P(k)=k·18+10; guide/glyph separation bands
    empty; connectors-disabled still draws the chevron; expansion hit target restricted
    to the chevron strip (IsChevronTargetX contract). PASS
- A product defect found by the new tests and fixed: DirectoryExplorerViewModel.Rebuild
  treated the unfiltered view as fully expanded, flattening the whole tree regardless of
  expansion state. Descent is now governed by expansion state (plus ancestor-of-match
  while filtering), so collapsed folders hide descendants and Collapse All works.
- **Release-automation self-test:** `tools\Test-ReleaseAutomation.ps1` →
  **73 tests | PASS 73 | FAIL 0 | UNKNOWN 0 | SKIPPED 0** (2026-12-18).

## v1.2.0 update system — unit suite (2026-12-18)

- **Command:** `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`
- **Result (2026-12-18, staging-automation correction task):**
  **Passed: 49 — Failed: 0 — Skipped: 0 — Elapsed: 8.2 s.** T08 PASSED in this run
  (this session's token was verified ELEVATED — WindowsPrincipal IsInRole(Administrator)
  = True — confirming the documented environment-sensitive nature of T08's deny-ACL
  premise; the test was not modified, weakened or skipped). No application source file
  was modified by that task (only tools\ and documentation).
- **Result (after the production trust key was installed and T45 was corrected):**
  **Passed: 48 — Failed: 0 — Skipped: 0 — Elapsed: 7.3 s**
- **Result (2026-12-17, after the release-automation hardening added T46):**
  **Passed: 49 — Failed: 0 — Skipped: 0 — Elapsed: 7.8 s** (build: 0 warnings, 0 errors)
- **Result (2026-12-17, final release-readiness verification — two consecutive runs):**
  **Passed: 49 — Failed: 0 — Skipped: 0 — Elapsed: 8.0 s / 8.3 s** (build: 0 warnings,
  0 errors). T08 PASSED in both runs. The T08 elevated-session environment failure
  recorded earlier in this file did NOT reproduce in this session; the test was not
  modified, weakened or skipped — its deny-ACL premise is unchanged. T08 remains
  environment-sensitive: an elevated token can bypass a deny ACE, so the failure mode
  (if it ever recurs) is environmental, not a code regression.
- **Result (2026-12-17, staging-hardening verification session): Passed: 48 — Failed: 1**
  — the single failure is T08 ("ErrorCount >= 1 (was 0)"), observed consistently in two
  consecutive runs. This session's token was verified ELEVATED (WindowsPrincipal
  IsInRole(Administrator) = True; High Mandatory Level), matching the documented
  environment-sensitive precondition under which T08's deny-ACL premise does not hold.
  No application source file was modified in that task (git status showed only the
  tools\ release-automation files), so the failure cannot originate from those changes;
  T08 was not modified, weakened or skipped. Recorded honestly per the documentation duty.
- **T45 correction (2026-12-17):** the user generated, cryptographically verified and
  installed the permanent production trust key (PUBLIC key only, `keyOrigin="prod"`,
  RSA-3072 — see `src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml`, header
  "Generated: 2026-12-17 02:31:24 UTC"). T45 previously asserted the historical EMPTY
  placeholder state (test-origin AND no material); those two assertions are obsolete and
  were REPLACED — nothing was removed, skipped or suppressed. T45 now independently
  verifies: the embedded resource really contains a valid RSA-3072 SPKI public key with
  `keyOrigin="prod"` (parsed from the app assembly resource; no private key touched);
  the E2E gate stays shut for the embedded production key; and each gate condition has
  its own case — empty test-origin material (shut), malformed/empty injected material
  (shut, never verifies a signature), injected non-test origin (shut), unknown origin
  (shut), valid disposable TEST key (open). The argument-parsing contract checks are
  unchanged. The gate logic itself (UpdateE2EChannel.IsEnabled) was NOT weakened: it
  still requires test origin AND non-empty material.
- **Earlier result (2026-12-16, placeholder state):** 47 passed / 1 failed — the single
  failure was T08, a PRE-EXISTING ENVIRONMENT ISSUE under elevated sessions (a deny-ACL
  is ineffective for an elevated token, so the test's premise does not hold there); it
  passed in the non-elevated 48/48 run after the signing-tools password-confirmation fix.
  See the v1.1.0 sections below for the elevated-session history.
- Update-system coverage (T35–T45) uses only injected fake HTTP handlers (no network),
  in-memory disposable RSA keys generated by the harness, and isolated temp/test-data
  directories. The active development executable and any production release were never
  replaced or modified; T44 launches only the test-bin copy of the apphost as its own
  child process and stops nothing but that child. T45 reads only the PUBLIC trust key
  embedded in the app assembly; the production private key is never accessed and its
  password is never requested.

| ID | Test | Result |
|----|------|--------|
| T35 | Update version parsing and numeric comparison (1.10.0 > 1.9.0, malformed versions) | PASS |
| T36 | Update manifest field validation (identity, version format, sha256, size, trusted URLs) | PASS |
| T37 | RSA-PSS manifest signature verification (disposable injected key; foreign/test signatures never accepted) | PASS |
| T38 | Update check flow against mocked HTTP transport (offline, timeout, HTTP errors, malformed JSON, missing/invalid signature, downgrades) | PASS |
| T39 | Update suppression rules (skipped version, remind-later 24 h, manual checks always shown) | PASS |
| T40 | Update settings persistence and frequency mapping (portable settings, no second store) | PASS |
| T41 | Update download verification (URL trust, announced + streaming size caps, SHA-256, redirect loops, cancellation, disk space) | PASS |
| T42 | Update state file and startup rollback auditing (Pending/Installed/Confirmed, RollbackCount loop guard, backup restore) | PASS |
| T43 | Update configuration trust rules, helper-mode detection and defaults | PASS |
| T44 | Helper mode fails closed when launched by a foreign parent (real process, exit code 2, state never consumed, guard logged) | PASS |
| T45 | E2E update channel gate is fail-closed on production builds (argument parsing; embedded production key verified as valid RSA-3072 keyOrigin="prod"; gate shut for production/empty/invalid/unknown-origin keys, open only for embedded disposable TEST keys) | PASS |
| T46 | E2E channel gate requires structurally valid, sufficiently strong TEST key material (weak/malformed test-origin material rejected) | PASS |

## Release-automation toolchain self-test (2026-12-18, CURRENT)

- **Command:** `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1`
- **Result (2026-12-18, Windows OpenSSH listing compatibility + final size verification
  recovery correction; suite expanded 63 → 73 tests with S27–S36): 73 tests — PASS 73 /
  FAIL 0 / UNKNOWN 0 / SKIPPED 0 — harness exit 0.** All staging tests ran exclusively
  against the MOCKED sftp stub; no production connection, upload, trigger or signing
  occurred. Defects corrected in this task (found by an independent review of commit
  478989a, confirmed real, all fixed): (1) the fail-closed listing parser rejected the
  REAL Windows OpenSSH client's listing shape (sftp> command echoes, masked permissions
  -rw-******, '?' link counts, numeric uid/gid, ABSOLUTE remote paths), which would have
  blocked ALL real staging; (2) listing names were stored as full remote paths, silently
  defeating name-based collision detection; (3) the step-5 final SIZE verification failure
  bypassed automatic failure recovery. Fixes: one shared robust parser
  (Resolve-RemoteListingName / Convert-RemoteListingToChildNames) used by BOTH the initial
  listing and every recovery inspection, normalizing the client shape to exact immediate
  child names and failing closed on anything unrecognized (foreign paths, traversal,
  duplicates, malformed lines, echoes of commands the tool never issues); Get-SftpLsSizes
  given the same structural treatment; the final size verification failure now routes
  through Invoke-StagingFailureRecovery like every other post-transfer failure. A latent
  PowerShell 5.1 defect was also fixed: `return ,$names` collapses a single-element array
  to $null — the listing wrapper now uses the comma-output idiom, correct for 0/1/N
  entries.
- **Result (2026-12-17, after the security/reliability/correctness review hardening
  expanded the suite from 20 to 42 tests): 42 tests — PASS 42 / FAIL 0 / UNKNOWN 0 /
  SKIPPED 0 — harness exit 0.** The production baseline was reachable and authenticated
  as 1.1.0 during the run, and the versioning baseline tests additionally use a fully
  offline file:/// mock production baseline, so no UNKNOWN rows were needed.
- **Result (2026-12-17, final release-readiness verification — suite expanded to 52
  tests with EV1–EV7 executable-version comparison and S13–S15 staging failure
  recovery): 52 tests — PASS 52 / FAIL 0 / UNKNOWN 0 / SKIPPED 0 — harness exit 0.**
  The production baseline was reachable and authenticated as 1.1.0 during the run; the
  deterministic tests use the offline file:/// mock baseline; no UNKNOWN rows were needed.
- **Result (2026-12-17, SFTP staging-hardening verification — suite expanded to 63
  tests with S16–S26 fail-closed listing / trigger preservation / recovery coverage):
  63 tests — PASS 63 / FAIL 0 / UNKNOWN 0 / SKIPPED 0 — harness exit 0.** All staging
  tests ran exclusively against the MOCKED sftp stub; no production connection, upload,
  trigger or signing occurred.
- Coverage (73): V1–V10 semantic versioning (auto-patch floor, explicit target, downgrade
  refusal, MAJOR gate, typed APPROVE confirmation, VerifyOnly no-op, published-version
  transition resetting stale classifications, newer-baseline refusal, offline
  classification recording), C1–C5 changelog management (pending section, duplicate/
  credential/path refusals, release finalisation), P1–P6 prepare (pending-state mismatch
  refusal, malformed-version refusal, full isolated end-to-end preparation against a mock
  baseline — 7 candidate files, ZIP single UNVERSIONED byte-identical entry, RELEASE-SUMMARY
  contract — failing-test-suite gate exit 2, placeholder-free changelog, candidate never
  overwritten), SG1–SG7 signing guards (missing candidate, existing signature, 16-check
  pre-sign gate with empty-confirmation abort, 7-case tamper battery, stale executable,
  in-process encrypted-key + PSS crypto round-trip, manifest verifier accept/reject),
  EV1–EV7 executable-version comparison via the shared Test-ExecutableVersionMatch
  helper (3-component app vs 4-component file version accepted exactly; prefix trap
  closed — 1.2.1 rejects 1.2.10.0/1.2.11.0; exactness — 1.2.0 rejects 1.2.0.1/1.3.0.0;
  segment normalization numeric; malformed/empty/over-long input fails closed on both
  sides; numeric-not-lexical class boundaries; source guard that both exe-verifying tools
  use the shared helper), S1–S15 staging through a MOCKED sftp stub (unsigned refusal,
  foreign-key refusal, rehearsal-against-empty-remote refusal, failed-upload atomicity,
  -WhatIf zero transfers, normal staging ordering, remote-collision local backup,
  idempotent repeat staging, truncated-upload size catch, corrupt-upload download-back
  catch, rename-failure atomicity, rehearsal creates ONLY DEPLOY-DRYRUN; S13 partial
  rename failure automatically restored to the verified pre-run state, S14 total rename
  failure restores byte-identical pre-state, S15 incomplete restoration reports the exact
  remaining remote state + recovery instructions — every rename failure still fails the
  run, so no trigger is ever created after unsuccessful staging), S16–S26 fail-closed
  listing / trigger preservation / recovery (S16 nonzero initial listing exit aborts
  staging before any transfer; S17 listing timeout aborts with the remote state reported
  UNKNOWN; S18 unexpected unparseable listing output fails closed — collision detection
  can never be bypassed; S19 a genuinely empty remote staging directory is accepted and
  normal staging succeeds; S20 a pre-existing VALIDATE trigger survives a partial rename
  failure byte-identical, with zero trigger writes at the log level; S21 a pre-existing
  DEPLOY-DRYRUN survives a total rename failure; S22 with VALIDATE + DEPLOY-DRYRUN +
  latest.json pre-seeded, recovery never rewrites any trigger; S23 a failed recovery
  listing reports "could NOT be completed" with the exact UNRESOLVED remote state —
  never interpreted as proof of absence; S24 final hash-verification failure triggers
  automatic restoration (COMPLETED) and leaves the remote staging area empty; S25
  unrelated remote files (README + both triggers) are preserved byte-identical with no
  .upload temp leftovers and exactly the 3 expected finals; S26 log-level guard — after
  an unsuccessful staging run, no put/rename/rm of any trigger name occurred), S27–S36
  Windows OpenSSH listing compatibility + final size verification recovery (S27 the real
  Windows OpenSSH client listing shape — sftp> echoes, masked perms, '?' link counts,
  numeric uid/gid, absolute remote paths — stages end-to-end with correct name-based
  collision detection and backups; S28 an echo-only listing of a genuinely empty directory
  is a trusted empty state, never UNKNOWN; S29 a remote filename containing spaces survives
  intact; S30 foreign (/etc/passwd) and traversal (../evil) listing lines fail closed
  before ANY transfer; S31 ambiguous duplicate listing entries fail closed even when the
  listing exits 0; S32 an unrecognized command echo (sftp> rm ...) is untrusted and fails
  closed — only echoes of commands the tool itself issues are ignored; S33 final SIZE
  mismatch after successful renames routes through automatic recovery (the corrected
  §2 path); S34 the size mismatch restores the replaced pre-run finals byte-identically
  from the verified backup; S35 unresolved removal failures (fail-rm) are reported
  verbatim, never as success; S36 unresolved restoration failures (fail-put-final) are
  reported verbatim alongside the confirmed-removed finals), G1–G2
  honest status reporting (PENDING never counted as success; tampered manifest FAIL with
  non-zero exit).
  All tests run against fixture repos and a MOCKED sftp stub; no production signing, no
  uploads, no triggers on any real server.
- Bugs found and fixed by the harness during development (all now covered by passing
  tests): Stage-Release.ps1 stringified a pscustomobject when reading local artifact
  sizes (DriveNotFoundException); Stage-Release.ps1 renamed to bare final names instead
  of remote-directory-qualified names (would have landed finals in the SSH user's home
  directory on a real server); Get-FileHash / Get-AuthenticatedProductionManifest were
  WhatIf-sensitive under -WhatIf (null-valued expression / false "baseline unavailable");
  Prepare-Release.ps1 built its trust-needle DLL candidate paths with unparenthesized
  string concatenation in Join-Path argument position (PowerShell argument mode treats a
  bare '+' as a literal argument → PositionalParameterNotFound, P3 blocked); the
  trust-needle search missed the RID-qualified build layout
  (bin\Release\net8.0-windows\win-x64\); the harness called the non-existent
  [System.IO.Compression.ZipFile]::ExtractToFile static (.NET Framework 5.1 has it only
  as the ZipFileExtensions extension method).
- Known environment limitation: the full signing SUCCESS path (masked password prompt →
  signature written) cannot be automated — `Read-Host -AsSecureString` hangs forever when
  stdin is piped/non-interactive, so the success path is human-only BY DESIGN. The harness
  covers the crypto at the next level down: SG3 (gate refusals, empty confirmation aborts
  before any key access) and SG6 (in-process RSA-3072/PSS-SHA256 sign/verify round-trip
  with encrypted-key storage).

## Prepare-Release end-to-end verification (2026-12-17, CURRENT)

- **Command:** `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Prepare-Release.ps1 -Version 1.2.0`
- **Result: exit 0.** Full C# test suite gate passed (49/0/0 at the time of the run;
  see the unit-suite section above), win-x64 publish profile enforced, 7 artifacts
  produced under `E:\ABServers\Deployment\DiskAnalyzer\1.2.0\` (exe, latest.json,
  latest.json.sig unsigned, ZIP, SHA-256 files), ZIP byte-identity round-trip verified,
  candidate state READY but UNSIGNED (correct: signing is the human step).
- `Get-ReleaseStatus.ps1` against the same workspace: 11 status rows, signature row
  honestly reported PENDING (unsigned candidate), exit 0 (no FAIL rows). Unknown was
  never reported as success.
- Nothing was uploaded, signed, staged or published. The production web server, the
  production private key and any production trigger were not touched.

## End-to-end update suite — isolated, disposable keys (2026-12-16, CURRENT)

**Command:** `powershell -ExecutionPolicy Bypass -File tools\Test-EndToEndUpdate.ps1`
(harness: `tools\Test-EndToEndUpdate.ps1`; run log: `tools\e2e-run.log`). **Result:
"E2E RESULT: all checks passed."**

Isolation guarantees (all honoured): two separately published disposable builds
(OLD 99.0.0 / NEW 99.0.1, ~66 MB compressed single-file exes via the mandatory
win-x64 profile) built into a dedicated temp workspace; a **disposable TEST trust key**
generated exclusively for the run (repository production trust key untouched — still the
intentional empty placeholder); **no production signing credentials**; the local feed
replaces ONLY the HTTP transport inside the E2E channel — signature verification, manifest
validation, download SHA-256, installation, rollback and relaunch are the real production
code paths; the existing production release, the live update server (does not exist yet)
and any personal data were never touched; the workspace (including the disposable private
key) was removed at the end and the publish folder snapshot was restored.

| Check | Result | Evidence |
|-------|--------|----------|
| KEYS ABUPRK2 authenticated private-key storage round-trips (write → read → identical parameters) | PASS | round-trip exact |
| KEYS Disposable test trust key generated (keyOrigin="test"); repository production key untouched | PASS | keyOrigin verified |
| BUILD Two disposable builds published with the disposable TEST trust key embedded (OLD 99.0.0 / NEW 99.0.1) | PASS | 66,134,867 / 66,134,896 bytes |
| FEED Main feed built (valid manifest, valid base64 signature, genuine NEW executable) | PASS | — |
| FEED Invalid-signature feed built (signature replaced with random bytes) | PASS | — |
| FEED Modified-download feed built (downloaded executable does not match the signed manifest) | PASS | — |
| A Update check + installation pipeline reports success (exit 0) | PASS | — |
| A Startup health confirmed (state file reaches "confirmed") | PASS | newVersion=99.0.1 rollbackCount=0 |
| A Executable replacement verified (SHA-256 matches NEW build) | PASS | SHA-256 compared |
| A Application restarted successfully after update | PASS | restarted process FileVersion='99.0.1.0' |
| A Correct version following restart | PASS | — |
| A Application settings preserved across the update | PASS | Theme=1, ReadOnlyMode=false, DecimalPrecision=3, CheckForUpdatesOnStartup=false (seeded values survived) |
| A Temporary update files cleaned (no .pending, no .abrollback beside the executable) | PASS | — |
| A Helper/staging temporary directories cleaned | NOTE | 1 leftover directory — the helper deletes its copy best-effort (documented limitation, not a failure) |
| B Invalid signature rejected (update refused, exit code 1) | PASS | — |
| B No side effects: executable unchanged, no state file, no staged pending file | PASS | — |
| B Rejection is reported as a signature verification failure | PASS | — |
| C Modified downloaded executable rejected (installation refused, exit code 1) | PASS | — |
| C No side effects: executable unchanged, no state file, no staged pending file | PASS | — |
| D Failed startup detected; previous executable restored automatically (SHA-256 matches OLD build) | PASS | attempt 1 of 3 |
| D Rollback recorded in state (rollbackCount=1, lastError present) | PASS | — |
| D Failed new executable preserved as diagnostics (.failed) | PASS | — |
| D Helper diagnostics log records the rollback | PASS | — |
| E Update cancellation | NOTE | covered by unit tests T41 (download cancellation) and T29/T38 (cancellation guards); the E2E channel is deliberately non-interactive, so cancellation is not re-tested here |

Bugs found and fixed through E2E iteration (documented for the record):

1. **Parent-exit race in the readiness handshake (product).** The updating process exited
   before the helper's compressed single-file exe finished self-extracting, so the helper's
   fail-closed parent-process guard could never verify a live parent. Fixed with the
   readiness handshake: the helper writes `<statePath>.helper-verified` after its guard
   passes; the updater waits for that marker (`HelperHandshakeTimeout`, 2 min) before
   exiting. Fail-safe both ways. Validated end-to-end: Scenario A reaches "confirmed" and
   Scenario D rolls back on attempt 1.
2. **Settings clobbering on the E2E channel path (product).** `SettingsService.Current`
   starts as default-constructed `AppSettings`; the normal startup pipeline loads the
   portable file, but the E2E-channel intercept in `App.xaml.cs` bypassed it — so the
   first `RecordSuccessfulCheck() → Save()` wrote DEFAULTS over the seeded settings file.
   Fixed by calling `AppServices.Settings.Load()` in the E2E intercept. After the fix,
   Scenario A's settings-preservation check passes.
3. **Harness pipe-inheritance deadlock (test-only).** The app the helper relaunches
   inherits the harness's stdout/stderr pipe handles, so the harness's read tasks never
   reached EOF and blocked forever even though the E2E process had exited. Fixed with
   bounded reads (`Task.Wait(5000)` per stream); the exit code remains authoritative.
4. **Harness file-lock race (test-only).** Scenario B's directory reset failed with
   "Access to the path … is denied" because the force-killed process image file was not
   released instantly. Fixed with a retry loop (20 × 500 ms) plus a wait for the process
   to disappear before resetting.

## Signing-tools password confirmation fix (2026-12-16, CURRENT)

**Review finding (user).** `tools\UpdateSigningCommon.ps1` `Read-SecurePasswordOnce`
compared two independently encrypted `ConvertFrom-SecureString` results to confirm a
password. This is unreliable: DPAPI wraps each SecureString in its own envelope with a
fresh random session key, so identical plaintext passwords produce DIFFERENT ciphertexts
— the old comparison rejected every correct confirmation. Empirically confirmed on this
machine (identical-plaintext envelope equality: False).

**Fix.** New `Test-SecureStringEqual` compares the two SecureStrings' secret CONTENTS
directly in unmanaged memory (`SecureStringToGlobalAllocUnicode` + char scan with an XOR
accumulator; both buffers `ZeroFreeGlobalAllocUnicode`d in a finally block) — no managed
plaintext string is created for the comparison. `Read-SecurePasswordOnce` now uses it and
additionally rejects empty passwords ('Empty passwords are not accepted.'); both SecureStrings
are disposed on every path. Only .NET Framework 4.x APIs are used, so Windows PowerShell
5.1 / ISE compatibility is unchanged; masked `Read-Host -AsSecureString` prompts are
unchanged; nothing is logged, displayed or persisted.

**Verification (disposable credentials only, generated in memory with an RNG, never
printed, logged or persisted; the throwaway verification script was deleted after the
run). Result: 15/15 checks PASS.**

| Check | Result |
|-------|--------|
| Test-SecureStringEqual: equal passwords | PASS (True) |
| Test-SecureStringEqual: different same-length passwords | PASS (False) |
| Test-SecureStringEqual: length mismatch | PASS (False) |
| Test-SecureStringEqual: prefix (shorter vs longer) | PASS (False) |
| Test-SecureStringEqual: empty vs non-empty | PASS (False) |
| Test-SecureStringEqual: both empty | PASS (True — content equal; the caller's empty-password guard then rejects it) |
| Test-SecureStringEqual: unicode equal / different | PASS (True / False) |
| Old envelope-equality for identical plaintext (recorded) | False — confirms the old method was broken |
| Read-SecurePasswordOnce -Confirm: matching disposable password accepted, exactly 2 prompts | PASS |
| Read-SecurePasswordOnce -Confirm: mismatch rejected ('Passwords do not match') | PASS |
| Read-SecurePasswordOnce -Confirm: both-empty rejected ('Empty passwords are not accepted') | PASS |
| Read-SecurePasswordOnce (no -Confirm): single empty rejected | PASS |
| Read-SecurePasswordOnce (no -Confirm): single password accepted, 1 prompt | PASS |

E2E re-run after the fix (tools\Test-EndToEndUpdate.ps1, disposable keys only):
**"E2E RESULT: all checks passed."** — scenarios A–D all PASS (update + settings
preservation, invalid-signature rejection, modified-download rejection, failed-startup
auto-rollback); the run exercised the fixed UpdateSigningCommon.ps1 (ABUPRK2 save/read
round-trip, manifest signing and verification); the workspace including the disposable
private key was removed at the end (log: tools\e2e-run.log, git-ignored).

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

- **Positive end-to-end self-update against the PRODUCTION trust key and the live
  `abservers.com/updates/...` endpoint** — still not performed, and cannot be: both the
  production signing key and the live endpoint require explicit user approval. What HAS
  been performed (2026-12-16, see the "End-to-end update suite" section above): the
  complete self-update pipeline end-to-end in full isolation — two separately published
  disposable builds (99.0.0 / 99.0.1), a disposable TEST trust key, local feed replacing
  only the HTTP transport. Real exe replacement, restart, version verification, settings
  preservation, invalid-signature rejection, modified-download rejection and automatic
  rollback-on-failed-startup were all verified for real. The untested-by-design remainder
  is only the production key/endpoint leg, which adds no new code paths (identical
  verification code; only the key origin and transport differ).
- **Update checks against the real network** — all check-flow tests use the injected fake
  HTTP handler; no live abservers.com request was made (the endpoint does not exist yet).
  TLS behaviour is the platform default (normal certificate validation; no overrides).
- **Production signing credentials** — the production PUBLIC trust key is now installed
  in the repository (keyOrigin="prod", RSA-3072; committing the trust key is expected
  and safe per SIGNING-KEY-MANAGEMENT.md). The matching PRIVATE key was generated and
  secured by the user outside the repository and outside the web server; no private key
  or password was accessed by this project's automated tests. See
  SIGNING-KEY-MANAGEMENT.md.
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