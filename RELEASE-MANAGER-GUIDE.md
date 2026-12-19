# RELEASE-MANAGER-GUIDE.md - operator guide (tools\Manage-Release.ps1)

Windows PowerShell 5.1 compatible (the interactive menu also runs in the ISE, but
production SIGNING is REFUSED inside ISE - use a real console; see §3). ASCII-only.
No module dependencies.
Manage-Release.ps1 is the single central entry point for the AB Disk Analyzer release
cycle; it consolidates the existing toolchain (it never replaces it - every action runs
the existing tools as separate child processes, so no child can terminate the session).

## 1. Launch

Interactive menu (works in a console and in the ISE):

    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Manage-Release.ps1

Read-only assessment (safe to run at any time, changes nothing):

    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Manage-Release.ps1 -Action readiness

List every supported -Action value:

    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Manage-Release.ps1 -ListActions

All repository paths resolve from the script's own location ($PSScriptRoot), so the tool
works from any working directory (including C:\Windows\System32) and from paths
containing spaces. Isolation seams (-ProjectRoot / -Workspace / -PendingStatePath /
-ProductionManifestUrl / -ProductionSignatureUrl / -TrustKeyPath) exist for the
automated test harness; normal operation uses the defaults in
tools\ReleaseConfiguration.ps1.

## 2. Menu / actions

| Menu | -Action | Purpose |
|------|---------|---------|
| 01 | status | Release status report (Get-ReleaseStatus.ps1 rows, verbatim) |
| 02 | readiness | Release readiness dashboard (consolidated PASS/FAIL/WARNING/PENDING/NOT RUN/UNKNOWN/NOT APPLICABLE rows) |
| 03 | app-tests | Run the application test suite (dotnet test harness) |
| 04 | automation-tests | Run the release-automation self-test harness (174 tests) |
| 05 | prepare | Prepare release candidate (Prepare-Release.ps1: preflight, test gate, mandatory win-x64 profile) |
| 06 | verify | Verify prepared candidate (Get-ReleaseStatus.ps1 + manifest signature verification) |
| 07 | sign | Production signing - HUMAN-OPERATOR ONLY (Sign-PreparedRelease.ps1; interactive masked password; refuses non-interactive sessions) |
| 08 | stage | Stage signed release over SFTP (Stage-Release.ps1; requires typed STAGE authorization; -IncludeZip switch adds the ZIP) |
| 09 | request-validation | Record a server-validation request (local JSON record; manual verification steps printed) |
| 10 | request-rehearsal | Request deployment rehearsal (Stage-Release.ps1 -Rehearse; requires typed DRYRUN authorization) |
| 11 | approval | Deployment approval summary (production/proposed version, commit, artifact hashes, signing-receipt cross-check) |
| 12 | verify-published | Verify the published release over HTTPS (Test-ProductionRelease.ps1, read-only). Resolves the intended target version itself; in strict mode production must equal the intended version (an older or unexpected baseline cannot count as success) |
| 13 | github-info | GitHub release readiness (read-only: proposed tag/title, asset inventory, collision checks) |
| 14 | guided | Guided 20-stage release workflow with safe resume |
| 15 | history | Show the structured release history (last 30 lines) |
| 16 | open-dir | Open the candidate/workspace folder in Explorer |
| 17 | validation-status | Server validation status via the PROTECTED results area (read-only retrieval; identity correlation; bounded polling). Disabled by default: with the integration gate off, NO remote connection is made and legacy behaviour is preserved |
| 18 | rehearsal-status | Same read-only retrieval for the DEPLOY-DRYRUN operation. Operations never cross-authorize: a rehearsal result can never satisfy a validation query and vice versa |
| 19 | reconcile | Reconcile an interrupted staging operation (HUMAN). Read-only remote inspection first; with the integration gate ENABLED the evidence is evidence-based: the exact protected result for the operation is retrieved and its complete request+artifact identity validated, remote staged finals are checked with bounded download-back SHA-256 comparisons, and the reconciled outcome is Validated/Rehearsed/Failed ONLY from authoritative correlated evidence — otherwise UNKNOWN (never inferred from filenames/sizes). With the gate DISABLED, observations remain INFORMATION ONLY. A typed RECONCILE confirmation quarantines the unresolved journal (moved aside, never deleted) and records a RECONCILED history line (result never "Verified" from a manual quarantine). A missing server result alone never proves a request was never received. Exit codes propagate the authoritative evidence outcome (STEP 69B.1.3): 0 = applicable authoritative verification succeeded, 1 = authoritative failure or confirmed integrity failure (explicit SHA-256 mismatch), 3 = unresolved/unknown/pending external evidence; a COMPLETED journal is a local transfer record only and can therefore never exit 0 |
| 20 | operations | Show outstanding operations (read-only): gate state, journal state, quarantined journals, legacy request records, protected-results availability |
| 21 | enable-server-integration | Enable/disable the server integration gate (HUMAN; typed ENABLE/DISABLE). Disabled is the DEFAULT and fail-closed: an absent, malformed or non-explicit gate file means disabled. Enable only AFTER the server infrastructure in server\linux\INSTALLATION-PLAN.md is installed and reviewed |
| 00 | (exit) | Exit |

