using System.Windows;
using System.Windows.Controls;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.Views;

/// <summary>
/// Settings dialog. Edits a shallow clone of the current settings; scalar changes are
/// committed back on Save. List-valued settings (exclusions, recents) are rebuilt from
/// the text boxes so the stored lists are never mutated in place.
/// </summary>
public partial class SettingsWindow : Window
{
    private readonly AppSettings _draft;

    /// <summary>Set by the host (MainViewModel) so "Check for updates now" runs the full
    /// manual check flow (including the themed notification dialog).</summary>
    public Func<System.Threading.Tasks.Task>? CheckForUpdatesAction { get; set; }

    public SettingsWindow()
    {
        InitializeComponent();
        _draft = AppServices.Settings.Current.Clone();
        DataContext = _draft;

        ThemeCombo.ItemsSource = System.Enum.GetValues<ThemeMode>();
        ThemeCombo.SelectedItem = _draft.Theme;
        HardLinkCombo.ItemsSource = System.Enum.GetValues<HardLinkMode>();
        HardLinkCombo.SelectedItem = _draft.HardLinkHandling;
        TreemapModeCombo.ItemsSource = System.Enum.GetValues<TreemapColorMode>();
        TreemapModeCombo.SelectedItem = _draft.TreemapColorMode;
        SizeUnitCombo.ItemsSource = System.Enum.GetValues<SizeUnitMode>();
        SizeUnitCombo.SelectedItem = _draft.SizeUnit;
        UpdateFrequencyCombo.ItemsSource = System.Enum.GetValues<UpdateCheckFrequency>();
        UpdateFrequencyCombo.SelectedItem = _draft.UpdateCheckFrequency;

        // Updates info (read-only display of current state).
        CurrentVersionText.Text = ABDiskAnalyzer.Utilities.AppInfo.Version;
        LatestKnownVersionText.Text = string.IsNullOrEmpty(_draft.LatestKnownVersion) ? "—" : _draft.LatestKnownVersion;
        LastCheckText.Text = _draft.LastSuccessfulUpdateCheckUtc is { } last
            ? last.ToLocalTime().ToString("g") + " (local)"
            : "Never";

        ExcludedDirsBox.Text = string.Join(Environment.NewLine, _draft.ExcludedDirectories);
        ExcludedExtsBox.Text = string.Join(Environment.NewLine, _draft.ExcludedExtensions);

        if (AppServices.Settings.StorageUnavailable)
        {
            StorageNoticeText.Text = AppServices.Settings.StorageMessage
                ?? "Settings cannot be written to disk; changes will be lost when the application exits.";
            StorageNoticeText.Visibility = Visibility.Visible;
        }
    }

