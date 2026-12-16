using System.Collections.Concurrent;
using System.IO;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.Services.Deletion;

/// <summary>
/// UI-independent deletion service (v1.1.0 feature; folder deletion added
/// 2026-12-16 by user authorization for the Directory Explorer tab).
///
/// Safety model (enforced here, not in the views):
///  - Read-Only Mode blocks every deletion at the service layer (ReadOnlyModeException).
///  - Every target is revalidated before deletion: existence, reparse-point
///    rejection, and identity revalidation against the scan-time FileEntry
///    (files: size + modified time; folders: creation time when known).
///    Stale or changed selections are skipped, never deleted.
///  - Drive roots and share roots (\\server\share) are never deleted, even when
///    the user explicitly selects them — only their contents can be removed.
///  - Duplicate deletion requests for the same path are de-duplicated in flight.
///  - Network (UNC / mapped network drive) paths are classified as non-recyclable;
///    the caller must obtain separate explicit authorization for permanent deletion.
///  - Read-only attributes, locks and permission errors are reported gracefully.
///    The service NEVER clears attributes, takes ownership, modifies ACLs,
///    terminates locking processes or elevates.
/// </summary>
public sealed class FileDeletionService
{
    private readonly ConcurrentDictionary<string, byte> _inFlight = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>True when deletion is permitted (Read-Only Mode off).</summary>
    public bool IsDeletionEnabled => !AppServices.Settings.Current.ReadOnlyMode;

    /// <summary>
    /// Classifies a path as residing on a network location (UNC path or a mapped
    /// network drive). The Windows Recycle Bin is not available for UNC paths, so
    /// such files can never be "recycled" — they require separate explicit
    /// authorization for permanent deletion.
    /// </summary>
    public static bool IsNetworkPath(string path)
    {
        if (string.IsNullOrEmpty(path)) return false;
        if (path.StartsWith(@"\\", StringComparison.Ordinal)) return true; // UNC
        try
        {
            var root = Path.GetPathRoot(path);
            if (string.IsNullOrEmpty(root)) return false;
            return new DriveInfo(root).DriveType == DriveType.Network;
        }
        catch
        {
            return false; // unreachable drive etc. — treat as local; the shell will report errors
        }
    }

    /// <summary>
    /// Executes a deletion operation over a batch of files. Runs on the caller's
    /// thread (the orchestrator calls it from a background task). Progress is
    /// reported per file; cancellation stops further processing and marks the
    /// remaining files as skipped.
    /// </summary>
    public DeletionReport Execute(
        IReadOnlyList<FileEntry> files,
        DeletionDisposition disposition,
        IProgress<DeletionProgressUpdate>? progress,
        CancellationToken cancellationToken)
    {
        // Service-layer Read-Only Mode enforcement — no UI path can bypass this.
        if (AppServices.Settings.Current.ReadOnlyMode)
            throw new ReadOnlyModeException();

        var report = new DeletionReport();

        // De-duplicate within the request itself (the same file can be reachable
        // from more than one view); Windows path semantics are case-insensitive.
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var targets = new List<FileEntry>(files.Count);
        foreach (var f in files)
            if (seen.Add(f.Path)) targets.Add(f);

        int total = targets.Count;
        int completed = 0;
        long bytesProcessed = 0;
        bool cancelled = false;

        for (int i = 0; i < total; i++)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                cancelled = true;
                // Mark everything remaining as skipped (cancelled before processing).
                for (int j = i; j < total; j++)
                    report.Items.Add(Skipped(targets[j], "operation cancelled before this file was processed"));
                break;
            }

            var entry = targets[i];
            DeletionItemResult result;
            try
            {
                result = ProcessOne(entry, disposition);
            }
            catch (Exception ex)
            {
                // Never abort the whole batch on one unexpected failure.
                result = Failed(entry, ex.Message);
            }

