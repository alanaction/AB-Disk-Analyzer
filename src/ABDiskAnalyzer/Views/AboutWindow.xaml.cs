using System.Windows;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Views;

public partial class AboutWindow : Window
{
    /// <summary>
    /// Set by the host (MainViewModel) to enable the "Check for updates" button.
    /// The host assigns this via an object initializer, which runs AFTER the
    /// constructor — so the setter (not just constructor-time evaluation) must
    /// drive the button's visibility, otherwise the button would stay collapsed
    /// forever (v1.2.1 fix, spec §12).
    /// </summary>
    public System.Func<System.Threading.Tasks.Task>? CheckForUpdatesAction
    {
        get => _checkForUpdatesAction;
        set
        {
            _checkForUpdatesAction = value;
            CheckUpdatesButton.Visibility = value is null ? Visibility.Collapsed : Visibility.Visible;
        }
    }

    private System.Func<System.Threading.Tasks.Task>? _checkForUpdatesAction;

    public AboutWindow()
    {
        InitializeComponent();
        // Version is never hardcoded in views: AppInfo.Version reads the assembly's
        // InformationalVersion (the csproj <Version> is the single source of truth).
        VersionText.Text = "Version " + AppInfo.Version;
        // Visibility starts collapsed and is driven by the CheckForUpdatesAction
        // setter above (object initializers run after this constructor).
        CheckUpdatesButton.Visibility = Visibility.Collapsed;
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