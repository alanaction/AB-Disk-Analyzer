using System.IO;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Scanning;

namespace ABDiskAnalyzer.Tests;

/// <summary>Scan-engine tests: sizes, counts, filtering, unicode, long paths,
/// access denied, junctions, sparse files, cancellation, exclusions, hidden/system.</summary>
public static partial class Tests
{
    private static ScanResult Scan(ScanOptions options)
    {
        using var engine = new ScanEngine();
        return engine.ScanAsync(options).GetAwaiter().GetResult();
    }

    public static void RunScanning()
    {
        T01_RecursiveSizes();
        T02_Counts();
        T03_EmptyDirectories();
        T04_ZeroByteFiles();
        T05_LargeFile();
        T06_UnicodePaths();
        T07_LongPaths();
        T08_AccessDenied();
        T09_Junction();
        T11_SparseFile();
        T12_Cancellation();
        T14_Exclusions();
        T15_HiddenSystem();
    }

    // ---------- T01 ----------
    private static void T01_RecursiveSizes()
    {
        Harness.Run("T01", "Recursive size aggregation", () =>
        {
            var root = TestData.Dir("t01");
            TestData.MakeFile(@"t01\a.txt", 100, 1);
            TestData.MakeFile(@"t01\sub1\b.txt", 200, 2);
            TestData.MakeFile(@"t01\sub1\sub2\c.txt", 300, 3);
            TestData.MakeFile(@"t01\sub1\sub2\sub3\d.txt", 400, 4);

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(1000L, result.TotalLogicalSize, "TotalLogicalSize");
            Harness.AssertEqual(4L, result.FileCount, "FileCount");
            Harness.Assert(result.TotalAllocatedSize >= 1000L, "TotalAllocatedSize >= logical");

            var sub1 = result.Root.FindChild("sub1");
            Harness.Assert(sub1 is not null, "sub1 node exists");
            Harness.AssertEqual(900L, sub1!.LogicalSize, "sub1 size");
            Harness.AssertEqual(3L, sub1.FileCount, "sub1 file count");

            var sub2 = sub1.FindChild("sub2");
            Harness.Assert(sub2 is not null, "sub2 node exists");
            Harness.AssertEqual(700L, sub2!.LogicalSize, "sub2 size");

            var sub3 = sub2.FindChild("sub3");
            Harness.Assert(sub3 is not null, "sub3 node exists");
            Harness.AssertEqual(400L, sub3!.LogicalSize, "sub3 size");
            Harness.AssertEqual(0L, sub3.FolderCount, "sub3 folder count");
        });
    }

    // ---------- T02 ----------
    private static void T02_Counts()
    {
        Harness.Run("T02", "File and folder counts", () =>
        {
            var root = TestData.Dir("t02");
            TestData.MakeFile(@"t02\a.txt", 10, 1);
            TestData.MakeFile(@"t02\sub1\b.txt", 10, 2);
            TestData.MakeFile(@"t02\sub1\sub2\c.txt", 10, 3);
            TestData.MakeFile(@"t02\sub1\sub2\sub3\d.txt", 10, 4);

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(4L, result.FileCount, "result.FileCount");
            Harness.AssertEqual(3L, result.FolderCount, "result.FolderCount");
            Harness.AssertEqual(3L, result.Root.FolderCount, "root.FolderCount");

            var sub1 = result.Root.FindChild("sub1")!;
            Harness.AssertEqual(2L, sub1.FolderCount, "sub1.FolderCount");
            Harness.AssertEqual(3L, sub1.FileCount, "sub1.FileCount");
            var sub2 = sub1.FindChild("sub2")!;
            Harness.AssertEqual(1L, sub2.FolderCount, "sub2.FolderCount");
            Harness.AssertEqual(2L, sub2.FileCount, "sub2.FileCount");
            var sub3 = sub2.FindChild("sub3")!;
            Harness.AssertEqual(0L, sub3.FolderCount, "sub3.FolderCount");
            Harness.AssertEqual(1L, sub3.FileCount, "sub3.FileCount");
        });
    }

    // ---------- T03 ----------
    private static void T03_EmptyDirectories()
    {
        Harness.Run("T03", "Empty directories", () =>
        {
            var root = TestData.Dir("t03");
            Directory.CreateDirectory(Path.Combine(root, "empty1"));
            Directory.CreateDirectory(Path.Combine(root, "empty2"));

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(0L, result.FileCount, "FileCount");
            Harness.AssertEqual(2L, result.FolderCount, "FolderCount");
            Harness.AssertEqual(0L, result.TotalLogicalSize, "TotalLogicalSize");
            Harness.AssertEqual(0L, result.ErrorCount, "ErrorCount");
        });
    }

