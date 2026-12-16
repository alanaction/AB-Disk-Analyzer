using System.Windows;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Services.Settings;
using ABDiskAnalyzer.ViewModels;

namespace ABDiskAnalyzer;

public partial class App : Application
{
    private MainViewModel? _mainViewModel;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        // Centralised exception handling: never crash silently on a background thread.
        DispatcherUnhandledException += (_, args) =>
        {
            AppLogger.Error("Unhandled UI exception", args.Exception);
            MessageBox.Show(args.Exception.Message, "AB Disk Analyzer",
                MessageBoxButton.OK, MessageBoxImage.Error);
            args.Handled = true;
        };
        AppDomain.CurrentDomain.UnhandledException += (_, args) =>
            AppLogger.Error("Unhandled domain exception", args.ExceptionObject as Exception);
        System.Threading.Tasks.TaskScheduler.UnobservedTaskException += (_, args) =>
        {
            AppLogger.Error("Unobserved task exception", args.Exception);
            args.SetObserved();
        };

        // CLI / headless mode: --scan, --export, --snapshot, --help
        if (Cli.CliRunner.TryRunHeadless(e.Args))
        {
            Shutdown();
            return;
        }

        _mainViewModel = new MainViewModel(); // loads portable settings
        ThemeService.Apply(AppServices.Settings.Current.Theme);
        var window = new MainWindow { DataContext = _mainViewModel };
        MainWindow = window;
        window.Show();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        _mainViewModel?.Dispose();
        AppServices.Engine.Dispose();
        base.OnExit(e);
    }
}