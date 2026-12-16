using System.Windows;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Deletion;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Views;

/// <summary>
/// Custom confirmation dialog for file and folder deletion (v1.1.0; folder
/// targets authorized 2026-12-16 for the Directory Explorer tab).
/// Cancel is always the focused/default button; Escape cancels (IsCancel).
/// The destructive action button is never the window default.
/// </summary>
public partial class DeleteConfirmationWindow : Window
{
    /// <summary>True only when the user explicitly approved the destructive action.</summary>
    public bool Confirmed { get; private set; }

    public DeleteConfirmationWindow(string title, string warningText,
                                     IReadOnlyList<FileEntry> files,
                                     DeletionDisposition disposition,
                                     string? notice = null)
    {
        InitializeComponent();
        Title = title;
        WarningLabel.Text = warningText;

        long total = 0;
        int folderCount = 0;
        foreach (var f in files)
        {
            total += f.LogicalSize;
            if ((f.Attributes & (uint)System.IO.FileAttributes.Directory) != 0)
                folderCount++;
        }
        int fileCount = files.Count - folderCount;

        var dirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var f in files)
            dirs.Add(System.IO.Path.GetDirectoryName(f.Path) ?? "");

        string what = folderCount > 0 && fileCount > 0 ? "file(s)/folder(s)"
                    : folderCount > 0 ? "folder(s)"
                    : "file(s)";
        SummaryLabel.Text =
            $"{files.Count:N0} {what} selected — {SizeFormatter.FormatWithUnit(total, SizeUnitMode.Auto, 1)} logical total, " +
            $"in {dirs.Count:N0} location(s).";

        if (!string.IsNullOrEmpty(notice))
        {
            NoticeLabel.Text = notice;
            NoticeLabel.Visibility = Visibility.Visible;
        }

        var rows = new List<PathRow>(files.Count);
        foreach (var f in files)
            rows.Add(new PathRow
            {
                Path = f.Path,
                SizeText = SizeFormatter.FormatWithUnit(f.LogicalSize, SizeUnitMode.Auto, 1)
            });
        FileList.ItemsSource = rows;

        ActionButton.Content = disposition == DeletionDisposition.Permanent
            ? "Permanently Delete"
            : "Move to Recycle Bin";

        // Cancel must hold the initial focus so the safest choice is the one made by default.
        Loaded += (_, _) => CancelButton.Focus();
    }

    private void Cancel_Click(object sender, RoutedEventArgs e)
    {
        Confirmed = false;
        Close();
    }

    private void Action_Click(object sender, RoutedEventArgs e)
    {
        Confirmed = true;
        Close();
    }
}

/// <summary>Row item for the confirmation file list.</summary>
public sealed class PathRow
{
    public string Path { get; init; } = "";
    public string SizeText { get; init; } = "";
}