Approval gates: actions that affect production require typed confirmation tokens
(SIGN for signing, STAGE for staging, DRYRUN for rehearsal, PUBLISHED for
post-publication verification). Under a non-interactive or redirected-stdin session the
gate refuses with "This action requires an interactive operator session" - nothing is
changed. This is by design: production signing and staging are human decisions.

## 3. Guided workflow (menu 14 / -Action guided)

20 stages, executed in order; the workflow halts at the first failure and saves state to
{workspace}\release-workflow-state.json. Re-running resumes: completed stages are
revalidated, the failed stage is re-executed.

FAIL-CLOSED BEHAVIOUR (STEP 69A.1 + 69A.2):

- External-confirmation stages (15 server-validation, 16 rehearsal-request, 17
  rehearsal-confirm) NEVER record success. A successful SFTP transfer proves transfer
  only; no server-to-client status contract exists yet (Step 69B). These stages record
  a de-duplicated PENDING request, state the integration limitation explicitly and PAUSE
  the workflow with EXIT CODE 3 (halted-pending-external-confirmation). The paused stage
  stays OUT of completedStages, so resume re-enters the same unresolved stage safely; an
  upload or trigger is never automatically repeated because an external result is pending.
- A missing candidate or missing signature can never let verify-candidate / verify-signed
  pass: the diagnostic status tool reports PENDING with exit 0 by design, and the guided
  stages add their own fail-closed existence checks.
- Resume never blindly trusts the saved state. Recorded identities (pending version,
  source commit, authenticated production baseline, EXE / manifest / signature / ZIP
  SHA-256) are revalidated against current reality; any drift invalidates the affected
  stage AND every downstream stage - including previously recorded human authorizations -
  cutting the completed list at the EARLIEST invalidated stage. Corrupt or version-mismatched
  state is quarantined/restarted rather than trusted.
- Resume hardening (STEP 69A.2): identity fields recorded in an EARLIER session survive
  every state rebuild on a structurally valid resume of the same target version (a fresh
  start or version-mismatch restart never trusts prior state); an EVIDENCE MAP makes each
  identity-bearing stage (production-baseline, build, verify-candidate, sign,
  verify-signed, stage) require its own identity field in the workflow state - a claimed
  stage without its evidence is invalidated along with everything downstream, so an
  editable completedStages array alone can never establish success; external-confirmation
  stages are stripped from claimed completions on EVERY resume (local state can never
  attest a server outcome); drift of the signing-receipt identity (changed/replaced/
  deleted SIGNING-RECEIPT.txt) invalidates the sign stage onward, and an -IncludeZip
  preference drift invalidates staging-authorize onward.
- Signing is refused inside the Windows PowerShell ISE host (its script pane cannot
  reliably deliver an interactive masked password to the child signing process); the
  refusal is recorded in release-history.jsonl. Use a normal powershell.exe console.
- Exit codes: 0 success, 1 failure, 2 unknown action, 3 halted-pending-external-
  confirmation. Standalone CLI actions return the same meaningful codes.

Stages:

