using System.Collections.ObjectModel;
using System.Windows;
using System.Windows.Input;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Services.Updates;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.ViewModels;

/// <summary>
/// View model for the update notification / progress window (spec §6, §12). All content
/// from the manifest (changelog, versions, URLs) is treated as plain text; nothing in the
/// manifest is ever interpreted as a command.
/// </summary>
public sealed class UpdateViewModel : ObservableObject
{
    private readonly UpdateService _updater;
    private readonly UpdateSettings _store;

    private string _currentVersionText = AppInfo.Version;
    private string _latestVersionText = "";
    private string _releaseDateText = "";
    private string _downloadSizeText = "";
    private string _stageText = "Ready";
    private double _progressValue;          // 0..100
    private bool _isBusy;
    private bool _hasUpdate;
    private string _resultMessage = "";
    private bool _canUpdateNow;
    private bool _canSkip;
    private bool _canRemindLater;

    private System.Threading.CancellationTokenSource? _cts;
    private UpdateManifest? _pendingManifest;

    /// <summary>Set by the host when long-running work (scan/export/deletion) is active.</summary>
    public Func<bool>? IsWorkInProgress { get; set; }

    public string CurrentVersionText { get => _currentVersionText; private set => Set(ref _currentVersionText, value); }
    public string LatestVersionText { get => _latestVersionText; private set => Set(ref _latestVersionText, value); }
    public string ReleaseDateText { get => _releaseDateText; private set => Set(ref _releaseDateText, value); }
    public string DownloadSizeText { get => _downloadSizeText; private set => Set(ref _downloadSizeText, value); }
    public string StageText { get => _stageText; private set => Set(ref _stageText, value); }
    public double ProgressValue { get => _progressValue; private set => Set(ref _progressValue, value); }
    public bool IsBusy { get => _isBusy; private set { if (Set(ref _isBusy, value)) RaiseCommandStates(); } }
    public bool HasUpdate { get => _hasUpdate; private set { if (Set(ref _hasUpdate, value)) RaiseCommandStates(); } }
    public string ResultMessage { get => _resultMessage; private set => Set(ref _resultMessage, value); }
    public bool CanUpdateNow { get => _canUpdateNow; private set { if (Set(ref _canUpdateNow, value)) RaiseCommandStates(); } }
    public bool CanSkip { get => _canSkip; private set => Set(ref _canSkip, value); }
    public bool CanRemindLater { get => _canRemindLater; private set => Set(ref _canRemindLater, value); }

    /// <summary>Changelog lines (plain text, one per entry).</summary>
    public ObservableCollection<string> Changelog { get; } = new();

    public ICommand UpdateNowCommand { get; }
    public ICommand RemindLaterCommand { get; }
    public ICommand SkipThisVersionCommand { get; }
    public ICommand CancelCommand { get; }
    public ICommand OpenReleaseNotesCommand { get; }

    /// <summary>Raised after the user chooses an action; the host window closes on completion.</summary>
    public event EventHandler<string>? ActionCompleted;

    public UpdateViewModel()
    {
        _updater = AppServices.Updater;
        _store = AppServices.UpdateStore;

        UpdateNowCommand = new AsyncRelayCommand(UpdateNowAsync, () => CanUpdateNow && !IsBusy);
        RemindLaterCommand = new RelayCommand(_ => { _store.RemindLater(); ActionCompleted?.Invoke(this, "remind-later"); });
        SkipThisVersionCommand = new RelayCommand(_ => { SkipVersion(); });
        CancelCommand = new RelayCommand(_ => { _cts?.Cancel(); ActionCompleted?.Invoke(this, "cancelled"); });
        OpenReleaseNotesCommand = new RelayCommand(_ => OpenReleaseNotes());
    }

    private void RaiseCommandStates()
    {
        CommandManager.InvalidateRequerySuggested();
    }

    /// <summary>Populates the view from a successful check result.</summary>
    public void ShowResult(UpdateResult result)
    {
        Changelog.Clear();
        ResultMessage = result.Message;

        // v1.2.2 fix: CanUpdateNow was never assigned, so UpdateNowCommand.CanExecute was
        // permanently false and the "Update now" button could never be clicked. Drive it
        // from the result: only an actual UpdateAvailable outcome offers the action.
        CanUpdateNow = result.Outcome == UpdateOutcome.UpdateAvailable && result.Manifest is not null;

        switch (result.Outcome)
        {
            case UpdateOutcome.UpdateAvailable when result.Manifest is { } m:
                _pendingManifest = m;
                HasUpdate = true;
                LatestVersionText = m.Version;
                ReleaseDateText = string.IsNullOrWhiteSpace(m.ReleaseDate) ? "" : m.ReleaseDate;
                DownloadSizeText = FormatSize(m.FileSize);
                foreach (var line in m.Changelog) Changelog.Add(line);
                StageText = "Update available — version " + m.Version;
                break;

            case UpdateOutcome.UpToDate:
                HasUpdate = false;
                LatestVersionText = _store.LatestKnownVersion ?? AppInfo.Version;
                StageText = "You are running the latest version.";
                break;

            case UpdateOutcome.Failed:
                HasUpdate = false;
                StageText = "Update check failed";
                break;

            default:
                HasUpdate = false;
                StageText = result.Message;
                break;
        }
    }

