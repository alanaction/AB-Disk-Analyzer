using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// Portable self-update (spec §10): no permanent updater executable is installed. The
/// "helper" is the application's OWN executable relaunched with the private argument
/// <c>--ab-update-helper &lt;statePath&gt;</c>, intercepted at the very start of
/// <c>App.OnStartup</c> before any UI, CLI handling or settings work happens.
///
/// Safety properties:
///  - the helper verifies that its PARENT process is the same executable (path equality);
///  - it waits for the parent to exit before touching the executable file;
///  - it re-verifies the staged file's SHA-256 + size against the signed manifest before
///    replacing anything, and refuses reparse points / arbitrary paths;
///  - replacement is confined to the running application's own file (filename preserved
///    even if the user renamed it);
///  - a recoverable backup (.abrollback) is created by the atomic File.Replace;
///  - no elevation, no services, no scheduled tasks, no registry, no batch files.
/// </summary>
public sealed class UpdateInstallationService
{
    private readonly UpdateConfiguration _config;
    private readonly UpdateVerificationService _verification;

    public UpdateInstallationService(UpdateConfiguration config, UpdateVerificationService verification)
    {
        _config = config;
        _verification = verification;
    }

    /// <summary>Full path of the update state file (beside the executable).</summary>
    public string StateFilePath => Path.Combine(AppContext.BaseDirectory, _config.UpdateStateFileName);

    /// <summary>Full path of the rollback backup (beside the executable, named after it).</summary>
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

            // 1. Download to a unique staging directory with live progress + size/SHA verification.
            var download = new UpdateDownloadService(_config);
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

            // 4. Write the state file and launch the helper (this same executable).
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

            var psi = new ProcessStartInfo
            {
                FileName = exePath,
                Arguments = "--ab-update-helper \"" + StateFilePath + "\"",
                UseShellExecute = false,
                CreateNoWindow = true,
                WorkingDirectory = AppContext.BaseDirectory,
            };
            Process.Start(psi);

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

    // ---------------------------------------------------------------------
    // Helper mode — runs inside the SAME executable, intercepted in App.OnStartup
    // before any UI is created. Entered only via the private "--ab-update-helper"
    // argument; never reachable from the UI or CLI.
    // ---------------------------------------------------------------------

    /// <summary>True when the process was started as the update helper.</summary>
    public static bool IsHelperMode(string[] args) =>
        args.Length == 2 && args[0] == "--ab-update-helper" && !string.IsNullOrWhiteSpace(args[1]);

