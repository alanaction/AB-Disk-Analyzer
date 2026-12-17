using System.Diagnostics;
using System.IO;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// Portable self-update (spec §10): no permanent updater executable is installed. The
/// updater launches an INDEPENDENT helper — a temporary COPY of the current executable
/// run from %TEMP% — with the private argument <c>--ab-update-helper &lt;statePath&gt;</c>.
/// The copy is intercepted at the very start of <c>App.OnStartup</c> before any UI, CLI
/// handling or settings work happens.
///
/// Why a temporary copy: the helper must remain active until the NEWLY INSTALLED
/// application has confirmed its startup health, but the file it replaces is the updater's
/// own executable image. Running the helper from %TEMP% keeps it independent of the file
/// being replaced — the replacement can never destroy the helper itself.
///
/// Readiness handshake: the helper's fail-closed parent-process guard can only verify the
/// updater while the updater is ALIVE, but the updater must exit before the helper can
/// replace its image. To close that ordering gap the helper writes a marker file
/// (&lt;statePath&gt;.helper-verified) immediately after the guard passes, and the updater
/// stays alive until it sees that marker (UpdateConfiguration.HelperHandshakeTimeout,
/// default 2 minutes). The handshake is fail-safe: if the marker never appears the
/// updater exits anyway, the helper then fails closed on its own guard, and the stale
/// state self-heals at the next update attempt.
///
/// Trust model (production-readiness requirement: "never blindly trust paths, hashes or
/// executable names contained in writable update state files"):
///  - the trust anchor is the EMBEDDED public key, not any file on disk. The updater
///    writes the raw signed-manifest bundle (manifest bytes + detached signature) beside
///    the executable; the helper cryptographically re-verifies the signature over those
///    exact bytes itself, immediately before installation, and rejects the update if the
///    signature does not validate against the embedded key;
///  - the executable to be replaced is derived from the kernel-reported PARENT process
///    image path (and its file name must equal the configured application exe name) —
///    never from the state file;
///  - the writable state file is used ONLY for cross-checking (mismatch → refuse) and for
///    the rollback audit backstop; no path, hash or version is ever taken from it as truth;
///  - the expected version is confirmed twice: manifest version &gt; installed version
///    (the helper is a copy of the OLD executable, so its own AppInfo.Version is the
///    pre-update version), and the FileVersion resource of the replaced file must match
///    the signed manifest version.
///
/// Exit codes (RunHelperMode):
///   0  success (update installed; health confirmed, or rolled back and previous relaunched)
///   1  unexpected exception
///   2  parent-process guard rejected the invocation (fail closed)
///   3  the updating process did not exit within the timeout
///   4  missing or unexpected update state
///   5  state file belongs to a different application
///   6  state file cross-check failed (paths do not match the kernel-derived target)
///   7  target executable/directory is a reparse point
///   8  staged (pending) file missing
///   9  staged file size mismatch
///  10  staged file SHA-256 mismatch
///  11  executable replacement failed (backup restored)
///  12  signed-manifest bundle failed signature verification or field validation
///  13  version verification failed (rolled back)
///  14  update rolled back after failed startup health check (or loop guard stopped it)
///  15  rollback or relaunch of the previous version failed
///
/// Never elevates, never takes ownership, never modifies NTFS permissions, never terminates
/// locking processes, no services/scheduled tasks/registry, no command-line deletion.
/// </summary>
public sealed class UpdateInstallationService
{
    private readonly UpdateConfiguration _config;
    private readonly UpdateVerificationService _verification;
    private readonly HttpMessageHandler? _downloadHandler; // test/E2E seam: injected transport

    public UpdateInstallationService(UpdateConfiguration config, UpdateVerificationService verification, HttpMessageHandler? downloadHandler = null)
    {
        _config = config;
        _verification = verification;
        _downloadHandler = downloadHandler;
    }

    /// <summary>Full path of the update state file (beside the executable).</summary>
    public string StateFilePath => Path.Combine(AppContext.BaseDirectory, _config.UpdateStateFileName);

