# CHANGELOG.md — AB Disk Analyzer

## [Unreleased]

### Added
- Step 69B.2.5: installer rollback behavioral harness tools/test_installer_rollback_behavior.py extended from S1-S10 to S1-S21 - S11 fresh missing staging parents (parent-first initialization), S12 correct pre-existing parents adopted unchanged, S13 incompatible pre-existing parents fail closed, S14 pre-existing traverse ACL grants preserved across apply/rollback, S15 restrictive mask restored mask-last, S16 numeric-UID/GID-first ownership restoration (SIMULATED on Windows - no os.chown), S17 getfacl capture failure, S18 setfacl failure after probe, S19 phase-4 directory-removal failure, S20 two full install/rollback cycles, S21 unrelated user-staged artefact survives rollback byte-identical. New stub substitute: stat override store with HB_REAL_STAT fall-through (tools/rollback_harness_stubs.py). Full run 255/255 checks (GENUINE 227, SIMULATED 28), EXIT=0.
- Step 69B.2.5: SSH readiness assessment documented (server/linux/INSTALLATION-PLAN.md section 16) - transport shape (ssh.exe/scp.exe, BatchMode=yes so key authentication is mandatory), the four owner-executed prerequisites (OpenSSH client; operator public key installed in root@ABServers-Release-Test authorized_keys mode 0600; host-key TOFU via accept-new with out-of-band fingerprint verification - never weakened to StrictHostKeyChecking=no; no production credential involved), owner-executed PowerShell verification commands, and the readiness verdict. No SSH/SFTP connection was established or authorized by this step.
- Step 69B.2.4: installer rollback behavioral harness tools/test_installer_rollback_behavior.py extended from S1-S8 to S1-S10 - S9 injects failures into each required restoration operation using disposable substitutes (5 rules plus controls) proving nonzero exit, evidence preservation and cleanup refusal; S10 proves original ACL restoration for replaced files and pre-existing directory ACLs (recorded before the destructive apply-time normalisation, restored and verified by end state, idempotent across repeated rollbacks).
- Step 69B.2.4: new watcher cleanup ownership regression suite server/linux/tests/test_watcher_cleanup.py (19 checks) proves the watcher functional test cleanup removes only artifacts demonstrably belonging to the current invocation (file identity and expected content recorded and verified before removal), preserves unexpectedly replaced or modified artifacts and reports the conflict, and that final request publication uses atomic no-replace semantics.
- Step 69B.2.4: new platform-independent watcher test dispatch regression suite server/linux/tests/test_watcher_dispatch.py (16 checks) binds every registered watcher test function through inspect.signature().bind() against the dispatcher's real call convention, catching signature mismatches like the t0 zero-argument defect on any platform without requiring Linux, root, systemd or installation.
- Step 69B.2.3: new behavioral rollback harness tools/test_installer_rollback_behavior.py (with isolated system-command substitutes tools/rollback_harness_stubs.py) exercises the ACTUAL installer bootstrap in disposable temporary directories: scenarios S1-S8 cover clean install/rollback/cleanup, adoption of pre-existing identities, baseline-backup preservation across re-installs, six failure-injection rules, missing/damaged backup fail-closed behaviour, unexpected-modification fail-closed behaviour with repair-then-succeed, and cleanup refusal on unresolved recovery evidence; every check is classified GENUINE, SIMULATED or OUTSTANDING-NATIVE-LINUX and MSYS2/Windows behaviour is never treated as authoritative evidence of Debian behaviour.
- Step 69B.2.2: RSA-4096 disposable trust-anchor regression coverage added to server/linux/tests/test_end_to_end_69b21.py (end-to-end suite 149 to 155 checks): key-size independence proven - an earned PASS under a 4096-bit disposable anchor, and a 4096-signed candidate is refused under a foreign 3072-bit anchor. All keys remain disposable test keys; production signing material was not accessed.
- Step 69B.2.2: new end-to-end watcher functional test server/linux/tests/test_watcher_functional.py proves AUTOMATIC processing through the actual monitored requests directory - it stages a genuine candidate signed with the installed disposable test private key as abdeploy, submits the request atomically, waits a bounded timeout for the automatic terminal result, verifies request-ID correlation, PASS state and published 0640/abrelease-read mode, reuses the full earned-PASS assertion, and proves a request-only submission never yields a terminal PASS. It never invokes the processor manually (only read-only systemctl queries). Fail-closed gates: non-Linux or non-root exits 2 (NOT RUN); missing prerequisites exit 1. Not run on Windows by design - owner-executed on the isolated Linux host only.
- Step 69B.2.1: test-only isolated host installer tools/Install-IsolatedTestHost.ps1 (GENERATED, NOT EXECUTED) with --plan (default), --apply, --verify, --rollback and --cleanup modes. Refuses production Web-Server and 10.0.0.148; requires positive identification of the isolated test host (hostname ABServers-Release-Test, IPv4 10.0.0.149); disposable test trust material exclusively. Nothing is installed, enabled or deployed by this task.
- Step 69B.2.1: end-to-end behavioural regression suite server/linux/tests/test_end_to_end_69b21.py (149 checks; 1 skipped on Windows because it is POSIX-only) exercises the real processor entry point against real disposable fixture bytes in isolated temp directories. Proven fail-closed: valid request with no artifacts cannot PASS; valid rehearsal request with no artifacts cannot PASS; missing executable, ZIP, manifest or signature cannot PASS; invalid signature cannot PASS; modified artifact cannot PASS; request hash mismatch cannot PASS; missing validation worker cannot PASS; missing rehearsal worker cannot PASS; forged staging evidence cannot PASS; historical request-only PASS records cannot authorize progression; a previous candidate PASS cannot authorize another release. Proven passing: an actual valid disposable signed release and an actual successful rehearsal PASS only when the real verification and rehearsal engines complete their mandatory checks.
- Step 69B.2.1: trusted artifact validation - new server/linux/ab_trusted_validation.py independently verifies the detached RSA-3072/PSS-SHA256 signature over the exact manifest bytes BEFORE any manifest field is trusted. Established cryptography backends only (the cryptography Python module, or the system openssl CLI; fail closed when neither is available - no hand-rolled RSA); bounded reads enforced during reading; symlinks refused; staged files never executed and never imported. Verifies trust anchor, application identity, release version, canonical executable URL and filename, actual EXE byte size and SHA-256, complete authenticated ZIP metadata, actual ZIP byte size and SHA-256, portable-ZIP structure and embedded executable byte identity (integrating server/linux/ab_zip_verify.py). Server contract schemaVersion bumped 1 to 2: schemaVersion 2 is now required for both server requests and results; local tracking formats (pending-release.json, local tracking record, gate file, guided-workflow state) deliberately remain schemaVersion 1.
- Step 69B.2: authenticated portable-ZIP metadata - the signed update manifest can now carry an optional all-or-nothing zipSha256/zipSize pair computed from the actual final archive bytes (tools\New-UpdateManifest.ps1 -ZipPath; Prepare-Release.ps1 verification; Test-UpdateManifest.ps1 -ZipPath cross-check). Backward compatibility with the RELEASED v1.2.0 updater is PROVEN, not assumed: tools\Test-HistoricalUpdaterCompat.ps1 extracts the exact historical client source and fails closed when the commit is absent (harness tests HV1/HV2). New server-side components: server\linux\ab_zip_verify.py (portable-ZIP verification, 47 checks), server\linux\ab_disk_results_process.py (protected results processor - implemented but NOT installed, 66 checks), server\linux\ab_deployment_rehearsal.py (deployment rehearsal engine, 142 checks). Release-automation self-test expanded from 180 to 184 tests.
- Linux POSIX permission battery: systemd verification split into distinct checks - PP13a (static unit validation; findings concerning only the documented missing future processor are reported BLOCKED, any other finding is a hard failure) and PP13b (installed-service readiness with a probe-proven evaluator); pre-installation the absent processor is reported BLOCKED, never counted as a pass and never fabricated
- Reconciliation exit-code regression tests JR16/JR17 (authoritative correlated FAIL exits 1; a COMPLETED journal never exits 0 on local transfer alone); release-automation self-test expanded from 178 to 180 tests
- Linux testing procedure documented (server/linux/LINUX-TESTING.md): disposable Debian 13 test environment, read-only prerequisite checks, exact test commands and expected outcomes, plus a PROPOSED manual-trigger GitHub Actions workflow as design-only documentation (no workflow activated, no repository settings changed)
- Release management (Step 69B.1.2): durable per-request correlation records - every staging operation now writes an independent, never-deleted record keyed by its exact 32-hex request ID in the workspace correlation directory, so a later operation can no longer destroy an earlier operation's correlation identity. Manage-Release gains a read-only correlation-lookup action (menu 22); absence is never success, malformed records are never trusted, and local records never establish server-side success. New harness tests SR21-SR22.
- Server components: new server/linux directory - shared request/result contract library, server-side request-intake classification (accept/duplicate/conflict/malformed/stale/unsafe-name), authoritative result store (atomic replacement, forward-only lifecycle, retention), TEMPLATE systemd units (not installed), the reviewed installation plan (server/linux/INSTALLATION-PLAN.md) and behavioural tests. Nothing installs or deploys anything; production scripts are not invented.
- Release management: protected server status infrastructure (Step 69B.1) - request correlation with unique 32-hex request IDs bound to the exact manifest/signature/exe/zip identity, a durable staging-operation journal that blocks staging while an operation is unresolved, human-confirmed reconciliation of interrupted staging, and server validation/rehearsal status actions (Manage-Release menu 17-21) with bounded polling. Production integration is DISABLED BY DEFAULT and stays disabled until the server infrastructure is installed and explicitly enabled by a human.
- Documentation: SERVER-INTEGRATION-CONTRACT.md - proposed server validation status contract, backward-compatible ZIP trust mechanism and website release-metadata contract (Step 69B). Proposed only; not implemented and no server change was made.
- Release management: read-only production HTTPS verification tools\Test-ProductionRelease.ps1 - size-capped manifest fetch, signature verified before any field is trusted, never executes downloads, isolated temp directories.
- Release management: central entry point tools\Manage-Release.ps1 - interactive menu plus individually invocable actions, 20-stage guided release workflow with safe resume, typed approval gates that refuse non-interactive sessions, and structured release history in the deployment workspace. See RELEASE-MANAGER-GUIDE.md.
- Directory Explorer: keyboard hierarchy navigation — Right arrow expands a collapsed folder or selects the first visible child of an expanded folder; Left arrow collapses an expanded folder or selects the parent of a collapsed child.
- Directory Explorer: refined tree connector lines left of folder names — thin theme-aware vertical guides, T-junctions and L-elbows for the last sibling, aligned to row centres and working at 100–200% scaling. Toggled by the new 'Show folder connection lines' setting (Directory Explorer section, default enabled, applies without restart, reset by Restore Defaults).
- Documentation: VERSIONING.md (semantic versioning policy and synchronization), RELEASE-AUTOMATION.md (toolchain, pipeline and natural-language commands), DEPLOYMENT.md (production deployment architecture and the human-only boundary). Documents that 1.1.0 predates the update system, so the first 1.2.0 installation must be obtained manually.
- Release-management toolchain (tools\): semantic version management (Update-Version.ps1), changelog management (Update-Changelog.ps1), candidate preparation with full test-suite gate and mandatory win-x64 publish (Prepare-Release.ps1), human-operated production signing (Sign-PreparedRelease.ps1), SFTP staging with unique temp names, remote size verification and no-clobber rename (Stage-Release.ps1), read-only status reporting (Get-ReleaseStatus.ps1), self-test harness (Test-ReleaseAutomation.ps1) and shared configuration (ReleaseConfiguration.ps1). Pending version state is tracked in tools\pending-release.json (committed; stays 1.2.0 until a human approves the next increment). See VERSIONING.md, RELEASE-AUTOMATION.md and DEPLOYMENT.md.

