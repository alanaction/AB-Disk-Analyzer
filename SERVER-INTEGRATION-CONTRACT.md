# SERVER-INTEGRATION-CONTRACT.md - server integration contracts

Status: the Windows CLIENT side of Step 69B.1 is IMPLEMENTED and regression-tested,
but production integration is **DISABLED BY DEFAULT** and stays disabled until the
server infrastructure described in §2.4 exists and is explicitly enabled by a human
(operator gate, `Manage-Release.ps1 -Action enable-server-integration`). As of Step
69B.2 (2026-12-19) the server-side Python components (request intake, result store,
portable-ZIP verification, protected results processor, deployment rehearsal) are
IMPLEMENTED IN THIS REPOSITORY and regression-tested — but NOTHING has been deployed
to abservers.com, no systemd unit in server\linux\systemd\ is installed, no account
or permission exists on any server, and the integration gate stays DISABLED. Sections
marked PROPOSED require an explicit future implementation request before any server
change.

This document supersedes the earlier Step 69B design that placed a status file in
the staging area (`/staging/disk-analyzer/status-<version>.json`). That design is
**withdrawn**: the staging area is owned by the uploading account (`abdeploy`), so a
status file written there is forgeable by the very account whose operations it would
report on. The protected-results architecture below replaces it.

Vocabulary (same as the release manager): PASS / FAIL / WARNING / PENDING / NOT RUN /
UNKNOWN / NOT APPLICABLE. Unknown is never success.

## 1. What exists today (IMPLEMENTED, Windows side only)

- Staging uploads to SFTP /staging/disk-analyzer/ via tools\Stage-Release.ps1:
  unique temp names, remote size verification, download-back SHA-256 verification,
  OpenSSH no-clobber rename to finals, finals re-verified, and a trigger file
  (VALIDATE after successful real staging, DEPLOY-DRYRUN for rehearsal). The tool
  hard-refuses to create a trigger named DEPLOY.
- **Durable staging-operation journal** ({workspace}\staging-operation.json +
  append-only staging-operations.jsonl): the intent is recorded BEFORE any externally
  visible operation. States: INTENT -> UPLOADS_DONE -> FINALS_VERIFIED ->
  REQUEST_SENT -> TRIGGER_CREATED -> COMPLETED (forward-only). An unresolved journal
  BLOCKS staging before any remote connection; an INTENT journal is cleared only when
  a read-only remote probe POSITIVELY shows no externally visible effect (no finals,
  no trigger, no upload temps); any later unresolved state ALWAYS refuses. A missing
  server result alone never proves a request was never received.
- **Correlated request files**: when the integration gate is enabled, Stage-Release.ps1
  additionally commits a request JSON (schema in §2.2) under /staging/disk-analyzer/requests/
  via upload-temp-name -> no-clobber rename -> download-back SHA-256 verification.
  Every request carries a unique 32-lowercase-hex requestId generated before any
  transfer, and binds the exact candidate identity (manifest/signature/exe/zip
  SHA-256 + version + operation). With the gate disabled (the default) the legacy
  trigger flow is unchanged and NO remote connection is made for status purposes.
- **Server status actions** (Manage-Release.ps1): `-Action validation-status`,
  `-Action rehearsal-status` (read-only protected-results retrieval, shape validation,
  identity correlation, bounded polling with -ServerStatusPollSeconds /
  -ServerStatusPollTimeoutSeconds), `-Action reconcile` (human-confirmed quarantine of
  an unresolved or malformed journal), `-Action operations` (outstanding-operations
  view), `-Action enable-server-integration` (interactive ENABLE/DISABLE gate).
- tools\Manage-Release.ps1 -Action request-validation writes a local
  {workspace}\validation-requests\<version>-<requestId>.json record with fields:
  schemaVersion, requestId, requestedUtc, application, version, exeSha256, zipSha256,
  manifestSha256, status ("PENDING"), note. Legacy records carry 12-character request
  IDs and are INFORMATIONAL ONLY - they never establish automated success.
