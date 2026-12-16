using System.IO;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Analysis;
using ABDiskAnalyzer.Utilities;

namespace ABDiskAnalyzer.Tests;

/// <summary>Duplicate detection, size formatting and pure analysis-service tests.</summary>
public static partial class Tests
{
    public static void RunAnalysis()
    {
        T10_HardLinks();
        T13_Duplicates();
        T23_SizeFormatter();
        T24_AnalysisService();
    }

    // ---------- T10 ----------
    private static void T10_HardLinks()
    {
        Harness.RunAsync("T10", "Hard-link recognition and duplicate grouping", async () =>
        {
            var rootA = TestData.Dir("t10a");
            var a = TestData.MakeFile(@"t10a\a.txt", 1000, 5);
            var b = Path.Combine(rootA, "b.txt");
            Native.CreateHardLink(b, a);
            var c = Path.Combine(rootA, "c.txt");
            File.Copy(a, c); // same content, separate file index
            TestData.MakeFile(@"t10a\d.txt", 1000, 6); // same size, different content

            var rootB = TestData.Dir("t10b");
            var a2 = TestData.MakeFile(@"t10b\a2.txt", 800, 8);
            var b2 = Path.Combine(rootB, "b2.txt");
            Native.CreateHardLink(b2, a2);

            var entries = new List<FileEntry>();
            entries.AddRange(Scan(new ScanOptions { RootPaths = new[] { rootA } }).Files);
            entries.AddRange(Scan(new ScanOptions { RootPaths = new[] { rootB } }).Files);
            Harness.AssertEqual(6, entries.Count, "scan collected all files");

            var finder = new DuplicateFinder();
            var groups = await finder.FindAsync(entries, 1, verifyBytes: true, checkHardLinks: true,
                CancellationToken.None);

            Harness.AssertEqual(2, groups.Count, "duplicate group count");

            var g1000 = groups.Find(g => g.FileSize == 1000);
            Harness.Assert(g1000 is not null, "size-1000 group exists");
            Harness.AssertEqual(3, g1000!.CopyCount, "three copies of the seed-5 content");
            Harness.Assert(!g1000.AllHardLinked, "copy breaks the hard-link chain → not all hard-linked");
            Harness.AssertEqual(2000L, g1000.RecoverableBytes, "recoverable = 1000 × 2");

            var g800 = groups.Find(g => g.FileSize == 800);
            Harness.Assert(g800 is not null, "size-800 group exists");
            Harness.Assert(g800!.AllHardLinked, "pure hard-link pair recognised");
            Harness.AssertEqual(0L, g800.RecoverableBytes, "hard-linked pair recovers nothing");

            var filtered = await finder.FindAsync(entries, 2000, verifyBytes: true, checkHardLinks: true,
                CancellationToken.None);
            Harness.AssertEqual(0, filtered.Count, "minFileSize filter removes all groups");
        });
    }

