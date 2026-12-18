using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Windows.Data;
using ABDiskAnalyzer.Controls;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.ViewModels;

/// <summary>
/// One visible row in the directory explorer grid. Immutable after creation;
/// the collection is rebuilt on expand/collapse/sort/filter.
/// </summary>
public sealed class DirectoryRowVM
{
    /// <summary>Shared empty flag array for level-0 (root) rows.</summary>
    internal static readonly bool[] NoFlags = Array.Empty<bool>();

    public DirectoryNode Node { get; }

    /// <summary>Depth in the scanned tree: 0 = scanned root. Hierarchy geometry
    /// (indentation, connector columns) derives from this — never from names or
    /// neighbour position.</summary>
    public int Level { get; }

    public bool IsExpanded { get; }

    /// <summary>Captured connector-line setting (Settings → "Show folder connection
    /// lines"). Hiding the lines never affects indentation, chevrons or sorting.</summary>
    public bool ConnectorsVisible { get; }

    /// <summary>
    /// Continuation flags for the connector geometry, computed once when the row
    /// list is rebuilt (never during rendering): AncestorContinuation.IsSet(k) is
    /// true when the sibling group at level k+1 still has visible members after
    /// this row's subtree, i.e. the vertical guide at that level runs through the
    /// full row height (T-junction). LevelCount == Level; root rows get an empty
    /// flag set. Wrapped in <see cref="AncestorFlags"/> because the WPF XAML
    /// markup compiler rejects array-typed dependency properties set via markup
    /// extensions inside template sections (MC4102).
    /// </summary>
    public AncestorFlags AncestorContinuation { get; }

    public DirectoryRowVM(DirectoryNode node, int level, bool isExpanded, bool connectorsVisible, bool[] continuationFlags)
    {
        Node = node;
        Level = level;
        IsExpanded = isExpanded;
        ConnectorsVisible = connectorsVisible;
        AncestorContinuation = continuationFlags is null ? AncestorFlags.None : new AncestorFlags(continuationFlags);
    }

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

    // Display text for the date columns. The scan engine leaves unknown timestamps
    // at DateTime.MinValue; that sentinel must never be presented as a real date
    // (spec §11) — a neutral em dash is shown instead. Column sorting still uses
    // the underlying DateTime properties via SortMemberPath.
    public string LastModifiedText => DateText(Node.LastWriteUtc);
    public string CreatedText => DateText(Node.CreatedUtc);

    private static string DateText(DateTime value) =>
        value == default ? "—" : value.ToString("yyyy-MM-dd HH:mm");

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

    /// <summary>
    /// Connector-line visibility, read live from the portable settings file
    /// (v1.2.1). Rows capture the value when the row list is rebuilt; after a
    /// settings change MainViewModel.NotifySettingsChanged calls
    /// NotifyConnectorLinesSettingChanged so the new value applies without a restart.
    /// Backward compatibility: settings files written by older versions lack the
    /// property and deserialize to the AppSettings initializer default (enabled).
    /// </summary>
    public bool ConnectorsVisible => AppServices.Settings.Current.ShowFolderConnectionLines;

    private bool _lastConnectorsVisible = true;

    /// <summary>Re-applies the connector-line setting after it changed.</summary>
    public void NotifyConnectorLinesSettingChanged()
    {
        if (ConnectorsVisible != _lastConnectorsVisible) Rebuild();
    }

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

    /// <summary>Expansion-state query used by keyboard navigation (spec §6).</summary>
    public bool IsRowExpanded(DirectoryRowVM row) => _expanded.Contains(row.Node.Path);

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

