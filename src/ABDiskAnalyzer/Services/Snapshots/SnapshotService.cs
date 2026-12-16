using System.IO;
using System.IO.Compression;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Services.Snapshots;

/// <summary>
/// Portable scan snapshots (.abscan).
/// Format: ASCII magic "ABSNAP1" followed by GZip-compressed UTF-8 JSON of ScanSnapshot.
/// Versioned via ScanSnapshot.FormatVersion for forward compatibility.
/// </summary>
public static class SnapshotService
{
    private static readonly byte[] Magic = "ABSNAP1"u8.ToArray();
    private const int MaxSnapshotFiles = 50_000;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = false,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingDefault
    };

    public static void Save(ScanResult result, string path)
    {
        var snapshot = BuildSnapshot(result);
        var json = JsonSerializer.SerializeToUtf8Bytes(snapshot, JsonOptions);

        using var file = File.Create(path);
        file.Write(Magic);
        using var gzip = new GZipStream(file, CompressionLevel.Optimal, leaveOpen: true);
        gzip.Write(json);
    }

    public static ScanSnapshot Load(string path)
    {
        using var file = File.OpenRead(path);
        var header = new byte[Magic.Length];
        int read = file.Read(header, 0, header.Length);
        if (read != header.Length || !header.AsSpan().SequenceEqual(Magic))
            throw new InvalidDataException("Not a valid AB Disk Analyzer snapshot (.abscan).");

        ScanSnapshot? snapshot = null;
        using (var gzip = new GZipStream(file, CompressionMode.Decompress, leaveOpen: true))
        using (var ms = new MemoryStream())
        {
            gzip.CopyTo(ms);
            snapshot = JsonSerializer.Deserialize<ScanSnapshot>(ms.ToArray(), JsonOptions);
        }
        if (snapshot is null) throw new InvalidDataException("Snapshot could not be deserialized.");
        if (snapshot.FormatVersion > 1)
            throw new NotSupportedException($"Snapshot format version {snapshot.FormatVersion} is newer than this application supports.");
        return snapshot;
    }

    private static ScanSnapshot BuildSnapshot(ScanResult result)
    {
        var snapshot = new ScanSnapshot
        {
            FormatVersion = 1,
            AppVersion = AppInfo.Version,
            CreatedUtc = DateTime.UtcNow,
            RootPath = result.RootPath,
            TotalLogicalSize = result.TotalLogicalSize,
            TotalAllocatedSize = result.TotalAllocatedSize,
            FileCount = result.FileCount,
            FolderCount = result.FolderCount
        };

        // Directory totals: flatten the tree.
        var stack = new Stack<DirectoryNode>();
        stack.Push(result.Root);
        while (stack.Count > 0)
        {
            var node = stack.Pop();
            snapshot.Directories.Add(new SnapshotDirectory
            {
                Path = node.Path,
                LogicalSize = node.LogicalSize,
                AllocatedSize = node.AllocatedSize,
                FileCount = node.FileCount,
                FolderCount = node.FolderCount,
                LastWriteUtc = node.LastWriteUtc
            });
            foreach (var child in node.GetChildrenSnapshot())
                stack.Push(child);
        }

        // Top files by size (bounded).
        snapshot.TopFiles = result.Files
            .OrderByDescending(f => f.LogicalSize)
            .Take(MaxSnapshotFiles)
            .Select(f => new SnapshotFile { Path = f.Path, Size = f.LogicalSize })
            .ToList();

        return snapshot;
    }

    /// <summary>Compares two snapshots by directory path (case-insensitive, Windows semantics).</summary>
    public static List<ComparisonRow> Compare(ScanSnapshot previous, ScanSnapshot current)
    {
        var prevMap = new Dictionary<string, SnapshotDirectory>(StringComparer.OrdinalIgnoreCase);
        foreach (var d in previous.Directories) prevMap[d.Path] = d;

        var rows = new List<ComparisonRow>(current.Directories.Count);
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (var cur in current.Directories)
        {
            seen.Add(cur.Path);
            if (prevMap.TryGetValue(cur.Path, out var prev))
            {
                long delta = cur.LogicalSize - prev.LogicalSize;
                rows.Add(new ComparisonRow
                {
                    Path = cur.Path,
                    PreviousSize = prev.LogicalSize,
                    CurrentSize = cur.LogicalSize,
                    State = delta > 0 ? ComparisonState.Increased
                            : delta < 0 ? ComparisonState.Decreased
                            : ComparisonState.Unchanged
                });
            }
            else
            {
                rows.Add(new ComparisonRow
                {
                    Path = cur.Path,
                    PreviousSize = 0,
                    CurrentSize = cur.LogicalSize,
                    State = ComparisonState.Added
                });
            }
        }

        foreach (var (path, prev) in prevMap)
        {
            if (!seen.Contains(path))
            {
                rows.Add(new ComparisonRow
                {
                    Path = path,
                    PreviousSize = prev.LogicalSize,
                    CurrentSize = 0,
                    State = ComparisonState.Removed
                });
            }
        }

        return rows;
    }
}