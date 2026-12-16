using System.Windows;
using System.Windows.Input;
using ABDiskAnalyzer.ViewModels;

namespace ABDiskAnalyzer.Views;

/// <summary>Drive selection dialog. Sets <see cref="DrivePickerViewModel.ConfirmedPath"/> when confirmed.</summary>
public partial class DrivePickerWindow : Window
{
    public DrivePickerWindow()
    {
        InitializeComponent();
    }

    private void DrivesGrid_MouseDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (((DrivePickerViewModel)DataContext).Selected is { IsReady: true } sel)
        {
            ((DrivePickerViewModel)DataContext).Confirm(sel.Path);
            DialogResult = true;
            Close();
        }
    }

    private void Ok_Click(object sender, RoutedEventArgs e)
    {
        var vm = (DrivePickerViewModel)DataContext;
        if (vm.Selected is { IsReady: true } sel)
        {
            vm.Confirm(sel.Path);
            DialogResult = true;
            Close();
        }
    }
}