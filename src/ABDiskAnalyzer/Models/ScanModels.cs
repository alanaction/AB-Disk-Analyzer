using System.Collections.Concurrent;
using System.IO;

namespace ABDiskAnalyzer.Models;

/// <summary>A single discovered file. Struct to minimise per-file overhead.</summary>
public struct FileEntry
{
    public string Path;
    public string Extension;      // lower-cased, includes dot (e.g. ".log"); "" when none
    public long LogicalSize;      // reported file size
    public long AllocatedSize;    // actual on-disk allocation (GetCompressedFileSizeW where relevant)
    public DateTime LastWriteUtc;
    public DateTime CreatedUtc;
    public DateTime LastAccessUtc;
    public uint Attributes;
}

/// <summary>A node in the aggregated directory tree.</summary>
public sealed class DirectoryNode
{
    public string Name = "";
    public string Path = "";
    public DirectoryNode? Parent;
    public long LogicalSize;
    public long AllocatedSize;
    public long FileCount;
    public long FolderCount;
    public DateTime LastWriteUtc;          // newest modified file in this branch (local aggregation)
    public DateTime OldestWriteUtc = DateTime.MaxValue; // oldest modified file in this branch
    public DateTime CreatedUtc;             // this directory's own creation time (from find data)
    public bool Enumerated;                // true once this directory has been fully enumerated
    public bool Incomplete;                // true if enumeration was cancelled or errored

    // Aggregation state (only touched by the scan engine, from multiple threads)
    private readonly List<DirectoryNode>? _children;
    private readonly ConcurrentDictionary<string, DirectoryNode>? _childMap;

    public DirectoryNode(string name, string path, DirectoryNode? parent, bool trackChildren)
    {
        Name = name;
        Path = path;
        Parent = parent;
        if (trackChildren)
        {
            _children = new List<DirectoryNode>();
            _childMap = new ConcurrentDictionary<string, DirectoryNode>(StringComparer.OrdinalIgnoreCase);
        }
    }

    public IReadOnlyList<DirectoryNode> Children =>
        _children is null ? Array.Empty<DirectoryNode>() : _children;

    /// <summary>Thread-safe snapshot of the children list (for UI enumeration while scanning).</summary>
    public DirectoryNode[] GetChildrenSnapshot()
    {
        if (_children is null) return Array.Empty<DirectoryNode>();
        lock (_children) { return _children.ToArray(); }
    }

    public bool HasChildren => _children is { Count: > 0 };

    /// <summary>
    /// Thread-safe child registration. The engine owns the canonical node instance
    /// (the same one stored in its path→node lookup), so the visible tree and the
    /// aggregation target must be the same object — registering a copy would leave
    /// tree nodes permanently at zero. Returns true (and appends to the visible
    /// children list) only the first time a child with this name is registered.
    /// </summary>
    public bool TryRegisterChild(DirectoryNode child)
    {
        if (_childMap is null) return false;
        bool added = _childMap.TryAdd(child.Name, child);
        if (added)
        {
            lock (_children!) { _children.Add(child); }
        }
        return added;
    }

    public DirectoryNode? FindChild(string name) =>
        _childMap is not null && _childMap.TryGetValue(name, out var n) ? n : null;

    /// <summary>
    /// Removes a child node from this node's children (folder deletion, v1.1.x).
    /// Returns true when the child was found and removed. Thread-safe with respect
    /// to the children list (same lock as <see cref="TryRegisterChild"/>); callers
    /// must have already detached the child's Parent reference if they keep using it.
    /// </summary>
    public bool RemoveChild(DirectoryNode child)
    {
        if (_children is null || _childMap is null) return false;
        lock (_children)
        {
            bool removed = _children.Remove(child);
            _childMap.TryRemove(child.Name, out _);
            return removed;
        }
    }

    /// <summary>Per-category logical byte totals used for treemap colouring.
    /// Index order matches the FileCategory enum (0..11).</summary>
    public long[] CategoryBytes { get; } = new long[12];

    /// <summary>The dominant file category by logical bytes within this branch.</summary>
    public int DominantCategoryIndex
    {
        get
        {
            int best = 0; long bestVal = -1;
            for (int i = 0; i < CategoryBytes.Length; i++)
                if (CategoryBytes[i] > bestVal) { bestVal = CategoryBytes[i]; best = i; }
            return best;
        }
    }

