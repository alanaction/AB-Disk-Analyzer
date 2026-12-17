using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Settings;

namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// Thin facade over the portable settings for the update subsystem (spec §5). It never
/// introduces a second persistence mechanism: update state lives in the existing
/// ABDiskAnalyzer portable settings file, so no registry, scheduled tasks, services or
/// AppData locations are involved.
/// </summary>
public sealed class UpdateSettings
{
    private readonly SettingsService _settings;

    public UpdateSettings(SettingsService settings) => _settings = settings;

    private AppSettings S => _settings.Current;

    /// <summary>Automatic startup checks enabled?</summary>
    public bool CheckOnStartup
    {
        get => S.CheckForUpdatesOnStartup;
        set { S.CheckForUpdatesOnStartup = value; Persist(); }
    }

    /// <summary>Check frequency (default every 24 hours).</summary>
    public UpdateCheckFrequency Frequency
    {
        get => S.UpdateCheckFrequency;
        set { S.UpdateCheckFrequency = value; Persist(); }
    }

    /// <summary>UTC timestamp of the last successful check (never transmitted anywhere).</summary>
    public DateTime? LastSuccessfulCheckUtc => S.LastSuccessfulUpdateCheckUtc;

    /// <summary>Records a successful check and persists it.</summary>
    public void RecordSuccessfulCheck()
    {
        S.LastSuccessfulUpdateCheckUtc = DateTime.UtcNow;
        Persist();
    }

    /// <summary>The version the user explicitly skipped, or null. Only that exact version is suppressed.</summary>
    public string? SkippedVersion => S.SkippedUpdateVersion;

    /// <summary>Skip exactly this version (manual checks still report availability per spec §6).</summary>
    public void SkipVersion(string version)
    {
        S.SkippedUpdateVersion = version;
        S.RemindLaterUntilUtc = null;
        Persist();
    }

    /// <summary>Clear the skipped-version suppression (Settings window "Reset skipped versions").</summary>
    public void ResetSkippedVersion()
    {
        S.SkippedUpdateVersion = null;
        Persist();
    }

    /// <summary>"Remind Me Later": suppress the notification for 24 hours.</summary>
    public void RemindLater(TimeSpan? duration = null)
    {
        S.RemindLaterUntilUtc = DateTime.UtcNow.Add(duration ?? TimeSpan.FromHours(24));
        Persist();
    }

    /// <summary>True while a "Remind Me Later" window is active.</summary>
    public bool IsRemindLaterActive =>
        S.RemindLaterUntilUtc.HasValue && S.RemindLaterUntilUtc.Value > DateTime.UtcNow;

    /// <summary>The latest version observed from the server (informational; shown in Settings).</summary>
    public string? LatestKnownVersion
    {
        get => S.LatestKnownVersion;
        set { S.LatestKnownVersion = value; Persist(); }
    }

    /// <summary>Minimum interval between automatic checks according to the frequency setting.</summary>
    public TimeSpan MinimumInterval => S.UpdateCheckFrequency switch
    {
        UpdateCheckFrequency.EveryLaunch => TimeSpan.Zero,
        UpdateCheckFrequency.Every24Hours => TimeSpan.FromHours(24),
        UpdateCheckFrequency.Every7Days => TimeSpan.FromDays(7),
        UpdateCheckFrequency.Every30Days => TimeSpan.FromDays(30),
        _ => TimeSpan.FromHours(24),
    };

    private void Persist() => _settings.Save();
}