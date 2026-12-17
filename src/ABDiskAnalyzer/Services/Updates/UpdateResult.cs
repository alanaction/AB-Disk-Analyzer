namespace ABDiskAnalyzer.Services.Updates;

/// <summary>Overall outcome of an update check or install attempt.</summary>
public enum UpdateOutcome
{
    /// <summary>Server reports a version newer than the installed one (manifest verified).</summary>
    UpdateAvailable,
    /// <summary>Installed version is current or newer — nothing to do.</summary>
    UpToDate,
    /// <summary>Update was downloaded, verified and installed successfully.</summary>
    Installed,
    /// <summary>Check/download/install failed. Diagnostics describe why; never retried silently.</summary>
    Failed,
    /// <summary>User declined or dismissed the notification (no outcome change).</summary>
    Cancelled,
    /// <summary>Update was skipped by the user (that exact version suppressed until reset).</summary>
    Skipped,
}

/// <summary>
/// Result object returned by the update services. All strings are plain text; the UI
/// renders them as literal text (never markup, never commands).
/// </summary>
public sealed class UpdateResult
{
    public UpdateOutcome Outcome { get; init; }

    /// <summary>Verified manifest describing the available update (null unless UpdateAvailable/Installed).</summary>
    public UpdateManifest? Manifest { get; init; }

    /// <summary>Human-readable message (user-facing; plain text).</summary>
    public string Message { get; init; } = "";

    /// <summary>Technical diagnostics (logged, shown on manual checks). Never contains personal data.</summary>
    public string Diagnostics { get; init; } = "";

    public static UpdateResult UpToDate(string message = "You are running the latest version.") =>
        new() { Outcome = UpdateOutcome.UpToDate, Message = message };

    public static UpdateResult Available(UpdateManifest manifest) =>
        new() { Outcome = UpdateOutcome.UpdateAvailable, Manifest = manifest, Message = "An update is available." };

    public static UpdateResult Failure(string message, string diagnostics = "") =>
        new() { Outcome = UpdateOutcome.Failed, Message = message, Diagnostics = diagnostics };

    public static UpdateResult Cancelled(string message = "Update cancelled.") =>
        new() { Outcome = UpdateOutcome.Cancelled, Message = message };

    public static UpdateResult Skipped(string message = "This version has been skipped.") =>
        new() { Outcome = UpdateOutcome.Skipped, Message = message };
}