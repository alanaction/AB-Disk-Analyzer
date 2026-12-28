# PROGRESS.md — AB Disk Analyzer

## Current phase
**v1.2.2 Final Release Candidate Reconciliation — STEP 71.1.1 (2026-12-28, development branch;
COMPLETE — STOPPED as instructed: no signing, no staging/upload, no publication, no production
modification; server-integration gate remains DISABLED).** The STEP 71.1 unsigned candidate
reported ProductVersion `1.2.2+dc3fff6…` because it was built before commit aa11ae9 existed
(dirty tree); reconciled: confirmed branch development / HEAD aa11ae9c00af37b541e56ed43a571299af46b525 /
clean tracked tree; preserved the superseded candidate (all 7 files) at
E:\ABServers\Deployment\DiskAnalyzer\Archive\1.2.2-superseded-dc3fff6-20261228-135739\;
empirically proved disposable E2E entry points are inaccessible in production builds (both
`--ab-update-e2e` and `--ab-update-e2e-ui` exit 1 with refusal, no settings side effect); prepared
a FRESH unsigned candidate from the clean committed tree via Prepare-Release (attempt 1 failed
exit 4 — the known transient Compress-Archive file-lock race, DEFERRED finding; attempt 2 passed
every gate incl. test suite 75/0/0). Reconciliation VERIFIED: fresh EXE ProductVersion =
`1.2.2+aa11ae9c00af37b541e56ed43a571299af46b525` (exact `git rev-parse HEAD`),
RELEASE-SUMMARY.json gitCommit identical, signed=false; independent hash recomputation matches all
sidecars/manifest — EXE SHA-256
45378C1DC082EE0EABDB03AF53E73C1A78E73F3B2FC643F7AFE8135BDA332922 (66,146,818 bytes), ZIP
SHA-256 7680B689E25B31517C8651365FF5445B45108C7F786B99A2198D18EFFA470B9D (60,569,931
bytes); the +29-byte EXE delta vs the archived candidate is consistent with the changed embedded
revision-string content in the compressed bundle (honest note in TEST-RESULTS.md). Full record:
TEST-RESULTS.md "STEP 71.1.1" section. Next actions require separate explicit human authorization:
Sign-PreparedRelease.ps1 -Version 1.2.2 (HUMAN OPERATOR ONLY), Stage-Release.ps1,
independent server-validation confirmation, rehearsal, publication.

