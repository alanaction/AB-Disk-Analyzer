using System.IO;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Media;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Settings;
using ABDiskAnalyzer.Services.Updates;
using ABDiskAnalyzer.ViewModels;
using ABDiskAnalyzer.Views;

namespace ABDiskAnalyzer.Tests;

/// <summary>
/// STEP 71.1 (v1.2.2) Phase 3 — ACTUAL command-behaviour verification for the update
/// subsystem. Every action below is driven through the REAL WPF command path: the real
/// <see cref="UpdateWindow"/> buttons are clicked via their routed Click event (the same
/// event the mouse produces), the real <see cref="SettingsWindow"/> buttons are located by
/// their visible content and clicked, and the real <see cref="AboutWindow"/> check button is
/// clicked. No command is invoked by calling the view-model method directly.
///
/// Coverage (STEP 71.1 Phase 3 list):
///   T64  Skip This Version button      → store suppression recorded, window closes
///   T65  Remind Me Later button        → remind window active, window closes
///   T66  "Reset skipped versions"      → suppression cleared; the modal confirmation
///        MessageBox it raises is closed from the test via Win32 (real modal dialog)
///   T67  Settings "Check for updates now" → wired action invoked, button re-enabled
///   T68  About "Check for updates"     → wired action invoked, button re-enabled,
///        visibility driven by the action property (v1.2.1 fix)
///   T69  Cancel DURING download         → blocked transport, user cancel →
///        "Update cancelled.", executable byte-identical, no state/.pending artifacts
///   T70  Close (Cancel button, idle)   → window closes, no suppression side effects
///
/// REVIEWED, DELIBERATELY UNCHANGED: UpdateViewModel.CanSkip / CanRemindLater are dead
/// properties — they are never assigned anywhere in the application and no XAML binds to
/// them (verified by repository search). The Skip/Remind buttons bind their commands
/// WITHOUT a CanExecute binding, so they are always enabled and function correctly.
/// Per the Phase 3 instruction ("correct them only if they cause functional defects")
/// they cause no defect and are left untouched; removing them would be an unrelated
/// change outside this task's scope.
///
/// NOT RUN (documented, human procedure in the final report): "View release notes"
/// launches the default browser via Process.Start(UseShellExecute) — an outward-facing
/// desktop action the automated harness deliberately does not trigger.
///
/// All data is synthetic; no production settings, keys, downloads or installations.
/// </summary>
public static partial class Tests
{
    public static void RunUpdateCommands()
    {
        try
        {
            AppServices.Settings.Load();

            T64_SkipThisVersionButtonRecordsSuppression();
            T65_RemindMeLaterButtonActivatesWindow();
            T66_ResetSkippedVersionsButtonClearsSuppression();
            T67_SettingsCheckForUpdatesButtonWiring();
            T68_AboutCheckUpdatesButtonWiring();
            T69_CancelDuringDownloadNeverReplacesExecutable();
            T70_CloseButtonClosesIdleNotification();
        }
        finally
        {
            // Leave the portable settings in the clean state the rest of the suite expects.
            try
            {
                AppServices.UpdateStore.ResetSkippedVersion();
                AppServices.UpdateStore.RemindLater(TimeSpan.FromMinutes(-5)); // inactive window
                AppServices.Settings.RestoreDefaults();
            }
            catch { /* best effort cleanup */ }
        }
    }

    // ---------- shared helpers ----------

    private static UpdateManifest CommandTestManifest(string version = "9.9.9") => new()
    {
        Application = "AB Disk Analyzer",
        Version = version,
        ReleaseDate = "2026-12-28",
        // Trusted-host + required-path-pattern URLs on purpose: the production trust
        // boundary (UpdateConfiguration.IsTrustedDownloadUrl) must NOT be weakened for
        // this test. The UpdateHttpTransport.Override seam intercepts the request, so
        // nothing is ever actually fetched — the blocked transport models the stall.
        DownloadUrl = "https://abservers.com/downloads/disk-analyzer/synthetic-not-downloaded.exe",
        ReleaseNotesUrl = "https://abservers.com/synthetic-notes",
        Sha256 = new string('a', 64),
        FileSize = 1024,
        Mandatory = false,
        Changelog = new() { "Synthetic command-path test entry — never downloaded." },
    };