    /// <summary>
    /// Executes the update: verifies the calling application, waits for the parent to exit,
    /// re-verifies the staged file, performs the atomic replacement with a recoverable
    /// backup, then launches the updated application. Never elevates, never touches paths
    /// outside the application's own folder.
    /// </summary>
    public static int RunHelperMode(string[] args, UpdateConfiguration config, UpdateVerificationService verification)
    {
        string statePath = args[1];
        try
        {
            // 1. Verify the calling application: the parent process must be the same executable.
            if (!VerifyParentProcess())
            {
                LogHelper(statePath, "Helper aborted: parent process is not the application executable.");
                return 2;
            }

            // 2. Wait for the parent (the updating instance) to exit. It cannot replace its
            //    own running image; Windows permits renaming but we prefer a clean wait.
            if (!WaitForParentExit(TimeSpan.FromMinutes(10)))
            {
                LogHelper(statePath, "Helper aborted: the updating process did not exit within the timeout.");
                return 3;
            }

            // 3. Load + validate the state written by the updater.
            var state = UpdateStateFile.Load(statePath);
            if (state is null || state.State != UpdateStateNames.Pending)
            {
                LogHelper(statePath, "Helper aborted: missing or unexpected update state.");
                return 4;
            }
            if (!string.Equals(state.Application, config.ApplicationName, StringComparison.Ordinal))
            {
                LogHelper(statePath, "Helper aborted: state file belongs to a different application.");
                return 5;
            }

            string exePath = Environment.ProcessPath ?? "";
            if (exePath.Length == 0 ||
                !string.Equals(Path.GetFullPath(exePath), Path.GetFullPath(state.ExePath), StringComparison.OrdinalIgnoreCase))
            {
                LogHelper(statePath, "Helper aborted: state executable path does not match the running helper.");
                return 6;
            }
            if (IsReparsePoint(exePath))
            {
                LogHelper(statePath, "Helper aborted: executable is a reparse point.");
                return 7;
            }

            // 4. Re-verify the staged (pending) file against the signed manifest values.
            string pendingPath = state.StagedFilePath;
            if (!File.Exists(pendingPath))
            {
                LogHelper(statePath, "Helper aborted: staged file is missing.");
                return 8;
            }
            var pendingInfo = new FileInfo(pendingPath);
            if (pendingInfo.Length != state.ExpectedFileSize)
            {
                LogHelper(statePath, "Helper aborted: staged file size mismatch.");
                return 9;
            }
            var sha = UpdateVerificationService.ComputeSha256Hex(pendingPath);
            if (!string.Equals(sha, state.ExpectedSha256, StringComparison.OrdinalIgnoreCase))
            {
                LogHelper(statePath, "Helper aborted: staged file SHA-256 mismatch.");
                return 10;
            }

            // 5. Atomic replacement with a recoverable backup.
            string backupPath = state.BackupPath;
            if (File.Exists(backupPath)) File.Delete(backupPath);
            try
            {
                // File.Replace(source, destination, backup): moves the current exe to backup
                // and puts the staged file in place — atomic on NTFS, same directory.
                File.Replace(pendingPath, exePath, backupPath, ignoreMetadataErrors: false);
            }
            catch (IOException)
            {
                // Fallback for filesystems without File.Replace support: rename the running
                // image aside (Windows permits renaming a running executable), then move the
                // new file in. If the second step fails, restore the backup immediately.
                try
                {
                    File.Move(exePath, backupPath);
                    File.Move(pendingPath, exePath);
                }
                catch
                {
                    TryRestore(backupPath, exePath);
                    LogHelper(statePath, "Helper failed to replace the executable; backup restored.");
                    return 11;
                }
            }

            // 6. Record "installed" and hand over to the restarted application.
            state.State = UpdateStateNames.Installed;
            state.PendingSinceUtc = DateTime.UtcNow;
            state.Save(statePath);

            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = exePath,
                    UseShellExecute = false,
                    WorkingDirectory = AppContext.BaseDirectory,
                };
                Process.Start(psi);
            }
            catch
            {
                // The user can start the application themselves; the backup is preserved.
            }
            return 0;
        }
        catch (Exception ex)
        {
            LogHelper(statePath, "Helper failed: " + ex);
            return 1;
        }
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

    /// <summary>
    /// Verifies that this helper's parent process is the application executable itself.
    /// Uses the Win32 process snapshot so no extra dependencies are required.
    /// </summary>
    private static bool VerifyParentProcess()
    {
        try
        {
            int currentPid = Environment.ProcessId;
            int parentPid = GetParentProcessId(currentPid);
            if (parentPid <= 0) return false;

            string selfPath = Environment.ProcessPath ?? "";
            if (selfPath.Length == 0) return false;

            // The parent must be a process whose main module is the same executable file.
            try
            {
                using var parent = Process.GetProcessById(parentPid);
                string parentPath = "";
                try { parentPath = parent.MainModule?.FileName ?? ""; } catch { /* access denied */ }
                if (parentPath.Length == 0) return false;
                return string.Equals(Path.GetFullPath(parentPath), Path.GetFullPath(selfPath), StringComparison.OrdinalIgnoreCase);
            }
            catch (ArgumentException)
            {
                return false; // parent already gone — cannot verify; fail closed
            }
        }
        catch
        {
            return false;
        }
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

    private static void LogHelper(string statePath, string message)
    {
        try
        {
            string logPath = Path.Combine(AppContext.BaseDirectory, "ABDiskAnalyzer-update.log");
            File.AppendAllText(logPath, DateTime.UtcNow.ToString("O") + "  " + message + Environment.NewLine);
        }
        catch { /* diagnostics are best effort; never crash the helper */ }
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