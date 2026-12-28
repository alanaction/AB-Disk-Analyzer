using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using ABDiskAnalyzer.Services.Updates;
using ABDiskAnalyzer.ViewModels;
using ABDiskAnalyzer.Views;

namespace ABDiskAnalyzer.Tests;

/// <summary>
/// STEP 71 (v1.2.2) runtime regression coverage for the update notification window.
///
/// Production v1.2.1 crashed with
///   System.InvalidOperationException: A TwoWay or OneWayToSource binding cannot work on
///   the read-only property 'ProgressValue' of type 'ABDiskAnalyzer.ViewModels.UpdateViewModel'
/// because UpdateWindow.xaml bound ProgressBar.Value="{Binding ProgressValue}" without an
/// explicit mode; WPF defaults ProgressBar.Value to TwoWay and ProgressValue has a private
/// setter. These tests exercise the REAL window (construction, render, layout, dispatcher
/// pumping, progress rendering, clean close) on an STA thread — never static XAML inspection.
///
/// All data is synthetic: no network, no downloads, no installations, no production settings.
/// </summary>
public static partial class Tests
{
    public static void RunUpdateUi()
    {
        try
        {
            T59_NotificationWindowOpensWithoutBindingException();
            T60_ActionButtonsAccessibleAndNotClipped();
            T61_ProgressBarRendersProgressChanges();
            T62_DialogClosesCleanly();
            T63_BothThemesRenderWithoutBindingExceptions();
        }
        finally
        {
            Ui.Shutdown();
        }
    }

    // ------------------------------------------------------------------
    // Shared WPF runtime scaffolding: ONE dedicated STA thread. WPF allows a
    // single Application instance per AppDomain, and T55 (which runs earlier
    // in Program.cs) already created an ABDiskAnalyzer.App whose InitializeComponent
    // loaded the production resource stack (DarkTheme + Controls) into
    // Application.Current.Resources. We reuse that instance when present and
    // create one only if it is missing — never a second one.
    // ------------------------------------------------------------------

    private static class Ui
    {
        private static Dispatcher? _dispatcher;
        private static Thread? _thread;
        private static readonly List<Exception> UiExceptions = new();
        private static readonly ManualResetEventSlim Ready = new(false);
        private static volatile Exception? _startupFailure;

        /// <summary>UI-thread exceptions captured since the last ClearUiExceptions().</summary>
        public static IReadOnlyList<Exception> UiExceptionsSnapshot
        {
            get { lock (UiExceptions) return UiExceptions.ToList(); }
        }

        public static void ClearUiExceptions()
        {
            lock (UiExceptions) UiExceptions.Clear();
        }

        public static Dispatcher DispatcherInstance =>
            _dispatcher ?? throw new AssertionException("WPF runtime not initialised");

        private static void Ensure()
        {
            if (_thread is not null) return;
            _thread = new Thread(() =>
            {
                try
                {
                    // Reuse the existing Application (from T55) or create exactly one.
                    if (Application.Current is null)
                    {
                        var app = new ABDiskAnalyzer.App();
                        app.InitializeComponent(); // loads App.xaml resources (theme + controls)
                    }

                    var dispatcher = Dispatcher.CurrentDispatcher;
                    // Capture UI-thread exceptions (e.g. binding failures) instead of tearing down.
                    dispatcher.UnhandledException += (_, args) =>
                    {
                        lock (UiExceptions) UiExceptions.Add(args.Exception);
                        args.Handled = true;
                    };
                    _dispatcher = dispatcher;
                    Ready.Set();
                    Dispatcher.PushFrame(new DispatcherFrame { Continue = true });
                    // The frame above runs until InvokeShutdown() is called from Shutdown().
                }
                catch (Exception ex)
                {
                    _startupFailure = ex;
                    Ready.Set();
                }
            });
            _thread.SetApartmentState(ApartmentState.STA);
            _thread.IsBackground = true;
            _thread.Start();
            if (!Ready.Wait(TimeSpan.FromSeconds(30)))
                throw new AssertionException("WPF UI runtime thread did not start within 30 s");
            if (_startupFailure is not null)
                throw new AssertionException($"WPF UI runtime failed to initialise: {_startupFailure.GetType().Name}: {_startupFailure.Message}");
        }

        /// <summary>Runs <paramref name="action"/> on the UI thread and lets rendering settle.</summary>
        public static void Invoke(Action action, int settleMs = 250)
        {
            Ensure();
            DispatcherInstance.Invoke(action);
            Pump(settleMs);
        }

        /// <summary>Keeps the dispatcher busy long enough for render/layout passes.</summary>
        public static void Pump(int ms)
        {
            Ensure();
            var deadline = DateTime.UtcNow.AddMilliseconds(ms);
            while (DateTime.UtcNow < deadline)
            {
                DispatcherInstance.Invoke(() => { }, DispatcherPriority.SystemIdle);
                Thread.Sleep(5);
            }
        }