### Changed
- Step 69B.2.5: test-only installer tools/Install-IsolatedTestHost.ps1 fresh-installation initialization corrected - the chroot parent chain is now created parent-first (/srv/sftp/abdeploy root:root 0755, staging parents abdeploy:abdeploy 0750, requests area 2750+default ACL), every installer-created directory is recorded in dirs-created for rollback, pre-existing parents are VALIDATED and never silently normalised or loosened (incompatible state fails closed), and staging-parent ACL handling preserves the complete original ACL captured before modification (rollback restores the exact original state; pre-existing traverse grants are never removed). Directory ownership/permission restoration is numeric-UID/GID-first (not name-dependent).
- Step 69B.2.2: T08 application-test failure cause documented WITHOUT weakening the test - T08_AccessDenied applies a deny ACE for the current user and asserts an access-denied condition; an elevated session token bypasses that ACE, so the condition can never arise when the session is elevated. The failure is environmental (confirmed via a live elevated session), not a code defect; the test is unchanged.
- Step 69B.2.2: test-only isolated host installer tools\Install-IsolatedTestHost.ps1 hardened - the ab-disk-results-writer.path watcher is explicitly enabled and started immediately, any enablement or activation failure is fatal, the watcher is positively verified active and enabled, the oneshot service's completion is verified with systemd exit-status semantics (Result=success and ExecMainStatus=0), installation can no longer report success with an inactive watcher, and the existing rollback/cleanup behavior is preserved (including the results-writer supplementary-group membership grant recorded for rollback). Readiness audit corrections: requests-area normalisation every run (2750 abdeploy:abrelease-read, setgid + default ACL), fatal traverse ACLs, phase-boundary manifest writes, watcher verification in the verify phase, setpriv added to the preflight command list, watcher test added to the required-test list. Verified in offline plan mode (exit 0); still GENERATED, NOT EXECUTED.
- Step 69B.2.1: deployment rehearsal failure paths made exception-safe (server/linux/ab_deployment_rehearsal.py): guaranteed rollback with bounded streaming file copies compatible with the 256 MB MemoryMax (replacing whole-file unbounded reads). Failure points covered by tests: after copying the EXE; after copying the ZIP; after writing the detached signature; after writing the manifest; during simulated release verification; during rollback; during interruption and restart recovery. The original failure evidence is preserved, rollback failure is explicitly reported and never results in PASS, and complete original and restored file inventories are compared.
- Step 69B.2.1: systemd unit template server/linux/systemd/ab-disk-results-writer.service corrected - it now supplies every required argument (explicit trusted Python interpreter path with Python isolated mode, --requests-dir, --store-dir, --artifacts-dir, --trust-key, --rehearsal-root, --publish-file-mode, --publish-group and --require-uid), preserves the existing security restrictions, names exactly the two writable locations under ProtectSystem=strict, and configures the approved publication group and file mode. Nothing is installed or enabled by this task.
- Step 69B.2.1: the protected results processor server/linux/ab_disk_results_process.py (processor suite 66 to 72 checks) now implements the mandatory lifecycle request -> structure checked -> PENDING -> RUNNING -> actual operation performed -> authoritative evidence verified -> PASS, FAIL or UNKNOWN. A correctly formatted request alone can no longer produce an authoritative PASS: validation requests require actual trusted artifact validation; rehearsal requests require actual execution of the deployment rehearsal engine with engine-completion evidence (baseline captured, backup created, deployment simulated, deployment verified, publication simulated, post-publication verified, rollback exercised, restoration verified). Missing validation engine, artifact, evidence source or dependency fails closed; interrupted verification never produces PASS; validation and rehearsal remain separate operations that never cross-authorize.
- Step 69B.2: guided-workflow external-confirmation stages (server-validation / rehearsal-request / rehearsal-confirm) now advance ONLY when the server-integration gate is explicitly ENABLED and the protected result store holds a fully correlated PASS for the exact requested identity (Manage-Release.ps1 Get-ExternalStageEvidence; harness tests WF23/WF24). With the gate disabled (the default) the legacy fail-closed pause behaviour is preserved and no remote connection is made; absence is never success. Documentation updated: trusted validation evidence architecture and a GENERATED-NOT-EXECUTED test-only installation runbook (server\linux\INSTALLATION-PLAN.md sections 14-15).
- Step 69B.2 preparation assessment recorded as PLANNING ONLY (server/linux/INSTALLATION-PLAN.md section 13): the production script contents and configuration information required before the next phase begins, across protected results processing, authenticated ZIP verification, validation result integration, rehearsal integration, interruption recovery and preservation of the signed update contract. Step 69B.2 is not started
- Reconciliation exit codes now propagate the authoritative evidence outcome consistently (0 = applicable authoritative verification succeeded; 1 = authoritative failure or confirmed integrity failure; 3 = unresolved/unknown/pending external evidence); a completed staging journal is a local transfer record only and never exits 0; JR test expectations updated accordingly
- Documentation (Step 69B.1.2): the website automation roadmap is recorded as DESIGN ONLY (ROADMAP.md, RELEASE-AUTOMATION.md section 4a, RELEASE-MANAGER-GUIDE.md section 7) - phases 69B.2, 69B.3, 69B.4, 69C and 70 with standing rules (website review step per release, previous-version downloads preserved, screenshots never fabricated, local preview before publication, unrelated content protected, production publication always explicitly authorized). No website change is made in this phase. Application version remains 1.2.1.
- POSIX permission test battery (server/linux/tests/test_posix_permissions.py) reworked for realistic production portability: the protected-area read access is demonstrated through POSIX ACLs (setfacl/getfacl) on the documented abrelease-read design - traverse-only ACL entries on the staging parents, setgid requests directory, default ACL on uploads - using numeric identities via setpriv only and creating no permanent OS accounts; unavailable tooling or an account belonging to every group reports NOT RUN/SKIP, never a fabricated pass. The documented access design is recorded in server/linux/INSTALLATION-PLAN.md.
- Documentation corrections (Step 69B.1.1): M-2 RESOLVED from the owner's production inventory - chroot root root:root 0755, staging/ and staging/disk-analyzer/ abdeploy:abdeploy 0750 with artifacts 0640, preserved unchanged; the permission matrices (server/linux/INSTALLATION-PLAN.md, SERVER-INTEGRATION-CONTRACT.md) and toolchain guides updated accordingly. New INSTALLATION-PLAN.md section 12 documents the future production script ab-disk-results-process.py as an integration dependency with its precise interface and the production-script collection list - deliberately not implemented; no production scripts were invented.
- Installation plan updated with the owner's read-only production assessment (2026-12-18): M-1 resolved for the validation service (identity abdeploy, signed-validation drop-in override, ProtectSystem=strict with empty ReadWritePaths); trusted public key and scripts directory ownership confirmed (root:root); single-filesystem capacity noted (24 GB free shared by staging/website/backups); preservation requirements added - the signed-validation override and the public trust key are never replaced and are checksum-verified before/after any future installation; the restricted results identity's access is documented as narrowly scoped (traverse+read of the request directory only, write only to the protected area); the results-writer unit template defines its writable path explicitly for strict mode. Production was not modified.
- Stage-Release.ps1 now records a durable staging-operation journal BEFORE any externally visible operation (forward-only states INTENT -> UPLOADS_DONE -> FINALS_VERIFIED -> REQUEST_SENT -> TRIGGER_CREATED -> COMPLETED, atomic state replacement). An unresolved journal blocks staging until it is reconciled by an explicit human action; an INTENT journal clears only on positive remote proof that no external effect occurred. With the server-integration gate enabled, correlated request files are committed atomically; with the gate disabled (the default) the legacy trigger flow is unchanged.
- Stage-Release.ps1: optional -IncludeZip switch additionally stages the portable ZIP after a strict preflight (exactly one unversioned entry, byte-identical to the standalone signed executable). The default three-artifact workflow is unchanged during the transition; the production update manifest contract is unchanged.
- Directory Explorer sorting is now hierarchy-preserving: the root stays at the top, every child sits directly beneath its actual parent, expanded subtrees stay contiguous, and each sibling group is sorted independently by the selected column with a deterministic name-then-path tie-break. Expansion state is respected — collapsed folders hide their descendants and Collapse All works. Filtering keeps ancestor context for matching folders and clearing the filter restores the exact pre-filter view.
- Known issue recorded 2026-12-18 (v1.2.1 backlog): the shipped v1.2.0 About window does not display a Check for updates button; manual update checking is Settings > Updates > Check for updates now. The About button will be restored in the next cycle.
- Update E2E channel gate hardened: test T46 added - the gate now also rejects structurally weak or malformed test-origin key material (update-system hardening; production trust key untouched).

