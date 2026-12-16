using System.IO;
using System.IO.Compression;
using System.Text;
using System.Text.Json;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Reporting;
using ABDiskAnalyzer.Services.Settings;
using ABDiskAnalyzer.Services.Snapshots;

namespace ABDiskAnalyzer.Tests;

/// <summary>Snapshot round-trip/comparison, export writers and portable settings tests.</summary>
public static partial class Tests
{
    public static void RunPersistence()
    {
        T16_SnapshotRoundTrip();
        T17_SnapshotCompare();
        T18_CsvExport();
        T19_HtmlExport();
        T20_JsonExport();
        T21_Settings();
    }

    // ---------- T16 ----------
    private static void T16_SnapshotRoundTrip()
    {
        Harness.Run("T16", "Snapshot save/load round-trip and format guards", () =>
        {
            var root = TestData.Dir("t16");
            TestData.MakeFile(@"t16\a.txt", 100, 1);
            TestData.MakeFile(@"t16\sub\b.txt", 250, 2);
            var result = Scan(new ScanOptions { RootPaths = new[] { root } });

            var snapPath = Path.Combine(TestData.Root, "t16.abscan");
            SnapshotService.Save(result, snapPath);

            var bytes = File.ReadAllBytes(snapPath);
            Harness.Assert(bytes.Length >= 7, "snapshot file has content");
            Harness.AssertEqual("ABSNAP1", Encoding.ASCII.GetString(bytes, 0, 7), "magic header");

            var loaded = SnapshotService.Load(snapPath);
            Harness.AssertEqual(result.TotalLogicalSize, loaded.TotalLogicalSize, "logical size");
            Harness.AssertEqual(result.FileCount, loaded.FileCount, "file count");
            Harness.AssertEqual(result.FolderCount, loaded.FolderCount, "folder count");
            Harness.AssertEqual(1, loaded.FormatVersion, "format version");
            Harness.Assert(loaded.Directories.Count >= 2, "directories captured");

            // Garbage → InvalidDataException
            var garbage = Path.Combine(TestData.Root, "garbage.abscan");
            File.WriteAllBytes(garbage, new byte[] { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 });
            try
            {
                SnapshotService.Load(garbage);
                throw new AssertionException("garbage snapshot should throw InvalidDataException");
            }
            catch (InvalidDataException) { /* expected */ }

            // Future format version → NotSupportedException
            var future = Path.Combine(TestData.Root, "future.abscan");
            byte[] body;
            using (var ms = new MemoryStream())
            {
                using (var gz = new GZipStream(ms, CompressionMode.Compress, true))
                {
                    var json = """{"FormatVersion":2,"AppVersion":"x"}""";
                    gz.Write(Encoding.UTF8.GetBytes(json));
                }
                body = ms.ToArray();
            }
            File.WriteAllBytes(future, "ABSNAP1"u8.ToArray().Concat(body).ToArray());
            try
            {
                SnapshotService.Load(future);
                throw new AssertionException("future snapshot should throw NotSupportedException");
            }
            catch (NotSupportedException) { /* expected */ }
        });
    }