    /// <summary>Full path of the rollback backup (named after the running executable).</summary>
    public string BackupFilePath =>
        Path.Combine(AppContext.BaseDirectory,
            (Path.GetFileName(Environment.ProcessPath ?? _config.ApplicationExeName)) + _config.BackupFileSuffix);

    /// <summary>The path of the executable that will be replaced (this process).</summary>
    public string CurrentExePath => Environment.ProcessPath ?? "";

    /// <summary>True when the application directory is writable (portable self-update possible).</summary>
    public bool ApplicationDirectoryWritable
    {
        get
        {
            try
            {
                var dir = AppContext.BaseDirectory;
                var probe = Path.Combine(dir, ".ab-write-probe-" + Guid.NewGuid().ToString("N"));
                using (File.Create(probe, 1, FileOptions.DeleteOnClose)) { }
                return true;
            }
            catch
            {
                return false;
            }
        }
    }

    /// <summary>
    /// Prepares and installs the update described by the (already signature-verified)
    /// manifest. Returns the outcome; on success the caller should exit the process so the
    /// helper can take over (the helper waits for this process to disappear).
    /// </summary>
    public async Task<UpdateResult> PrepareAndInstallAsync(
        UpdateManifest manifest,
        IProgress<UpdateDownloadProgress>? progress,
        CancellationToken cancellationToken)
    {
        try
        {
            if (!ApplicationDirectoryWritable)
            {
                return UpdateResult.Failure(
                    "The application folder is read-only or on a network share, so the portable self-update cannot replace the executable here. " +
                    "A verified manual download is offered instead — the downloaded file's SHA-256 can be checked against the signed manifest.");
            }

            // 0. Provenance requirement: the helper must be able to re-verify the signature
            //    itself. Without the exact verified raw bytes there is nothing to install.
            if (manifest.RawJsonBytes is null || manifest.RawSignatureBytes is null)
            {
                return UpdateResult.Failure(
                    "The update manifest arrived without verifiable provenance; installation was refused.");
            }

            // 1. Download to a unique staging directory with live progress + size/SHA verification.
            var download = new UpdateDownloadService(_config, _downloadHandler);
            string stagedPath = await download.DownloadAsync(manifest, progress, cancellationToken).ConfigureAwait(false);

            // 2. Re-verify the downloaded file against the authenticated manifest (spec §9).
            var info = new FileInfo(stagedPath);
            if (info.Length != manifest.FileSize)
                throw new UpdateDownloadException($"Staged file size {info.Length} does not match the signed manifest ({manifest.FileSize}).");
            var sha = UpdateVerificationService.ComputeSha256Hex(stagedPath);
            if (!string.Equals(sha, manifest.Sha256, StringComparison.OrdinalIgnoreCase))
                throw new UpdateDownloadException("Staged file SHA-256 does not match the signed manifest.");

            // 3. Move the verified file next to the executable as ".pending" (same volume →
            //    the helper can use atomic File.Replace). Preserve the executable's filename.
            string exePath = CurrentExePath;
            if (exePath.Length == 0 || !File.Exists(exePath))
                throw new InvalidOperationException("Cannot determine the running executable path.");
            if (IsReparsePoint(exePath) || IsReparsePoint(AppContext.BaseDirectory))
                throw new InvalidOperationException("Refusing to update across a reparse point / junction.");

            string pendingPath = exePath + ".pending";
            File.Delete(pendingPath);
            File.Move(stagedPath, pendingPath);
            UpdateDownloadService.TryDeleteDirectory(Path.GetDirectoryName(stagedPath));

            // Final hash check of the file that will actually be swapped in.
            sha = UpdateVerificationService.ComputeSha256Hex(pendingPath);
            if (!string.Equals(sha, manifest.Sha256, StringComparison.OrdinalIgnoreCase))
            {
                File.Delete(pendingPath);
                throw new UpdateDownloadException("Pending file failed final verification.");
            }

            // 4. Write the signed-manifest bundle beside the executable. The helper verifies
            //    the detached signature over these EXACT bytes itself (trust anchored in the
            //    embedded public key — the bundle files are never trusted merely by existing).
            WriteManifestBundle(exePath, manifest);

            // 5. Write the state file (cross-check material + rollback audit backstop) and
            //    launch the INDEPENDENT helper: a temporary copy of the current executable
            //    run from %TEMP%, so the helper survives the replacement of this image.
            var state = new UpdateStateFile
            {
                Application = _config.ApplicationName,
                OldVersion = AppInfo.Version,
                NewVersion = manifest.Version,
                ExpectedSha256 = manifest.Sha256,
                ExpectedFileSize = manifest.FileSize,
                ExePath = exePath,
                StagedFilePath = pendingPath,
                BackupPath = BackupFilePath,
                State = UpdateStateNames.Pending,
                CreatedUtc = DateTime.UtcNow,
                PendingSinceUtc = DateTime.UtcNow,
            };
            state.Save(StateFilePath);

            string helperExe = CreateHelperCopy(exePath);
            var psi = new ProcessStartInfo
            {
                FileName = helperExe,
                Arguments = "--ab-update-helper \"" + StateFilePath + "\"",
                UseShellExecute = false,
                CreateNoWindow = true,
                WorkingDirectory = AppContext.BaseDirectory,
            };
            // Readiness handshake: remove any stale marker, then start the helper. The
            // helper is a copy of this executable and must self-extract the bundled
            // runtime before its fail-closed parent-process guard can run; that guard
            // verifies THIS process via the kernel-reported parent image path and can
            // only do so while this process is alive. Exit immediately after Process.Start
            // would race the extraction: the parent PID would be dead by the time the
            // guard runs, and the (correct) guard would fail closed. So this process
            // stays alive until the helper has confirmed it, or HelperHandshakeTimeout
            // elapses (fail-safe: exit anyway; the helper then fails closed on its own
            // and the stale state self-heals at the next update attempt).
            TryDeleteFile(HelperHandshakeMarkerPath);
            using (Process? helperProcess = Process.Start(psi))
            {
                await WaitForHelperHandshakeAsync(helperProcess).ConfigureAwait(false);
            }

            progress?.Report(new UpdateDownloadProgress { Stage = "Restarting" });
            return new UpdateResult
            {
                Outcome = UpdateOutcome.Installed,
                Manifest = manifest,
                Message = "Update installed. The application will restart to complete the update.",
            };
        }
        catch (OperationCanceledException)
        {
            return UpdateResult.Cancelled("Update cancelled.");
        }
        catch (Exception ex)
        {
            return UpdateResult.Failure("The update could not be installed: " + ex.Message, ex.ToString());
        }
    }

