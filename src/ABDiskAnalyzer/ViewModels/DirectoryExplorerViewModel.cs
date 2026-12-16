using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Windows.Data;
using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.ViewModels;

/// <summary>One visible row in the directory explorer grid. Immutable after creation;
/// the collection is rebuilt on expand/collapse/sort/filter.</summary>
public sealed class DirectoryRowVM
{
    public DirectoryNode Node { get; }
    public int Level { get; }

    public DirectoryRowVM(DirectoryNode node, int level)
    {
        Node = node;
        Level = level;
    }

    public double Indent => Level * 16;
    /// <summary>Thickness form of Indent for direct binding to TextBlock.Margin.</summary>
    public System.Windows.Thickness IndentThickness => new(Level * 16, 0, 0, 0);

    public string Name => Node.Name;
    public string FullPath => Node.Path;
    public long LogicalSize => Node.LogicalSize;
    public long AllocatedSize => Node.AllocatedSize;
    public long FileCount => Node.FileCount;
    public long FolderCount => Node.FolderCount;
    public DateTime LastModifiedUtc => Node.LastWriteUtc;
    public DateTime CreatedUtc => Node.CreatedUtc;
    public bool Incomplete => Node.Incomplete;
    public bool HasChildren => Node.HasChildren;

    public double PercentOfParent { get; set; }
    public double PercentOfTotal { get; set; }
    public string Attributes => Node.Incomplete ? "incomplete" : "";
}

/// <summary>
/// Flattened, virtualized presentation of the scanned directory tree.
/// Rows are rebuilt lazily on expand/collapse/sort/filter; during a scan the
/// rebuild is throttled and capped to keep the UI responsive.
/// </summary>
public sealed class DirectoryExplorerViewModel : Infrastructure.ObservableObject
{
    private const int LiveRebuildNodeLimit = 20_000;

    private ScanResult? _result;
    private readonly HashSet<string> _expanded = new(StringComparer.OrdinalIgnoreCase);
    private string _filter = "";
    private string _sortColumn = "LogicalSize";
    private ListSortDirection _sortDirection = ListSortDirection.Descending;

    public ObservableCollection<DirectoryRowVM> Rows { get; } = new();
    public ScanResult? Result
    {
        get => _result;
        set
        {
            if (Set(ref _result, value))
            {
                _expanded.Clear();
                if (value is not null) _expanded.Add(value.Root.Path);
                Rebuild();
            }
        }
    }

    public string Filter
    {
        get => _filter;
        set { if (Set(ref _filter, value ?? "")) Rebuild(); }
    }

    public long VisibleRowCount => Rows.Count;

    /// <summary>Called on throttled scan progress; rebuilds only when the tree is small.</summary>
    public void OnScanProgress()
    {
        if (_result is null) return;
        if (CountNodes(_result.Root) <= LiveRebuildNodeLimit) Rebuild();
    }

    private static long CountNodes(DirectoryNode node)
    {
        long count = 1;
        foreach (var child in node.GetChildrenSnapshot()) count += CountNodes(child);
        return count;
    }

    public void ExpandToDepth(int depth)
    {
        if (_result is null) return;
        _expanded.Clear();
        ExpandRecursive(_result.Root, 0, depth);
        Rebuild();
    }

    private void ExpandRecursive(DirectoryNode node, int current, int maxDepth)
    {
        _expanded.Add(node.Path);
        if (current + 1 >= maxDepth) return;
        foreach (var child in node.GetChildrenSnapshot())
            if (child.HasChildren) ExpandRecursive(child, current + 1, maxDepth);
    }

    public void CollapseAll()
    {
        if (_result is null) return;
        _expanded.Clear();
        _expanded.Add(_result.Root.Path);
        Rebuild();
    }

    public void ToggleExpand(DirectoryRowVM row)
    {
        if (!_expanded.Remove(row.Node.Path)) _expanded.Add(row.Node.Path);
        Rebuild();
    }

