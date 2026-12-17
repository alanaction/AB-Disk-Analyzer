using System.IO;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// Startup health confirmation + rollback (spec §11). After a portable self-update the
/// state file records "installed"; the restarted application confirms health once its main
/// window has rendered and settings loaded successfully (process creation alone is NOT
/// treated as success). If confirmation never arrives — the new version fails to initialise
/// — the next start detects the stale "installed" record, restores the recoverable backup,
/// relaunches the previous version and notifies the user. Repeated rollback attempts for the
/// same target version are blocked so the application cannot loop.
/// </summary>
public sealed class UpdateRollbackService
{
    private readonly UpdateInstallationService _installation;
    private readonly UpdateConfiguration _config;

    public UpdateRollbackService(UpdateInstallationService installation, UpdateConfiguration config)
    {
        _installation = installation;
        _config = config;
    }

    /// <summary>
    /// The recoverable backup path, DERIVED from the running process image (kernel-provided)
    /// rather than read from the writable state file. The state file's BackupPath field is
    /// kept for diagnostics only and is never trusted for file operations.
    /// </summary>
    private string DerivedBackupPath
    {
        get
        {
            string exePath = Environment.ProcessPath ?? "";
            return exePath.Length == 0 ? "" : exePath + _config.BackupFileSuffix;
        }
    }

    /// <summary>
    /// Runs BEFORE the main window is created. Returns the action the host application must
    /// take: continue normally, or roll back (restore backup, relaunch previous version, exit).
    /// </summary>
    public RollbackDecision AuditStartup()
    {
        try
        {
            var state = UpdateStateFile.Load(_installation.StateFilePath);
            if (state is null) return RollbackDecision.Continue;

            if (state.State == UpdateStateNames.Installed)
            {
                // A previous update was installed but health was never confirmed. If that
                // attempt is older than the confirmation window, treat it as a failed
                // initialisation and restore the previous version.
                var age = DateTime.UtcNow - state.PendingSinceUtc;
                if (age > TimeSpan.FromMinutes(10))
                {
                    if (state.RollbackCount >= 2)
                    {
                        // Prevent repeated attempts: stop auto-restoring, keep diagnostics,
                        // and let the user decide (manual download is always available).
                        return RollbackDecision.ContinueWithWarning(
                            $"Version {state.NewVersion} failed to start repeatedly; automatic rollback has stopped. " +
                            "You can reinstall manually or download a verified copy from the publisher's website.");
                    }

                    bool restored = TryRestoreBackup(state);
                    if (restored)
                    {
                        state.RollbackCount++;
                        state.State = UpdateStateNames.RolledBack;
                        state.LastError = "Startup health confirmation never arrived; backup restored.";
                        state.Save(_installation.StateFilePath);
                        return RollbackDecision.RestoreAndRelaunchPrevious(state.OldVersion);
                    }
                    return RollbackDecision.ContinueWithWarning(
                        "The previous update could not be rolled back automatically. Diagnostics: " + (_installation.StateFilePath));
                }

                // Fresh install: this instance may be the healthy one — confirmation happens
                // after the main window renders (see ConfirmStartupHealth).
                return RollbackDecision.ContinuePostUpdateLaunch(state.NewVersion);
            }

            if (state.State == UpdateStateNames.Pending)
            {
                // The helper never completed (crash, power loss, user cancelled). Clean the
                // stale record; the .pending file (if any) is removed on the next check.
                state.State = UpdateStateNames.RolledBack;
                state.LastError = "Update did not complete; state cleared.";
                state.Save(_installation.StateFilePath);
            }

            return RollbackDecision.Continue;
        }
        catch
        {
            // Rollback auditing must never prevent the application from starting.
            return RollbackDecision.Continue;
        }
    }

    /// <summary>
    /// Called once the main window has rendered and settings loaded without a fatal error:
    /// the running version is healthy, so the backup may be discarded.
    /// </summary>
    public void ConfirmStartupHealth()
    {
        try
        {
            var state = UpdateStateFile.Load(_installation.StateFilePath);
            if (state is null || state.State != UpdateStateNames.Installed) return;

            state.State = UpdateStateNames.Confirmed;
            state.ConfirmedUtc = DateTime.UtcNow;
            state.Save(_installation.StateFilePath);

            // Backup is only removed AFTER health is confirmed (spec §11). The backup path
            // is derived from the running process image — never from the state file.
            try
            {
                string backupPath = DerivedBackupPath;
                if (backupPath.Length > 0 && File.Exists(backupPath)) File.Delete(backupPath);
            }
            catch { /* keep the backup; it is harmless */ }

            // Record the confirmed version so the next update knows the baseline.
            // (The state file stays on disk with state=confirmed for diagnostics.)
        }
        catch
        {
            // Never let health confirmation break startup.
        }
    }

    private bool TryRestoreBackup(UpdateStateFile state)
    {
        try
        {
            string exePath = Environment.ProcessPath ?? "";
            string backupPath = DerivedBackupPath;
            if (exePath.Length == 0 || backupPath.Length == 0) return false;
            if (!File.Exists(backupPath)) return false;

            // The current (broken) process is running from exePath. Windows allows RENAMING a
            // running executable but not overwriting it, so: rename the broken image aside,
            // move the backup into place, then relaunch the restored copy.
            string failedPath = exePath + ".failed";
            try { if (File.Exists(failedPath)) File.Delete(failedPath); } catch { /* best effort */ }
            File.Move(exePath, failedPath);
            try
            {
                File.Move(backupPath, exePath);
            }
            catch
            {
                // Put the broken image back so the application can still exit cleanly.
                try { File.Move(failedPath, exePath); } catch { /* diagnostics recorded in state */ }
                return false;
            }
            return true;
        }
        catch
        {
            return false;
        }
    }
}

/// <summary>What the host application must do after <see cref="UpdateRollbackService.AuditStartup"/>.</summary>
public sealed class RollbackDecision
{
    public RollbackDecisionKind Kind { get; private set; }
    public string Message { get; private set; } = "";
    public string PreviousVersion { get; private set; } = "";

    /// <summary>True when this launch immediately follows an installed update (health unconfirmed).</summary>
    public bool IsPostUpdateLaunch { get; private set; }

    public static RollbackDecision Continue => new() { Kind = RollbackDecisionKind.Continue };

    public static RollbackDecision ContinuePostUpdateLaunch(string newVersion) =>
        new() { Kind = RollbackDecisionKind.Continue, IsPostUpdateLaunch = true, Message = newVersion };

    public static RollbackDecision ContinueWithWarning(string message) =>
        new() { Kind = RollbackDecisionKind.ContinueWithWarning, Message = message };

    public static RollbackDecision RestoreAndRelaunchPrevious(string previousVersion) =>
        new() { Kind = RollbackDecisionKind.RestoreAndRelaunchPrevious, PreviousVersion = previousVersion };
}

public enum RollbackDecisionKind
{
    Continue,
    ContinueWithWarning,
    RestoreAndRelaunchPrevious,
}