    private void ThemeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (ThemeCombo.SelectedItem is ThemeMode mode) _draft.Theme = mode;
    }

    private void HardLinkCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (HardLinkCombo.SelectedItem is HardLinkMode mode) _draft.HardLinkHandling = mode;
    }

    private void TreemapModeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (TreemapModeCombo.SelectedItem is TreemapColorMode mode) _draft.TreemapColorMode = mode;
    }

    private void SizeUnitCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (SizeUnitCombo.SelectedItem is SizeUnitMode mode) _draft.SizeUnit = mode;
    }

    private void UpdateFrequencyCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (UpdateFrequencyCombo.SelectedItem is UpdateCheckFrequency frequency) _draft.UpdateCheckFrequency = frequency;
    }

    private async void CheckForUpdates_Click(object sender, RoutedEventArgs e)
    {
        if (CheckForUpdatesAction is null) return;
        var button = (System.Windows.Controls.Button)sender;
        button.IsEnabled = false;
        try { await CheckForUpdatesAction(); }
        finally { button.IsEnabled = true; }
    }

    private void ResetSkipped_Click(object sender, RoutedEventArgs e)
    {
        AppServices.UpdateStore.ResetSkippedVersion();
        MessageBox.Show(this, "The skipped version has been reset. It can be offered again by the next check.",
            "AB Disk Analyzer", MessageBoxButton.OK, MessageBoxImage.Information);
    }

    private void ViewReleaseNotes_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var url = AppServices.Settings.Current.LastReleaseNotesUrl;
            if (string.IsNullOrWhiteSpace(url))
                url = "https://abservers.com"; // fallback: the publisher's website
            var psi = new System.Diagnostics.ProcessStartInfo { FileName = url, UseShellExecute = true };
            System.Diagnostics.Process.Start(psi);
        }
        catch (System.Exception ex)
        {
            AppLogger.Warn("Could not open release notes: " + ex.Message);
        }
    }

    private void RestoreDefaults_Click(object sender, RoutedEventArgs e)
    {
        AppServices.Settings.RestoreDefaults();
        MessageBox.Show(this, "Defaults restored. Press Save to keep them, or Cancel to discard.",
            "AB Disk Analyzer", MessageBoxButton.OK, MessageBoxImage.Information);
        // Rebuild the dialog around the restored defaults.
        var fresh = new SettingsWindow { Owner = this.Owner };
       fresh.Show();
        Close();
    }

    private void Ok_Click(object sender, RoutedEventArgs e)
    {
        var s = AppServices.Settings.Current;

        // Clamp numeric fields to safe ranges.
        _draft.MaxConcurrency = Math.Clamp(_draft.MaxConcurrency, 1, 256);
        _draft.NetworkConcurrency = Math.Clamp(_draft.NetworkConcurrency, 1, 64);
        _draft.DecimalPrecision = Math.Clamp(_draft.DecimalPrecision, 0, 6);

        // Commit scalar values.
        s.Theme = _draft.Theme;
        s.Language = _draft.Language;
        s.RememberWindowPosition = _draft.RememberWindowPosition;
        s.RememberColumnLayout = _draft.RememberColumnLayout;
        s.MaxConcurrency = _draft.MaxConcurrency;
        s.NetworkConcurrency = _draft.NetworkConcurrency;
        s.FollowReparsePoints = _draft.FollowReparsePoints;
        s.HardLinkHandling = _draft.HardLinkHandling;
        s.IncludeHidden = _draft.IncludeHidden;
        s.IncludeSystem = _draft.IncludeSystem;
        s.SizeUnit = _draft.SizeUnit;
        s.DecimalPrecision = _draft.DecimalPrecision;
        s.DateTimeFormat = string.IsNullOrWhiteSpace(_draft.DateTimeFormat) ? "auto" : _draft.DateTimeFormat.Trim();
        s.ShowPercentageBars = _draft.ShowPercentageBars;
        s.AlternatingRowColors = _draft.AlternatingRowColors;
        s.ShowFolderConnectionLines = _draft.ShowFolderConnectionLines;
        s.TreemapColorMode = _draft.TreemapColorMode;
        s.RememberRecentLocations = _draft.RememberRecentLocations;
        s.DiagnosticLogging = _draft.DiagnosticLogging;
        s.ReadOnlyMode = _draft.ReadOnlyMode;

        // Update preferences (frequency via combo; toggle via checkbox binding).
        s.CheckForUpdatesOnStartup = _draft.CheckForUpdatesOnStartup;
        s.UpdateCheckFrequency = _draft.UpdateCheckFrequency;

        // Rebuild list settings from the editors.
        s.ExcludedDirectories = ExcludedDirsBox.Text
            .Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries)
            .Select(t => t.Trim())
            .Where(t => t.Length > 0)
            .Distinct(StringComparer.OrdinalIgnoreCase)
            .ToList();
        s.ExcludedExtensions = ExcludedExtsBox.Text
            .Split(new[] { '\r', '\n', ',', ' ' }, StringSplitOptions.RemoveEmptyEntries)
            .Select(t => t.Trim().TrimStart('.').ToLowerInvariant())
            .Where(t => t.Length > 0)
            .Distinct()
            .ToList();

        AppServices.Settings.Save();
        AppLogger.Configure(s.DiagnosticLogging);
        DialogResult = true;
        Close();
    }
}