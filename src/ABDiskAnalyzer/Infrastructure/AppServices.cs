using ABDiskAnalyzer.Services.Scanning;
using ABDiskAnalyzer.Services.Settings;

namespace ABDiskAnalyzer.Infrastructure;

/// <summary>Simple static composition root (avoids an external DI framework).</summary>
public static class AppServices
{
    public static SettingsService Settings { get; } = new();
    public static ScanEngine Engine { get; } = new();
}