    public void AutoExpandLargest(int count)
    {
        if (_result is null) return;
        var top = CollectDirectories(_result.Root).OrderByDescending(d => d.LogicalSize).Take(count).ToList();
        foreach (var d in top) _expanded.Add(d.Path);
        Rebuild();
    }

    private static IEnumerable<DirectoryNode> CollectDirectories(DirectoryNode root)
    {
        var stack = new Stack<DirectoryNode>();
        stack.Push(root);
        while (stack.Count > 0)
        {
            var node = stack.Pop();
            yield return node;
            foreach (var child in node.GetChildrenSnapshot()) stack.Push(child);
        }
    }

    public void SortBy(string column, ListSortDirection direction)
    {
        _sortColumn = column;
        _sortDirection = direction;
        Rebuild();
    }

    public void Rebuild()
    {
        var result = _result;
        Rows.Clear();
        if (result is null) { OnPropertyChanged(nameof(VisibleRowCount)); return; }

        var total = result.TotalLogicalSize;
        var list = new List<DirectoryRowVM>();
        var stack = new Stack<(DirectoryNode node, int level)>();
        stack.Push((result.Root, 0));

        // Depth-first flatten honouring expansion state and filter.
        var filtered = _filter.Length > 0;
        while (stack.Count > 0)
        {
            var (node, level) = stack.Pop();
            bool visible = !filtered || MatchesFilter(node);
            if (visible) list.Add(new DirectoryRowVM(node, level));

            if (!_expanded.Contains(node.Path)) continue;
            var children = node.GetChildrenSnapshot();
            // Push in reverse so pop order preserves natural sibling order (pre-order DFS).
            for (int i = children.Length - 1; i >= 0; i--)
                stack.Push((children[i], level + 1));
        }

        Compare comparison = _sortColumn switch
        {
            "Name" => (a, b) => string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase),
            "AllocatedSize" => (a, b) => a.AllocatedSize.CompareTo(b.AllocatedSize),
            "LogicalSize" => (a, b) => a.LogicalSize.CompareTo(b.LogicalSize),
            "FileCount" => (a, b) => a.FileCount.CompareTo(b.FileCount),
            "FolderCount" => (a, b) => a.FolderCount.CompareTo(b.FolderCount),
            "LastModifiedUtc" => (a, b) => a.LastModifiedUtc.CompareTo(b.LastModifiedUtc),
            "CreatedUtc" => (a, b) => a.CreatedUtc.CompareTo(b.CreatedUtc),
            "PercentOfParent" => (a, b) => a.PercentOfParent.CompareTo(b.PercentOfParent),
            "PercentOfTotal" => (a, b) => a.PercentOfTotal.CompareTo(b.PercentOfTotal),
            _ => (a, b) => a.LogicalSize.CompareTo(b.LogicalSize)
        };

        if (_sortDirection == ListSortDirection.Descending)
            list.Sort((a, b) => comparison(b, a));
        else
            list.Sort((a, b) => comparison(a, b));

        // Compute percentage columns relative to parent / total.
        foreach (var row in list)
        {
            var parent = row.Node.Parent;
            long parentSize = parent?.LogicalSize ?? (row.Node == _result?.Root ? total : row.Node.LogicalSize);
            row.PercentOfParent = parentSize > 0 ? (double)row.Node.LogicalSize / parentSize : 0;
            row.PercentOfTotal = total > 0 ? (double)row.Node.LogicalSize / total : 0;
        }

        foreach (var row in list) Rows.Add(row);
        OnPropertyChanged(nameof(VisibleRowCount));
    }

    private bool MatchesFilter(DirectoryNode node)
    {
        if (node.Name.Contains(_filter, StringComparison.OrdinalIgnoreCase)) return true;
        // Keep ancestors of matches visible for context.
        for (var p = node.Parent; p is not null; p = p.Parent)
            if (p == _result?.Root) return true;
        return false;
    }

    public delegate int Compare(DirectoryRowVM a, DirectoryRowVM b);
}