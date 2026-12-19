# RELEASE-AUTOMATION.md — the release-management toolchain

Permanent description of the automated release-management workflow for AB Disk Analyzer
(implemented 2026-12-17). Design goals: automate as much of the SDLC as is safe to
automate; keep every production-affecting decision (signing, publishing, merging,
tagging) in human hands. All scripts are Windows PowerShell 5.1 compatible, ASCII-only,
fail closed, and never store credentials.

## 1. Tool inventory (tools\)

| Tool | Role | Runs automatically? |
|------|------|---------------------|
| `ReleaseConfiguration.ps1` | single source of app-specific release configuration (URLs, paths, version comparison, authenticated production baseline, logging, pending-release state) — dot-sourced by the other tools | library, not run directly |
| `Update-Version.ps1` | semantic version management (§5 of the task): numeric per-segment comparison, downgrade refusal, MAJOR gate, csproj/manifest/pending-state synchronization | yes, on request |
| `Update-Changelog.ps1` | CHANGELOG.md management: pending `[Unreleased]` section, Added/Changed/Fixed/Security/Performance/Removed categories, entry validation (no drive paths, no credential-like strings), `-Release` finalisation | yes, on request |
| `Prepare-Release.ps1` | preflight (pending state, authenticated production baseline, version must be strictly newer), full test-suite gate, mandatory win-x64 publish, artifact assembly + ZIP + SHA-256 + update manifest under `E:\ABServers\Deployment\DiskAnalyzer\<version>\` | yes; never overwrites an existing candidate |
| `New-UpdateManifest.ps1` | builds the signed update manifest (checksum/size computed from the ACTUAL package; UTF-8 no BOM) | reused by Prepare-Release |
| `Sign-PreparedRelease.ps1` | **HUMAN-OPERATOR ONLY.** Interactive masked-password signing of a prepared candidate with the production private key. Refuses non-interactive sessions; requires typed `SIGN` confirmation | NEVER by automation |
| `Stage-Release.ps1` | uploads the signed trio (exe, latest.json, latest.json.sig) to `/staging/disk-analyzer/` over SFTP (OpenSSH, host-key verification intact); `-IncludeZip` additionally stages the portable ZIP after a strict preflight (exactly one unversioned `ABDiskAnalyzer.exe` entry, byte-identical to the standalone signed exe — mismatch refuses before any upload). The 3-artifact workflow is retained during the transition; the production manifest contract is unchanged (ZIP trust mechanism PROPOSED in SERVER-INTEGRATION-CONTRACT.md §3). Every run: remote pre-inspection of collisions (existing remote finals are backed down to a local backup directory first — backup failure is a hard refusal), upload under unique temporary names, remote size verification AND download-back SHA-256 verification of every temp upload (mismatch = cleanup + refusal), OpenSSH no-clobber rename to finals, finals re-verified by size and download-back hash, trigger content verified by download-back before the run is reported successful. `-Rehearse` uploads NOTHING except the DEPLOY-DRYRUN trigger and refuses unless the artifacts are already staged (verified by download-back hash); never creates VALIDATE or DEPLOY without explicit human action. STEP 69B.1 additions: a durable staging-operation journal ({workspace}\staging-operation.json + append-only staging-operations.jsonl; INTENT is recorded BEFORE any externally visible operation; an unresolved journal BLOCKS staging before any remote connection; an INTENT journal is cleared only on positive remote proof that nothing external happened). When the server integration gate is ENABLED (default: disabled) it additionally commits a correlated request file under /staging/disk-analyzer/requests/ (unique 32-hex requestId bound to the exact manifest/signature/exe/zip identity; temp-name upload, no-clobber rename, download-back hash verification). Legacy trigger behaviour is unchanged while the gate is disabled | staging transfer only; the server-side validation outcome stays PENDING |
| `Get-ReleaseStatus.ps1` | read-only status report (PASS/FAIL/WARNING/PENDING/NOT APPLICABLE/UNKNOWN); never reports unknown as success; exit 1 iff any FAIL row | yes, on request |
| `Manage-Release.ps1` | CENTRAL ENTRY POINT (STEP 69A): interactive menu (01–21) + individually invocable `-Action <name>`; colour-coded console; guided 20-stage release workflow with safe resume that FAILS CLOSED (external-confirmation stages pause with exit code 3 and are never recorded as success; dependency-aware state invalidation revalidates every recorded identity before resume); approval gates (typed SIGN/STAGE/DRYRUN/PUBLISHED) refuse non-interactive sessions; structured release-history.jsonl in the deployment workspace. STEP 69B.1 additions: server validation/rehearsal status retrieval from the PROTECTED results area (actions 17/18; disabled by default — with the gate off no remote connection is made), human-confirmed reconciliation of interrupted staging (action 19), read-only outstanding-operations view (action 20) and the interactive enable/disable gate (action 21). See RELEASE-MANAGER-GUIDE.md | yes, on request |
| `Test-ProductionRelease.ps1` | read-only HTTPS production verification: size-capped manifest fetch, RSA-PSS signature verified BEFORE any field is trusted, tamper/redirect fail-closed, canonical portable-ZIP download URL contract (HTTPS, approved hostname, exact path/filename, no ports/query/fragment/userinfo, no redirects), bounded ZIP decompression with embedded-exe size+SHA cross-check against the authenticated standalone executable, isolated temp directory, never executes downloads, `-TrustedHosts` seam for tests | yes, on request |
| `Test-ReleaseAutomation.ps1` | §16 self-test harness: 184 tests (V1–V10, C1–C5, P1–P6, SG1–SG7, EV1–EV7, S1–S36, MG1–MG9, WF1–WF24 incl. WF23/WF24 external-stage authoritative-evidence gating, RS1–RS9, TP1–TP20, Z1–Z5, PR1–PR3, G1–G2, SR1–SR22, JR1–JR17, HV1–HV2 historical-updater compatibility) using fixture repos, disposable in-memory signing keys and a MOCKED sftp stub; production baseline probed read-only over HTTPS or via an offline file:/// mock baseline | yes, on request |
| `Test-UpdateManifest.ps1` | verifies a manifest+signature pair against a trust key (one implementation of the crypto contract) | yes |
| `Test-EndToEndUpdate.ps1` | isolated end-to-end update suite with disposable keys (99.0.0 → 99.0.1) | yes, on request |
| `Push-ClaudeChanges.ps1` | Stop-hook: pushes ONLY `development` when unpushed commits exist, after verifying remote URL + PRIVATE visibility (fail closed) | via Claude Code Stop hook |
| `Install-IsolatedTestHost.ps1` | **GENERATED, NOT EXECUTED (Step 69B.2.1).** Test-only installer for the DISPOSABLE release-test host: `--plan` (default) / `--apply` / `--verify` / `--rollback` / `--cleanup`. Refuses production Web-Server and 10.0.0.148; requires positive identification of the isolated test host (ABServers-Release-Test / 10.0.0.149); disposable test trust material exclusively; never deletes an account or file it did not create or explicitly manage. No connection to either Linux server has been made | NEVER without explicit human action |

**Linux server components (server\linux\, Steps 69B.1/69B.2/69B.2.1):** a
version-controlled home for the server-side pieces of the protected-results
architecture, kept separate from the application source. Contains the shared
request/result contract library (ab_server_contract.py — schemaVersion 2 since
Step 69B.2.1), request-intake classification (ab_request_intake.py), the
authoritative result store (ab_result_store.py), portable-ZIP verification
(ab_zip_verify.py), trusted artifact validation (ab_trusted_validation.py, Step
69B.2.1), the protected results processor (ab_disk_results_process.py), the
deployment rehearsal engine (ab_deployment_rehearsal.py), TEMPLATE systemd units
(NOT installed), the reviewed installation proposal (INSTALLATION-PLAN.md,
including the flagged missing production information M-1..M-5) and behavioural
tests (test_contract.py — runs on any platform; test_posix_permissions.py —
POSIX only, recorded NOT RUN on Windows with the exact commands;
test_zip_verify.py / test_disk_results_process.py / test_deployment_rehearsal.py /
test_end_to_end_69b21.py — Step 69B.2/69B.2.1 behavioural suites). Nothing in
server\linux\ installs or deploys anything; it never imports or executes anything
supplied through staging. The production scripts in /opt/abservers/scripts/ are
NOT in this repository — their contents were not available and are deliberately
not invented (INSTALLATION-PLAN.md M-3).

## 2. The pipeline

```
development branch
   │  (natural-language request, §4)
   ▼