    /// <summary>
    /// Rebuilds the flattened row list.
    /// <para>
    /// Sorting is hierarchy-preserving (spec §4): every sibling group is sorted
    /// independently by the selected column (plus a deterministic name-then-path
    /// tie-break), then the tree is flattened pre-order. The root stays at the
    /// top, every child sits directly beneath its actual parent, expanded
    /// subtrees stay contiguous, and a child is never detached from its parent.
    /// </para>
    /// <para>
    /// Filtering (spec §8) keeps ancestor context: matching folders are shown
    /// together with every ancestor on the path from the root, so no child is
    /// ever orphaned. The user's expansion state is not modified while filtering,
    /// so clearing the filter restores exactly what was expanded before.
    /// </para>
    /// </summary>
    public void Rebuild()
    {
        var result = _result;
        Rows.Clear();
        if (result is null) { OnPropertyChanged(nameof(VisibleRowCount)); return; }

        bool connectors = ConnectorsVisible;
        _lastConnectorsVisible = connectors;

        var total = result.TotalLogicalSize;
        var root = result.Root;
        bool filtered = _filter.Length > 0;

        // ---- Filtering pre-pass (spec §8) ------------------------------------
        // visible == matches plus every ancestor of a match. Each node is visited
        // exactly once, so no row can be duplicated.
        HashSet<DirectoryNode>? visible = null;
        if (filtered)
        {
            visible = new HashSet<DirectoryNode>();
            var walk = new Stack<DirectoryNode>();
            walk.Push(root);
            while (walk.Count > 0)
            {
                var node = walk.Pop();
                if (node.Name.Contains(_filter, StringComparison.OrdinalIgnoreCase))
                {
                    for (var p = node; p is not null; p = p.Parent) visible.Add(p);
                }
                foreach (var child in node.GetChildrenSnapshot()) walk.Push(child);
            }
        }

        // ---- Hierarchy-preserving flatten (spec §4) ---------------------------
        // groupRemaining[k] counts how many siblings of the group at level k+1
        // still follow the current position in the pre-order walk; it drives the
        // per-row continuation flags (connector termination / T-junctions).
        var list = new List<DirectoryRowVM>();
        var groupRemaining = new List<int>();
        var frames = new Stack<GroupFrame>();

        bool rootVisible = !filtered || visible!.Contains(root);
        if (rootVisible)
        {
            list.Add(MakeRow(root, 0, DirectoryRowVM.NoFlags, connectors, total));
            // Expansion state governs the unfiltered view; while filtering, also
            // descend through the root when it carries matches: matches may live
            // in branches the user never expanded.
            bool rootDescend = _expanded.Contains(root.Path) || (filtered && visible!.Contains(root));
            if (rootDescend) frames.Push(NewFrame(root, 1, visible));
        }

        while (frames.Count > 0)
        {
            var frame = frames.Peek();
            if (frame.Next >= frame.Children.Length) { frames.Pop(); continue; }

            var child = frame.Children[frame.Next];
            frame.Next++;

            EnsureDepth(groupRemaining, frame.Level);
            groupRemaining[frame.Level - 1] = frame.Children.Length - frame.Next;

            int level = frame.Level;
            var flags = new bool[level];
            for (int k = 0; k < level; k++) flags[k] = groupRemaining[k] > 0;

            list.Add(MakeRow(child, level, flags, connectors, total));

            // Descend only into expanded folders; while filtering, also descend
            // into ancestors of matches so filtered descendants keep context (§8).
            bool descend = _expanded.Contains(child.Path) || (filtered && visible!.Contains(child));
            if (descend) frames.Push(NewFrame(child, level + 1, visible));
        }

        foreach (var row in list) Rows.Add(row);
        OnPropertyChanged(nameof(VisibleRowCount));
    }

    /// <summary>One sibling group ready to be walked in display order.</summary>
    private sealed class GroupFrame
    {
        public DirectoryNode[] Children;
        public readonly int Level;
        public int Next;
        public GroupFrame(DirectoryNode[] children, int level) { Children = children; Level = level; Next = 0; }
    }

    /// <summary>
    /// Returns the children of <paramref name="node"/> filtered (when filtering)
    /// and sorted independently — this is what keeps every sibling group internally
    /// ordered while the flatten stays pre-order.
    /// </summary>
    private GroupFrame NewFrame(DirectoryNode node, int level, HashSet<DirectoryNode>? visible)
    {
        var children = node.GetChildrenSnapshot();
        if (visible is not null && children.Length > 0)
        {
            var kept = new List<DirectoryNode>(children.Length);
            foreach (var c in children) if (visible.Contains(c)) kept.Add(c);
            children = kept.ToArray();
        }
        if (children.Length > 1)
        {
            if (_sortDirection == ListSortDirection.Descending)
                Array.Sort(children, (a, b) => -CompareNodes(a, b));
            else
                Array.Sort(children, CompareNodes);
        }
        return new GroupFrame(children, level);
    }

    private static void EnsureDepth(List<int> groupRemaining, int level)
    {
        while (groupRemaining.Count < level) groupRemaining.Add(0);
    }

    private DirectoryRowVM MakeRow(DirectoryNode node, int level, bool[] flags, bool connectors, long total)
    {
        var row = new DirectoryRowVM(node, level, _expanded.Contains(node.Path), connectors, flags);
        var parent = node.Parent;
        long parentSize = parent?.LogicalSize ?? (node == _result?.Root ? total : node.LogicalSize);
        row.PercentOfParent = parentSize > 0 ? (double)node.LogicalSize / parentSize : 0;
        row.PercentOfTotal = total > 0 ? (double)node.LogicalSize / total : 0;
        return row;
    }

    /// <summary>
    /// Compares two SIBLINGS by the selected column, with a deterministic
    /// name-then-path tie-break so equal values keep a stable order. Percent
    /// columns compare via LogicalSize: within one sibling group the parent is
    /// the same, so percent is monotonic in size — an equivalent ordering that
    /// never compares stale or uncomputed percent values (the old global-sort bug).
    /// </summary>
    private int CompareNodes(DirectoryNode a, DirectoryNode b)
    {
        int primary = _sortColumn switch
        {
            "Name" => string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase),
            "AllocatedSize" => a.AllocatedSize.CompareTo(b.AllocatedSize),
            "LogicalSize" => a.LogicalSize.CompareTo(b.LogicalSize),
            "FileCount" => a.FileCount.CompareTo(b.FileCount),
            "FolderCount" => a.FolderCount.CompareTo(b.FolderCount),
            "LastModifiedUtc" => a.LastWriteUtc.CompareTo(b.LastWriteUtc),
            "CreatedUtc" => a.CreatedUtc.CompareTo(b.CreatedUtc),
            "PercentOfParent" => a.LogicalSize.CompareTo(b.LogicalSize),
            "PercentOfTotal" => a.LogicalSize.CompareTo(b.LogicalSize),
            _ => a.LogicalSize.CompareTo(b.LogicalSize)
        };
        if (primary != 0) return primary;
        int byName = string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase);
        if (byName != 0) return byName;
        return string.Compare(a.Path, b.Path, StringComparison.Ordinal);
    }
}