    /// <summary>Runs a manual check (button-driven). Reports every outcome explicitly (spec §12).</summary>
    public async Task<UpdateResult> CheckAsync()
    {
        IsBusy = true;
        StageText = "Checking for updates…";
        ProgressValue = 0;
        try
        {
            _cts = new System.Threading.CancellationTokenSource();
            var result = await _updater.CheckAsync(manual: true, _cts.Token).ConfigureAwait(true);
            ShowResult(result);
            return result;
        }
        finally
        {
            IsBusy = false;
            _cts?.Dispose();
            _cts = null;
        }
    }

    private async Task UpdateNowAsync()
    {
        if (_pendingManifest is null) return;

        // Spec §10: prefer waiting; never close during active work without confirmation.
        if (IsWorkInProgress?.Invoke() == true)
        {
            var answer = System.Windows.MessageBox.Show(
                "An operation (scan, export or deletion) is in progress. Installing the update will close the application so it can restart into the new version.\n\nInstall now, or wait for the operation to finish?",
                "AB Disk Analyzer — Update", MessageBoxButton.YesNo, MessageBoxImage.Question);
            if (answer != MessageBoxResult.Yes) return; // No = wait; do not disturb the operation
        }

        IsBusy = true;
        StageText = "Downloading update…";
        ProgressValue = 0;
        try
        {
            _cts = new System.Threading.CancellationTokenSource();
            var progress = new Progress<UpdateDownloadProgress>(p =>
            {
                StageText = p.Stage == "Downloading" && p.TotalBytes > 0
                    ? $"Downloading… {FormatSize(p.BytesDownloaded)} / {FormatSize(p.TotalBytes)} ({FormatSize((long)p.BytesPerSecond)}/s, ETA {p.Eta:hh\\:mm\\:ss})"
                    : p.Stage;
                ProgressValue = p.TotalBytes > 0 ? Math.Clamp(p.BytesDownloaded * 100.0 / p.TotalBytes, 0, 100) : 0;
            });

            var installation = new UpdateInstallationService(AppServices.UpdateConfiguration, AppServices.UpdateVerification);
            var result = await installation.PrepareAndInstallAsync(_pendingManifest, progress, _cts.Token).ConfigureAwait(true);

            switch (result.Outcome)
            {
                case UpdateOutcome.Installed:
                    StageText = "Update installed — restarting…";
                    ProgressValue = 100;
                    ActionCompleted?.Invoke(this, "installed");
                    break;
                case UpdateOutcome.Cancelled:
                    StageText = "Update cancelled.";
                    break;
                default:
                    StageText = "Update failed: " + result.Message;
                    if (!string.IsNullOrEmpty(result.Diagnostics))
                        AppLogger.Warn("Update installation diagnostics: " + result.Diagnostics);
                    break;
            }
        }
        catch (OperationCanceledException)
        {
            StageText = "Update cancelled.";
        }
        catch (Exception ex)
        {
            AppLogger.Error("Update installation failed", ex);
            StageText = "Update failed: " + ex.Message;
        }
        finally
        {
            IsBusy = false;
            _cts?.Dispose();
            _cts = null;
        }
    }

    private void SkipVersion()
    {
        if (_pendingManifest is null) return;
        _store.SkipVersion(_pendingManifest.Version);
        ActionCompleted?.Invoke(this, "skipped");
    }

    private void OpenReleaseNotes()
    {
        try
        {
            if (_pendingManifest is { } m && !string.IsNullOrWhiteSpace(m.ReleaseNotesUrl))
            {
                var psi = new System.Diagnostics.ProcessStartInfo
                {
                    FileName = m.ReleaseNotesUrl,
                    UseShellExecute = true, // opens the default browser; URL was validated as trusted HTTPS
                };
                System.Diagnostics.Process.Start(psi);
            }
        }
        catch (Exception ex)
        {
            AppLogger.Warn("Could not open release notes: " + ex.Message);
        }
    }

    internal static string FormatSize(long bytes) =>
        Utilities.SizeFormatter.FormatWithUnit(bytes, Models.SizeUnitMode.Auto, 1);
}