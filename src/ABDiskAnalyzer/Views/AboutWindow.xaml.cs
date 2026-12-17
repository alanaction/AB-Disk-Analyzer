using System.Windows;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Views;

public partial class AboutWindow : Window
{
    /// <summary>Set by the host (MainViewModel) to enable the "Check for updates" button.</summary>
    public System.Func<System.Threading.Tasks.Task>? CheckForUpdatesAction { get; set; }

    public AboutWindow()
    {
        InitializeComponent();
        // Version is never hardcoded in views: AppInfo.Version reads the assembly's
        // InformationalVersion (the csproj <Version> is the single source of truth).
        VersionText.Text = "Version " + AppInfo.Version;
        CheckUpdatesButton.Visibility = CheckForUpdatesAction is null ? Visibility.Collapsed : Visibility.Visible;
    }

    private void Close_Click(object sender, RoutedEventArgs e) => Close();

    private async void CheckUpdates_Click(object sender, RoutedEventArgs e)
    {
        if (CheckForUpdatesAction is null) return;
        CheckUpdatesButton.IsEnabled = false;
        try { await CheckForUpdatesAction(); }
        finally { CheckUpdatesButton.IsEnabled = true; }
    }
}