Update-Version.ps1 ──► csproj + app.manifest + tools\pending-release.json
   │
Update-Changelog.ps1 ──► CHANGELOG.md pending section (then -Release at finalisation)
   │
   ▼
Prepare-Release.ps1 ──► preflight: pending state, authenticated production baseline,
   │                     version strictly newer than production, no existing candidate
   │                    full C# test suite must pass (gate)
   │                    dotnet publish -p:PublishProfile=win-x64 (MANDATORY)
   │                    artifacts: ABDiskAnalyzer-<v>.exe,
   │                    ABDiskAnalyzer-<v>-win-x64.zip (containing the
   │                    UNVERSIONED ABDiskAnalyzer.exe), *.sha256 files,
   │                    latest.json (UNSIGNED — the signature is produced by the
   │                    separate human signing step), RELEASE-SUMMARY.json,
   │                    RELEASE-NOTES.md, all under
   │                    E:\ABServers\Deployment\DiskAnalyzer\<v>\
   ▼
Sign-PreparedRelease.ps1 ──► HUMAN ONLY: masked password prompt, typed 'SIGN',
   │                          production key from %LOCALAPPDATA%\ABServers\SigningKeys\DiskAnalyzer
   ▼
Stage-Release.ps1 ──► SFTP to /staging/disk-analyzer/ (unique temp names, size
   │                    verification, no-clobber rename, trigger file)
   │                    -Rehearse ⇒ DEPLOY-DRYRUN trigger (rehearsal only)
   ▼
