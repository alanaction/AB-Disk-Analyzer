using System.Collections.ObjectModel;
using System.Windows.Media;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Analysis;
using ABDiskAnalyzer.Services.Snapshots;

namespace ABDiskAnalyzer.ViewModels;

// ================= Largest files =================

public sealed class FileRowVM
{
    public FileEntry Entry;
    public string Name => System.IO.Path.GetFileName(Entry.Path);
    public string FullPath => Entry.Path;
    public string Extension => Entry.Extension.Length == 0 ? "(none)" : Entry.Extension;
    public long LogicalSize => Entry.LogicalSize;
    public long AllocatedSize => Entry.AllocatedSize;
    public DateTime ModifiedUtc => Entry.LastWriteUtc;
    public uint Attributes => Entry.Attributes;
    public double PercentOfTotal { get; set; }
}

public sealed class LargestFilesViewModel : Infrastructure.ObservableObject
{
    private List<FileEntry> _all = new();
    private long _totalSize;
    private int _topN = 1000;
    private long _minSize;
    private string _search = "";
    private string _extensionFilter = "";

    public ObservableCollection<FileRowVM> Rows { get; } = new();

    public int TopN { get => _topN; set { if (Set(ref _topN, value)) Rebuild(); } }
    public long MinSize { get => _minSize; set { if (Set(ref _minSize, value)) Rebuild(); } }
    public string Search { get => _search; set { if (Set(ref _search, value ?? "")) Rebuild(); } }
    public string ExtensionFilter { get => _extensionFilter; set { if (Set(ref _extensionFilter, value ?? "")) Rebuild(); } }
    public long TotalScannedSize => _totalSize;

    public void SetFiles(List<FileEntry> files, long totalSize)
    {
        _all = files;
        _totalSize = totalSize;
        OnPropertyChanged(nameof(TotalScannedSize));
        Rebuild();
    }

    public void Clear() { _all = new(); _totalSize = 0; Rows.Clear(); OnPropertyChanged(nameof(TotalScannedSize)); }

    /// <summary>
    /// Updates the denominator used for "% of total" after files were removed in
    /// place from the shared list (v1.1.0 deletion refresh) and rebuilds the rows.
    /// </summary>
    public void UpdateTotalSize(long totalSize)
    {
        // Always rebuild: the shared file list has changed even when the total
        // is unchanged (e.g. deleting only zero-byte files), and the rows must
        // reflect the removed entries.
        _totalSize = totalSize;
        OnPropertyChanged(nameof(TotalScannedSize));
        Rebuild();
    }

    public void Rebuild()
    {
        Rows.Clear();
        if (_all.Count == 0) return;

        var top = AnalysisService.TopFiles(_all, _topN, 0);
        foreach (var f in top)
        {
            if (f.LogicalSize < _minSize) continue;
            if (_extensionFilter.Length > 0 &&
                !f.Extension.Contains(_extensionFilter, StringComparison.OrdinalIgnoreCase)) continue;
            if (_search.Length > 0 && !f.Path.Contains(_search, StringComparison.OrdinalIgnoreCase)) continue;

            Rows.Add(new FileRowVM
            {
                Entry = f,
                PercentOfTotal = _totalSize > 0 ? (double)f.LogicalSize / _totalSize * 100.0 : 0
            });
        }
    }
}

// ================= Largest folders =================

public sealed class FolderRowVM
{
    public string Name { get; init; } = "";
    public string FullPath { get; init; } = "";
    public long LogicalSize { get; init; }
    public long FileCount { get; init; }
    public long FolderCount { get; init; }
    public double PercentOfTotal { get; init; }
}

public sealed class LargestFoldersViewModel : Infrastructure.ObservableObject
{
    public ObservableCollection<FolderRowVM> Rows { get; } = new();
    private long _totalSize;