        public static void Shutdown()
        {
            var dispatcher = _dispatcher;
            var thread = _thread;
            if (dispatcher is null || thread is null) return;
            _dispatcher = null;
            _thread = null;
            try { dispatcher.InvokeShutdown(); } catch { /* best effort */ }
            if (!thread.Join(TimeSpan.FromSeconds(10)))
            {
                try { thread.Interrupt(); } catch { /* best effort */ }
            }
        }
    }

    private static UpdateManifest SyntheticManifest() => new()
    {
        Application = "AB Disk Analyzer",
        Version = "9.9.9", // deliberately far above any real release — synthetic only
        ReleaseDate = "2026-12-28",
        DownloadUrl = "https://abservers.invalid/synthetic-not-downloaded.exe",
        ReleaseNotesUrl = "https://abservers.invalid/synthetic-notes",
        Sha256 = new string('a', 64),
        FileSize = 66_000_000,
        Mandatory = false,
        Changelog = new()
        {
            "Synthetic regression entry 1 — never downloaded, never installed.",
            "Synthetic regression entry 2 — used only to exercise the changelog list.",
        },
    };

    /// <summary>Sets a private-setter property on the view model through the property's
    /// private setter accessor (the same code path the update engine uses).</summary>
    private static void SetPrivateSetterProperty(object target, string propertyName, object value)
    {
        var pi = target.GetType().GetProperty(propertyName,
            BindingFlags.Public | BindingFlags.Instance);
        if (pi is null) throw new AssertionException($"property '{propertyName}' not found");
        var setter = pi.GetSetMethod(nonPublic: true);
        if (setter is null) throw new AssertionException($"property '{propertyName}' has no setter");
        setter.Invoke(target, new[] { value });
    }

    private static T? FindVisualParent<T>(DependencyObject child) where T : DependencyObject
    {
        var parent = System.Windows.Media.VisualTreeHelper.GetParent(child);
        while (parent is not null)
        {
            if (parent is T match) return match;
            parent = System.Windows.Media.VisualTreeHelper.GetParent(parent);
        }
        return null;
    }

    /// <summary>Fails the test if the UI thread captured any exception (e.g. a binding failure).</summary>
    private static void AssertNoUiExceptions(string what)
    {
        var snapshot = Ui.UiExceptionsSnapshot;
        Harness.Assert(snapshot.Count == 0,
            $"{what}: {snapshot.Count} UI-thread exception(s) captured; first: {snapshot.FirstOrDefault()?.GetType().Name}: {snapshot.FirstOrDefault()?.Message}");
    }

    // ------------------------------------------------------------------
    // T59 — the notification opens at all (production crash reproduced/fixed here)
    // ------------------------------------------------------------------

    private static void T59_NotificationWindowOpensWithoutBindingException()
    {
        Harness.Run("T59", "Update notification window opens without binding exception (production v1.2.1 crash)", () =>
        {
            Ui.ClearUiExceptions();
            UpdateViewModel vm = null!;
            UpdateWindow win = null!;
            Ui.Invoke(() =>
            {
                vm = new UpdateViewModel();
                vm.ShowResult(UpdateResult.Available(SyntheticManifest()));
                win = new UpdateWindow(vm); // threw InvalidOperationException in v1.2.1
                win.Show();
            }, 400);

            // View-model state is plain CLR state and thread-safe to read here.
            Harness.Assert(vm.HasUpdate, "view model did not enter the UpdateAvailable state");
            Harness.AssertEqual("9.9.9", vm.LatestVersionText, "rendered latest version");

            // WPF objects are thread-affine: every window/element read happens on the UI
            // thread (Dispatcher.Invoke rethrows assertion failures back to this thread).
            Ui.Invoke(() =>
            {
                Harness.Assert(win.IsVisible, "UpdateWindow did not become visible after Show()");
                Harness.Assert(win.Title.Contains("Update", StringComparison.OrdinalIgnoreCase),
                    $"window title does not reflect the update notification: '{win.Title}'");

                // The binding that crashed production must now be functional: the progress bar
                // exists, starts collapsed (not busy) and is bound to ProgressValue.
                var bar = win.FindName("ProgressDialog") as ProgressBar;
                Harness.Assert(bar is not null, "ProgressDialog not found in the window");
                Harness.AssertEqual(Visibility.Collapsed, bar!.Visibility, "progress bar visibility while idle");
                Harness.AssertEqual(0.0, bar.Value, "initial progress value");
            });
            AssertNoUiExceptions("notification window open");

            Ui.Invoke(() => win.Close());
        });
    }

