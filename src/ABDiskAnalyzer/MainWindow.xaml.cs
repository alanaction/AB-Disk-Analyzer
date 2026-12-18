using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using ABDiskAnalyzer.Controls;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Deletion;
using ABDiskAnalyzer.ViewModels;

namespace ABDiskAnalyzer;

public partial class MainWindow : Window
{
    // The single MainViewModel instance is created by App.OnStartup and assigned as
    // this window's DataContext. All code-behind handlers must route through that
    // same instance — constructing a second view model here would split state
    // (scanned results, status text, deletion refresh) across two view models:
    // the UI would display one while handlers mutated the other.
    private MainViewModel _viewModel => (MainViewModel)DataContext;

    public MainWindow()
    {
        InitializeComponent();

        // Version comes from the assembly's InformationalVersion attribute — the single
        // source of truth (no hardcoded title version to drift on the next release).
        Title = $"AB Disk Analyzer {Utilities.AppInfo.Version} — ABServers";

        RestoreWindowPlacement();
        Closing += OnClosing;
    }

    // ---------- Window placement ----------

    private void RestoreWindowPlacement()
    {
        var s = AppServices.Settings.Current;
        if (!s.RememberWindowPosition || double.IsNaN(s.WindowLeft) || s.WindowWidth < 200) return;
        try
        {
            WindowStartupLocation = WindowStartupLocation.Manual;
            Left = Math.Max(0, s.WindowLeft);
            Top = Math.Max(0, s.WindowTop);
            Width = Math.Max(400, s.WindowWidth);
            Height = Math.Max(300, s.WindowHeight);
        }
        catch
        {
            WindowStartupLocation = WindowStartupLocation.CenterScreen;
        }
    }

    private void OnClosing(object? sender, CancelEventArgs e)
    {
        try
        {
            if (WindowState == WindowState.Normal)
                _viewModel.SaveWindowPosition(Left, Top, Width, Height);
            AppServices.Settings.Save();
        }
        catch
        {
            // Never block shutdown on settings persistence.
        }
        _viewModel.Dispose();
    }

    // ---------- Recent locations ----------

    private void RecentButton_Click(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu { Placement = PlacementMode.Bottom, PlacementTarget = (FrameworkElement)sender };
        var recents = _viewModel.RecentLocations;
        if (recents.Count == 0)
        {
            menu.Items.Add(new MenuItem { Header = "No recent locations", IsEnabled = false });
        }
        else
        {
            foreach (var path in recents)
            {
                var item = new MenuItem { Header = path, ToolTip = path };
                item.Click += (_, _) => _viewModel.OpenRecentLocation(path);
                menu.Items.Add(item);
            }
            menu.Items.Add(new Separator());
            var clear = new MenuItem { Header = "Clear recent locations" };
            clear.Click += (_, _) =>
            {
                AppServices.Settings.Current.RecentLocations.Clear();
                AppServices.Settings.Save();
                _viewModel.RecentLocations.Clear();
            };
            menu.Items.Add(clear);
        }
        menu.IsOpen = true;
    }

    // ---------- Location picker drop-down ----------

    /// <summary>
    /// Drop-down trigger for the three location pickers (drive / folder / UNC).
    /// Nested into one menu to keep the toolbar compact (user request 2026-12-16);
    /// the menu items invoke exactly the commands the former buttons used.
    /// </summary>
    private void SelectButton_Click(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu { Placement = PlacementMode.Bottom, PlacementTarget = (FrameworkElement)sender };
        menu.Items.Add(new MenuItem { Header = "Select Drive", Command = _viewModel.SelectDriveCommand, ToolTip = "Choose a drive to scan" });
        menu.Items.Add(new MenuItem { Header = "Select Folder", Command = _viewModel.SelectFolderCommand, ToolTip = "Choose a folder to scan" });
        menu.Items.Add(new MenuItem { Header = "UNC Path…", Command = _viewModel.EnterUncCommand, ToolTip = "Scan a network share by UNC path" });
        menu.IsOpen = true;
    }

    // ---------- Directory explorer ----------

    private void ExplorerGrid_Sorting(object sender, DataGridSortingEventArgs e)
    {
        var column = e.Column.SortMemberPath ?? "LogicalSize";
        var direction = e.Column.SortDirection ?? ListSortDirection.Descending;
        _viewModel.Explorer.SortBy(column, direction);
        // Suppress the DataGrid's default view sort: sorting is hierarchy-preserving
        // (each sibling group sorted independently, spec §4), so the default
        // re-flattening must never run. The column header's direction indicator is
        // maintained by the click that raised this event.
        e.Handled = true;
    }

    // ---------- Keyboard hierarchy navigation (spec §6) ----------