    public void SetFrom(DirectoryNode root, long totalSize)
    {
        _totalSize = totalSize;
        Rows.Clear();
        foreach (var child in root.GetChildrenSnapshot())
        {
            Rows.Add(new FolderRowVM
            {
                Name = child.Name,
                FullPath = child.Path,
                LogicalSize = child.LogicalSize,
                FileCount = child.FileCount,
                FolderCount = child.FolderCount,
                PercentOfTotal = totalSize > 0 ? (double)child.LogicalSize / totalSize * 100.0 : 0
            });
        }
        var sorted = Rows.OrderByDescending(r => r.LogicalSize).ToList();
        Rows.Clear();
        foreach (var r in sorted) Rows.Add(r);
    }

    public void Clear() => Rows.Clear();
}

// ================= File types =================

public sealed class FileTypesViewModel : Infrastructure.ObservableObject
{
    public ObservableCollection<FileTypeRow> Rows { get; } = new();
    private List<FileTypeRow> _all = new();
    private string _search = "";

    public string Search { get => _search; set { if (Set(ref _search, value ?? "")) ApplyFilter(); } }

    public void SetRows(List<FileTypeRow> rows) { _all = rows; ApplyFilter(); }
    public void Clear() { _all = new(); Rows.Clear(); }

    private void ApplyFilter()
    {
        Rows.Clear();
        foreach (var r in _all)
        {
            if (_search.Length == 0 || r.Extension.Contains(_search, StringComparison.OrdinalIgnoreCase)
                || r.Category.ToString().Contains(_search, StringComparison.OrdinalIgnoreCase))
                Rows.Add(r);
        }
    }
}

// ================= File age =================

public sealed class FileAgeViewModel : Infrastructure.ObservableObject
{
    public ObservableCollection<FileAgeRow> Rows { get; } = new();
    public void SetRows(List<FileAgeRow> rows)
    {
        Rows.Clear();
        foreach (var r in rows) Rows.Add(r);
    }
    public void Clear() => Rows.Clear();
}

// ================= Duplicates =================

public sealed class DuplicatesViewModel : Infrastructure.ObservableObject
{
    private bool _isRunning;
    private string _stageText = "Not run";
    private double _progress;
    private long _minFileSize = 1024 * 1024; // 1 MiB default
    private bool _verifyBytes;
    private bool _checkHardLinks = true;

    public ObservableCollection<DuplicateGroup> Groups { get; } = new();
    public bool IsRunning { get => _isRunning; set { if (Set(ref _isRunning, value)) OnPropertyChanged(nameof(CanRun)); } }
    public bool CanRun => !IsRunning;
    public string StageText { get => _stageText; private set => Set(ref _stageText, value); }
    public double Progress { get => _progress; private set => Set(ref _progress, value); }
    public long MinFileSize { get => _minFileSize; set => Set(ref _minFileSize, value); }
    public bool VerifyBytes { get => _verifyBytes; set => Set(ref _verifyBytes, value); }
    public bool CheckHardLinks { get => _checkHardLinks; set => Set(ref _checkHardLinks, value); }

    public long TotalRecoverable => Groups.Sum(g => g.RecoverableBytes);
    public int GroupCount => Groups.Count;

    public void BeginRun() { Groups.Clear(); OnPropertyChanged(nameof(TotalRecoverable)); OnPropertyChanged(nameof(GroupCount)); }
    public void SetStage(string text) => StageText = text;
    public void SetProgress(double p) => Progress = p;
    public void AddGroup(DuplicateGroup group)
    {
        Groups.Add(group);
        OnPropertyChanged(nameof(TotalRecoverable));
        OnPropertyChanged(nameof(GroupCount));
    }
    public void EndRun() { IsRunning = false; Progress = 1.0; }