- tools\Test-ProductionRelease.ps1 verifies the LIVE production URLs read-only over
  HTTPS (manifest + .sig, RSA-PSS verified against the approved embedded trust key
  before any field is trusted; size caps; never executes downloads).
- SFTP success proves TRANSFER ONLY. No Windows-side tool ever claims that
  server-side validation succeeded.

## 2. PROTECTED SERVER STATUS ARCHITECTURE (Step 69B.1)

Goal: let the Windows side learn the outcome of server-side validation/rehearsal
without ever performing publication, and make those outcomes unforgeable by the
uploading account.

### 2.1 Trigger files (already produced by Stage-Release.ps1)

- VALIDATE - content: "<manifest SHA-256>  <version>" (two spaces). Created only
  after a successful, fully verified staging run.
- DEPLOY-DRYRUN - rehearsal request. Created only by -Rehearse with finals already
  staged.
- DEPLOY - NEVER created by Windows-side tooling. Publication remains an explicit
  server-side human action.

Legacy triggers remain the compatibility surface: they keep working unchanged while
the integration gate is disabled. Legacy trigger content carries no correlated
identity, so a legacy trigger request can NEVER establish automated success - only a
correlated result (§2.3) matching the exact requested identity can.

### 2.2 PROPOSED: request correlation contract (client -> server)

