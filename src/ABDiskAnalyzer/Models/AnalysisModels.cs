namespace ABDiskAnalyzer.Models;

public enum FileCategory
{
    Documents, Images, Videos, Audio, Archives, Applications, SystemFiles,
    Databases, VirtualDisks, Logs, Temporary, Other
}

/// <summary>Extension grouping row for the File Types view.</summary>
public sealed class FileTypeRow
{
    public string Extension { get; init; } = "";
    public FileCategory Category { get; init; }
    public long FileCount { get; set; }
    public long TotalSize { get; set; }
    public long TotalAllocated { get; set; }
    public long LargestFileSize { get; set; }
    public string LargestFilePath { get; set; } = "";
    public double PercentOfTotal { get; set; }
}

/// <summary>File age bucket row.</summary>
public sealed class FileAgeRow
{
    public string Label { get; init; } = "";
    public long FileCount { get; set; }
    public long TotalSize { get; set; }
    public double PercentOfTotal { get; set; }
}

/// <summary>A group of byte-identical files (or hard-linked files).</summary>
public sealed class DuplicateGroup
{
    public long FileSize { get; init; }
    public List<string> Paths { get; } = new();
    public bool AllHardLinked { get; set; }
    public long RecoverableBytes => AllHardLinked ? 0 : FileSize * (Paths.Count - 1);
    public int CopyCount => Paths.Count;
    /// <summary>Single-line rendering of the group's paths for grid display.</summary>
    public string PathsText => string.Join("  |  ", Paths);
}

/// <summary>Row in the FSLogix-oriented container report.</summary>
public sealed class FsLogixRow
{
    public string ProfileDirectoryName { get; init; } = "";
    public string ContainerFileName { get; init; } = "";
    public long ContainerSize { get; set; }
    public long AllocatedSize { get; set; }
    public DateTime LastWriteUtc { get; set; }
    public string FullPath { get; init; } = "";
    public bool AgeThresholdExceeded { get; set; }
}

/// <summary>One row of a snapshot comparison.</summary>
public sealed class ComparisonRow
{
    public string Path { get; init; } = "";
    public long PreviousSize { get; init; }
    public long CurrentSize { get; init; }
    public long Delta => CurrentSize - PreviousSize;
    public double PercentChange => PreviousSize > 0
        ? (double)Delta / PreviousSize * 100.0
        : (CurrentSize > 0 ? 100.0 : 0.0);
    public ComparisonState State { get; init; }
}

public enum ComparisonState { Unchanged, Increased, Decreased, Added, Removed }

/// <summary>Loaded portable snapshot (.abscan).</summary>
public sealed class ScanSnapshot
{
    public int FormatVersion { get; set; } = 1;
    public string AppVersion { get; set; } = "";
    public DateTime CreatedUtc { get; set; }
    public string RootPath { get; set; } = "";
    public long TotalLogicalSize { get; set; }
    public long TotalAllocatedSize { get; set; }
    public long FileCount { get; set; }
    public long FolderCount { get; set; }
    public List<SnapshotDirectory> Directories { get; set; } = new();
    public List<SnapshotFile> TopFiles { get; set; } = new();
}

public sealed class SnapshotDirectory
{
    public string Path { get; set; } = "";
    public long LogicalSize { get; set; }
    public long AllocatedSize { get; set; }
    public long FileCount { get; set; }
    public long FolderCount { get; set; }
    public DateTime LastWriteUtc { get; set; }
}

public sealed class SnapshotFile
{
    public string Path { get; set; } = "";
    public long Size { get; set; }
}