    /// <summary>
    /// Right arrow: expands a collapsed folder, or selects the first visible child
    /// of an expanded folder. Navigation is not deletion — it works regardless of
    /// Read-Only Mode.
    /// </summary>
    private bool TryNavigateExplorerRight()
    {
        if (SelectedExplorerRow() is not { } row) return false;

        if (row.HasChildren && !_viewModel.Explorer.IsRowExpanded(row))
        {
            PreserveExplorerSelection(() => _viewModel.Explorer.ToggleExpand(row));
            return true;
        }

        if (row.HasChildren)
        {
            // Expanded folder: the pre-order flatten places its first child directly
            // after it in the row collection.
            int idx = _viewModel.Explorer.Rows.IndexOf(row);
            if (idx >= 0 && idx + 1 < _viewModel.Explorer.Rows.Count &&
                _viewModel.Explorer.Rows[idx + 1].Level == row.Level + 1)
            {
                SelectExplorerRow(_viewModel.Explorer.Rows[idx + 1]);
                return true;
            }
        }
        return false;
    }

    /// <summary>
    /// Left arrow: collapses an expanded folder, or moves the selection to the
    /// parent row (a collapsed folder's parent always has a visible row, because
    /// the flatten only shows descendants of expanded/visible ancestors).
    /// </summary>
    private bool TryNavigateExplorerLeft()
    {
        if (SelectedExplorerRow() is not { } row) return false;

        if (row.HasChildren && _viewModel.Explorer.IsRowExpanded(row))
        {
            PreserveExplorerSelection(() => _viewModel.Explorer.ToggleExpand(row));
            return true;
        }

        if (row.Node.Parent is { } parent)
        {
            foreach (var candidate in _viewModel.Explorer.Rows)
            {
                if (ReferenceEquals(candidate.Node, parent))
                {
                    SelectExplorerRow(candidate);
                    return true;
                }
            }
        }
        return false;
    }

    /// <summary>Selects a row and brings it into view (scroll position follows the
    /// selection — spec §4 "scroll position where practical").</summary>
    private void SelectExplorerRow(DirectoryRowVM row)
    {
        ExplorerGrid.SelectedItem = row;
        ExplorerGrid.ScrollIntoView(row);
    }

    /// <summary>
    /// Runs a row-list rebuild (expand/collapse) while preserving the selected row's
    /// identity by path: the rebuild creates fresh row objects, so selection is
    /// restored onto the new object wrapping the same directory node.
    /// </summary>
    private void PreserveExplorerSelection(System.Action change)
    {
        var first = SelectedExplorerRow()?.FullPath;
        change();
        if (first is null) return;
        foreach (var candidate in _viewModel.Explorer.Rows)
        {
            if (string.Equals(candidate.FullPath, first, StringComparison.OrdinalIgnoreCase))
            {
                SelectExplorerRow(candidate);
                return;
            }
        }
    }

    /// <summary>Chevron click on a Name-column row: toggles that row's expansion.
    /// The element swallows the click (single-toggle on double-click), so the row's
    /// MouseDoubleClick handler never double-triggers.</summary>
    private void TreeConnector_ChevronClicked(object sender, EventArgs e)
    {
        if (sender is FrameworkElement { DataContext: DirectoryRowVM row })
            PreserveExplorerSelection(() => _viewModel.Explorer.ToggleExpand(row));
    }

    private DirectoryRowVM? SelectedExplorerRow() =>
        ExplorerGrid.SelectedItem as DirectoryRowVM;

    private List<DirectoryRowVM> SelectedExplorerRows() =>
        ExplorerGrid.SelectedItems.Cast<DirectoryRowVM>().ToList();

    /// <summary>
    /// Maps a directory row onto the FileEntry shape the deletion pipeline consumes.
    /// The Directory attribute bit marks the target as a folder so every downstream
    /// stage (confirmation wording, service identity check, live-scan refresh) knows
    /// it is dealing with a folder, not a file.
    /// </summary>
    private static FileEntry ToDeletionEntry(DirectoryRowVM row) => new()
    {
        Path = row.FullPath,
        Extension = "",
        LogicalSize = row.LogicalSize,
        AllocatedSize = row.AllocatedSize,
        LastWriteUtc = row.LastModifiedUtc,
        CreatedUtc = row.CreatedUtc,
        LastAccessUtc = default,
        Attributes = (uint)System.IO.FileAttributes.Directory
    };

    private void ExplorerGrid_MouseDoubleClick(object sender, MouseButtonEventArgs e)
    {
        // A double-click on the chevron is handled by the chevron element itself
        // (exactly one toggle, spec §6) — the row handler must never double-toggle.
        if (e.OriginalSource is DependencyObject src && IsInsideTreeConnector(src)) return;
        if (SelectedExplorerRow() is { } row)
            _viewModel.Explorer.ToggleExpand(row);
    }

