using System.IO;
using System.Net;
using System.Net.Http;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Threading;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Services.Updates;
using ABDiskAnalyzer.ViewModels;

namespace ABDiskAnalyzer.Views;

/// <summary>
/// TEST-ONLY end-to-end driver for the real update notification UI (STEP 71.1).
///
/// It exists to close the regression gap where the headless E2E channel
/// (<c>--ab-update-e2e</c>) calls UpdateInstallationService.PrepareAndInstallAsync
/// directly and therefore never exercises the WPF UpdateWindow, its real commands
/// or the real automatic update check. This driver runs INSIDE the disposable
/// test build, drives the REAL window through its REAL WPF command paths, and
/// emits machine-readable <c>UI-E2E|...</c> lines on stdout for the harness.
///
/// Production safety (identical gate to the headless channel): the driver is
/// only entered when the build embeds a disposable TEST trust key
/// (UpdateE2EChannel.IsEnabled). Production builds embed the production key,
/// the gate is closed, App.OnStartup exits 1 on the unknown argument and this
/// code is never reached. Nothing here weakens signature verification, trust
/// boundaries or update eligibility: the transport override replaces ONLY the
/// HTTP transport with a local feed handler; every cryptographic and
/// eligibility check runs unchanged on top of it.
///
/// Modes (environment variable AB_E2E_UI_ACTION, default "install"):
///   install         — manual check → real UpdateWindow → click Update now →
///                     real download/install/restart pipeline runs.
///   skip            — automatic check shows the window → click Skip this
///                     version → verify the skipped version is persisted → exit.
///   remind          — automatic check shows the window → click Remind me
///                     later → verify the reminder deadline is persisted → exit.
///   observe-manual  — manual check must show the window even though a skip is
///                     recorded (manual checks are never suppressed) → exit 0.
///   observe-only    — passive: automatic check runs against the feed; the
///                     harness asserts whether a window appeared and how many
///                     feed requests were made (suppression proof).
/// </summary>
public static class UpdateE2EUiDriver
{
    private static readonly string[] Modes = { "install", "skip", "remind", "observe-manual", "observe-only" };

    private static string _mode = "";
    private static string _feedDir = "";
    private static UpdateConfiguration _config = null!;
    private static int _feedRequests;
    private static int _windowsSeen;
    private static UpdateWindow? _updateWindow;
    private static DateTime _deadlineUtc;
    private static bool _clickIssued;
    private static double _lastProgressValue = -1;
    private static string? _lastStageText;
    private static int _progressObservations;
    private static bool _windowClosedAfterClick;
    private static bool _manualWindowSeen;
    private static DispatcherTimer? _timer;
    private static string? _protocolPath;
    private static readonly object _protocolSync = new object();

    /// <summary>Creates the counting (and download-throttling) feed handler used as the transport override.</summary>
    public static HttpMessageHandler CreateFeedHandler(string feedDir, UpdateConfiguration config) =>
        new CountingFeedHandler(feedDir, config);