    // ---------- T17 ----------
    private static void T17_SnapshotCompare()
    {
        Harness.Run("T17", "Snapshot comparison states", () =>
        {
            var snapA = new ScanSnapshot
            {
                FormatVersion = 1, AppVersion = "1.0.0", RootPath = @"C:\data",
                Directories =
                {
                    new SnapshotDirectory { Path = @"C:\data\dirA", LogicalSize = 300 },
                    new SnapshotDirectory { Path = @"C:\data\dirB", LogicalSize = 50 },
                    new SnapshotDirectory { Path = @"C:\data\dirC", LogicalSize = 300 },
                    new SnapshotDirectory { Path = @"C:\data\dirE", LogicalSize = 77 },
                }
            };
            var snapB = new ScanSnapshot
            {
                FormatVersion = 1, AppVersion = "1.0.0", RootPath = @"C:\data",
                Directories =
                {
                    new SnapshotDirectory { Path = @"C:\data\dirA", LogicalSize = 400 }, // increased
                    new SnapshotDirectory { Path = @"C:\data\dirC", LogicalSize = 100 }, // decreased
                    new SnapshotDirectory { Path = @"C:\data\dirD", LogicalSize = 10 },  // added
                    new SnapshotDirectory { Path = @"C:\data\dirE", LogicalSize = 77 },  // unchanged
                    // dirB removed
                }
            };

            var rows = SnapshotService.Compare(snapA, snapB);
            Harness.AssertEqual(5, rows.Count, "five comparison rows");

            void Expect(string dirName, ComparisonState state, long delta)
            {
                var row = rows.Find(r => Path.GetFileName(r.Path) == dirName);
                Harness.Assert(row is not null, $"{dirName} row present");
                Harness.AssertEqual(state, row!.State, $"{dirName} state");
                Harness.AssertEqual(delta, row.Delta, $"{dirName} delta");
            }
            Expect("dirA", ComparisonState.Increased, 100);
            Expect("dirB", ComparisonState.Removed, -50);
            Expect("dirC", ComparisonState.Decreased, -200);
            Expect("dirD", ComparisonState.Added, 10);
            Expect("dirE", ComparisonState.Unchanged, 0);
        });
    }

    // ---------- T18 ----------
    private static void T18_CsvExport()
    {
        Harness.Run("T18", "CSV export: BOM, formula guard, quoting", () =>
        {
            var data = MakeExportData();
            var table = new ExportTable { Title = "Types", Columns = new[] { "Name", "Value" } };
            table.Rows.Add(new[] { "=SUM(A1:A2)", "a,b" });
            table.Rows.Add(new[] { "say \"hi\"", "line1\nline2" });
            data.Tables.Add(table);

            var path = Path.Combine(TestData.Root, "t18.csv");
            ExportService.Export(path, ExportFormat.Csv, data);

            var bytes = File.ReadAllBytes(path);
            Harness.Assert(bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF,
                "UTF-8 BOM present");
            var text = File.ReadAllText(path);
            Harness.AssertContains(text, "'=SUM(A1:A2)", "formula cell prefixed with '");
            Harness.AssertContains(text, "\"a,b\"", "comma cell quoted");
            Harness.AssertContains(text, "\"say \"\"hi\"\"\"", "embedded quotes doubled");
            Harness.AssertContains(text, "\"line1\nline2\"", "newline cell quoted");
        });
    }

    // ---------- T19 ----------
    private static void T19_HtmlExport()
    {
        Harness.Run("T19", "HTML export: entity encoding, self-contained", () =>
        {
            var data = MakeExportData();
            var table = new ExportTable { Title = "Types", Columns = new[] { "Name", "Value" } };
            table.Rows.Add(new[] { "<b>bold</b>", "plain" });
            data.Tables.Add(table);

            var path = Path.Combine(TestData.Root, "t19.html");
            ExportService.Export(path, ExportFormat.Html, data);
            var text = File.ReadAllText(path);

            Harness.AssertContains(text, "<!DOCTYPE html", "doctype");
            Harness.AssertContains(text, "<style>", "inline styles");
            Harness.AssertContains(text, "&lt;b&gt;bold&lt;/b&gt;", "cell entity-encoded");
            Harness.Assert(!text.Contains("<script", StringComparison.OrdinalIgnoreCase), "no script tags");
            Harness.Assert(!text.Contains("src=\"http", StringComparison.OrdinalIgnoreCase), "no external src");
            Harness.Assert(!text.Contains("href=\"http", StringComparison.OrdinalIgnoreCase), "no external href");
            Harness.AssertContains(text, "abservers.com", "publisher shown as text");
        });
    }