server-side validation ──► PUBLICATION IS A HUMAN DECISION
   │
   ▼
Get-ReleaseStatus.ps1 ──► honest status at every stage
```

Nothing in this chain publishes to the live site, merges to `main`, tags, or creates a
GitHub Release. Those remain explicit human approvals (CLAUDE.md branch protection).

## 3. Safety properties (enforced in code, not by convention)

- **Fail closed everywhere.** An unauthenticated or unreachable production baseline blocks
  staging; a malformed version is refused; a missing artifact is refused.
- **No credential handling.** No script reads or writes passwords except the interactive
  masked prompt inside `Sign-PreparedRelease.ps1` (human-operated). No script reads
  Windows Credential Manager, environment secrets or SSH config passwords.
- **SFTP host-key verification is never weakened.** OpenSSH's known-hosts checking stays
  fully intact; the deployment alias `abservers-deploy` is used as-is.
- **The trigger contract.** Stage-Release can only create `DEPLOY-DRYRUN` (rehearse) or,
  when explicitly invoked for real staging by a human, `VALIDATE`. It hard-refuses to
  create a trigger named `DEPLOY`. SFTP success proves TRANSFER only — the script always
  reports the validation outcome as PENDING and never claims server success.
- **No overwrite.** Prepare-Release refuses to overwrite an existing candidate directory;
  Stage-Release's rename step relies on OpenSSH's no-clobber rename.
- **The guided workflow fails closed (STEP 69A.1).** Pending external outcomes are never
  recorded as success: the server-validation, rehearsal-request and rehearsal-confirm
  stages record a de-duplicated PENDING request, state the integration limitation
  explicitly and PAUSE the workflow (exit code 3 = halted-pending-external-confirmation);
  they are never written to completedStages and no upload or trigger is ever repeated
  automatically because an external result is pending. A missing candidate or missing
  signature can no longer let verify-candidate / verify-signed pass (the diagnostic
  Get-ReleaseStatus.ps1 reports PENDING with exit 0 by design; the guided stages add
  their own fail-closed existence checks). Resume never blindly trusts the saved state:
  recorded identities (pending version, source commit, production baseline, EXE /
  manifest / signature / ZIP SHA-256) are revalidated against current reality, and any
  drift invalidates the affected stage AND every downstream stage, including earlier
  human authorizations. Standalone CLI actions return meaningful exit codes (0 success,
  1 failure, 2 unknown action, 3 halted-pending-external-confirmation).
- **Strict post-publication verification.** `verify-published` resolves the intended
  target version itself (it never depends on the operator remembering `-Version`); in
  strict mode production must equal the intended version — an older or unexpected
  baseline cannot count as success, and required checks never silently degrade to NOT RUN.
  General read-only diagnostics may still report an older production baseline as PENDING.
- **Canonical ZIP download URL contract.** The portable-ZIP download URL is built from
  one shared template (HTTPS, abservers.com, exact path/filename
  `/downloads/disk-analyzer/ABDiskAnalyzer-<v>-win-x64.zip`; no ports, query, fragment
  or userinfo; no redirects). Verification distinguishes ZIP transport integrity from
  embedded-exe authentication: the ZIP's embedded `ABDiskAnalyzer.exe` must match the
  authenticated standalone executable's size and SHA-256, and the v1.2.0 production
  manifest's checksums are NOT presented as authenticating the ZIP itself (that trust
  mechanism is PROPOSED in SERVER-INTEGRATION-CONTRACT.md §3, Step 69B).
- **Remote listings are normalized at a shared boundary.** Windows OpenSSH client output
  (command echoes, masked permissions `-rw-******`, `?` link counts, numeric uid/gid,
  absolute remote paths, timestamp vs year dates) is normalized to exact immediate child
  names by one shared parser used by BOTH the initial collision pre-inspection and every
  recovery inspection. Only recognized echoes of commands the tool itself issues are
  ignored; foreign paths, traversal entries, ambiguous duplicates, malformed lines and
  unsupported file types all fail closed. Conventional Unix `ls -l` output parses
  identically, and a genuinely empty remote directory remains the only accepted empty
  state.
- **Logging.** Every tool appends a structured line to
  `E:\ABServers\Deployment\DiskAnalyzer\Logs\<tool>.log` via `Write-ReleaseLog`
  (size-based rotation, .1–.3). Logs never contain secrets, passwords or private key
  material — enforced by the entry-validation rules in Update-Changelog.ps1 and by review
  of every logged message.

## 4. Natural-language commands

The user may issue any of the following in plain language; Claude maps them to the tools
above. Refusals are reported honestly, never worked around.

| Request | Action |
|---------|--------|
| "Check the release status" | `Manage-Release.ps1 -Action status` (or `Get-ReleaseStatus.ps1`); report rows verbatim; unknowns stay UNKNOWN |
| "Show me the release readiness dashboard" | `Manage-Release.ps1 -Action readiness` |
| "Open the release manager" | `Manage-Release.ps1` (interactive menu) |
| "Update the version appropriately" | `Update-Version.ps1 -ChangeType Auto` (Patch/Minor; MAJOR requires explicit approval; never a downgrade) |
| "Prepare the next release" | Auto-classify via Update-Version, changelog entry, then `Prepare-Release.ps1` |
| "Prepare release 1.2.0" | `Update-Version.ps1 -TargetVersion 1.2.0` → changelog → `Prepare-Release.ps1 -Version 1.2.0` |
| "Prepare release notes" | `Update-Changelog.ps1` entries + finalise with `-Release` when the version is final |
| "Verify the prepared release" | `Get-ReleaseStatus.ps1` + `Test-UpdateManifest.ps1` against the trust key |
| "Stage the signed release" | `Stage-Release.ps1` (human must have signed first; script refuses unsigned candidates) |
| "Run a deployment rehearsal" | `Stage-Release.ps1 -Rehearse` (DEPLOY-DRYRUN trigger only) |
| "Publish the release" | REFUSED without explicit human approval of each production step (sign → stage → server validation → live swap). Never automated. |
| "Verify the live release" | read-only authenticated production manifest check + `Get-ReleaseStatus.ps1` |
| "Generate a GitHub release" | REFUSED without explicit human approval (CLAUDE.md branch protection) |
| "Check the server validation status" | `Manage-Release.ps1 -Action validation-status` (read-only protected-results retrieval; DISABLED BY DEFAULT — with the gate off it states that no remote connection was made and legacy behaviour is preserved) |
| "Check the server rehearsal status" | `Manage-Release.ps1 -Action rehearsal-status` (operations never cross-authorize) |
| "Reconcile the interrupted staging" | `Manage-Release.ps1 -Action reconcile` (HUMAN: read-only remote inspection first, then a typed RECONCILE confirmation quarantines the unresolved journal) |
| "Show outstanding operations" | `Manage-Release.ps1 -Action operations` (read-only) |
| "Enable server integration" | `Manage-Release.ps1 -Action enable-server-integration` (HUMAN; typed ENABLE; ONLY after the server infrastructure in server\linux\INSTALLATION-PLAN.md is installed) |

## 4a. Website automation roadmap (PROPOSED — design only; the website is NOT
## modified in any phase before its own authorization)

Recorded 2026-12-18. Production website facts (owner assessment 2026-12-18): the site
is static HTML maintained under the webadmin account — web root
/var/www/abservers.com/, product page /var/www/abservers.com/tools/disk-analyzer/
index.html, public URL https://abservers.com/tools/disk-analyzer/; the product page
carries nine WebP screenshots; the homepage features AB Disk Analyzer (MiniRack is
deferred — it must NOT be restored to the homepage without owner approval).

Planned phases (each requires a new explicit user authorization before it starts):

| Phase | Scope |
|-------|-------|
| 69B.2 | DONE as repository development 2026-12-19 (development and isolated testing only): backward-compatible ZIP trust fields in the signed manifest (SERVER-INTEGRATION-CONTRACT.md §3), server-side portable-ZIP verification (ab_zip_verify.py), protected results processor (ab_disk_results_process.py — implemented, NOT installed), deployment rehearsal engine (ab_deployment_rehearsal.py), client external-stage evidence gating (WF23/WF24); harness 180 → 184. STILL OPEN (human-executed): protected-results infrastructure installation (server\linux\INSTALLATION-PLAN.md §15, test container first), gate enablement, correlated end-to-end rehearsal against installed infrastructure |
| 69B.3 | Website content management + release automation: a PROPOSED version-controlled website source directory in this repository; every future release includes a website review step; auto-generated release content (version, release date, EXE URL, ZIP URL, sizes, SHA-256 hashes, What's New, release notes, release history, homepage metadata, SEO) rendered from the SIGNED manifest per SERVER-INTEGRATION-CONTRACT.md §4 (field whitelist, text-escaping, no HTML/JS injection) |
| 69B.4 | Unified production publication, backups and rollback: one human-authorized publication sequence; website content included in rehearsal, backup, post-publication verification and rollback; unrelated website content protected byte-identically |
| 69C | End-to-end release integration testing against test infrastructure |
| 70 | Official v1.2.1 production publication |

Standing rules for every future phase: previous-version downloads are preserved (never
deleted or replaced); screenshots are reviewed whenever visible application features
change and are NEVER fabricated (owner-provided only, or an approved automated capture
using a controlled demonstration dataset); every change is previewed locally before any
publication; Claude gets no unrestricted production website access; production
publication is always an explicit human authorization.

## 5. Self-test harness (§16)

`Test-ReleaseAutomation.ps1` runs 184 tests, all against FIXTURES — never production:

- **V1–V10** versioning: V1 auto-patch floor retains the pending version; V2 explicit
  target applied consistently (csproj/manifest/pending); V3 downgrade refused; V4 MAJOR
  gated without `-ConfirmMajor`; V5 `-VerifyOnly` leaves bytes unchanged; V6 typed major
  approval via stdin (`APPROVE` applies, anything else refuses); V7 published-version
  transition resets stale classifications; V8 a newer authenticated baseline refuses
  versioning; V9 explicit target equal to the published baseline refused; V10 offline
  auto-minor preserves the version and records the classification separately.
- **C1–C5** changelog: pending-section append; duplicate entry refused; credential-like
  entry refused; drive-path entry refused; `-Release` finalisation + duplicate refusal.
- **P1–P6** prepare: P1 version mismatch vs pending state refused before any build;
  P2 malformed version refused; P3 successful isolated release preparation against a
  fully offline mock production baseline (7 candidate files; ZIP contains exactly one
  UNVERSIONED `ABDiskAnalyzer.exe` byte-identical to the standalone exe; RELEASE-SUMMARY
  contract checked; no staging leftovers); P4 a failing fixture test suite blocks
  preparation (exit 2, no candidate, no staging leftovers); P5 placeholder-free changelog
  required for release notes; P6 an existing release candidate is never overwritten.
- **SG1–SG7** signing: SG1 missing candidate refused before any prompt or key access;
  SG2 existing signature never overwritten; SG3 pre-sign gate — all 16 validations pass,
  empty confirmation aborts, nothing signed; SG4 tamper battery — every modified candidate
  component (summary/exe/zip/manifest/url/origin/fingerprint) refused; SG5 stale executable
  (old file version) refused; SG6 in-process crypto — encrypted key round-trip, wrong
  password rejected, PSS signature verifies against the SPKI public half; SG7 the manifest
  verifier accepts an authentic pair and rejects a tampered one.
- **EV1–EV7** executable-version comparison (the shared numeric helper
  `Test-ExecutableVersionMatch` in ReleaseConfiguration.ps1 — exact per-segment numeric
  matching, never prefix/lexical): EV1 a 3-component app version accepts its 4-component
  file version (1.2.0 ↔ 1.2.0.0); EV2 the prefix trap is closed (1.2.1 rejects
  1.2.10.0 / 1.2.11.0); EV3 exactness (1.2.0 rejects 1.2.0.1 / 1.3.0.0); EV4
  normalization — missing/extra/leading-zero segments compare numerically; EV5
  malformed/empty/over-long input fails closed on both sides; EV6 numeric, not lexical
  (1.2.10 does not match 1.2.9.0); EV7 source guard — Prepare-Release.ps1 and
  Sign-PreparedRelease.ps1 both use the shared helper (no StartsWith regression).
- **S1–S26** staging (mocked sftp): S1 unsigned candidate refused before any transfer;
  S2 a candidate signed with a DIFFERENT key refused before any upload; S3 rehearsal
  against an EMPTY remote is refused (never uploads artifacts); S4 failed upload
  (fail-put) creates no finals and no trigger; S5 `-WhatIf` passes preflight and performs
  zero transfers; S6 normal staging succeeds — finals + VALIDATE trigger with correct
  put-then-rename ordering; S7 pre-existing remote collision is backed down to a local
  backup directory before replacement; S8 repeated staging is idempotent (no temp-name
  leftovers); S9 truncated upload caught by remote size verification; S10 corrupt upload
  caught by download-back hash verification; S11 failed remote rename leaves no finals and
  no trigger; S12 rehearsal after normal staging creates ONLY DEPLOY-DRYRUN (VALIDATE
  untouched, no DEPLOY ever); S13–S15 staging failure recovery — a partial or total
  remote rename failure is automatically restored from the verified local backup
  (restored content is download-back SHA-256 verified; unexpected finals removed and
  their absence confirmed via a directory listing); an incomplete restoration reports
  the EXACT remaining remote state plus recovery instructions; every rename failure
  still fails the run, so no VALIDATE/DEPLOY-DRYRUN trigger is ever created after
  unsuccessful staging. S16–S26 fail-closed listing / trigger preservation / recovery:
  S16 a nonzero initial listing exit aborts staging before any transfer; S17 a listing
  timeout aborts with the remote state reported UNKNOWN; S18 unexpected unparseable
  listing output fails closed (collision detection can never be bypassed); S19 a genuinely
  empty remote staging directory is accepted and normal staging succeeds; S20–S22 trigger
  preservation — a pre-existing VALIDATE (S20) / DEPLOY-DRYRUN (S21) survives a failed
  rename byte-identical, and recovery NEVER rewrites any trigger (S22, log-verified with
  both triggers pre-seeded); S23 a failed recovery listing reports "could NOT be
  completed" with the exact UNRESOLVED remote state; S24 a failed final hash verification
  triggers automatic restoration and leaves the remote staging area empty; S25 unrelated
  remote files are preserved byte-identical (no .upload leftovers, exactly the 3 finals);
  S26 log-level guard — after an unsuccessful run, no put/rename/rm of any trigger name.
- **S27–S36** Windows OpenSSH listing compatibility / recovery routing (mocked sftp):
  S27 an end-to-end staging run against a stub emitting REAL Windows OpenSSH client
  output shape (`sftp>` command echoes, masked permissions `-rw-******`, `?` link
  counts, numeric uid/gid, `Dec 17 11:09` timestamps, ABSOLUTE remote paths) succeeds —
  pre-existing latest.json/.sig collisions are still detected by NAME and backed down,
  backups land byte-identical, and the VALIDATE trigger carries the manifest SHA +
  version; S28 an echo-only listing (remote directory genuinely empty) is accepted and
  normal staging succeeds; S29 a remote filename containing spaces is preserved exactly;
  S30–S32 fail-closed listing — foreign paths / traversal entries (S30), ambiguous
  duplicate normalized names (S31), and an UNRECOGNIZED command echo such as `sftp> rm
  ...` (S32) all abort staging (only echoes of commands the tool itself issues are
  ignored); S33–S36 final size verification failure now routes through
  Invoke-StagingFailureRecovery — a size mismatch against an EMPTY remote pre-state
  removes all three finals and confirms absence (S33), against a populated pre-state it
  restores byte-identical finals (S34), an unremovable unexpected final is reported
  verbatim as UNRESOLVED (S35), and a failing restoration put yields an exact UNRESOLVED
  + removed+confirmed-absent report (S36).
- **MG1–MG8** release manager (STEP 69A): MG1 `-ListActions` exit 0 and every documented
  `-Action` name listed; MG2 unknown action exits 2; MG3 `-Action status` exit 0 with
  honest PENDING rows and history written; MG4/MG5 the sign and stage approval gates
  REFUSE under redirected stdin (nothing changed, Failed history line); MG6
  request-validation writes exactly one validation-request record (PENDING, correct
  version/application); MG7 release-history.jsonl is structured (utc/application/
  version/operation/result) and contains no secret-like strings; MG8 the guided workflow
  halts at the failing stage, saves state, and a second run RESUMES (prints "Resuming
  workflow" and revalidates completed stages).
- **WF1–WF14** fail-closed guided workflow (STEP 69A.1, behavioral — end-to-end guided
  runs against fixture repos, never source-text pattern matching): WF1 a pending server
  validation pauses the workflow and is never recorded as success; WF2 a pending rehearsal
  request pauses without recording success; WF3 resume never repeats a completed staging
  upload; WF4 repeated server-validation requests are de-duplicated; WF5–WF10 dependency-
  aware invalidation — a changed EXE identity invalidates every stage from build onward,
  a changed manifest identity invalidates from prepare-candidate onward, a changed ZIP
  identity invalidates from staging-authorize onward, a changed signature invalidates from
  verify-signed onward, a changed source commit invalidates from build onward, and a
  changed/un-authenticatable production baseline invalidates from production-baseline
  onward (each check asserts the earliest-cut truncation of completedStages); WF11 corrupt
  workflow state is quarantined and the workflow restarts fresh; WF12 readiness FAIL rows
  block the workflow and the standalone readiness action exits non-zero; WF13
  verify-published resolves the target version and matches a strict production baseline;
  WF14 strict verification refuses an older production version as success.
- **WF15–WF20** guided-workflow resume hardening (STEP 69A.2): WF15 three consecutive
  resumes preserve identity evidence and halt identically (state identity fields survive
  every rebuild); WF16 replacing the candidate executable after a pause invalidates build
  onward; WF17 a claimed stage without its identity evidence is invalidated (evidence-map
  requirement — an editable completedStages array alone can never establish success);
  WF18 an IncludeZip preference drift invalidates staging onward; WF19 a fully forged
  state file cannot establish success; WF20 the staging gate refuses a non-interactive
  session.
- **WF21–WF22** interrupted-staging crash-window recovery (STEP 69B.1.2): WF21 a
  COMPLETED staging journal whose workflow state died before recording the 'stage'
  completion is detected by the NEXT guided invocation BEFORE any upload — the stage
  gate prints the crash-window detection ("The upload will NOT repeat"), the upload is
  never repeated (stub log absent, remote file set and journal byte-unchanged), the
  workflow resumes at the server-validation gate (exit 3, one de-duplicated PENDING
  request, completedStages advanced to include 'stage'); WF22 the same window with
  CONTRADICTORY journal identity evidence (tampered exeSha256) pauses at the 'stage'
  gate for human reconciliation — nothing is inferred, no upload repeats, no workflow
  completion is recorded.
- **WF23–WF24** external-stage authoritative-evidence gating (STEP 69B.2): WF23 with
  the integration gate EXPLICITLY enabled and a fully correlated server PASS in the
  protected store, the guided workflow advances the server-validation external stage and
  then pauses at the NEXT external stage (rehearsal-request) — exactly one history line
  per stage; WF24 with the gate enabled but the correlated evidence absent/unmatched,
  the workflow still pauses — absence is never success.
- **HV1–HV2** historical-updater compatibility (STEP 69B.2): HV1 extracts the EXACT
  released v1.2.0 updater source from historical commit
  7085a129382fe567cf5e9c735fa6caa880ba2919 and proves the optional authenticated
  zipSha256/zipSize manifest fields do not break the released client (tolerance PROVEN,
  not assumed); HV2 the same harness fails closed (non-zero exit) when the historical
  commit is absent — an absent proof is never a silent skip.
- **RS1–RS9** signing-receipt fail-closed battery (STEP 69A.2): RS1 a valid synthetic
  receipt passes the approval summary cross-check (all four hashes vs disk) and records
  Pending; RS2–RS8 the parser REJECTS (null → "not signed / evidence invalid") a receipt
  that is deleted (RS2), omits a required hash field (RS3), duplicates a required field
  (RS4), carries a non-64-hex value (RS5) or reports a failed verification (RS6);
  RS7 uppercase receipt hashes still cross-check (case-insensitive); RS8 a candidate
  changed after signing blocks staging; RS9 the sign action refuses a simulated ISE host
  and records the refusal.
- **TP1–TP7** production HTTPS verification (Test-ProductionRelease.ps1): TP1 dead URLs
  exit non-zero with FAIL Transport rows; TP2 bad signature → "authentication failed -
  no manifest field is trusted"; TP3 tampered signature file rejected the same way;
  TP4 oversized manifest refused by the size cap; TP5 expected-version mismatch,
  download-URL trust and executable verification reported with the correct vocabulary
  (PENDING/PASS/FAIL/NOT RUN); TP6 product-page download link PASS on a good page,
  WARNING on a bad one; TP7 isolated temp directories fully cleaned up.
- **TP8–TP12** canonical portable-ZIP download contract (STEP 69A.1): TP8 the generated
  ZIP download URL matches the approved template exactly
  (https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-<v>-win-x64.zip);
  TP9 the URL contract rejects every non-approved shape fail-closed (http, wrong host,
  wrong path/filename, port, query, fragment, userinfo, redirects); TP10 the production
  ZIP verification enforces the decompression limit; TP11 an embedded exe that differs
  from the authenticated standalone executable is rejected; TP12 a correctly formed
  portable ZIP is accepted (positive control).
- **TP13–TP20** strict-mode evidence escalation (STEP 69A.2): TP13 `-Strict`
  verification passes end-to-end on a fully consistent offline fixture (positive control
  — every mandatory row PASSes, exit 0); TP14 a tampered candidate latest.json is a
  WARNING diagnostic without `-Strict` and FAILs under it; TP15 a tampered candidate
  latest.json.sig same; TP16 an absent candidate yields four NOT RUN local-candidate
  evidence rows (exe / ZIP / manifest / signature) that `-Strict` escalates to FAIL;
  TP17 a product-page link resolving outside the disk-analyzer directory is WARNING
  non-strict, FAIL under `-Strict`; TP18 a bare relative href on a page inside the
  approved directory resolves against the page URL and PASSes both link rows; TP19 a
  product page without download links is WARNING non-strict, FAIL under `-Strict`;
  TP20 `-ExpectedVersion` drives the expected-version row — a newer production than
  expected is PENDING (non-strict exit 0 / `-Strict` FAIL), an older one is FAIL in both
  modes.
- **Z1–Z5** ZIP staging (Stage-Release.ps1 -IncludeZip): Z1 valid ZIP staged — remote
  has the 4 finals + VALIDATE trigger (no DEPLOY), remote ZIP byte-identical to local;
  Z2 missing ZIP artifact refuses before any upload; Z3 multi-entry ZIP refused
  ("ZIP structure invalid"); Z4 ZIP whose embedded exe is NOT byte-identical to the
  standalone signed exe refused; Z5 default staging (no switch) still uploads exactly
  the 3 finals even when a valid ZIP is present (transition behaviour preserved).
- **PR1–PR3** path/CWD compatibility: PR1 a working directory containing spaces still
  runs -ListActions; PR2 Test-ProductionRelease.ps1 runs correctly from C:\Windows\
  System32; PR3 `-Action status` from System32 writes history to the WORKSPACE, never
  to the system directory.
- **G1–G2** status: missing candidate reported PENDING (not success); tampered manifest
  reported FAIL with non-zero exit.
- **SR1–SR18** protected server status client (STEP 69B.1): SR1 all server-status actions
  default to DISABLED and never connect remotely; SR2 a malformed gate file is treated as
  DISABLED (fail closed); SR3 a correlated PASS result establishes the outcome only for
  the exact nine-field identity; SR4 a result carrying a DIFFERENT requestId never
  authorizes the request; SR5 every correlated identity-field mismatch fails closed; SR6
  operations never cross-authorize (a rehearsal result is ignored for validation); SR7 a
  missing/unreachable result store is UNKNOWN and never success; SR8 malformed and
  oversized results are FAIL rows, never success; SR9 unexpected child names in the
  protected store are ignored, never processed; SR10 legacy 12-char request records are
  informational only (never establish automated success); SR11 a PASS result without a
  local identity is UNVERIFIED; SR12 a correlated FAIL result exits non-zero with the
  server errorCode; SR13 a correlated UNKNOWN result is never success; SR14 bounded
  polling terminates within the configured timeout; SR15 staging with the gate DISABLED
  keeps the legacy three-finals + VALIDATE flow; SR16 staging with the gate ENABLED
  commits a correlated request file atomically; SR17 the enable-gate refuses a wrong
  confirmation and leaves the state unchanged; SR18 the enable-gate round-trips ENABLE
  then DISABLE explicitly.
- **JR1–JR10** interrupted staging journal (STEP 69B.1): JR1 reconcile with no journal
  reports nothing to reconcile and connects nowhere; JR2 reconcile leaves a COMPLETED
  journal untouched; JR3 reconcile quarantines an unresolved journal only after a typed
  RECONCILE confirmation; JR4 reconcile refuses a wrong confirmation and leaves the
  journal in place; JR5 a MALFORMED journal is quarantined as corrupt after confirmation;
  JR6 an unresolved journal BLOCKS staging before any remote operation; JR7 an INTENT
  journal clears only on positive proof that nothing external happened; JR8 an INTENT
  journal is NOT cleared when the remote shows an external effect; JR9 a forged COMPLETED
  journal never establishes external success; JR10 the full recovery chain — blocked
  staging → reconcile → resumed staging with no duplicate uploads or triggers.
- **JR11–JR15** evidence-based reconciliation (STEP 69B.1.1): JR11 a correlated
  authoritative PASS + download-back hash-verified remote finals establish
  "overall=Validated" and quarantine the journal, with the history row never marked
  Verified and the reconcile performing ONLY read-only remote traffic (ls + get);
  JR12 a remote finals hash MISMATCH keeps the reconciled outcome UNKNOWN even when an
  authoritative correlated PASS exists; JR13 absence of an authoritative result for the
  journal's requestId is never failure and never success (UNKNOWN) — a store result for
  a FOREIGN requestId never authorizes the journal identity; JR14 a malformed
  authoritative result is never trusted (UNKNOWN); JR15 operations never cross-authorize
  during reconciliation (a validate result cannot rehearse a rehearsal journal).
- **MG9** rehearsal `-IncludeZip` propagation (STEP 69B.1.1): the manager preserves
  `-IncludeZip` through Invoke-RehearsalAction into the child, and a rehearsal requested
  with `-IncludeZip` for a candidate that has NO ZIP is refused by the child's required-
  artifact preflight BEFORE any remote traffic (stub log empty).
- **SR19–SR20** rehearsal + ZIP correlation (STEP 69B.1.1): SR19 a rehearsal run creates
  its OWN correlated request file (distinct requestId from the preceding validation run),
  with the exact candidate identity (manifest/signature/exe hashes), `includeZip=false`,
  `zipSha256=null`, one validate + one rehearsal operation and triggers VALIDATE +
  DEPLOY-DRYRUN (never DEPLOY); SR20 `-IncludeZip` propagates end-to-end — both
  correlated requests carry `includeZip=true` and the real ZIP SHA-256, and the remote
  finals include the ZIP.
- **SR21–SR22** durable per-requestId correlation records (STEP 69B.1.2): SR21 every
  staging run writes its own durable correlation record ({workspace}\correlation\
  <requestId>.json, written unconditionally at INTENT and on every journal transition,
  never deleted) — a rehearsal run can no longer destroy the validation identity;
  validation-status and rehearsal-status resolve their OWN operation's record only
  (operations never cross-authorize), explicit -RequestId lookup works, foreign/
  malformed ids are failures, and a local record is NEVER treated as authoritative
  server success (the PASS line requires the independently seeded protected result to
  match the exact nine-field identity). SR22 malformed records (filename/property
  requestId mismatch) and foreign children are never evidence; the valid record still
  resolves.

The harness never uses production credentials. Where a test needs a production baseline it
uses either the read-only live HTTPS probe (V-group baseline tests) or a fully offline
`file:///` mock baseline served from the fixture's own disposable signing fixture
(`-ProductionManifestUrl` / `-ProductionSignatureUrl` / `-TrustKeyPath` seams), so the
majority of tests are deterministic and proxy-proof.

Tests that depend on the live production baseline report **UNKNOWN** (not PASS) when the
baseline cannot be authenticated — unknown is never counted as success.

Run: `powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ReleaseAutomation.ps1`
(exit 0 iff zero FAILs). Real results recorded in TEST-RESULTS.md.

## 6. Reusability (§21)

The split is deliberate: `ReleaseConfiguration.ps1` holds ALL app-specific values (name,
URLs, paths, SFTP alias, staging directory). The engine-style tools
(Update-Version, Update-Changelog, Test-ReleaseAutomation structure, the signing tools'
common module) contain no other app's data. To onboard another ABServers portable utility,
copy the tools\ release scripts and adjust the one configuration block; no logic changes
are required. The update-system engine itself (Services\Updates) is already app-agnostic
by design (D-010: `UpdateConfiguration` isolates app-specific values).