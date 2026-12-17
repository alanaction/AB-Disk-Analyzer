# UPDATE-SYSTEM.md — AB Disk Analyzer application update system (v1.2.0)

This document describes the update system added in v1.2.0 (user-authorized amendment of
the original "no auto-update" requirement — see PROJECT_SPECIFICATION.md Addendum 3):
architecture, security model, the manifest format, the download/install/rollback flow,
and its limitations. Key management is documented separately in
SIGNING-KEY-MANAGEMENT.md; the release workflow is in RELEASE-PROCEDURE.md; the
release-management toolchain is in RELEASE-AUTOMATION.md and the production topology in
DEPLOYMENT.md.

> **1.1.0 bridge:** version 1.1.0 predates this update system. Machines running 1.1.0
> contain no updater and cannot update themselves — the first 1.2.0 installation must be
> obtained manually (download). From 1.2.0 onward, updates arrive through this system.

## 1. Architecture

All update code lives in `src/ABDiskAnalyzer/Services/Updates/` (no WPF types) plus one
view model and one window:

| File | Responsibility |
|------|----------------|
| `UpdateConfiguration.cs` | App-specific config: endpoints, trusted hosts, download path prefix, limits. Kept separate from the engine so the engine can serve other ABServers utilities. |
| `UpdateVersion.cs` | Strict dot-separated numeric version parsing/comparison (1–8 segments, no leading zeros; missing trailing segments compare as zero, so "1.2" == "1.2.0"). |
| `UpdateManifest.cs` | The `latest.json` contract; field-level validation (identity, version format, sha256, fileSize, trusted HTTPS URLs, changelog cap). |
| `UpdateVerificationService.cs` | RSA-3072 / SHA-256 / RSA-PSS detached-signature verification against the embedded PUBLIC trust key. Fail closed. |
| `UpdateService.cs` | Check orchestration: fetch manifest + signature (HTTPS only, size-capped), verify signature BEFORE trusting any field, validate, compare versions numerically, apply suppression rules. |
| `UpdateDownloadService.cs` | Download to a unique staging directory with free-space check, manual redirect loop (every hop re-validated), announced + streaming size caps, size/SHA verification. |
| `UpdateInstallationService.cs` | Portable self-update: staged exe verified, original backed up, replaced via `File.Replace`, independent helper copy launched. Also implements the helper mode itself (`--ab-update-helper <statePath>`). |
| `UpdateRollbackService.cs` | Startup health audit: confirms a post-update launch, restores the `.abrollback` backup when the new version fails to initialise, blocks rollback loops. |
| `UpdateE2EChannel.cs` | End-to-end UPDATE TEST channel (`--ab-update-e2e <feedDir>`), enabled only in builds embedding a non-empty disposable TEST trust key. Replaces only the HTTP transport with a local feed handler; every cryptographic/verification step is the real production code path. |
| `UpdateSettings.cs` | Thin facade over the existing portable settings (no second persistence mechanism). |
| `UpdateState.cs` | The `ABDiskAnalyzer.update-state.json` state file beside the exe. |
| `UpdateResult.cs` | Outcome + message + diagnostics for every check/install step. |
| `ViewModels/UpdateViewModel.cs`, `Views/UpdateWindow.xaml` | Themed notification / progress dialog (spec §6/§12). |

Composition root: `Infrastructure/AppServices.cs`. The Settings window gained an
**Updates** panel (current version, latest known version, last successful check, startup
toggle, frequency dropdown, Check for updates now, Reset skipped versions, View release
notes); the About window gained a **Check for updates** button.

## 2. Server contract

The application fetches, over HTTPS only:

- `https://abservers.com/updates/disk-analyzer/latest.json` — the manifest (UTF-8, no BOM)
- `https://abservers.com/updates/disk-analyzer/latest.json.sig` — detached Base64
  RSA-PSS signature over the EXACT raw bytes of the manifest file

Manifest fields: `application` (must equal "AB Disk Analyzer"), `version`, `releaseDate`,
`downloadUrl` (must be HTTPS on a trusted host under `/downloads/disk-analyzer/`),
`releaseNotesUrl`, `sha256` (64 hex chars, computed from the actual package — never
hardcoded), `fileSize`, `mandatory` (informational in this release; no mandatory-update
enforcement), `changelog` (plain-text entries, ≤ 200).

The installed version comes from `AppInfo.Version` (the csproj `<Version>`), the single
source of truth. Comparison is numeric per segment: 1.10.0 > 1.9.0. An update is offered
only when the manifest version is strictly newer; downgrades are never applied.