### Fixed
- Step 69B.2.5: remaining failure-suppression paths in tools/Install-IsolatedTestHost.ps1 rollback corrected - the phase-0 baseline gate now distinguishes a VERIFIED no-op rollback (empty baseline AND no apply-recorded restoration state; emptiness snapshotted BEFORE rollback's own preflight can pollute state) from a lost or destroyed baseline (fail closed); required restoration failures across all phases are verified by end state, recorded in the durable rollback-failures state file naming the failed operation, and propagate a nonzero exit; intentionally retained non-empty installer-created directories are distinguished from genuine removal failures; cleanup continues to refuse while recovery evidence exists.
- Step 69B.2.4: installer rollback failure handling hardened (tools/Install-IsolatedTestHost.ps1) - required restoration failures are collected and reported instead of suppressed, independent recovery actions continue where safe, incomplete rollback exits nonzero with durable recovery evidence preserved, cleanup refuses while recovery evidence exists, original ACLs (including pre-existing directory ACLs destroyed by apply-time normalisation) are recorded before the destructive operation and restored then verified by end state, original systemd enabled/active states and memberships are verified, expected absence is distinguished from actual failure, and already-restored state remains idempotent.
- Step 69B.2.4: watcher functional test dispatch mismatch corrected - t0_sentinel_survival_and_refusal_gate() now accepts the timeout argument supplied by the dispatcher; every registered watcher test function can receive the dispatcher's arguments (proven by the new platform-independent dispatch suite server/linux/tests/test_watcher_dispatch.py using inspect.signature().bind() against the real dispatcher signature).
- Step 69B.2.3: backup-entry naming made drive-letter safe (Win32 rejects a colon inside file names) - under the Windows behavioral harness the relocated C:/... paths no longer produce backup entries that are invisible to Python; the change is a no-op for POSIX absolute paths on Debian.
- Step 69B.2.3: preservation of pre-existing staged artifacts in tools/Install-IsolatedTestHost.ps1 - the first backup of an installation baseline is never overwritten by re-installs (baseline-pointer sentinel), staging writes use noclobber, and rollback verifies that every replaced file still has a verified baseline backup before any destructive action.
- Step 69B.2.3: server/linux/tests/test_watcher_functional.py artifact staging corrected - the submitting identity (abdeploy) now creates its own staged artifact through an exclusive writer under umask 0027 + noclobber instead of copying from a root-owned 0700 scratch file that abdeploy could never traverse; no world-readable permissions are produced and the scratch area stays root-only and private.
- Step 69B.2.3: rollback restoration ordering corrected in tools/Install-IsolatedTestHost.ps1 - full installation-state attribution tracking (pre-existing paths with original owner/group/mode/ACL/content-hash, original unit enabled+active states, membership grants); rollback now verifies integrity of every replaced file BEFORE any destructive action, restores replaced files with their original ownership, removes only installer-created artifacts, restores original unit enabled states, revokes only installer-added memberships, is idempotent across repeated runs, and writes durable recovery-evidence while preserving all state on any non-zero outcome; cleanup refuses while recovery evidence exists.
- Step 69B.2.1: transient Windows file locks (WinError 32, sharing violation) on freshly written EXEs made the rehearsal failure-path rollback test flaky (roughly 27 percent in a 40-run reproduction, antivirus transient handle); the engine now bounded-retries transient locks (WinError 32/33; POSIX EBUSY/EAGAIN) with backoff - 40 of 40 deterministic afterwards. A persistent lock still produces an explicit failure note, so the failed-rollback-never-PASS guarantee is unchanged.
- Step 69B.2.1: CRITICAL - eliminated every path by which a correctly formatted request alone produced an authoritative protected PASS result for both validation and rehearsal. An independent Linux implementation review found the defect (a temp request directory containing only a structurally valid request JSON published a PASS for both operations); the corrected processor fails closed whenever the validation engine, an artifact, an evidence source or a dependency is missing, and the new end-to-end behavioural suite proves it against the original defect shape.
- Step 69B.2: two real library defects fixed in server\linux\ab_request_intake.py while testing the protected results processor - (1) deeply nested JSON made the intake raise RecursionError through to the caller instead of classifying MALFORMED; (2) ACCEPT decisions now carry the parsed raw content so downstream consumers can authenticate it. Discovered by the new processor suite and covered by regression tests.
- Linux POSIX permission harness: every negative permission assertion now requires a specific EACCES/EPERM denial - a missing file, command error or unrelated execution failure can never count as a passing denial; the unrelated application's staged artifact is now a real 0640 uploader:uploader file with positive controls (PP8h/PP8i) proving the negative tests deny an existing file
- Linux POSIX permission harness: staging-root ownership corrected to mirror the owner-confirmed production environment exactly (chroot root and results parent root:root 0755; both staging parents uploader:uploader 0750; requests uploader:read-group 2750; results area writer:read-group 2750; published results 0640 writer:read-group; ACLs applied after base ownership/modes)
- Linux POSIX permission harness: getfacl is now initialized via shutil.which with a NOT RUN gate when unavailable (it was previously referenced uninitialized, causing a NameError on every ACL comparison); named user and group qualifiers are normalized to numeric ids via the system databases
- Linux POSIX permission harness (Step 69B.1.4, owner-executed Debian findings): removed the duplicate os.makedirs calls that raised FileExistsError on Linux before any permission assertion ran; the complete production-mirroring hierarchy is still created
- Linux POSIX permission test harness: getfacl comparisons normalized to numeric GIDs fail-closed; default-ACL inheritance proven behaviorally on hostile umask uploads; restrictive production modes and result-file shapes asserted preserved after the full battery
- Linux POSIX permission test harness: identity switches now carry an explicit supplementary-group policy (--groups when groups are required, --clear-groups when none), resolving the setpriv '--[re]gid requires' failure; a failed identity switch or helper launch can never count as a successful permission-denied test
- Linux POSIX permission test harness: ABDA_LIB_DIR is now set by the harness itself via a root-owned trusted-module fixture directory, so switched identities no longer fail with KeyError and no externally configured environment variable is required; new provenance check verifies only trusted repository modules are imported
- Crash-window recovery for interrupted staging (Step 69B.1.2): when a workstation crashes between a successful SFTP transfer and the completion record, the guided workflow now detects a COMPLETED staging journal whose identity matches the current candidate exactly and resumes at server-validation WITHOUT repeating the upload; contradictory journal evidence pauses the workflow at the stage gate for human reconciliation - nothing is inferred and no upload repeats automatically. New harness tests WF21-WF22. Harness expanded 174 -> 178 tests.
- Server result store (server/linux/ab_result_store.py): every permission/ownership failure during publication is now normalized into the documented ResultStoreError and fails closed - an unprivileged chown to a foreign group surfaces as an error, the unpublished temp file is removed, and no partial publication can occur. New portability tests PB1-PB5 (Python contract suite 68 -> 73 checks, PB3/PB5 POSIX-only).
- Release automation corrections (Step 69B.1.1): rehearsal requests now mint their OWN correlated request identity bound to the exact staged candidate BEFORE any externally visible operation, -IncludeZip is preserved end-to-end through the manager (a validation result can never satisfy or overwrite a rehearsal), and interrupted-staging reconciliation is evidence-based when the server-integration gate is enabled - authoritative-result correlation by full nine-field identity, bounded read-only download-back SHA-256 comparisons, and UNKNOWN preserved without authoritative evidence. One same-session mutex prevents concurrent staging bypassing the staging journal. Harness expanded 166 -> 174 tests (JR11-JR15, MG9, SR19-SR20) - 174/174 PASS.
- Interrupted staging recovery (closes the remaining Step 69A.2 issue): a workstation crash after a successful SFTP transfer no longer silently loses the completion record - the durable journal survives and forces human reconciliation (Manage-Release -Action reconcile) before staging can proceed again. Recovery never blindly repeats uploads or triggers and never infers publication from staging or rehearsal evidence.
- Release tooling: ReleaseConfiguration.ps1 now honors a caller-provided project root instead of overwriting it, restoring the -ProjectRoot isolation seam; Manage-Release.ps1 child-process output no longer pollutes exit-code capture.
- Test harness version banner is no longer hardcoded - it is derived from the authoritative assembly version, with regression coverage (T58) preventing future drift.
- Update-check frequency now displays friendly labels (Every launch / Every 24 hours / Every 7 days / Every 30 days) instead of raw enum names. Stored values and settings-file compatibility are unchanged.
- About window Check for updates button is visible again (initialization-order defect: the button's visibility was evaluated before the update action was assigned). Duplicate concurrent update checks are prevented.
- Root directory no longer shows 0001-01-01 in the Created column: creation dates come from real metadata, and dates that are genuinely unknown render as an em dash (—) instead of a sentinel date. Other date fields use the same placeholder.

### Security
- Step 69B.2.1: trusted evidence handoff and authorization gates corrected. Every operation is bound to its exact request ID and full candidate identity (manifest, signature, exe and zip SHA-256, schemaVersion 2), so results cannot be reused for a different candidate, conflicting or replayed operations fail closed, and a trusted validator failure cannot be converted to PASS. Windows-side Get-ExternalStageEvidence (tools/Manage-Release.ps1) now requires exact correlation against the current guided workflow identity, pending version, candidate hashes, request ID, expected operation, ZIP inclusion policy and authenticated baseline identity before authorizing an external stage; historical request-only PASS records created under the incomplete Step 69B.2 contract (schemaVersion 1) can never authorize progression. A rehearsal request is submitted exactly once when authorized; a locally generated request record is never silently treated as submitted. Server integration remains disabled by default; no server was connected to.
- Server result-store hardening (Step 69B.1.1): server/linux/ab_result_store.py gained an explicit publication permission policy (temp results are private while writing; the approved mode+group are applied before the atomic rename, umask-proof; a configured policy fails closed on non-POSIX platforms) and an inter-process store lock serializing all store writes, so conflicting identities cannot replace each other, ownership cannot be established twice concurrently, terminal outcomes cannot be silently overwritten and retention cannot race. The POSIX permission test harness (server/linux/tests/test_posix_permissions.py) was rewritten to verify the identity switch before accepting a negative permission test, so a setpriv launch failure can never count as a successful permission-denied test. Production staging modes (abdeploy 0750/0640) are documented as PRESERVED, never loosened; protected-area read access is designed through the dedicated read-only group abrelease-read. Python contract suite 52 -> 68 checks; nothing installed, enabled or deployed.
- Server integration is disabled by default: absent, malformed or non-explicitly-true integration gate files make the new status actions make NO remote connections, and enable/disable requires an interactive human confirmation. Server results are trusted only after shape validation and nine-field identity correlation (requestId, operation, application, version, manifest/signature/exe/zip SHA-256, includeZip); operations never cross-authorize, missing/malformed/stale results never yield PASS, and legacy trigger-only request records are informational and never establish automated success. Protected-results server architecture is documented as PROPOSED and is NOT installed.

### Performance
- Directory Explorer row rebuilds stay virtualization-friendly: per-visible-row hierarchy metadata, lightweight connector rendering, no per-directory visuals and no filesystem access during scroll — verified against synthetic structures of thousands of directories.

### Removed

## 1.2.0 — released 2026-12-18

Official production release. Built from commit 7085a129382fe567cf5e9c735fa6caa880ba2919
(development); annotated tag v1.2.0; GitHub Release
https://github.com/alanaction/AB-Disk-Analyzer/releases/tag/v1.2.0; production download
https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.0.exe; update manifest
https://abservers.com/updates/disk-analyzer/latest.json (+ latest.json.sig).

### Added
- Automatic update checking when the application starts. Checking can be turned off, and the frequency is configurable: every launch, every 24 hours, every 7 days, or every 30 days. Update checks are anonymous — they transmit nothing beyond the anonymous request for update information; no computer name, username, file paths, scan results, disk information, hardware identifiers, installation identifiers or analytics are ever sent, and no credentials are required.
- Manual update checking: Settings → Updates → Check for updates now. (Correction 2026-12-18: the shipped v1.2.0 About window does NOT display a Check for updates button; the Settings → Updates page is the supported manual-check path. The About button is recorded as a known issue for the next cycle.)
- A dedicated update notification window showing the current version, the available version, the release date, the download size and the full list of changes. Nothing is ever installed without explicit confirmation.
- Configurable update preferences: enable or disable automatic startup checking, choose the checking frequency, remind me later, skip a specific version, and reset skipped versions. All preferences are stored in the existing portable settings file beside the application — no registry entries, no AppData, no services.
- Secure application update downloads over HTTPS, with a free-space check, announced and streaming size limits, live progress (bytes, speed, estimated time remaining) and cancellation.
- Automatic application restart following an update. Existing settings are preserved during supported updates; the application remains fully portable.
- Automatic rollback protection if an updated application fails to start: the previous working version is restored and restarted automatically, with built-in loop protection against repeated failures.

### Security
- Cryptographic verification of application updates: every update is authenticated with a detached RSA-3072 / PSS-SHA256 signature that is verified BEFORE any part of the update information is trusted. Unsigned, malformed or tampered update information is rejected outright — there are no insecure fallbacks of any kind.
- SHA-256 download integrity verification: every downloaded update is verified by checksum and file size against the authenticated update information before it is installed.
- Protection against modified or unauthorized updates: any verification failure blocks the update permanently and the application continues running the current, verified version. Updating never requires elevation, never changes the registry, and never installs services or scheduled tasks.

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