    // ------------------------------------------------------------------
    // T60 — Update Now / Remind Me Later / Skip This Version / Close are
    //        accessible and none is clipped by the fixed 560 px window width
    // ------------------------------------------------------------------

    private static void T60_ActionButtonsAccessibleAndNotClipped()
    {
        Harness.Run("T60", "Update Now, Remind Me Later, Skip This Version and Close are accessible and unclipped", () =>
        {
            Ui.ClearUiExceptions();
            UpdateViewModel vm = null!;
            UpdateWindow win = null!;
            Ui.Invoke(() =>
            {
                vm = new UpdateViewModel();
                vm.ShowResult(UpdateResult.Available(SyntheticManifest()));
                win = new UpdateWindow(vm);
                win.Show();
            }, 500); // let layout settle at the real window size

            // All WPF object reads below happen on the UI thread (thread affinity).
            Ui.Invoke(() =>
            {
                // Accessibility: visible, enabled, non-zero rendered size.
                (string name, FrameworkElement? el)[] actions =
                {
                    ("Update now", win.FindName("UpdateButton") as FrameworkElement),
                    ("Remind me later", win.FindName("RemindButton") as FrameworkElement),
                    ("Skip this version", win.FindName("SkipButton") as FrameworkElement),
                    ("Close", win.FindName("CancelButton") as FrameworkElement),
                };
                foreach (var (name, el) in actions)
                {
                    Harness.Assert(el is not null, $"action button '{name}' missing from the window");
                    Harness.Assert(el!.IsVisible, $"action button '{name}' is not visible");
                    Harness.Assert(el.IsEnabled, $"action button '{name}' is not enabled");
                    Harness.Assert(el.ActualWidth > 0 && el.ActualHeight > 0,
                        $"action button '{name}' has zero rendered size");
                }

                // Clipping: every button must fit fully inside the window bounds.
                var windowRect = new Rect(win.Left, win.Top, win.ActualWidth, win.ActualHeight);
                foreach (var (name, el) in actions)
                {
                    var screen = el!.PointToScreen(new Point(0, 0));
                    var bounds = new Rect(screen, new Size(el.ActualWidth, el.ActualHeight));
                    Harness.Assert(bounds.Right <= windowRect.Right + 1 && bounds.Left >= windowRect.Left - 1,
                        $"action button '{name}' extends past the window edge (button right={bounds.Right:F0}, window right={windowRect.Right:F0})");
                }

                // The actions row must not overflow its allotted width (Phase 3 measurement).
                var actionsRow = FindVisualParent<Panel>(actions[0].el!);
                var contentGrid = win.Content as FrameworkElement;
                Harness.Assert(contentGrid is not null, "window content root not found");
                if (actionsRow is not null && contentGrid is not null)
                {
                    // Usable width = content grid width minus its own margin (Grid Margin="16").
                    var usable = contentGrid.ActualWidth - contentGrid.Margin.Left - contentGrid.Margin.Right;
                    Harness.Assert(actionsRow.ActualWidth <= usable + 1,
                        $"actions row ({actionsRow.ActualWidth:F0} px) exceeds the usable content width ({usable:F0} px) — buttons are clipped");
                }

                // "Update now" is the default button and Close maps to Esc — both must remain
                // keyboard-reachable.
                Harness.Assert(win.FindName("UpdateButton") is Button { IsDefault: true },
                    "Update button is not the window default");
                Harness.Assert(win.FindName("CancelButton") is Button { IsCancel: true },
                    "close/cancel button is not the window cancel (Esc) button");
            });
            AssertNoUiExceptions("action button layout");
            Ui.Invoke(() => win.Close());
        });
    }

    // ------------------------------------------------------------------
    // T61 — progress changes render on the real ProgressBar (the crashed binding)
    // ------------------------------------------------------------------