    /// <summary>Writes the raw manifest + signature bundle beside the target executable.</summary>
    private void WriteManifestBundle(string exePath, UpdateManifest manifest)
    {
        string appDir = Path.GetDirectoryName(exePath) ?? AppContext.BaseDirectory;
        string bundlePath = Path.Combine(appDir, _config.UpdateManifestBundleFileName);
        File.WriteAllBytes(bundlePath, manifest.RawJsonBytes!);
        File.WriteAllBytes(bundlePath + ".sig", manifest.RawSignatureBytes!);
    }

    /// <summary>
    /// Creates the independent helper: a copy of the current executable in a fresh
    /// %TEMP% directory. The copy runs with the same embedded trust key and code; it is
    /// NOT the file being replaced, so the replacement can never destroy it.
    /// </summary>
    private static string CreateHelperCopy(string exePath)
    {
        string helperDir = Path.Combine(Path.GetTempPath(), "ABDiskAnalyzer-update-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(helperDir);
        string helperExe = Path.Combine(helperDir, Path.GetFileName(exePath));
        File.Copy(exePath, helperExe);
        return helperExe;
    }

    // ---------------------------------------------------------------------
    // Helper mode — runs inside the temporary COPY of the application
    // executable, intercepted in App.OnStartup before any UI is created.
    // Entered only via the private "--ab-update-helper" argument; never
    // reachable from the UI or CLI.
    // ---------------------------------------------------------------------

    /// <summary>True when the process was started as the update helper.</summary>
    public static bool IsHelperMode(string[] args) =>
        args.Length == 2 && args[0] == "--ab-update-helper" && !string.IsNullOrWhiteSpace(args[1]);

    /// <summary>
    /// Executes the update: verifies the calling application (parent-process guard), waits
    /// for the parent to exit, cryptographically re-verifies the signed-manifest bundle
    /// against the EMBEDDED trust key, cross-checks the writable state file, verifies the
    /// staged file, performs the atomic replacement with a recoverable backup, confirms the
    /// new application's version, monitors startup health, and rolls back automatically when
    /// the new application fails to start. Never elevates.
    /// </summary>
    public static int RunHelperMode(string[] args, UpdateConfiguration config, UpdateVerificationService verification)
    {
        string statePath = args[1];
        string logDir = AppContext.BaseDirectory; // fallback until the target directory is known
        try
        {
            // 1. Parent-process guard: the parent must be the application executable itself.
            //    The target executable path is DERIVED from the kernel-reported parent image
            //    — never taken from the (writable) state file.
            string? targetExe = VerifyParentProcess(config);
            if (targetExe is null)
            {
                LogHelper(logDir, "Helper aborted: parent process is not the application executable.");
                return 2;
            }

            // Readiness handshake (best-effort): the updating process is still alive
            // right now — that is the only moment its kernel-reported identity can be
            // verified. Signal it that the guard passed so it may exit; if the signal is
            // lost (IO error) the updater exits after HelperHandshakeTimeout and this
            // process continues normally, because the guard has already succeeded.
            TryWriteFile(statePath + ".helper-verified", DateTime.UtcNow.ToString("O"));

            string appDir = Path.GetDirectoryName(targetExe) ?? AppContext.BaseDirectory;
            logDir = appDir; // diagnostics now belong beside the UPDATED application

            // 2. Wait for the parent (the updating instance) to exit. It cannot replace its
            //    own running image; Windows permits renaming but we prefer a clean wait.
            if (!WaitForParentExit(TimeSpan.FromMinutes(10)))
            {
                LogHelper(logDir, "Helper aborted: the updating process did not exit within the timeout.");
                return 3;
            }

            // 3. Load the state file — for CROSS-CHECKING ONLY. Every value that matters
            //    (target path, expected hash/size, version) is re-derived from trusted
            //    sources; a state value that disagrees with a trusted source is a refusal.
            var state = UpdateStateFile.Load(statePath);
            if (state is null || state.State != UpdateStateNames.Pending)
            {
                LogHelper(logDir, "Helper aborted: missing or unexpected update state.");
                return 4;
            }
            if (!string.Equals(state.Application, config.ApplicationName, StringComparison.Ordinal))
            {
                LogHelper(logDir, "Helper aborted: state file belongs to a different application.");
                return 5;
            }
            if (!string.Equals(Path.GetFullPath(targetExe), Path.GetFullPath(state.ExePath), StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFullPath(targetExe + ".pending"), Path.GetFullPath(state.StagedFilePath), StringComparison.OrdinalIgnoreCase) ||
                !string.Equals(Path.GetFullPath(targetExe + config.BackupFileSuffix), Path.GetFullPath(state.BackupPath), StringComparison.OrdinalIgnoreCase))
            {
                LogHelper(logDir, "Helper aborted: state file cross-check failed (paths disagree with the kernel-derived target).");
                return 6;
            }
            if (IsReparsePoint(targetExe) || IsReparsePoint(appDir))
            {
                LogHelper(logDir, "Helper aborted: executable or application directory is a reparse point.");
                return 7;
            }

            // 4. Verify the signed-manifest bundle MYSELF against the embedded trust key,
            //    immediately before installation. The trust anchor is the embedded public
            //    key — not the presence or content of any writable file.
            string bundlePath = Path.Combine(appDir, config.UpdateManifestBundleFileName);
            string bundleSigPath = bundlePath + ".sig";
            UpdateManifest trustedManifest;
            try
            {
                if (!File.Exists(bundlePath) || !File.Exists(bundleSigPath))
                    throw new FileNotFoundException("Signed-manifest bundle is missing.");
                var manifestBytes = File.ReadAllBytes(bundlePath);
                var signatureBytes = File.ReadAllBytes(bundleSigPath);
                var status = verification.VerifySignature(manifestBytes, signatureBytes);
                if (status != SignatureVerificationStatus.Valid)
                    throw new InvalidDataException($"Signature verification failed: {status}");
                trustedManifest = UpdateManifest.ParseJson(Encoding.UTF8.GetString(manifestBytes));
                var violations = trustedManifest.Validate(config);
                if (violations.Count > 0)
                    throw new InvalidDataException("Manifest field validation failed: " + violations[0]);
            }
            catch (Exception ex)
            {
                LogHelper(logDir, "Helper aborted: signed-manifest bundle rejected — " + ex.Message);
                return 12;
            }

            // 5. Version checks — the helper is a copy of the OLD executable, so its own
            //    AppInfo.Version is the pre-update version. Never downgrade; the manifest
            //    version must be strictly newer, and the state file must agree.
            if (!UpdateVersion.TryParse(AppInfo.Version, out var installedVersion) ||
                UpdateVersion.Parse(trustedManifest.Version!).CompareTo(installedVersion) <= 0)
            {
                LogHelper(logDir, $"Helper aborted: manifest version '{trustedManifest.Version}' is not newer than installed '{AppInfo.Version}'.");
                return 13;
            }
            if (!string.Equals(trustedManifest.Version, state.NewVersion, StringComparison.Ordinal) ||
                !string.Equals(trustedManifest.Sha256, state.ExpectedSha256, StringComparison.OrdinalIgnoreCase) ||
                trustedManifest.FileSize != state.ExpectedFileSize)
            {
                LogHelper(logDir, "Helper aborted: state file cross-check failed (manifest values disagree with state).");
                return 12;
            }

            // 6. Verify the staged (pending) file against the TRUSTED manifest values.
            string pendingPath = targetExe + ".pending";
            if (!File.Exists(pendingPath))
            {
                LogHelper(logDir, "Helper aborted: staged file is missing.");
                return 8;
            }
            var pendingInfo = new FileInfo(pendingPath);
            if (pendingInfo.Length != trustedManifest.FileSize)
            {
                LogHelper(logDir, "Helper aborted: staged file size mismatch.");
                return 9;
            }
            var sha = UpdateVerificationService.ComputeSha256Hex(pendingPath);
            if (!string.Equals(sha, trustedManifest.Sha256, StringComparison.OrdinalIgnoreCase))
            {
                LogHelper(logDir, "Helper aborted: staged file SHA-256 mismatch.");
                return 10;
            }

            // 7. Atomic replacement with a recoverable backup. The backup path is derived
            //    from the kernel-verified target — never from the state file.
            string backupPath = targetExe + config.BackupFileSuffix;
            if (File.Exists(backupPath)) File.Delete(backupPath);
            try
            {
                // File.Replace(source, destination, backup): moves the current exe to backup
                // and puts the staged file in place — atomic on NTFS, same directory.
                File.Replace(pendingPath, targetExe, backupPath, ignoreMetadataErrors: false);
            }
            catch (IOException)
            {
                // Fallback for filesystems without File.Replace support: rename the running
                // image aside (Windows permits renaming a running executable), then move the
                // new file in. If the second step fails, restore the backup immediately.
                try
                {
                    File.Move(targetExe, backupPath);
                    File.Move(pendingPath, targetExe);
                }
                catch
                {
                    TryRestore(backupPath, targetExe);
                    LogHelper(logDir, "Helper failed to replace the executable; backup restored.");
                    return 11;
                }
            }

            // 8. Confirm the expected application version in the file that is now in place.
            string fileVersion = SafeFileVersion(targetExe);
            if (!UpdateVersion.TryParse(fileVersion, out var replacedVersion) ||
                UpdateVersion.Parse(trustedManifest.Version!).CompareTo(replacedVersion) != 0)
            {
                LogHelper(logDir, $"Helper: replaced executable reports version '{fileVersion}', manifest requires '{trustedManifest.Version}' — rolling back.");
                RollbackAfterFailedUpdate(targetExe, backupPath, statePath, state, config, logDir);
                return 14;
            }

            // 9. Record "installed", launch the new application and monitor its health.
            state.State = UpdateStateNames.Installed;
            state.PendingSinceUtc = DateTime.UtcNow;
            state.Save(statePath);

            Process? launched = null;
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = targetExe,
                    UseShellExecute = false,
                    WorkingDirectory = appDir,
                };
                launched = Process.Start(psi);
            }
            catch
            {
                // The launch attempt failed outright; the health monitor below treats a
                // null/absent process as a failed startup and rolls back.
            }

            return MonitorStartupHealth(launched, statePath, targetExe, backupPath, config, logDir);
        }
        catch (Exception ex)
        {
            LogHelper(logDir, "Helper failed: " + ex);
            return 1;
        }
        finally
        {
            TryDeleteHelperCopy();
        }
    }

    /// <summary>
    /// Waits until the newly installed application confirms its startup health (state =
    /// Confirmed, written by the application itself after first render). Detects
    /// unexpected termination, failed initialization and startup timeout, rolling back
    /// with the loop guard and relaunching the previous version.
    /// </summary>
    private static int MonitorStartupHealth(Process? launched, string statePath, string targetExe, string backupPath, UpdateConfiguration config, string logDir)
    {
        var deadline = DateTime.UtcNow + config.HealthCheckTimeout;
        bool reportedRollback = false;
        bool rollbackFailed = false;
        while (DateTime.UtcNow < deadline)
        {
            Thread.Sleep(250);

            var state = UpdateStateFile.Load(statePath);
            if (state is not null && state.State == UpdateStateNames.Confirmed)
            {
                LogHelper(logDir, "Helper: startup health confirmed by the new application; update complete.");
                return 0;
            }
            if (state is not null && state.State == UpdateStateNames.RolledBack)
            {
                // An external rollback (startup audit) already handled this update.
                LogHelper(logDir, "Helper: update state shows an external rollback; helper stands down.");
                return 0;
            }

            if (launched is null)
            {
                // The new application could not be launched at all.
                LogHelper(logDir, "Helper: the new application could not be launched — rolling back.");
                rollbackFailed = !RollbackAfterFailedUpdate(targetExe, backupPath, statePath, state, config, logDir);
                reportedRollback = true;
                break;
            }

            bool exited;
            try { exited = launched.HasExited; }
            catch { exited = true; } // process handle invalid → treat as terminated
            if (exited)
            {
                // Unexpected termination / failed initialization before health confirmation.
                LogHelper(logDir, "Helper: the new application exited before confirming startup health — rolling back.");
                rollbackFailed = !RollbackAfterFailedUpdate(targetExe, backupPath, statePath, state, config, logDir);
                reportedRollback = true;
                break;
            }
        }

        if (!reportedRollback)
        {
            LogHelper(logDir, "Helper: startup health was not confirmed within the timeout — rolling back.");
            var state = UpdateStateFile.Load(statePath);
            rollbackFailed = !RollbackAfterFailedUpdate(targetExe, backupPath, statePath, state, config, logDir);
        }
        return rollbackFailed ? 15 : 14;
    }

    /// <summary>
    /// Restores the previous executable (the recoverable backup), records the rollback and
    /// relaunches the previous version. The rollback loop guard (RollbackCount &gt;= 2)
    /// stops infinite update/rollback cycles; the startup audit provides the same guard as
    /// a backstop if the helper itself is killed. Returns true when the previous executable
    /// was restored (or the loop guard intentionally stopped the rollback), false when the
    /// restore itself failed — the caller reports that as helper exit code 15.
    /// </summary>
    private static bool RollbackAfterFailedUpdate(string targetExe, string backupPath, string statePath, UpdateStateFile? state, UpdateConfiguration config, string logDir)
    {
        int rollbackCount = state?.RollbackCount ?? 0;
        if (rollbackCount >= 2)
        {
            LogHelper(logDir, "Helper: rollback loop guard reached (RollbackCount >= 2); no further automatic rollback. The application will warn at startup.");
            return true; // intentional suppression, not a failure
        }

        bool restored = false;
        try
        {
            if (File.Exists(backupPath))
            {
                // Move the failed new executable aside, then restore the previous version.
                string failedPath = targetExe + ".failed";
                try { if (File.Exists(failedPath)) File.Delete(failedPath); } catch { /* best effort */ }
                try
                {
                    if (File.Exists(targetExe)) File.Move(targetExe, failedPath);
                    File.Move(backupPath, targetExe);
                    restored = true;
                    LogHelper(logDir, "Helper: previous executable restored from backup.");
                }
                catch
                {
                    TryRestore(backupPath, targetExe);
                    restored = File.Exists(targetExe) && !File.Exists(backupPath);
                }
            }
        }
        catch
        {
            restored = false;
        }

        if (!restored)
        {
            LogHelper(logDir, "Helper: ROLLBACK FAILED — the previous executable could not be restored. Diagnostics preserved beside the application.");
            try
            {
                var failed = state ?? new UpdateStateFile { Application = config.ApplicationName };
                failed.State = UpdateStateNames.RolledBack;
                failed.RollbackCount = rollbackCount + 1;
                failed.LastError = "Automatic rollback failed; previous executable could not be restored.";
                failed.Save(statePath);
            }
            catch { /* state file is best effort here */ }
            return false;
        }

        // Record the rollback and relaunch the previous version.
        try
        {
            var updated = state ?? new UpdateStateFile { Application = config.ApplicationName };
            updated.State = UpdateStateNames.RolledBack;
            updated.RollbackCount = rollbackCount + 1;
            updated.LastError = "New application failed startup health check; rolled back automatically.";
            updated.Save(statePath);
        }
        catch { /* state file is best effort here */ }

        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = targetExe,
                UseShellExecute = false,
                WorkingDirectory = Path.GetDirectoryName(targetExe) ?? AppContext.BaseDirectory,
            };
            Process.Start(psi);
            LogHelper(logDir, "Helper: previous version relaunched.");
        }
        catch
        {
            LogHelper(logDir, "Helper: previous executable restored but could not be relaunched; the user can start it manually.");
        }
        return true;
    }

    private static void TryRestore(string backupPath, string exePath)
    {
        try
        {
            if (File.Exists(backupPath) && !File.Exists(exePath))
                File.Move(backupPath, exePath);
        }
        catch { /* leave diagnostics; the state file records the failure */ }
    }

    private static string SafeFileVersion(string exePath)
    {
        try { return FileVersionInfo.GetVersionInfo(exePath).FileVersion ?? ""; }
        catch { return ""; }
    }

    /// <summary>
    /// Verifies that this helper's parent process is the application executable and returns
    /// the parent's image path (the kernel-derived update target). Fail closed on any doubt.
    /// </summary>
    private static string? VerifyParentProcess(UpdateConfiguration config)
    {
        try
        {
            int currentPid = Environment.ProcessId;
            int parentPid = GetParentProcessId(currentPid);
            if (parentPid <= 0) return null;

            try
            {
                using var parent = Process.GetProcessById(parentPid);
                string parentPath = "";
                try { parentPath = parent.MainModule?.FileName ?? ""; } catch { /* access denied */ }
                if (parentPath.Length == 0) return null;

                // The parent must be a process whose main module file name is the configured
                // application executable. The path is taken from the kernel, never from a file.
                string parentName = Path.GetFileName(parentPath);
                if (!string.Equals(parentName, config.ApplicationExeName, StringComparison.OrdinalIgnoreCase))
                    return null;
                return Path.GetFullPath(parentPath);
            }
            catch (ArgumentException)
            {
                return null; // parent already gone — cannot verify; fail closed
            }
        }
        catch
        {
            return null;
        }
    }

    /// <summary>
    /// Path of the readiness-handshake marker: written by the helper once its
    /// fail-closed parent-process guard has verified the updating process, deleted by
    /// the updating process once it has seen it. Both sides derive the identical path
    /// (the parent passes its state-file path to the helper as args[1]).
    /// </summary>
    private string HelperHandshakeMarkerPath => StateFilePath + ".helper-verified";

    /// <summary>
    /// Blocks until the helper confirms it verified this process as its parent, or
    /// HelperHandshakeTimeout elapses. Fail-safe by design: on timeout this returns
    /// anyway and the caller exits — the helper then fails closed on its own guard and
    /// the stale state self-heals at the next update attempt. Also returns early if the
    /// helper process exits without writing the marker (it failed closed).
    /// </summary>
    private async Task WaitForHelperHandshakeAsync(Process? helperProcess)
    {
        var deadline = DateTime.UtcNow + _config.HelperHandshakeTimeout;
        while (DateTime.UtcNow < deadline)
        {
            if (File.Exists(HelperHandshakeMarkerPath))
            {
                TryDeleteFile(HelperHandshakeMarkerPath);
                return;
            }
            try
            {
                if (helperProcess is { HasExited: true }) return; // helper failed closed; nothing more it can do
            }
            catch { /* handle churn; keep polling the marker until the deadline */ }
            await Task.Delay(200).ConfigureAwait(false);
        }
    }

    private static void TryDeleteFile(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); }
        catch { /* best effort; a stale marker is harmless (deleted before the next attempt) */ }
    }

    private static void TryWriteFile(string path, string content)
    {
        try { File.WriteAllText(path, content); }
        catch { /* best effort; the updater's handshake timeout is the fallback */ }
    }

    private static bool WaitForParentExit(TimeSpan timeout)
    {
        try
        {
            int parentPid = GetParentProcessId(Environment.ProcessId);
            if (parentPid <= 0) return true;
            var deadline = DateTime.UtcNow + timeout;
            while (DateTime.UtcNow < deadline)
            {
                try
                {
                    using var p = Process.GetProcessById(parentPid);
                    p.WaitForExit(500);
                    if (!p.HasExited) continue;
                    return true;
                }
                catch (ArgumentException)
                {
                    return true; // parent no longer exists
                }
            }
            return false;
        }
        catch
        {
            return false;
        }
    }

    private static void LogHelper(string logDir, string message)
    {
        try
        {
            string logPath = Path.Combine(logDir, "ABDiskAnalyzer-update.log");
            File.AppendAllText(logPath, DateTime.UtcNow.ToString("O") + "  " + message + Environment.NewLine);
        }
        catch { /* diagnostics are best effort; never crash the helper */ }
    }

    /// <summary>Best-effort removal of the temporary helper copy and its directory.</summary>
    private static void TryDeleteHelperCopy()
    {
        try
        {
            string self = Environment.ProcessPath ?? "";
            if (self.Length > 0 && File.Exists(self))
            {
                try { File.Delete(self); } catch { /* delete-pending or in use; temp cleanup handles it */ }
            }
            string dir = Path.GetDirectoryName(self) ?? "";
            if (dir.Length > 0 && dir.StartsWith(Path.GetFullPath(Path.GetTempPath()), StringComparison.OrdinalIgnoreCase))
            {
                try { Directory.Delete(dir, recursive: false); } catch { /* best effort */ }
            }
        }
        catch { /* never crash the helper over cleanup */ }
    }

    private static bool IsReparsePoint(string path)
    {
        try
        {
            if (!File.Exists(path) && !Directory.Exists(path)) return false;
            var attr = File.GetAttributes(path);
            return (attr & FileAttributes.ReparsePoint) != 0;
        }
        catch
        {
            return true; // fail closed on attribute errors
        }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool Process32First(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool Process32Next(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    private const uint TH32CS_SNAPPROCESS = 0x00000002;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct PROCESSENTRY32
    {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    private static int GetParentProcessId(int pid)
    {
        IntPtr snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snapshot == IntPtr.Zero || snapshot == new IntPtr(-1)) return -1;
        try
        {
            var entry = new PROCESSENTRY32 { dwSize = (uint)Marshal.SizeOf<PROCESSENTRY32>() };
            if (!Process32First(snapshot, ref entry)) return -1;
            do
            {
                if (entry.th32ProcessID == (uint)pid)
                {
                    CloseHandle(snapshot);
                    return (int)entry.th32ParentProcessID;
                }
            } while (Process32Next(snapshot, ref entry));
            CloseHandle(snapshot);
            return -1;
        }
        catch
        {
            CloseHandle(snapshot);
            return -1;
        }
    }
}