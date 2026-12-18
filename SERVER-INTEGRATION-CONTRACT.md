# SERVER-INTEGRATION-CONTRACT.md - proposed contracts for Step 69B

Status: **PROPOSED / NOT IMPLEMENTED.** This document is the Step 69B design record.
Nothing described here has been deployed to abservers.com, and no Windows-side tool in
this phase depends on any of it. Everything marked IMPLEMENTED below already exists and
is tested; everything marked PROPOSED requires an explicit future implementation
request before any server change.

Vocabulary (same as the release manager): PASS / FAIL / WARNING / PENDING / NOT RUN /
UNKNOWN / NOT APPLICABLE. Unknown is never success.

## 1. What exists today (IMPLEMENTED, Windows side only)

- Staging uploads to SFTP /staging/disk-analyzer/ via tools\Stage-Release.ps1:
  unique temp names, remote size verification, download-back SHA-256 verification,
  OpenSSH no-clobber rename to finals, finals re-verified, and a trigger file
  (VALIDATE after successful real staging, DEPLOY-DRYRUN for rehearsal). The tool
  hard-refuses to create a trigger named DEPLOY.
- tools\Manage-Release.ps1 -Action request-validation writes a local
  {workspace}\validation-requests\<version>-<requestId>.json record with fields:
  schemaVersion, requestId, requestedUtc, application, version, exeSha256, zipSha256,
  manifestSha256, status ("PENDING"), note. This is a REQUEST RECORD, not a server
  response - no server status infrastructure exists yet.
- tools\Test-ProductionRelease.ps1 verifies the LIVE production URLs read-only over
  HTTPS (manifest + .sig, RSA-PSS verified against the approved embedded trust key
  before any field is trusted; size caps; never executes downloads).
- SFTP success proves TRANSFER ONLY. No Windows-side tool ever claims that
  server-side validation succeeded.

## 2. PROPOSED: server validation status contract (Step 69B)

Goal: let the Windows side learn the outcome of server-side validation/rehearsal
without ever performing publication.

### 2.1 Trigger files (already produced by Stage-Release.ps1)

- VALIDATE - content: "<manifest SHA-256>  <version>" (two spaces). Created only
  after a successful, fully verified staging run.
- DEPLOY-DRYRUN - rehearsal request. Created only by -Rehearse with finals already
  staged.
- DEPLOY - NEVER created by Windows-side tooling. Publication remains an explicit
  server-side human action.

### 2.2 PROPOSED: status file written by the server

Path: /staging/disk-analyzer/status-<version>.json (UTF-8, no BOM, one JSON object).

    {
      "schemaVersion": 1,
      "requestId": "<echo of the Windows requestId or null>",
      "application": "AB Disk Analyzer",
      "version": "1.2.1",
      "exeSha256": "<lowercase hex>",
      "zipSha256": "<lowercase hex or null>",
      "manifestSha256": "<lowercase hex>",
      "validation": "VALIDATED | FAILED | NOT RUN",
      "rehearsal": "DONE | FAILED | NOT RUN",
      "checkedUtc": "yyyy-MM-ddTHH:mm:ssZ",
      "notes": "<short human-readable outcome>"
    }

Rules:

1. The server WRITES this file; the Windows side only READS it. No Windows tool ever
   writes a status file (fail closed: a status file that does not parse is UNKNOWN).
2. The Windows side compares the file's exeSha256/manifestSha256 against the locally
   staged finals (download-back verification) before trusting any status value. A
   mismatch is FAIL, never a pass.
3. Absent, malformed, stale or foreign status content is reported as UNKNOWN or
   PENDING - never as success.
4. The status file is never a publication trigger. Publication (DEPLOY) stays a
   separate, explicit, server-side human action with its own audit trail.

### 2.3 PROPOSED: polling / retrieval

- Preferred: a read-only HTTPS endpoint on abservers.com (e.g.
  /updates/disk-analyzer/status.json) mirroring the same object, served from the
  staging area. HTTPS-only, same trust model as latest.json.
- Fallback while no endpoint exists: manual SFTP read (sftp <alias> get ...) with the
  same fail-closed parsing. Manage-Release -Action request-validation already prints
  the manual steps.

## 3. PROPOSED: backward-compatible ZIP trust mechanism

Problem (task section 11): the production update manifest (latest.json) authenticates
the standalone EXE only. The ZIP (ABDiskAnalyzer-<v>-win-x64.zip, containing the
unversioned ABDiskAnalyzer.exe) is staged and published but is NOT covered by the
signed manifest, so a ZIP-only consumer currently has no cryptographic anchor.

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
   fields (manifest field validation in Services\Updates must be confirmed to TOLERATE
   additional fields - this is a Step 69B verification item, not assumed). Older
   clients therefore keep working unchanged against a newer manifest.
4. Forward use: a future ZIP-based installer verifies the downloaded ZIP's SHA-256
   against the authenticated manifest field BEFORE running it. Until then, the ZIP is
   distributed but not machine-trusted; documentation must say so.
5. No production manifest contract change happens in Step 69A. The change is applied
   only with explicit user approval, via tools\New-UpdateManifest.ps1, and verified by
   tools\Test-UpdateManifest.ps1.

## 4. PROPOSED: website release-metadata contract (future automatic site updates)

Goal (task section 15): future automation may update the product page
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
5. Nothing in this contract authorizes any website change in Step 69A. The website is
   NOT modified by this phase.

## 5. Implementation status

| Item | Status |
|------|--------|
| Trigger files VALIDATE / DEPLOY-DRYRUN (Windows side) | IMPLEMENTED (Stage-Release.ps1) |
| DEPLOY trigger | NEVER created by Windows tooling (by design) |
| Local validation-request record | IMPLEMENTED (Manage-Release -Action request-validation) |
| Server status file / endpoint (section 2) | PROPOSED - Step 69B |
| ZIP trust fields in latest.json (section 3) | PROPOSED - requires explicit approval |
| Website metadata contract (section 4) | PROPOSED - Step 69B+ |
| Production publication | HUMAN ACTION ONLY, always |