using System.Windows;
using ABDiskAnalyzer.ViewModels;

namespace ABDiskAnalyzer.Views;

/// <summary>
/// Themed update notification / progress dialog (spec §6). The Update Now action is the
/// only path that installs; Remind Me Later suppresses automatic notification for 24 hours;
/// Skip This Version suppresses exactly that version from automatic notification (manual
/// checks still report it). Nothing is ever installed without this explicit approval.
/// </summary>
public partial class UpdateWindow : Window
{
    private readonly UpdateViewModel _viewModel;

    public UpdateWindow(UpdateViewModel viewModel)
    {
        InitializeComponent();
        _viewModel = viewModel;
        DataContext = _viewModel;
        _viewModel.ActionCompleted += OnActionCompleted;
        Closed += (_, _) => _viewModel.ActionCompleted -= OnActionCompleted;
        UpdateButtonStates();
        _viewModel.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName is nameof(UpdateViewModel.HasUpdate) or nameof(UpdateViewModel.IsBusy))
                Dispatcher.BeginInvoke(new System.Action(UpdateButtonStates),
                    System.Windows.Threading.DispatcherPriority.Background);
        };
    }

    /// <summary>Shows/hides the action buttons according to whether an update is pending.</summary>
    private void UpdateButtonStates()
    {
        bool hasUpdate = _viewModel.HasUpdate;
        UpdateButton.Visibility = hasUpdate ? Visibility.Visible : Visibility.Collapsed;
        SkipButton.Visibility = hasUpdate ? Visibility.Visible : Visibility.Collapsed;
        RemindButton.Visibility = hasUpdate ? Visibility.Visible : Visibility.Collapsed;
        // Cancel is always available: "Cancel download" while busy, "Close" otherwise.
        CancelButton.Visibility = Visibility.Visible;
        TitleText.Text = hasUpdate ? "Update available" : "Updates";

        CancelButton.Content = _viewModel.IsBusy ? "Cancel download" : "Close";
        ProgressDialog.Visibility = _viewModel.IsBusy ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnActionCompleted(object? sender, string action)
    {
        switch (action)
        {
            case "installed":
                // The temporary helper (this same executable) has taken over and will
                // restart the application. Exit gracefully so it can replace the file.
                Application.Current.Shutdown();
                break;
            case "remind-later":
            case "skipped":
            case "cancelled":
                Close();
                break;
        }
    }

    private void ReleaseNotes_Click(object sender, RoutedEventArgs e) =>
        _viewModel.OpenReleaseNotesCommand.Execute(null);
}