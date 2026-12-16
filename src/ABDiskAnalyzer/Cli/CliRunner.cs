using System.Text;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Reporting;
using ABDiskAnalyzer.Services.Scanning;
using ABDiskAnalyzer.Services.Settings;
using ABDiskAnalyzer.Services.Snapshots;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Cli;

/// <summary>
/// Headless CLI support. Exit codes (documented in README.md):
///   0 = success
///   1 = usage error (unknown/missing arguments)
///   2 = path error (root not found or inaccessible)
///   3 = scan completed but with per-path errors (see console output)
///   4 = unexpected failure
/// </summary>
public static class CliRunner
{
    public static bool TryRunHeadless(string[] args)
    {
        if (args.Length == 0) return false;

        // Only treat as CLI when an explicit CLI flag is present; otherwise launch the GUI.
        bool isCli = args.Any(a => a.StartsWith("--", StringComparison.Ordinal));
        if (!isCli) return false;

        try
        {
            Run(args); // CLI mode always suppresses the GUI, regardless of exit code
            return true;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine("AB Disk Analyzer CLI error: " + ex.Message);
            Environment.ExitCode = 4;
            return true;
        }
    }

    private static int Run(string[] args)
    {
        if (args.Contains("--help", StringComparer.OrdinalIgnoreCase) ||
            args.Contains("-?", StringComparer.OrdinalIgnoreCase) ||
            args.Contains("/?", StringComparer.OrdinalIgnoreCase))
        {
            PrintUsage();
            Environment.ExitCode = 0;
            return 0;
        }

        string? scanPath = null;
        string? exportPath = null;
        string? snapshotPath = null;
        int? concurrency = null;

        for (int i = 0; i < args.Length; i++)
        {
            switch (args[i].ToLowerInvariant())
            {
                case "--scan":
                    if (++i >= args.Length) { Console.Error.WriteLine("--scan requires a path."); Environment.ExitCode = 1; return 1; }
                    scanPath = args[i];
                    break;
                case "--export":
                    if (++i >= args.Length) { Console.Error.WriteLine("--export requires a file path."); Environment.ExitCode = 1; return 1; }
                    exportPath = args[i];
                    break;
                case "--snapshot":
                    if (++i >= args.Length) { Console.Error.WriteLine("--snapshot requires a file path."); Environment.ExitCode = 1; return 1; }
                    snapshotPath = args[i];
                    break;
                case "--concurrency":
                    if (++i >= args.Length || !int.TryParse(args[i], out var c) || c < 1)
                    { Console.Error.WriteLine("--concurrency requires a positive integer."); Environment.ExitCode = 1; return 1; }
                    concurrency = c;
                    break;
                default:
                    Console.Error.WriteLine("Unknown argument: " + args[i]);
                    PrintUsage();
                    Environment.ExitCode = 1;
                    return 1;
            }
        }

        if (scanPath is null)
        {
            Console.Error.WriteLine("--scan <path> is required (optionally with --export/--snapshot).");
            PrintUsage();
            Environment.ExitCode = 1;
            return 1;
        }

        if (!System.IO.Directory.Exists(scanPath))
        {
            Console.Error.WriteLine("Path not found or not a directory: " + scanPath);
            Environment.ExitCode = 2;
            return 2;
        }

        var settings = new SettingsService();
        settings.Load();
        var current = settings.Current;

        var options = new ScanOptions
        {
            RootPaths = new[] { scanPath },
            MaxParallelism = concurrency ?? Math.Max(1, current.MaxConcurrency),
            NetworkParallelism = Math.Max(1, current.NetworkConcurrency),
            FollowReparsePoints = current.FollowReparsePoints,
            IncludeHidden = current.IncludeHidden,
            IncludeSystem = current.IncludeSystem,
            ExcludedDirectories = new HashSet<string>(current.ExcludedDirectories, StringComparer.OrdinalIgnoreCase),
            ExcludedExtensions = new HashSet<string>(current.ExcludedExtensions, StringComparer.OrdinalIgnoreCase),
            DeduplicateHardLinks = current.HardLinkHandling == HardLinkMode.Deduplicate
        };

        var engine = new ScanEngine();
        ScanResult result;
        try
        {
            result = engine.ScanAsync(options, new Progress<ScanProgress>(p =>
            {
                Console.Write($"\rScanning: {p.FilesFound:N0} files, {p.FoldersFound:N0} folders, " +
                              $"{SizeFormatter.FormatWithUnit(p.BytesScanned, SizeUnitMode.Auto, 1)}   ");
            })).GetAwaiter().GetResult();
        }
        finally
        {
            engine.Dispose();
            Console.WriteLine();
        }

        PrintSummary(result);

        if (snapshotPath is not null)
        {
            try { SnapshotService.Save(result, snapshotPath); Console.WriteLine("Snapshot saved: " + snapshotPath); }
            catch (Exception ex) { Console.Error.WriteLine("Snapshot save failed: " + ex.Message); Environment.ExitCode = 4; return 4; }
        }

        if (exportPath is not null)
        {
            try
            {
                var format = ExportService.DetectFormat(exportPath);
                var data = BuildExportData(result);
                ExportService.Export(exportPath, format, data);
                Console.WriteLine("Export saved: " + exportPath);
            }
            catch (Exception ex) { Console.Error.WriteLine("Export failed: " + ex.Message); Environment.ExitCode = 4; return 4; }
        }

        int code = result.ErrorCount > 0 ? 3 : 0;
        Environment.ExitCode = code;
        return code;
    }

