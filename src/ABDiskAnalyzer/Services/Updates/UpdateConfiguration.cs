namespace ABDiskAnalyzer.Services.Updates;

/// <summary>
/// Application-specific update configuration (kept separate from the reusable update
/// engine so the engine can serve other ABServers utilities — spec §3). All values are
/// compile-time constants; no credentials, tokens or install identifiers are involved.
/// </summary>
public sealed class UpdateConfiguration
{
    /// <summary>Human-readable product name the manifest must identify (validated).</summary>
    public string ApplicationName { get; init; } = "AB Disk Analyzer";

    /// <summary>Update manifest endpoint (HTTPS, fixed). Never substituted from metadata.</summary>
    public string ManifestUrl { get; init; } = "https://abservers.com/updates/disk-analyzer/latest.json";

    /// <summary>Detached manifest signature URL (sits beside the manifest).</summary>
    public string SignatureUrl { get; init; } = "https://abservers.com/updates/disk-analyzer/latest.json.sig";

    /// <summary>
    /// Hosts permitted for the manifest, signature and downloads. Only these exact
    /// hosts or their subdomains are trusted; redirects anywhere else are refused.
    /// </summary>
    public string[] TrustedHosts { get; init; } = { "abservers.com" };

    /// <summary>
    /// URL path prefix that download links must start with (the product folder on the
    /// server). Refuses downloads from any other path (spec §7).
    /// </summary>
    public string RequiredDownloadPathPrefix { get; init; } = "/downloads/disk-analyzer/";

    /// <summary>Release-notes links must be HTTPS on a trusted host.</summary>
    public bool RequireTrustedReleaseNotes { get; init; } = true;

    /// <summary>Timeout for the update-metadata request (spec §4: five seconds).</summary>
    public TimeSpan MetadataTimeout { get; init; } = TimeSpan.FromSeconds(5);

    /// <summary>Maximum accepted manifest JSON size in bytes (hard limit; defends against oversized responses).</summary>
    public long MaxManifestBytes { get; init; } = 1024 * 1024; // 1 MiB

    /// <summary>Hard cap on download size even if a (validly signed) manifest claims more.</summary>
    public long MaxDownloadBytes { get; init; } = 512L * 1024 * 1024; // 512 MiB

    /// <summary>Maximum redirect hops followed when downloading (each hop re-validated).</summary>
    public int MaxRedirects { get; init; } = 5;

    /// <summary>Name of the executable the updater may replace (must equal the running process path's file name).</summary>
    public string ApplicationExeName { get; init; } = "ABDiskAnalyzer.exe";

    /// <summary>Directory name (beside the exe) holding update state/backup files.</summary>
    public string UpdateStateFileName { get; init; } = "ABDiskAnalyzer.update-state.json";

    /// <summary>Backup file suffix used for the recoverable pre-update copy.</summary>
    public string BackupFileSuffix { get; init; } = ".abrollback";

    /// <summary>
    /// File name (beside the exe) for the raw signed-manifest bundle written by the updater
    /// and cryptographically re-verified by the update helper immediately before installation.
    /// The bundle's trust anchor is the EMBEDDED public key — never the file's presence or
    /// the writable update-state file. Signature file = this name + ".sig".
    /// </summary>
    public string UpdateManifestBundleFileName { get; init; } = "ABDiskAnalyzer.update-manifest.json";

    /// <summary>
    /// How long the resident update helper waits for the newly installed application to
    /// confirm startup health before rolling back. Process-exit detection is immediate; this
    /// is the startup-timeout backstop (covers hangs and silent initialization failures).
    /// </summary>
    public TimeSpan HealthCheckTimeout { get; init; } = TimeSpan.FromMinutes(3);

    /// <summary>
    /// How long the updating process waits for the resident update helper to confirm it
    /// verified this process as its parent (the readiness handshake) before it exits.
    /// The helper is a copy of the application executable and must self-extract the
    /// bundled runtime before its fail-closed parent-process guard can run; the parent
    /// must stay alive during that extraction. Fail-safe: if the marker never appears,
    /// the parent exits anyway and the helper then fails closed on its own guard, with
    /// the stale state self-healing at the next update attempt.
    /// </summary>
    public TimeSpan HelperHandshakeTimeout { get; init; } = TimeSpan.FromMinutes(2);

    /// <summary>Default base configuration for AB Disk Analyzer.</summary>
    public static UpdateConfiguration ForAbDiskAnalyzer() => new()
    {
        ApplicationName = "AB Disk Analyzer",
        ManifestUrl = "https://abservers.com/updates/disk-analyzer/latest.json",
        SignatureUrl = "https://abservers.com/updates/disk-analyzer/latest.json.sig",
        TrustedHosts = new[] { "abservers.com" },
        RequiredDownloadPathPrefix = "/downloads/disk-analyzer/",
        ApplicationExeName = "ABDiskAnalyzer.exe",
        UpdateStateFileName = "ABDiskAnalyzer.update-state.json",
        BackupFileSuffix = ".abrollback",
    };

    /// <summary>True when <paramref name="uri"/> is HTTPS on a trusted host.</summary>
    public bool IsTrustedHttps(Uri? uri)
    {
        if (uri is null || !uri.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)) return false;
        var host = uri.IdnHost;
        foreach (var allowed in TrustedHosts)
        {
            if (host.Equals(allowed, StringComparison.OrdinalIgnoreCase)) return true;
            if (host.EndsWith("." + allowed, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    /// <summary>True when a download URL is trusted AND inside the required product folder.</summary>
    public bool IsTrustedDownloadUrl(Uri? uri)
        => IsTrustedHttps(uri) && uri!.AbsolutePath.StartsWith(RequiredDownloadPathPrefix, StringComparison.OrdinalIgnoreCase);
}