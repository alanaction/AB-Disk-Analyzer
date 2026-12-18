using System.Collections.Concurrent;
using System.Collections.ObjectModel;
using System.IO;
using System.Windows;
using System.Windows.Input;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Analysis;
using ABDiskAnalyzer.Services.Deletion;
using ABDiskAnalyzer.Services.Reporting;
using ABDiskAnalyzer.Services.Scanning;
using ABDiskAnalyzer.Services.Snapshots;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.ViewModels;

public sealed class MainViewModel : ObservableObject, IDisposable
{
    private readonly ScanEngine _engine = AppServices.Engine;
    private ScanResult? _currentResult;
    private string _selectedRoot = "";
    private string _statusText = "Ready";
    private bool _isScanning;
    private bool _isPaused;
    private long _filesFound, _foldersFound, _bytesAnalyzed, _errorCount;
    private string _elapsedText = "00:00:00";
    private string _rateText = "0 /s";
    private string _currentLocation = "";
    private string _searchText = "";
    private int _selectedTabIndex;
    private string _volumeName = "";
    private string _fileSystemName = "";
    private long _volumeTotal, _volumeUsed, _volumeFree;
    private double _volumePercentUsed;
    private string _storageNotice = "";

    // Volume / drive info
    public string VolumeName { get => _volumeName; private set => Set(ref _volumeName, value); }
    public string FileSystemName { get => _fileSystemName; private set => Set(ref _fileSystemName, value); }
    public long VolumeTotal { get => _volumeTotal; private set { if (Set(ref _volumeTotal, value)) OnPropertyChanged(nameof(VolumeTotalText)); } }
    public long VolumeUsed { get => _volumeUsed; private set { if (Set(ref _volumeUsed, value)) OnPropertyChanged(nameof(VolumeUsedText)); } }
    public long VolumeFree { get => _volumeFree; private set { if (Set(ref _volumeFree, value)) OnPropertyChanged(nameof(VolumeFreeText)); } }
    public double VolumePercentUsed { get => _volumePercentUsed; private set { if (Set(ref _volumePercentUsed, value)) OnPropertyChanged(nameof(VolumePercentUsedText)); } }

    public string VolumeTotalText => SizeFormatter.FormatWithUnit(VolumeTotal, SizeMode, Precision);
    public string VolumeUsedText => SizeFormatter.FormatWithUnit(VolumeUsed, SizeMode, Precision);
    public string VolumeFreeText => SizeFormatter.FormatWithUnit(VolumeFree, SizeMode, Precision);
    public string VolumePercentUsedText => VolumePercentUsed.ToString("P1");
    public string StorageNotice { get => _storageNotice; private set => Set(ref _storageNotice, value); }

    private SizeUnitMode SizeMode => AppServices.Settings.Current.SizeUnit;
    private int Precision => AppServices.Settings.Current.DecimalPrecision;

    // Scan state
    public string SelectedRoot { get => _selectedRoot; private set { if (Set(ref _selectedRoot, value)) OnPropertyChanged(nameof(SelectedRootDisplay)); } }
    public string SelectedRootDisplay => string.IsNullOrEmpty(_selectedRoot) ? "No location selected" : _selectedRoot;
    public string StatusText { get => _statusText; private set => Set(ref _statusText, value); }
    public bool IsScanning { get => _isScanning; private set { if (Set(ref _isScanning, value)) { OnPropertyChanged(nameof(CanStartScan)); OnPropertyChanged(nameof(CanPause)); OnPropertyChanged(nameof(CanResume)); OnPropertyChanged(nameof(CanStop)); } } }
    public bool IsPaused { get => _isPaused; private set { if (Set(ref _isPaused, value)) { OnPropertyChanged(nameof(CanPause)); OnPropertyChanged(nameof(CanResume)); } } }
    public bool CanStartScan => !IsScanning;
    public bool CanPause => IsScanning && !IsPaused;
    public bool CanResume => IsScanning && IsPaused;
    public bool CanStop => IsScanning;
    public long FilesFound { get => _filesFound; private set { if (Set(ref _filesFound, value)) OnPropertyChanged(nameof(FilesFoundText)); } }
    public long FoldersFound { get => _foldersFound; private set { if (Set(ref _foldersFound, value)) OnPropertyChanged(nameof(FoldersFoundText)); } }
    public long BytesAnalyzed { get => _bytesAnalyzed; private set { if (Set(ref _bytesAnalyzed, value)) OnPropertyChanged(nameof(BytesAnalyzedText)); } }
    public long ErrorCount { get => _errorCount; private set { if (Set(ref _errorCount, value)) OnPropertyChanged(nameof(ErrorCountText)); } }
    public string FilesFoundText => _filesFound.ToString("N0");
    public string FoldersFoundText => _foldersFound.ToString("N0");
    public string BytesAnalyzedText => SizeFormatter.FormatWithUnit(_bytesAnalyzed, SizeMode, Precision);
    public string ErrorCountText => _errorCount.ToString("N0");
    public string ElapsedText { get => _elapsedText; private set => Set(ref _elapsedText, value); }
    public string RateText { get => _rateText; private set => Set(ref _rateText, value); }
    public string CurrentLocation { get => _currentLocation; private set => Set(ref _currentLocation, value); }
    public int SelectedTabIndex { get => _selectedTabIndex; set => Set(ref _selectedTabIndex, value); }

    public string SearchText
    {
        get => _searchText;
        set
        {
            if (Set(ref _searchText, value ?? ""))
            {
                Explorer.Filter = _searchText;
                LargestFiles.Search = _searchText;
                FileTypes.Search = _searchText;
            }
        }
    }

    // Tab view models
    public DirectoryExplorerViewModel Explorer { get; } = new();
    public TreemapViewModel Treemap { get; } = new();
    public LargestFilesViewModel LargestFiles { get; } = new();
    public LargestFoldersViewModel LargestFolders { get; } = new();
    public FileTypesViewModel FileTypes { get; } = new();
    public FileAgeViewModel FileAge { get; } = new();
    public DuplicatesViewModel Duplicates { get; } = new();
    public ComparisonViewModel Comparison { get; } = new();
    public ErrorsViewModel Errors { get; } = new();

