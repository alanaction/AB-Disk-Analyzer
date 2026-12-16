using System.ComponentModel;
using System.Windows;
using ABDiskAnalyzer.Services.Deletion;

namespace ABDiskAnalyzer.Views;

/// <summary>
/// Non-blocking progress display for multi-file deletion (v1.1.0).
/// The deletion runs on a background task; this window only reflects updates.
/// The user cannot close it mid-operation — only "Cancel remaining" ends it.
/// </summary>
public partial class DeletionProgressWindow : Window
{
    private readonly CancellationTokenSource _cts;
    private bool _finished;

    public DeletionProgressWindow(CancellationTokenSource cts)
    {
        InitializeComponent();
        _cts = cts;
    }

    /// <summary>Called on the UI thread for each processed file.</summary>
    public void Report(DeletionProgressUpdate update)
    {
        Progress.Maximum = Math.Max(1, update.Total);
        Progress.Value = update.Completed;
        CountText.Text = $"Completed {update.Completed:N0} of {update.Total:N0} — " +
                         $"{update.BytesProcessed:N0} bytes processed";
        CurrentFileText.Text = update.CurrentPath;
    }

    /// <summary>Marks the operation complete and closes the window.</summary>
    public void Complete()
    {
        _finished = true;
        Close();
    }

    private void CancelRemaining_Click(object sender, RoutedEventArgs e)
    {
        _cts.Cancel();
        CancelRemainingButton.IsEnabled = false;
        CancelRemainingButton.Content = "Cancelling…";
        StatusText.Text = "Cancelling — remaining files will be skipped…";
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        // Block user/system close attempts until the operation has finished.
        if (!_finished) { e.Cancel = true; return; }
        base.OnClosing(e);
    }
}