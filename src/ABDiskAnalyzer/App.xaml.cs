using System.Windows;
using System.Windows.Threading;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Services.Settings;
using ABDiskAnalyzer.Services.Updates;
using ABDiskAnalyzer.ViewModels;
using ABDiskAnalyzer.Views;

namespace ABDiskAnalyzer;

public partial class App : Application
{
    private MainViewModel? _mainViewModel;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        // ----- Update helper mode (v1.2.0) -----
        // The portable self-update helper is THIS executable relaunched with the private
        // argument --ab-update-helper. It is intercepted before any UI, settings or CLI
        // handling so no window is ever created for it. The helper verifies its parent
        // process, waits for the updating instance to exit, replaces the executable
        // atomically with a recoverable backup, then relaunches the application.
        // The helper deliberately uses FRESH configuration/verification objects rather
        // than the AppServices statics: it must never initialize the settings service,
        // write the portable settings file, or touch any application state of its own.
        if (UpdateInstallationService.IsHelperMode(e.Args))
        {
            int exitCode = UpdateInstallationService.RunHelperMode(
                e.Args, new UpdateConfiguration(), new UpdateVerificationService());
            // Exit without running the WPF shutdown pipeline; the helper has no UI.
            Environment.Exit(exitCode);
            return;
        }

        // ----- E2E update TEST channel (disposable-key test builds only) -----
        // Intercepted before any UI/CLI handling. Enabled only when the build embeds a
        // non-empty disposable TEST trust key; production builds fall through to normal
        // CLI handling, where the unknown argument yields exit code 1.
        if (UpdateE2EChannel.IsRequested(e.Args))
        {
            var verification = new UpdateVerificationService();
            if (!UpdateE2EChannel.IsEnabled(verification))
            {
                Console.Error.WriteLine("AB Disk Analyzer: update E2E channel is disabled in this build (no disposable test trust key embedded).");
                Environment.Exit(1);
                return;
            }
            // The E2E channel bypasses the normal startup pipeline (MainViewModel), so
            // load the portable settings explicitly. Without this, the update subsystem
            // would persist a default-constructed AppSettings and clobber the user's
            // settings file (RecordSuccessfulCheck -> Save).
            AppServices.Settings.Load();
            int e2eExitCode = UpdateE2EChannel.RunAsync(
                e.Args, new UpdateConfiguration(), verification, AppServices.UpdateStore)
                .GetAwaiter().GetResult();
            Environment.Exit(e2eExitCode);
            return;
        }

        // ----- E2E update UI driver (disposable TEST-key builds only) -----
        // Drives the REAL WPF update notification window end-to-end against a
        // local feed (STEP 71.1). Exactly the same gate as the headless channel
        // above: production builds embed the production trust key, so the gate
        // is closed and the unknown argument falls through to CLI handling —
        // which refuses it with exit code 1. The transport override is installed
        // synchronously here (before any window is shown and before the
        // dispatcher pumps the post-render auto-check) so no update request can
        // escape to the real network from a test build in this mode.
        bool e2eUiMode = false;
        if (UpdateE2EChannel.IsUiRequested(e.Args))
        {
            var verification = new UpdateVerificationService();
            if (!UpdateE2EChannel.IsEnabled(verification))
            {
                Console.Error.WriteLine("AB Disk Analyzer: update E2E UI mode is disabled in this build (no disposable test trust key embedded).");
                Environment.Exit(1);
                return;
            }
            // Load the portable settings explicitly (the UI flow persists update
            // state through the settings facade; an unloaded service would
            // clobber the seeded settings file with defaults).
            AppServices.Settings.Load();
            e2eUiMode = true;
        }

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

