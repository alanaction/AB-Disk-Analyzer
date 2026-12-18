using System.IO;
using System.Reflection;

namespace ABDiskAnalyzer.Tests;

/// <summary>
/// Single shared provider for the application version displayed by the test harness.
/// The authoritative source is the referenced ABDiskAnalyzer app assembly, whose
/// InformationalVersion is derived from the csproj &lt;Version&gt; element (the single
/// authoritative version source per VERSIONING.md). Nothing here is hardcoded, so the
/// banner cannot drift when tools\Update-Version.ps1 increments the version.
/// </summary>
public static class BuildInfo
{
    /// <summary>Assembly of the referenced application under test.</summary>
    public static Assembly AppAssembly => typeof(ABDiskAnalyzer.App).Assembly;

    /// <summary>Application version (X.Y.Z) taken from the app assembly's InformationalVersion.</summary>
    public static string AppVersion
    {
        get
        {
            var informational = AppAssembly
                .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion
                ?? AppAssembly.GetName().Version?.ToString()
                ?? "unknown";
            // Strip any source-control metadata suffix (e.g. "1.2.1+abc1234").
            var plus = informational.IndexOf('+');
            return plus >= 0 ? informational.Substring(0, plus) : informational;
        }
    }

    /// <summary>The harness banner line, built from the authoritative app assembly version.</summary>
    public static string BannerLine => $"AB Disk Analyzer {AppVersion} — test harness";

    /// <summary>
    /// Locates the repository root by walking up from the test executable's directory
    /// looking for ABDiskAnalyzer.slnx. Throws SkipTestException when not found so the
    /// source-inspection tests degrade gracefully rather than failing spuriously.
    /// </summary>
    public static string FindSolutionRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null && !File.Exists(Path.Combine(dir.FullName, "ABDiskAnalyzer.slnx")))
            dir = dir.Parent;
        if (dir is null) throw new SkipTestException("solution root (ABDiskAnalyzer.slnx) not found");
        return dir.FullName;
    }
}