    // ---------- T13 ----------
    private static void T13_Duplicates()
    {
        Harness.RunAsync("T13", "Duplicate groups by size, content and threshold", async () =>
        {
            var root = TestData.Dir("t13");
            TestData.MakeFile(@"t13\x1.bin", 5000, 7);
            TestData.MakeFile(@"t13\x2.bin", 5000, 7);  // identical to x1
            TestData.MakeFile(@"t13\y1.bin", 5000, 9);
            TestData.MakeFile(@"t13\y2.bin", 5000, 9);  // identical to y1
            TestData.MakeFile(@"t13\z.bin", 5000, 11);  // same size, unique content
            TestData.MakeFile(@"t13\small1.bin", 10, 3);
            TestData.MakeFile(@"t13\small2.bin", 10, 3); // identical, below threshold
            TestData.MakeFile(@"t13\big1.bin", 200000, 21);
            TestData.MakeFile(@"t13\big2.bin", 200000, 21); // identical
            TestData.MakeFile(@"t13\big3.bin", 600000, 23);
            TestData.MakeFile(@"t13\big4.bin", 600000, 23); // identical

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(11L, result.FileCount, "all files scanned");

            var finder = new DuplicateFinder();
            var groups = await finder.FindAsync(result.Files, 100, verifyBytes: true, checkHardLinks: false,
                CancellationToken.None);
            Harness.AssertEqual(4, groups.Count, "min=100 → four groups");
            foreach (var g in groups)
            {
                Harness.Assert(g.CopyCount == 2, $"every group has exactly 2 copies (got {g.CopyCount})");
                Harness.Assert(!g.AllHardLinked, "checkHardLinks=false → AllHardLinked false");
                Harness.AssertEqual(g.FileSize, g.RecoverableBytes, "recoverable = size × 1");
            }
            Harness.Assert(groups.Any(g => g.FileSize == 5000), "5000-byte group present");
            Harness.Assert(groups.Any(g => g.FileSize == 200000), "200000-byte group present");
            Harness.Assert(groups.Any(g => g.FileSize == 600000), "600000-byte group present");

            var big = await finder.FindAsync(result.Files, 100000, verifyBytes: true, checkHardLinks: false,
                CancellationToken.None);
            Harness.AssertEqual(2, big.Count, "min=100000 → two groups");

            var none = await finder.FindAsync(result.Files, 1_000_000, verifyBytes: true, checkHardLinks: false,
                CancellationToken.None);
            Harness.AssertEqual(0, none.Count, "min=1000000 → no groups");
        });
    }

    // ---------- T23 ----------
    private static void T23_SizeFormatter()
    {
        Harness.Run("T23", "Size formatting", () =>
        {
            Harness.AssertEqual("0 B", SizeFormatter.Format(0, SizeUnitMode.Auto, 1), "zero");
            Harness.AssertEqual("1023 B", SizeFormatter.Format(1023, SizeUnitMode.Auto, 1), "sub-KiB");
            Harness.AssertEqual("1.0 KiB", SizeFormatter.Format(1024, SizeUnitMode.Auto, 1), "1 KiB");
            Harness.AssertEqual("1.5 KiB", SizeFormatter.Format(1536, SizeUnitMode.Auto, 1), "1.5 KiB");
            Harness.AssertEqual("1.00", SizeFormatter.Format(1024 * 1024, SizeUnitMode.MiB, 2), "fixed MiB");
            Harness.AssertEqual("1.00 MiB", SizeFormatter.FormatWithUnit(1024 * 1024, SizeUnitMode.MiB, 2),
                "fixed MiB with unit");
            Harness.AssertEqual("0 B", SizeFormatter.Format(-5, SizeUnitMode.Auto, 1), "negative clamps to zero");
        });
    }