    private static bool IsInsideTreeConnector(DependencyObject source)
    {
        for (var current = source; current is not null; current = VisualTreeHelper.GetParent(current))
            if (current is TreeConnectorElement) return true;
        return false;
    }

    private void ExplorerGrid_ContextMenuOpening(object sender, ContextMenuEventArgs e)
    {
        var row = SelectedExplorerRow();
        if (row is null) return; // right-click on header/empty area: leave default

        var menu = new ContextMenu { Placement = PlacementMode.MousePoint };
        var toggle = new MenuItem { Header = row.HasChildren ? "Expand / collapse" : "No sub-folders", IsEnabled = row.HasChildren };
        toggle.Click += (_, _) => _viewModel.Explorer.ToggleExpand(row);
        menu.Items.Add(toggle);

        var depth2 = new MenuItem { Header = "Expand to depth 2" };
        depth2.Click += (_, _) => _viewModel.Explorer.ExpandToDepth(2);
        menu.Items.Add(depth2);

        var collapse = new MenuItem { Header = "Collapse all" };
        collapse.Click += (_, _) => _viewModel.Explorer.CollapseAll();
        menu.Items.Add(collapse);

        menu.Items.Add(new Separator());
        var copyPath = new MenuItem { Header = "Copy full path" };
        copyPath.Click += (_, _) => TrySetClipboard(row.FullPath);
        menu.Items.Add(copyPath);

        var copyValues = new MenuItem { Header = "Copy row values" };
        copyValues.Click += (_, _) => TrySetClipboard(
            $"{row.Name}\t{row.LogicalSize}\t{row.AllocatedSize}\t{row.FileCount}\t{row.FolderCount}\t{row.FullPath}");
        menu.Items.Add(copyValues);

        // Folder deletion (authorized 2026-12-16): offered on selected rows, gated by
        // Read-Only Mode exactly like the Largest Files tab. The scanned root itself is
        // excluded by MainViewModel.RequestDeletion, never here.
        if (!_viewModel.ReadOnlyModeEnabled)
        {
            var folders = SelectedExplorerRows().Select(ToDeletionEntry).ToList();
            if (folders.Count > 0)
            {
                menu.Items.Add(new Separator());
                AddDeletionItems(menu, folders);
            }
        }

        e.Handled = true; // suppress the default (empty) context menu
        menu.IsOpen = true;
    }

    private void ExplorerGrid_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        // Hierarchy navigation (spec §6) is not deletion — Right/Left must work even
        // in Read-Only Mode, so they are handled before the Read-Only gate below.
        if (e.Key == Key.Right && TryNavigateExplorerRight()) { e.Handled = true; return; }
        if (e.Key == Key.Left && TryNavigateExplorerLeft()) { e.Handled = true; return; }

        if (_viewModel.ReadOnlyModeEnabled) return;

        var folders = SelectedExplorerRows().Select(ToDeletionEntry).ToList();
        if (folders.Count == 0) return;