    // ---------- T04 ----------
    private static void T04_ZeroByteFiles()
    {
        Harness.Run("T04", "Zero-byte files", () =>
        {
            var root = TestData.Dir("t04");
            TestData.MakeFile(@"t04\zero1.bin", 0, 1);
            TestData.MakeFile(@"t04\zero2.bin", 0, 2);
            TestData.MakeFile(@"t04\zero3.bin", 0, 3);
            TestData.MakeFile(@"t04\small.bin", 7, 4);

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(4L, result.FileCount, "FileCount");
            Harness.AssertEqual(7L, result.TotalLogicalSize, "TotalLogicalSize");
            Harness.AssertEqual(0L, result.ErrorCount, "ErrorCount");
        });
    }

    // ---------- T05 ----------
    private static void T05_LargeFile()
    {
        Harness.Run("T05", "Large file (64 MiB) size accuracy", () =>
        {
            var root = TestData.Dir("t05");
            const long big = 64L * 1024 * 1024;
            TestData.MakeFile(@"t05\big.bin", big, 42);
            TestData.MakeFile(@"t05\tiny.bin", 1, 43);

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(2L, result.FileCount, "FileCount");
            Harness.AssertEqual(big + 1, result.TotalLogicalSize, "TotalLogicalSize");
        });
    }

    // ---------- T06 ----------
    private static void T06_UnicodePaths()
    {
        Harness.Run("T06", "Unicode paths and file names", () =>
        {
            var root = TestData.Dir("t06");
            var uniDir = Path.Combine(root, "数据😀测试");
            Directory.CreateDirectory(uniDir);
            TestData.MakeFile(Path.Combine(uniDir, "报告📊.txt"), 123, 1);
            TestData.MakeFile(Path.Combine(uniDir, "Ünïcödé.txt"), 456, 2);
            TestData.MakeFile(Path.Combine(uniDir, "привет.txt"), 789, 3);

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(3L, result.FileCount, "FileCount");
            Harness.AssertEqual(123 + 456 + 789, result.TotalLogicalSize, "TotalLogicalSize");

            foreach (var (name, size) in new (string, long)[]
                     { ("报告📊.txt", 123), ("Ünïcödé.txt", 456), ("привет.txt", 789) })
            {
                var match = result.Files.Find(f => Path.GetFileName(f.Path) == name);
                Harness.Assert(match is { } e && e.LogicalSize == size,
                    $"file '{name}' found with correct size");
            }
        });
    }

