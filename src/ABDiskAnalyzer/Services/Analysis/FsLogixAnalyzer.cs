using System.IO;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Services.Analysis;

/// <summary>
/// Generic profile-container storage report (FSLogix-oriented).
/// The user selects a directory that contains profile container folders; this service
/// enumerates VHD/VHDX containers beneath it and reports storage usage per profile.
/// It never mounts, opens for write, moves or modifies containers, and never claims a
/// profile is orphaned solely because of its last modification date.
/// </summary>
public static class FsLogixAnalyzer
{
    private static readonly string[] ContainerPatterns = { "*.vhd", "*.vhdx", "*.avhdx", "*.v2i", "*.v2v" };

    public static List<FsLogixRow> Analyze(string containerRoot, DateTime oldestAllowedUtc,
                                            CancellationToken cancellationToken)
    {
        var rows = new List<FsLogixRow>();
        if (string.IsNullOrWhiteSpace(containerRoot) || !Directory.Exists(containerRoot))
            return rows;

        var rootFull = Path.TrimEndingDirectorySeparator(Path.GetFullPath(containerRoot));

        foreach (var pattern in ContainerPatterns)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var options = new EnumerationOptions
            {
                RecurseSubdirectories = true,
                IgnoreInaccessible = true,
                MatchCasing = MatchCasing.CaseInsensitive,
                AttributesToSkip = 0
            };

            IEnumerable<string> files;
            try
            {
                files = Directory.EnumerateFiles(rootFull, pattern, options);
            }
            catch (Exception ex)
            {
                AppLogger.Warn($"FSLogix enumeration failed for {pattern}: {ex.Message}");
                continue;
            }

            foreach (var file in files)
            {
                cancellationToken.ThrowIfCancellationRequested();
                try
                {
                    var info = new FileInfo(file);
                    var relative = Path.GetRelativePath(rootFull, file);
                    var profileDir = GetProfileDirectory(rootFull, relative);

                    rows.Add(new FsLogixRow
                    {
                        ProfileDirectoryName = profileDir,
                        ContainerFileName = info.Name,
                        ContainerSize = info.Length,
                        AllocatedSize = AllocatedSize.Query(file),
                        LastWriteUtc = info.LastWriteTimeUtc,
                        FullPath = file,
                        AgeThresholdExceeded = info.LastWriteTimeUtc < oldestAllowedUtc
                    });
                }
                catch (Exception ex)
                {
                    AppLogger.Warn($"FSLogix row skipped for {file}: {ex.Message}");
                }
            }
        }

        rows.Sort((a, b) => b.ContainerSize.CompareTo(a.ContainerSize));
        return rows;
    }

    /// <summary>Derives the profile directory name from a container's relative path.</summary>
    private static string GetProfileDirectory(string rootFull, string relativePath)
    {
        // Containers usually live in <root>\<profile>\...; use the first directory level
        // below the selected root as the profile name.
        var parts = relativePath.Split(new[] { '\\', '/' }, StringSplitOptions.RemoveEmptyEntries);
        return parts.Length >= 2 ? parts[0] : "(root)";
    }
}