    private static void PrintSummary(ScanResult result)
    {
        Console.WriteLine();
        Console.WriteLine($"AB Disk Analyzer {AppInfo.Version} — headless scan");
        Console.WriteLine($"  Location : {result.RootPath}");
        Console.WriteLine($"  Files    : {result.FileCount:N0}");
        Console.WriteLine($"  Folders  : {result.FolderCount:N0}");
        Console.WriteLine($"  Logical  : {SizeFormatter.FormatWithUnit(result.TotalLogicalSize, SizeUnitMode.Auto, 1)}");
        Console.WriteLine($"  Allocated: {SizeFormatter.FormatWithUnit(result.TotalAllocatedSize, SizeUnitMode.Auto, 1)}");
        Console.WriteLine($"  Duration : {result.Duration}");
        Console.WriteLine($"  Errors   : {result.ErrorCount:N0}");
        if (result.Cancelled) Console.WriteLine("  Status   : cancelled (partial results)");
        foreach (var kv in result.ErrorCategories.OrderByDescending(x => x.Value))
            Console.WriteLine($"    {kv.Key}: {kv.Value:N0}");
    }

    private static ExportData BuildExportData(ScanResult result)
    {
        var data = new ExportData
        {
            AppVersion = AppInfo.Version,
            ScanLocation = result.RootPath,
            ScanDateUtc = result.EndedUtc,
            ScanDuration = result.Duration,
            ScanCancelled = result.Cancelled
        };
        data.Summary.Add(new KeyValuePair<string, string>("Total logical size", SizeFormatter.FormatWithUnit(result.TotalLogicalSize, SizeUnitMode.Auto, 1)));
        data.Summary.Add(new KeyValuePair<string, string>("Total allocated size", SizeFormatter.FormatWithUnit(result.TotalAllocatedSize, SizeUnitMode.Auto, 1)));
        data.Summary.Add(new KeyValuePair<string, string>("Files", result.FileCount.ToString("N0")));
        data.Summary.Add(new KeyValuePair<string, string>("Folders", result.FolderCount.ToString("N0")));
        data.Summary.Add(new KeyValuePair<string, string>("Errors", result.ErrorCount.ToString("N0")));
        data.Notes.Add("Read-only analysis. No files were modified, moved or deleted.");
        return data;
    }

    private static void PrintUsage()
    {
        var sb = new StringBuilder();
        sb.AppendLine($"AB Disk Analyzer {AppInfo.Version} — portable disk space analysis (ABServers)");
        sb.AppendLine();
        sb.AppendLine("Usage:");
        sb.AppendLine("  ABDiskAnalyzer.exe --scan <path> [--export <file>] [--snapshot <file>] [--concurrency <n>]");
        sb.AppendLine("  ABDiskAnalyzer.exe --help");
        sb.AppendLine();
        sb.AppendLine("Options:");
        sb.AppendLine("  --scan <path>        Scan a local or UNC folder headlessly (no window).");
        sb.AppendLine("  --export <file>      Write a report to <file>; format by extension: .csv, .json or .html.");
        sb.AppendLine("  --snapshot <file>    Save a portable .abscan snapshot of the scan.");
        sb.AppendLine("  --concurrency <n>    Override parallel worker count for this run.");
        sb.AppendLine("  --help                Show this help.");
        sb.AppendLine();
        sb.AppendLine("Running without CLI arguments starts the graphical interface.");
        sb.AppendLine();
        sb.AppendLine("Exit codes:");
        sb.AppendLine("  0 = success");
        sb.AppendLine("  1 = usage error");
        sb.AppendLine("  2 = path error (root not found or inaccessible)");
        sb.AppendLine("  3 = scan completed with per-path errors (counts printed above)");
        sb.AppendLine("  4 = unexpected failure");
        Console.WriteLine(sb.ToString());
    }
}