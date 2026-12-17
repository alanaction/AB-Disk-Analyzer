# UPDATE-SYSTEM.md — AB Disk Analyzer application update system (v1.2.0)

This document describes the update system added in v1.2.0 (user-authorized amendment of
the original "no auto-update" requirement — see PROJECT_SPECIFICATION.md Addendum 3):
architecture, security model, the manifest format, the download/install/rollback flow,
and its limitations. Key management is documented separately in
SIGNING-KEY-MANAGEMENT.md; the release workflow is in RELEASE-PROCEDURE.md.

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
| `UpdateInstallationService.cs` | Portable self-update: staged exe verified, original backed up, replaced via `File.Replace`, helper relaunch. Also implements the helper mode itself (`--ab-update-helper <statePath>`). |
| `UpdateRollbackService.cs` | Startup health audit: confirms a post-update launch, restores the `.abrollback` backup when the new version fails to initialise, blocks rollback loops. |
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
  `Resources/UpdateTrust/update-trust-key.xml`. It is currently an intentional EMPTY
  placeholder, so every build fails closed until a real key is embedded (see
  SIGNING-KEY-MANAGEMENT.md). A replacement trust key is never fetched from the update
  endpoint; rotation is an explicit, authenticated, out-of-band procedure.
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
   staged file (size, SHA-256, reparse points, path containment), writes the state file
   (`Pending`), creates the recoverable backup (`<exe>.abrollback` via `File.Replace`
   semantics where supported), replaces the running executable, and relaunches the same
   exe path (the executable filename is preserved even if the user renamed the file).
3. **Helper mode**: the replacement is performed by the SAME executable relaunched with
   `--ab-update-helper <statePath>`. Before doing anything the helper verifies that its
   parent process is the application executable itself (Win32 process snapshot); a foreign
   parent is rejected fail-closed (exit code 2 — verified end-to-end by test T44). The
   helper waits for the updating instance to exit, replaces the image, relaunches the
   application and cleans up. Helper exit codes are documented in
   `UpdateInstallationService.RunHelperMode`.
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

- **No production trust key is embedded yet.** The placeholder is empty, so every current
  build rejects all updates (fail closed). Production signing requires explicit user
  approval — see SIGNING-KEY-MANAGEMENT.md.
- **No mandatory-update enforcement** in this release (`mandatory` is informational).
- **Positive end-to-end self-update** (real exe replacement + restart between two
  separately versioned builds) has not been performed: it requires the production trust
  key and the live update endpoint, neither of which may be created/modified without user
  approval. The negative path (foreign parent rejected, T44) and every verification step
  are covered by the automated suite.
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