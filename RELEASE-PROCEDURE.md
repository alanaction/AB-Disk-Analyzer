# RELEASE-PROCEDURE.md — how to build, sign and publish an update (v1.2.0+)

This document describes the procedure for producing an update that the update system can
install. It deliberately separates steps the DEVELOPER performs (build, sign) from steps
the PUBLISHER performs (upload to the web server, rotate trust). Nothing here runs
automatically — publishing to the live site is always a human decision.

> **Automation note (2026-12-17):** the release-management toolchain (VERSIONING.md /
> RELEASE-AUTOMATION.md / DEPLOYMENT.md) automates the developer-side steps: version
> management (`tools\Update-Version.ps1`), changelog (`tools\Update-Changelog.ps1`),
> candidate preparation with a full test gate (`tools\Prepare-Release.ps1`), status
> reporting (`tools\Get-ReleaseStatus.ps1`) and self-testing (`tools\Test-ReleaseAutomation.ps1`).
> Production signing (`tools\Sign-PreparedRelease.ps1`) and everything after it (staging,
> validation, live publication) remain human-controlled. The steps below describe the
> underlying procedure; the automation tools enforce the same invariants mechanically.

> ⚠️ Until the production signing key exists and its public half is embedded (see
> SIGNING-KEY-MANAGEMENT.md), every application build REJECTS all updates (fail closed).
> Do not attempt a public release before completing the production key setup below.
>
> The production-publish gate enforces this mechanically: `tools\Assert-UpdateTrustKey.ps1`
> runs as an MSBuild target (`BeforeTargets="Publish"`) for every publish that does NOT
> pass `-p:AllowTestUpdateTrust=true`, and FAILS the build while the embedded trust key is
> missing, empty, malformed or test-origin. Only the isolated end-to-end update test
> (§2a) uses that flag, for disposable test builds that are never released.

## 0. Prerequisites

- Git branch: work on `development`; release work merges to `main` only with the user's
  explicit approval (CLAUDE.md branch protection).
- A production RSA-3072 signing key generated with `tools\New-UpdateSigningKey.ps1`
  with `-KeyOrigin prod`, stored OUTSIDE the repository (see
  SIGNING-KEY-MANAGEMENT.md). Never commit a private key.
- Access to the abservers.com web server (for the publisher steps only).

## 1. Prepare the version

1. Bump the version in `src\ABDiskAnalyzer\ABDiskAnalyzer.csproj`
   (`<Version>` — e.g. `1.3.0`) and the assembly/file versions (`1.3.0.0`).
   Keep `src\ABDiskAnalyzer\app.manifest` `assemblyIdentity` in sync (`1.3.0.0`).
2. Update `CHANGELOG.md`, `PROGRESS.md`, `README.md`, `TEST-RESULTS.md` per the
   documentation duty in CLAUDE.md.
3. Build: `dotnet build ABDiskAnalyzer.slnx -c Release` (0 warnings, 0 errors).
4. Run the test suite: `dotnet run --project tests/ABDiskAnalyzer.Tests -c Release`.
   Record REAL results in TEST-RESULTS.md (T08 may fail under an elevated session —
   see TEST-RESULTS.md notes; never claim it passed if it failed).

## 2. Publish the application package

1. `dotnet publish src/ABDiskAnalyzer -c Release -p:PublishProfile=win-x64`
   ALWAYS use the profile (see CLAUDE.md — the manual single-file command produces a
   broken 137 MB exe).
