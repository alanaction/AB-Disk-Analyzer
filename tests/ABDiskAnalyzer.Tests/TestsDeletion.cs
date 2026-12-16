using System.IO;
using System.Runtime.InteropServices;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;
using ABDiskAnalyzer.Services.Deletion;

namespace ABDiskAnalyzer.Tests;

/// <summary>
/// v1.1.0 file-deletion tests (spec §10). Every fixture lives under the dedicated
/// TestData\ directory beside the test executable — deletion is never exercised
/// against personal, production or system files, and never against network shares.
/// </summary>
public static partial class Tests
{
    public static void RunDeletion()
    {
        T25_ReadOnlyModeBlock();
        T26_PermanentDeletion();
        T27_RecycleBinDeletion();
        T28_MixedBatchSafety();
        T29_Cancellation();
        T30_InRequestDedup();
        T31_NetworkClassification();
        T32_ScanResultUpdater();
        T33_FolderDeletion();
        T34_FolderScanResultUpdater();
    }

    /// <summary>Builds the FileEntry shape for a directory target (folder deletion, authorized 2026-12-16).</summary>
    private static FileEntry DirEntryFor(string path)
    {
        var di = new DirectoryInfo(path);
        return new FileEntry
        {
            Path = path,
            Extension = "",
            LogicalSize = 0,
            AllocatedSize = 0,
            LastWriteUtc = di.LastWriteTimeUtc,
            CreatedUtc = di.CreationTimeUtc,
            LastAccessUtc = di.LastAccessTimeUtc,
            Attributes = (uint)di.Attributes
        };
    }

    /// <summary>Runs <paramref name="body"/> with Read-Only Mode forced off, then restores it.</summary>
    private static void WithDeletionEnabled(Action body)
    {
        var original = AppServices.Settings.Current.ReadOnlyMode;
        AppServices.Settings.Current.ReadOnlyMode = false;
        try { body(); }
        finally { AppServices.Settings.Current.ReadOnlyMode = original; }
    }

    private static FileEntry EntryFor(string path)
    {
        var fi = new FileInfo(path);
        return new FileEntry
        {
            Path = path,
            Extension = fi.Extension.ToLowerInvariant(),
            LogicalSize = fi.Length,
            AllocatedSize = fi.Length,
            LastWriteUtc = fi.LastWriteTimeUtc,
            CreatedUtc = fi.CreationTimeUtc,
            LastAccessUtc = fi.LastAccessTimeUtc,
            Attributes = (uint)fi.Attributes
        };
    }

