using System.Reflection;

namespace ABDiskAnalyzer.Utilities;

/// <summary>
/// Single source of truth for the human-readable product version used in CLI output,
/// exported reports and scan snapshots. Reads the assembly's InformationalVersion
/// attribute, which the SDK generates from the csproj's &lt;Version&gt; element — so
/// bumping the version only requires editing ABDiskAnalyzer.csproj.
/// </summary>
public static class AppInfo
{
    /// <summary>Human-readable product version (e.g. "1.1.0").</summary>
    public static string Version { get; } = ResolveVersion();

    private static string ResolveVersion()
    {
        var info = typeof(AppInfo).Assembly
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        if (!string.IsNullOrWhiteSpace(info))
        {
            // InformationalVersion may carry source metadata after '+' (e.g. 1.1.0+abc);
            // keep only the semantic portion.
            var plus = info.IndexOf('+');
            return plus >= 0 ? info.Substring(0, plus) : info;
        }
        return typeof(AppInfo).Assembly.GetName().Version?.ToString(3) ?? "0.0.0";
    }
}