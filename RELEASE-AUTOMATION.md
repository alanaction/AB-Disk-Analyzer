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
| `Stage-Release.ps1` | uploads the signed trio (exe, latest.json, latest.json.sig) to `/staging/disk-analyzer/` over SFTP (OpenSSH, host-key verification intact), unique temp names → size verification → no-clobber rename → trigger file. `-Rehearse` uses the DEPLOY-DRYRUN trigger; never creates VALIDATE or DEPLOY without explicit human action | staging transfer only; the server-side validation outcome stays PENDING |
| `Get-ReleaseStatus.ps1` | read-only status report (PASS/FAIL/WARNING/PENDING/NOT APPLICABLE/UNKNOWN); never reports unknown as success; exit 1 iff any FAIL row | yes, on request |
| `Test-ReleaseAutomation.ps1` | §16 self-test harness: 20 tests (V1–V5, C1–C5, P1–P2, SG1–SG2, S1–S4, G1–G2) using fixture repos, disposable in-memory signing keys and a MOCKED sftp stub; production baseline probed read-only over HTTPS | yes, on request |
| `Test-UpdateManifest.ps1` | verifies a manifest+signature pair against a trust key (one implementation of the crypto contract) | yes |
| `Test-EndToEndUpdate.ps1` | isolated end-to-end update suite with disposable keys (99.0.0 → 99.0.1) | yes, on request |
| `Push-ClaudeChanges.ps1` | Stop-hook: pushes ONLY `development` when unpushed commits exist, after verifying remote URL + PRIVATE visibility (fail closed) | via Claude Code Stop hook |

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
   │                    artifacts: ABDiskAnalyzer-<v>.exe, latest.json, latest.json.sig
   │                    (unsigned), ZIP, SHA-256 files under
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
| "Check the release status" | `Get-ReleaseStatus.ps1`; report rows verbatim; unknowns stay UNKNOWN |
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

## 5. Self-test harness (§16)

`Test-ReleaseAutomation.ps1` runs 20 tests, all against FIXTURES — never production:

- **V1–V5** versioning: auto-patch floor retains the pending version; explicit target
  applied consistently (csproj/manifest/pending); downgrade refused; MAJOR gated without
  `-ConfirmMajor`; `-VerifyOnly` leaves bytes unchanged.
- **C1–C5** changelog: pending-section append; duplicate entry refused; credential-like
  entry refused; drive-path entry refused; `-Release` finalisation + duplicate refusal.
- **P1–P2** prepare: version mismatch vs pending state refused before any build;
  malformed version refused.
- **SG1–SG2** signing guards: missing candidate refused before any prompt or key access;
  existing signature never overwritten.
- **S1–S4** staging: unsigned candidate refused before any transfer; full rehearsal
  staging through a MOCKED sftp (DEPLOY-DRYRUN created, DEPLOY never); failed upload
  creates no finals and no trigger; `-WhatIf` performs zero transfers.
- **G1–G2** status: missing candidate reported PENDING (not success); tampered manifest
  reported FAIL with non-zero exit.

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