    // ---------- T07 ----------
    private static void T07_LongPaths()
    {
        Harness.Run("T07", "Long paths (>260 chars)", () =>
        {
            // 16 levels of 19-char names → well past MAX_PATH.
            var deep = TestData.Root;
            for (int i = 0; i < 16; i++)
                deep = Path.Combine(deep, $"lvl{i:D2}xxxxxxxxxxxxxxx");
            Directory.CreateDirectory(@"\\?\" + deep);
            var file = Path.Combine(deep, "deep.txt");
            TestData.MakeFile(@"\\?\" + file, 42, 5);

            // Scan with the normal (non-extended) root; the engine adds \\?\ itself.
            var result = Scan(new ScanOptions { RootPaths = new[] { deep } });
            Harness.AssertEqual(1L, result.FileCount, "FileCount");
            Harness.AssertEqual(42L, result.TotalLogicalSize, "TotalLogicalSize");
            Harness.AssertEqual(0L, result.ErrorCount, "ErrorCount");
            var entry = result.Files[0];
            Harness.Assert(Path.GetFileName(entry.Path) == "deep.txt", "deep file discovered");
            Harness.Assert(entry.Path.Length > 260, $"path length > 260 (was {entry.Path.Length})");
        });
    }

    // ---------- T08 ----------
    private static void T08_AccessDenied()
    {
        Harness.Run("T08", "Access-denied directory is reported, scan continues", () =>
        {
            var root = TestData.Dir("t08");
            TestData.MakeFile(@"t08\ok\a.txt", 100, 1);
            var locked = Path.Combine(root, "locked");
            Directory.CreateDirectory(locked);
            TestData.MakeFile(Path.Combine(locked, "secret.txt"), 50, 2);

            System.Security.AccessControl.DirectorySecurity? original = null;
            try
            {
                original = Native.DenyReadForCurrentUser(locked);
                var result = Scan(new ScanOptions { RootPaths = new[] { root } });
                Harness.Assert(result.ErrorCount >= 1, $"ErrorCount >= 1 (was {result.ErrorCount})");
                Harness.Assert(result.ErrorCategories.ContainsKey("AccessDenied"),
                    "AccessDenied category recorded");
                Harness.AssertEqual(1L, result.FileCount, "only the accessible file counted");
                Harness.AssertEqual(100L, result.TotalLogicalSize, "accessible size counted");
            }
            finally
            {
                if (original is not null) Native.RestoreAccess(locked, original);
            }
        });
    }

    // ---------- T09 ----------
    private static void T09_Junction()
    {
        Harness.Run("T09", "Junction skipped by default, followed when enabled", () =>
        {
            var root = TestData.Dir("t09");
            var real = TestData.Dir(@"t09\real");
            TestData.MakeFile(@"t09\real\f1.txt", 100, 1);
            TestData.MakeFile(@"t09\real\f2.txt", 200, 2);
            var link = Path.Combine(root, "link");

            var (code, output) = Cmd.Run($"/c mklink /J \"{link}\" \"{real}\"");
            if (code != 0)
                throw new SkipTestException($"mklink /J failed (exit {code}): {output.Trim()}");
            try
            {
                var result = Scan(new ScanOptions { RootPaths = new[] { root } });
                Harness.AssertEqual(2L, result.FileCount, "default: junction contents not counted");
                Harness.AssertEqual(1L, result.FolderCount, "default: junction not counted as folder");

                var followed = Scan(new ScanOptions { RootPaths = new[] { root }, FollowReparsePoints = true });
                Harness.AssertEqual(4L, followed.FileCount, "followed: junction contents counted");
                Harness.AssertEqual(2L, followed.FolderCount, "followed: junction counted as folder");
            }
            finally
            {
                Cmd.Run($"/c rmdir \"{link}\"");
            }
        });
    }

    // ---------- T11 ----------
    private static void T11_SparseFile()
    {
        Harness.Run("T11", "Sparse file flagged and allocated size queried", () =>
        {
            var root = TestData.Dir("t11");
            const long offset = 8L * 1024 * 1024;
            Native.MakeSparseFile(Path.Combine(root, "sparse.dat"), offset, 1);

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(1L, result.FileCount, "FileCount");
            var entry = result.Files[0];
            Harness.AssertEqual(offset + 1, entry.LogicalSize, "logical size");
            Harness.Assert((entry.Attributes & 0x200) != 0, "SPARSE attribute flag present");
            Harness.Assert(entry.AllocatedSize >= 0, $"allocated size queried (was {entry.AllocatedSize})");
            Harness.Assert(entry.AllocatedSize < entry.LogicalSize,
                $"holes reduce allocation (allocated {entry.AllocatedSize} < logical {entry.LogicalSize})");
        });
    }

    // ---------- T12 ----------
    private static void T12_Cancellation()
    {
        // (a) Pre-cancelled token: deterministic — engine returns Cancelled with no files.
        Harness.Run("T12a", "Pre-cancelled token yields Cancelled result", () =>
        {
            using var engine = new ScanEngine();
            using var cts = new CancellationTokenSource();
            cts.Cancel();
            var result = engine.ScanAsync(
                new ScanOptions { RootPaths = new[] { TestData.Dir("t12a") } }, null, cts.Token)
                .GetAwaiter().GetResult();
            Harness.Assert(result.Cancelled, "result.Cancelled == true");
            Harness.AssertEqual(0L, result.FileCount, "no files counted");
            Harness.Assert(!engine.IsScanning, "engine not stuck scanning");
        });

        // (b) Mid-scan cancellation on a large tree: graceful, engine reusable.
        Harness.Run("T12b", "Mid-scan cancellation is graceful and engine reusable", () =>
        {
            var root = TestData.Dir("t12b");
            for (int d = 0; d < 400; d++)
                for (int f = 0; f < 10; f++)
                    TestData.MakeFile($@"t12b\d{d:D3}\file{f}.bin", 64, d * 10 + f);

            using var engine = new ScanEngine();
            using (var cts = new CancellationTokenSource())
            {
                cts.CancelAfter(2);
                var result = engine.ScanAsync(
                    new ScanOptions { RootPaths = new[] { root } }, null, cts.Token)
                    .GetAwaiter().GetResult();
                Harness.Assert(result is not null, "result returned without throwing");
            }
            Harness.Assert(!engine.IsScanning, "IsScanning false after cancelled scan");

            // Engine must be reusable afterwards.
            var second = engine.ScanAsync(new ScanOptions { RootPaths = new[] { root } })
                .GetAwaiter().GetResult();
            Harness.AssertEqual(4000L, second.FileCount, "reuse scan complete");
            Harness.Assert(!second.Cancelled, "reuse scan not cancelled");
        });

        // (c) Pause + Stop: terminates gracefully, engine reusable.
        Harness.Run("T12c", "Pause then Stop terminates gracefully", () =>
        {
            var root = TestData.Dir("t12c");
            for (int d = 0; d < 200; d++)
                for (int f = 0; f < 5; f++)
                    TestData.MakeFile($@"t12c\d{d:D3}\file{f}.bin", 64, d * 5 + f);

            using var engine = new ScanEngine();
            var task = engine.ScanAsync(new ScanOptions { RootPaths = new[] { root } });
            Thread.Sleep(50);
            engine.Pause();
            Thread.Sleep(50);
            engine.Stop();

            var finished = task.Wait(TimeSpan.FromSeconds(60));
            Harness.Assert(finished, "scan terminated within 60 s after Stop()");
            var result = task.Result;
            Harness.Assert(!engine.IsScanning, "IsScanning false after Stop");

            var second = engine.ScanAsync(new ScanOptions { RootPaths = new[] { root } })
                .GetAwaiter().GetResult();
            Harness.AssertEqual(1000L, second.FileCount, "reuse scan complete");
        });
    }

    // ---------- T14 ----------
    private static void T14_Exclusions()
    {
        Harness.Run("T14", "Directory and extension exclusions", () =>
        {
            var root = TestData.Dir("t14");
            TestData.MakeFile(@"t14\a.txt", 100, 1);
            TestData.MakeFile(@"t14\y.log", 500, 2);
            TestData.MakeFile(@"t14\data.tmp", 50, 3);   // extension ".tmp" — must be excluded
            TestData.MakeFile(@"t14\skipme\inner.txt", 700, 4);

            var options = new ScanOptions
            {
                RootPaths = new[] { root },
                ExcludedDirectories = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "skipme" },
                ExcludedExtensions = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { ".tmp" }
            };
            var result = Scan(options);
            Harness.AssertEqual(2L, result.FileCount, "FileCount after exclusions");
            Harness.AssertEqual(600L, result.TotalLogicalSize, "size after exclusions");
            Harness.Assert(result.Root.FindChild("skipme") is null, "excluded dir not in tree");
        });
    }

    // ---------- T15 ----------
    private static void T15_HiddenSystem()
    {
        Harness.Run("T15", "Hidden and system filtering", () =>
        {
            var root = TestData.Dir("t15");
            TestData.MakeFile(@"t15\normal.txt", 100, 1);
            var hidden = TestData.MakeFile(@"t15\hidden.txt", 200, 2);
            File.SetAttributes(hidden, FileAttributes.Hidden);
            var hiddenDir = TestData.Dir(@"t15\hiddenDir");
            File.SetAttributes(hiddenDir, FileAttributes.Hidden); // the test's counts assume it is hidden
            TestData.MakeFile(Path.Combine(hiddenDir, "inside.txt"), 300, 3);
            var sys = TestData.MakeFile(@"t15\sys.txt", 400, 4);
            var sysAttrApplied = false;
            try
            {
                File.SetAttributes(sys, FileAttributes.System);
                sysAttrApplied = (File.GetAttributes(sys) & FileAttributes.System) != 0;
            }
            catch { /* some configurations refuse the System attribute */ }

            // Hidden off, system on: normal + sys (sys counts whether or not the attribute stuck).
            var r1 = Scan(new ScanOptions { RootPaths = new[] { root }, IncludeHidden = false, IncludeSystem = true });
            Harness.AssertEqual(2L, r1.FileCount, "IncludeHidden=false → normal + sys");
            Harness.AssertEqual(500L, r1.TotalLogicalSize, "hidden-excluded size");

            // Both filters on: everything.
            var r2 = Scan(new ScanOptions { RootPaths = new[] { root }, IncludeHidden = true, IncludeSystem = true });
            Harness.AssertEqual(4L, r2.FileCount, "both filters on → all files");
            Harness.AssertEqual(1000L, r2.TotalLogicalSize, "all-files size");

            // Hidden on, system off: normal + hidden + inside; sys excluded iff the attribute stuck.
            var r3 = Scan(new ScanOptions { RootPaths = new[] { root }, IncludeHidden = true, IncludeSystem = false });
            Harness.AssertEqual(sysAttrApplied ? 3L : 4L, r3.FileCount, "system-filtered count");
        });
    }
}