        // ----- Startup health audit (rollback safety, spec §11) -----
        // Runs before the main window exists. If a previous update was installed but never
        // health-confirmed (the new version fails to initialise), the recoverable backup is
        // restored and the previous version relaunched. This never blocks startup on error.
        var rollback = AppServices.UpdateRollback.AuditStartup();
        if (rollback.Kind == RollbackDecisionKind.RestoreAndRelaunchPrevious)
        {
            AppLogger.Info("Update rollback: restored version " + rollback.PreviousVersion + " and relaunching.");
            try
            {
                var exePath = System.Environment.ProcessPath;
                if (!string.IsNullOrEmpty(exePath))
                {
                    var psi = new System.Diagnostics.ProcessStartInfo
                    {
                        FileName = exePath,
                        UseShellExecute = false,
                        WorkingDirectory = System.AppContext.BaseDirectory,
                    };
                    System.Diagnostics.Process.Start(psi);
                }
            }
            catch { /* the user can start the application manually; backup is preserved */ }
            AppServices.PendingStartupNotice =
                "AB Disk Analyzer was rolled back to version " + rollback.PreviousVersion +
                " because the previous update failed to start. Your settings and data are unchanged.";
            Shutdown();
            return;
        }
        if (!string.IsNullOrEmpty(rollback.Message))
            AppServices.PendingStartupNotice = rollback.Message;

        // CLI / headless mode: --scan, --export, --snapshot, --help.
        // No update checks ever run in CLI/headless mode (spec §4). The E2E UI
        // driver mode must NOT fall through here: the CLI runner treats any
        // "--" argument as a CLI invocation and refuses the unknown E2E argument
        // with exit code 1, which would shut the application down before the
        // driver ever starts.
        if (!e2eUiMode && Cli.CliRunner.TryRunHeadless(e.Args))
        {
            Shutdown();
            return;
        }

        _mainViewModel = new MainViewModel(); // loads portable settings
        ThemeService.Apply(AppServices.Settings.Current.Theme);
        var window = new MainWindow { DataContext = _mainViewModel };
        MainWindow = window;
        window.Show();

        // ----- E2E UI driver (test builds only; see the gate above) -----
        if (e2eUiMode)
            UpdateE2EUiDriver.Start(e.Args);

        // ----- Post-render update tasks (spec §4/§12) -----
        // Runs after the main window has rendered; never blocks startup.
        Dispatcher.BeginInvoke(DispatcherPriority.Background, new System.Action(() =>
        {
            try
            {
                // 1. Health confirmation: this instance started with a freshly installed
                //    update and its window rendered successfully — confirm and drop backup.
                if (rollback.IsPostUpdateLaunch)
                {
                    AppServices.UpdateRollback.ConfirmStartupHealth();
                    AppServices.PendingStartupNotice =
                        "AB Disk Analyzer has been successfully updated to version " +
                        ABDiskAnalyzer.Utilities.AppInfo.Version + ".";
                }

                // 2. Surface any pending notice (post-update success, rollback warning) once.
                if (!string.IsNullOrEmpty(AppServices.PendingStartupNotice))
                {
                    _mainViewModel?.ShowUpdateNotice(AppServices.PendingStartupNotice);
                    AppServices.PendingStartupNotice = null;
                }

                // 3. Automatic update check (background, silent on failure).
                _ = TryAutoUpdateCheckAsync();
            }
            catch (Exception ex)
            {
                AppLogger.Error("Post-render update tasks failed", ex);
            }
        }));
    }

    /// <summary>
    /// Background automatic update check, gated by the user's settings (enabled by default,
    /// 24-hour default frequency). Silent on any network failure; the app remains fully
    /// functional offline. Never transmits identity or usage data.
    /// </summary>
    private async System.Threading.Tasks.Task TryAutoUpdateCheckAsync()
    {
        try
        {
            var store = AppServices.UpdateStore;
            if (!store.CheckOnStartup) return;

            // Frequency gate: EveryLaunch always checks; otherwise honour the interval.
            if (store.Frequency != Models.UpdateCheckFrequency.EveryLaunch)
            {
                var last = store.LastSuccessfulCheckUtc;
                if (last.HasValue && (DateTime.UtcNow - last.Value) < store.MinimumInterval)
                    return;
            }

            var result = await AppServices.Updater.CheckAsync(manual: false, System.Threading.CancellationToken.None)
                .ConfigureAwait(true);

            if (result.Outcome == UpdateOutcome.UpdateAvailable)
                _mainViewModel?.NotifyUpdateAvailable(result);
            // UpToDate / Failed / Cancelled / Skipped: silent for automatic checks (spec §12).
        }
        catch (Exception ex)
        {
            AppLogger.Error("Automatic update check failed", ex);
        }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        _mainViewModel?.Dispose();
        AppServices.Engine.Dispose();
        base.OnExit(e);
    }
}