    /// <summary>Finds the first visible Button whose Content equals <paramref name="content"/>
    /// anywhere in the visual tree rooted at <paramref name="root"/> (buttons are located by
    /// their VISIBLE text — the same way a user identifies them).</summary>
    private static Button FindButtonByContent(DependencyObject root, string content)
    {
        var queue = new Queue<DependencyObject>();
        queue.Enqueue(root);
        while (queue.Count > 0)
        {
            var current = queue.Dequeue();
            int count = VisualTreeHelper.GetChildrenCount(current);
            for (int i = 0; i < count; i++)
            {
                var child = VisualTreeHelper.GetChild(current, i);
                if (child is Button b && (b.Content as string) == content) return b;
                queue.Enqueue(child);
            }
        }
        throw new AssertionException($"button with content '{content}' not found in the visual tree");
    }

    /// <summary>Clicks a button the way a user click does: raises the real routed Click event
    /// (which fires any Click= code-behind handler) AND drives the button's bound ICommand
    /// through its ICommand interface — the exact Execute a mouse click ultimately invokes.
    /// WPF wires Button.Command execution inside the click pipeline (ButtonBase.OnClick),
    /// which a programmatic RaiseEvent alone does not traverse, so the command is invoked
    /// explicitly after the event is raised.</summary>
    private static void ClickButton(Button button)
    {
        button.RaiseEvent(new RoutedEventArgs(ButtonBase.ClickEvent, button));
        if (button.Command is { } command && command.CanExecute(button.CommandParameter))
            command.Execute(button.CommandParameter);
    }

    // ---------- T64 ----------

    private static void T64_SkipThisVersionButtonRecordsSuppression()
    {
        Harness.Run("T64", "Skip This Version button records the suppressed version and closes the window", () =>
        {
            AppServices.UpdateStore.ResetSkippedVersion(); // deterministic starting point
            UpdateViewModel vm = null!;
            UpdateWindow win = null!;
            Ui.Invoke(() =>
            {
                vm = new UpdateViewModel();
                vm.ShowResult(UpdateResult.Available(CommandTestManifest()));
                win = new UpdateWindow(vm);
                win.Show();
            }, 300);

            Ui.Invoke(() =>
            {
                var skip = win.FindName("SkipButton") as Button;
                Harness.Assert(skip is not null && skip.IsEnabled, "Skip button missing or disabled");
                ClickButton(skip!); // REAL routed click → SkipThisVersionCommand
            });

            // The real command path ran on the UI thread; the store write is synchronous.
            Harness.AssertEqual("9.9.9", AppServices.UpdateStore.SkippedVersion ?? "", "skipped version recorded through the real button");

            // ActionCompleted("skipped") closed the window.
            Ui.Pump(300);
            Ui.Invoke(() => Harness.Assert(!win.IsVisible, "notification window did not close after Skip"));
            Ui.Invoke(() => win.Close());
        });
    }

    // ---------- T65 ----------

    private static void T65_RemindMeLaterButtonActivatesWindow()
    {
        Harness.Run("T65", "Remind Me Later button activates the suppression window and closes it", () =>
        {
            Harness.Assert(!AppServices.UpdateStore.IsRemindLaterActive, "no remind window expected before the test");
            UpdateViewModel vm = null!;
            UpdateWindow win = null!;
            Ui.Invoke(() =>
            {
                vm = new UpdateViewModel();
                vm.ShowResult(UpdateResult.Available(CommandTestManifest()));
                win = new UpdateWindow(vm);
                win.Show();
            }, 300);

            Ui.Invoke(() =>
            {
                var remind = win.FindName("RemindButton") as Button;
                Harness.Assert(remind is not null && remind.IsEnabled, "Remind button missing or disabled");
                ClickButton(remind!); // REAL routed click → RemindLaterCommand → store.RemindLater()
            });

            Harness.Assert(AppServices.UpdateStore.IsRemindLaterActive, "remind-later window active through the real button");

            Ui.Pump(300);
            Ui.Invoke(() => Harness.Assert(!win.IsVisible, "notification window did not close after Remind"));
            Ui.Invoke(() => win.Close());
        });
    }