1. repo-version-validate (auto) - csproj/manifest/pending-state consistency (Update-Version -VerifyOnly)
2. production-baseline (auto) - authenticated production manifest over HTTPS
3. readiness (auto) - readiness dashboard
4. build (auto) - dotnet build Release, 0 warnings required
5. app-tests (auto) - application suite
6. automation-tests (auto) - release-automation harness
7. manual-testing (GATE) - owner confirmation
8. prepare-candidate (GATE) - Prepare-Release.ps1
9. verify-candidate (auto) - candidate integrity
10. signing-authorize (GATE) - typed SIGN
11. sign (GATE) - Sign-PreparedRelease.ps1 (HUMAN-OPERATOR ONLY)
12. verify-signed (auto) - signature verification
13. staging-authorize (GATE) - typed STAGE
14. stage (GATE) - Stage-Release.ps1 SFTP upload
15. server-validation (GATE) - owner-confirmed server outcome (stays PENDING otherwise)
16. rehearsal-request (GATE) - typed DRYRUN
17. rehearsal-confirm (GATE) - owner-confirmed rehearsal outcome
18. approval-info (auto) - deployment approval summary
19. published-verification (GATE) - post-publication HTTPS verification
20. github-release (GATE) - read-only GitHub readiness

The workflow NEVER publishes, merges, tags or creates a GitHub Release. Those remain
separate explicit human actions (CLAUDE.md branch protection).

## 4. Structured history

Every significant operation appends one JSON object per line to
{workspace}\release-history.jsonl (default workspace
E:\ABServers\Deployment\DiskAnalyzer\): utc, application, version, operation, result,
detail. Results use the same vocabulary as the status reports (Pending/Failed/Staged/
Verified/...). Secrets are never logged; history is never written inside candidate
directories.

Validation-request records live in {workspace}\validation-requests\
(<version>-<requestId>.json) - see SERVER-INTEGRATION-CONTRACT.md section 1.

## 5. Colors and vocabulary

Green = success, Yellow = warning/pending, Red = failure/blocked, Cyan = headings,
White/Gray = information. Row vocabulary: PASS / FAIL / WARNING / PENDING / NOT RUN /
UNKNOWN / NOT APPLICABLE. Unknown is never reported as success; a missing artifact,
missing signature or unreachable baseline always shows as PENDING/WARNING/UNKNOWN and
never as PASS.

## 6. Safety rules (enforced, not conventional)

- Production signing is HUMAN-OPERATOR ONLY. Manage-Release never handles passwords and
  never runs against a non-interactive session.
- No Windows-side tool ever creates a DEPLOY trigger; production publication is a
  separate explicit server-side human action.
- SFTP success proves transfer only; server validation stays PENDING until
  independently confirmed (SERVER-INTEGRATION-CONTRACT.md, Step 69B). The guided
  workflow pauses (exit code 3) at every stage awaiting external confirmation and never
  converts a pending outcome into success.
- The tool never reports success for an operation it did not verify.
- Post-publication verification is strict: production must equal the intended version;
  an older or unexpected baseline cannot count as success. Read-only diagnostics may
  still report an older baseline as PENDING.
- The v1.2.0 production manifest's checksums authenticate the manifest itself, NOT the
  portable ZIP; ZIP trust is PROPOSED (SERVER-INTEGRATION-CONTRACT.md §3, Step 69B).
  Until then, ZIP verification establishes transport integrity and that the embedded exe
  matches the authenticated standalone executable - nothing more.

## 7. Website automation roadmap (PROPOSED - design only)

Recorded 2026-12-18 (ROADMAP.md and RELEASE-AUTOMATION.md §4a). The production
website is static HTML maintained under the webadmin account (product page
/var/www/abservers.com/tools/disk-analyzer/index.html, public URL
https://abservers.com/tools/disk-analyzer/). Planned phases: 69B.2 (authenticated ZIP
validation + deployment rehearsal), 69B.3 (version-controlled website source +
auto-generated release content on the product page and homepage metadata, rendered
from the SIGNED manifest with a field whitelist), 69B.4 (unified production
publication with website content in rehearsal/backup/verification/rollback), 69C
(end-to-end release integration testing), 70 (official v1.2.1 publication). Every
future release will include a website review step once 69B.3 lands. Standing rules:
previous-version downloads preserved; screenshots never fabricated (owner-provided or
an approved automated capture with a controlled demonstration dataset); local preview
before any publication; unrelated website content protected; no unrestricted
production website access for automation; production publication always requires
explicit human authorization. NO website change is made in any phase before its own
authorization - this roadmap entry is design only.