    public ObservableCollection<string> RecentLocations { get; } = new();

    // Commands
    public ICommand SelectDriveCommand { get; }
    public ICommand SelectFolderCommand { get; }
    public ICommand EnterUncCommand { get; }
    public ICommand StartScanCommand { get; }
    public ICommand PauseCommand { get; }
    public ICommand ResumeCommand { get; }
    public ICommand StopCommand { get; }
    public ICommand RefreshCommand { get; }
    public ICommand CompareScansCommand { get; }
    public ICommand ExportCommand { get; }
    public ICommand OpenSettingsCommand { get; }
    public ICommand ToggleThemeCommand { get; }
    public ICommand AboutCommand { get; }
    public ICommand SaveSnapshotCommand { get; }
    public ICommand RunDuplicateScanCommand { get; }
    public ICommand OpenRecentCommand { get; }

    private readonly System.Windows.Threading.DispatcherTimer _elapsedTimer;
    private System.Diagnostics.Stopwatch? _scanStopwatch;
    // True once the current scan has finished (completed or failed). Guards
    // OnScanProgress against stale queued Progress<T> callbacks overwriting
    // the final status text.
    private bool _scanDone;
    private ConcurrentDictionary<string, List<FileEntry>>? _filesByDirectory;
    private readonly FileDeletionService _deletion = new();

    public MainViewModel()
    {
        AppServices.Settings.Load();
        AppLogger.Configure(AppServices.Settings.Current.DiagnosticLogging);

        SelectDriveCommand = new RelayCommand(_ => SelectDrive(), _ => CanStartScan);
        SelectFolderCommand = new RelayCommand(_ => SelectFolder(), _ => CanStartScan);
        EnterUncCommand = new RelayCommand(_ => EnterUnc(), _ => CanStartScan);
        StartScanCommand = new AsyncRelayCommand(StartScanAsync, () => CanStartScan);
        PauseCommand = new RelayCommand(_ => { _engine.Pause(); IsPaused = true; StatusText = "Paused"; }, _ => CanPause);
        ResumeCommand = new RelayCommand(_ => { _engine.Resume(); IsPaused = false; StatusText = "Scanning"; }, _ => CanResume);
        StopCommand = new RelayCommand(_ => { _engine.Stop(); }, _ => CanStop);
        RefreshCommand = new AsyncRelayCommand(RefreshAsync, () => CanStartScan);
        CompareScansCommand = new RelayCommand(_ => CompareScans());
        ExportCommand = new AsyncRelayCommand(ExportAsync, () => _currentResult is not null);
        OpenSettingsCommand = new RelayCommand(_ => OpenSettings());
        ToggleThemeCommand = new RelayCommand(_ => CycleTheme());
        AboutCommand = new RelayCommand(_ => ShowAbout());
        SaveSnapshotCommand = new RelayCommand(_ => SaveSnapshot(), _ => _currentResult is not null);
        RunDuplicateScanCommand = new AsyncRelayCommand(RunDuplicateScanAsync, () => _currentResult is not null && !Duplicates.IsRunning);
        OpenRecentCommand = new RelayCommand(_ => OpenRecent());

        _elapsedTimer = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
        _elapsedTimer.Tick += (_, _) => UpdateElapsed();

        Treemap.SetFileProvider(GetFilesInDirectory);
        foreach (var r in AppServices.Settings.Current.RecentLocations) RecentLocations.Add(r);
        StatusText = "Ready";
    }

    // ---------- Location selection ----------

    private void SelectDrive()
    {
        var vm = new DrivePickerViewModel();
        var window = new Views.DrivePickerWindow { DataContext = vm, Owner = System.Windows.Application.Current?.MainWindow };
        if (window.ShowDialog() == true && vm.ConfirmedPath.Length > 0)
        {
            SelectedRoot = vm.ConfirmedPath;
            UpdateVolumeInfo(SelectedRoot);
        }
    }

    private void SelectFolder()
    {
        var dialog = new Microsoft.Win32.OpenFolderDialog
        {
            Title = "Select folder to analyze",
            Multiselect = false
        };
        if (!string.IsNullOrEmpty(_selectedRoot))
        {
            try { dialog.InitialDirectory = _selectedRoot; } catch { /* invalid path */ }
        }
        if (dialog.ShowDialog() == true)
        {
            SelectedRoot = dialog.FolderName;
            UpdateVolumeInfo(SelectedRoot);
        }
    }

    private void EnterUnc()
    {
        var dialog = new Views.PromptWindow
        {
            Title = "Enter network path",
            PromptText = "UNC path (e.g. \\\\server\\share or \\\\server\\share\\folder):",
            InitialText = "",
            Owner = System.Windows.Application.Current?.MainWindow
        };
        if (dialog.ShowDialog() == true && !string.IsNullOrWhiteSpace(dialog.ResultText))
        {
            SelectedRoot = dialog.ResultText.Trim();
            UpdateVolumeInfo(SelectedRoot);
        }
    }

    private void OpenRecent()
    {
        var menu = new System.Windows.Controls.ContextMenu();
        var recents = AppServices.Settings.Current.RecentLocations;
        if (recents.Count == 0)
        {
            menu.Items.Add(new System.Windows.Controls.MenuItem { Header = "No recent locations", IsEnabled = false });
        }
        else
        {
            foreach (var path in recents)
            {
                var item = new System.Windows.Controls.MenuItem { Header = path, ToolTip = path };
                item.Click += (_, _) => { SelectedRoot = path; UpdateVolumeInfo(path); };
                menu.Items.Add(item);
            }
            menu.Items.Add(new System.Windows.Controls.Separator());
            var clear = new System.Windows.Controls.MenuItem { Header = "Clear recent locations" };
            clear.Click += (_, _) =>
            {
                AppServices.Settings.Current.RecentLocations.Clear();
                AppServices.Settings.Save();
                RecentLocations.Clear();
            };
            menu.Items.Add(clear);
        }
        menu.IsOpen = true;
    }

