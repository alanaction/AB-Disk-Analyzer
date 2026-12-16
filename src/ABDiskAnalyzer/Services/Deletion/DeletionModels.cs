namespace ABDiskAnalyzer.Services.Deletion;

/// <summary>What the user asked the shell to do with a file.</summary>
public enum DeletionDisposition
{
    /// <summary>Move to the Windows Recycle Bin (FOF_ALLOWUNDO).</summary>
    RecycleBin,
    /// <summary>Permanent deletion — bypasses the Recycle Bin entirely.</summary>
    Permanent
}

/// <summary>Outcome of a single deletion request (file or folder).</summary>
public enum DeletionStatus
{
    /// <summary>Successfully moved to the Recycle Bin.</summary>
    Recycled,
    /// <summary>Permanently deleted.</summary>
    Deleted,
    /// <summary>Could not be deleted (locked, permission, shell error).</summary>
    Failed,
    /// <summary>Not attempted or rejected before deletion (stale, changed, drive/share root, reparse point, cancelled, duplicate-in-request).</summary>
    Skipped
}

/// <summary>Result record for one deletion target (file or folder).</summary>
public sealed class DeletionItemResult
{
    public string Path { get; init; } = "";
    public long LogicalSize { get; init; }
    public long AllocatedSize { get; init; }
    public DeletionStatus Status { get; init; }
    /// <summary>True when the target was a directory (folder deletion, authorized 2026-12-16).
    /// The in-place scan updater uses this to remove the node and decrement parent aggregates.</summary>
    public bool IsDirectory { get; init; }
    /// <summary>Human-readable detail: error message or reason for skipping.</summary>
    public string Detail { get; init; } = "";
}

/// <summary>Aggregated outcome of one deletion operation.</summary>
public sealed class DeletionReport
{
    public List<DeletionItemResult> Items { get; } = new();
    /// <summary>True if the user cancelled the operation part-way (cancel-remaining).</summary>
    public bool Cancelled { get; set; }

    public IEnumerable<DeletionItemResult> Successes =>
        Items.Where(i => i.Status is DeletionStatus.Recycled or DeletionStatus.Deleted);

    public int RecycledCount => Items.Count(i => i.Status == DeletionStatus.Recycled);
    public int DeletedCount => Items.Count(i => i.Status == DeletionStatus.Deleted);
    public int FailedCount => Items.Count(i => i.Status == DeletionStatus.Failed);
    public int SkippedCount => Items.Count(i => i.Status == DeletionStatus.Skipped);

    /// <summary>Combined logical size of files that were actually removed.</summary>
    public long RemovedLogicalSize => Successes.Sum(i => i.LogicalSize);
}

/// <summary>Progress snapshot pushed to the UI while a deletion runs.</summary>
public sealed record DeletionProgressUpdate(int Completed, int Total, string CurrentPath, long BytesProcessed);

/// <summary>Thrown when a deletion is attempted while Read-Only Mode is enabled.
/// Enforced at the service layer so no UI path can bypass it.</summary>
public sealed class ReadOnlyModeException : Exception
{
    public ReadOnlyModeException()
        : base("Read-Only Mode is enabled — file and folder deletion is disabled. " +
               "Enable file management in Settings to delete files or folders.") { }
}