Transport: one file per request under /staging/disk-analyzer/requests/ (SFTP-visible
path of the protected results area's sibling staging request directory). File names
are unique per request; the client uploads under a unique temp name and renames
no-clobber, then verifies by downloading the committed file back and hashing it.

Schema (schemaVersion 2 — STEP 69B.2.1 bumped the server request/result contract from
1 to 2 so that historical request-only PASS records created under the incomplete Step
69B.2 processor contract can never authorize progression; local tracking records and
the gate file keep their own schemaVersion 1):

    {
      "schemaVersion": 2,
      "requestId": "<32 lowercase hex characters>",
      "operation": "validate | rehearsal",
      "application": "AB Disk Analyzer",
      "version": "<x.y.z>",
      "requestedUtc": "<yyyy-MM-ddTHH:mm:ssZ>",
      "manifestSha256": "<64 lowercase hex>",
      "signatureSha256": "<64 lowercase hex>",
      "exeSha256": "<64 lowercase hex>",
      "zipSha256": "<64 lowercase hex or null>",
      "includeZip": true | false
    }

Rules (enforced client-side by tools\ReleaseConfiguration.ps1
Get-ServerRequestContractErrors and server-side by server\linux\ab_server_contract.py):

1. requestId is a unique, unpredictable 32-lowercase-hex value (server:
   secrets.token_hex(16); client: New-ServerRequestId). It is generated BEFORE any
   transfer and persisted in the journal, so an interrupted run leaves durable proof
   of the exact identity it intended to request.
2. The request binds the exact release candidate: application (-ceq "AB Disk
   Analyzer"), version, and all identity hashes. Any mismatch is refused.
3. Requests are committed atomically (temp name -> no-clobber rename -> download-back
   hash verification) only AFTER all staging artifacts are verified.
4. Duplicate, malformed, stale or conflicting requests are handled by content-based
   classification (server\linux\ab_request_intake.py: ACCEPT / DUPLICATE / CONFLICT /
   MALFORMED / STALE / UNSAFE_NAME). mtimes are never trusted.
5. Staging content is untrusted input: traversal names, symlinks and unexpected
   types are rejected fail-closed. Nothing supplied through staging is ever imported
   or executed.
6. **Rehearsal correlation is independent (IMPLEMENTED client-side, Step
   69B.1.1):** every staging run — validate or rehearsal — mints its OWN 32-hex
   requestId BEFORE any externally visible operation and commits its OWN
   `request-<requestId>.json`; a rehearsal run never reuses, replaces or
   overwrites the correlated request of a preceding validation run, so both
   identities remain separately retrievable for the same candidate. The
   `operation` field is part of the correlated identity and operations never
   cross-authorize (§2.3 rule 3). `-IncludeZip` is preserved end-to-end through
   Manage-Release.ps1 into both request kinds (regression tests SR19/SR20 prove
   distinct request ids, correct includeZip/zipSha256 and one request per run;
   MG9 proves a ZIP the candidate lacks is refused before any remote traffic).

### 2.3 PROPOSED: protected server result contract (server -> client)

Storage: the PROTECTED results area /srv/sftp/abdeploy/results/disk-analyzer/
(SFTP-visible /results/disk-analyzer/), owned by a RESTRICTED identity isolated from
the uploading account (proposed: abresults). Authoritative result files are named
result-<32-hex requestId>.json; anything else is an unexpected child and is ignored
(never processed). Results are NOT forgeable by the staging account: abdeploy can
read approved results but cannot create/replace/modify/rename/delete them or their
parent directories (see the matrix in server\linux\INSTALLATION-PLAN.md §3 and §4
below).

Schema (schemaVersion 2 — STEP 69B.2.1 bump; see §2.2):

    {
      "schemaVersion": 2,
      "requestId": "<32 lowercase hex>",
      "operation": "validate | rehearsal",
      "application": "AB Disk Analyzer",
      "version": "<x.y.z>",
      "result": "PENDING | RUNNING | PASS | FAIL | UNKNOWN",
      "startedUtc": "<yyyy-MM-ddTHH:mm:ssZ>",
      "completedUtc": "<... or null for PENDING/RUNNING>",
      "manifestSha256": "<64 hex>",
      "signatureSha256": "<64 hex>",
      "exeSha256": "<64 hex>",
      "zipSha256": "<64 hex or null>",
      "includeZip": true | false,
      "baselineVersion": "<string>",
      "checks": [ { "name": "...", "status": "...", "detail": "..." } ],
      "errorCode": "<string or null>",
      "message": "<string or null>"
    }

Client-side enforcement (IMPLEMENTED):

1. Every retrieved result is shape-validated (tools\ReleaseConfiguration.ps1
   Get-ServerResultContractErrors) before any field is trusted; malformed and
   oversized (> 64 KiB) files are MALFORMED/UNTRUSTED rows, never success.
2. Correlation requires NINE identity fields to match the local journal exactly
   (requestId, operation, application, version, manifestSha256, signatureSha256,
   exeSha256, zipSha256, includeZip) plus a terminal state. A result that matches
   anything less is reported as NOT authorizing the expected identity; it never does.
3. Operations never cross-authorize: a rehearsal result cannot satisfy a validation
   query and vice versa (the client ignores mismatched-operation results for the
   query and says so).
4. A result from a previous release cannot authorize a new release (version is part
   of the correlated identity).
5. Absent, unreachable, stale, malformed or non-terminal results are PENDING /
   UNKNOWN - never success. Observed upload never becomes server PASS. Interrupted
   operations never silently succeed.
6. Only a fully correlated PASS row establishes the outcome; even then it is reported
   as the server outcome for that exact identity, not as publication.

### 2.4 PROPOSED: permission matrix (not installed)

Full matrix, rationale and installation procedure: server\linux\INSTALLATION-PLAN.md
(§§2-5, 8-9, 12). Summary of the proposed boundaries (staging modes corrected to
the actual production inventory of 2026-12-18; protected-area access uses the
dedicated read-only group `abrelease-read`, never world bits):

| Path | Owner | Mode | abdeploy (upload) | abresults (results writer) | Notes |
|---|---|---|---|---|---|
| /srv/sftp/abdeploy (chroot root) | root:root | 0755 | r-x traverse | r-x traverse | **CONFIRMED root:root 0755** (owner inventory 2026-12-18 — M-2 RESOLVED). Prevents abdeploy deleting/recreating the results tree. |
| /srv/sftp/abdeploy/staging/ and /staging/disk-analyzer | abdeploy:abdeploy | **0750** | rwx | r-x traverse | EXISTING production modes 0750 (owner inventory 2026-12-18 — earlier documents saying 0755 were wrong and are corrected). Uploaded artifacts generally 0640. PRESERVED unchanged — nothing here loosens staging. |
| /srv/sftp/abdeploy/staging/disk-analyzer/requests | abdeploy:abdeploy | **0750** | rw- | r-x traverse | Correlated request files land here; results writer may traverse/read, never write. Created with the restrictive staging convention, never world-readable. |
| /srv/sftp/abdeploy/results/disk-analyzer | abresults:abrelease-read | **2750** | r-x traverse only (via chroot) | rwx | Authoritative results; abdeploy cannot create/replace/modify/rename/delete. Setgid so new children inherit abrelease-read; abdeploy reads ONLY via explicit abrelease-read group membership — never world bits. |
| results files (result-<32hex>.json) | abresults:abrelease-read | **0640** | r-- read (via group) | rw- (atomic replace) | Publication policy applied by ab_result_store.py BEFORE the atomic os.replace (temp files private 0600 while writing); os.chmod sets the mode exactly so a restrictive umask cannot weaken it; permission/ownership errors fail closed. No credential material ever appears in a result. |
| /srv/sftp/abdeploy/results/disk-analyzer/rejected | abresults:abresults | 0700 | --- | rwx | Quarantine of malformed/oversize/unsafe content; private internal records stay restricted to the writer identity. |

Design constraints honoured: root-owned chroot preserved; no sudo; no public HTTP
status endpoint; SSH host-key verification untouched; neither the uploading nor the
results identity gets publication rights; parent-traversal protection is part of the
matrix (a writable parent directory would defeat child permissions, so the chroot
root stays root-owned).

Confirmed 2026-12-18 (owner read-only production assessment): the effective
validation service runs as `User=abdeploy`/`Group=abdeploy` with
`ProtectSystem=strict` and EMPTY `ReadWritePaths`/`ReadOnlyPaths`; its `ExecStart`
is delivered by the drop-in override `10-signed-validation.conf`
(`validate-signed-release.py`); both PathChanged watchers are ACTIVE; the trusted
public key `/opt/abservers/keys/disk-analyzer.xml` is root:root 0644 and the
trusted scripts directory is root:root 0755; staging, website and backups share one
25 GB filesystem (24 GB available). Because `ProtectSystem=strict` makes the
hierarchy read-only for the service, the results-writer unit template defines its
writable paths explicitly (`ReadWritePaths=/srv/sftp/abdeploy/results/disk-analyzer`)
and the restricted identity's staging access is narrowly scoped (traverse + read of
the request directory only; never write). The signed-validation override and the
public trust key are preservation requirements: never replaced by any future
installation, checksum-verified before/after. Production was not modified. See
server\linux\INSTALLATION-PLAN.md §§2-3, 7-8.

### 2.5 Migration strategy (legacy compatibility)

1. Legacy triggers VALIDATE / DEPLOY-DRYRUN keep their exact existing content and
   semantics; the server-side validation/rehearsal scripts continue to be triggered
   by them exactly as today. Nothing in Step 69B.1 changes their format.
2. Legacy 12-character request IDs (local records from -Action request-validation)
   are INFORMATIONAL ONLY. A legacy trigger request without correlated identity can
   never establish automated success; only a correlated result (§2.3) can.
3. The correlated request-file flow is additive: it is OFF by default and writes a
   separate requests/ subdirectory. Removing it leaves the legacy behaviour untouched.
4. No server-side change is required for the Windows tools to keep working with the
   current production server while the gate is disabled.
5. **Server contract schemaVersion 1 → 2 (STEP 69B.2.1):** the server request/result
   contract schema was bumped so that the client and the trusted processor both reject
   any request or result whose `schemaVersion` is not exactly 2. This is the deliberate
   contract-version change that makes historical request-only PASS records (created under
   the incomplete Step 69B.2 processor contract, where a structurally valid request with
   NO artifacts produced an authoritative PASS) impossible to use for progression: a
   schema-1 result is rejected by shape before any field is trusted, and a schema-1
   request is refused by intake. The bump is confined to the server contract; the local
   tracking record, the staging-operation journal and the integration gate file keep
   their own local `schemaVersion: 1` (they are not the server contract and are never
   authoritative on their own). Both sides fail closed: an unexpected schemaVersion is a
   violation, never a fallback.

### 2.6 Client-side enablement (IMPLEMENTED)

- Gate file: {workspace}\server-integration.json ({schemaVersion, enabled,
  enabledUtc, note}). ABSENT, malformed or not-explicitly-true => DISABLED. The gate
  is changed only by the interactive -Action enable-server-integration (typed ENABLE /
  DISABLE); a wrong confirmation leaves the state unchanged (fail closed).
- Disabled state: no remote connection is made for any status action; staging behaves
  exactly as before Step 69B.1 (three finals + legacy trigger).
- Tests SR1-SR18 in tools\Test-ReleaseAutomation.ps1 cover this behaviour, including
  that a disabled gate produces zero stub traffic and a forged local journal can never
  fabricate a server outcome (SR9/JR9).

## 3. Backward-compatible ZIP trust mechanism (IMPLEMENTED IN REPOSITORY TOOLING —
## Step 69B.2; production manifest emission still requires explicit human approval)

Problem (task section 11): the production update manifest (latest.json) authenticates
the standalone EXE only. The ZIP (ABDiskAnalyzer-<v>-win-x64.zip, containing the
unversioned ABDiskAnalyzer.exe) is staged and published but is NOT covered by the
signed manifest, so a ZIP-only consumer currently has no cryptographic anchor.

STATUS (Step 69B.2, 2026-12-19): the mechanism below is IMPLEMENTED AND TESTED IN
THIS REPOSITORY — tools\New-UpdateManifest.ps1 emits the OPTIONAL zipSha256/zipSize
fields from the ACTUAL ZIP bytes, tools\Test-UpdateManifest.ps1 validates them, and
HV1/HV2 (tools\Test-HistoricalUpdaterCompat.ps1) prove against the ACTUAL released
v1.2.0 updater source (historical commit
7085a129382fe567cf5e9c735fa6caa880ba2919) that older clients TOLERATE the additional
fields. Server-side ZIP verification exists as server\linux\ab_zip_verify.py (47/0
checks). NO official production candidate may be prepared during Step 69B.2, and no
production manifest is changed by this task.

Current ZIP contract (IMPLEMENTED, enforced by Prepare-Release.ps1 and the
Stage-Release.ps1 -IncludeZip preflight): the ZIP contains exactly one entry named
ABDiskAnalyzer.exe (UNVERSIONED), byte-identical to the standalone signed exe.

PROPOSED mechanism (backward compatible, no contract break):

1. Add OPTIONAL top-level fields to latest.json: "zipSha256" and "zipSize" (lowercase
   hex / integer), computed by New-UpdateManifest.ps1 from the ACTUAL ZIP bytes.
2. The detached signature (latest.json.sig) covers the ENTIRE manifest bytes, so the
   new fields are authenticated by the EXISTING signature - no new signature, no new
   key, no new trust anchor.
3. Backward compatibility: existing 1.2.0/1.2.1 clients ignore unknown top-level
   fields. This is NO LONGER AN ASSUMPTION: HV1/HV2 (Step 69B.2) prove it against the
   actual released v1.2.0 updater source checked out from the historical commit — the
   historical parser accepts the legacy field set, tolerates the additional ZIP fields
   and unknown members, and still rejects invalid identity. Older clients therefore keep
   working unchanged against a newer manifest.
4. Forward use: a future ZIP-based installer verifies the downloaded ZIP's SHA-256
   against the authenticated manifest field BEFORE running it. Until then, the ZIP is
   distributed but not machine-trusted; documentation must say so.
5. No production manifest contract change happens in Step 69B.1 or in Step 69B.2. The
   change is applied only with explicit user approval, via tools\New-UpdateManifest.ps1,
   and verified by tools\Test-UpdateManifest.ps1. Step 69B.2 adds the generator/validator
   support and the historical-compatibility proof; emitting the fields into an OFFICIAL
   production manifest remains a future, explicitly authorized action.

## 4. PROPOSED: website release-metadata contract (future automatic site updates)

Goal: future automation may update the product page
https://abservers.com/tools/disk-analyzer/ from release metadata. Strict separation of
trusted data from markup; no HTML/JS injection.

PROPOSED contract:

1. Single trusted source: the SIGNED update manifest (latest.json + latest.json.sig)
   served at /updates/disk-analyzer/. The website generator must fetch and verify the
   signature against the approved production trust key BEFORE using any field. An
   unauthenticated manifest is never rendered.
2. Field whitelist: only known fields (version, releaseDate, downloadUrl, size,
   sha256, changelog excerpt) may influence the page. Unknown fields are ignored, not
   rendered.
3. Rendering rules: every value is inserted as TEXT-ESCAPED content (HTML entity
   encoding for the product page; JSON-string escaping for any embedded <script>
   data block). No manifest value is ever concatenated into markup, script, attribute
   or URL without escaping/validation. downloadUrl must match the trusted-host allow
   list (abservers.com) before being rendered as a link.
4. The changelog excerpt rendered on the page must come from the release-notes source
   that Update-Changelog.ps1 validates (no drive paths, no credential-like strings) -
   the same fail-closed validation applies at render time.
5. Nothing in this contract authorizes any website change in Step 69B.1. The website is
   NOT modified by this phase.
6. ROADMAP (recorded 2026-12-18, design only — see ROADMAP.md and
   RELEASE-AUTOMATION.md §4a): this contract is realized in STEP 69B.3 (website
   content management + release automation), which follows STEP 69B.2
   (authenticated ZIP validation + deployment rehearsal) and precedes STEP
   69B.4 (unified production publication, backups and rollback — website content
   included in rehearsal/backup/verification/rollback), STEP 69C (end-to-end
   release integration testing) and STEP 70 (official v1.2.1 publication). A
   PROPOSED version-controlled website source directory in this repository becomes
   the single source of truth for the product page and homepage metadata; generated
   content covers version, release date, EXE URL, ZIP URL, sizes, SHA-256 hashes,
   What's New, release notes, release history, homepage metadata and SEO, rendered
   under the whitelist/escaping rules above. Every future release includes a website
   review step once 69B.3 lands. Standing rules: previous-version downloads are
   preserved; screenshots are NEVER fabricated (owner-provided or an approved
   automated capture with a controlled demonstration dataset); local preview before
   publication; unrelated website content is protected; no unrestricted production
   website access for automation; production publication always requires explicit
   human authorization. No website change is made in any phase before its own
   authorization.

## 5. Implementation status

| Item | Status |
|------|--------|
| Trigger files VALIDATE / DEPLOY-DRYRUN (Windows side) | IMPLEMENTED (Stage-Release.ps1) |
| DEPLOY trigger | NEVER created by Windows tooling (by design) |
| Local validation-request record (legacy 12-char IDs) | IMPLEMENTED - informational only, never automated success |
| Durable staging journal + blocked staging on unresolved state | IMPLEMENTED (Stage-Release.ps1, journal tests JR1-JR17; same-session named mutex prevents concurrent staging bypassing the journal gate) |
| Integration gate, disabled by default | IMPLEMENTED (SR1, SR2, SR15, SR17, SR18) |
| Correlated request-file commit | IMPLEMENTED client-side (validate AND rehearsal each mint their own request; SR19/SR20/MG9); server intake library + tests exist in server\linux\ (ab_request_intake.py; nothing deployed) |
| Evidence-based interrupted-staging reconciliation | IMPLEMENTED (Manage-Release.ps1 `-Action reconcile`: authoritative-result correlation, bounded download-back hash verification of remote finals, UNKNOWN preserved when evidence is unavailable; JR11-JR15. Exit codes propagate the evidence outcome since STEP 69B.1.3: 0 = applicable authoritative verification succeeded, 1 = authoritative/confirmed integrity failure, 3 = unresolved/pending; a COMPLETED journal can therefore never exit 0 on local transfer alone; JR16-JR17) |
| Result store concurrency (serialized mutations, conflicting-identity refusal) | IMPLEMENTED in server\linux\ab_result_store.py (inter-process store lock; CC1-CC6e) |
| Published result file permissions (abresults:abrelease-read 0640, umask-proof) | IMPLEMENTED in ab_result_store.py publication policy; the production deployment of the group/area is PROPOSED - NOT INSTALLED |
| Protected results area + restricted writer identity (section 2.3/2.4) | PROPOSED - NOT INSTALLED (server\linux\INSTALLATION-PLAN.md) |
| `/opt/abservers/scripts/ab-disk-results-process.py` | IMPLEMENTED IN REPOSITORY as server\linux\ab_disk_results_process.py (Step 69B.2; 72/0 checks) — **NOT INSTALLED on any server**. STEP 69B.2.1 ELIMINATED the request-only-PASS defect: the processor now enforces the full lifecycle request → structure → PENDING → RUNNING → actual operation → authoritative-evidence verification → PASS/FAIL/UNKNOWN; a correctly formatted request with no artifacts/artifact-evidence can never produce a PASS, and every missing dependency (validation engine, artifact, evidence source) fails closed. Deployment remains a future human-executed action (INSTALLATION-PLAN.md §9/§12) |
| Trusted artifact validation | IMPLEMENTED IN REPOSITORY as server\linux\ab_trusted_validation.py (Step 69B.2.1) — independent verification: detached signature over the EXACT manifest bytes BEFORE any field is trusted (RSA-3072/PSS-SHA256; `cryptography` backend when importable, else system openssl CLI, else FAIL CLOSED — no hand-rolled RSA), approved application identity, expected version, canonical EXE URL/filename, actual EXE byte size + SHA-256, authenticated ZIP metadata, actual ZIP byte size + SHA-256, portable-ZIP structure via ab_zip_verify, embedded-EXE byte identity, request identity bound to the verified bytes; bounded reads enforced DURING the read, symlinks refused, staged files never executed or imported — not deployed |
| Server contract schemaVersion 1 → 2 | IMPLEMENTED on both sides (STEP 69B.2.1): server\linux\ab_server_contract.py SCHEMA_VERSION=2; Windows client $ReleaseConfig.ServerContractSchemaVersion=2; schema-1 server results/requests are rejected by shape (fail closed), which is what makes historical request-only PASS records unable to authorize progression. Local formats (tracking record, journal, gate) keep schemaVersion 1 |
| End-to-end behavioral regression suite | IMPLEMENTED IN REPOSITORY as server\linux\tests\test_end_to_end_69b21.py (Step 69B.2.1; 149 checks) — exercises the REAL processor entry point with real disposable fixture bytes; proves request-only/missing/invalid/modified/forged/historical-PASS cases all fail closed while an actual valid disposable signed release passes; the verification and rehearsal engines are NOT mocked away in the success paths |
| Server request intake / result store (Python) | Library + tests exist and are regression-tested (server\linux\), nothing deployed |
| Server-side portable-ZIP verification | IMPLEMENTED IN REPOSITORY as server\linux\ab_zip_verify.py (Step 69B.2 section 5; 47/0 checks) — not deployed |
| Deployment rehearsal engine | IMPLEMENTED IN REPOSITORY as server\linux\ab_deployment_rehearsal.py (Step 69B.2 section 8; 142/0 checks) — not deployed. STEP 69B.2.1: the protected processor now invokes the REAL engine; failure-path rollback is exception-safe with bounded streaming copies (256 MB MemoryMax compatible) and bounded retry for transient OS-level file locks (Windows WinError 32/33, POSIX EBUSY/EAGAIN) — a persistent lock still yields an explicit failure, so "a failed rollback never produces PASS" is unchanged |
| Test-only isolated installation | GENERATED, NOT EXECUTED (tools\Install-IsolatedTestHost.ps1, Step 69B.2.1): --plan default, --apply/--verify/--rollback/--cleanup; refuses production Web-Server and 10.0.0.148; ABServers-Release-Test / 10.0.0.149 only; disposable test trust material only. No connection to either Linux server has been made |
| ZIP trust fields in latest.json (section 3) | IMPLEMENTED IN REPOSITORY TOOLING (optional fields; HV1/HV2 prove historical-client tolerance against the actual released v1.2.0 updater); production manifest emission still requires explicit approval |
| Website metadata contract (section 4) | PROPOSED - Step 69B+ |
| Production publication | HUMAN ACTION ONLY, always |