    // ---------- T20 ----------
    private static void T20_JsonExport()
    {
        Harness.Run("T20", "JSON export: parseable structure", () =>
        {
            var data = MakeExportData();
            var table = new ExportTable { Title = "Types", Columns = new[] { "Name", "Value" } };
            table.Rows.Add(new[] { "txt", "100" });
            data.Tables.Add(table);

            var path = Path.Combine(TestData.Root, "t20.json");
            ExportService.Export(path, ExportFormat.Json, data);

            using var doc = JsonDocument.Parse(File.ReadAllText(path));
            var root = doc.RootElement;
            Harness.AssertEqual(ABDiskAnalyzer.Utilities.AppInfo.Version, root.GetProperty("version").GetString(), "version");
            Harness.Assert(root.TryGetProperty("tables", out var tables) &&
                          tables.ValueKind == JsonValueKind.Array && tables.GetArrayLength() == 1,
                "tables array with one table");
            Harness.Assert(root.TryGetProperty("summary", out _), "summary present");
        });
    }

    private static ExportData MakeExportData() => new()
    {
        ScanLocation = @"C:\Users\Test\Documents",
        ScanDateUtc = new DateTime(2026, 12, 15, 9, 0, 0, DateTimeKind.Utc),
        ScanDuration = TimeSpan.FromSeconds(1.5),
        ScanCancelled = false,
    };

    // ---------- T21 ----------
    private static void T21_Settings()
    {
        Harness.Run("T21", "Portable settings: round-trip, read-only fallback, recents", () =>
        {
            // Start clean.
            var probe = new SettingsService();
            try { if (File.Exists(probe.SettingsFilePath)) File.Delete(probe.SettingsFilePath); } catch { }

            // Round-trip.
            probe.Current.Theme = ThemeMode.Light;
            probe.Current.MaxConcurrency = 3;
            probe.Current.ExcludedDirectories.Add("nodir");
            probe.Save();
            Harness.Assert(File.Exists(probe.SettingsFilePath), "settings file written");

            var reloaded = new SettingsService();
            reloaded.Load();
            Harness.AssertEqual(ThemeMode.Light, reloaded.Current.Theme, "theme persisted");
            Harness.AssertEqual(3, reloaded.Current.MaxConcurrency, "concurrency persisted");
            Harness.Assert(reloaded.Current.ExcludedDirectories.Contains("nodir"), "exclusions persisted");
            Harness.Assert(!reloaded.StorageUnavailable, "storage available");

            // Read-only directory fallback.
            File.SetAttributes(probe.SettingsFilePath, FileAttributes.ReadOnly);
            try
            {
                reloaded.Current.MaxConcurrency = 7;
                reloaded.Save();
                Harness.Assert(reloaded.StorageUnavailable, "read-only save flagged unavailable");
                Harness.Assert(!string.IsNullOrEmpty(reloaded.StorageMessage), "storage message set");
            }
            finally
            {
                File.SetAttributes(probe.SettingsFilePath, FileAttributes.Normal);
            }
            reloaded.Save();
            Harness.Assert(!reloaded.StorageUnavailable, "save succeeds again after restore");

            // Recent locations ordering.
            reloaded.Current.RememberRecentLocations = true;
            reloaded.AddRecentLocation(@"E:\one");
            reloaded.AddRecentLocation(@"E:\two");
            reloaded.AddRecentLocation(@"E:\one"); // moves to front
            Harness.AssertEqual(2, reloaded.Current.RecentLocations.Count, "recent count");
            Harness.AssertEqual(@"E:\one", reloaded.Current.RecentLocations[0], "most recent first");
            Harness.AssertEqual(@"E:\two", reloaded.Current.RecentLocations[1], "second");
            reloaded.Current.RememberRecentLocations = false;
            reloaded.AddRecentLocation(@"E:\three");
            Harness.AssertEqual(2, reloaded.Current.RecentLocations.Count, "no-op when disabled");

            // Clear stored preferences.
            reloaded.ClearStoredPreferences();
            Harness.Assert(!File.Exists(reloaded.SettingsFilePath), "file deleted");
            Harness.AssertEqual(ThemeMode.System, reloaded.Current.Theme, "defaults restored");
        });
    }
}