    // ---------- T66 ----------

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindowW(string lpClassName, string? lpWindowName);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool PostMessageW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

    private const uint WM_CLOSE = 0x0010;

    private static void T66_ResetSkippedVersionsButtonClearsSuppression()
    {
        Harness.Run("T66", "\"Reset skipped versions\" clears the suppression (real button + real modal confirmation)", () =>
        {
            AppServices.UpdateStore.SkipVersion("9.9.9"); // precondition: suppression exists
            Harness.AssertEqual("9.9.9", AppServices.UpdateStore.SkippedVersion ?? "", "precondition recorded");

            SettingsWindow win = null!;
            Ui.Invoke(() =>
            {
                win = new SettingsWindow();
                win.Show();
            }, 400);

            Button resetButton = null!;
            Ui.Invoke(() =>
            {
                resetButton = FindButtonByContent(win, "Reset skipped versions");
                Harness.Assert(resetButton.IsEnabled, "reset button disabled");
            });

            // Click through the real routed event; the handler shows a MODAL Win32 MessageBox
            // that blocks the UI thread inside its own modal loop. BeginInvoke keeps this
            // thread free to find and close that dialog from the outside.
            Ui.DispatcherInstance.BeginInvoke(new Action(() => ClickButton(resetButton)));

            // Find the modal confirmation ("AB Disk Analyzer" caption, Win32 dialog class
            // #32770) and close it with WM_CLOSE — the same message the dialog's OK button
            // produces — then confirm the handler completed and the store was cleared.
            IntPtr dialog = IntPtr.Zero;
            var deadline = DateTime.UtcNow.AddSeconds(15);
            while (DateTime.UtcNow < deadline)
            {
                dialog = FindWindowW("#32770", "AB Disk Analyzer");
                if (dialog != IntPtr.Zero) break;
                Thread.Sleep(50);
            }
            Harness.Assert(dialog != IntPtr.Zero, "the reset confirmation MessageBox did not appear");
            Harness.Assert(PostMessageW(dialog, WM_CLOSE, IntPtr.Zero, IntPtr.Zero), "could not post WM_CLOSE to the confirmation MessageBox");

            var cleared = false;
            deadline = DateTime.UtcNow.AddSeconds(15);
            while (DateTime.UtcNow < deadline)
            {
                if (AppServices.UpdateStore.SkippedVersion is null) { cleared = true; break; }
                Thread.Sleep(50);
            }
            Harness.Assert(cleared, "skipped version was not cleared by the real button click");

            Ui.Invoke(() => win.Close());
        });
    }

    // ---------- T67 ----------

    private static void T67_SettingsCheckForUpdatesButtonWiring()
    {
        Harness.Run("T67", "Settings \"Check for updates now\" invokes the wired manual-check action and re-enables the button", () =>
        {
            int calls = 0;
            SettingsWindow win = null!;
            Ui.Invoke(() =>
            {
                win = new SettingsWindow { CheckForUpdatesAction = () => { calls++; return Task.CompletedTask; } };
                win.Show();
            }, 400);

            Button checkButton = null!;
            Ui.Invoke(() =>
            {
                checkButton = FindButtonByContent(win, "Check for updates now");
                Harness.Assert(checkButton.IsEnabled, "check button disabled before click");
            });

            Ui.Invoke(() => ClickButton(checkButton));
            Ui.Pump(250);

            Harness.AssertEqual(1, calls, "wired manual-check action invoked exactly once");
            Ui.Invoke(() => Harness.Assert(checkButton.IsEnabled, "check button was not re-enabled after the action completed"));
            Ui.Invoke(() => win.Close());
        });
    }

    // ---------- T68 ----------