            report.Items.Add(result);
            completed++;
            if (result.Status is DeletionStatus.Recycled or DeletionStatus.Deleted)
                bytesProcessed += result.LogicalSize;
            progress?.Report(new DeletionProgressUpdate(completed, total, entry.Path, bytesProcessed));
        }

        report.Cancelled = cancelled;
        return report;
    }

    // ---------- per-file processing ----------

    private DeletionItemResult ProcessOne(FileEntry entry, DeletionDisposition disposition)
    {
        // Prevent duplicate deletion requests for the same path while one is running.
        if (!_inFlight.TryAdd(entry.Path, 0))
            return Skipped(entry, "a deletion for this path is already in progress");

        try
        {
            // 1. The target must still exist.
            bool isDirectory = Directory.Exists(entry.Path);
            if (!isDirectory && !File.Exists(entry.Path))
                return Skipped(entry, "path no longer exists (stale selection)");

            // 2. Reject unexpected reparse points (junctions / symlinks) — deleting
            //    through one could destroy data outside the scanned tree.
            FileAttributes attributes;
            try { attributes = File.GetAttributes(entry.Path); }
            catch (Exception ex)
            {
                return Failed(entry, "cannot read file attributes: " + ex.Message);
            }

            if ((attributes & FileAttributes.ReparsePoint) != 0)
                return Skipped(entry, "path is a reparse point — refusing to delete", isDirectory);

            // 3. Network paths cannot be recycled; they need separate permanent-deletion
            //    authorization (handled by the orchestrator, which splits the batch).
            if (disposition == DeletionDisposition.RecycleBin && IsNetworkPath(entry.Path))
                return Skipped(entry, "network path — Recycle Bin is unavailable; permanent deletion requires separate authorization", isDirectory);

            // 4. Identity revalidation: the path must still identify what was selected
            //    in the scan. Stale selections are skipped, never deleted.
            if (isDirectory)
            {
                if (IsDriveOrShareRoot(entry.Path))
                    return Skipped(entry, "drive or share root — refusing to delete; only contents can be removed", isDirectory: true);
                if (!MatchesDirectoryIdentity(entry))
                    return Skipped(entry, "folder changed since the scan — selection is stale and was skipped", isDirectory: true);

                return disposition == DeletionDisposition.Permanent
                    ? DeleteDirectoryPermanent(entry)
                    : DeleteToRecycleBin(entry, isDirectory: true);
            }

            if (!MatchesScanIdentity(entry))
                return Skipped(entry, "file changed since the scan — selection is stale and was skipped");

            // 5. Perform the deletion.
            if (disposition == DeletionDisposition.Permanent)
                return DeletePermanent(entry);

            return DeleteToRecycleBin(entry, isDirectory: false);
        }
        finally
        {
            _inFlight.TryRemove(entry.Path, out _);
        }
    }

    /// <summary>
    /// True when <paramref name="path"/> IS a drive root ("E:\") or a UNC share root
    /// ("\\server\share"). Deleting such a root is refused at the service layer: the
    /// application never wipes an entire volume or share, only folders inside it.
    /// </summary>
    internal static bool IsDriveOrShareRoot(string path)
    {
        try
        {
            string root = Path.GetPathRoot(path) ?? "";
            return path.TrimEnd('\\').Length > 0 &&
                   string.Equals(path.TrimEnd('\\'), root.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// Folder identity check: the folder must still exist (verified by the caller's
    /// Directory.Exists) and, when the scan recorded its creation time, the creation
    /// time must still match within the same 2-second tolerance used for files. A
    /// folder deleted and recreated since the scan has a different creation time, so
    /// it is treated as a stale selection.
    /// </summary>
    private static bool MatchesDirectoryIdentity(FileEntry entry)
    {
        try
        {
            var di = new DirectoryInfo(entry.Path);
            if (!di.Exists) return false;
            if (entry.CreatedUtc != default &&
                Math.Abs((di.CreationTimeUtc - entry.CreatedUtc).TotalSeconds) > 2.0)
                return false;
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static bool MatchesScanIdentity(FileEntry entry)
    {
        try
        {
            var fi = new FileInfo(entry.Path);
            if (!fi.Exists) return false;
            if (fi.Length != entry.LogicalSize) return false;
            // 2-second tolerance absorbs timestamp rounding between the scan and now.
            if (Math.Abs((fi.LastWriteTimeUtc - entry.LastWriteUtc).TotalSeconds) > 2.0) return false;
            return true;
        }
        catch
        {
            return false;
        }
    }

    private DeletionItemResult DeletePermanent(FileEntry entry)
    {
        try
        {
            File.Delete(entry.Path);
        }
        catch (UnauthorizedAccessException)
        {
            return Failed(entry, "access denied — the file is read-only or permissions forbid deletion " +
                                 "(the application never modifies permissions or attributes automatically)", isDirectory: false);
        }
        catch (IOException ex)
        {
            return Failed(entry, "file is locked or in use: " + ex.Message, isDirectory: false);
        }
        catch (Exception ex)
        {
            return Failed(entry, ex.Message, isDirectory: false);
        }

        // Verify the outcome rather than trusting the call.
        return File.Exists(entry.Path)
            ? Failed(entry, "file still exists after the permanent deletion attempt", isDirectory: false)
            : Deleted(entry, isDirectory: false);
    }

    /// <summary>
    /// Permanent folder deletion: recursive removal of the folder and its contents.
    /// Read-only files inside are reported as failures — the service never clears
    /// attributes to force the removal.
    /// </summary>
    private DeletionItemResult DeleteDirectoryPermanent(FileEntry entry)
    {
        try
        {
            Directory.Delete(entry.Path, recursive: true);
        }
        catch (UnauthorizedAccessException)
        {
            return Failed(entry, "access denied — permissions forbid deleting this folder " +
                                 "(the application never modifies permissions or attributes automatically)", isDirectory: true);
        }
        catch (IOException ex)
        {
            return Failed(entry, "folder is locked or in use: " + ex.Message, isDirectory: true);
        }
        catch (Exception ex)
        {
            return Failed(entry, ex.Message, isDirectory: true);
        }

        // Verify the outcome rather than trusting the call.
        return Directory.Exists(entry.Path)
            ? Failed(entry, "folder still exists after the permanent deletion attempt", isDirectory: true)
            : Deleted(entry, isDirectory: true);
    }

    private DeletionItemResult DeleteToRecycleBin(FileEntry entry, bool isDirectory)
    {
        int hr;
        try
        {
            // SHFileOperationW is path-based: it moves files AND folders to the
            // Recycle Bin when FOF_ALLOWUNDO is honoured by the volume.
            hr = DeletionNative.DeletePath(entry.Path, allowUndo: true);
        }
        catch (Exception ex)
        {
            return Failed(entry, ex.Message, isDirectory);
        }

        if (hr != 0)
            return Failed(entry, $"the Recycle Bin operation failed (shell code 0x{hr:X8})", isDirectory);

        // Verify the outcome: if the target is still there the shell did not remove it.
        bool stillThere = isDirectory ? Directory.Exists(entry.Path) : File.Exists(entry.Path);
        return stillThere
            ? Failed(entry, isDirectory
                ? "folder still exists after the Recycle Bin operation"
                : "file still exists after the Recycle Bin operation", isDirectory)
            : Recycled(entry, isDirectory);
    }

    // ---------- result factories ----------

    private static DeletionItemResult Recycled(FileEntry entry, bool isDirectory) =>
        new() { Path = entry.Path, LogicalSize = entry.LogicalSize, AllocatedSize = entry.AllocatedSize, Status = DeletionStatus.Recycled, IsDirectory = isDirectory };

    private static DeletionItemResult Deleted(FileEntry entry, bool isDirectory) =>
        new() { Path = entry.Path, LogicalSize = entry.LogicalSize, AllocatedSize = entry.AllocatedSize, Status = DeletionStatus.Deleted, IsDirectory = isDirectory };

    private static DeletionItemResult Failed(FileEntry entry, string detail, bool isDirectory = false) =>
        new() { Path = entry.Path, LogicalSize = entry.LogicalSize, AllocatedSize = entry.AllocatedSize, Status = DeletionStatus.Failed, IsDirectory = isDirectory, Detail = detail };

    private static DeletionItemResult Skipped(FileEntry entry, string reason, bool isDirectory = false) =>
        new() { Path = entry.Path, LogicalSize = entry.LogicalSize, AllocatedSize = entry.AllocatedSize, Status = DeletionStatus.Skipped, IsDirectory = isDirectory, Detail = reason };
}