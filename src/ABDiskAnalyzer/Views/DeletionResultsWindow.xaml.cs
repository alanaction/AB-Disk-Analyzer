using System.Windows;
using System.Windows.Media;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Services.Deletion;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Views;

/// <summary>
/// Post-operation summary (v1.1.0): successfully recycled, permanently deleted,
/// failed and skipped files, with individual error descriptions. Failed/skipped
/// files are also left in the scan results — they are never removed from the UI.
/// </summary>
public partial class DeletionResultsWindow : Window
{
    public DeletionResultsWindow(DeletionReport report, string operationLabel)
    {
        InitializeComponent();
        Title = "Deletion results — " + operationLabel;

        SummaryLabel.Text =
            $"Recycled: {report.RecycledCount:N0}   |   Permanently deleted: {report.DeletedCount:N0}   |   " +
            $"Failed: {report.FailedCount:N0}   |   Skipped: {report.SkippedCount:N0}   |   " +
            $"Logical size removed: {SizeFormatter.FormatWithUnit(report.RemovedLogicalSize, AppServices.Settings.Current.SizeUnit, AppServices.Settings.Current.DecimalPrecision)}";

        var notes = new List<string>();
        if (report.RecycledCount > 0)
            notes.Add("Files moved to the Recycle Bin still occupy disk space until the bin is emptied — " +
                      "volume free space will not increase immediately.");
        if (report.Cancelled)
            notes.Add("The operation was cancelled part-way; remaining files were skipped.");
        if (report.FailedCount > 0)
            notes.Add("Failed files remain listed in the scan results.");
        if (report.SkippedCount > 0)
            notes.Add("Skipped files remain listed in the scan results.");
        NoteLabel.Text = string.Join("  ", notes);
        NoteLabel.Visibility = notes.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

        var danger = (Brush)Application.Current.FindResource("Brush.Danger");
        var success = (Brush)Application.Current.FindResource("Brush.Success");
        var warning = (Brush)Application.Current.FindResource("Brush.Warning");

        var rows = new List<ResultRow>(report.Items.Count);
        foreach (var item in report.Items)
        {
            rows.Add(new ResultRow
            {
                Status = item.Status switch
                {
                    DeletionStatus.Recycled => "Recycled",
                    DeletionStatus.Deleted => "Deleted",
                    DeletionStatus.Failed => "Failed",
                    _ => "Skipped"
                },
                Path = item.Path,
                Detail = item.Detail,
                StatusBrush = item.Status == DeletionStatus.Failed ? danger
                            : item.Status == DeletionStatus.Skipped ? warning
                            : success
            });
        }
        ResultsList.ItemsSource = rows;
    }

    private void Close_Click(object sender, RoutedEventArgs e) => Close();
}

/// <summary>Row item for the results list.</summary>
public sealed class ResultRow
{
    public string Status { get; init; } = "";
    public string Path { get; init; } = "";
    public string Detail { get; init; } = "";
    public Brush StatusBrush { get; init; } = Brushes.Gray;
}