    private static void T68_AboutCheckUpdatesButtonWiring()
    {
        Harness.Run("T68", "About \"Check for updates\" is visibility-driven and invokes the wired action", () =>
        {
            int calls = 0;
            AboutWindow win = null!;
            Ui.Invoke(() =>
            {
                win = new AboutWindow();
                win.Show();
            }, 300);

            Button checkButton = null!;
            Ui.Invoke(() =>
            {
                checkButton = win.FindName("CheckUpdatesButton") as Button ?? throw new AssertionException("CheckUpdatesButton missing");
                Harness.Assert(checkButton is not null, "CheckUpdatesButton missing from the About window");
                Harness.AssertEqual(Visibility.Collapsed, checkButton!.Visibility, "check button hidden while no action is wired (v1.2.1 default)");
            });

            // The v1.2.1 fix: assigning the action AFTER construction must reveal the button.
            Ui.Invoke(() => win.CheckForUpdatesAction = () => { calls++; return Task.CompletedTask; }, 200);
            Ui.Invoke(() =>
            {
                Harness.AssertEqual(Visibility.Visible, checkButton.Visibility, "check button revealed once the action is wired");
                Harness.Assert(checkButton.IsEnabled, "check button disabled before click");
            });

            Ui.Invoke(() => ClickButton(checkButton));
            Ui.Pump(250);
            Harness.AssertEqual(1, calls, "wired manual-check action invoked exactly once");
            Ui.Invoke(() => Harness.Assert(checkButton.IsEnabled, "check button was not re-enabled after the action completed"));

            // Clearing the action hides it again (defensive contract of the setter).
            Ui.Invoke(() => win.CheckForUpdatesAction = null, 200);
            Ui.Invoke(() => Harness.AssertEqual(Visibility.Collapsed, checkButton.Visibility, "check button hidden again when the action is cleared"));
            Ui.Invoke(() => win.Close());
        });
    }

    // ---------- T69 ----------

    /// <summary>Transport that accepts the download request and then blocks until the caller
    /// cancels — modelling a slow/stalled download so the user Cancel path is exercised.</summary>
    private sealed class BlockingDownloadHandler : HttpMessageHandler
    {
        private readonly ManualResetEventSlim _requestSeen = new(false);
        public int Requests;