    /// <summary>
    /// Removes successfully deleted paths from duplicate groups (v1.1.0 deletion
    /// support; folder prefixes added 2026-12-16 for folder deletion). Paths living
    /// inside a deleted folder are removed too. Groups that drop below two remaining
    /// paths are no longer duplicates and are removed from the view.
    /// </summary>
    public void RemovePaths(IEnumerable<string> removedPaths, IEnumerable<string>? removedDirectoryPrefixes = null)
    {
        var set = new HashSet<string>(removedPaths, StringComparer.OrdinalIgnoreCase);
        var prefixes = new List<string>();
        if (removedDirectoryPrefixes is not null)
            foreach (var p in removedDirectoryPrefixes)
            {
                string trimmed = p.TrimEnd('\\');
                if (trimmed.Length > 0) prefixes.Add(trimmed + "\\");
            }
        if (set.Count == 0 && prefixes.Count == 0) return;

        var emptied = new List<DuplicateGroup>();
        foreach (var g in Groups)
        {
            g.Paths.RemoveAll(p => set.Contains(p) || IsUnderAnyPrefix(p, prefixes));
            if (g.Paths.Count < 2) emptied.Add(g);
        }
        foreach (var g in emptied) Groups.Remove(g);

        OnPropertyChanged(nameof(TotalRecoverable));
        OnPropertyChanged(nameof(GroupCount));
    }

    /// <summary>True when <paramref name="path"/> lies strictly inside one of the deleted-folder prefixes.</summary>
    private static bool IsUnderAnyPrefix(string path, List<string> prefixes)
    {
        if (prefixes.Count == 0) return false;
        string trimmed = path.TrimEnd('\\');
        foreach (var p in prefixes)
            if (trimmed.Length > p.Length && trimmed.StartsWith(p, StringComparison.OrdinalIgnoreCase))
                return true;
        return false;
    }
}

// ================= Scan comparison =================

public sealed class ComparisonViewModel : Infrastructure.ObservableObject
{
    public ObservableCollection<ComparisonRow> Rows { get; } = new();
    private string _pathA = "";
    private string _pathB = "";
    private string _summary = "Load two snapshots to compare.";

    public string PathA { get => _pathA; private set => Set(ref _pathA, value); }
    public string PathB { get => _pathB; private set => Set(ref _pathB, value); }
    public string Summary { get => _summary; private set => Set(ref _summary, value); }

    public void SetPrevious(string path) => PathA = path;
    public void SetCurrent(string path) => PathB = path;

    public void Compare()
    {
        Rows.Clear();
        if (string.IsNullOrEmpty(_pathA) || string.IsNullOrEmpty(_pathB) ||
            !System.IO.File.Exists(_pathA) || !System.IO.File.Exists(_pathB))
        {
            Summary = "Load two snapshots to compare.";
            return;
        }

        var a = SnapshotService.Load(_pathA);
        var b = SnapshotService.Load(_pathB);
        var rows = SnapshotService.Compare(a, b);
        rows.Sort((x, y) => Math.Abs(y.Delta).CompareTo(Math.Abs(x.Delta)));
        foreach (var r in rows) Rows.Add(r);

        long added = rows.Count(r => r.State == ComparisonState.Added);
        long removed = rows.Count(r => r.State == ComparisonState.Removed);
        long increased = rows.Count(r => r.State == ComparisonState.Increased);
        long decreased = rows.Count(r => r.State == ComparisonState.Decreased);
        Summary = $"Compared {a.CreatedUtc:u} vs {b.CreatedUtc:u} — " +
                  $"{added} added, {removed} removed, {increased} increased, {decreased} decreased directories.";
    }

    public void Clear()
    {
        Rows.Clear();
        PathA = ""; PathB = "";
        Summary = "Load two snapshots to compare.";
    }
}

// ================= Scan errors =================

public sealed class ErrorsViewModel : Infrastructure.ObservableObject
{
    public ObservableCollection<ScanError> Rows { get; } = new();
    public ObservableCollection<KeyValuePair<string, int>> CategorySummary { get; } = new();

