using ABDiskAnalyzer.Services.Scanning;
using ABDiskAnalyzer.Services.Settings;
using ABDiskAnalyzer.Services.Updates;

namespace ABDiskAnalyzer.Infrastructure;

/// <summary>Simple static composition root (avoids an external DI framework).</summary>
public static class AppServices
{
    public static SettingsService Settings { get; } = new();
    public static ScanEngine Engine { get; } = new();

    // ---- Update system (v1.2.0) ----
    public static UpdateConfiguration UpdateConfiguration { get; } = UpdateConfiguration.ForAbDiskAnalyzer();
    public static UpdateVerificationService UpdateVerification { get; } = new();
    public static UpdateSettings UpdateStore { get; } = new(Settings);
    public static UpdateService Updater { get; } = new(UpdateConfiguration, UpdateVerification, UpdateStore);
    public static UpdateInstallationService UpdateInstallation { get; } = new(UpdateConfiguration, UpdateVerification);
    public static UpdateRollbackService UpdateRollback { get; } = new(UpdateInstallation, UpdateConfiguration);

    /// <summary>
    /// Set by App.OnStartup after a just-installed update (success notice) or a rollback
    /// (warning); the main window shows it once and clears it.
    /// </summary>
    public static string? PendingStartupNotice { get; set; }
}