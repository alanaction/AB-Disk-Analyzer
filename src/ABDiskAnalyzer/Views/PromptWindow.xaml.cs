using System.Windows;

namespace ABDiskAnalyzer.Views;

/// <summary>Single-value input dialog (used for UNC path entry and similar prompts).</summary>
public partial class PromptWindow : Window
{
    /// <summary>Label shown above the input box. Set before ShowDialog.</summary>
    public string PromptText { get; set; } = "";

    /// <summary>Text pre-filled into the input box.</summary>
    public string InitialText { get; set; } = "";

    /// <summary>Text entered by the user when OK was clicked; empty if cancelled.</summary>
    public string ResultText { get; private set; } = "";

    public PromptWindow()
    {
        InitializeComponent();
        Loaded += (_, _) =>
        {
            PromptTextLabel.Text = string.IsNullOrEmpty(PromptText) ? Title : PromptText;
            InputBox.Text = InitialText;
            InputBox.Focus();
            InputBox.SelectAll();
        };
    }

    private void Ok_Click(object sender, RoutedEventArgs e)
    {
        ResultText = InputBox.Text;
        DialogResult = true;
        Close();
    }
}