    public void SetFrom(ScanResult? result)
    {
        Rows.Clear();
        CategorySummary.Clear();
        if (result is null) return;
        foreach (var e in result.Errors) Rows.Add(e);
        foreach (var kv in result.ErrorCategories.OrderByDescending(x => x.Value))
            CategorySummary.Add(kv);
    }

    public void Clear() { Rows.Clear(); CategorySummary.Clear(); }
}

// ================= Treemap =================

public sealed class TreemapItem
{
    public string Label { get; init; } = "";
    public long Value { get; init; }
    public Brush Brush { get; init; } = Brushes.Gray;
    public string Path { get; init; } = "";
    public bool IsDirectory { get; init; }
    public string SizeText { get; init; } = "";
    /// <summary>Backing node for directory tiles (null for file tiles); enables double-click zoom.</summary>
    public Models.DirectoryNode? Node { get; init; }
    /// <summary>Backing file entry for file tiles (default for directory tiles); enables v1.1.0 deletion.</summary>
    public Models.FileEntry File { get; init; }
}

public sealed class TreemapViewModel : Infrastructure.ObservableObject
{
    private DirectoryNode? _focus;
    private readonly Stack<DirectoryNode> _history = new();
    private Func<DirectoryNode, IEnumerable<FileEntry>>? _fileProvider;

    public ObservableCollection<TreemapItem> Items { get; } = new();
    public ObservableCollection<string> Breadcrumbs { get; } = new();

    /// <summary>Supplies the files directly inside a focused leaf directory (for treemap leaves).</summary>
    public void SetFileProvider(Func<DirectoryNode, IEnumerable<FileEntry>> provider)
        => _fileProvider = provider;
    public DirectoryNode? Focus
    {
        get => _focus;
        private set
        {
            if (Set(ref _focus, value)) RebuildItems();
        }
    }

    public void SetRoot(DirectoryNode? root)
    {
        _history.Clear();
        Focus = root;
        UpdateBreadcrumbs();
    }

    /// <summary>Rebuilds the visible tiles after an in-place scan-result change (v1.1.0 deletion refresh).</summary>
    public void RefreshItems() => RebuildItems();

    public void ZoomTo(DirectoryNode node)
    {
        if (_focus is not null) _history.Push(_focus);
        Focus = node;
        UpdateBreadcrumbs();
    }

    public void GoBack()
    {
        if (_history.Count > 0)
        {
            Focus = _history.Pop();
            UpdateBreadcrumbs();
        }
    }

    public void GoToRoot()
    {
        if (_focus is null) return;
        var top = _focus;
        while (top.Parent is not null) top = top.Parent;
        if (!ReferenceEquals(top, _focus))
        {
            _history.Push(_focus);
            Focus = top; // triggers RebuildItems
        }
        UpdateBreadcrumbs();
    }

    private void UpdateBreadcrumbs()
    {
        Breadcrumbs.Clear();
        var chain = new List<DirectoryNode>();
        for (var n = Focus; n is not null; n = n.Parent) chain.Add(n);
        chain.Reverse();
        foreach (var n in chain) Breadcrumbs.Add(n.Path);
    }