        if (e.Key == Key.Delete)
        {
            _viewModel.RequestDeletion(folders, DeletionDisposition.RecycleBin);
            e.Handled = true;
        }
        else if (e.Key == Key.System && e.SystemKey == Key.Delete)
        {
            _viewModel.RequestDeletion(folders, DeletionDisposition.Permanent);
            e.Handled = true;
        }
    }

    private void ExpandToDepth2_Click(object sender, RoutedEventArgs e) => _viewModel.Explorer.ExpandToDepth(2);
    private void CollapseAll_Click(object sender, RoutedEventArgs e) => _viewModel.Explorer.CollapseAll();
    private void AutoExpandLargest_Click(object sender, RoutedEventArgs e) => _viewModel.Explorer.AutoExpandLargest(10);

    // ---------- Treemap ----------

    private void TreemapBack_Click(object sender, RoutedEventArgs e) => _viewModel.Treemap.GoBack();
    private void TreemapTopLevel_Click(object sender, RoutedEventArgs e) => _viewModel.Treemap.GoToRoot();

    private void Treemap_ItemInvoked(object? sender, TreemapItem? item)
    {
        if (item?.Node is not null)
            _viewModel.Treemap.ZoomTo(item.Node);
    }

    private void Treemap_ItemContextMenuRequested(object? sender, TreemapItem? item)
    {
        var menu = new ContextMenu { Placement = PlacementMode.MousePoint };

        if (item?.Node is not null)
        {
            var zoom = new MenuItem { Header = "Zoom into \"" + Truncate(item.Label, 48) + "\"" };
            zoom.Click += (_, _) => _viewModel.Treemap.ZoomTo(item.Node!);
            menu.Items.Add(zoom);
        }

        // File tiles only (v1.1.0): the treemap offers deletion for real files.
        // Folder deletion lives in the Directory Explorer grid (authorized
        // 2026-12-16); the treemap zooms rather than deletes directory tiles.
        if (item is { IsDirectory: false } && !_viewModel.ReadOnlyModeEnabled && item.File.Path is not null)
        {
            menu.Items.Add(new Separator());
            AddDeletionItems(menu, new[] { item.File });
        }

        var back = new MenuItem { Header = "Go back" };
        back.Click += (_, _) => _viewModel.Treemap.GoBack();
        menu.Items.Add(back);

        var root = new MenuItem { Header = "Go to top level" };
        root.Click += (_, _) => _viewModel.Treemap.GoToRoot();
        menu.Items.Add(root);

        if (!string.IsNullOrEmpty(item?.Path))
        {
            menu.Items.Add(new Separator());
            var copy = new MenuItem { Header = "Copy path" };
            copy.Click += (_, _) => TrySetClipboard(item!.Path);
            menu.Items.Add(copy);
        }

        menu.IsOpen = true;
    }

    // ---------- File deletion (v1.1.0) ----------

    /// <summary>
    /// Vector trash-can geometry (16×16 design space) used as the destructive-action
    /// menu icon, matching the ABServers flat-icon style.
    /// </summary>
    private const string TrashCanGeometry =
        "M5.5,4.8 L14.5,4.8 L14.5,6.8 L5.5,6.8 Z " +
        "M7.4,4.8 L7.4,3.1 L7.9,2.6 L12.1,2.6 L12.6,3.1 L12.6,4.8 " +
        "M6.4,7.8 L13.6,7.8 L12.9,14.3 C12.85,14.8 12.45,15.15 12,15.15 " +
        "L8,15.15 C7.55,15.15 7.15,14.8 7.1,14.3 Z";

    private static FrameworkElement CreateTrashCanIcon(Brush brush) =>
        new Path
        {
            Data = Geometry.Parse(TrashCanGeometry),
            Fill = brush,
            Stretch = Stretch.Uniform,
            Width = 16,
            Height = 16
        };

    private List<FileEntry> SelectedLargestFiles() =>
        LargestFilesGrid.SelectedItems.Cast<FileRowVM>().Select(r => r.Entry).ToList();

    private void LargestFilesGrid_ContextMenuOpening(object sender, ContextMenuEventArgs e)
    {
        var files = SelectedLargestFiles();
        if (files.Count == 0) return; // right-click on header/empty area: leave default

        var menu = new ContextMenu { Placement = PlacementMode.MousePoint };
        AddDeletionItems(menu, files);
        e.Handled = true; // suppress the default (empty) context menu
        menu.IsOpen = true;
    }

    /// <summary>
    /// Adds the two destructive actions (recycle / permanent) to a context menu.
    /// Disabled entirely while Read-Only Mode is on (spec §9) — the service layer
    /// would refuse the operation anyway, but the UI must not offer it.
    /// </summary>
    private void AddDeletionItems(ContextMenu menu, IReadOnlyList<FileEntry> files)
    {
        var enabled = !_viewModel.ReadOnlyModeEnabled;
        var danger = Application.Current.TryFindResource("Brush.Danger") as Brush ?? Brushes.Red;

        var recycle = new MenuItem
        {
            Header = "Delete (to Recycle Bin)",
            InputGestureText = "Del",
            IsEnabled = enabled && files.Count > 0,
            Foreground = danger,
            Icon = CreateTrashCanIcon(danger)
        };
        recycle.Click += (_, _) => _viewModel.RequestDeletion(files, DeletionDisposition.RecycleBin);
        menu.Items.Add(recycle);

        var permanent = new MenuItem
        {
            Header = "Permanently Delete",
            InputGestureText = "Shift+Del",
            IsEnabled = enabled && files.Count > 0,
            Foreground = danger,
            Icon = CreateTrashCanIcon(danger)
        };
        permanent.Click += (_, _) => _viewModel.RequestDeletion(files, DeletionDisposition.Permanent);
        menu.Items.Add(permanent);
    }

    private void LargestFilesGrid_PreviewKeyDown(object sender, KeyEventArgs e)
    {
        if (_viewModel.ReadOnlyModeEnabled) return;

        var files = SelectedLargestFiles();
        if (files.Count == 0) return;

        if (e.Key == Key.Delete)
        {
            _viewModel.RequestDeletion(files, DeletionDisposition.RecycleBin);
            e.Handled = true;
        }
        else if (e.Key == Key.System && e.SystemKey == Key.Delete)
        {
            _viewModel.RequestDeletion(files, DeletionDisposition.Permanent);
            e.Handled = true;
        }
    }

    // ---------- Helpers ----------

    private static void TrySetClipboard(string text)
    {
        try { Clipboard.SetText(text); }
        catch { /* clipboard busy — ignore */ }
    }

    private static string Truncate(string value, int max) =>
        value.Length <= max ? value : value.Substring(0, max - 1) + "…";
}