    /// <summary>
    /// Third-party antivirus/filter drivers can hold a freshly created file open for a few
    /// milliseconds (real-time scan on close). Deletion tests must not race that window, so
    /// each fixture expected to be deletable is stabilised first: we poll until the file can
    /// be opened exclusively (FileShare.None), which proves no foreign handle is held.
    /// </summary>
    private static void WaitForExclusiveAccess(string path, int timeoutMs = 10000)
    {
        var watch = System.Diagnostics.Stopwatch.StartNew();
        while (watch.ElapsedMilliseconds < timeoutMs)
        {
            try
            {
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.None);
                return; // no foreign handle: the file is stable
            }
            catch (IOException)
            {
                Thread.Sleep(5);
            }
        }
        throw new TimeoutException($"File never became exclusively openable within {timeoutMs} ms: {path}");
    }

    // ---------- T25 ----------
    private static void T25_ReadOnlyModeBlock()
    {
        Harness.Run("T25", "Read-Only Mode blocks deletion at the service layer", () =>
        {
            var path = TestData.MakeFile(@"t25\keep.txt", 1234, 42);
            var original = AppServices.Settings.Current.ReadOnlyMode;
            try
            {
                AppServices.Settings.Current.ReadOnlyMode = true;
                var service = new FileDeletionService();
                Harness.Assert(!service.IsDeletionEnabled, "IsDeletionEnabled is false while Read-Only Mode is on");

                bool threw = false;
                try
                {
                    service.Execute(new[] { EntryFor(path) }, DeletionDisposition.Permanent, null, CancellationToken.None);
                }
                catch (ReadOnlyModeException)
                {
                    threw = true;
                }
                Harness.Assert(threw, "Execute throws ReadOnlyModeException while Read-Only Mode is on");
                Harness.Assert(File.Exists(path), "file survives the blocked attempt");
            }
            finally
            {
                AppServices.Settings.Current.ReadOnlyMode = original;
            }
        });
    }

    // ---------- T26 ----------
    private static void T26_PermanentDeletion()
    {
        Harness.Run("T26", "Permanent deletion of single and multiple files", () =>
        {
            WithDeletionEnabled(() =>
            {
                var service = new FileDeletionService();

                // Single file.
                var single = TestData.MakeFile(@"t26\single.txt", 2048, 1);
                WaitForExclusiveAccess(single);
                var report = service.Execute(new[] { EntryFor(single) }, DeletionDisposition.Permanent, null, CancellationToken.None);
                Harness.AssertEqual(1, report.Items.Count, "one result item");
                Harness.AssertEqual(DeletionStatus.Deleted, report.Items[0].Status, "single file permanently deleted");
                Harness.Assert(!File.Exists(single), "single file is gone");
                Harness.AssertEqual(2048L, report.RemovedLogicalSize, "removed logical size for single file");

                // Multiple files in one batch.
                var a = TestData.MakeFile(@"t26\multi\a.bin", 1000, 2);
                var b = TestData.MakeFile(@"t26\multi\b.bin", 2000, 3);
                var c = TestData.MakeFile(@"t26\multi\c.bin", 3000, 4);
                WaitForExclusiveAccess(a); WaitForExclusiveAccess(b); WaitForExclusiveAccess(c);
                report = service.Execute(
                    new[] { EntryFor(a), EntryFor(b), EntryFor(c) },
                    DeletionDisposition.Permanent, null, CancellationToken.None);
                Harness.AssertEqual(3, report.Items.Count, "three result items");
                Harness.AssertEqual(3, report.DeletedCount, "all three permanently deleted");
                Harness.AssertEqual(6000L, report.RemovedLogicalSize, "removed logical size for batch");
                Harness.Assert(!File.Exists(a) && !File.Exists(b) && !File.Exists(c), "all three files are gone");
                Harness.AssertEqual(0, report.FailedCount, "no failures expected");
                Harness.AssertEqual(0, report.SkippedCount, "no skips expected");
            });
        });
    }

    // ---------- T27 ----------
    private static void T27_RecycleBinDeletion()
    {
        Harness.Run("T27", "Recycle Bin deletion moves files to the Recycle Bin", () =>
        {
            WithDeletionEnabled(() =>
            {
                var path = TestData.MakeFile(@"t27\recycle-me.txt", 512, 7);
                WaitForExclusiveAccess(path);
                var root = Path.GetPathRoot(path)!; // e.g. "E:\"

                long before = QueryRecycleBinItemCount(root);
                var service = new FileDeletionService();
                var report = service.Execute(new[] { EntryFor(path) }, DeletionDisposition.RecycleBin, null, CancellationToken.None);

                Harness.AssertEqual(1, report.RecycledCount, "file reported as recycled");
                Harness.Assert(!File.Exists(path), "file is gone from its original location");
                Harness.AssertEqual(0, report.FailedCount, "no failures");

                long after = QueryRecycleBinItemCount(root);
                Harness.Assert(after > before,
                    $"Recycle Bin item count increased ({before} → {after}) — the file really was recycled");
            });
        });
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SHQUERYRBINFO
    {
        public int cbSize;
        [MarshalAs(UnmanagedType.I8)] public long i64NumItems;
        [MarshalAs(UnmanagedType.I8)] public long i64Size;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern int SHQueryRecycleBinW(string? pszRootPath, ref SHQUERYRBINFO pShqueryRBInfo);

    private static long QueryRecycleBinItemCount(string rootPath)
    {
        var info = new SHQUERYRBINFO { cbSize = Marshal.SizeOf<SHQUERYRBINFO>() };
        int hr = SHQueryRecycleBinW(rootPath, ref info);
        if (hr != 0) return -1;
        return info.i64NumItems;
    }

    // ---------- T28 ----------
    private static void T28_MixedBatchSafety()
    {
        Harness.Run("T28", "Mixed batch: stale, folder, changed, locked and read-only files", () =>
        {
            WithDeletionEnabled(() =>
            {
                var service = new FileDeletionService();

                // 1. Normal file — must be deleted.
                var good = TestData.MakeFile(@"t28\good.txt", 100, 11);
                WaitForExclusiveAccess(good);
                // 2. Stale selection — path no longer exists on disk.
                var missing = Path.Combine(TestData.Dir(@"t28"), "missing.txt");
                var missingEntry = new FileEntry { Path = missing, LogicalSize = 50, LastWriteUtc = DateTime.UtcNow };
                // 3. Folder path — folder deletion is authorized (2026-12-16):
                //    under Permanent it is removed recursively, contents included.
                var dir = TestData.Dir(@"t28\subdir");
                TestData.MakeFile(@"t28\subdir\inner.txt", 10, 12);
                var dirEntry = new FileEntry { Path = dir, LogicalSize = 0, LastWriteUtc = DateTime.UtcNow };
                // 4. Changed since the scan — mtime moved far forward.
                var changed = TestData.MakeFile(@"t28\changed.txt", 200, 13);
                var changedEntry = EntryFor(changed);
                File.SetLastWriteTimeUtc(changed, DateTime.UtcNow.AddHours(1));
                // 5. Locked file — opened exclusively by this process.
                var locked = TestData.MakeFile(@"t28\locked.txt", 300, 14);
                using (var fs = new FileStream(locked, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
                {
                    // 6. Read-only file — permanent deletion must fail gracefully and
                    //    the attribute must NOT be cleared by the application.
                    var readOnly = TestData.MakeFile(@"t28\readonly.txt", 400, 15);
                    File.SetAttributes(readOnly, FileAttributes.ReadOnly);

                    var report = service.Execute(
                        new[]
                        {
                            EntryFor(good), missingEntry, dirEntry, changedEntry,
                            EntryFor(locked), EntryFor(readOnly)
                        },
                        DeletionDisposition.Permanent, null, CancellationToken.None);

                    Harness.AssertEqual(6, report.Items.Count, "one result per requested file");

                    var byPath = report.Items.ToDictionary(i => i.Path, StringComparer.OrdinalIgnoreCase);
                    Harness.AssertEqual(DeletionStatus.Deleted, byPath[good].Status, "normal file deleted");
                    Harness.AssertEqual(DeletionStatus.Skipped, byPath[missing].Status, "missing file skipped");
                    Harness.AssertContains(byPath[missing].Detail, "stale", "missing-file detail mentions staleness");
                    Harness.AssertEqual(DeletionStatus.Deleted, byPath[dir].Status, "folder deleted under Permanent");
                    Harness.Assert(byPath[dir].IsDirectory, "folder result is flagged as a directory");
                    Harness.Assert(!Directory.Exists(dir), "the directory itself was deleted");
                    Harness.Assert(!File.Exists(Path.Combine(dir, "inner.txt")), "directory contents removed with it");
                    Harness.AssertEqual(DeletionStatus.Skipped, byPath[changed].Status, "changed file skipped");
                    Harness.AssertContains(byPath[changed].Detail, "changed", "changed-file detail explains why");
                    Harness.AssertEqual(DeletionStatus.Failed, byPath[locked].Status, "locked file reported as failed");
                    Harness.Assert(File.Exists(locked), "locked file still exists");
                    Harness.AssertEqual(DeletionStatus.Failed, byPath[readOnly].Status, "read-only file reported as failed");
                    Harness.Assert(File.Exists(readOnly), "read-only file still exists");
                    Harness.Assert((File.GetAttributes(readOnly) & FileAttributes.ReadOnly) != 0,
                        "read-only attribute was not cleared");

                    Harness.AssertEqual(2, report.DeletedCount, "two successful deletions (file + folder)");
                    Harness.AssertEqual(2, report.SkippedCount, "two skips (missing, changed)");
                    Harness.AssertEqual(2, report.FailedCount, "two failures (locked, read-only)");
                    Harness.AssertEqual(100L, report.RemovedLogicalSize, "only the good file's size was removed");
                }

                // Cleanup: the locked file is now closed; clear the read-only attribute so
                // TestData.Wipe can remove it.
                var readOnlyPath = Path.Combine(TestData.Root, @"t28\readonly.txt");
                if (File.Exists(readOnlyPath)) File.SetAttributes(readOnlyPath, FileAttributes.Normal);
            });
        });
    }

    // ---------- T29 ----------
    private static void T29_Cancellation()
    {
        Harness.Run("T29", "Cancellation stops the batch and marks the remainder as skipped", () =>
        {
            WithDeletionEnabled(() =>
            {
                var service = new FileDeletionService();
                var files = new List<FileEntry>();
                for (int i = 0; i < 5; i++)
                    files.Add(EntryFor(TestData.MakeFile($@"t29\f{i}.bin", 64, 100 + i)));

                // Stabilise the fixtures against transient AV locks before the run.
                foreach (var f in files) WaitForExclusiveAccess(f.Path);

                // Pre-cancelled token: nothing is processed.
                using var preCts = new CancellationTokenSource();
                preCts.Cancel();
                var report = service.Execute(files, DeletionDisposition.Permanent, null, preCts.Token);
                Harness.Assert(report.Cancelled, "report is marked cancelled");
                Harness.AssertEqual(5, report.SkippedCount, "all five files skipped");
                Harness.AssertEqual(0, report.DeletedCount, "nothing deleted");
                foreach (var f in files)
                    Harness.Assert(File.Exists(f.Path), "file survives pre-cancelled operation");

                // Cancel from the progress callback after the first file completes.
                using var midCts = new CancellationTokenSource();
                var progress = new Progress<DeletionProgressUpdate>(); // not synchronised here; simple counter below
                int seen = 0;
                var syncProgress = new InlineProgress(u =>
                {
                    seen++;
                    if (seen == 1) midCts.Cancel();
                });
                report = service.Execute(files, DeletionDisposition.Permanent, syncProgress, midCts.Token);
                Harness.Assert(report.Cancelled, "report is marked cancelled (mid-batch)");
                Harness.AssertEqual(1, report.DeletedCount, "first file was deleted before cancellation");
                Harness.AssertEqual(4, report.SkippedCount, "remaining four files skipped");
            });
        });
    }

    /// <summary>Minimal IProgress implementation that invokes the callback on the caller's thread.</summary>
    private sealed class InlineProgress : IProgress<DeletionProgressUpdate>
    {
        private readonly Action<DeletionProgressUpdate> _report;
        public InlineProgress(Action<DeletionProgressUpdate> report) => _report = report;
        public void Report(DeletionProgressUpdate value) => _report(value);
    }

    // ---------- T30 ----------
    private static void T30_InRequestDedup()
    {
        Harness.Run("T30", "Duplicate paths within one request are de-duplicated", () =>
        {
            WithDeletionEnabled(() =>
            {
                var service = new FileDeletionService();
                var a = TestData.MakeFile(@"t30\a.txt", 100, 21);
                var b = TestData.MakeFile(@"t30\b.txt", 100, 22);
                WaitForExclusiveAccess(a); WaitForExclusiveAccess(b);

                // Same file requested twice (different casing — Windows paths are case-insensitive).
                var report = service.Execute(
                    new[] { EntryFor(a), EntryFor(a), EntryFor(b), EntryFor(a.ToUpperInvariant()) },
                    DeletionDisposition.Permanent, null, CancellationToken.None);

                Harness.AssertEqual(2, report.Items.Count, "duplicate request collapsed to one item per file");
                Harness.AssertEqual(2, report.DeletedCount, "both distinct files deleted");
                Harness.Assert(!File.Exists(a) && !File.Exists(b), "files are gone");
            });
        });
    }

    // ---------- T31 ----------
    private static void T31_NetworkClassification()
    {
        Harness.Run("T31", "Network (UNC / mapped drive) path classification", () =>
        {
            Harness.Assert(FileDeletionService.IsNetworkPath(@"\\fileserver\share\data.bin"), "UNC path is network");
            Harness.Assert(FileDeletionService.IsNetworkPath(@"\\?\UNC\server\share\a.txt"), "extended UNC path is network");
            Harness.Assert(!FileDeletionService.IsNetworkPath(TestData.MakeFile(@"t31\local.txt", 10, 31)), "local path is not network");
            Harness.Assert(!FileDeletionService.IsNetworkPath(""), "empty path is not network");
            Harness.Assert(!FileDeletionService.IsNetworkPath("relative\\path.txt"), "relative path is not network");
        });
    }

    // ---------- T32 ----------
    private static void T32_ScanResultUpdater()
    {
        Harness.Run("T32", "Scan-result aggregation is updated in place after removal", () =>
        {
            var root = TestData.Dir("t32");
            TestData.MakeFile(@"t32\one.txt", 1000, 41);
            TestData.MakeFile(@"t32\two.txt", 2000, 42);
            TestData.MakeFile(@"t32\sub\three.txt", 3000, 43);

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(3, result.Files.Count, "scan collected three files");
            long totalBefore = result.TotalLogicalSize;
            long rootBefore = result.Root.LogicalSize;
            long fileCountBefore = result.Root.FileCount;

            // Remove one top-level file and one nested file, as the deletion service would.
            var one = result.Files.First(f => Path.GetFileName(f.Path) == "one.txt");
            var three = result.Files.First(f => Path.GetFileName(f.Path) == "three.txt");
            var successes = new List<DeletionItemResult>
            {
                new() { Path = one.Path, LogicalSize = one.LogicalSize, AllocatedSize = one.AllocatedSize, Status = DeletionStatus.Deleted },
                new() { Path = three.Path, LogicalSize = three.LogicalSize, AllocatedSize = three.AllocatedSize, Status = DeletionStatus.Deleted },
            };

            ScanResultUpdater.ApplyRemovedFiles(result, successes);

            Harness.AssertEqual(1, result.Files.Count, "removed files dropped from the flat list");
            Harness.Assert(!result.Files.Any(f => f.Path == one.Path || f.Path == three.Path), "removed paths absent");
            Harness.AssertEqual(totalBefore - 4000, result.TotalLogicalSize, "total logical size decreased by 4000");
            Harness.AssertEqual(rootBefore - 4000, result.Root.LogicalSize, "root node size decreased by 4000");
            Harness.AssertEqual(fileCountBefore - 2, result.Root.FileCount, "root file count decreased by two");

            // The nested folder's node must have shrunk too (parent chain walk).
            var subNode = ScanResultUpdater.FindNodeForPath(result.Root, Path.Combine(root, "sub"));
            Harness.Assert(subNode is not null, "nested folder node found");
            Harness.AssertEqual(0, subNode!.LogicalSize, "sub folder now empty");
            Harness.AssertEqual(0, subNode.FileCount, "sub folder file count zero");

            // Idempotence: applying an empty success list changes nothing.
            long totalAfter = result.TotalLogicalSize;
            ScanResultUpdater.ApplyRemovedFiles(result, Array.Empty<DeletionItemResult>());
            Harness.AssertEqual(totalAfter, result.TotalLogicalSize, "empty update is a no-op");
        });
    }

    // ---------- T33a ----------
    private static void T33_FolderDeletion()
    {
        Harness.Run("T33a", "Folder deletion: permanent, recycle bin, root/junction refusal, stale identity", () =>
        {
            WithDeletionEnabled(() =>
            {
                var service = new FileDeletionService();

                // 1. Permanent recursive folder deletion (contents included).
                var perm = TestData.Dir(@"t33\perm");
                TestData.MakeFile(@"t33\perm\a.txt", 100, 61);
                TestData.MakeFile(@"t33\perm\inner\b.txt", 200, 62);
                var permEntry = DirEntryFor(perm);
                permEntry.LogicalSize = 300; // subtree total, as the UI would pass it
                var report = service.Execute(new[] { permEntry }, DeletionDisposition.Permanent, null, CancellationToken.None);
                Harness.AssertEqual(1, report.DeletedCount, "folder permanently deleted");
                Harness.Assert(report.Items[0].IsDirectory, "result flagged as a directory");
                Harness.Assert(!Directory.Exists(perm), "folder and all of its contents are gone");

                // 2. Recycle Bin folder deletion.
                var rec = TestData.Dir(@"t33\recfolder");
                TestData.MakeFile(@"t33\recfolder\c.txt", 50, 63);
                var recEntry = DirEntryFor(rec);
                var driveRoot = Path.GetPathRoot(rec)!;
                long before = QueryRecycleBinItemCount(driveRoot);
                report = service.Execute(new[] { recEntry }, DeletionDisposition.RecycleBin, null, CancellationToken.None);
                Harness.AssertEqual(1, report.RecycledCount, "folder reported as recycled");
                Harness.Assert(report.Items[0].IsDirectory, "recycled folder flagged as a directory");
                Harness.Assert(!Directory.Exists(rec), "folder is gone from its original location");
                long after = QueryRecycleBinItemCount(driveRoot);
                Harness.Assert(after > before,
                    $"Recycle Bin item count increased ({before} → {after}) — the folder really was recycled");

                // 3. Drive root refusal — the service never wipes an entire volume.
                var rootPath = Path.GetPathRoot(TestData.Root)!;
                report = service.Execute(new[] { DirEntryFor(rootPath) }, DeletionDisposition.Permanent, null, CancellationToken.None);
                Harness.AssertEqual(1, report.SkippedCount, "drive root skipped");
                Harness.AssertContains(report.Items[0].Detail, "root", "skip detail explains the drive/share-root refusal");
                Harness.Assert(Directory.Exists(rootPath), "drive root still exists");

                // 4. Junction (reparse point) refusal — deleting through one could
                //    destroy data outside the scanned tree.
                var target = TestData.Dir(@"t33\jtarget");
                TestData.MakeFile(@"t33\jtarget\keep.txt", 77, 64);
                var junction = Path.Combine(TestData.Root, @"t33\junction");
                int rc = RunCmd($"/c mklink /J \"{junction}\" \"{target}\"");
                Harness.AssertEqual(0, rc, "junction fixture created (mklink /J needs no admin)");
                try
                {
                    report = service.Execute(new[] { DirEntryFor(junction) }, DeletionDisposition.Permanent, null, CancellationToken.None);
                    Harness.AssertEqual(1, report.SkippedCount, "junction skipped");
                    Harness.AssertContains(report.Items[0].Detail, "reparse point", "skip detail explains the reparse-point refusal");
                    Harness.Assert(File.Exists(Path.Combine(target, "keep.txt")), "junction target contents untouched");
                }
                finally
                {
                    RunCmd($"/c rmdir \"{junction}\"");
                }

                // 5. Stale folder identity (creation time far from the scan) is refused.
                var stale = TestData.Dir(@"t33\stale");
                var staleEntry = DirEntryFor(stale);
                staleEntry.CreatedUtc = DateTime.UtcNow.AddHours(-1);
                report = service.Execute(new[] { staleEntry }, DeletionDisposition.Permanent, null, CancellationToken.None);
                Harness.AssertEqual(1, report.SkippedCount, "stale folder skipped");
                Harness.AssertContains(report.Items[0].Detail, "stale", "skip detail explains staleness");
                Harness.Assert(Directory.Exists(stale), "stale folder survives");
            });
        });
    }

    /// <summary>Runs cmd.exe with the given arguments and returns its exit code (test fixture setup only).</summary>
    private static int RunCmd(string arguments)
    {
        var psi = new System.Diagnostics.ProcessStartInfo
        {
            FileName = "cmd.exe",
            Arguments = arguments,
            UseShellExecute = false,
            CreateNoWindow = true
        };
        using var p = System.Diagnostics.Process.Start(psi);
        p!.WaitForExit();
        return p.ExitCode;
    }

    // ---------- T34 ----------
    private static void T34_FolderScanResultUpdater()
    {
        Harness.Run("T34", "Scan-result updater: folder removal detaches nodes, fixes aggregates, collapses nested selections", () =>
        {
            var root = TestData.Dir("t34");
            TestData.MakeFile(@"t34\top.txt", 1000, 71);
            TestData.MakeFile(@"t34\sub\a.txt", 2000, 72);
            TestData.MakeFile(@"t34\sub\nested\b.txt", 3000, 73);
            TestData.MakeFile(@"t34\other\c.txt", 4000, 74);

            var result = Scan(new ScanOptions { RootPaths = new[] { root } });
            Harness.AssertEqual(4, result.Files.Count, "scan collected four files");
            long filesBefore = result.FileCount;
            long foldersBefore = result.FolderCount;
            long logicalBefore = result.TotalLogicalSize;
            long rootLogicalBefore = result.Root.LogicalSize;

            var subPath = Path.Combine(root, "sub");
            var nestedPath = Path.Combine(subPath, "nested");
            var subNode = ScanResultUpdater.FindNodeForPath(result.Root, subPath);
            Harness.Assert(subNode is not null, "sub node found before removal");
            long subLogical = subNode!.LogicalSize;    // a.txt + nested/b.txt = 5000
            long subFolders = subNode.FolderCount + 1; // sub itself + nested = 2

            var successes = new List<DeletionItemResult>
            {
                new() { Path = subPath, LogicalSize = subLogical, AllocatedSize = subLogical, Status = DeletionStatus.Deleted, IsDirectory = true },
                new() { Path = nestedPath, LogicalSize = 3000, AllocatedSize = 3000, Status = DeletionStatus.Deleted, IsDirectory = true }, // must collapse into sub
                new() { Path = Path.Combine(root, "top.txt"), LogicalSize = 1000, AllocatedSize = 1000, Status = DeletionStatus.Deleted },
            };

            var summary = ScanResultUpdater.ApplyRemovedFiles(result, successes);

            Harness.AssertEqual(subFolders, summary.FoldersRemoved, "folder removal counts sub + nested exactly once");
            Harness.AssertEqual(foldersBefore - subFolders, result.FolderCount, "result folder count decreased by two");
            Harness.AssertEqual(3, summary.FilesRemoved, "three files removed from the flat list (a, b, top)");
            Harness.AssertEqual(filesBefore - 3, result.FileCount, "result file count decreased by three");
            Harness.AssertEqual(logicalBefore - subLogical - 1000, result.TotalLogicalSize, "total logical size decreased");
            Harness.AssertEqual(rootLogicalBefore - subLogical - 1000, result.Root.LogicalSize, "root node size decreased");
            Harness.Assert(!result.Files.Any(f => f.Path.StartsWith(subPath + "\\", StringComparison.OrdinalIgnoreCase)),
                "no file under the deleted folder remains in the flat list");
            Harness.Assert(result.Files.Any(f => f.Path == Path.Combine(root, @"other\c.txt")), "unrelated file remains");
            Harness.Assert(ScanResultUpdater.FindNodeForPath(result.Root, subPath) is null, "sub node detached from the tree");
            Harness.Assert(ScanResultUpdater.FindNodeForPath(result.Root, nestedPath) is null, "nested node detached from the tree");
            Harness.Assert(ScanResultUpdater.FindNodeForPath(result.Root, Path.Combine(root, "other")) is not null, "sibling folder untouched");

            // Scan-root guard: a folder success for the scanned root itself must change nothing.
            TestData.MakeFile(@"t34b\keep.txt", 10, 75);
            var result2 = Scan(new ScanOptions { RootPaths = new[] { TestData.Dir("t34b") } });
            long total2 = result2.TotalLogicalSize;
            long files2 = result2.FileCount;
            long folders2 = result2.FolderCount;
            var summary2 = ScanResultUpdater.ApplyRemovedFiles(result2, new[]
            {
                new DeletionItemResult { Path = TestData.Dir("t34b"), LogicalSize = 10, Status = DeletionStatus.Deleted, IsDirectory = true }
            });
            Harness.AssertEqual(0, summary2.FoldersRemoved, "scan-root folder removal is refused by the updater");
            Harness.AssertEqual(0, summary2.FilesRemoved, "scan-root folder removal drops no files");
            Harness.AssertEqual(total2, result2.TotalLogicalSize, "scan-root attempt changed nothing");
            Harness.AssertEqual(files2, result2.FileCount, "scan-root attempt changed no file count");
            Harness.AssertEqual(folders2, result2.FolderCount, "scan-root attempt changed no folder count");
        });
    }
}