    private void RebuildItems()
    {
        Items.Clear();
        if (_focus is null) return;

        var colorMode = AppServices.Settings.Current.TreemapColorMode;
        foreach (var child in _focus.GetChildrenSnapshot())
        {
            Brush brush = colorMode switch
            {
                TreemapColorMode.ByFileType => TreemapColors.ForCategory(child),
                TreemapColorMode.ByDirectory => TreemapColors.ForDirectory(child),
                TreemapColorMode.ByAge => TreemapColors.ForAge(child),
                _ => Brushes.Gray
            };
            Items.Add(new TreemapItem
            {
                Label = child.Name,
                Value = child.LogicalSize,
                Brush = brush,
                Path = child.Path,
                IsDirectory = true,
                Node = child,
                SizeText = Utilities.SizeFormatter.Format(child.LogicalSize,
                    AppServices.Settings.Current.SizeUnit, AppServices.Settings.Current.DecimalPrecision)
            });
        }

        // When the focused directory has no subdirectories, show its files instead
        // so the treemap is never empty at leaf level.
        if (!_focus.HasChildren && _fileProvider is not null)
        {
            foreach (var f in _fileProvider(_focus))
            {
                Brush brush = colorMode == TreemapColorMode.ByFileType
                    ? TreemapColors.ForFileCategory(AnalysisService.Categorize(f.Extension))
                    : TreemapColors.ForDirectory(_focus);
                Items.Add(new TreemapItem
                {
                    Label = System.IO.Path.GetFileName(f.Path),
                    Value = f.LogicalSize,
                    Brush = brush,
                    Path = f.Path,
                    IsDirectory = false,
                    File = f,
                    SizeText = Utilities.SizeFormatter.Format(f.LogicalSize,
                        AppServices.Settings.Current.SizeUnit, AppServices.Settings.Current.DecimalPrecision)
                });
            }
        }
    }
}

/// <summary>Categorical palette for treemap colouring (12 file categories).</summary>
public static class TreemapColors
{
    private static readonly Brush[] CategoryBrushes =
    {
        Freeze(Color.FromRgb(0x3B, 0x82, 0xF6)), // Documents - blue
        Freeze(Color.FromRgb(0x22, 0xC5, 0x5E)), // Images - green
        Freeze(Color.FromRgb(0xF5, 0x9E, 0x0B)), // Videos - amber
        Freeze(Color.FromRgb(0xEC, 0x48, 0x99)), // Audio - pink
        Freeze(Color.FromRgb(0x8B, 0x5C, 0xF6)), // Archives - purple
        Freeze(Color.FromRgb(0x14, 0xB8, 0xA6)), // Applications - teal
        Freeze(Color.FromRgb(0x64, 0x74, 0x8B)), // System - slate
        Freeze(Color.FromRgb(0xEA, 0x33, 0x33)), // Databases - red
        Freeze(Color.FromRgb(0xA3, 0xE6, 0x35)), // VirtualDisks - lime
        Freeze(Color.FromRgb(0xF9, 0x73, 0x16)), // Logs - orange
        Freeze(Color.FromRgb(0x94, 0xA3, 0xB8)), // Temporary - gray
        Freeze(Color.FromRgb(0x47, 0x55, 0x69)), // Other - dark slate
    };

    private static Brush Freeze(Color c)
    {
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }

    public static Brush ForCategory(DirectoryNode node) =>
        CategoryBrushes[Math.Clamp(node.DominantCategoryIndex, 0, CategoryBrushes.Length - 1)];

    public static Brush ForFileCategory(FileCategory category) =>
        CategoryBrushes[Math.Clamp((int)category, 0, CategoryBrushes.Length - 1)];

    public static Brush ForDirectory(DirectoryNode node)
    {
        // Deterministic hue from name hash.
        uint hash = 2166136261;
        foreach (char c in node.Name) { hash ^= c; hash *= 16777619; }
        var color = ColorFromHsv((hash % 360) / 360.0, 0.55, 0.85);
        return Freeze(color);
    }

    public static Brush ForAge(DirectoryNode node)
    {
        // Sequential purple scale based on branch size rank is not available here;
        // use a stable hue based on name for consistency.
        return ForDirectory(node);
    }

    private static Color ColorFromHsv(double h, double s, double v)
    {
        int i = (int)(h * 6) % 6;
        double f = h * 6 - Math.Floor(h * 6);
        double p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s);
        (double r, double g, double b) = i switch
        {
            0 => (v, t, p),
            1 => (q, v, p),
            2 => (p, v, t),
            3 => (p, q, v),
            4 => (t, p, v),
            _ => (v, p, q)
        };
        return Color.FromRgb((byte)(r * 255), (byte)(g * 255), (byte)(b * 255));
    }
}