2. The result is `src\ABDiskAnalyzer\bin\Release\net8.0-windows\win-x64\publish\
   ABDiskAnalyzer.exe` (~66 MB, compressed single-file). Rename/copy it into the release
   staging folder for the new version, e.g. `ABDiskAnalyzer-1.3.0.exe` — but keep the
   ORIGINAL exe filename for the file that is served under the download path if the
   server layout expects it (the installer preserves the running exe's filename).

## 2a. Isolated end-to-end update test (disposable keys, no production anything)

Before signing/publishing a real update, validate the ENTIRE update chain with
disposable material:

```powershell
powershell -ExecutionPolicy Bypass -File tools\Test-EndToEndUpdate.ps1
```

The script generates fresh in-memory RSA-3072 keys (random password per run), publishes
two disposable application builds (OLD 99.0.0 / NEW 99.0.1) with
`-p:AllowTestUpdateTrust=true`, and drives real check → download → install → restart →
version-confirm → settings-preservation → rollback → rejection scenarios against a local
feed. It never touches production credentials, the live update server or any existing
release; it snapshots and restores the publish folder. Record the real result in
TEST-RESULTS.md.

## 3. Build and sign the update manifest

All commands run from the repository root, from `tools\`. Private-key passwords are
always entered interactively (prompted); never pass them on a command line or save them.

1. Generate the manifest (checksum and size are computed from the ACTUAL package —
   never hardcode them):

   ```powershell
   powershell -ExecutionPolicy Bypass -File tools\New-UpdateManifest.ps1 `
     -Version 1.3.0 `
     -PackagePath .\release\ABDiskAnalyzer-1.3.0.exe `
     -ChangelogFile .\release\changelog-1.3.0.txt `
     -OutputPath .\release\latest.json
   ```

   (Changelog entries are plain text; the tool caps the count and writes UTF-8 without BOM.)

2. Sign the EXACT bytes of that file (RSA-PSS, SHA-256, detached):

   ```powershell
   powershell -ExecutionPolicy Bypass -File tools\Sign-UpdateManifest.ps1 `
     -ManifestPath .\release\latest.json `
     -PrivateKeyPath <path OUTSIDE the repository>\abservers-update-prod.prk `
     -SignaturePath .\release\latest.json.sig
   ```

3. Verify the signed pair against the trust key BEFORE publishing:

   ```powershell
   powershell -ExecutionPolicy Bypass -File tools\Test-UpdateManifest.ps1 `
     -ManifestPath .\release\latest.json `
     -SignaturePath .\release\latest.json.sig `
     -TrustKeyPath <path>\abservers-update-prod.trust.xml
   ```

   Exit code 0 = pass. Do not publish a pair that has not been verified.

## 4. Publish to the web server (publisher step — manual)

The following paths must be served over HTTPS at abservers.com:

| URL | Content |
|-----|---------|
| `/updates/disk-analyzer/latest.json` | the signed manifest (exact bytes that were signed) |
| `/updates/disk-analyzer/latest.json.sig` | the detached Base64 signature of those exact bytes |
| `/downloads/disk-analyzer/ABDiskAnalyzer-<version>.exe` | the published single-file exe (versioned name — the app's download URL is built from `ReleaseConfiguration.ps1` `DownloadUrlFormat`, which is the authoritative form: `https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-{Version}.exe`; the manifest's `downloadUrl` must match it exactly) |

Notes:
- Serve `latest.json` as UTF-8 WITHOUT BOM; do not re-serialize, pretty-print or
  compress the JSON body after signing — the signature covers the exact bytes.
- The application enforces the download path prefix `/downloads/disk-analyzer/`; a file
  served outside that prefix is rejected.
- Redirects from these paths are possible but every redirect hop must itself be HTTPS on a
  trusted host under the allowed prefix; prefer direct 200 responses.
- The server may log client IPs in its own access logs; the application sends nothing
  beyond the anonymous GET (no telemetry payload of any kind).

## 5. Post-publish verification

1. From a clean machine (or a VM snapshot), run the PREVIOUS released version of the
   application and perform a manual check: Settings → Updates → **Check for updates now**.
   The themed update dialog must appear with the correct version, release date, size and
   changelog.
2. Approve **Update now**; confirm the download progress, replacement, restart and the
   success notification ("AB Disk Analyzer has been successfully updated to version …").
3. Confirm Settings shows the new version and that preferences survived.
4. Confirm the rollback path once (install a build whose startup you then break only in a
   test environment) — see UPDATE-SYSTEM.md §5.

## 6. Rollback of a published release

If a published manifest is bad, replace `/updates/disk-analyzer/latest.json` (+ `.sig`)
with the previous known-good signed pair. Clients that have NOT yet installed the bad
version simply see the older manifest; clients that installed it are protected by the
in-application backup/rollback logic. Never delete a backup a client still relies on.

## 7. What must NOT happen

- No automatic publishing from the build: the Stop-hook sync only pushes the
  `development` branch to the private GitHub repository; it never touches the website.
- No merging to `main`, no GitHub Release, no tag without explicit user approval.
- No private keys in Git, logs, resources, release packages or command history.
- No advertising an unreleased version publicly.