**v1.2.2 Full Updater Verification + unsigned release candidate — STEP 71.1 (2026-12-28,
development branch; COMPLETE through unsigned candidate preparation — STOPPED as instructed:
no signing, no staging/upload, no publication, no website change, no tag/GitHub release,
server-integration gate remains DISABLED, no production keys touched).** End-to-end updater
verification PASSED twice consecutively (tools/Test-EndToEndUpdate.ps1; evidence
tools/_711_e2e_update_ui.out and tools/_711_e2e_update_ui_confirm.out — 47 PASS / 0 FAIL per
run, final line "E2E RESULT: all checks passed."): headless channel scenarios A–D, real-WPF
install scenarios F (all 16 contract steps now have discrete checks, including the new Step 10
installation-helper check proved via the helper-only "Helper:" lines in the update log — the
.helper-verified marker cannot be used because the updater deletes it after the handshake), and
skip/remind-later suppression scenarios G/H (G2 observe-only suppression passed in both runs;
an earlier single observation of G2 empty-capture never recurred, root cause not statically
identified — permanent diagnostics embedded in the failure branches should it recur). Command
behavior verified in-process by T64–T70 (suite 75/75) and through the real WPF command path by
scenarios G/H; "View release notes" is NOT RUN (it launches the default browser against the
production website — exact human-executable procedure recorded in TEST-RESULTS.md); CanSkip /
CanRemindLater confirmed dead code (never assigned, no XAML binding) and left unchanged per
instruction. CHANGELOG.md finalized: the documented Update-Changelog.ps1 -Release splice defect
reproduced exactly (empty version section, bullets stranded in the fresh pending block) and
repaired by direct section editing to `## 1.2.2 — released 2026-12-28` (1.2.1 precedent; fix
of the tool itself remains a DEFERRED finding). Prepare-Release 1.2.2: first attempt failed
exit 4 (Compress-Archive file-lock race immediately after the smoke test — transient; tool
cleaned all temp artifacts, no candidate created); retry passed every gate (branch/remote,
version consistency 1.2.2 across csproj/app.manifest/pending-release.json, cryptographically
authenticated production baseline 1.2.1, changelog 3 entries, full test suite 75/0/0, win-x64
profile publish 66,146,789 bytes, FileVersion 1.2.2.0, PE x64, embedded production trust key,
smoke test, ZIP byte-identity, checksums) → **unsigned candidate READY at
E:\ABServers\Deployment\DiskAnalyzer\1.2.2\ (7 files)** (this candidate was subsequently
SUPERSEDED by STEP 71.1.1 — moved to the Archive directory above; hashes retained for history);
EXE SHA-256
D1527536EA7F33A9C0F159ACFBA361D9C571903ABDDE4C15D822557AB9C5664D, ZIP SHA-256
67D7812C151091670323114EEF03FC02090AA554A2C5E2E262847FAFA707302D — independently
recomputed and matching the .sha256 files, latest.json and RELEASE-SUMMARY.json. Next actions
require separate explicit human authorization: Sign-PreparedRelease.ps1 (HUMAN OPERATOR ONLY),
Stage-Release.ps1, independent server-validation confirmation, rehearsal, publication.
**v1.2.2 Critical Updater UI Hotfix — STEP 71 (2026-12-28, development branch; STOPPED before
release-candidate preparation).** Real-world v1.2.0→v1.2.1 update testing exposed
`System.InvalidOperationException: A TwoWay or OneWayToSource binding cannot work on the read-only
property 'ProgressValue'` at MainViewModel.NotifyUpdateAvailable (UpdateWindow.ShowDialog). Root
cause: UpdateWindow.xaml bound `ProgressBar.Value="{Binding ProgressValue}"` with no explicit mode;
WPF defaults ProgressBar.Value to TwoWay and ProgressValue has a private setter (MainWindow.xaml:431
already carried the precedent fix comment; the XAML binding audit found this was the ONLY instance of
the defect in the app). Fixes applied: (1) `Value="{Binding ProgressValue, Mode=OneWay}"` — private
setter and view-model design preserved, no unrelated refactoring. (2) SECOND CRITICAL DEFECT found by
the new runtime regression test T60 and fixed: `UpdateViewModel.CanUpdateNow` was declared but never
assigned anywhere in the repository, so `UpdateNowCommand.CanExecute` (CanUpdateNow && !IsBusy) was
permanently false and the "Update now" button was permanently disabled in 1.2.0/1.2.1 — the whole
notification→install path was unusable even if the window had opened; the setter now raises command
states and ShowResult drives CanUpdateNow from the actual outcome. (3) Phase-3 layout defect confirmed
by measurement and fixed: the horizontal actions row measured 592 px (then 482 px after moving the
"View release notes" hyperlink into the changelog header row) against 480 px of usable content width
in the fixed 560 px window — buttons were clipped; the row is now a WrapPanel with trimmed MinWidths,
so no clipping is possible at any width/state. New permanent runtime regression coverage
tests/ABDiskAnalyzer.Tests/TestsUpdateUi.cs (T59–T63, 6 tests): real WPF window on a dedicated STA
thread with production resources — notification opens without binding exception, all four action
buttons accessible/enabled/unclipped (measured), progress changes render on the real ProgressBar
through the private setter, dialog closes cleanly, both DarkTheme and LightTheme render. BEFORE-fix
evidence: tools/_step71_before_fix.out — all six new tests FAIL with the exact production exception;
AFTER-fix: 68/0 (PowerShell context; T08 environmental in the Bash sandbox only). Version
1.2.1→1.2.2 applied via tools/Update-Version.ps1 (owner-authorized PATCH; authenticated production
baseline 1.2.1, signature verified before any field trusted; tools/_step71_prod_baseline.out 24
checks 0 FAIL). CHANGELOG.md: 3 Fixed entries via tools/Update-Changelog.ps1 (owner-specified
notification-window line, Update-now-button line, one-time manual upgrade note for 1.2.0/1.2.1
users). Launch smoke test: window realised "AB Disk Analyzer 1.2.2 — ABServers". Display scaling
beyond 100% NOT verifiable on this host (recorded honestly; layout is DIP-based and the WrapPanel
removes the clipping mechanism). Server-integration gate stays DISABLED; the deferred isolated
Debian installer rollback harness was NOT restarted; no production infrastructure, signing keys,
signature verification or update trust configuration changed; published 1.2.1 artifacts untouched.
STOPPED before release-candidate preparation, signing, staging, publication or website change.
**Native Debian installation failure corrections — STEP 69B.2.7 (2026-12-20, COMPLETE:
repository corrections, local testing and documentation only).** Application version stays
1.2.1 (no increment), NO application source modified, development branch only; NO SSH/SCP/
SFTP connection of any kind, NO change to ABServers-Release-Test (the interrupted container is
left completely unchanged for recovery validation), NO production access, NO signing/staging/
publication/releases/tags, NO website change, integration gate stays DISABLED, Step 69B.3 NOT
started. This step corrects the failure chain observed when the first native installation attempt
on the isolated test host was interrupted: a Python `datetime.datetime.utcnow()`
DeprecationWarning emitted on remote stderr became a terminating NativeCommandError via the
PowerShell native-command `2>&1` redirection under `$ErrorActionPreference='Stop'`, destroying
the real remote exit status and losing the evidence of what actually happened. Post-incident state
on the test host (NOT touched here): nothing installed; residual staging directory
/var/tmp/ab-di-stage-20261220114028 (root:root 0700); installer state manifest
/var/lib/ab-disk-analyzer-installer/manifest.json with EMPTY attribution arrays. Corrections:
(1) deprecated naive UTC timestamps eliminated — every installer timestamp now uses
datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ') (byte-identical
output format, backward-compatible manifests); no warning suppression anywhere (harness static
checks enforce both facts). (2) ALL SSH/SCP/native execution paths in the installer rewired to
the new tools/NativeCommandCapture.ps1 (Invoke-NativeCapture: System.Diagnostics.Process with
independently captured and asynchronously drained stdout/stderr, exit code preserved verbatim,
timeout protection, fail-closed on timeout; benign remote stderr logged as [ssh-stderr] instead of
aborting; genuine nonzero remote exits still fail; ErrorActionPreference never weakened; SSH host
identity verification unchanged). New battery tools/Test-NativeProcessHandling.ps1 (16/16).
(3) installer state directory protection — ensure_state_dir establishes root:root 0700 BEFORE
the first manifest write, refuses symlink/non-directory substitutes, repairs unsafe pre-existing
state; the manifest is written atomically via a 0600 temp file + os.replace and chmod 0600 is
now FATAL on failure (was best-effort). (4) interrupted-installation recovery —
reconcile_residual_staging removes ONLY staging directories whose ownership AND shape are
attributable to this installer (name pattern ab-di-stage-<digits>, real directory, numeric uid 0,
exact bootstrap.sh/modules/tests/systemd shape); anything unattributable is PRESERVED with a
WARNING and never silently discarded; reconciliation runs before apply, rollback and cleanup and
is idempotent. New installer mode `-Mode status` (READ-ONLY, no state written) reports a
verdict of CONSISTENT / INCOMPLETE / UNKNOWN (evidence present, rollback-failure records or
residuals → INCOMPLETE rc=1; symlink, non-directory or malformed manifest → UNKNOWN rc=1) so an
interrupted host can be assessed without mutating it. Harness scenarios S28 (recovery of the
OBSERVED interrupted state incl. bad-name/bad-owner/bad-shape/unrelated residuals preserved),
S29 (status-mode verdicts incl. no-state-written proof), S30 (state-dir protection: regular
file at the state path refused, file untouched, symlink refused where the platform allows).
ALL previous coverage retained. FULL harness run 332/332 checks (274 GENUINE + 58 SIMULATED),
EXIT=0 (up from 300/300 at 69B.2.6); the previously failing S4 install:always rollback check now
passes (the ensure_state_dir creation deliberately uses mkdir -p + chown + chmod, NOT the stubbed
`install` binary, so the attribution root exists even under install:always failure injection).
Verification on this Windows host: build 0 warnings/0 errors; app suite 61 pass/1 fail (T08
environmental — elevated session; test NOT weakened); release-automation self-test 184/184 PASS;
contract 74/0, results-processor 72/0, zip-verify 47/0, deployment-rehearsal 142/0, E2E
155/0/1-skipped (E06 POSIX-only); watcher dispatch 16/16; watcher cleanup 19/19; native-capture
battery 16/16; POSIX permission battery and watcher functional test NOT RUN on Windows (exit 2
by design — owner-run Linux-only on the isolated test host). STOP for owner review after Step
69B.2.7; do NOT start Step 69B.3 (it is NOT started here).
**Debian account creation and ACL compatibility corrections — STEP 69B.2.6 (2026-12-20,
COMPLETE: development and isolated testing only).** Application version stays 1.2.1 (no
increment), NO application source modified, development branch only; NO SSH/SFTP connections,
NO test-container installation, NO production access or changes, NO signing/staging/
publication/releases/tags, NO website change, integration gate stays DISABLED, Step 69B.3 NOT
started. Fixed the two specific Debian compatibility defects identified by independent owner
review, all in the test-only installer (tools/Install-IsolatedTestHost.ps1) plus harness
fidelity (tools/rollback_harness_stubs.py, tools/test_installer_rollback_behavior.py):
(1) CRITICAL — Debian identity creation sequence: useradd requires an explicitly requested
primary group to PRE-EXIST, so the bootstrap now creates identities in dependency order —
ensure the abresults primary group GID 1002 BEFORE the abresults account UID 1002/GID 1002;
ensure the abrelease-read group GID 1003; ensure a valid abdeploy primary group; then configure
supplementary memberships; validate BOTH numeric identity and names; refuse incompatible
pre-existing identities, conflicting UIDs/GIDs, wrong primary groups and unsafe adoption;
track installer-created accounts and groups (accounts-created/groups-created) so rollback
removes installer-created accounts BEFORE their installer-created primary groups while
preserving pre-existing identities; every step verified by end-state identity checks.
(2) HIGH — ACL removal syntax: setfacl -x "g:abrelease-read:--x" → setfacl -x "g:abrelease-read"
(the Debian-compatible unqualified tag form; removal matches all entries for the group without
depending on POSIXLY_CORRECT). Audit of every other ACL operation confirmed this was the only
qualified removal (all other removals use setfacl -b; every setfacl -m named-group call is a
GRANT where the qualified form is correct). Pre-existing named-group ACL entries are accepted
only when their EFFECTIVE permissions (entry AND mask) satisfy traverse-only; broader or
non-traversing grants fail closed. (3) Harness fidelity/coverage: simulated useradd now refuses
missing explicitly requested primary groups (numeric AND named); simulated groupdel refuses
removing a primary group in use; simulated setfacl enforces standard Debian removal syntax with
atomic all-spec validation; stub stdout/stderr forced LF-only (Windows Python text-mode stdout
emits CRLF when piped and Git Bash $(...) strips only TRAILING newlines — internal CRs had been
contaminating installer-parsed values, tripping the installer's correct fail-closed shape checks
on a simulation artifact); identity seeding now keeps the Debian invariant that every passwd
primary GID has a matching groups row; new identity-call log proves rollback ordering. New
scenarios S22–S27 (stub fidelity; conflicting primary GID refused; incorrect existing primary
group — apply AND rollback both fail closed; primary-group rollback ordering; two invalid
effective-ACL-entry refusals). ALL previous coverage retained. FULL harness run 300/300 checks
(242 GENUINE + 58 SIMULATED), EXIT=0, un-contended (up from 255/255 at 69B.2.5). Verification
on this Windows host: build 0 warnings/0 errors; app suite 61 pass/1 fail (T08 environmental —
elevated session; test NOT weakened); release-automation self-test 184/184 PASS; contract 74/0,
results-processor 72/0, zip-verify 47/0, deployment-rehearsal 142/0, E2E 155/0/1-skipped
(E06 POSIX-only); watcher dispatch 16/16; watcher cleanup 19/19; installer offline plan mode
EXIT=0 with correct refusal of production Web-Server 10.0.0.148 (EXIT=1); POSIX permission
battery and watcher functional test NOT RUN on Windows (exit 2 by design — owner-run Linux-only
on the isolated test host). STOP for owner review after Step 69B.2.6; do NOT start Step 69B.3
(it is NOT started here).
**Fresh-installation directory initialization, ACL preservation and failure-suppression
corrections — STEP 69B.2.5 (2026-12-20, COMPLETE: development and isolated testing
only).** Application version stays 1.2.1 (no increment), NO application source modified,
development branch only; NO production connection, NO test-container connection, NO SSH/SFTP
execution, nothing installed/enabled/published, no permanent OS changes, no release
candidate/tag/release, integration gate stays DISABLED, no website change, Step 69B.3 NOT
started. Implemented the four authorized correction areas in the test-only installer
(tools/Install-IsolatedTestHost.ps1): (1) CRITICAL — fresh installation directory
initialization: the chroot parent chain is created PARENT-FIRST (/srv/sftp/abdeploy
root:root 0755; staging parents abdeploy:abdeploy 0750; requests area 2750 + default
ACL), every installer-created directory is recorded in dirs-created for rollback, and
PRE-EXISTING parents are validated without silently normalising or loosening (incompatible
state fails closed). (2) Staging-parent ACL preservation: the complete original ACL is
captured BEFORE modification; rollback distinguishes installer-added grants from pre-existing
grants and restores the exact original state (pre-existing traverse grants never removed).
(3) Directory ownership/permission restoration is numeric-UID/GID-first, not
name-dependent. (4) Failure-suppression corrections: the phase-0 baseline gate now
distinguishes a VERIFIED no-op rollback (empty baseline AND no apply-recorded restoration
state — emptiness snapshotted BEFORE rollback's own preflight pollutes state) from a lost or
destroyed baseline (fail closed); required restoration failures are verified by end state,
recorded in durable rollback-failures evidence naming the operation, and propagate nonzero
exit; intentionally retained non-empty installer-created dirs are distinguished from genuine
failures. (5) SSH readiness documented (server/linux/INSTALLATION-PLAN.md §16): key
authentication mandatory (BatchMode=yes), host-key TOFU with out-of-band fingerprint
verification, no production credential involved; no connection established or authorized.
Regression coverage: harness extended S1–S10 → S1–S21 (11 new scenarios: S11 fresh missing
staging parents, S12 correct pre-existing parents, S13 incompatible fail-closed, S14 traverse
grants preserved, S15 mask restored mask-last, S16 numeric ownership (SIMULATED), S17 getfacl
capture failure, S18 setfacl failure after probe, S19 phase-4 removal failure, S20 two full
cycles, S21 unrelated artefact byte-identical); stub stat override store added. FULL run
255/255 (227 GENUINE + 28 SIMULATED), EXIT=0, un-contended. NO existing assertion weakened;
the S9 setfacl injection was RE-CALIBRATED (seeded pre-existing UNTRACKED staging parents —
the production M-2 shape — so phase 5's required revoke operation actually fires under the
new tracked-fresh-parents behaviour). Verification on this Windows host: build 0 warnings/0
errors; app suite 61/1 (T08 environmental — elevated session; test NOT weakened);
release-automation harness 184/184 PASS; contract 74/0, results-processor 72/0, zip-verify
47/0, deployment-rehearsal 142/0, E2E 155/0/1-skipped (E06 POSIX-only); behavioral harness
255/255; watcher dispatch 16/16; watcher cleanup 19/19; installer offline plan mode EXIT=0
with correct refusal of production Web-Server 10.0.0.148 (EXIT=1); POSIX permission battery
and watcher functional test NOT RUN on Windows (exit 2 by design — owner-run Linux-only on
the isolated test host). STOP for owner review after Step 69B.2.5; do NOT start Step 69B.3
(it is NOT started here).
**Final pre-installation corrections — STEP 69B.2.4 (2026-12-19, COMPLETE: development
and isolated testing only).** Application version stays 1.2.1 (no increment), NO application
source modified, development branch only; NO production connection/account/permission change,
nothing installed/enabled/published, no permanent OS changes, no SSH/SFTP connection occurred,
no release candidate/tag/release created, integration gate stays DISABLED, no website change,
Step 69B.3 NOT started. Fixed the three independent-owner-review findings: (1) CRITICAL —
watcher test function dispatch: t0_sentinel_survival_and_refusal_gate() in
server/linux/tests/test_watcher_functional.py accepted zero arguments while the dispatcher
calls every registered test with test_fn(timeout); the mismatch is corrected and a new
platform-independent regression suite (server/linux/tests/test_watcher_dispatch.py, 16
checks) binds EVERY registered watcher test function through genuine
inspect.signature().bind() against the dispatcher's real call shape (not py_compile), on any
platform, without Linux/root/systemd/installation. (2) HIGH — rollback failure handling in
tools/Install-IsolatedTestHost.ps1 do_rollback(): required restoration failures are now
collected and reported (durable rollback-failures state file) instead of suppressed,
independent recovery actions continue where safe, incomplete rollback exits nonzero with
recovery evidence preserved, cleanup refuses while recovery evidence exists, original ACLs
(including PRE-EXISTING directory ACLs destroyed by apply-time normalisation) are recorded
before the destructive operation and restored then verified by end state (new rollback phase
2b), original systemd enabled/active states and memberships are verified, expected absence is
distinguished from actual failure, and already-restored state remains idempotent. New
behavioral failure-injection coverage: harness scenario S9 (per-restoration-op failure
injection, 5 rules + controls) and S10 (original ACL restoration: replaced file + pre-existing
directory ACLs) — the harness now covers S1–S10 → 183 checks (158 GENUINE + 25 SIMULATED,
183/183 passed, EXIT=0, run SEQUENTIALLY per the S5B lesson). (3) MEDIUM — artifact
ownership and cleanup: watcher functional-test cleanup removes only artifacts demonstrably
belonging to the current invocation (file identity + expected content recorded and verified
before removal), preserves unexpectedly replaced/modified artifacts and reports the conflict,
and final request publication uses atomic no-replace semantics; new behavioral suite
server/linux/tests/test_watcher_cleanup.py (19 checks) covers existing destination request,
unexpected artifact replacement, unexpected artifact modification and successful normal
cleanup. Verification on this Windows host: build 0 warnings/0 errors; app suite 61/1 (T08
environmental — elevated session; test NOT weakened); release-automation harness 184/184
PASS; contract 74/0, results-processor 72/0, zip-verify 47/0, deployment-rehearsal 142/0,
E2E 155/0/1-skipped (E06 POSIX-only); behavioral harness 183/183; watcher dispatch 16/16;
watcher cleanup 19/19; installer offline plan mode EXIT=0; POSIX permission battery and
watcher functional test NOT RUN on Windows (exit 2 by design — owner-run Linux-only on the
isolated test host). STOP for owner review after Step 69B.2.4; do NOT start Step 69B.3 (it
is NOT started here).
**Installer correctness, artifact preservation and rollback integrity — STEP 69B.2.3
(2026-12-19, COMPLETE: development and isolated testing only).** Application version stays
1.2.1 (no increment), NO application source modified, development branch only; NO production
connection/account/permission change, nothing installed/enabled/published, no permanent
accounts created, integration gate stays DISABLED, no website change, Step 69B.3 NOT
started. Fixed three defects: (1) CRITICAL — server/linux/tests/test_watcher_functional.py
staged artifacts by copying from a root-owned 0700 scratch file that abdeploy could never
traverse; the submitting identity now creates its own artifact through an exclusive writer
under umask 0027 + noclobber (no world-readable permissions; the scratch area stays
root-only and private). (2) HIGH — preservation of pre-existing staged artifacts: the
first backup of an installation baseline is never overwritten by re-installs (baseline-
pointer sentinel), staging writes use noclobber, and rollback verifies that every replaced
file still has a verified baseline backup BEFORE any destructive action. (3) CRITICAL —
rollback restoration ordering: full installation-state attribution tracking (pre-existing
paths with original owner/group/mode/ACL/content-hash, original unit enabled+active states,
membership grants); rollback now verifies integrity before destructive actions, restores
replaced files with their original ownership, removes only installer-created artifacts,
restores original unit enabled states, revokes only installer-added memberships, is
idempotent across repeated runs, and writes durable recovery evidence while preserving all
state on any non-zero outcome; cleanup refuses while recovery evidence exists (resolving a
failure means repairing the unexpected modification FIRST — deleting the evidence alone is
not a resolution). Also: backup-entry naming made drive-letter safe (Win32 rejects ':'
inside file names — see lessons). NEW behavioral rollback harness
(tools/test_installer_rollback_behavior.py + tools/rollback_harness_stubs.py) exercises
the ACTUAL installer bootstrap in disposable temporary directories with isolated
system-command substitutes: scenarios S1–S8 → 106 checks (81 GENUINE + 25 SIMULATED,
106/106 passed, EXIT=0); the six OUTSTANDING native-Linux validation items are printed by
the harness and remain owner-executed (never faked here). Verification on this Windows
host: build 0 warnings/0 errors; app suite 61/1 (T08 environmental — elevated session;
test NOT weakened); release-automation harness 184/184 PASS; contract 74/0,
results-processor 72/0, zip-verify 47/0, deployment-rehearsal 142/0, E2E 155/0/1-skipped
(E06 POSIX-only); behavioral harness 106/106; installer offline plan mode EXIT=0 with
correct refusal of production Web-Server 10.0.0.148; POSIX permission battery and watcher
functional test NOT RUN on Windows (exit 2 by design — owner-run Linux-only). STOP for
owner review after Step 69B.2.3; do NOT start Step 69B.3 (it is NOT started here).
**Isolated test installer readiness review and hardening — STEP 69B.2.2 (2026-12-19,
COMPLETE: development and isolated testing only).** Application version stays 1.2.1
(no increment), NO application source modified, development branch only; NO production
connection/account/permission change, nothing installed/enabled/published, no permanent
accounts created, integration gate stays DISABLED, no website change, Step 69B.3 NOT
started. Delivered: (1) systemd activation hardened in tools/Install-IsolatedTestHost.ps1
— the ab-disk-results-writer.path watcher is now explicitly enabled and started
immediately, every enablement/activation failure is fatal, the watcher is positively
verified active AND enabled, the oneshot service's completion is verified with systemd
exit-status semantics (Result=success AND ExecMainStatus=0), installation can no longer
report success with an inactive watcher, and the existing rollback/cleanup behavior is
preserved (including the abresults supplementary-group membership grant recorded for
rollback). (2) NEW end-to-end watcher functional test
(server/linux/tests/test_watcher_functional.py) proves AUTOMATIC processing through the
actual monitored requests directory — it never invokes the processor manually (only
read-only systemctl queries); it stages a genuine disposable-key-signed candidate AS
abdeploy, submits the request atomically, waits for a bounded automatic terminal result,
verifies requestId correlation, PASS state, published 0640/abrelease-read mode and the
full earned-PASS assertion, and proves a request-only submission can never yield a
terminal PASS. Fail-closed gates: non-Linux or non-root → exit 2 (NOT RUN), missing
prerequisites → exit 1. (3) Installer readiness audit corrections — requests-area
normalisation every run (2750 abdeploy:abrelease-read, setgid + default ACL d:g::r--),
fatal traverse ACLs, phase-boundary manifest writes in do_apply, watcher checks in
do_verify, test_watcher_functional.py added to $RequiredTests, setpriv added to the
preflight command list; installer verified in offline plan mode (EXIT=0, correct refusal
of production Web-Server 10.0.0.148). (4) Trust-compatibility regression coverage added
— test_end_to_end_69b21.py now generates a FOURTH disposable keypair (RSA-4096) and
proves key-size independence: an earned PASS under the 4096-bit anchor and refusal of a
4096-signed candidate under a foreign 3072-bit anchor (E2E 149 → 155 checks). (5) T08
application-test failure cause documented WITHOUT weakening the test: T08_AccessDenied
applies a deny ACE for the current user and asserts ErrorCount>=1, but an ELEVATED session
(verified this session via `net session`) has a token whose membership bypasses the deny
ACE, so the assertion cannot hold — environmental, not a code defect. Verification on this
Windows host: build 0 warnings/0 errors; app suite 61/1 (T08 environment-sensitive only);
release-automation harness 184/184 PASS (EXIT=0); Python contract 74/0, results-processor
72/0, zip-verify 47/0, deployment-rehearsal 142/0, E2E 155/0/1-skipped (E06 POSIX-only);
POSIX permission battery and watcher functional test NOT RUN on Windows (exit 2 by
design — owner-run Linux-only). STOP for owner review after Step 69B.2.2; do NOT start
Step 69B.3 (it is NOT started here).
**Critical verification-integration corrections — STEP 69B.2.1 (2026-12-19, COMPLETE:
development and isolated testing only).** Application version stays 1.2.1 (no increment),
NO application source modified, development branch only; NO production connection/account/
permission change, nothing installed/enabled/published, no permanent accounts created,
integration gate stays DISABLED, no website change, Step 69B.3 NOT started. An independent
Linux implementation review found a CRITICAL defect in STEP 69B.2: a behavioral test created
a temp request directory holding ONLY a structurally valid request JSON (no EXE, no ZIP, no
latest.json, no .sig, no baseline) and the actual processor exited 0 and published a
protected PASS result for BOTH validation and rehearsal. That request-only-PASS path is now
ELIMINATED. Delivered: (1) request-only PASS eliminated — the protected processor
(server/linux/ab_disk_results_process.py) now enforces the full lifecycle request →
structure → PENDING → RUNNING → actual operation → authoritative-evidence verification →
PASS/FAIL/UNKNOWN; a correctly formatted request with no artifacts/artifact-evidence can
never produce a PASS, and every missing dependency fails closed. (2) TRUSTED artifact
validation implemented (server/linux/ab_trusted_validation.py) — independent server-side
verification: detached signature over exact manifest bytes BEFORE any field is trusted
(RSA-3072/PSS-SHA256; `cryptography` backend when importable, else system openssl CLI,
else FAIL CLOSED — no hand-rolled RSA math), approved application identity, expected
release version, canonical executable URL/filename, actual EXE byte size + SHA-256,
complete authenticated ZIP metadata, actual ZIP byte size + SHA-256, portable-ZIP structure
via the established ab_zip_verify module, embedded-EXE byte identity, request identity bound
to the verified bytes; bounded reads enforced DURING the read, symlinks refused, staged files
never executed or imported. (3) Trusted evidence handoff architecture documented
(INSTALLATION-PLAN.md) — dedicated restricted verification-worker identity, narrowly scoped
read access, protected private workspace + protected evidence handoff, restricted results
writer, read-only retrieval; uploader cannot forge evidence/write authoritative results/
replace trusted scripts; every operation bound to its exact requestId; results never reused
across candidates; interrupted verification never PASSes; conflicting/replayed operations fail
closed; validator failure never converted to PASS; validation and rehearsal remain separate.
(4) Actual deployment rehearsal integrated — the protected processor invokes the REAL
ab_deployment_rehearsal engine; rehearsal PASS requires every mandatory check (request
correlation, authenticated baseline + candidate verification, EXE/ZIP integrity, downgrade +
same-version replacement protection, versioned destination-collision checks, simulated
publication of versioned EXE/ZIP + signed manifest/signature, post-simulation verification,
rollback exercise, exact restored-state inventory); a syntactically correct request is
insufficient and a non-executed engine never PASSes. (5) Failure-path rollback made
exception-safe with bounded streaming copies (MemoryMax 256 MB compatible) and bounded retry
for transient OS-level file locks (Windows WinError 32/33, POSIX EBUSY/EAGAIN) — a persistent
lock still yields an explicit failure, so the "failed rollback never PASSes" guarantee is
unchanged; failure evidence of the original fault is always preserved. (6) Systemd unit
templates corrected — ab-disk-results-writer.service now supplies the required trusted
Python interpreter, isolated mode, all required trusted modules and every required argument
(--requests-dir / --store-dir), approved publication group + file mode, service identities,
narrow permissions; existing security restrictions preserved. (7) Windows authorization gates
corrected — Manage-Release.ps1 Get-ExternalStageEvidence requires exact correlation against
the current guided-workflow identity, pending version, candidate hashes, request ID, expected
operation, ZIP inclusion policy and authenticated baseline identity; historical request-only
PASS records are rejected; server contract schemaVersion 1 → 2 (server schema-1 results are
rejected by shape; local formats keep schemaVersion 1). (8) Test-only installer GENERATED
NOT EXECUTED (tools/Install-IsolatedTestHost.ps1: --plan default, --apply/--verify/--rollback/
--cleanup; refuses production Web-Server and 10.0.0.148; ABServers-Release-Test / 10.0.0.149
only; disposable test trust material only). (9) End-to-end behavioral regression suite
(server/linux/tests/test_end_to_end_69b21.py, 149 checks) exercises the REAL processor entry
point with real disposable fixture bytes — valid request with no artifacts CANNOT pass,
missing/invalid/modified artifacts CANNOT pass, request-hash mismatch CANNOT pass, forged
staging evidence CANNOT pass, historical request-only PASS cannot authorize progression,
previous-candidate PASS cannot authorize another release, an actual valid disposable signed
release CAN pass, an actual successful rehearsal CAN pass, failed rehearsal invokes rollback,
failed rollback cannot pass, interrupted operation cannot pass, duplicates do not repeat work,
service command line supplies required arguments, authorized reader can read protected
results. Verification (this Windows host): build 0 warnings/0 errors; app suite 61/1 (the
single failure is the documented T08 environment-sensitive elevated-session case — IsAdmin=True
confirmed; not a regression, no WPF source changed); release-automation harness 184/184 PASS
(EXIT=0); Python contract 74/0, results-processor 72/0, zip-verify 47/0, deployment-rehearsal
142/0, E2E-69B.2.1 149/0/1-skipped (E06 POSIX-publication-mode is Linux-only); POSIX
permission battery NOT RUN on Windows (exit 2 by design, remains owner-run Linux-only).
STOP for owner review after Step 69B.2.1; do NOT start Step 69B.3 (it is NOT started here).
**Authenticated portable-ZIP validation, protected results processing and deployment
rehearsal engine — STEP 69B.2 (2026-12-19, COMPLETE: development and isolated testing
only).** Application version stays 1.2.1 (no increment), NO application source modified,
development branch only; NO production connection/account/permission change, nothing
installed/enabled/published, no permanent accounts created, integration gate stays
DISABLED, no website change, Step 69B.3 NOT started. Delivered: (1) backward-compatible
authenticated portable-ZIP trust — optional zipSha256/zipSize fields in the signed
manifest (tools\New-UpdateManifest.ps1, tools\Test-UpdateManifest.ps1,
tools\Test-ProductionRelease.ps1); HV1/HV2 PROVE tolerance against the ACTUAL historical
v1.2.0 released updater (tools\Test-HistoricalUpdaterCompat.ps1 extracts the exact
released client source from commit 7085a129382fe567cf5e9c735fa6caa880ba2919 — the
harness fails closed if that commit is absent; no official production candidate prepared
during 69B.2). (2) server/linux/ab_zip_verify.py — server-side portable-ZIP verification
(ZV01–ZV15, 47 checks). (3) server/linux/ab_disk_results_process.py — protected results
processor (66 checks; implemented in this repository, NOT installed on any server).
(4) server/linux/ab_deployment_rehearsal.py — deployment rehearsal engine (142 checks;
downgrade/same-version refusal, baseline mismatch, ZIP byte verification, canonical ZIP
copy name). (5) Windows client external-stage evidence gating (Manage-Release.ps1:
guided-workflow external stages advance ONLY on authoritative correlated PASS evidence
with the gate enabled; WF23/WF24 prove advancement and that absence never succeeds).
(6) Two real library bugs fixed in server/linux/ab_request_intake.py during processor
testing. (7) Documentation: trusted validation evidence architecture (INSTALLATION-PLAN.md
§14, verbatim "Do not grant" list), test-only installation procedure GENERATED NOT
EXECUTED (INSTALLATION-PLAN.md §15, scope guard: ABServers-Release-Test 10.0.0.149 ONLY;
production Web-Server 10.0.0.148 never targeted). Harness 180 → 184 tests (WF23/WF24,
HV1/HV2); automation suite 184/184 PASS (EXIT=0); app suite 62/0/0; Python contract
73/0 (Windows), zip-verify 47/0, processor 66/0, rehearsal 142/0; POSIX battery remains
owner-run Linux-only. STOP for owner review after Step 69B.2.
**Owner-executed Debian test findings incorporated; protected-results infrastructure
finalized — STEP 69B.1.4 (2026-12-19, COMPLETE).** Application version stays 1.2.1
(no increment), NO application source modified, development branch only; NO production
connection/account/permission change, nothing installed/enabled/published, no permanent
accounts created, integration gate stays DISABLED, no website change, Step 69B.2 NOT
started. The owner established an isolated Debian 13.8 LXC release-testing environment
(hostname ABServers-Release-Test, IP 10.0.0.149, Python 3.13.5, unprivileged Proxmox
LXC, ACL support confirmed, numeric UID/GID and ownership switching confirmed, clean
baseline snapshot) and EXECUTED both Python suites there: contract suite as an
unprivileged user → 76 passed / 0 failures; POSIX permission battery as root → 44
passed / 1 failure (PP13, on a TEMPORARILY corrected local copy of the harness). All
five harness defects the owner's run exposed are now corrected in the COMMITTED harness:
(1) duplicate directory creation removed (the redundant os.makedirs(staging_root)/
os.makedirs(staging) raised FileExistsError on Linux before any permission assertion ran;
the complete production-mirroring hierarchy is still created); (2) getfacl initialized
via shutil.which with a NOT RUN gate when unavailable (it was referenced
uninitialized — NameError on every ACL comparison); named user AND group qualifiers are
normalized to numeric ids via the system databases; (3) staging-root ownership corrected
to mirror the owner-confirmed environment exactly (chroot root + results parent
root:root 0755; BOTH staging parents UID_UPLOADER:GID_UPLOADER 0750; requests
UID_UPLOADER:GID_READ 2750; results area UID_WRITER:GID_READ 2750; published results
0640 UID_WRITER:GID_READ; ACLs applied after base ownership/modes); (4) the unrelated
application's staged artifact is now a REAL file created AS the uploader (0640
UID_UPLOADER:GID_UPLOADER) with PP8h/PP8i positive controls, and EVERY negative
permission assertion (PP3–PP9e) now requires a specific EACCES/EPERM denial via
access_denied() — a missing file or command error can never count as a passing denial;
(5) systemd verification split into PP13a (static unit validation — findings concerning
ONLY the documented missing future processor are reported BLOCKED, any other finding is
a hard failure, tool absent → BLOCKED) and PP13b (installed-service readiness — a probe
battery proves the evaluator fails on missing/non-executable targets; pre-installation
absence is BLOCKED, never fabricated; post-installation absence is a hard failure).
BLOCKED is reported status, never counted as a pass, never affects the exit code alone;
no dummy processor was created and no executable fabricated. Section 7 assessment
(production script contents/configuration required before Step 69B.2) is recorded as
PLANNING ONLY in server/linux/INSTALLATION-PLAN.md §13; Step 69B.2 is NOT started.
Verified on this Windows host: build 0 warnings/0 errors; app suite 62/0/0; Python
contract 73/0 (PB3/PB5 SKIP on Windows); release-automation harness 180/180 PASS;
POSIX battery NOT RUN on Windows (exit 2 by design). IMPORTANT: the corrected COMMITTED
harness has not yet been run on Linux — a fresh owner-executed run is required to
confirm these corrections (commands in server/linux/LINUX-TESTING.md).
**Linux permission harness corrections and reconciliation exit-code propagation —
STEP 69B.1.3 (2026-12-19, COMPLETE).** Release tooling + server\linux\ tests +
documentation only: application version stays 1.2.1 (no increment), NO application source
modified, development branch only; NO production connection/account/permission change,
nothing installed/enabled/published, integration gate stays DISABLED, no website change,
Step 69B.2 NOT started. Completed: (1) ABDA_LIB_DIR initialization fixed — the POSIX
battery now creates a root-owned 0755 trusted-module fixture directory containing 0644
copies of ab_server_contract.py + ab_result_store.py and injects ABDA_LIB_DIR into EVERY
helper invocation, so switched identities never need access to private checkout parents;
new check PP0g proves the imported module paths resolve inside the fixture (absolute,
trusted-only, isolated-mode compatible). (2) setpriv group handling fixed — every
identity switch now carries an explicit supplementary-group policy (--groups when
supplementary groups are required, --clear-groups when none are), eliminating the
"--[re]gid requires ..." failure; a failed identity switch or helper launch can never
count as a successful permission-denied test (PP0a–PP0c verification + fail-closed gate
retained). (3) Linux ACL harness review — getfacl comparisons are normalized to numeric
GIDs (fail-closed on the tool's exit code), new PP7f/PP7g/PP7h prove default-ACL
inheritance behaviorally on uploader-created request files (umask 077 hostile upload),
new PP14 asserts every restrictive production directory mode/ownership (and the published
result shape) is preserved after the whole battery; NOT RUN gates for missing root/
setpriv/setfacl retained — unavailable prerequisites are never a false PASS, and no
permanent OS accounts are created. (4) Reconciliation exit codes corrected —
Manage-Release -Action reconcile now PROPAGATES the authoritative evidence outcome
(0 = applicable authoritative verification succeeded; 1 = authoritative failure or
confirmed integrity failure, i.e. an explicit SHA-256 MISMATCH against the journal
identity; 3 = unresolved/unknown/pending external evidence) on BOTH the completed-journal
and manual-quarantine branches; a COMPLETED journal is a local transfer record only and
can therefore never exit 0. JR assertions updated accordingly (JR2/JR3/JR5/JR10/JR13/
JR14/JR15 now expect 3; JR12 expects 1; JR1/JR11 stay 0) — no scenario removed, no
security assertion weakened — and two new regression tests added: JR16 (authoritative
correlated FAIL → exit 1) and JR17 (COMPLETED journal + correlated PASS in the store →
exit 3, never 0). Harness expanded 178 → 180 tests. (5) New server\linux\LINUX-TESTING.md
documents the disposable Debian 13 test procedure (packages acl/util-linux/python3 3.13,
read-only prerequisite checks, exact commands, expected outcomes, troubleshooting,
cleanup) plus a GitHub Actions FEASIBILITY ASSESSMENT and a PROPOSED manual-trigger-only
workflow (DESIGN ONLY — GitHub Actions NOT enabled, no workflow file created, no
repository settings changed, no runner minutes consumed). Harness 180/180 PASS official
run. App suite 62/0/0; build 0 warnings/0 errors; Python contract 73/0 (PB3/PB5 SKIP on
Windows); POSIX battery NOT RUN on this Windows host (exit 2 by design; exact Linux
commands in LINUX-TESTING.md — never claimed as Linux-tested here).
**Linux test portability, final recovery corrections and website automation roadmap —
STEP 69B.1.2 (2026-12-18, COMPLETE).** Release tooling + server\linux\ library/tests +
documentation only: application version stays 1.2.1 (no increment), NO application source
modified, development branch only; NO production connection/account/permission change,
nothing installed/enabled/published, integration gate stays DISABLED, NO website change
was made. Completed: (1) Linux test portability — the server result store normalizes
EVERY permission/ownership failure into the documented ResultStoreError and fails closed
(chmod/chown failures surface, the unpublished temp file is removed, no partial
publication; ab_result_store.py) with new PB1–PB5 contract checks (Python suite 68 → 73
checks; PB3/PB5 report SKIP on non-POSIX hosts, never fabricated as passes), and the
POSIX permission battery was reworked for realistic production portability — protected-
area read access is demonstrated through POSIX ACLs (setfacl/getfacl) on the documented
abrelease-read design (traverse-only ACL entries on the staging parents, setgid requests
directory, default ACL on uploads — a non-setgid directory never assigns its group to
uploads, and the design never relies on that), numeric identities via setpriv only, no
permanent OS accounts, NOT RUN (exit 2) without the tooling. The documented access design
is recorded in server/linux/INSTALLATION-PLAN.md; production permission requirements are
never weakened. (2) Durable per-request correlation records — every staging operation
writes an independent, never-deleted record under {workspace}\correlation\<requestId>.json
keyed by its EXACT 32-hex request ID (written at INTENT, updated on every transition),
so a later operation can no longer destroy an earlier operation's correlation identity;
Manage-Release gains a read-only correlation-lookup action (menu 22 / -Action
correlation-lookup) — absence is never success, malformed records are never trusted, and
local records (even at COMPLETED) never establish server-side success (tests SR21–SR22).
(3) Final recovery corrections — interrupted-staging crash-window detection: a COMPLETED
staging journal whose identity matches the current candidate exactly resumes the guided
workflow at server-validation WITHOUT repeating the upload; contradictory journal evidence
pauses at the 'stage' gate for human reconciliation — nothing is inferred, no upload
repeats automatically (tests WF21–WF22). One test-FIXTURE correction during development
(not a weakening): WF21/WF22 originally seeded a 13-stage state without the signing-
receipt evidence the STEP 69A.2 evidence map requires for the claimed 'sign' stage, so
the fail-closed gate correctly truncated the state and masked the path under test; both
fixtures now create a synthetic SIGNING-RECEIPT.txt and seed its hash — no assertion
weakened, evidence-map enforcement untouched. (4) Website automation roadmap RECORDED as
DESIGN ONLY (ROADMAP.md, RELEASE-AUTOMATION.md §4a, RELEASE-MANAGER-GUIDE.md §7,
SERVER-INTEGRATION-CONTRACT.md §4 rule 6): phases 69B.2 (authenticated ZIP validation +
deployment rehearsal), 69B.3 (version-controlled website source + auto-generated release
content from the SIGNED manifest), 69B.4 (unified production publication with website
content in rehearsal/backup/verification/rollback), 69C (end-to-end release integration
testing), 70 (official v1.2.1 publication) — each phase requires its own explicit user
authorization before it starts. Standing rules recorded: every future release includes a
website review step; previous-version downloads preserved; screenshots NEVER fabricated
(owner-provided or an approved automated capture with a controlled demonstration dataset);
local preview before publication; unrelated website content protected; no unrestricted
production website access for Claude. Harness expanded 174 → 178 tests (SR21–SR22,
WF21–WF22): 178/178 PASS official run. App suite 62/0/0; build 0 warnings/0 errors;
Python contract 73/0 (PB3/PB5 SKIP on Windows); POSIX battery NOT RUN (commands
recorded). No production action: nothing prepared, signed, staged, validated, deployed,
tagged, merged or published; production remains 1.2.0; Step 69B.2 NOT started.
**Protected results permissions, rehearsal correlation and recovery corrections —
STEP 69B.1.1 (2026-12-18, COMPLETE).** An independent review of ae3c0af (STEP 69B.1)
found seven defects; all were corrected on development only — application version stays
1.2.1 (no increment), NO application source modified, NO production connection/account/
permission change, nothing installed/enabled/published, integration gate stays DISABLED.
Corrections: (1) Protected result-file permissions — ab_result_store.py gained an
explicit publication permission policy (`configure_publication_permissions`: temp files
are private 0600 while writing; the APPROVED mode+group are applied via chmod-exact +
chown BEFORE the atomic os.replace, umask-proof; a configured policy on a non-POSIX
platform fails closed) plus an inter-process store lock (_StoreLock: exclusive flock /
Windows LockFile on .ab-store.lock 0600) serializing write_initial_result /
transition_result / retain_results, so conflicting identities can no longer replace each
other, ownership cannot be established twice concurrently, terminal outcomes cannot be
silently overwritten and retention cannot race. (2) Staging permission facts corrected
everywhere (INSTALLATION-PLAN.md §§2-3/8-9, SERVER-INTEGRATION-CONTRACT.md,
README.md, CLAUDE.md): the owner's inventory confirms chroot root root:root 0755 —
**M-2 RESOLVED**; staging/ and staging/disk-analyzer/ are abdeploy:abdeploy 0750 with
artifacts 0640 — PRESERVED unchanged, never loosened; abdeploy's read access to the
protected area is granted through the new dedicated read-only group `abrelease-read`
(results dir abresults:abrelease-read 2750 setgid, published files 0640), never world
bits. (3) test_posix_permissions.py rewritten — correct setpriv invocation (the old
harness duplicated --reuid and never configured supplementary groups), the identity
switch is verified before any negative permission test is accepted (a setpriv launch
failure can never count as a successful permission-denied test), no permanent OS
accounts, unavailable root-dependent tests report NOT RUN. NOT RUN on this Windows
host — exact commands recorded in TEST-RESULTS.md. (4) Rehearsal request correlation
completed — the rehearsal path mints its OWN correlated 32-hex requestId bound to the
exact staged candidate identity BEFORE any externally visible operation; -IncludeZip is
preserved end-to-end through Manage-Release.ps1 (it used to be dropped by
Invoke-RehearsalAction); a validation result can never satisfy a rehearsal and never
overwrites the validation correlation evidence (tests SR19/SR20/MG9). (5) Interrupted
staging recovery is now evidence-based when the integration gate is enabled —
reconciliation correlates the authoritative result by full nine-field identity, performs
bounded read-only download-back SHA-256 comparisons of the finals, distinguishes
transfer success from validation outcome, and preserves UNKNOWN without authoritative
evidence (never infers success from filenames/sizes; manual quarantine still never
records Verified; a same-session named mutex prevents concurrent staging bypassing the
journal gate; tests JR11–JR15). (6) Server result-store concurrency hardened (tests
CC1–CC6e; Python suite 52 → 68 checks). (7) /opt/abservers/scripts/
ab-disk-results-process.py identified as a FUTURE integration dependency and documented
with its precise interface and the production-script collection list (INSTALLATION-PLAN.
md §12) — deliberately NOT implemented; no PASS-producing stub fabricated. Harness
expanded 166 → 174 tests (JR11–JR15, MG9, SR19–SR20): 174/174 PASS official run. One
harness-assertion correction during development (JR13 matched a substring that is
legitimately emitted for empty-remote finals notes — replaced with the
match-confirmation phrase, a precision improvement, no assertion weakened; details in
TEST-RESULTS.md). App suite 62/0/0; build 0 warnings/0 errors; Python contract 68/68.
No production action: nothing prepared, signed, staged, validated, deployed, tagged,
merged or published; production remains 1.2.0; Step 69B.2 NOT started.
**Protected server status infrastructure — STEP 69B.1 (2026-12-18, COMPLETE).**
Request correlation, protected-results contracts and interrupted-staging recovery —
all in tools\ + a new version-controlled server\linux\ directory; application version
stays 1.2.1 (no increment), no application source modified, development branch only,
NO production connection of any kind. Implemented: (1) NEW server\linux\ — shared
request/result contract library (ab_server_contract.py: schemaVersion 1, strict
whitelist validation, credential-content scanning, 32-hex request-ID generation,
path-safety checks; 52 behavioural checks PASS via `py -I server/linux/tests/
test_contract.py`), server-side request-intake classification (ab_request_intake.py:
ACCEPT/DUPLICATE/CONFLICT/MALFORMED/STALE/UNSAFE_NAME, content-based, mtimes never
trusted), authoritative result store (ab_result_store.py: atomic replacement,
forward-only lifecycle, retention by embedded timestamps, symlink/oversize rejection),
TEMPLATE systemd units (NOT installed), the reviewed installation proposal
INSTALLATION-PLAN.md (identities, permission matrix incl. parent traversal, M-1..M-5
flagged missing production information) and a POSIX-only permission battery recorded
NOT RUN with exact commands. Production scripts in /opt/abservers/scripts/ are NOT in
the repository and their contents are deliberately NOT invented. (2) Request
correlation: every staging operation generates a unique 32-lowercase-hex requestId
BEFORE any transfer and persists it with the complete candidate identity (manifest/
signature/exe/zip SHA-256 + version + operation) in a durable journal ({workspace}\
staging-operation.json + append-only staging-operations.jsonl; states INTENT ->
UPLOADS_DONE -> FINALS_VERIFIED -> REQUEST_SENT -> TRIGGER_CREATED -> COMPLETED,
forward-only). With the integration gate enabled, Stage-Release.ps1 additionally
commits a correlated request file under /staging/disk-analyzer/requests/ (temp name
-> no-clobber rename -> download-back SHA-256 verification). Legacy VALIDATE /
DEPLOY-DRYRUN triggers are unchanged; legacy 12-char request records are
informational only and can NEVER establish automated success. (3) Integration gate:
{workspace}\server-integration.json — ABSENT/malformed/not-explicitly-true = DISABLED
(the default); disabled means status actions make NO remote connection and staging
behaves exactly as before. Enablement is a human action (menu 21; typed ENABLE/
DISABLE). (4) Server status actions: Manage-Release menu 17–21 — validation-status /
rehearsal-status (read-only protected-results retrieval via the existing SFTP alias:
shape validation before any field is trusted; NINE-field identity correlation;
operations never cross-authorize; malformed/oversized results are MALFORMED/UNTRUSTED
rows; bounded polling via -ServerStatusPollSeconds/-ServerStatusPollTimeoutSeconds,
never infinite), reconcile (human-confirmed quarantine of an unresolved/malformed
journal; remote observations INFORMATION ONLY; never deletes, never mutates remote),
operations (read-only outstanding view), enable-server-integration. (5) Interrupted
staging recovery (Step 69A.2 remaining issue): an unresolved journal BLOCKS staging
before any remote connection; an INTENT journal is cleared only when a read-only
remote probe POSITIVELY shows no externally visible effect (no finals/trigger/upload
temps); any later unresolved state ALWAYS refuses; a missing server result alone never
proves a request was never received; human gates preserved. Harness expanded 138 →
166 tests (SR1–SR18 protected server status client; JR1–JR10 journal recovery) —
results recorded in TEST-RESULTS.md. App suite and build re-verified this session
(recorded in TEST-RESULTS.md). Owner read-only production assessment (2026-12-18)
RESOLVED M-1 for the validation service and was incorporated into the plan
documents: effective validation unit User=abdeploy/Group=abdeploy, ExecStart
validate-signed-release.py delivered by the drop-in override
10-signed-validation.conf, ProtectSystem=strict with empty ReadWritePaths,
trusted public key /opt/abservers/keys/disk-analyzer.xml (root:root 0644),
trusted scripts dir /opt/abservers/scripts/ (root:root 0755), both path watchers
ACTIVE, single 25 GB filesystem (24 GB free) shared by staging/website/backups.
INSTALLATION-PLAN.md §§2-3, 5, 7-10 updated accordingly: narrowly scoped
abresults staging access (traverse+read of requests/ only, write only to the
protected area), explicit ReadWritePaths for the strict-mode unit, preservation
requirements (override + public key never replaced; SHA-256 verified before/
after), capacity note, M-list statuses (M-1 resolved/rehearse residual, M-3
partial, M-2/M-4/M-5 open). Production was NOT modified. No production action:
nothing prepared, signed, staged,
validated, deployed, tagged, merged or published; production remains 1.2.0; server-side
infrastructure PROPOSED, not installed; integration stays DISABLED until a human
enables it after installation.
**Release-tooling hardening — STEP 69A.2 (2026-12-18, COMPLETE).** Resume/drift and
evidence hardening, all in tools\ only — application version stays 1.2.1 (no increment),
no application source modified, development branch only. Corrections: (1) Guided-workflow
resume now PRESERVES recorded identity fields across resumes (the state rebuild used to
zero them, so the first resume destroyed the drift-detection evidence); an evidence map
makes each identity-bearing stage (production-baseline, build, verify-candidate, sign,
verify-signed, stage) require its own identity field in workflow state — a claimed stage
without evidence is invalidated along with everything downstream, so an editable
completedStages array alone can never establish success; external-confirmation stages are
stripped from claimed completions on EVERY resume; signing-receipt identity drift
(changed/replaced/deleted SIGNING-RECEIPT.txt) invalidates sign onward; an -IncludeZip
preference drift invalidates staging-authorize onward. (2) The signing-receipt parser
now recognises the EXACT production format (Sign-PreparedRelease.ps1 appends an
annotation to the Manifest SHA-256 line) and fails closed unless every required hash
field appears exactly once with exactly 64 hex characters and the verification line
reports PASS; the approval summary now cross-checks ALL FOUR receipt hashes against the
artifacts on disk now (missing artifact = blocking MISMATCH). (3) Get-CandidateInfo
passed no -TrustKeyPath to Test-UpdateManifest.ps1 — the child always failed parameter
binding, silently turning every candidate signature check into FAIL; the trust key is
now passed explicitly. (4) Test-ProductionRelease.ps1 production mode now requires the
manifest ZIP URL to BE the canonical production ZIP URL (exact match, not merely
well-shaped) and product-page links to resolve EXACTLY to the canonical EXE/ZIP URLs
(userinfo/query/fragment/non-default-port rejected); candidate latest.json and
latest.json.sig are compared byte-for-byte against the downloaded production bytes and
all four candidate evidence rows are MANDATORY under -Strict (missing evidence → FAIL).
(5) Invoke-SignAction refuses the Windows PowerShell ISE host (cannot reliably deliver
an interactive masked password to the child signing process), recording the refusal in
release-history.jsonl. Harness expanded 115 → 138 tests (WF15–WF20, RS1–RS9,
TP13–TP20) — 138/138 PASS. App suite: 62 passed / 0 failed / 0 skipped (9.9 s; T08
PASSED this session); build 0 warnings / 0 errors. No production action: nothing
prepared, signed, staged, validated, deployed, tagged, merged or published; production
remains 1.2.0.
**Release-tooling corrections — STEP 69A.1 (2026-12-18, COMPLETE).** An independent
source review of a2d83cc (STEP 69A) confirmed release-management defects; all were
corrected in tools\ only — application version stays 1.2.1 (no increment), no
application source modified, development branch only. Corrections: (1) the guided
workflow now FAILS CLOSED for external outcomes — the server-validation,
rehearsal-request and rehearsal-confirm stages record a de-duplicated PENDING request,
state the Step 69B integration limitation and PAUSE with exit code 3
(halted-pending-external-confirmation); pending outcomes are never recorded as
Verified/Completed and no upload/trigger is ever repeated automatically. (2) Resume
never blindly trusts saved state: dependency-aware invalidation revalidates every
recorded identity (pending version, source commit, authenticated production baseline,
EXE/manifest/signature/ZIP SHA-256) and cuts the completed list at the EARLIEST
drifted stage, invalidating downstream authorizations; corrupt state is quarantined.
(3) verify-candidate/verify-signed gained fail-closed candidate-existence guards — root
cause of the WF8 failure: Get-ReleaseStatus.ps1 exits 0 when the candidate is merely
PENDING (diagnostic by design), which let a missing candidate pass a mandatory stage.
(4) Standalone CLI actions return meaningful exit codes (0/1/2/3); readiness FAIL rows
block preparation; production-verification failure propagates. (5) Canonical portable-
ZIP download URL contract (one shared builder; https://abservers.com/downloads/disk-
analyzer/ABDiskAnalyzer-<v>-win-x64.zip; HTTPS/hostname/exact-path enforcement, no
ports/query/fragment/userinfo, no redirects) with bounded ZIP decompression and
embedded-exe size+SHA cross-check against the authenticated standalone executable
(Test-ProductionRelease.ps1 + Stage-Release.ps1). (6) verify-published resolves the
target version itself and verifies STRICTLY (older/unexpected baseline cannot count as
success). (7) Invoke-ChildTool streams child stdout instead of capturing it, so
interactive prompts stay visible and child output can never pollute return values.
Harness expanded 96 → 115 tests (WF1–WF14 behavioral guided-workflow tests, TP8–TP12
ZIP URL contract) — 115/115 PASS. App suite this session: 61 passed / 1 failed — the
single failure is T08, the documented environment-sensitive elevated-session test
(session token verified elevated; not modified/weakened/skipped); build 0 warnings /
0 errors. No production action: nothing prepared, signed, staged, validated, deployed,
tagged, merged or published; production remains 1.2.0.
**Windows release-management consolidation — STEP 69A (2026-12-18, COMPLETE).** New
tools\Manage-Release.ps1: the single central entry point (interactive menu 01–16 +
`-Action <name>` for individual invocation; colour-coded Green/Yellow/Red/Cyan; ISE and
PS 5.1 compatible; child tools run as separate processes so no child can terminate the
session). New tools\Test-ProductionRelease.ps1: read-only HTTPS production verification
(size-capped manifest fetch, RSA-PSS signature verified before any field is trusted,
tamper/redirect fail-closed, isolated temp dir, never executes downloads, -TrustedHosts
seam). Stage-Release.ps1 gained -IncludeZip (ZIP preflight: exactly one unversioned
entry, byte-identical to the standalone signed exe; the 3-artifact workflow is retained
during the transition — the ZIP is uploaded only when the switch is given; the production
manifest contract is UNCHANGED; the proposed backward-compatible ZIP trust mechanism is
documented in SERVER-INTEGRATION-CONTRACT.md as PROPOSED, not implemented). Release
Configuration library now honors a caller-provided $script:RepoRoot (isolation-seam fix).
Test harness expanded 73 → 96 tests (MG1–MG8, TP1–TP7, Z1–Z5, PR1–PR3) — 96/96 PASS.
Three real infrastructure bugs found and fixed (child-stdout leak in Invoke-ChildTool;
-ListActions showing menu keys instead of action names; unconditional $script:RepoRoot
overwrite defeating -ProjectRoot). Test banner drift fixed: the test harness now derives
its version from the authoritative assembly (BuildInfo.cs, T58 regression coverage;
banner showed 1.2.0 while the app was 1.2.1). Pending version stays 1.2.1 (no increment
to 1.2.2). Owner validation recorded (TEST-RESULTS.md): the project owner independently
ran the full application suite NON-ELEVATED — Passed: 60, Failed: 0, Skipped: 0, 8.2 s —
and confirmed 13 feature areas; the Claude-session run after T58 was added: 62/0/0.
Server-status contract and website metadata contract are DESIGNED, not implemented
(SERVER-INTEGRATION-CONTRACT.md — Step 69B). No production action taken: nothing
prepared, signed, staged, validated, deployed, tagged, merged or published.
**v1.2.1 IN DEVELOPMENT (2026-12-18): Directory Explorer hierarchy visualization,
hierarchy-preserving sorting correction, UI defect fixes and usability.** Pending version
1.2.1 set via tools\Update-Version.ps1 (commit 613ed42); production remains 1.2.0 and the
signed v1.2.0 candidate was NOT touched. Implemented: (1) tree connector lines left of
folder names — lightweight per-visible-row OnRender element (Controls\TreeConnectorElement.cs)
driven by a continuation-flag wrapper (Controls\AncestorFlags.cs, which also resolved the
WPF MC4102 markup-compiler limitation on array-typed DPs); theme-aware brushes in both
themes, ~1 DIP guides, ~18 DIP indent/level, no Unicode line characters, scales 100–200%.
(2) Hierarchy-preserving sorting in DirectoryExplorerViewModel.Rebuild: each sibling group
sorted independently by the selected column with a deterministic name-then-path tie-break;
root at top, children beneath actual parents, expanded subtrees contiguous; actual
parent-child node references used (never indentation inference); identical-name folders under
different parents stay distinct. Fixed a product defect the new tests exposed: the unfiltered
view previously flattened the entire tree regardless of expansion state — descent is now
governed by expansion state (plus ancestor-of-match context while filtering, spec §8).
(3) Keyboard hierarchy navigation (Right expands / first-child selection, Left collapses /
parent selection) and chevron toggles that do not double-trigger row double-click.
(4) New setting "Show folder connection lines" (Directory Explorer section, default ENABLED,
portable settings, backward compatible, applies without restart, reset by Restore Defaults).
(5) Created/LastModified dates: real metadata for the scan root (ScanEngine) and an em-dash
(—) placeholder instead of DateTime.MinValue sentinel dates. (6) About-window Check for
updates button fixed (initialization-order defect) with duplicate-concurrent-check prevention.
(7) Update-check frequency shown as friendly labels (UpdateFrequencyLabelConverter); enum
values, serialization and scheduling unchanged. New regression tests T47–T56
(tests\ABDiskAnalyzer.Tests\TestsHierarchy.cs) covering §16 A–V. Verification: build 0
warnings/0 errors; application suite 58 passed / 1 failed (T08 — the documented
environment-sensitive elevated-session issue, not weakened); release-automation self-test
73/73 PASS. Unsigned local dev test build for manual verification:
artifacts\dev-1.2.1\ABDiskAnalyzer.exe (git-ignored, isolated from Release\ and from the
signed candidate directory; portable settings/state are created beside it only). Manual
E:\DiskAnalyzer-Demo verification is READ-ONLY (no content modification). Nothing published,
tagged, merged or deployed in this cycle.
**v1.2.1 connector/chevron visual refinement pass (2026-12-18, same dev cycle — project
owner's manual-test feedback; version stays 1.2.1).** Root cause of invisible expand/collapse
chevrons: MakeChevron created an OPEN StreamGeometry but OnRender drew it with
DrawGeometry(fill: null, pen: null) — an unfilled, unstroked geometry renders nothing.
TreeConnectorElement rewritten: chevrons are open polylines stroked with a dedicated 1.5-DIP
rounded pen (~8–10 DIP glyph; right = collapsed, down = expanded, absent for childless);
all hierarchy ink now sits on one lattice P(k) = k·18 + 10 shared by every chevron centre and
every sibling-group guide column, so a parent's chevron aligns EXACTLY with the vertical
guides carrying its children (previously misaligned by 19 DIP) and guide column / elbow /
chevron / name are strictly ordered and non-overlapping within a row; the ancestor loop no
longer double-paints the own-group column (j < level only — no opacity accumulation);
coordinates are pixel-snapped (half-integer) so 1-DIP strokes are crisp and continuous
across adjacent rows; the expansion hit target is restricted to the chevron strip (±8 DIP)
with a position filter in the click handler, so guide lines can never trigger expansion;
childless elbows extend to the name, expandable elbows stop a small gap before the glyph.
Themes: Brush.TreeConnector #B3718096 (dark 70%) / #BF8495A8 (light 75%), hover #D9…;
new Brush.TreeChevron #A8B8CC (dark) / #475569 (light) + hover variants. The Explorer Name
column got a column-scoped CellStyle (Padding 8,0, BasedOn the shared style) removing the
4-DIP inter-row gaps the shared 8,2 cell padding introduced between vertical segments.
New rendering regression test T57 (RenderTargetBitmap on an STA thread): chevron ink present
for collapsed/expanded rows and absent for childless rows, single-stroke alpha (doubled
strokes would composite ~112 vs 64), lattice alignment of guide columns, separation bands,
connectors-off still shows chevrons, hit-target contract. Verification: build 0 warnings /
0 errors; app suite 59 passed / 1 failed (T08 environmental only). Dev exe rebuilt at
artifacts\dev-1.2.1\ABDiskAnalyzer.exe (66,141,657 B, compressed single-file via the
mandatory win-x64 profile). Production remains 1.2.0; no production action taken.
**v1.2.0 OFFICIALLY RELEASED to production (2026-12-18, COMPLETE).** GitHub release
finalization executed under explicit project-owner authorization: (1) development
(a9d83c874833dba4d0bd15b4cc80413501e7f0d8) fast-forward-merged into main
(01b3436… → a9d83c8…, normal non-force push; origin/main verified); (2) annotated tag
v1.2.0 created DIRECTLY on the production build commit
7085a129382fe567cf5e9c735fa6caa880ba2919 (tag object 946df71…, remote dereference
verified; v1.1.0 tag untouched) and pushed; (3) GitHub Release "AB Disk Analyzer v1.2.0"
published as official stable (non-prerelease) with exactly six assets — exe 66,135,098 B
SHA-256 911A5207…05B2, zip 60,558,140 B 8DBFABD5…61B5, both .sha256 sidecars,
latest.json 3,148 B 23713F04…89F8, latest.json.sig 512 B 2ADC0F03…C14C — all six
downloaded back into an isolated directory and SHA-256-verified byte-identical to the
human-signed candidates BEFORE publishing. Pre-publish integrity re-verified: the
manifest signature verifies over the exact bytes with the embedded production PUBLIC trust
key (tools\Test-UpdateManifest.ps1, exit 0); all five production URLs HTTP 200 with
matching Content-Length. Release URL:
https://github.com/alanaction/AB-Disk-Analyzer/releases/tag/v1.2.0. Known issue recorded
for the next cycle: the shipped v1.2.0 About window does NOT display a Check for updates
button (manual checking: Settings > Updates > Check for updates now) — CHANGELOG.md,
ROADMAP.md and the GitHub release notes state the correct path; the candidate directory
was NOT modified; pending-release.json remains 1.2.0; the proposed v1.2.1 backlog is
recorded in ROADMAP.md (not started). The docs-only commit recording this finalization
stays on development and is deliberately NOT merged to main during this task.
**Release-automation toolchain implemented (2026-12-17).** The full release-management
workflow is now automated and self-tested: tools\ReleaseConfiguration.ps1 (single source
of app-specific release configuration), Update-Version.ps1 (semantic versioning: numeric
per-segment comparison, downgrade refusal, MAJOR gate, csproj/app.manifest/pending-state
synchronization — pending version stays 1.2.0), Update-Changelog.ps1 (pending/release
sections, entry validation), Prepare-Release.ps1 (preflight, 49/0/0 test gate, mandatory
win-x64 publish, artifacts under E:\ABServers\Deployment\DiskAnalyzer\<v>\),
Sign-PreparedRelease.ps1 (HUMAN-OPERATOR ONLY — never run by automation against
production), Stage-Release.ps1 (SFTP staging, unique temp names, remote size
verification, no-clobber rename, DEPLOY-DRYRUN/VALIDATE triggers only),
Get-ReleaseStatus.ps1 (honest PENDING/UNKNOWN reporting) and
Test-ReleaseAutomation.ps1 (42/42 PASS — results in TEST-RESULTS.md). The harness found
and fixed two real Stage-Release bugs plus two PowerShell 5.1 pitfalls (WhatIf-sensitive
Get-FileHash; ExportParameters($false) excluding the private key). New docs:
VERSIONING.md, RELEASE-AUTOMATION.md, DEPLOYMENT.md. Nothing was signed, staged,
published, merged or tagged; production infrastructure untouched; pending version remains
1.2.0.
**Security/reliability/correctness review of d5ca042 (2026-12-17, COMPLETE).** Targeted
review hardened all five release tools before any official v1.2.0 candidate: Sign-PreparedRelease
(16 ordered fail-closed pre-sign checks before any private-key access or password prompt,
post-sign read-back verification, SIGNING-RECEIPT.txt), Stage-Release (unique temp upload
names, remote-collision local backup with hard refusal on backup failure, per-path size +
download-back SHA-256 verification, cleanup on failure, -Rehearse uploads NOTHING except
DEPLOY-DRYRUN and requires artifacts already staged), Prepare-Release (deterministic
win-x64 publish, PE architecture 0x8664 + embedded trust-key needle + smoke test, hidden
staging dir finalized by Move-Item only after every validation, ZIP contract: unversioned
byte-identical entry, 7-file candidate contract, existing candidates never overwritten),
Update-Version (offline mode records classification without mutating the version; explicit
-TargetVersion is applied), Test-ReleaseAutomation (20 → 42 tests: V1–V10, C1–C5, P1–P6,
SG1–SG7, S1–S12, G1–G2 — all PASS). Build 0 warnings/0 errors; application suite 48
passed / 1 failed (T08 — elevated-session environment issue, documented, not a code
regression). Finding that must gate the official release: the pre-hardening local candidate
E:\ABServers\Deployment\DiskAnalyzer\1.2.0\ contains a VERSIONED ZIP entry
(ABDiskAnalyzer-1.2.0.exe) and must be re-prepared with the hardened tooling before it is
signed or staged; it was left in place untouched (do not delete/overwrite restrictions).

**Final release-readiness corrections (2026-12-17, COMPLETE).** Three corrections before
the first official v1.2.0 candidate: (1) CHANGELOG.md's finalised 1.2.0 section was
rewritten to public-facing content only — direct section edit per explicit user
instruction (Update-Changelog.ps1 manages only the pending section; the tooling rule was
overridden deliberately). Internal development history (spec amendment, signing-tool
implementation, test identifiers, trust-key installation history, the DPAPI password fix)
remains recorded in PROGRESS.md / TEST-RESULTS.md / UPDATE-SYSTEM.md; the stale
"empty placeholder" trust-key statement was removed with the rewrite. Generated release
notes are now 10 user-facing bullets (Added + Security) plus Prepare-Release's fixed
Installation block. (2) Executable version comparisons are now exact numeric: the shared
helper Test-ExecutableVersionMatch (ReleaseConfiguration.ps1) replaces the StartsWith
checks in Prepare-Release.ps1 and Sign-PreparedRelease.ps1 — three-component app vs
four-component file versions are normalised to 1–4 numeric segments; malformed/empty/
over-long input fails closed (EV1–EV7 regression tests, incl. an EV7 source guard).
(3) Staging failure recovery: Stage-Release.ps1 now automatically restores replaced
remote finals from the verified local backup on rename failure (restored content is
download-back SHA-256 verified; unexpected finals are removed and their absence confirmed
via a directory listing); incomplete restoration reports the exact remaining remote state
plus recovery instructions; every rename failure still fails the run, so VALIDATE /
DEPLOY-DRYRUN is never created after unsuccessful staging (S13–S15 tests, mocked sftp).
Validation: harness 52/52 PASS; build 0 warnings/0 errors; application suite 49/49 in two
consecutive runs — T08 PASSED in this session (the earlier elevated-session environment
failure did not reproduce; the test was not modified); production baseline authenticated
1.1.0; pending version remains 1.2.0; embedded trust key origin=prod with fingerprint
ffa87ea1…c40e6 unchanged; no candidate prepared, nothing signed, staged or published.

**SFTP staging hardening before the first official deployment (2026-12-17, COMPLETE).**
Two confirmed defects in Stage-Release.ps1 were corrected against the human-signed,
immutable v1.2.0 candidate (E:\ABServers\Deployment\DiskAnalyzer\1.2.0\ — untouched).
(1) Trigger execution during recovery: the collision backup previously included any
pre-existing VALIDATE trigger in the restored set, so a rename-failure recovery could
put-overwrite and effectively re-authorize server-side validation. Trigger files
(VALIDATE / DEPLOY-DRYRUN / DEPLOY) are now excluded from backup, restoration and
removal at both the caller and the Restore-RemoteFinalsFromBackup loop ($triggerNames
guard); only release artifacts participate in rollback; recovery never writes any
trigger; the VALIDATE trigger is still requested only after all artifacts transferred
AND independently verified. (2) Fail-closed remote listing: the initial remote directory
listing now aborts staging immediately on a nonzero exit, a timeout or any
unexpected/unparseable output — an unknown listing is never treated as "empty"; only a
genuinely empty directory (listing succeeds, zero entries) is accepted as empty, so
collision detection can no longer be bypassed. Step-5 final-verification failures now
also route through the shared Invoke-StagingFailureRecovery before the run fails.
Behavior change (documented limitation): a missing/unlistable remote staging directory
now BLOCKS staging until it is provisioned. Verification: harness expanded 52 → 63
tests (S16–S26: fail-closed listing abort/timeout/junk-output, genuinely-empty success,
trigger preservation under partial/total rename failure, failed recovery listing,
failed final hash verification, unrelated-file preservation, log-level trigger guard) —
63/63 PASS, mocked sftp only; no production connection, upload, trigger or signing.
Application suite in this session: 48 passed / 1 failed — the single failure is the
documented environment-sensitive T08 (this session's token verified elevated / High
Mandatory Level; no application source modified, so unrelated to these tooling changes;
the test was not weakened). Nothing staged, signed, published, merged or tagged; pending
version remains 1.2.0.

**Staging-automation correction after an independent review of 478989a (2026-12-18,
COMPLETE).** All three defects the review identified in the SFTP staging hardening commit
were confirmed real and corrected; the human-signed v1.2.0 candidate was NOT touched
(verified unchanged against SIGNING-RECEIPT.txt: exe 911A5207…05B2 / 66,135,098 bytes,
zip 8DBFABD5…61B5 / 60,558,140 bytes, latest.json 23713f04…89F8, latest.json.sig
2adc0f03…c14c — all four hashes match; trust anchor keyOrigin=prod SPKI ffa87ea1…c40e6).
(1) Windows OpenSSH client compatibility — the defect that blocked ALL real staging: the
fail-closed remote-listing parser accepted only the conventional Unix `ls -l` shape, but
the real Windows OpenSSH client emits `sftp>` command echoes, masked permissions
`-rw-******`, `?` link counts, numeric uid/gid, `Dec 17 11:09` timestamps and ABSOLUTE
remote paths, so every real listing was rejected and full paths broke collision detection.
A shared robust parser (Resolve-RemoteListingName / Convert-RemoteListingToChildNames in
Stage-Release.ps1) now normalizes BOTH client shapes to exact immediate child names and is
used by the initial pre-inspection AND every recovery inspection; it ignores only
recognized echoes of commands the tool itself issues and fails closed on foreign/traversal
paths, ambiguous duplicates, malformed lines and unsupported types; Get-SftpLsSizes got
the same structural treatment. (2) The step-5 final size verification failure now routes
through Invoke-StagingFailureRecovery (previously a bare Fail-Stage bypassing recovery).
(3) Latent PS 5.1 defect fixed: `return ,$names` collapses a single-element array to
$null (now a comma-output idiom). Harness expanded 63 → 73 tests (S27–S36: real Windows
OpenSSH output shape end-to-end, echo-only empty directory, filename with spaces,
fail-closed foreign/traversal/duplicate/unrecognized-echo, size-mismatch recovery routing
— byte-identical restoration, removal+confirmed-absence, verbatim UNRESOLVED reporting) —
73/73 PASS, mocked sftp only; all 63 pre-existing tests retained and passing. Application
suite: 49/0 in two consecutive runs this session (T08 PASSED; session verified elevated —
the test was not modified or weakened). No real SFTP connection, upload, trigger, signing
or app source change; version remains 1.2.0.

**v1.2.0 in progress: application update system (user authorization 2026-12-16 — an
intentional, spec-amending change to the original "no auto-update" rule).** Implemented:
Services/Updates engine (UpdateService, UpdateManifest, UpdateVerificationService,
UpdateDownloadService, UpdateInstallationService, UpdateRollbackService, UpdateSettings,
UpdateVersion, UpdateConfiguration, UpdateState, UpdateResult), UpdateViewModel +
themed UpdateWindow dialog, Settings Updates panel + About "Check for updates" button,
startup auto-check (default ON, 24 h, post-render, never blocks startup, no CLI checks),
RSA-3072/PSS-SHA256 detached-signature verification (fail closed — the embedded trust key
is now the permanent production PUBLIC key, keyOrigin="prod", installed 2026-12-17 02:31
UTC per the key header; the matching private key lives outside the repository), portable
self-update via an INDEPENDENT helper copy run from
%TEMP% with `--ab-update-helper <statePath>` (helper re-verifies the signed bundle
against its embedded key, derives the target from the kernel-reported parent process,
cross-checks the state file, exit codes 0–15, diagnostic log). Production-readiness
review (2026-12-16/17) added: readiness handshake fixing a real parent-exit/self-
extraction race (the updating process stayed alive until the helper's fail-closed parent
guard confirmed it — without it the guard always failed closed because the parent exited
during the helper's single-file extraction); MSBuild publish gate
(tools\Assert-UpdateTrustKey.ps1, wired into the csproj BeforeTargets="Publish") that
fails any production publish whose embedded trust key is missing/malformed/test-origin;
authenticated ABUPRK2 encrypted private-key container; isolated E2E self-update suite
(tools\Test-EndToEndUpdate.ps1 + UpdateE2EChannel, disposable keys, two separately
published 99.0.0/99.0.1 builds) — PASSED ALL CHECKS 2026-12-16 (scenarios A–D:
successful update with settings preservation, invalid-signature rejection,
modified-download rejection, failed-startup auto-rollback with restore + rollbackCount=1
+ .failed diagnostics; scenario E cancellation documented as covered by T41/T29/T38;
full results in TEST-RESULTS.md); E2E iteration also found and fixed a product bug:
the E2E-channel startup path never loaded the portable settings, so the first update
check persisted default-constructed AppSettings over the user's file — App.xaml.cs now
calls AppServices.Settings.Load() before the channel runs; test T45 (E2E channel
fail-closed gate).
backup (.abrollback) + startup health audit + rollback loop guard, portable settings for
update preferences, signing tools in tools\ (New-UpdateSigningKey / New-UpdateManifest /
Sign-UpdateManifest / Test-UpdateManifest + UpdateSigningCommon), docs UPDATE-SYSTEM.md /
RELEASE-PROCEDURE.md / SIGNING-KEY-MANAGEMENT.md. Version bumped to 1.2.0 (csproj,
app.manifest, test banner). Suite: 48 passed / 0 failed (T45 corrected for the real
production trust key — see below; T08's earlier elevated-session failure did not reproduce
in the non-elevated session, documented in TEST-RESULTS.md). New docs: UPDATE-SYSTEM.md,
RELEASE-PROCEDURE.md, SIGNING-KEY-MANAGEMENT.md. Remaining before a public release:
publish the signed manifest pair to abservers.com. Nothing published anywhere; development
branch only. Follow-up fix
(2026-12-16): tools\UpdateSigningCommon.ps1 Read-SecurePasswordOnce confirmation compared
two independently encrypted ConvertFrom-SecureString results — unreliable (DPAPI envelopes
differ for identical plaintext), so matching passwords were rejected. Now compared by
secret content via Test-SecureStringEqual (constant-time, unmanaged buffers); empty
passwords are rejected. Verified with disposable in-memory credentials (15/15 checks) and
the full isolated E2E suite re-run (see TEST-RESULTS.md). No production keys generated;
production trust key untouched. Follow-up (2026-12-17): the USER generated,
cryptographically verified and installed the permanent production trust key (PUBLIC only,
keyOrigin="prod", RSA-3072, src\ABDiskAnalyzer\Resources\UpdateTrust\
update-trust-key.xml) — the key file is committed as-is, never regenerated or modified
by this project's tooling. T45's two obsolete placeholder assertions were REPLACED with
meaningful coverage: the embedded resource is verified to contain valid RSA-3072 SPKI
material with keyOrigin="prod" (public key only — no private key accessed, no password
requested), the E2E gate is verified shut for the embedded production key, and each gate
condition (empty test-origin material / malformed material / injected non-test origin /
unknown origin / valid disposable TEST key) has its own assertion. Suite: 48/48.

**v1.1.0 complete (+ treemap crash hotfix + Directory Explorer folder deletion).** File-deletion
feature (user-authorized spec amendment) implemented, tested, UI-verified (42/42 UIA checks)
and released locally in `Release\` (nothing uploaded anywhere). Newest addition (user request
2026-12-16): the Directory Explorer right-click menu now offers Delete / Permanently Delete
(for selected FOLDER rows) plus Del / Shift+Del, reusing the D-008 pipeline with folder
guardrails (drive/share-root and reparse-point refusal, creation-time identity check, scanned
root excluded, Read-Only Mode blocks identically); suite now 37/37. Also fixed the user-reported
intermittent treemap
crash ("Width and Height must be non-negative."): float accumulation in the squarified
strip-shrink produced a negative Rect dimension; the algorithm now lives in WPF-free
`Controls\SquarifiedTreemap.cs` with shrunk dims clamped to ≥ 0 (root cause + verification in
TEST-RESULTS.md). Also fixed the user-reported dark-theme menu legibility problem: the framework
default ContextMenu template's system-color chrome painted over popups; the app's ContextMenu
style now supplies its own theme-driven ControlTemplate, and menu gesture hints use Brush.TextSecondary
(~4.9:1 on dark) with OnAccent on highlight. Also fixed the user-reported dark-theme bar-legibility
issue: Brush.Track (#26334A) was within 1/255 of the alternating-row colour (#263449); it is now
#131C2C, a recessed groove darker than every row background (pixel-verified in
verify\track-run\explorer-dark.png). Also adjusted the user-requested percent-bar column
padding: PercentBar now insets track+fill by 4 DIU per side so the bars no longer touch the
column boundaries (pixel A/B verified: fill extent 416..539 → 420..535 between the old and
new exe). Also fixed the user-reported dark-theme Duplicate Files checkbox legibility (black-on-dark
labels): Controls.xaml now carries an implicit CheckBox style themed with Brush.TextPrimary, fixing
every checkbox in both themes (including Settings); the label spelling was corrected to
"Recognize hard links". Also, per user request, the three location-picker toolbar buttons
(Select Drive / Select Folder / UNC Path…) were nested into a single "Select ▾" drop-down
menu (same commands; toolbar-only change). Also, per user request 2026-12-16, README.md
gained a "Logical size vs. allocated size" section (sparse/compressed files, virtual
disk images, the 512 GiB-logical / 2.9 GiB-allocated example, and which measurement to
prioritize for reclaiming space — docs-only change). Also fixed the user-reported treemap geometry bug
(blocks outside the boundary, not scaling with window size): `SquarifiedTreemap` transposed
each strip's advancing axis, so the cell union was never the source rectangle; cells now
advance along their strip's own axis and the union tiles the control exactly at any size
(T33 strengthened with a tiling invariant; visual probe evidence in TEST-RESULTS.md). Also,
per user request, corrected the Settings label spelling "Treemap colour mode" → "Treemap
color mode" (display text only). Current Release\ artifacts are the settings-spelling build
(exe SHA-256 5F603071…, see below). v1.0.0 was a read-only analyzer; v1.1.0 adds explicit,
guarded user-authorized deletion of files (Recycle Bin / permanent), and — per the
2026-12-16 user request — folders selected in the Directory Explorer tab. Deletion sits
behind Read-Only Mode (default ON) and confirmation dialogs. See CLAUDE.md scope rules,
D-008/D-009, PROJECT_SPECIFICATION.md addenda, CHANGELOG.md 1.1.0.

## Environment
- Windows 11 Pro (10.0.26300), x64
- .NET SDK 10.0.405 installed; .NET 8.0.34 runtime + WindowsDesktop 8.0.34 targeting available
- Reference project E:\Claude\ABSystemMonitor exists (read-only reference; targets net8.0-windows)
- Solution file is **ABDiskAnalyzer.slnx** (not .sln)

## Completed
- [x] Phase 1: solution, app + test projects, branding dictionaries (Dark/Light/Controls), icon, publish profile
- [x] Phase 2: scanning engine (Win32 find enumeration, aggregation, cancellation, error collection)
- [x] Phase 3: main window, flattened directory grid, drive picker, settings window, dark/light themes
- [x] Phase 4: treemap control, largest files/folders, file types, file age views
- [x] Phase 5: duplicate detection (size + content hashing + hard-link identity), UNC/network scanning support, FSLogix analyzer service
- [x] Phase 6: .abscan snapshots, snapshot comparison, CSV/HTML/JSON export, headless CLI
- [x] Phase 7: functional test suite — 37 tests (T01–T34 incl. T12a/b/c), 0 failures
- [x] v1.0.0 release + TwoWay-binding hotfix (root cause #6 in TEST-RESULTS.md)
- [x] v1.1.0 deletion pipeline (D-008): context-menu Delete / Permanently Delete (vector
      trash icons, red accent) wherever individual files are shown; Del / Shift+Del keys;
      Ctrl/Shift multi-selection; never snapshots, comparisons, virtual groupings or
      aggregated categories
- [x] Directory Explorer folder deletion (D-009, user authorization 2026-12-16): same
      context-menu actions + Del / Shift+Del on selected folder rows; guardrails — drive/
      share-root and reparse-point refusal, creation-time identity check (±2 s), scanned
      root excluded by the orchestrator, Read-Only Mode blocks identically; permanent =
      Directory.Delete recursive, Recycle Bin = same path-based SHFileOperationW call;
      ScanResultUpdater detaches the node, subtracts the subtree from every ancestor and
      collapses nested selections; tests T28 updated, T33a/T34 added (37/37)
- [x] v1.1.0 safety model: Read-Only Mode (default ON, enforced at UI *and* service layer),
      themed confirmations (Cancel = default, Escape cancels, no suppress option),
      per-file revalidation (existence, identity size+LastWriteUtc±2 s, directory/reparse
      rejection, in-flight dedupe), no ownership/permission/attribute changes, no
      elevation, no CLI deletion; every outcome verified by re-checking the filesystem
- [x] v1.1.0 deletion UX: progress window (current file, completed/remaining, cancel
      remainder), results window (deleted/recycled/failed/skipped + logical size +
      per-file errors), in-place scan aggregation update (no rescan; T32)
- [x] v1.1.0 verification: 37/37 unit tests (incl. T33a/T34 folder deletion); 42/42 UIA
      checks against the published exe (verify\uiA-verify.ps1, reproducible, re-run against
      the folder-deletion build); headless CLI of the published exe exit 0 with csv +
      .abscan output
- [x] Version single-source fix: AppInfo (reflection over InformationalVersion) replaces
      hardcoded "1.0.0" strings in CLI output, exports and snapshots; app.manifest
      identity bumped to 1.1.0.0 (root cause #17 in TEST-RESULTS.md)
- [x] README documentation (user request 2026-12-16): "Logical size vs. allocated size"
      section — sparse files, NTFS-compressed files, thin-provisioned virtual disk images,
      512 GiB logical / ~2.9 GiB allocated example, allocated size recommended for
      reclaimable-space analysis. Docs-only; no source changes. Suite re-verified 37/37
- [x] v1.2.0 application update system (user authorization 2026-12-16, D-010): signed
      manifest checks (RSA-3072/PSS-SHA256, fail closed), portable self-update with
      parent-process guard + backup/rollback + startup health audit, startup auto-check
      (default ON, 24 h, post-render, anonymous — no identity/telemetry transmission),
      Settings Updates panel + About check button + themed UpdateWindow dialog, signing
      tools in tools\, docs UPDATE-SYSTEM.md / RELEASE-PROCEDURE.md /
      SIGNING-KEY-MANAGEMENT.md; tests T35–T45 added (suite 48 passed / 0 failed — T45
      corrected 2026-12-17 for the real production trust key; see TEST-RESULTS.md). The
      production PUBLIC trust key is installed (keyOrigin="prod", RSA-3072); the matching
      PRIVATE key is held by the user OUTSIDE the repository and outside the web server
- [x] Release-automation toolchain (2026-12-17): semantic versioning (Update-Version.ps1,
      pending state tools\pending-release.json committed, stays 1.2.0), changelog automation
      (Update-Changelog.ps1), candidate preparation (Prepare-Release.ps1 — preflight, test
      gate, mandatory win-x64 profile, 7 artifacts, ZIP byte-identity verified), human-only
      signing (Sign-PreparedRelease.ps1), SFTP staging (Stage-Release.ps1 — two real bugs
      found and fixed by the harness), honest status (Get-ReleaseStatus.ps1), self-test
      harness Test-ReleaseAutomation.ps1 (42/42 PASS after the 2026-12-17 hardening
      review); docs VERSIONING.md,
      RELEASE-AUTOMATION.md, DEPLOYMENT.md; C# suite 49/0/0 with new T46 (E2E channel
      gate key-strength hardening)
- [x] Windows release-management consolidation — STEP 69A (2026-12-18): central
      manager tools\Manage-Release.ps1 (menu 01–16 + -Action; guided 20-stage workflow
      with safe resume; approval gates refuse non-interactive sessions; structured
      release-history.jsonl), read-only production verifier
      tools\Test-ProductionRelease.ps1, Stage-Release.ps1 -IncludeZip (ZIP preflight:
      single unversioned byte-identical entry; 3-artifact workflow retained during
      transition), ReleaseConfiguration isolation-seam fix, dynamic test-harness version
      banner (BuildInfo.cs + T58), harness 73 → 96 tests (MG/TP/Z/PR groups) — 96/96;
      docs: SERVER-INTEGRATION-CONTRACT.md (Step 69B, PROPOSED),
      RELEASE-MANAGER-GUIDE.md; owner non-elevated suite run 60/0/0 recorded; pending
      version stays 1.2.1; no production action
- [x] Release-tooling corrections — STEP 69A.1 (2026-12-18): fail-closed guided
      workflow (external-confirmation stages pause with exit code 3, never success),
      dependency-aware resume invalidation, fail-closed candidate/signature existence
      guards in verify stages, meaningful standalone exit codes, canonical portable-ZIP
      download URL contract with bounded decompression + embedded-exe authentication,
      strict verify-published, streaming child-process output; harness 96 → 115 tests
      (WF1–WF14, TP8–TP12) — 115/115 PASS; docs updated (CLAUDE.md, RELEASE-AUTOMATION
      .md, RELEASE-MANAGER-GUIDE.md, TEST-RESULTS.md, PROGRESS.md); application version
      stays 1.2.1; no production action
- [x] Release-tooling hardening — STEP 69A.2 (2026-12-18): resume identity-evidence
      preservation, evidence-map enforcement (claimed stages require identity evidence),
      external-confirmation stages never trusted from state, signing-receipt fail-closed
      parser + four-hash approval cross-check, Get-CandidateInfo trust-key fix, canonical
      ZIP-URL exact match + strict candidate/product-page evidence escalation in
      Test-ProductionRelease.ps1, ISE signing refusal; harness 115 → 138 tests (WF15–
      WF20, RS1–RS9, TP13–TP20) — 138/138 PASS; app suite 62/0; build 0/0; application
      version stays 1.2.1; no production action
- [x] Protected server status infrastructure — STEP 69B.1 (2026-12-18): request
      correlation contract (unique 32-hex requestId bound to the exact
      manifest/signature/exe/zip identity), disabled-by-default integration gate,
      durable staging-operation journal (unresolved journal blocks staging; INTENT
      clears only on positive remote proof), human-confirmed reconciliation,
      protected-results client actions (Manage-Release menu 17–21, bounded polling),
      server\linux\ Python components (contract 52/52 checks; intake; result store; TEMPLATE
      systemd units NOT installed; INSTALLATION-PLAN.md with M-1..M-5 flagged);
      harness 138 → 166 tests (SR1–SR18, JR1–JR10); POSIX permission battery NOT RUN
      on Windows (exact commands recorded in TEST-RESULTS.md); no production connection,
      integration stays DISABLED until server infrastructure is installed and
      explicitly enabled; application version stays 1.2.1
- [x] Protected results permissions, rehearsal correlation and recovery corrections —
      STEP 69B.1.1 (2026-12-18): seven review defects corrected — result-file
      publication permission policy (0640 abresults:abrelease-read via umask-proof
      chmod+chown before atomic replace) + inter-process store lock serializing all
      store writes; staging-mode facts corrected to abdeploy 0750/0640 (PRESERVED)
      with M-2 RESOLVED and the abrelease-read read-only group design; POSIX battery
      rewritten (verified identity switch; NOT RUN on Windows, commands recorded);
      independent rehearsal request correlation with end-to-end -IncludeZip
      (SR19/SR20/MG9); evidence-based reconciliation (JR11–JR15); store concurrency
      (CC1–CC6e); ab-disk-results-process.py documented as a future dependency
      (INSTALLATION-PLAN.md §12, not fabricated); harness 166 → 174 tests — 174/174
      PASS; app suite 62/0; build 0/0; Python contract 68/68; application version
      stays 1.2.1; no production action
- [x] Git/GitHub integration (2026-12-16, user instruction): permanent development-only
      workflow + branch-protection approval rules recorded in CLAUDE.md; project-local Stop
      hook (.claude/settings.local.json, git-ignored) runs tools\Push-ClaudeChanges.ps1,
      which auto-pushes ONLY development to origin when unpushed commits exist, after
      verifying the remote URL and PRIVATE visibility via gh (fail closed; never stages,
      commits, force-pushes or touches main; outcomes logged to tools\sync.log)

## Outstanding (ordered)
- [x] Phase 8 (v1.0.0): WPF UI smoke test, single-file publish, portable execution verification, SHA-256 + zip
- [x] v1.1.0: deletion feature + tests + UIA verification + release artifacts (below)
- [x] Directory Explorer folder deletion (user request 2026-12-16) — implemented as
      D-009 (see Completed above); PROJECT_SPECIFICATION.md Addendum 2 records the scope
      amendment
- [x] v1.2.0 officially released 2026-12-18 (see Current phase): production deployment
      verified over HTTPS (five URLs, HTTP 200, sizes match); GitHub Release published
      (six assets, download-back SHA-256 verified); annotated tag v1.2.0 on build commit
      7085a12; main fast-forwarded to a9d83c8; known issue (missing About-window
      Check-for-updates button) recorded for v1.2.1 in ROADMAP.md
- [ ] Post-1.1 roadmap candidates (ROADMAP.md) — none committed
- [ ] v1.2.1 (user authorization 2026-12-18): implementation, automated tests and
      documentation COMPLETE on development; remaining — manual visual verification of the
      dev build against E:\DiskAnalyzer-Demo (read-only), then logical conventional commits
      and Stop-hook synchronization. NOT published, tagged, merged or deployed; production
      stays 1.2.0

## Release artifacts (Release\, 2026-12-16 — v1.1.0 + treemap crash hotfix + dark-menu legibility fix + Directory Explorer folder deletion + dark-theme bar-track fix + percent-bar column padding + dark-theme checkbox legibility + toolbar location-picker drop-down + treemap geometry fix + settings label spelling fix, local only)
- ABDiskAnalyzer.exe — 66,062,134 bytes, SHA-256 5F603071B73563AAF93D8E081EA72C07F4B8D4962E028BFEF684C2131632E8FB
- ABDiskAnalyzer-1.1.0-win-x64.zip — 60,485,354 bytes, SHA-256 6FCF7147768E5F3C3E828CCABE070509C8D75DD834FC1BE8B9910254366EDEED (contains ABDiskAnalyzer.exe, 66,062,134; round-trip verified)
- ABDiskAnalyzer-1.1.0-win-x64.exe.sha256
- (superseded 1.1.0 builds: exe SHA-256 B3A9FB6E… / zip 413D517F… — treemap-geometry build; exe SHA-256 22E04B7C… / zip 6AC0E419… — location-picker drop-down build; exe SHA-256 E5134338… / zip 7F5E208E… — checkbox-legibility build; exe SHA-256 0D156E3F… / zip 82EE29FE… — padding build; exe SHA-256 8DF56325… / zip 06547247… — bar-track-fix build; exe SHA-256 4897E1ED… / zip F0B49FA8… — folder-deletion build, 42/42 UIA; exe SHA-256 E026671F… / zip BAD0C2C2… — menu-legibility build; exe SHA-256 88D68F16… / zip 3C4D4EE8… — treemap-fix build; exe SHA-256 B0FDD15E… — first 1.1.0 build; v1.0.0 artifacts deleted — all hashes remain recorded in TEST-RESULTS.md history)

## Last successful build
- 2026-12-28 — `dotnet build ABDiskAnalyzer.slnx -c Release` — 0 warnings, 0 errors (app + tests)
- 2026-12-20 — `dotnet build ABDiskAnalyzer.slnx -c Release` — 0 warnings, 0 errors (app + tests)
- Published with `-p:PublishProfile=win-x64` (mandatory — see CLAUDE.md; the uncompressed
  manual single-file build crashes at startup)

## Next action
**STEP 70.1 — v1.2.1 production release preparation (2026-12-28, IN PROGRESS).** Scope shift
per owner instruction: from release-infrastructure development to release preparation (production
baseline 1.2.0 → target 1.2.1). Phase 1 repository reconciliation is COMPLETE: the three
uncommitted working-tree files were reviewed and confirmed to be the STEP 69B.2.9.3 corrections
— tools/Install-IsolatedTestHost.ps1 (+174: installer-identity allow-list for 69B.2.1/2/3+,
schemaVersion validated by presence, completion-marker object safety, validate-before-mutate
ordering, state-directory root-ownership enforcement + terminal state verification),
tools/rollback_harness_stubs.py (+112: chown/chmod changed from pass-through to stat-override-
aware storage), tools/test_installer_rollback_behavior.py (+519: scenarios S39–S44 — contradictory
completion evidence, identity/schema refusal, validation precedence, state-dir ownership, exact
native legacy-recovery reproduction, repeated-recovery archive preservation). Evidence verified
from the previous session: FULL harness 508/508 checks (tools/_69b29_full_harness.out; the 8
[FAIL] lines are all intentional failure-injection refusals; 508 = 434 at 69B.2.9.1 + 74 for
S39–S44), release-automation self-test 184/184, PowerShell parse check OK, py_compile OK,
production-IP refusal fail-closed EXIT=1, installer plan mode completed with no connection.
Re-verified in this session (2026-12-28): `dotnet build ABDiskAnalyzer.slnx -c Release` 0
warnings/0 errors; app suite 61 pass / 1 fail (T08 environmental — an elevated session bypasses
the deny ACE; the test was NOT weakened). The corrections are committed on development (conventional
commit; hash reported to the owner). DEFERRED per STEP 70.1 scope, recorded honestly: the full
69B.2.9.3 harness was NOT re-run under this session's scope — the 508/508 figure is previous-
session evidence; all remaining 69B isolated-test-infrastructure development is deferred; the full
installer rollback harness is NOT restarted; all existing tests and safety mechanisms are retained.
The 135 untracked tools/_*.out evidence files remain untracked per the established convention (no
such file is tracked in git). No application source modified; version stays 1.2.1; integration gate
stays DISABLED; no production access in this phase.
Phase 2 (release readiness) VERIFIED: version consistency (csproj / app.manifest /
tools/pending-release.json all 1.2.1); production baseline cryptographically ATTESTED with
tools/Test-ProductionRelease.ps1 -ExpectedVersion 1.2.0 — 22 checks, 0 FAIL (signature verified
before any field was trusted; production EXE SHA-256
911A520769B6FE657F505AFA9AA28778042983CD2FBA413CA40A2FF8550205B2, size 66,135,098; portable ZIP
byte-identical to the EXE; the legacy production manifest lacks zipSha256/zipSize — reported as
observed, never claimed); embedded trust key keyOrigin="prod" with SPKI SHA-256
ffa87ea1d68d21f9ff3a1fe2b653b357ba59eac7a6a9f127372c845c9dcc40e6 = the approved production
fingerprint (unchanged); all application update URLs are production abservers.com; tools/test-keys
empty and git-ignored; no development endpoints, test keys or credentials anywhere in the app.
Phase 3 (customer-facing release notes) COMPLETE: CHANGELOG.md rewritten — the mixed pending block
was replaced with an empty canonical `## [Unreleased]` pending block plus the finalised
customer-facing `## 1.2.1 — released 2026-12-28` section (7 bullet entries: 2 Added, 2 Changed,
2 Fixed, 1 Performance) covering exactly the owner-listed changes (hierarchy-preserving sorting,
tree connector lines, keyboard navigation, About-window Check-for-updates restoration, friendly
update-frequency labels, date-sentinel fix, virtualization-friendly rebuilds). Internal Step 69B.x /
harness / server-engineering content is EXCLUDED from the customer changelog per scope (the full
engineering history remains in PROGRESS.md and git history). Manifest pipeline verified by reading
the code: Prepare-Release preflight 4 extracts ONLY the bullet entries of the `## 1.2.1` section
and passes them to New-UpdateManifest -ChangelogFile, so the update-manifest changelog array is
exactly those 7 bullets (no prose paragraph is added to the 1.2.1 section, unlike 1.2.0, because
preflight 4 would fold prose into the manifest entries). Encoding preserved: UTF-8 no-BOM, CRLF.
FINDING recorded (DEFERRED — tooling not modified this session per STEP 70.1 scope):
tools/Update-Changelog.ps1 -Release has a splice defect — the finalised version section can end up
EMPTY with the bullets pushed into the fresh pending block (empirically confirmed on a copy), which
would fail Prepare-Release preflight 4; battery test C5 does not cover it (it asserts only the
heading exists and duplicate increments are refused). Workaround used for 1.2.1: direct
section editing, matching the documented 1.2.0 precedent. Fix belongs to a future
release-infrastructure phase.
Phase 4 (application verification) COMPLETE: `dotnet build ABDiskAnalyzer.slnx -c Release` —
0 warnings, 0 errors; application suite via the Windows PowerShell tool context — 62 passed /
0 failed / 0 skipped (T08 PASSED in this context; T08's deny-ACE premise is the documented
context-dependent condition recorded in TEST-RESULTS.md — the preparation session's earlier run
reported 61/1 with the same single environmental T08; the test was NOT weakened, modified or
skipped). Launch smoke test of the published executable is performed by Prepare-Release's
artifact verification (Phase 5).
Phase 5 (candidate preparation) COMPLETE: `tools\Prepare-Release.ps1 -Version 1.2.1` EXIT=0
(evidence tools/_701_prepare.out), run via the PowerShell tool so the preflight-6 suite child
inherits the deny-ACE-enforcing context. All preflights passed (version consistency; git branch/
remote; production trust key; authenticated baseline 1.2.0 strictly older than target; changelog
7 entries; free space); test-suite gate 62/0/0; mandatory win-x64 profile publish; executable
metadata 1.2.1.0 / x64 PE / embedded production trust configuration; launch smoke test PASSED;
ZIP byte-identity (single entry). Candidate UNSIGNED at
E:\ABServers\Deployment\DiskAnalyzer\1.2.1 — 7 files: EXE 66,141,667 bytes SHA-256
9FC2E0FB…8550E9; ZIP 60,565,665 bytes SHA-256 80332847…127D6; latest.json (UTF-8 no-BOM,
changelog = exactly the 7 customer bullets, production URLs only, mandatory=false); .sha256
sidecars; RELEASE-NOTES.md; RELEASE-SUMMARY.json (signed=false staged=false published=false,
testSuite 62/0/0, gitCommit cb1852b). All hashes independently recomputed and matched. No
overwriting (fresh candidate directory). STOP boundaries honoured: no signing, no upload, no
server trigger, no website change, no GitHub release/tag, no gate enablement. Signing is the
next human-operator action (tools\Sign-PreparedRelease.ps1 -Version 1.2.1, interactive).
**Native diagnostic findings, legacy manifest compatibility and apply validation — STEP
69B.2.9.1 (2026-12-22) is COMPLETE (repository corrections, local testing and documentation
only):** the owner executed the first native READ-ONLY diagnostic against the isolated test host
ABServers-Release-Test (10.0.0.149, Debian 13, Python 3.13.5) and reported the findings that
drove this step: installer state directory /var/lib/ab-disk-analyzer-installer is root:root
0755; an existing manifest.json originates from the ORIGINAL interrupted installer commit
e06541f; recovery evidence 0; rollback-failure entries 0; residual staging directories 1 found /
0 attributable; the preserved legacy staging directory /var/tmp/ab-di-stage-20261220114028;
identities abresults/abdeploy/group abrelease-read all absent; STATUS-AXIS-A: CLEAN;
STATUS-AXIS-B: UNKNOWN with "manifest validation: structure INVALID: installationComplete
missing or not a boolean"; bootstrap exit 1. Three root causes CONFIRMED against the actual code
and git history: (1) the pre-69B.2.9.1 structural validator REQUIRED installationComplete, so
the genuine e06541f 18-key legacy manifest was rejected as invalid (axis-B UNKNOWN) — the legacy
schema was verified directly from git history (e06541f write_manifest: exactly 18 keys — 5 scalar
strings installer/host/updatedUtc/baselineBackup/lastBackup + 13 attribution arrays, no
installationComplete, no schemaVersion; json.dump indent=2 sort_keys=True). (2) e06541f created
the state directory with mkdir -p and NO chmod 0700, explaining the observed root:root 0755.
(3) classify_installation categorized ANY existing manifest as REINSTALL without structural
validation — an independent-review finding, now fixed. Corrections: (a) ONE shared validator
(manifest_validation_line in the embedded bootstrap) now serves BOTH -Mode status and apply: it
verifies regular-file/non-symlink, JSON parse, exact key set (legacy 18-key e06541f shape OR
current 18+installationComplete+schemaVersion shape), string types, updatedUtc format, all 13
attribution arrays as string lists, schemaVersion discipline (int 2 only; presence requires
boolean installationComplete) and host identity; it prints the machine line
schema= host= complete= arrays_empty= arrays_filled= marker= problems= and exits 0 only when the
schema is valid AND the host matches; malformed/foreign/ambiguous manifests are always refused —
a missing field never establishes legitimacy by assumption. (b) do_apply now runs
classify_installation FIRST — before residual reconciliation, manifest preservation or any
permission change (apart from the necessary concurrency lock) — so UNKNOWN/malformed/host-
mismatch/unresolved recovery evidence blocks apply with ZERO mutation (residual survival through
refusal proves the ordering in S37); positively-verified empty-attribution legacy enters
controlled recovery (LEGACY-RECOVERY); legacy partial attribution is preserved, never discarded;
rollback capability is unchanged. (c) write_manifest now emits "schemaVersion": 2 for all future
installations (explicit schema version for forward compatibility). (d)
preserve_existing_manifest is create-once: manifest-preapply.json 0600 FROM CREATION (umask-077
subshell + chmod enforcement + cmp -s byte-identity verification); an existing archive is
PRESERVED UNTOUCHED across repeated recovery attempts — the only preserved original manifest is
never overwritten. (e) do_status reports the observed state accurately: legacy 18-key manifest
with all 13 attribution arrays empty and no marker → STATUS-AXIS-B: INTERRUPTED-BEFORE-
ATTRIBUTION (recognition explicitly reported); the 0755 state-directory shape is REPORTED as a
WARNING and never changed by a read-only diagnostic; a current-format manifest reaches
INSTALLED-VERIFIED only when complete=yes AND marker=yes. (f) the marker-less legacy residual
staging directory /var/tmp/ab-di-stage-20261220114028 stays PRESERVED (attribution never
weakened); its presence no longer blocks validated recovery; post-recovery handling documented in
server/linux/INSTALLATION-PLAN.md §17 (removal is a human-operator-only action after independent
confirmation). Harness fidelity is now bound to the real historical generator: the static check
"legacy-fixture-fidelity-to-e06541f" extracts the actual e06541f key set via git show (GENUINE;
fails closed to SIMULATED if git is unavailable). New scenarios S36 (legacy status semantics:
recognition, INTERRUPTED-BEFORE-ATTRIBUTION, partial attribution, foreign host / malformed array /
contradictory marker / unknown schemaVersion all UNKNOWN, 0755 shape reported-only, byte-identical
manifest after status, no state files created), S37 (shared validation gate: malformed/foreign-
host/unknown-schemaVersion refusals with residual survival proving validation precedes
reconciliation; positive legacy recovery rc=0 with LEGACY-RECOVERY classification, residual
reconciled, preapply archive byte-identical, final manifest current schema; create-once archive
across repeated recovery; partial attribution preserved; status consistency), S38 (marker-less
legacy residual preserved through status AND apply, contents byte-identical, repeated apply green).
Results: FULL harness 434/434 checks (375 GENUINE + 59 SIMULATED) EXIT=0, up from 386/386 at
69B.2.8; build 0 warnings/0 errors; app suite 61 pass/1 fail (T08 environmental — elevated
session; test NOT weakened); release-automation self-test 184/184 PASS; installer plan mode
EXIT=0 with production-IP refusal EXIT=1 (fail-closed); POSIX permission battery and watcher
functional suite NOT RUN on Windows by design (exit 2 — owner-run Linux-only). NO connection of
any kind was made; ABServers-Release-Test is completely unchanged; the interrupted container is
left for the owner's next read-only diagnostic; integration gate stays DISABLED; version stays
1.2.1; nothing prepared/signed/staged/published/tagged; Step 69B.3 NOT started. Expected next
read-only diagnostic on the actual container: STATUS-AXIS-A: CLEAN; STATUS-AXIS-B:
INTERRUPTED-BEFORE-ATTRIBUTION; exit 1 (axis B is not INSTALLED-VERIFIED — correct: the
installation is not complete); plus the report-only 0755 state-directory WARNING and the preserved
legacy residual. Next human action when ready: owner review of this step, then the owner may re-
run `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Install-IsolatedTestHost.ps1 -Mode
status`. STOP after Step 69B.2.9.1 and await owner review; do not start Step 69B.3 (it is NOT
started here).
**Active staging protection and recovery diagnostic correctness — STEP 69B.2.8 (2026-12-20) is
COMPLETE (repository corrections, local testing and documentation only):** an independent review
of 69B.2.7 found five defects, ALL five independently CONFIRMED against the actual code at
ea9c08c, plus a sixth defect (Windows stdin BOM) newly discovered and root-caused during this
step. (1) CRITICAL — reconcile_residual_staging deleted the CURRENTLY EXECUTING staging
directory by name-shape alone: an apply whose own staging dir satisfied the five-entry shape was
removed under it while still in use; two concurrent applies raced each other's residuals; a timed-
out local SSH could leave a remote bootstrap still writing into a dir the next run cleaned.
CORRECTED: atomic mkdir-based remote lock (LOCK_DIR/.ab-di-stage-lock.d, live-holder kill -0
check, stale takeover only after proof, malformed/missing holder refuses fail-closed), every
candidate revalidated immediately before removal, the executing run's own staging dir excluded
by canonical path + device/identity, cleanup cannot race a still-running bootstrap. (2) Residual
attribution accepted ANY five-entry directory regardless of ownership/mode/content — CORRECTED:
strict seven-rule attribution (digits-only name suffix bound to the .ab-stage-marker first line
"ab-di-stage v1 <stamp>", real directory, uid 0, mode whitelist {700,750,755,770}, same st_dev
as the staging root, exact top-level shape, marker binding); symlinks, substitutions, unexpected
extra contents and cross-mount candidates are PRESERVED with an explicit report, never deleted;
legacy marker-less dirs get explicit safe handling and attribution was never weakened to remove
the existing interrupted staging directory. (3) -Mode status used to SCP/SFTP a remote staging
copy and mutate the remote filesystem — CORRECTED: status is now GENUINELY READ-ONLY; the
bootstrap is streamed to remote /bin/sh -s over SSH stdin, no remote writes, no remote cleanup,
no temporary remote artifacts; positive host identification, SSH auth/host verification,
independent stdout/stderr capture and exit codes all preserved; diagnostics no longer count their
own execution artifacts as recovery evidence. (4) status reported CONSISTENT for an interrupted
installation with an empty manifest — CORRECTED: two-axis verdict — Axis A CLEAN/EVIDENCE vs
Axis B NOT-INSTALLED / INTERRUPTED-BEFORE-ATTRIBUTION / PARTIALLY-INSTALLED / INSTALLED-VERIFIED
/ UNKNOWN — with full structural manifest validation (required fields, types, host identity,
filesystem protections); a successful diagnostic never implies a successful installation. (5)
do_apply's initial write_manifest could destroy an existing installation manifest before its
recovery attribution was validated — CORRECTED: classify_installation (FRESH/RECOVERY/
REINSTALL), refuse_unresolved_recovery_state, preserve_existing_manifest (manifest-preapply.json
0600) before any overwrite; prior rollback information preserved; reinstallation into an
unresolved recovery state refused. (6) NEW — Windows PowerShell 5.1 creates Process.StandardInput
with the console's [Console]::InputEncoding AS RESOLVED AT Process.Start() TIME, injecting a UTF-8
BOM (EF BB BF) into EVERY child's stdin; on the new status path that would have corrupted the
first line of the remote bootstrap (fatal for any future hardening, garbage on remote stderr now).
Root-caused by controlled probes (tools/_69b28_stdin_probe9/10): the writer encoding is fixed at
Start() time, so setting it afterwards had no effect. CORRECTED in tools/NativeCommandCapture.ps1
(save/set BOM-less UTF-8 [Console]::InputEncoding BEFORE Start, restore in finally) — -StdInFilePath
delivery is now byte-exact; Test-NativeProcessHandling.ps1 battery extended with N7/N8 proving it
(20/20, up from 16/16; N8's child reader also replaced: [Console]::In.BaseStream is null on PS
5.1 — the broken check would have masked regressions; now uses [Console]::OpenStandardInput() and
verifies exact length + SHA-256 of the received bytes). Defect reproduction against the UNFIXED
ea9c08c was performed first with the actual embedded bootstrap (tools/_69b28_repro_before.out:
S31 6/13 genuine failures before, fully passing after). Results: behavioral harness S1–S35
386/386 checks (327 GENUINE + 59 SIMULATED) EXIT=0, up from 332/332; new scenarios S31–S35 cover
active-staging survival, active+residual coexistence, concurrent installs, naming-convention
dopplegangers, unexpected extra contents, symlink substitution, legacy marker-less dirs, SSH
timeout + still-running remote bootstrap, read-only status (no remote staging/cleanup), status
self-artifact exclusion, empty-manifest-plus-residual, malformed/structurally invalid manifests,
attribution preservation and repeated recovery/status. Native battery 20/20 EXIT=0;
release-automation 184/184; app suite 61/1 (T08 environmental — elevated session cannot produce
access-denied; test NOT weakened); dotnet build 0 warnings/0 errors; installer plan mode EXIT=0;
server-side Python suites unaffected by the PowerShell-only changes (last full runs in this step:
contract 74/0, deployment-rehearsal 142/0, disk-results-process 72/0, zip-verify 47/0,
watcher-dispatch 16/0, watcher-cleanup 19/0, E2E-69B.2.1 155/0/1-skipped); POSIX-permissions
battery EXIT=2 NOT RUN by design on Windows. Pending version remains 1.2.1; production remains
1.2.0; nothing prepared, signed, staged, validated, deployed, tagged, merged or published; the
integration gate stays DISABLED; no SSH/SCP/SFTP connection occurred and ABServers-Release-Test is
completely unchanged. Recommended recovery order for the existing interrupted container (human-
executed, unchanged from 69B.2.7 but now trustworthy): (1) read-only diagnostic
`powershell -NoProfile -ExecutionPolicy Bypass -File tools\Install-IsolatedTestHost.ps1 -Mode
status` — an Axis-B verdict other than INSTALLED-VERIFIED means inspect the reported evidence
before any mutation; (2) let the installer's own reconcile (now marker-verified) recover
attributable residuals during a subsequent apply/rollback — never manually delete the residual
staging directory before the installer has judged it; (3) only then consider restoring the clean
container snapshot. Remaining native validation requirements unchanged: real POSIX ownership/mode
checks, real Debian recovery path against the actual interrupted container, systemd semantics +
watcher functional suite, E06, T08 in a non-elevated session, native installation of the
protected-results processor. Next human action when ready: owner review of this step. STOP after
Step 69B.2.8 and await owner review; do not start Step 69B.3 (it is NOT started here).
**Native Debian installation failure corrections — STEP 69B.2.7 (2026-12-20) is COMPLETE
(repository corrections, local testing and documentation only):** the installer's Windows-side
native execution now runs through tools/NativeCommandCapture.ps1 (independent stdout/stderr
capture, exit code preserved, benign stderr logged not fatal, timeout fail-closed, ErrorAction
Preference never weakened, SSH host identity verification unchanged); deprecated naive utcnow()
timestamps replaced with timezone-aware UTC in byte-identical format (no warning suppression —
harness-enforced); installer state directory is established root:root 0700 BEFORE the first
manifest write (symlink/non-directory refused, atomic 0600 manifest, chmod failure now fatal);
interrupted-installation recovery reconciles ONLY attributable residual staging dirs (preserves
anything unattributable with a WARNING) and is idempotent across apply/rollback/cleanup; new
read-only `-Mode status` reports CONSISTENT/INCOMPLETE/UNKNOWN without writing state. Harness
332/332 (274 GENUINE + 58 SIMULATED) EXIT=0, up from 300/300; native-capture battery 16/16;
release-automation 184/184; app suite 61/1 (T08 environmental, not weakened); build 0/0;
contract 74/0, processor 72/0, zip-verify 47/0, rehearsal 142/0, E2E 155/0/1-skipped, watcher
dispatch 16/16, watcher cleanup 19/19. Pending version remains 1.2.1; production remains 1.2.0;
nothing prepared, signed, staged, validated, deployed, tagged, merged or published; the
integration gate stays DISABLED; no SSH/SCP/SFTP connection occurred and ABServers-Release-Test is
completely unchanged. Next human action when ready: owner review of this step; then, if approved,
the human-executed recovery of the interrupted test container — recommended order: (1) run the
new read-only diagnostic first (installer `-Mode status`, which must NOT be assumed to succeed:
verdict INCOMPLETE/UNKNOWN means inspect the reported evidence before any mutation), (2) let the
installer's own reconcile_residual_staging recover attributable residuals during a subsequent
apply/rollback (never manually delete the residual staging dir before the installer has judged
it), (3) only then consider restoring the clean container snapshot. The container was intentionally
left interrupted so this recovery path can be validated; production Web-Server 10.0.0.148 must
never be targeted, and Step 69B.3 requires its own explicit authorization. STOP after Step
69B.2.7 and await owner review; do not start Step 69B.3 (it is NOT started here).
**Debian account creation and ACL compatibility corrections — STEP 69B.2.6 (2026-12-20) is
COMPLETE (development and isolated testing only):** the test-only installer now creates Debian
identities in dependency order (abresults primary group GID 1002 before the abresults account
UID 1002/GID 1002; abrelease-read GID 1003; valid abdeploy primary group; supplementary
memberships; numeric identity AND names validated; incompatible pre-existing identities,
conflicting UID/GID, wrong primary groups and unsafe adoption refused fail-closed; installer-
created accounts/groups tracked so rollback removes accounts BEFORE their primary groups while
pre-existing identities survive; end-state identity verification). The ACL removal syntax is now
the Debian-compatible unqualified setfacl -x "g:name" form (only qualified removal in the
installer; audit confirmed; effective-permission gate accepts pre-existing named-group entries
only when entry AND mask satisfy traverse-only). Harness fidelity restored: stubs enforce the
Debian useradd primary-group requirement, groupdel primary-in-use refusal and setfacl removal
syntax (atomic); stub output is LF-only (internal CRs from Windows text-mode stdout had been
contaminating installer-parsed values); identity seeding keeps the Debian passwd/groups GID
invariant; identity call log proves rollback ordering. New scenarios S22–S27; ALL previous
coverage retained. Full harness run 300/300 (242 GENUINE + 58 SIMULATED) EXIT=0, un-contended.
Verification: build 0/0; app suite 61/1 (T08 environmental, not weakened); release-automation
184/184; contract 74/0, processor 72/0, zip-verify 47/0, rehearsal 142/0, E2E 155/0/1-skipped;
watcher dispatch 16/16; watcher cleanup 19/19; installer plan mode EXIT=0; production refusal
(10.0.0.148) EXIT=1. Pending version remains 1.2.1; production remains 1.2.0; nothing prepared,
signed, staged, validated, deployed, tagged, merged or published; the integration gate stays
DISABLED; no production or SSH/SFTP access occurred. Next human action when ready: owner review
of this step; then, if approved, the human-executed isolated test-container installation per
INSTALLATION-PLAN.md §15 with the §16 SSH readiness prerequisites satisfied — production
Web-Server 10.0.0.148 must never be targeted, and Step 69B.3 requires its own explicit
authorization. STOP after Step 69B.2.6 and await owner review; do not start Step 69B.3 (it is
NOT started here).
**Fresh-installation directory initialization, ACL preservation and failure-suppression
corrections — STEP 69B.2.5 (2026-12-20) is COMPLETE (development and isolated testing
only):** the test-only installer now initializes a fresh chroot parent chain parent-first
with exact production ownership/modes, validates pre-existing parents without normalising or
loosening them (incompatible state fails closed), records every installer-created directory
for rollback, preserves the complete original staging-parent ACL (installer-added vs
pre-existing grants distinguished; exact original state restored), restores directory
ownership/permissions numeric-UID/GID-first, and eliminates the remaining failure-
suppression paths (verified-no-op vs lost-baseline phase-0 gate; durable rollback-failures
evidence naming the failed operation; intentional retention vs genuine failure distinguished;
nonzero exit propagated). SSH readiness documented in INSTALLATION-PLAN.md §16 — no SSH/SFTP
connection was established or authorized. Harness extended S1–S21 (11 new scenarios); full
run 255/255 (227 GENUINE + 28 SIMULATED) EXIT=0, un-contended; no assertion weakened (S9
injection re-calibrated to the production M-2 pre-existing-parents shape). Verification:
build 0/0; app suite 61/1 (T08 environmental, not weakened); release-automation 184/184;
contract 74/0, processor 72/0, zip-verify 47/0, rehearsal 142/0, E2E 155/0/1-skipped;
watcher dispatch 16/16; watcher cleanup 19/19; installer plan mode EXIT=0; production
refusal (10.0.0.148) EXIT=1. Pending version remains 1.2.1; production remains 1.2.0;
nothing prepared, signed, staged, validated, deployed, tagged, merged or published; the
integration gate stays DISABLED; no production or SSH/SFTP access occurred. Next human
action when ready: owner review of this step; then, if approved, the human-executed
isolated test-container installation per INSTALLATION-PLAN.md §15 with the §16 SSH readiness
prerequisites satisfied — production Web-Server 10.0.0.148 must never be targeted, and Step
69B.3 requires its own explicit authorization. STOP after Step 69B.2.5 and await owner
review; do not start Step 69B.3 (it is NOT started here).
**Isolated test installer readiness review and hardening — STEP 69B.2.2 (2026-12-19) is
COMPLETE (development and isolated testing only):** systemd activation hardened (path
watcher enabled/started/verified active+enabled, fatal on any enablement failure, oneshot
completion verified via Result=success AND ExecMainStatus=0, installation cannot report
success with an inactive watcher, rollback/cleanup preserved); NEW watcher functional test
(server/linux/tests/test_watcher_functional.py) proves AUTOMATIC processing through the
real monitored requests directory with fail-closed Linux/root gates; installer audit
corrections applied (requests-area normalisation 2750 abdeploy:abrelease-read setgid +
default ACL, fatal traverse ACLs, phase-boundary manifest writes, watcher verification in
do_verify, setpriv preflight, test_watcher_functional.py in $RequiredTests); RSA-4096
disposable trust-anchor coverage added (E2E 149 → 155 checks); T08 cause documented
(environment-sensitive elevated-session test — not weakened). Verification: build 0/0; app
suite 61/1 (T08 environmental only); harness 184/184 EXIT=0; Python contract 74/0,
processor 72/0, zip-verify 47/0, rehearsal 142/0, E2E 155/0/1-skipped; POSIX battery and
watcher functional test NOT RUN on Windows (exit 2 by design); installer offline plan mode
EXIT=0. Pending version remains 1.2.1; production remains 1.2.0; nothing prepared, signed,
staged, validated, deployed, tagged, merged or published; the integration gate stays
DISABLED; no production or SSH/SFTP access occurred. Next human action when ready: owner
review of this step; then, if approved, the human-executed isolated test-container
installation per INSTALLATION-PLAN.md §15 and the Linux-only checks (POSIX battery,
watcher functional test) on the ABServers-Release-Test host — production Web-Server
10.0.0.148 must never be targeted, and Step 69B.3 requires its own explicit authorization.
STOP after Step 69B.2.2 and await owner review; do not start Step 69B.3 (it is NOT
started here).
**Critical verification-integration corrections — STEP 69B.2.1 (2026-12-19) is COMPLETE
(development and isolated testing only):** the STEP 69B.2 request-only-PASS defect is
eliminated; the protected processor now enforces the full PENDING → RUNNING → actual-operation
→ authoritative-evidence lifecycle, trusted artifact validation is implemented in
server/linux/ab_trusted_validation.py (signature verified over exact manifest bytes before
any field is trusted; bounded reads; staged files never executed), the actual deployment
rehearsal engine is invoked by the processor, failure-path rollback is exception-safe with
bounded streaming copies and bounded retry for transient OS locks, systemd templates supply
every required argument, the Windows external-stage authorization gates require exact
correlation (server contract schemaVersion 1 → 2), and the test-only installer is GENERATED
NOT EXECUTED (tools/Install-IsolatedTestHost.ps1). The end-to-end behavioral suite
(test_end_to_end_69b21.py, 149 checks) exercises the real processor entry point with real
disposable fixture bytes and proves request-only/mismatched/forged/historical-PASS cases all
fail closed while an actual valid disposable signed release passes. Verification: build 0/0;
app suite 61/1 (T08 elevated-session environmental, not a regression); harness 184/184
EXIT=0; Python contract 74/0, processor 72/0, zip-verify 47/0, rehearsal 142/0, E2E
149/0/1-skipped; POSIX battery NOT RUN on Windows (owner-run Linux-only). Pending version
remains 1.2.1; production remains 1.2.0; nothing prepared, signed, staged, validated,
deployed, tagged, merged or published; the integration gate stays DISABLED; no server access
occurred. Next human action when ready: owner review of this step; then, if approved, the
human-executed isolated test-container installation per INSTALLATION-PLAN.md §15 (production
Web-Server 10.0.0.148 must never be targeted), followed by gate enablement and an explicit
authorization for Step 69B.3. STOP after Step 69B.2.1 and await owner review; do not start
Step 69B.3 (it is NOT started here).
**Authenticated ZIP validation, protected results processing and deployment rehearsal —
STEP 69B.2 (2026-12-19) is COMPLETE (development and isolated testing only):**
backward-compatible authenticated portable-ZIP trust (HV1/HV2 proven against the actual
historical v1.2.0 released updater), server-side ZIP verification (47/0), protected
results processor (66/0; implemented NOT installed), deployment rehearsal engine (142/0),
client external-stage evidence gating (WF23/WF24; harness 180 → 184, suite 184/184
EXIT=0), app suite 62/0/0, build 0/0, Python contract 73/0. Trusted validation evidence
architecture recorded (INSTALLATION-PLAN.md §14); test-only installation procedure
GENERATED, NOT EXECUTED (INSTALLATION-PLAN.md §15). Pending version remains 1.2.1;
production remains 1.2.0; nothing prepared, signed, staged, validated, deployed, tagged,
merged or published; the integration gate stays DISABLED; NO production or test-server
access occurred. Next human action when ready: owner review of this step; then, if
approved, the human-executed test-container installation per INSTALLATION-PLAN.md §15
(production Web-Server 10.0.0.148 must never be targeted by that procedure), followed by
gate enablement and an explicit authorization for Step 69B.3. STOP after Step 69B.2 and
await owner review; do not start Step 69B.3 (it is NOT started here).
**Owner-executed Debian findings incorporated; protected-results infrastructure finalized —
STEP 69B.1.4 (2026-12-19) is COMPLETE:** all five harness defects exposed by the owner's
Debian 13.8 LXC run (contract 76/0; battery 44/1 on a temporarily corrected local copy)
are corrected in the committed harness — duplicate makedirs removed, getfacl initialized
+ NOT RUN gate, staging-root ownership mirrored to the owner-confirmed environment, the
unrelated-application artifact is a real 0640 file with PP8h/PP8i positive controls and
every negative assertion now requires a specific EACCES/EPERM denial, and systemd
verification is split into PP13a (static validation, processor-only findings → BLOCKED)
and PP13b (installed-service readiness, probe-proven evaluator, pre-installation absence
→ BLOCKED, never fabricated). Step 69B.2 preparation recorded as PLANNING ONLY in
server/linux/INSTALLATION-PLAN.md §13. Harness 180/180 PASS; app suite 62/0/0; build
0/0; Python contract 73/0 (PB3/PB5 SKIP on Windows); POSIX battery NOT RUN on this
Windows host. Pending version remains 1.2.1; production remains 1.2.0; nothing prepared,
signed, staged, validated, deployed, tagged, merged or published. Next human action when
ready: a FRESH owner-executed Linux run of the committed harness (the owner's 44/1 result
was produced on a temporarily corrected local copy); then, if approved, Step 69B.2 must be
explicitly authorized before it begins (it is NOT started here).
**Linux test portability, final recovery corrections and website automation roadmap —
STEP 69B.1.2 (2026-12-18) is COMPLETE:** publication permission failures normalized
fail-closed in the server result store (PB1–PB5); the POSIX battery reworked for
production portability via POSIX ACLs/setpriv (NOT RUN on this host — commands recorded);
durable never-deleted per-requestId correlation records + read-only correlation-lookup
action (SR21–SR22); interrupted-staging crash-window recovery detection (WF21–WF22);
website automation roadmap recorded as DESIGN ONLY. Harness 178/178 PASS; app suite
62/0/0; build 0/0; Python contract 73/0. Pending version remains 1.2.1; production
remains 1.2.0; nothing prepared, signed, staged, validated, deployed, tagged, merged or
published. Next human action when ready: owner review of this step; then, if approved,
Step 69B.2 must be explicitly authorized before it begins (it is NOT started here).
**Protected results permissions, rehearsal correlation and recovery corrections —
STEP 69B.1.1 (2026-12-18) is COMPLETE:** all seven independently reviewed defects
were corrected in tools\ + server\linux\ + documentation only (publication permission
policy + store lock in ab_result_store.py; staging-mode facts corrected to 0750/0640
with M-2 RESOLVED; POSIX harness rewritten; independent rehearsal correlation with
end-to-end -IncludeZip; evidence-based reconciliation; JR11–JR15/MG9/SR19–SR20 added).
Harness 174/174 PASS; app suite 62/0/0; Python contract 68/68; POSIX battery NOT RUN
(commands recorded). Pending version remains 1.2.1; production remains 1.2.0; nothing
prepared, signed, staged, validated, deployed, tagged, merged or published. Next human
action when ready: owner review of this step; then, if approved, the future
ab-disk-results-process.py integration (INSTALLATION-PLAN.md §12) — NOT started, and
Step 69B.2 must not begin without a new explicit authorization.
**Protected server status infrastructure — STEP 69B.1 (2026-12-18) is COMPLETE:**
request correlation, protected-results contracts (client side), disabled-by-default
integration gate, durable staging journal, human reconciliation and the server\linux\
component set are implemented and tested on development. The production integration
stays DISABLED: no server infrastructure is installed, nothing connected to
abservers.com, no live trigger was created, production remains 1.2.0. Next human
action when ready: review server\linux\INSTALLATION-PLAN.md (M-1 resolved for the
validation service by the 2026-12-18 read-only assessment; collect the remaining
M-2, M-4, M-5 and the M-3 script contents), then execute the documented
installation procedure MANUALLY on the server, and only then enable the gate via
tools\Manage-Release.ps1 -Action enable-server-integration. Stop
after Step 69B.1 and await owner review; do not start Step 69B.2 (server-side
installation, ZIP trust fields, website metadata) without a new explicit authorization.
**Release-tooling hardening — STEP 69A.2 (2026-12-18) is COMPLETE:** resume identity-
evidence preservation, evidence-map enforcement, external-stage distrust on every resume,
signing-receipt fail-closed parser + four-hash approval cross-check, Get-CandidateInfo
trust-key fix, canonical ZIP-URL exact match + strict candidate/product-page evidence
escalation, ISE signing refusal. Harness 138/138 PASS (WF15–WF20, RS1–RS9, TP13–TP20
added); app suite 62/0/0; build 0 warnings / 0 errors. Pending version remains 1.2.1;
production remains 1.2.0; nothing prepared, signed, staged, validated, deployed, tagged,
merged or published. Next human action when ready: run tools\Manage-Release.ps1 (menu 01
status / 14 guided) for the v1.2.1 release cycle. Step 69B (server-status, ZIP-trust and
website-metadata contracts — SERVER-INTEGRATION-CONTRACT.md) remains PROPOSED, not
started, and requires a new explicit authorization.
**Release-tooling corrections — STEP 69A.1 (2026-12-18) is COMPLETE:** all defects
confirmed by the independent source review of a2d83cc were corrected in tools\ only
(fail-closed guided workflow with exit-code-3 pending pauses, dependency-aware resume
invalidation, fail-closed candidate/signature guards, meaningful CLI exit codes,
canonical ZIP URL contract + bounded ZIP verification, strict verify-published,
streaming child output). Harness 115/115 PASS (WF1–WF14, TP8–TP12 added); app suite
61 passed / 1 failed this session — T08 only, the documented environment-sensitive
elevated-session test (not modified). Pending version remains 1.2.1; production remains
1.2.0; nothing prepared, signed, staged, validated, deployed, tagged, merged or
published. Next human action when ready: run tools\Manage-Release.ps1 (menu 01 status /
14 guided) for the v1.2.1 release cycle. Step 69B (server-status, ZIP-trust and
website-metadata contracts — SERVER-INTEGRATION-CONTRACT.md) remains PROPOSED, not
started, and requires a new explicit authorization.
**v1.2.1 development (2026-12-18) — see Current phase above.** Implementation, automated
tests (app suite 59/1 — T08 environmental only; release-automation harness 73/73) and
documentation are complete on the development branch. Remaining: manual visual verification
of artifacts\dev-1.2.1\ABDiskAnalyzer.exe (launch it, scan E:\DiskAnalyzer-Demo READ-ONLY,
check chevron visibility/visibility-in-both-themes and connector continuity/opacity,
hierarchy sorting, chevrons/keyboard nav, Created column em dash, About Check-for-updates
button, frequency labels), then commit the logical conventional-commit set and let the Stop
hook push development. Do NOT publish, tag, merge to main or deploy; do not modify the
signed v1.2.0 candidate at E:\ABServers\Deployment\DiskAnalyzer\1.2.0\.
**v1.2.0 is officially released (2026-12-18) — see Current phase above. No v1.2.0
action remains.** The release candidate at E:\ABServers\Deployment\DiskAnalyzer\1.2.0\
is SIGNED and remains immutable (do not modify, regenerate or delete; hashes recorded in
Current phase and in the GitHub release notes). The proposed v1.2.1 backlog is recorded
in ROADMAP.md and must NOT be started without a new explicit user request. Pending
version state remains 1.2.0 (tools\pending-release.json); any future increment goes
through tools\Update-Version.ps1 — never hand-edited. Note for support: 1.1.0 and earlier
predate the update system, so the first 1.2.0 installation on any machine must be
obtained manually (DEPLOYMENT.md §4); in-app updates work from 1.2.0 onward.

## Decision log
See CLAUDE.md "Key architectural decisions" (D-001..D-009).
Lesson (2026-12-16): WPF's built-in `ProgressBar.Value` is registered TwoWay-by-default —
bindings to engine-owned read-only VM properties must declare `Mode=OneWay` explicitly
(root cause #6 in TEST-RESULTS.md).
Lesson (2026-12-16): product version strings must have ONE source of truth. Hardcoded
"1.0.0" literals in CLI/export/snapshot code silently survived the version bump and were
caught only by T20's assertion. `Utilities\AppInfo.cs` now reads the csproj `<Version>`
via InformationalVersionAttribute (root cause #17 in TEST-RESULTS.md).
Lesson (2026-12-16): an implicit WPF style with only property setters still renders through the
framework's default control template — for popups (ContextMenu) that template paints system-color
chrome (an opaque light band) over the themed content, which read as illegible menu items in the
dark theme. Supply an explicit ControlTemplate for ContextMenu (Controls.xaml) so the popup is
fully Brush.*-driven.
Lesson (2026-12-16): the squarified treemap strip-shrink accumulates double rounding error —
a strip thickness can overshoot the remaining dimension by ~1 ulp, yielding a negative Rect
dimension that throws "Width and Height must be non-negative." Clamp shrunk dims to ≥ 0 and
stop when the rect degenerates; keep layout arithmetic WPF-free and unit-testable
(`Controls\SquarifiedTreemap.cs`, T33; see TEST-RESULTS.md).
Lesson (2026-12-16): area conservation and non-negativity invariants are blind to a
transposed layout (swap preserves both). Geometry tests must also assert the union extent
equals the source rect on both axes (T33 now does). The treemap "blocks outside the
boundary / not scaling" report was exactly such a transposition: strip cells advanced along
the wrong axis, so the union was never the control rect.
Lesson (2026-12-16): a process-exit race is invisible to unit tests — the updater exited
while the helper was still self-extracting, so the helper's fail-closed parent guard could
never see a live parent. Real end-to-end execution caught it; the readiness handshake
(helper writes a marker file after its guard passes; updater waits up to 2 minutes before
exiting) is the durable fix. Verify process-lifecycle claims by actually running the
pipeline, not only by reasoning.
Lesson (2026-12-16): any new startup path that bypasses the normal pipeline must load the
portable settings itself — the E2E channel intercept skipped SettingsService.Load(), so
the first update check silently persisted default-constructed AppSettings over the user's
file. "Never loaded, never trusted": every code path that writes settings must first load
them.
Lesson (2026-12-17): tests that assert on a SECURITY STATE (fail-closed placeholder,
disabled channel) silently encode that state as an assumption — installing the real
production trust key broke T45 even though the gate logic was correct. Key-state tests
must verify the CURRENT key material (parse the embedded public key, check origin and
key size) rather than assert a transient placeholder state, and must cover every gate
condition independently so the gate cannot regress unnoticed.
Lesson (2026-12-17): Windows PowerShell 5.1's -WhatIf is not limited to write cmdlets —
Get-FileHash returned $null and New-Item skipped directory creation under
$WhatIfPreference, so read-only verification helpers crashed or silently failed inside
-WhatIf runs. Read-only validation code (hashing, baseline fetching) must suppress WhatIf
locally rather than honour it; only genuine mutations should respect it.
Lesson (2026-12-17): RSA.ExportParameters($false) EXCLUDES the private key (D is empty),
so a fixture that must sign has to export with $true — otherwise RSACng.SignData throws
"Key does not exist" with a misleading message.
Lesson (2026-12-17): an sftp rename target is resolved against the SSH user's home
directory, not the directory of the source file — rename targets must always be
fully qualified remote paths. The mocked-sftp harness caught this immediately because the
final-name listing then failed; real-server behaviour would have been silently wrong.
Lesson (2026-12-16): two SecureStrings holding identical plaintext have DIFFERENT
ConvertFrom-SecureString representations — DPAPI wraps each one in its own envelope with a
fresh random session key, so envelope comparison is not an equality test and rejected every
correct confirmation. The signing tools now compare secret CONTENTS directly
(Test-SecureStringEqual, unmanaged buffers, XOR accumulator, zero-freed in finally) and
reject empty passwords. Verify password-confirmation logic with disposable credentials
only; never compare encrypted envelopes for equality.
Lesson (2026-12-18): remote file formats must be normalized at a SHARED boundary, once.
The fail-closed SFTP listing parser had two shapes of failure — it rejected the real
Windows OpenSSH client output format (command echoes, masked permissions, `?` links,
numeric uid/gid, absolute paths) and it stored full paths where child names were needed.
Normalize both client shapes to exact immediate child names in one shared parser used by
the initial inspection AND every recovery inspection; fail closed on anything unrecognized
rather than special-casing each caller.
Lesson (2026-12-18): PowerShell 5.1 does NOT concatenate adjacent quoted string literals
in argument mode the way bash does — a bash-style `'"'"'` escape inside a single-quoted
argument splits into THREE separate arguments and breaks parameter binding. Keep harness
test names plain (no apostrophes/quote escapes).
Lesson (2026-12-19): Win32 rejects ':' inside file NAMES. MSYS `cp -a` CAN create a
colon-named backup entry via its native layer, but Windows Python APIs (os.path.isfile,
open) can never see such a file (ERROR_INVALID_NAME), so backup entries looked missing
and rollback failed closed on phantom damage. Backup-entry naming must strip any leading
Windows drive letter (no-op for POSIX absolute paths, where '/' starts the path).
Lesson (2026-12-19): do_cleanup intentionally calls do_rollback, re-running the
fail-closed unexpected-modification verification. Deleting the recovery-evidence file
alone is therefore NOT a resolution — the underlying unexpected modification must be
repaired first, and only then may the evidence be cleared. A harness "resolution" step
that only removes evidence will correctly keep failing.
Lesson (2026-12-19): heavy suites must not share the host under load — running the
behavioral rollback harness concurrently with the release-automation battery produced
one spurious S5B apply-rc0 failure; the suite passes 106/106 when run alone. Final
recorded counts must come from an un-contended run.
Lesson (2026-12-20): installer behaviour changes shift failure-injection calibration
points. STEP 69B.2.5 section 1 made fresh staging parents installer-created and TRACKED,
so phase 4 removes them and phase 5 confirms an expected absence — zero setfacl calls —
and the S9 "setfacl:after:2" injection never reached the required restoration operation.
Fix without touching any assertion: seed the production M-2 shape (pre-existing UNTRACKED
staging parents) for that case only, so phase 5 must revoke an installer-added traverse
grant and the injection fires on the required operation. Whenever a new failure-injection
case targets a required operation, verify the operation ACTUALLY fires under the current
installer behaviour (count the stub invocations) before trusting a clean result.
Lesson (2026-12-20): do_rollback's own preflight records installer-managed state (on a
clean rollback it creates and records the chroot root), polluting state before the phase-0
baseline gate. The restoration-state EMPTINESS snapshot that distinguishes a verified
no-op rollback from a lost baseline must therefore be taken BEFORE preflight runs, not at
gate time.
Lesson (2026-12-20): Windows Python text-mode stdout translates "\n" to "\r\n" when piped,
and Git Bash $(...) strips only TRAILING newlines — internal CRs survive command substitution
and contaminate every installer-parsed value captured from a stub command (e.g. getfacl mask
fields), so the installer's CORRECT fail-closed shape checks fire on a simulation artifact.
The stub layer must force LF-only stdout/stderr (reconfigure newline="\n"); never weaken the
installer's parsing to accommodate a Windows simulation artifact.
Lesson (2026-12-20): harness identity seeding must keep the Debian invariant that every
passwd row's primary GID has a matching groups row — a passwd-only seed is an impossible
state on a real host that the installer's (correct) end-state identity verification refuses.
And because do_rollback runs preflight FIRST, rollback on a refused identity state correctly
fails closed; harness expectations must assert that fail-closed behaviour (nonzero exit +
preserved evidence), never expect rc=0.