    /// <summary>Accumulates a finished subdirectory's totals into this node.</summary>
    public void Accumulate(long logical, long allocated, long files, long folders,
                           DateTime newestWrite, DateTime oldestWrite, long[]? categoryBytes = null)
    {
        Interlocked.Add(ref LogicalSize, logical);
        Interlocked.Add(ref AllocatedSize, allocated);
        Interlocked.Add(ref FileCount, files);
        Interlocked.Add(ref FolderCount, folders);
        if (newestWrite > LastWriteUtc) LastWriteUtc = newestWrite;
        if (oldestWrite < OldestWriteUtc) OldestWriteUtc = oldestWrite;
        if (categoryBytes is not null)
        {
            for (int i = 0; i < categoryBytes.Length && i < CategoryBytes.Length; i++)
                if (categoryBytes[i] != 0) Interlocked.Add(ref CategoryBytes[i], categoryBytes[i]);
        }
    }

    /// <summary>
    /// Reverses one file's contribution to this node and every ancestor (v1.1.0
    /// deletion support). Totals are clamped at zero so a stale or cancelled scan
    /// can never produce negative displayed sizes. Folder counts are untouched —
    /// deleting a file does not remove a folder. LastWriteUtc/OldestWriteUtc are
    /// left as-is (a documented limitation: they can become stale after removal).
    /// </summary>
    public void SubtractAfterFileRemoval(long logical, long allocated, int categoryIndex = -1)
    {
        for (var n = this; n is not null; n = n.Parent)
        {
            AddClamped(ref n.LogicalSize, -logical);
            AddClamped(ref n.AllocatedSize, -allocated);
            AddClamped(ref n.FileCount, -1);
            if (categoryIndex is >= 0 and < 12)
                AddClamped(ref n.CategoryBytes[categoryIndex], -logical);
        }
    }

    /// <summary>
    /// Reverses one deleted FOLDER's contribution to every ancestor (folder deletion,
    /// v1.1.x). <paramref name="folders"/> is the number of folder entities that left
    /// the ancestors' subtrees (the deleted folder itself plus its proper descendants).
    /// Folder-count semantics match the scan engine: a node's FolderCount is the number
    /// of proper descendant directories beneath it, so removing a folder removes
    /// (FolderCount + 1) folder entities from each ancestor's count. All totals are
    /// clamped at zero. LastWriteUtc/OldestWriteUtc are left as-is (documented
    /// limitation, same as file removal).
    /// </summary>
    public void SubtractAfterFolderRemoval(long logical, long allocated, long files, long folders)
    {
        for (var n = this; n is not null; n = n.Parent)
        {
            AddClamped(ref n.LogicalSize, -logical);
            AddClamped(ref n.AllocatedSize, -allocated);
            AddClamped(ref n.FileCount, -files);
            AddClamped(ref n.FolderCount, -folders);
        }
    }

    private static void AddClamped(ref long field, long delta)
    {
        long current, next;
        do
        {
            current = field;
            next = Math.Max(0, current + delta);
        } while (Interlocked.CompareExchange(ref field, next, current) != current);
    }
}

/// <summary>Options controlling a scan.</summary>
public sealed class ScanOptions
{
    public string[] RootPaths { get; init; } = Array.Empty<string>();
    public int MaxParallelism { get; init; } = Environment.ProcessorCount;
    public int NetworkParallelism { get; init; } = 4;
    public bool FollowReparsePoints { get; init; }
    public bool IncludeHidden { get; init; } = true;
    public bool IncludeSystem { get; init; } = true;
    public HashSet<string> ExcludedDirectories { get; init; } = new(StringComparer.OrdinalIgnoreCase);
    public HashSet<string> ExcludedExtensions { get; init; } = new(StringComparer.OrdinalIgnoreCase);
    public bool DeduplicateHardLinks { get; init; }
}

/// <summary>One scan error record (capped collection).</summary>
public sealed record ScanError(string Path, string Category, string Message);

/// <summary>Immutable-ish result of a completed (or cancelled) scan.</summary>
public sealed class ScanResult
{
    public string RootPath { get; init; } = "";
    public DateTime StartedUtc { get; set; }
    public DateTime EndedUtc { get; set; }
    public bool Cancelled { get; set; }
    public long TotalLogicalSize { get; set; }
    public long TotalAllocatedSize { get; set; }
    public long FileCount { get; set; }
    public long FolderCount { get; set; }
    public long ErrorCount { get; set; }
    public DirectoryNode Root { get; set; } = new("", "", null, true);
    public List<FileEntry> Files { get; } = new();
    public List<ScanError> Errors { get; } = new();
    public ConcurrentDictionary<string, int> ErrorCategories { get; } = new(StringComparer.OrdinalIgnoreCase);

    public TimeSpan Duration => EndedUtc - StartedUtc;
    public double FilesPerSecond => Duration.TotalSeconds > 0 ? FileCount / Duration.TotalSeconds : 0;
}

/// <summary>Progress snapshot reported by the engine (throttled).</summary>
public sealed record ScanProgress(
    long FilesFound, long FoldersFound, long BytesScanned, long Errors,
    string CurrentPath, double Percent, string Status);