## 3. Security model

- **Signature first.** The RSA-PSS signature is verified over the exact raw manifest bytes
  before any field is parsed or trusted. Unsigned, malformed or invalid manifests are
  rejected; there are no insecure fallbacks of any kind.
- **Embedded trust key only.** The public key is embedded as
  `Resources/UpdateTrust/update-trust-key.xml`. It is now the permanent production
  PUBLIC key (`keyOrigin="prod"`, RSA-3072; see SIGNING-KEY-MANAGEMENT.md). Builds with
  no key material or a test-origin key fail closed. A replacement trust key is never
  fetched from the update endpoint; rotation is an explicit, authenticated, out-of-band
  procedure.
- **HTTPS + host allow-list.** Only `abservers.com` (and its subdomains) are trusted;
  downloads must also live under the product folder path prefix. Redirects are followed
  manually (max 5) and every hop is re-validated against the same rules.
- **Hard limits.** Manifest responses are capped (1 MiB); downloads are capped twice —
  against the announced Content-Length and while streaming (512 MiB default); free space
  of 2× file size + 64 MiB is required before download starts.
- **No identity transmission.** Update checks are anonymous GETs. The application never
  sends computer names, Windows usernames, file paths, scan results, disk information,
  hardware identifiers, unique installation identifiers or usage analytics. No credentials
  or API tokens exist in the code.
- **Metadata is data, never commands.** Nothing supplied by the manifest (changelog,
  URLs, version strings) is ever executed or interpreted; changelog entries are displayed
  as plain text only.
- **Portable, no elevation.** The updater never requires admin rights, never writes to the
  registry, never creates scheduled tasks/services, never stores anything in AppData. All
  state lives beside the portable exe (settings file + update state file + backup).

## 4. Check flow

1. Automatic check after the main window renders (never blocks startup), gated by the
   user's settings (default ON, every 24 hours; frequency options Every launch / 24 h /
   7 d / 30 d). A single in-flight guard prevents simultaneous checks. CLI/headless mode
   never checks.
2. `UpdateService.CheckAsync` fetches manifest + signature, verifies the signature,
   validates fields, compares versions, applies suppression rules:
   - **Skip this version** suppresses exactly that version from automatic notification;
     manual checks always show it.
   - **Remind me later** suppresses the automatic notification for 24 hours.
3. Manual checks (Settings / About) report every outcome explicitly, including
   "you are up to date" and meaningful failure messages. Automatic checks are silent on
   failure; the app remains fully functional offline.
4. Last successful check is recorded (UTC) in the portable settings file.

## 5. Download, install and rollback

1. **Download** (`UpdateDownloadService`): URL trust check → unique staging directory →
   free-space check → manual redirect loop (each hop validated) → size caps → SHA-256 and
   size verification against the authenticated manifest. Progress is reported live
   (bytes, total, speed, ETA) and the operation is cancellable.
2. **Install** (`UpdateInstallationService.PrepareAndInstallAsync`): re-validates the
   staged file (size, SHA-256, reparse points, path containment), requires the manifest to
   carry verifiable provenance (the exact verified raw bytes + signature), writes the
   signed-manifest bundle beside the executable, writes the state file (`Pending`), and
   launches the INDEPENDENT helper — a temporary COPY of the current executable run from a
   fresh `%TEMP%` directory. The executable filename is preserved even if the user renamed
   the file. The updating process then performs the **readiness handshake** (see step 3):
   it stays alive until the helper confirms it verified the parent process, so it never
   exits during the helper's single-file self-extraction.
