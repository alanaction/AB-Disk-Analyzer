using System.Text.Json.Serialization;

namespace ABDiskAnalyzer.Models;

public enum SizeUnitMode { Auto, Bytes, KiB, MiB, GiB, TiB, PiB }
public enum ThemeMode { Dark, Light, System }
public enum HardLinkMode { CountAll, Deduplicate }

/// <summary>
/// Automatic update-check frequency. Serialized as a NUMBER in the portable settings
/// file (System.Text.Json default for enums) — do not change the member order of
/// persisted enums; add new members at the end only.
/// </summary>
public enum UpdateCheckFrequency { EveryLaunch, Every24Hours, Every7Days, Every30Days }

/// <summary>
/// Application settings. Serialized as JSON next to the executable (portable).
/// If the directory is read-only the app runs with in-memory settings and notifies.
/// </summary>
public sealed class AppSettings
{
    // ---- General ----
    public ThemeMode Theme { get; set; } = ThemeMode.System;
    public string Language { get; set; } = "en";           // language-ready architecture; only "en" in v1
    public bool RememberWindowPosition { get; set; } = true;
    public bool RememberColumnLayout { get; set; } = true;

    // ---- File management (v1.1.0) ----
    /// <summary>
    /// Read-Only Mode: when true (default) all file deletion is disabled — context
    /// menu options, keyboard shortcuts and the deletion service itself refuse to
    /// operate. Enforced at the service layer, not just the UI.
    /// </summary>
    public bool ReadOnlyMode { get; set; } = true;

    // ---- Scanning ----
    public int MaxConcurrency { get; set; } = Environment.ProcessorCount;
    public int NetworkConcurrency { get; set; } = 4;
    public bool FollowReparsePoints { get; set; }           // disabled by default
    public HardLinkMode HardLinkHandling { get; set; } = HardLinkMode.CountAll;
    public List<string> ExcludedDirectories { get; set; } = new();
    public List<string> ExcludedExtensions { get; set; } = new();
    public bool IncludeHidden { get; set; } = true;
    public bool IncludeSystem { get; set; } = true;

    // ---- Display ----
    public SizeUnitMode SizeUnit { get; set; } = SizeUnitMode.Auto;
    public int DecimalPrecision { get; set; } = 1;
    public string DateTimeFormat { get; set; } = "auto";    // "auto" = short date pattern
    public bool ShowPercentageBars { get; set; } = true;
    public bool AlternatingRowColors { get; set; } = true;

    /// <summary>
    /// Directory Explorer: draw subtle connector lines between parent folders and their
    /// subfolders (v1.2.1). Enabled by default; settings files written by older versions
    /// lack this property and deserialize to the initializer default (enabled), so the
    /// setting is backward compatible. Disabling hides only the lines — indentation,
    /// expand/collapse chevrons and hierarchy-preserving sorting are unaffected.
    /// </summary>
    public bool ShowFolderConnectionLines { get; set; } = true;
    public TreemapColorMode TreemapColorMode { get; set; } = TreemapColorMode.ByFileType;

    // ---- Updates (v1.2.0) ----
    /// <summary>Automatic update checks: enabled by default. Never transmits identity data.</summary>
    public bool CheckForUpdatesOnStartup { get; set; } = true;

    /// <summary>Automatic check frequency (default: every 24 hours).</summary>
    public UpdateCheckFrequency UpdateCheckFrequency { get; set; } = UpdateCheckFrequency.Every24Hours;

    /// <summary>UTC timestamp of the last successful manifest check (never used to transmit anything).</summary>
    public DateTime? LastSuccessfulUpdateCheckUtc { get; set; }

    /// <summary>Version the user explicitly skipped (only that exact version is suppressed from auto-notifications).</summary>
    public string? SkippedUpdateVersion { get; set; }

    /// <summary>"Remind Me Later" suppression deadline (UTC). Past this time the notification is shown again.</summary>
    public DateTime? RemindLaterUntilUtc { get; set; }

    /// <summary>Latest version seen from the update server (display only; informational).</summary>
    public string? LatestKnownVersion { get; set; }

    /// <summary>Release-notes URL of the latest known version (validated trusted HTTPS before storage).</summary>
    public string? LastReleaseNotesUrl { get; set; }

    // ---- Portability & privacy ----
    public bool RememberRecentLocations { get; set; } = true;
    public bool DiagnosticLogging { get; set; }
    public List<string> RecentLocations { get; set; } = new();

    // Window position (persisted when RememberWindowPosition)
    public double WindowLeft { get; set; } = double.NaN;
    public double WindowTop { get; set; } = double.NaN;
    public double WindowWidth { get; set; } = 1280;
    public double WindowHeight { get; set; } = 800;

    // Column widths for the directory grid (keyed by column name)
    public Dictionary<string, double> ColumnWidths { get; set; } = new();

    /// <summary>Shallow copy for dialog editing (list properties are replaced, not mutated).</summary>
    public AppSettings Clone() => (AppSettings)MemberwiseClone();
}

public enum TreemapColorMode { ByFileType, ByDirectory, ByAge }