    private static void T61_ProgressBarRendersProgressChanges()
    {
        Harness.Run("T61", "Progress changes render on the update window progress bar", () =>
        {
            Ui.ClearUiExceptions();
            UpdateViewModel vm = null!;
            UpdateWindow win = null!;
            Ui.Invoke(() =>
            {
                vm = new UpdateViewModel();
                vm.ShowResult(UpdateResult.Available(SyntheticManifest()));
                win = new UpdateWindow(vm);
                win.Show();
            });

            // Simulate the engine's progress flow: busy on → progress rises → busy off.
            // Every WPF element read happens on the UI thread (thread affinity).
            Ui.Invoke(() => SetPrivateSetterProperty(vm, "IsBusy", true), 200);
            Ui.Invoke(() =>
            {
                var bar = win.FindName("ProgressDialog") as ProgressBar;
                Harness.Assert(bar is not null && bar.Visibility == Visibility.Visible,
                    "progress bar did not become visible when the view model entered the busy state");
            });

            foreach (var target in new[] { 25.0, 60.0, 100.0 })
            {
                Ui.Invoke(() => SetPrivateSetterProperty(vm, "ProgressValue", target), 150);
                Ui.Invoke(() =>
                {
                    var bar = win.FindName("ProgressDialog") as ProgressBar;
                    Harness.AssertEqual(target, bar!.Value, $"progress bar value after ProgressValue={target}");
                });
            }

            // Leave busy; the bar collapses again and the Close button label returns.
            Ui.Invoke(() => SetPrivateSetterProperty(vm, "IsBusy", false), 250);
            Ui.Invoke(() =>
            {
                var bar = win.FindName("ProgressDialog") as ProgressBar;
                Harness.Assert(bar is not null && bar.Visibility == Visibility.Collapsed,
                    "progress bar did not collapse when the view model left the busy state");
                var cancelButton = win.FindName("CancelButton") as Button;
                Harness.Assert(cancelButton is not null && (string?)cancelButton.Content == "Close",
                    "close button label did not return to 'Close' after the busy state");
            });

            AssertNoUiExceptions("progress rendering");
            Ui.Invoke(() => win.Close());
        });
    }

    // ------------------------------------------------------------------
    // T62 — the dialog closes cleanly (no hang, no lingering modal state)
    // ------------------------------------------------------------------

    private static void T62_DialogClosesCleanly()
    {
        Harness.Run("T62", "Update notification dialog closes cleanly", () =>
        {
            Ui.ClearUiExceptions();
            UpdateViewModel vm = null!;
            UpdateWindow win = null!;
            Ui.Invoke(() =>
            {
                vm = new UpdateViewModel();
                vm.ShowResult(UpdateResult.Available(SyntheticManifest()));
                win = new UpdateWindow(vm);
                win.Show();
            });
            Ui.Invoke(() => Harness.Assert(win.IsVisible, "window not visible before close"));

            Ui.Invoke(() => win.Close(), 300);
            Ui.Invoke(() => Harness.Assert(!win.IsVisible, "window still visible after Close()"));

            // Closing the window must not take the dispatcher down with it.
            Ui.Pump(200);
            var alive = false;
            Ui.DispatcherInstance.Invoke(() => alive = true);
            Harness.Assert(alive, "dispatcher became unusable after closing the window");

            AssertNoUiExceptions("dialog close");
        });
    }

    // ------------------------------------------------------------------
    // T63 — dark AND light themes render the notification without exceptions
    // ------------------------------------------------------------------

    private static void T63_BothThemesRenderWithoutBindingExceptions()
    {
        foreach (var theme in new[] { "DarkTheme.xaml", "LightTheme.xaml" })
        {
            Harness.Run("T63", $"Update notification window renders under {theme}", () =>
            {
                Ui.ClearUiExceptions();

                // Swap the theme dictionary exactly as ThemeService.Apply does.
                Ui.Invoke(() =>
                {
                    var app = Application.Current ?? throw new AssertionException("no Application instance");
                    var merged = app.Resources.MergedDictionaries;
                    for (int i = merged.Count - 1; i >= 0; i--)
                        if (merged[i].Source is not null && merged[i].Source.OriginalString.EndsWith("DarkTheme.xaml"))
                            merged.RemoveAt(i);
                    merged.Add(new ResourceDictionary
                    { Source = new Uri($"pack://application:,,,/ABDiskAnalyzer;component/Resources/Branding/{theme}", UriKind.Absolute) });
                });

                UpdateViewModel vm = null!;
                UpdateWindow win = null!;
                Ui.Invoke(() =>
                {
                    vm = new UpdateViewModel();
                    vm.ShowResult(UpdateResult.Available(SyntheticManifest()));
                    win = new UpdateWindow(vm);
                    win.Show();
                }, 300);
                Ui.Invoke(() =>
                {
                    Harness.Assert(win.IsVisible, $"window not visible under {theme}");

                    var update = win.FindName("UpdateButton") as Button;
                    Harness.Assert(update is not null && update.ActualWidth > 0 && update.ActualHeight > 0,
                        $"update button did not render under {theme}");
                });

                // Progress binding still functional under the swapped theme.
                Ui.Invoke(() => SetPrivateSetterProperty(vm, "ProgressValue", 42.0), 150);
                Ui.Invoke(() =>
                {
                    // The bar is collapsed while idle; verify the bound target accepts the value.
                    var bar = win.FindName("ProgressDialog") as ProgressBar;
                    Harness.Assert(bar is not null, "progress bar missing under theme switch");
                    Harness.AssertEqual(42.0, bar!.Value, $"progress value under {theme}");
                });

                AssertNoUiExceptions($"render under {theme}");
                Ui.Invoke(() => win.Close());
            });
        }
    }
}