    /// <summary>Opens a recently scanned location (invoked from the Recent menu).</summary>
    public void OpenRecentLocation(string path)
    {
        SelectedRoot = path;
        UpdateVolumeInfo(path);
    }

    private void UpdateVolumeInfo(string path)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(path)) { ClearVolumeInfo(); return; }
            var drive = new DriveInfo(Path.GetPathRoot(path) ?? path);
            VolumeName = string.IsNullOrEmpty(drive.VolumeLabel) ? "(no label)" : drive.VolumeLabel;
            try
            {
                var sb = new System.Text.StringBuilder(64);
                if (NativeMethods.GetVolumeInformationW(drive.Name, sb, 0, out _, out _, out _, sb, 0))
                    FileSystemName = sb.Length > 0 ? sb.ToString() : drive.DriveFormat;
                else
                    FileSystemName = drive.DriveFormat;
            }
            catch { FileSystemName = drive.DriveFormat; }

            if (drive.IsReady)
            {
                VolumeTotal = drive.TotalSize;
                VolumeFree = drive.AvailableFreeSpace;
                VolumeUsed = Math.Max(0, VolumeTotal - VolumeFree);
                VolumePercentUsed = VolumeTotal > 0 ? (double)VolumeUsed / VolumeTotal : 0;
            }
            else
            {
                ClearVolumeInfo();
                StorageNotice = "Drive is not ready or the path is unreachable.";
            }
            StorageNotice = "";
        }
        catch (Exception ex)
        {
            AppLogger.Warn($"Volume info failed for {path}: {ex.Message}");
            ClearVolumeInfo();
        }
    }

    private void ClearVolumeInfo()
    {
        VolumeName = ""; FileSystemName = ""; VolumeTotal = 0; VolumeUsed = 0; VolumeFree = 0; VolumePercentUsed = 0;
    }

    // ---------- Scanning ----------

    private ScanOptions BuildScanOptions(params string[] roots)
    {
        var s = AppServices.Settings.Current;
        return new ScanOptions
        {
            RootPaths = roots,
            MaxParallelism = Math.Max(1, s.MaxConcurrency),
            NetworkParallelism = Math.Max(1, s.NetworkConcurrency),
            FollowReparsePoints = s.FollowReparsePoints,
            IncludeHidden = s.IncludeHidden,
            IncludeSystem = s.IncludeSystem,
            ExcludedDirectories = new HashSet<string>(s.ExcludedDirectories, StringComparer.OrdinalIgnoreCase),
            ExcludedExtensions = new HashSet<string>(s.ExcludedExtensions, StringComparer.OrdinalIgnoreCase),
            DeduplicateHardLinks = s.HardLinkHandling == HardLinkMode.Deduplicate
        };
    }

    private async Task StartScanAsync()
    {
        if (string.IsNullOrWhiteSpace(_selectedRoot))
        {
            StatusText = "Select a drive or folder first.";
            return;
        }

        BeginScanState();
        _scanStopwatch = System.Diagnostics.Stopwatch.StartNew();
        _elapsedTimer.Start();

        var progress = new Progress<ScanProgress>(OnScanProgress);
        try
        {
            var options = BuildScanOptions(_selectedRoot);
            var result = await _engine.ScanAsync(options, progress);
            OnScanCompleted(result);
        }
        catch (Exception ex)
        {
            AppLogger.Error("Scan failed", ex);
            _scanDone = true;
            StatusText = "Scan failed: " + ex.Message;
        }
        finally
        {
            EndScanState();
            _elapsedTimer.Stop();
        }
    }

    private async Task RefreshAsync()
    {
        if (!string.IsNullOrWhiteSpace(_selectedRoot))
            await StartScanAsync();
    }

    private void BeginScanState()
    {
        _scanDone = false;
        IsScanning = true;
        IsPaused = false;
        StatusText = "Scanning";
        FilesFound = 0; FoldersFound = 0; BytesAnalyzed = 0; ErrorCount = 0;
        CurrentLocation = "";
        _filesByDirectory = null;
        Explorer.Result = null;
        Treemap.SetRoot(null);
        LargestFiles.Clear();
        LargestFolders.Clear();
        FileTypes.Clear();
        FileAge.Clear();
        Errors.Clear();
        Duplicates.BeginRun();
        Duplicates.SetStage("Not run");
        Duplicates.SetProgress(0);
        Comparison.Clear();
    }

    private void EndScanState()
    {
        IsScanning = false;
        IsPaused = false;
    }

    private void OnScanProgress(ScanProgress p)
    {
        FilesFound = p.FilesFound;
        FoldersFound = p.FoldersFound;
        BytesAnalyzed = p.BytesScanned;
        ErrorCount = p.Errors;
        CurrentLocation = p.CurrentPath;
        // Progress<T> callbacks are queued on the dispatcher; after the scan finishes,
        // already-queued callbacks can still arrive and would otherwise overwrite the
        // final status ("Scan completed" / "Cancelled") with the stale "Scanning".
        if (!_scanDone) StatusText = p.Status;
        Explorer.OnScanProgress();
    }

    private void UpdateElapsed()
    {
        if (_scanStopwatch is null) return;
        ElapsedText = _scanStopwatch.Elapsed.ToString(@"hh\:mm\:ss");
        RateText = _scanStopwatch.Elapsed.TotalSeconds > 0
            ? ((FilesFound / _scanStopwatch.Elapsed.TotalSeconds).ToString("N0") + " files/s")
            : "0 /s";
    }

    private void OnScanCompleted(ScanResult result)
    {
        _scanDone = true;
        _currentResult = result;
        _scanStopwatch?.Stop();
        ElapsedText = result.Duration.ToString(@"hh\:mm\:ss");
        RateText = result.FilesPerSecond.ToString("N0") + " files/s";
        StatusText = result.Cancelled ? "Cancelled (partial results)" : "Scan completed";

        Explorer.Result = result;
        Treemap.SetRoot(result.Root);
        LargestFiles.SetFiles(result.Files, result.TotalLogicalSize);
        LargestFolders.SetFrom(result.Root, result.TotalLogicalSize);
        Errors.SetFrom(result);

        // Heavier analyses on a background thread (shared with the v1.1.0
        // post-deletion refresh so both paths stay identical).
        RunHeavyAggregation(result);

        AppServices.Settings.AddRecentLocation(result.RootPath);
        RecentLocations.Clear();
        foreach (var r in AppServices.Settings.Current.RecentLocations) RecentLocations.Add(r);

        StorageNotice = BuildStorageNotice(result);
    }

    private static string BuildStorageNotice(ScanResult result)
    {
        var notes = new List<string>();
        if (result.Cancelled) notes.Add("Scan was cancelled — totals cover only the enumerated portion.");
        if (result.ErrorCount > 0)
            notes.Add($"{result.ErrorCount:N0} path(s) could not be read (see Scan Errors tab); totals may be understated.");
        notes.Add("Scanned totals exclude file system metadata, reserved space and inaccessible data; " +
                   "they will not always equal the volume's used space reported by Windows.");
        return string.Join(" ", notes);
    }

    private IEnumerable<FileEntry> GetFilesInDirectory(DirectoryNode node)
    {
        var map = _filesByDirectory;
        if (map is not null && map.TryGetValue(node.Path, out var list)) return list;
        return Enumerable.Empty<FileEntry>();
    }

    // ---------- File deletion (v1.1.0) ----------

    /// <summary>
    /// Read-Only Mode indicator. The authoritative enforcement lives in
    /// FileDeletionService (throws ReadOnlyModeException), so no UI path can bypass it.
    /// </summary>
    public bool ReadOnlyModeEnabled => AppServices.Settings.Current.ReadOnlyMode;

    /// <summary>Re-raises settings-dependent bindings (called after the Settings dialog closes).</summary>
    public void NotifySettingsChanged()
    {
        OnPropertyChanged(nameof(ReadOnlyModeEnabled));
        // v1.2.1: "Show folder connection lines" applies without a restart — the
        // explorer rebuilds its rows so every row captures the new value (spec §9).
        Explorer.NotifyConnectorLinesSettingChanged();
    }

    /// <summary>
    /// Orchestrates a deletion request from any file- or folder-bearing view:
    ///  1. Never deletes the scanned root itself (the live tree is anchored to it).
    ///  2. Splits recyclable targets from network (non-recyclable) ones — network
    ///     paths get their own explicit permanent-deletion confirmation (spec §5).
    ///  3. Shows the custom themed confirmation dialog (Cancel is the default).
    ///  4. Runs the deletion on a background thread with a progress window and
    ///     cancel-remaining support.
    ///  5. Applies successful removals to the current scan result in place and
    ///     refreshes every bound view (no rescan).
    ///  6. Shows the results report; failed/skipped targets stay in the results.
    /// </summary>
    public void RequestDeletion(IReadOnlyList<FileEntry> entries, DeletionDisposition disposition)
    {
        if (entries.Count == 0) return;
        if (AppServices.Settings.Current.ReadOnlyMode)
        {
            StatusText = "Read-Only Mode is enabled — file and folder deletion is disabled. Enable file management in Settings to delete files or folders.";
            return;
        }

        // The scanned root itself is never deleted: the live tree, treemap and all
        // aggregates are anchored to that node. The service layer also refuses drive
        // and share roots; this guard covers folder-scanned roots (e.g. E:\Data).
        var rootPath = _currentResult?.RootPath;
        IReadOnlyList<FileEntry> targets = entries;
        string rootExclusionNote = "";
        if (!string.IsNullOrWhiteSpace(rootPath))
        {
            string normalizedRoot = rootPath.TrimEnd('\\');
            var excluded = entries.Where(e => e.Path.TrimEnd('\\').Equals(normalizedRoot, StringComparison.OrdinalIgnoreCase)).ToList();
            if (excluded.Count > 0)
            {
                targets = entries.Where(e => !e.Path.TrimEnd('\\').Equals(normalizedRoot, StringComparison.OrdinalIgnoreCase)).ToList();
                rootExclusionNote = $"{excluded.Count:N0} selected item(s) matched the scanned root and were not deleted.";
                if (targets.Count == 0)
                {
                    StatusText = "Nothing deleted — the scanned root cannot be deleted from within the scan.";
                    return;
                }
            }
        }

        var owner = System.Windows.Application.Current?.MainWindow;
        var allItems = new List<DeletionItemResult>();
        bool anyCancelled = false;

        // Spec §5: network shares have no Recycle Bin — they must be offered for
        // permanent deletion as a separate, explicitly authorised operation.
        List<FileEntry> recycleBatch = new(), networkBatch = new();
        if (disposition == DeletionDisposition.RecycleBin)
        {
            foreach (var e in targets)
                (FileDeletionService.IsNetworkPath(e.Path) ? networkBatch : recycleBatch).Add(e);
        }
        else
        {
            networkBatch = targets.ToList(); // permanent disposition: one confirmation covers the batch
        }

        if (recycleBatch.Count > 0)
        {
            string? notice = networkBatch.Count > 0
                ? $"{networkBatch.Count:N0} file(s) are on network locations where the Recycle Bin is unavailable — they will be offered for permanent deletion separately."
                : null;
            if (ConfirmDeletion(owner, recycleBatch, DeletionDisposition.RecycleBin, notice))
                CollectItems(allItems, RunDeletion(recycleBatch, DeletionDisposition.RecycleBin));
            else
                anyCancelled = true;
        }

        if (networkBatch.Count > 0)
        {
            string? notice = disposition == DeletionDisposition.RecycleBin
                ? "Network-share files cannot be moved to the Recycle Bin; permanent deletion is the only option for these locations."
                : null;
            if (ConfirmDeletion(owner, networkBatch, DeletionDisposition.Permanent, notice))
                CollectItems(allItems, RunDeletion(networkBatch, DeletionDisposition.Permanent));
            else
                anyCancelled = true;
        }

        if (allItems.Count == 0)
        {
            StatusText = anyCancelled ? "Deletion cancelled — nothing was removed." : "Nothing deleted.";
            if (rootExclusionNote.Length > 0) StatusText += " " + rootExclusionNote;
            return;
        }

        ApplyDeletionToCurrentResult(allItems);

        var report = new DeletionReport();
        foreach (var item in allItems) report.Items.Add(item);
        report.Cancelled = anyCancelled;

        StatusText = $"Deletion complete: {report.RecycledCount:N0} recycled, {report.DeletedCount:N0} permanently deleted, " +
                     $"{report.FailedCount:N0} failed, {report.SkippedCount:N0} skipped.";
        if (rootExclusionNote.Length > 0) StatusText += " " + rootExclusionNote;

        new Views.DeletionResultsWindow(report, disposition == DeletionDisposition.RecycleBin ? "Recycle Bin" : "Permanent")
        { Owner = owner }.ShowDialog();
    }

    private static void CollectItems(List<DeletionItemResult> target, DeletionReport report)
    {
        foreach (var item in report.Items) target.Add(item);
    }

    /// <summary>Shows the custom confirmation dialog. Returns true only on explicit approval.</summary>
    private static bool ConfirmDeletion(System.Windows.Window? owner, IReadOnlyList<FileEntry> files,
                                        DeletionDisposition disposition, string? notice = null)
    {
        // Folder deletion (authorized 2026-12-16): the wording adapts when the batch
        // contains folders so the user is never misled about what will be removed.
        bool hasFolders = false;
        foreach (var f in files)
            if ((f.Attributes & (uint)System.IO.FileAttributes.Directory) != 0) { hasFolders = true; break; }
        string what = hasFolders ? "files/folders" : "files";

        string warning = disposition == DeletionDisposition.Permanent
            ? $"These {what} will be permanently deleted and cannot be recovered from the Recycle Bin."
            : $"Are you sure you want to move these {what} to the Recycle Bin?";
        string title = disposition == DeletionDisposition.Permanent
            ? $"Permanently delete {what}"
            : $"Move {what} to Recycle Bin";

        var dialog = new Views.DeleteConfirmationWindow(title, warning, files, disposition, notice)
        { Owner = owner };
        dialog.ShowDialog();
        return dialog.Confirmed;
    }

    /// <summary>
    /// Runs the deletion service on a background thread while showing the progress
    /// window. The window is modal; the service completes independently and closes
    /// it via the dispatcher.
    /// </summary>
    private DeletionReport RunDeletion(List<FileEntry> files, DeletionDisposition disposition)
    {
        using var cts = new CancellationTokenSource();
        var progressWindow = new Views.DeletionProgressWindow(cts)
        { Owner = System.Windows.Application.Current?.MainWindow };

        DeletionReport report = new();
        Exception? failure = null;
        var progress = new Progress<DeletionProgressUpdate>(progressWindow.Report);

        var task = Task.Run(() =>
        {
            try
            {
                report = _deletion.Execute(files, disposition, progress, cts.Token);
            }
            catch (Exception ex)
            {
                failure = ex; // surfaced on the UI thread below
            }
            finally
            {
                System.Windows.Application.Current?.Dispatcher.Invoke(progressWindow.Complete);
            }
        });

        progressWindow.ShowDialog(); // blocks until Complete() is invoked from the task
        _ = task;                    // task is finished by the time ShowDialog returns

        if (failure is not null)
        {
            AppLogger.Error("Deletion operation failed", failure);
            StatusText = "Deletion failed: " + failure.Message;
        }
        return report;
    }

    /// <summary>
    /// Applies successful deletions to the current scan result in place and refreshes
    /// every bound view: file lists, folder rows, treemap, file types, file age,
    /// duplicate groups, status bar and volume capacity. Sorting, filtering and
    /// expanded state survive because the underlying collections are rebuilt from
    /// the same (mutated) result — no rescan. Folder successes (authorized
    /// 2026-12-16) detach their tree node and subtract the whole subtree from every
    /// ancestor via <see cref="ScanResultUpdater"/>.
    /// </summary>
    private void ApplyDeletionToCurrentResult(List<DeletionItemResult> items)
    {
        var result = _currentResult;
        if (result is null) return;

        var successes = items.Where(i => i.Status is DeletionStatus.Recycled or DeletionStatus.Deleted).ToList();
        if (successes.Count == 0) return;

        // 1. Mutate the scan result: shared file list, totals, directory-node chain.
        var summary = ScanResultUpdater.ApplyRemovedFiles(result, successes);

        // 2. Keep the treemap's directory→files map consistent immediately. Files
        //    living under a deleted folder are gone with it; their map group is dropped.
        var map = _filesByDirectory;
        if (map is not null)
        {
            var removed = new HashSet<string>(successes.Select(s => s.Path), StringComparer.OrdinalIgnoreCase);
            var deletedFolderPrefixes = successes.Where(s => s.IsDirectory)
                .Select(s => s.Path.TrimEnd('\\') + "\\")
                .ToList();
            foreach (var g in successes.GroupBy(s => Path.GetDirectoryName(s.Path) ?? "", StringComparer.OrdinalIgnoreCase))
            {
                if (!map.TryGetValue(g.Key, out var list)) continue;

                bool underDeletedFolder = false;
                foreach (var prefix in deletedFolderPrefixes)
                    if (IsUnderDeletedPrefix(g.Key, prefix)) { underDeletedFolder = true; break; }

                if (underDeletedFolder)
                {
                    map.TryRemove(g.Key, out _); // every file in this group lived under a deleted folder
                }
                else
                {
                    list.RemoveAll(f => removed.Contains(f.Path));
                    if (list.Count == 0) map.TryRemove(g.Key, out _);
                }
            }
        }

        // 3. Refresh the bound views.
        LargestFiles.UpdateTotalSize(result.TotalLogicalSize); // also rebuilds rows
        LargestFolders.SetFrom(result.Root, result.TotalLogicalSize);
        Explorer.Rebuild();
        Duplicates.RemovePaths(successes.Select(s => s.Path), successes.Where(s => s.IsDirectory).Select(s => s.Path));
        Treemap.RefreshItems();
        RunHeavyAggregation(result); // File types / File age / directory map, on a background thread

        // 4. Status-bar counters follow what was ACTUALLY removed from the result.
        FilesFound = Math.Max(0, FilesFound - summary.FilesRemoved);
        FoldersFound = Math.Max(0, FoldersFound - summary.FoldersRemoved);
        BytesAnalyzed = Math.Max(0, BytesAnalyzed - summary.LogicalRemoved);
        UpdateVolumeInfo(SelectedRoot);
    }

    /// <summary>True when <paramref name="dirPath"/> is the deleted folder itself or lies inside it.</summary>
    private static bool IsUnderDeletedPrefix(string dirPath, string prefix)
    {
        string trimmed = dirPath.TrimEnd('\\');
        string p = prefix.TrimEnd('\\');
        return trimmed.Equals(p, StringComparison.OrdinalIgnoreCase) ||
               (trimmed.Length > p.Length && trimmed.StartsWith(p, StringComparison.OrdinalIgnoreCase));
    }

    /// <summary>Recomputes the heavier aggregates (file types, file age, directory map) on a background thread.</summary>
    private void RunHeavyAggregation(ScanResult result)
    {
        Task.Run(() =>
        {
            try
            {
                var types = AnalysisService.GroupByType(result.Files, result.TotalLogicalSize);
                var ages = AnalysisService.GroupByAge(result.Files, result.TotalLogicalSize, DateTime.UtcNow);
                var byDir = new ConcurrentDictionary<string, List<FileEntry>>(StringComparer.OrdinalIgnoreCase);
                foreach (var f in result.Files)
                {
                    string dir = Path.GetDirectoryName(f.Path) ?? "";
                    byDir.AddOrUpdate(dir, _ => new List<FileEntry> { f }, (_, list) => { list.Add(f); return list; });
                }
                _filesByDirectory = byDir;

                System.Windows.Application.Current?.Dispatcher.Invoke(() =>
                {
                    FileTypes.SetRows(types);
                    FileAge.SetRows(ages);
                });
            }
            catch (Exception ex)
            {
                AppLogger.Warn("Aggregation refresh failed: " + ex.Message);
            }
        });
    }

    // ---------- Duplicate detection ----------

    private async Task RunDuplicateScanAsync()
    {
        if (_currentResult is null) return;
        var finder = new DuplicateFinder();
        finder.StageChanged += s => System.Windows.Application.Current?.Dispatcher.Invoke(() => Duplicates.SetStage(s));
        finder.ProgressChanged += p => System.Windows.Application.Current?.Dispatcher.Invoke(() => Duplicates.SetProgress(p));

        Duplicates.BeginRun();
        Duplicates.IsRunning = true;
        using var cts = new CancellationTokenSource();
        try
        {
            var groups = await finder.FindAsync(
                _currentResult.Files,
                Duplicates.MinFileSize,
                Duplicates.VerifyBytes,
                Duplicates.CheckHardLinks,
                cts.Token);

            foreach (var g in groups) Duplicates.AddGroup(g);
            Duplicates.EndRun();
            Duplicates.SetStage($"Complete: {groups.Count} group(s), recoverable {SizeFormatter.FormatWithUnit(Duplicates.TotalRecoverable, SizeMode, Precision)}");
        }
        catch (OperationCanceledException)
        {
            Duplicates.EndRun();
            Duplicates.SetStage("Cancelled");
        }
        finally
        {
            Duplicates.IsRunning = false;
        }
    }

    // ---------- Snapshots ----------

    private void SaveSnapshot()
    {
        if (_currentResult is null) return;
        var dialog = new Microsoft.Win32.SaveFileDialog
        {
            Title = "Save scan snapshot",
            Filter = "AB Disk Analyzer snapshot (*.abscan)|*.abscan",
            DefaultExt = ".abscan",
            FileName = "Scan-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".abscan"
        };
        if (dialog.ShowDialog() == true)
        {
            try
            {
                SnapshotService.Save(_currentResult, dialog.FileName);
                StatusText = "Snapshot saved: " + dialog.FileName;
            }
            catch (Exception ex)
            {
                StatusText = "Snapshot save failed: " + ex.Message;
            }
        }
    }

    private void CompareScans()
    {
        var dialog = new Microsoft.Win32.OpenFileDialog
        {
            Title = "Open previous snapshot (.abscan)",
            Filter = "Snapshots (*.abscan)|*.abscan|All files (*.*)|*.*",
            Multiselect = false
        };
        if (dialog.ShowDialog() != true) return;
        Comparison.SetPrevious(dialog.FileName);

        var dialog2 = new Microsoft.Win32.OpenFileDialog
        {
            Title = "Open current snapshot (.abscan)",
            Filter = "Snapshots (*.abscan)|*.abscan|All files (*.*)|*.*",
            Multiselect = false
        };
        if (dialog2.ShowDialog() == true)
        {
            Comparison.SetCurrent(dialog2.FileName);
            Comparison.Compare();
            SelectedTabIndex = 7; // Scan Comparison tab
        }
    }

    // ---------- Export ----------

    private async Task ExportAsync()
    {
        if (_currentResult is null) return;
        var scope = GetExportScopeForCurrentTab();
        await ExportScopeAsync(scope);
    }

    private string GetExportScopeForCurrentTab() => SelectedTabIndex switch
    {
        2 => "Largest files",
        3 => "Largest folders",
        4 => "File types",
        5 => "File age",
        6 => "Duplicate files",
        7 => "Scan comparison",
        8 => "Scan errors",
        _ => "Entire scan"
    };

    public async Task ExportScopeAsync(string scope)
    {
        if (_currentResult is null) return;
        var dialog = new Microsoft.Win32.SaveFileDialog
        {
            Title = $"Export — {scope}",
            Filter = "HTML report (*.html)|*.html|CSV (*.csv)|*.csv|JSON (*.json)|*.json",
            DefaultExt = ".html",
            FileName = $"ABDiskAnalyzer-{scope.Replace(' ', '-')}-{DateTime.Now:yyyyMMdd-HHmmss}"
        };
        if (dialog.ShowDialog() != true) return;

        try
        {
            var format = ExportService.DetectFormat(dialog.FileName);
            var data = BuildExportData(scope);
            await Task.Run(() => ExportService.Export(dialog.FileName, format, data));
            StatusText = $"Exported {scope} to {dialog.FileName}";
        }
        catch (Exception ex)
        {
            StatusText = "Export failed: " + ex.Message;
        }
    }

    private ExportData BuildExportData(string scope)
    {
        var result = _currentResult!;
        var s = AppServices.Settings.Current;
        var data = new ExportData
        {
            AppVersion = AppInfo.Version,
            ScanLocation = result.RootPath,
            ScanDateUtc = result.EndedUtc,
            ScanDuration = result.Duration,
            ScanCancelled = result.Cancelled
        };
        data.Summary.Add(new("Total logical size", SizeFormatter.FormatWithUnit(result.TotalLogicalSize, s.SizeUnit, s.DecimalPrecision)));
        data.Summary.Add(new("Total allocated size", SizeFormatter.FormatWithUnit(result.TotalAllocatedSize, s.SizeUnit, s.DecimalPrecision)));
        data.Summary.Add(new("Files", result.FileCount.ToString("N0")));
        data.Summary.Add(new("Folders", result.FolderCount.ToString("N0")));
        data.Summary.Add(new("Errors", result.ErrorCount.ToString("N0")));
        data.Notes.Add(AppServices.Settings.Current.ReadOnlyMode
            ? "Read-Only Mode is enabled: no files were modified, moved or deleted during this session."
            : "Read-Only Mode is disabled: file deletion was available during this session; see the deletion report for details.");
        data.Notes.Add(StorageNotice);

        switch (scope)
        {
            case "Largest files":
                data.Tables.Add(TableFromFiles("Largest files", LargestFiles.Rows, result.TotalLogicalSize));
                break;
            case "Largest folders":
                data.Tables.Add(TableFromFolders("Largest folders", LargestFolders.Rows));
                break;
            case "File types":
                data.Tables.Add(TableFromFileTypes("File types", FileTypes.Rows, result.TotalLogicalSize));
                break;
            case "File age":
                data.Tables.Add(TableFromFileAge("File age", FileAge.Rows));
                break;
            case "Duplicate files":
                data.Tables.Add(TableFromDuplicates("Duplicate files", Duplicates.Groups));
                break;
            case "Scan errors":
                data.Tables.Add(TableFromErrors("Scan errors", Errors.Rows));
                break;
            case "Scan comparison":
                data.Tables.Add(TableFromComparison("Scan comparison", Comparison.Rows));
                break;
            default: // Entire scan
                data.Tables.Add(TableFromFiles("Largest files (top 1000)", LargestFiles.Rows.Take(1000).ToList(), result.TotalLogicalSize));
                data.Tables.Add(TableFromFolders("Top-level folders", LargestFolders.Rows));
                data.Tables.Add(TableFromFileTypes("File types", FileTypes.Rows, result.TotalLogicalSize));
                data.Tables.Add(TableFromFileAge("File age", FileAge.Rows));
                data.Tables.Add(TableFromErrors("Scan errors (sampled)", Errors.Rows));
                break;
        }
        return data;
    }

    private static ExportTable TableFromFiles(string title, IEnumerable<FileRowVM> rows, long total)
    {
        var t = new ExportTable { Title = title, Columns = new[] { "Name", "Full path", "Size", "Allocated", "Modified (UTC)", "Extension", "% of total" } };
        foreach (var r in rows)
            t.Rows.Add(new[]
            {
                r.Name, r.FullPath,
                r.LogicalSize.ToString("N0"), r.AllocatedSize.ToString("N0"),
                r.ModifiedUtc.ToString("u"), r.Extension,
                r.PercentOfTotal.ToString("F2")
            });
        return t;
    }

    private static ExportTable TableFromFolders(string title, IEnumerable<FolderRowVM> rows)
    {
        var t = new ExportTable { Title = title, Columns = new[] { "Name", "Full path", "Size", "Files", "Folders", "% of total" } };
        foreach (var r in rows)
            t.Rows.Add(new[] { r.Name, r.FullPath, r.LogicalSize.ToString("N0"), r.FileCount.ToString("N0"), r.FolderCount.ToString("N0"), r.PercentOfTotal.ToString("F2") });
        return t;
    }

    private static ExportTable TableFromFileTypes(string title, IEnumerable<FileTypeRow> rows, long total)
    {
        var t = new ExportTable { Title = title, Columns = new[] { "Extension", "Category", "Files", "Total size", "Average", "Largest file", "% of total" } };
        foreach (var r in rows)
            t.Rows.Add(new[]
            {
                r.Extension, r.Category.ToString(), r.FileCount.ToString("N0"), r.TotalSize.ToString("N0"),
                (r.FileCount > 0 ? r.TotalSize / r.FileCount : 0).ToString("N0"),
                $"{SizeFormatter.Format(r.LargestFileSize, SizeUnitMode.Auto, 1)} — {r.LargestFilePath}",
                r.PercentOfTotal.ToString("F2")
            });
        return t;
    }

    private static ExportTable TableFromFileAge(string title, IEnumerable<FileAgeRow> rows)
    {
        var t = new ExportTable { Title = title, Columns = new[] { "Age bucket", "Files", "Total size", "% of total" } };
        foreach (var r in rows)
            t.Rows.Add(new[] { r.Label, r.FileCount.ToString("N0"), r.TotalSize.ToString("N0"), r.PercentOfTotal.ToString("F2") });
        return t;
    }

    private static ExportTable TableFromDuplicates(string title, IEnumerable<DuplicateGroup> groups)
    {
        var t = new ExportTable { Title = title, Columns = new[] { "Group", "File size", "Copies", "Recoverable", "Hard-linked", "Paths" } };
        int i = 1;
        foreach (var g in groups)
        {
            t.Rows.Add(new[] { i.ToString(), g.FileSize.ToString("N0"), g.Paths.Count.ToString(), g.RecoverableBytes.ToString("N0"), g.AllHardLinked ? "yes" : "no", string.Join(" | ", g.Paths) });
            i++;
        }
        return t;
    }

    private static ExportTable TableFromErrors(string title, IEnumerable<ScanError> errors)
    {
        var t = new ExportTable { Title = title, Columns = new[] { "Path", "Category", "Message" } };
        foreach (var e in errors)
            t.Rows.Add(new[] { e.Path, e.Category, e.Message });
        return t;
    }

    private static ExportTable TableFromComparison(string title, IEnumerable<ComparisonRow> rows)
    {
        var t = new ExportTable { Title = title, Columns = new[] { "Path", "Previous", "Current", "Delta", "% change", "State" } };
        foreach (var r in rows)
            t.Rows.Add(new[] { r.Path, r.PreviousSize.ToString("N0"), r.CurrentSize.ToString("N0"), r.Delta.ToString("N0"), r.PercentChange.ToString("F1"), r.State.ToString() });
        return t;
    }

    // ---------- Settings / theme / about ----------

    private void OpenSettings()
    {
        var window = new Views.SettingsWindow
        {
            Owner = System.Windows.Application.Current?.MainWindow,
            CheckForUpdatesAction = CheckForUpdatesAsync,
        };
        window.ShowDialog();
        // Apply theme changes immediately.
        ThemeService.Apply(AppServices.Settings.Current.Theme);
        AppLogger.Configure(AppServices.Settings.Current.DiagnosticLogging);
        NotifySettingsChanged(); // refresh Read-Only Mode badge and dependent bindings
    }

    private void CycleTheme()
    {
        var s = AppServices.Settings.Current;
        s.Theme = s.Theme switch
        {
            ThemeMode.Dark => ThemeMode.Light,
            ThemeMode.Light => ThemeMode.System,
            _ => ThemeMode.Dark
        };
        ThemeService.Apply(s.Theme);
        AppServices.Settings.Save();
        StatusText = "Theme: " + s.Theme;
    }

    private void ShowAbout()
    {
        var window = new Views.AboutWindow
        {
            Owner = System.Windows.Application.Current?.MainWindow,
            CheckForUpdatesAction = CheckForUpdatesAsync,
        };
        window.ShowDialog();
    }

    // ---------- Update system (v1.2.0) ----------

    /// <summary>Shows a one-time update-related notice (post-update success, rollback warning).</summary>
    public void ShowUpdateNotice(string message)
    {
        StatusText = message;
        AppLogger.Info("Update notice: " + message);
    }

    /// <summary>
    /// An automatic background check found an update: show the themed notification dialog.
    /// Never installs without explicit user approval (spec §6).
    /// </summary>
    public void NotifyUpdateAvailable(Services.Updates.UpdateResult result)
    {
        try
        {
            var vm = new UpdateViewModel { IsWorkInProgress = () => IsScanning };
            vm.ShowResult(result);
            var window = new Views.UpdateWindow(vm)
            {
                Owner = System.Windows.Application.Current?.MainWindow
            };
            window.ShowDialog();
        }
        catch (Exception ex)
        {
            AppLogger.Error("Update notification failed", ex);
            StatusText = "Update check found a new version, but the notification could not be shown.";
        }
    }

    /// <summary>
    /// Manual "Check for Updates" (Settings / About windows). Always reports the outcome
    /// explicitly — including "you are up to date" — and shows a skipped version too
    /// (spec §6: manual checks are never suppressed).
    /// </summary>
    private bool _updateCheckInFlight;

    public async Task CheckForUpdatesAsync()
    {
        // Prevent duplicate concurrent checks (spec §12): the About window button is
        // disabled while a check runs, but the same action is also reachable from the
        // Settings window — this guard is the authoritative single-flight lock.
        if (_updateCheckInFlight) return;
        _updateCheckInFlight = true;
        try
        {
            var vm = new UpdateViewModel { IsWorkInProgress = () => IsScanning };
            var result = await vm.CheckAsync().ConfigureAwait(true);

            switch (result.Outcome)
            {
                case Services.Updates.UpdateOutcome.UpdateAvailable:
                    NotifyUpdateAvailable(result);
                    break;
                case Services.Updates.UpdateOutcome.UpToDate:
                    StatusText = "You are running the latest version (" + AppInfo.Version + ").";
                    System.Windows.MessageBox.Show(
                        "You are running the latest version (" + AppInfo.Version + ").",
                        "AB Disk Analyzer — Updates", MessageBoxButton.OK, MessageBoxImage.Information);
                    break;
                case Services.Updates.UpdateOutcome.Failed:
                    StatusText = "Update check failed: " + result.Message;
                    System.Windows.MessageBox.Show(
                        "The update check failed: " + result.Message +
                        (string.IsNullOrEmpty(result.Diagnostics) ? "" : "\n\nDetails: " + result.Diagnostics),
                        "AB Disk Analyzer — Updates", MessageBoxButton.OK, MessageBoxImage.Warning);
                    break;
                default:
                    StatusText = result.Message;
                    break;
            }
        }
        finally
        {
            _updateCheckInFlight = false;
        }
    }

    public void SaveWindowPosition(double left, double top, double width, double height)
    {
        var s = AppServices.Settings.Current;
        if (!s.RememberWindowPosition) return;
        s.WindowLeft = left; s.WindowTop = top; s.WindowWidth = width; s.WindowHeight = height;
        AppServices.Settings.Save();
    }

    public void Dispose()
    {
        _elapsedTimer.Stop();
    }
}