    /// <summary>
    /// Starts the driver. Called from App.OnStartup immediately after the main
    /// window is shown — still synchronously inside startup, so the transport
    /// override is in place before the dispatcher pumps any update check.
    /// </summary>
    public static void Start(string[] args)
    {
        try
        {
            _config = AppServices.UpdateConfiguration;
            _feedDir = Path.GetFullPath(args[1]);
            if (!Directory.Exists(_feedDir))
            {
                Fail("feed directory not found: " + _feedDir);
                return;
            }

            _mode = (Environment.GetEnvironmentVariable("AB_E2E_UI_ACTION") ?? "install").Trim().ToLowerInvariant();
            if (Array.IndexOf(Modes, _mode) < 0)
            {
                Fail("unknown AB_E2E_UI_ACTION mode: " + _mode);
                return;
            }

            // Durable protocol mirror (test-only): after an update install the
            // application relaunches itself, and the relaunched process inherits this
            // process's stdout pipe write handles, so the pipe never reaches EOF and a
            // harness read bounded by a timeout can capture nothing at all. Mirroring
            // every protocol line to a file in TEMP (the harness redirects the child's
            // TEMP/TMP into its workspace) keeps the protocol channel complete
            // regardless of pipe state. Best-effort: a mirror failure never changes
            // driver behaviour and stdout remains the primary channel.
            _protocolPath = Path.Combine(Path.GetTempPath(), "ab-e2e-ui-protocol-" + _mode + ".log");
            try { File.WriteAllText(_protocolPath, ""); } catch { }

            // Test-only transport seam: null in production; here it routes every
            // update metadata fetch and download through the local feed.
            UpdateHttpTransport.Override = CreateFeedHandler(_feedDir, _config);

            Emit("MODE " + _mode);
            Emit("FEEDDIR " + _feedDir);
            Emit("INSTALLEDVERSION " + ABDiskAnalyzer.Utilities.AppInfo.Version);

            // Watchdog: every mode must reach a terminal state within this window.
            _deadlineUtc = DateTime.UtcNow + TimeSpan.FromSeconds(_mode == "install" ? 300 : 60);

            var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(150) };
            timer.Tick += (_, _) => Tick();
            timer.Start();
            _timer = timer;

            // install / observe-manual modes need an update notification to appear.
            // Their seeded settings keep CheckForUpdatesOnStartup=false so that the
            // post-update relaunched application (which runs WITHOUT this driver and
            // WITHOUT the transport override) never contacts the real feed; the
            // driver therefore triggers the check through the REAL manual-check
            // command path (MainViewModel.CheckForUpdatesAsync) instead of the
            // automatic one.
            if (_mode == "install" || _mode == "observe-manual")
                _ = TriggerManualCheckAsync();
        }
        catch (Exception ex)
        {
            Fail("driver start failed: " + ex);
        }
    }

    private static void Tick()
    {
        try
        {
            var app = Application.Current;
            if (app is null) return;

            // Track any update window that appears (auto check or manual trigger).
            var win = app.Windows.OfType<UpdateWindow>().FirstOrDefault();
            if (win is not null && !ReferenceEquals(win, _updateWindow))
            {
                _updateWindow = win;
                _windowsSeen++;
                Emit("WINDOWSEEN count=" + _windowsSeen);
                OnUpdateWindowAppeared(win);
            }
            else if (_updateWindow is not null && !_clickIssued)
            {
                // Window vanished without our click (should not happen outside
                // the click flows); nothing to do — the click flows close it.
            }

            ObserveProgress();

            // Reaching the watchdog deadline is only a terminal state for the
            // observe modes; the interactive modes must have exited by then.
            if (DateTime.UtcNow >= _deadlineUtc)
            {
                switch (_mode)
                {
                    case "observe-only":
                        Emit("OBSERVE feedRequests=" + _feedRequests + " windowsSeen=" + _windowsSeen);
                        Done();
                        break;
                    case "observe-manual":
                        if (_manualWindowSeen) Done();
                        else Fail("manual check did not show the update window (feedRequests=" + _feedRequests + ")");
                        break;
                    case "install":
                        Fail(_clickIssued
                            ? "install pipeline did not complete within the deadline"
                            : "update window never appeared for the install scenario (feedRequests=" + _feedRequests + ")");
                        break;
                    default: // skip / remind
                        Fail(_windowClosedAfterClick
                            ? "process did not exit after the click flow completed"
                            : "update window never appeared or never closed (feedRequests=" + _feedRequests + ")");
                        break;
                }
                return;
            }
        }
        catch (Exception ex)
        {
            Fail("driver tick error: " + ex);
        }
    }

    private static async System.Threading.Tasks.Task TriggerManualCheckAsync()
    {
        try
        {
            // Let the main window render and the normal post-render tasks run
            // first, so the driver's manual check is the only one in flight.
            await System.Threading.Tasks.Task.Delay(750).ConfigureAwait(true);
            var mainViewModel = Application.Current?.MainWindow?.DataContext as MainViewModel;
            if (mainViewModel is null)
            {
                Fail("main window DataContext is not MainViewModel");
                return;
            }
            await mainViewModel.CheckForUpdatesAsync().ConfigureAwait(true);
        }
        catch (Exception ex)
        {
            Fail("manual check failed: " + ex);
        }
    }

    private static void OnUpdateWindowAppeared(UpdateWindow win)
    {
        var vm = win.DataContext as UpdateViewModel;
        if (vm is null)
        {
            Fail("update window DataContext is not UpdateViewModel");
            return;
        }

        Emit("WINDOW title=" + win.Title);
        Emit("VERSIONS current=" + ABDiskAnalyzer.Utilities.AppInfo.Version + " latest=" + vm.LatestVersionText);
        Emit("NOTES releaseDate=" + vm.ReleaseDateText + " downloadSize=" + vm.DownloadSizeText +
             " stage=" + vm.StageText);

        switch (_mode)
        {
            case "install":
                ClickButton(win, "UpdateButton", "UPDATE");
                break;
            case "skip":
                ClickButton(win, "SkipButton", "SKIP");
                break;
            case "remind":
                ClickButton(win, "RemindButton", "REMIND");
                break;
            case "observe-manual":
                _manualWindowSeen = true;
                Emit("MANUALWINDOW seen=yes");
                // Give the harness a moment to observe, then exit cleanly.
                _deadlineUtc = DateTime.UtcNow + TimeSpan.FromSeconds(2);
                break;
            case "observe-only":
                // Passive by design; the harness asserts on the OBSERVE line.
                break;
        }
    }

    private static void ClickButton(UpdateWindow win, string elementName, string label)
    {
        if (_clickIssued) return;

        var button = win.FindName(elementName) as Button;
        if (button is null)
        {
            Fail("button not found: " + elementName);
            return;
        }

        Emit("BUTTON " + label + " enabled=" + button.IsEnabled + " visible=" + (button.Visibility == Visibility.Visible));
        if (!button.IsEnabled)
        {
            Fail(label + " button is disabled — refusing to click");
            return;
        }

        _clickIssued = true;
        // The REAL WPF command path: raising ButtonBase.ClickEvent fires any
        // Click= code-behind handlers, but a command-bound Button executes its
        // ICommand inside ButtonBase.OnClick (the input pipeline), which a
        // programmatic RaiseEvent alone does not traverse. Execute the bound
        // command explicitly when it is present and can execute, exactly as the
        // click pipeline would.
        button.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, button));
        if (button.Command is { } command && command.CanExecute(button.CommandParameter))
        {
            command.Execute(button.CommandParameter);
        }
        Emit("CLICKED " + label);

        if (_mode == "install")
        {
            // The installation pipeline now runs for real (download → verify →
            // helper handshake → replacement). The app shuts itself down when
            // the update is installed; the watchdog covers a stall.
            _deadlineUtc = DateTime.UtcNow + TimeSpan.FromSeconds(300);
        }
        else
        {
            // skip / remind: the window closes via ActionCompleted; verify the
            // persisted setting, then exit.
            _deadlineUtc = DateTime.UtcNow + TimeSpan.FromSeconds(10);
        }
    }

    private static void ObserveProgress()
    {
        var win = _updateWindow;
        if (win is null) return;
        var vm = win.DataContext as UpdateViewModel;
        if (vm is null) return;

        // The window may have closed after a skip/remind/cancel click.
        if (!win.IsLoaded && _clickIssued && !_windowClosedAfterClick)
        {
            _windowClosedAfterClick = true;
            Emit("WINDOWCLOSED mode=" + _mode);
            if (_mode == "skip" || _mode == "remind")
            {
                VerifyPersistedSetting();
                Done();
            }
            return;
        }

        if (_mode != "install") return;

        double value = vm.ProgressValue;
        string? stage = vm.StageText;
        if (value != _lastProgressValue || !string.Equals(stage, _lastStageText, StringComparison.Ordinal))
        {
            _lastProgressValue = value;
            _lastStageText = stage;
            _progressObservations++;
            if (_progressObservations <= 40) // bounded evidence
                Emit("PROGRESS value=" + value + " stage=" + (stage ?? ""));
        }

        // Install completion is signalled by the application shutting itself
        // down (UpdateWindow.OnActionCompleted "installed"); the watchdog then
        // never fires because the process is already gone.
    }

    private static void VerifyPersistedSetting()
    {
        try
        {
            string settingsPath = Path.Combine(AppContext.BaseDirectory, "ABDiskAnalyzer.settings.json");
            string text = File.Exists(settingsPath) ? File.ReadAllText(settingsPath) : "";
            Emit("SETTINGSFILE " + settingsPath);
            Emit("SETTINGS " + text);
        }
        catch (Exception ex)
        {
            Emit("SETTINGSREADERROR " + ex.Message);
        }
    }

    private static void Done()
    {
        Emit("DONE");
        _timer?.Stop();
        Application.Current?.Shutdown();
        // If shutdown does not terminate the process for any reason, fail loudly
        // rather than hanging the harness.
        var watchdog = new DispatcherTimer { Interval = TimeSpan.FromSeconds(15) };
        watchdog.Tick += (_, _) => Fail("process did not exit after Done");
        watchdog.Start();
    }

    private static void Fail(string reason)
    {
        _timer?.Stop();
        Emit("FAIL " + reason);
        Environment.Exit(1);
    }

    private static void Emit(string line)
    {
        var text = "UI-E2E|" + line;
        Console.WriteLine(text);
        var path = _protocolPath;
        if (path is null) return;
        lock (_protocolSync)
        {
            try { File.AppendAllText(path, text + Environment.NewLine); }
            catch { /* Best-effort mirror; stdout remains the primary channel. */ }
        }
    }

    // -----------------------------------------------------------------
    // Counting feed handler: delegates to the real local feed handler used
    // by the headless E2E channel, counts every request (suppression proof)
    // and throttles download responses so progress is observable.
    // -----------------------------------------------------------------
    private sealed class CountingFeedHandler : HttpMessageHandler
    {
        private readonly UpdateE2EChannel.LocalFeedHandler _inner;
        private readonly UpdateConfiguration _config;

        public CountingFeedHandler(string feedDir, UpdateConfiguration config)
        {
            _inner = (UpdateE2EChannel.LocalFeedHandler)UpdateE2EChannel.CreateLocalFeedHandler(feedDir, config);
            _config = config;
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var uri = request.RequestUri;
            _feedRequests++;
            Emit("FEEDREQUEST " + (uri?.AbsolutePath ?? "?"));

            var response = await _inner.SendForWrapping(request, cancellationToken).ConfigureAwait(false);

            // Throttle download responses so the real progress UI is observable.
            if (uri is not null && _config.IsTrustedHttps(uri) &&
                uri.AbsolutePath.StartsWith(_config.RequiredDownloadPathPrefix, StringComparison.OrdinalIgnoreCase) &&
                response.StatusCode == HttpStatusCode.OK && response.Content is not null)
            {
                var bytes = await response.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
                response.Content = new ThrottledContent(bytes);
            }

            return response;
        }
    }

    private sealed class ThrottledContent : HttpContent
    {
        private readonly byte[] _data;

        public ThrottledContent(byte[] data) { _data = data; }

        protected override bool TryComputeLength(out long length)
        {
            length = _data.Length;
            return true;
        }

        protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context)
        {
            const int chunkSize = 262144; // 256 KB
            for (int offset = 0; offset < _data.Length; offset += chunkSize)
            {
                int count = Math.Min(chunkSize, _data.Length - offset);
                await stream.WriteAsync(_data.AsMemory(offset, count), System.Threading.CancellationToken.None).ConfigureAwait(false);
                await Task.Delay(10).ConfigureAwait(false); // ~2.6 s for a 66 MB file
            }
        }
    }
}