3. **Helper mode**: the replacement is performed by that temporary copy, relaunched with
   `--ab-update-helper <statePath>`. Running the helper from `%TEMP%` keeps it independent
   of the file being replaced — the replacement can never destroy the helper — and the
   helper stays active until the NEWLY installed application has confirmed its startup
   health. Its trust model never takes paths, hashes or executable names from the writable
   state file as truth:
   - the trust anchor is the EMBEDDED public key: the helper cryptographically re-verifies
     the signed-manifest bundle itself, immediately before installation, and rejects the
     update if the signature does not validate;
   - the executable to be replaced is DERIVED from the kernel-reported parent process image
     path (its file name must equal the configured application exe name); a foreign parent
     is rejected fail-closed (exit code 2 — verified end-to-end by test T44);
   - the **readiness handshake** closes the ordering gap between that guard and the
     updater's exit: the guard can only verify the parent while the parent is ALIVE, but
     the updater must exit before the helper can replace its image, and the helper (a
     compressed single-file exe) needs seconds to self-extract before managed code runs.
     So the helper writes a marker file (`<statePath>.helper-verified`) immediately after
     the guard passes, and the updater waits for that marker (`HelperHandshakeTimeout`,
     default 2 minutes) before exiting. The handshake is fail-safe: if the marker never
     appears, the updater exits anyway, the helper then fails closed on its own guard, and
     the stale state self-heals at the next update attempt;
   - the state file is used ONLY for cross-checking (any disagreement with a trusted source
     is a refusal) and as the rollback audit backstop;
   - the expected version is confirmed twice: the signed manifest version must be strictly
     newer than the pre-update version, and the FileVersion resource of the replaced file
     must equal the signed manifest version (mismatch → rollback).

   The helper then waits for the updating instance to exit, replaces the image via
   `File.Replace` (rename fallback), confirms the version, launches the new application and
   MONITORS its startup health (unexpected termination, failed initialisation and startup
   timeout all trigger an automatic rollback that restores the `.abrollback` backup and
   relaunches the previous version; `RollbackCount >= 2` stops loops). Helper exit codes
   (documented in `UpdateInstallationService.RunHelperMode`): 0 success; 1 unexpected
   exception; 2 parent-process guard rejected; 3 updating process did not exit in time;
   4 missing/unexpected state; 5 state belongs to a different application; 6 state
   cross-check failed; 7 reparse point; 8 staged file missing; 9 staged size mismatch;
   10 staged SHA-256 mismatch; 11 replacement failed (backup restored); 12 bundle failed
   signature verification/validation; 13 version verification failed (rolled back);
   14 rolled back after failed startup health (or loop guard stopped it); 15 rollback or
   relaunch of the previous version failed.
4. **Rollback** (`UpdateRollbackService.AuditStartup`, runs before the main window is
   created): a post-update launch is only treated as healthy once the window has rendered
   and settings loaded (`ConfirmStartupHealth`); process creation alone is not success. If
   a stale `Installed` record is found (the new version never confirmed health), the
   `.abrollback` backup is restored and the previous version relaunched, with a user
   notice. `RollbackCount >= 2` stops automatic rollback loops. The backup is deleted only
   after health is confirmed.
5. **Busy guard**: installing while a scan/export/deletion is running asks the user first;
   "No" waits — the update is never forced during active work.
6. Read-only install directory or network share: installation is refused and the user is
   pointed at the verified manual download (the manifest carries the publisher's URLs).

## 6. Limitations (honest status)

- **Production trust key installed 2026-12-17** (PUBLIC key, `keyOrigin="prod"`,
  RSA-3072; committed as-is). Builds with no key material or a test-origin key still fail
  closed; the production private key is held by the user outside the repository and
  outside the web server — see SIGNING-KEY-MANAGEMENT.md.
- **No mandatory-update enforcement** in this release (`mandatory` is informational).
- **Positive end-to-end self-update** (real exe replacement + restart between two
  separately versioned builds) HAS been performed in full isolation
  (tools\Test-EndToEndUpdate.ps1, 2026-12-16): two separately published disposable
  builds (99.0.0 / 99.0.1), a disposable TEST trust key (never a production key), and a
  local feed replacing only the HTTP transport — every cryptographic step is the real
  production code path. Scenarios A–D all passed (successful update + settings
  preservation, invalid-signature rejection, modified-download rejection, failed-startup
  auto-rollback). What remains untested by design: the production signing key and the
  live `abservers.com` endpoint (both require explicit user approval to create).
  Full results in TEST-RESULTS.md.
- Rollback restores by renaming the running image; a power loss mid-replacement is handled
  "as well as the filesystem allows" (the state file + backup survive; the next start
  audits and restores), but no journaling exists.
- The update check transmits nothing beyond the anonymous HTTPS GET itself; the server's
  own access logs will contain the client IP — that is server-side behaviour, not
  application telemetry.

## 7. Reuse in other ABServers utilities

The engine (`UpdateService`, `UpdateVerificationService`, `UpdateDownloadService`,
`UpdateInstallationService`, `UpdateRollbackService`, `UpdateVersion`,
`UpdateManifest.Validate` rules) is UI-independent and app-agnostic; only
`UpdateConfiguration.ForAbDiskAnalyzer()` carries product specifics (name, endpoints,
trusted host, path prefix, exe/state/backup names). A sibling utility reuses the engine by
supplying its own configuration and its own trust key resource. The signing tools in
`tools/` are product-neutral in the same way (`-KeyOrigin`, key files passed as parameters).