    // ---------- T24 ----------
    private static void T24_AnalysisService()
    {
        Harness.Run("T24", "AnalysisService: categorize, group-by-type, group-by-age, top files", () =>
        {
            // Categorize
            Harness.AssertEqual(FileCategory.Documents, AnalysisService.Categorize(".pdf"), ".pdf");
            Harness.AssertEqual(FileCategory.Videos, AnalysisService.Categorize(".mp4"), ".mp4");
            Harness.AssertEqual(FileCategory.Documents, AnalysisService.Categorize(".PDF"), "case-insensitive");
            Harness.AssertEqual(FileCategory.Other, AnalysisService.Categorize(".zzz"), "unknown ext");
            Harness.AssertEqual(FileCategory.Other, AnalysisService.Categorize(""), "empty ext");

            // GroupByType
            var files = new List<FileEntry>
            {
                new() { Path = @"D:\a.txt", Extension = ".txt", LogicalSize = 100, AllocatedSize = 100 },
                new() { Path = @"D:\b.txt", Extension = ".txt", LogicalSize = 300, AllocatedSize = 300 },
                new() { Path = @"D:\movie.mp4", Extension = ".mp4", LogicalSize = 500, AllocatedSize = 500 },
                new() { Path = @"D:\noext", Extension = "", LogicalSize = 50, AllocatedSize = 50 },
            };
            var rows = AnalysisService.GroupByType(files, 950);
            Harness.AssertEqual(3, rows.Count, "type row count");
            Harness.AssertEqual(".mp4", rows[0].Extension, "largest type first");
            Harness.AssertEqual(FileCategory.Videos, rows[0].Category, "mp4 category");
            Harness.AssertEqual(500L, rows[0].TotalSize, "mp4 total");
            Harness.AssertEqual(1L, rows[0].FileCount, "mp4 count");
            Harness.AssertEqual(500L, rows[0].LargestFileSize, "mp4 largest");
            Harness.Assert(rows[0].PercentOfTotal > 52.0 && rows[0].PercentOfTotal < 53.0,
                $"percent ≈ 52.6 (was {rows[0].PercentOfTotal})");
            var txtRow = rows.Find(r => r.Extension == ".txt");
            Harness.Assert(txtRow is { FileCount: 2, TotalSize: 400 }, "txt row aggregates");
            var noneRow = rows.Find(r => r.Extension == "(none)");
            Harness.Assert(noneRow is not null, "extensionless row labelled (none)");

            // GroupByAge — fixed clock, offsets chosen away from bucket boundaries.
            var now = new DateTime(2026, 12, 15, 12, 0, 0, DateTimeKind.Utc);
            var aged = new List<FileEntry>
            {
                AgeFile("recent", now.AddHours(-1)),
                AgeFile("3d", now.AddDays(-3)),
                AgeFile("10d", now.AddDays(-10)),
                AgeFile("45d", now.AddDays(-45)),
                AgeFile("120d", now.AddDays(-120)),
                AgeFile("200d", now.AddDays(-200)),
                AgeFile("400d", now.AddDays(-400)),
                AgeFile("3y", now.AddYears(-3)),
                AgeFile("default", default),
            };
            var ageRows = AnalysisService.GroupByAge(aged, 900, now);
            void ExpectBucket(string label, int count, long size)
            {
                var row = ageRows.Find(r => r.Label == label);
                Harness.Assert(row is not null, $"bucket '{label}' present");
                Harness.AssertEqual((long)count, row!.FileCount, $"'{label}' count");
                Harness.AssertEqual(size, row.TotalSize, $"'{label}' size");
            }
            // default (MinValue) is treated as "now" → last 24 hours, so 2 files there.
            ExpectBucket("Last 24 hours", 2, 200);
            ExpectBucket("1 to 7 days", 1, 100);
            ExpectBucket("7 to 30 days", 1, 100);
            ExpectBucket("30 to 90 days", 1, 100);
            ExpectBucket("90 to 180 days", 1, 100);
            ExpectBucket("180 to 365 days", 1, 100);
            ExpectBucket("1 to 2 years", 1, 100);
            ExpectBucket("Over 2 years", 1, 100);

            // TopFiles
            var top = AnalysisService.TopFiles(files, 2, 0);
            Harness.AssertEqual(2, top.Count, "top count");
            Harness.AssertEqual(500L, top[0].LogicalSize, "largest first");
            Harness.AssertEqual(300L, top[1].LogicalSize, "second largest");
            var filtered = AnalysisService.TopFiles(files, 10, 100);
            Harness.Assert(filtered.All(f => f.LogicalSize >= 100), "minSize filter inclusive");
            Harness.AssertEqual(3, filtered.Count, "minSize=100 keeps 3");
        });
    }

    private static FileEntry AgeFile(string name, DateTime lastWrite) => new()
    {
        Path = $@"D:\{name}.bin",
        Extension = ".bin",
        LogicalSize = 100,
        AllocatedSize = 100,
        LastWriteUtc = lastWrite,
    };
}