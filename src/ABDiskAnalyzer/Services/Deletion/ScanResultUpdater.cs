using System.IO;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Analysis;

namespace ABDiskAnalyzer.Services.Deletion;

/// <summary>
/// What <see cref="ScanResultUpdater.ApplyRemovedFiles"/> actually removed from the
/// live scan result. The orchestrator uses these counts to keep the status bar
/// consistent with the mutated result — no rescan.
/// </summary>
public readonly record struct RemovalSummary(
    long FilesRemoved,
    long FoldersRemoved,
    long LogicalRemoved,
    long AllocatedRemoved);

/// <summary>
/// Applies successful deletions to an in-memory <see cref="ScanResult"/>:
/// removes the deleted files from the shared file list, subtracts their sizes and
/// counts from the containing directory node and every ancestor (recursively),
/// and adjusts the scan totals. Folder deletions (authorized 2026-12-16) additionally
/// detach the deleted folder node from the tree and subtract its whole subtree from
/// every ancestor. This is the "automatic UI refresh" backbone — views bound to these
/// structures recalculate without a rescan.
/// </summary>
public static class ScanResultUpdater
{
    /// <summary>
    /// Removes every successfully deleted file (and folder subtree) from the result
    /// and updates the aggregated directory tree. Called on the UI thread after a
    /// deletion operation completes (the scan engine is idle at that point).
    /// </summary>
    public static RemovalSummary ApplyRemovedFiles(ScanResult result, IReadOnlyList<DeletionItemResult> successes)
    {
        if (result is null || successes.Count == 0) return default;

        // ---- 1. Folder successes: outermost first so a nested selection inside an
        //         already-deleted folder collapses into the outer removal (no
        //         double-subtraction of totals or counts).
        var dirSuccesses = successes.Where(s => s.IsDirectory)
            .OrderBy(s => s.Path.Length)
            .ToList();

        var deletedPrefixes = new List<string>(dirSuccesses.Count); // normalized, trailing '\'
        // Folder successes the updater ACTUALLY applied to the tree, with the subtree
        // totals captured before mutation. Only these may touch the scan totals —
        // refused (scan root) and collapsed (nested selection) entries must not.
        var appliedFolderTotals = new Dictionary<string, (long Logical, long Allocated)>(StringComparer.OrdinalIgnoreCase);
        long foldersRemoved = 0;

        foreach (var s in dirSuccesses)
        {
            string normalized = s.Path.TrimEnd('\\');
            if (IsUnderAnyPrefix(normalized, deletedPrefixes)) continue; // covered by an outer folder removal

            var node = FindNodeForPath(result.Root, normalized);
            if (node is null || node.Parent is null) continue; // not part of the scanned tree (e.g. the scan root itself)

            // Capture the subtree totals BEFORE mutating anything.
            long nodeLogical = node.LogicalSize;
            long nodeAllocated = node.AllocatedSize;
            long nodeFiles = node.FileCount;
            long nodeFolders = node.FolderCount + 1; // the folder itself + its proper descendants

            node.Parent.SubtractAfterFolderRemoval(nodeLogical, nodeAllocated, nodeFiles, nodeFolders);
            node.Parent.RemoveChild(node);

            foldersRemoved += nodeFolders;
            deletedPrefixes.Add(normalized + "\\");
            appliedFolderTotals[normalized] = (nodeLogical, nodeAllocated);
        }

        // ---- 2. Flat file list: drop exact file successes and everything living
        //          under a deleted folder. One pass; the removed count is the truth
        //          for the FilesFound counter.
        var removedFilePaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var s in successes)
            if (!s.IsDirectory) removedFilePaths.Add(s.Path);

        int filesRemovedFromList = result.Files.RemoveAll(f =>
            removedFilePaths.Contains(f.Path) || IsUnderAnyPrefix(f.Path, deletedPrefixes));

        // ---- 3. Scan totals. Folder successes contribute the subtree total the
        //          updater actually removed (captured pre-mutation); refused or
        //          collapsed entries contribute nothing. File successes under a
        //          deleted folder are already covered by that folder's total.
        long logical = 0, allocated = 0;
        foreach (var s in successes)
        {
            if (s.IsDirectory)
            {
                if (appliedFolderTotals.TryGetValue(s.Path.TrimEnd('\\'), out var totals))
                {
                    logical += totals.Logical;
                    allocated += totals.Allocated;
                }
                continue;
            }
            if (IsUnderAnyPrefix(s.Path, deletedPrefixes)) continue;
            logical += s.LogicalSize;
            allocated += s.AllocatedSize;
        }

        result.TotalLogicalSize = Math.Max(0, result.TotalLogicalSize - logical);
        result.TotalAllocatedSize = Math.Max(0, result.TotalAllocatedSize - allocated);
        result.FileCount = Math.Max(0, result.FileCount - filesRemovedFromList);
        result.FolderCount = Math.Max(0, result.FolderCount - foldersRemoved);

        // ---- 4. Subtract from the containing directory node and every ancestor
        //          for the surviving file-level removals only (folder removals were
        //          handled in step 1, while the nodes could still be found in the tree).
        foreach (var s in successes)
        {
            if (s.IsDirectory) continue;
            if (IsUnderAnyPrefix(s.Path, deletedPrefixes)) continue;
            var dir = Path.GetDirectoryName(s.Path);
            if (string.IsNullOrEmpty(dir)) continue;
            var node = FindNodeForPath(result.Root, dir);
            node?.SubtractAfterFileRemoval(s.LogicalSize, s.AllocatedSize, CategoryIndexOf(s.Path));
        }

        return new RemovalSummary(filesRemovedFromList, foldersRemoved, logical, allocated);
    }

    /// <summary>
    /// True when <paramref name="path"/> lies strictly inside one of the deleted-folder
    /// prefixes (case-insensitive, separator-aware: "E:\ab" is NOT under "E:\a\").
    /// </summary>
    private static bool IsUnderAnyPrefix(string path, List<string> prefixes)
    {
        if (prefixes.Count == 0) return false;
        string trimmed = path.TrimEnd('\\');
        foreach (var p in prefixes)
            if (trimmed.Length > p.Length && trimmed.StartsWith(p, StringComparison.OrdinalIgnoreCase))
                return true;
        return false;
    }

    /// <summary>
    /// Walks the tree from the scan root to the node representing <paramref name="dirPath"/>.
    /// Returns null when the path is not part of the scanned tree (should not happen
    /// for files that came from the current result).
    /// </summary>
    public static DirectoryNode? FindNodeForPath(DirectoryNode root, string dirPath)
    {
        if (root is null || string.IsNullOrEmpty(dirPath)) return null;

        string rootPath = root.Path.TrimEnd('\\');
        if (!dirPath.StartsWith(rootPath, StringComparison.OrdinalIgnoreCase)) return null;

        string relative = dirPath.Substring(rootPath.Length).Trim('\\');
        if (relative.Length == 0) return root; // the scan root itself

        var node = root;
        foreach (var segment in relative.Split('\\'))
        {
            if (segment.Length == 0) continue;
            var next = node.FindChild(segment);
            if (next is null) return null;
            node = next;
        }
        return node;
    }

    /// <summary>Returns the FileCategory index (0..11) for a file path, or -1 when unknown.</summary>
    private static int CategoryIndexOf(string path)
    {
        try
        {
            string ext = Path.GetExtension(path);
            if (string.IsNullOrEmpty(ext)) return -1;
            int index = (int)AnalysisService.Categorize(ext.ToLowerInvariant());
            return index is >= 0 and < 12 ? index : -1;
        }
        catch
        {
            return -1;
        }
    }
}