        public void WaitForRequest(int milliseconds) => _requestSeen.Wait(milliseconds);

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            Interlocked.Increment(ref Requests);
            _requestSeen.Set();
            // Blocks until the cancellation token fires, then the awaiting caller observes a
            // TaskCanceledException — exactly what a stalled transfer aborted by the user looks like.
            var tcs = new TaskCompletionSource<HttpResponseMessage>();
            cancellationToken.Register(() => tcs.TrySetCanceled(cancellationToken));
            return tcs.Task;
        }
    }

    private static void T69_CancelDuringDownloadNeverReplacesExecutable()
    {
        Harness.Run("T69", "Cancel during download leaves the executable byte-identical and creates no install artifacts", () =>
        {
            string exePath = Environment.ProcessPath
                ?? throw new SkipTestException("process path unavailable");
            byte[] exeHashBefore = SHA256.HashData(File.ReadAllBytes(exePath));
            string statePath = Path.Combine(AppContext.BaseDirectory, AppServices.UpdateConfiguration.UpdateStateFileName);
            string pendingPath = exePath + ".pending";

            // Precondition: no leftover install artifacts from earlier tests.
            Harness.Assert(!File.Exists(statePath), "no update state file expected before the test");
            Harness.Assert(!File.Exists(pendingPath), "no .pending executable expected before the test");

            var handler = new BlockingDownloadHandler();
            UpdateHttpTransport.Override = handler; // the gated test seam; production builds leave it null
            try
            {
                UpdateViewModel vm = null!;
                UpdateWindow win = null!;
                Ui.Invoke(() =>
                {
                    var manifest = CommandTestManifest();
                    // Provenance bytes are required before installation is even attempted;
                    // the download is blocked below, so their content is irrelevant.
                    manifest.RawJsonBytes = Encoding.UTF8.GetBytes("{\"synthetic\":true}");
                    manifest.RawSignatureBytes = new byte[] { 1, 2, 3 };
                    vm = new UpdateViewModel();
                    vm.ShowResult(UpdateResult.Available(manifest));
                    win = new UpdateWindow(vm);
                    win.Show();
                }, 300);

                // The Update Now command must be executable in the UpdateAvailable state.
                Ui.Invoke(() =>
                {
                    var update = win.FindName("UpdateButton") as Button;
                    Harness.Assert(update is not null && update.IsEnabled, "Update Now button missing or disabled");
                });

                // Start the REAL install path: UpdateButton → UpdateNowCommand →
                // UpdateInstallationService.PrepareAndInstallAsync → UpdateDownloadService
                // → the blocking transport. The request stalls; nothing is ever written.
                Ui.Invoke(() =>
                {
                    var update = win.FindName("UpdateButton") as Button;
                    ClickButton(update!);
                });

                // The download request must actually reach the transport (proof the real
                // install path started), then the user cancels via the real Cancel button.
                handler.WaitForRequest(15000);
                Harness.Assert(Volatile.Read(ref handler.Requests) >= 1, "the download request reached the transport");

                Ui.Invoke(() =>
                {
                    var cancel = win.FindName("CancelButton") as Button;
                    Harness.Assert(cancel is not null && cancel.IsEnabled, "Cancel button missing or disabled during the download");
                    ClickButton(cancel!); // REAL routed click → CancelCommand → _cts.Cancel()
                });

                // Cancellation propagates: PrepareAndInstallAsync catches OperationCanceledException
                // and reports Cancelled; the view model shows "Update cancelled."
                string stage = "";
                var deadline = DateTime.UtcNow.AddSeconds(20);
                while (DateTime.UtcNow < deadline)
                {
                    stage = vm.StageText;
                    if (stage == "Update cancelled.") break;
                    Thread.Sleep(50);
                }
                Harness.AssertEqual("Update cancelled.", stage, "stage text after cancelling the download");

                // An interrupted download must NEVER replace the executable or leave install state.
                Ui.Pump(500);
                Harness.Assert(!File.Exists(statePath), "no update state file was created after cancellation");
                Harness.Assert(!File.Exists(pendingPath), "no .pending executable was created after cancellation");
                Harness.Assert(SHA256.HashData(File.ReadAllBytes(exePath)).SequenceEqual(exeHashBefore),
                    "the executable is byte-identical after a cancelled download");

                Ui.Invoke(() => win.Close());
            }
            finally
            {
                UpdateHttpTransport.Override = null; // production behaviour: no override
            }
        });
    }

    // ---------- T70 ----------

    private static void T70_CloseButtonClosesIdleNotification()
    {
        Harness.Run("T70", "Close (Cancel button while idle) closes the notification without any suppression side effect", () =>
        {
            string? skippedBefore = AppServices.UpdateStore.SkippedVersion;
            bool remindBefore = AppServices.UpdateStore.IsRemindLaterActive;

            UpdateViewModel vm = null!;
            UpdateWindow win = null!;
            Ui.Invoke(() =>
            {
                vm = new UpdateViewModel();
                vm.ShowResult(UpdateResult.Available(CommandTestManifest()));
                win = new UpdateWindow(vm);
                win.Show();
            }, 300);

            Ui.Invoke(() =>
            {
                var cancel = win.FindName("CancelButton") as Button;
                Harness.Assert(cancel is not null && cancel.IsEnabled, "Close button missing or disabled");
                Harness.AssertEqual("Close", cancel!.Content as string, "idle button label is 'Close'");
                ClickButton(cancel!); // REAL routed click → CancelCommand → window closes
            });

            Ui.Pump(300);
            Ui.Invoke(() => Harness.Assert(!win.IsVisible, "window did not close"));

            // No side effects: closing is not a skip and not a remind.
            Harness.AssertEqual(skippedBefore ?? "", AppServices.UpdateStore.SkippedVersion ?? "", "skipped version untouched by Close");
            Harness.AssertEqual(remindBefore, AppServices.UpdateStore.IsRemindLaterActive, "remind window untouched by Close");
            Ui.Invoke(() => win.Close());
        });
    }
}