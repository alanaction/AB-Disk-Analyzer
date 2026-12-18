using System.Collections.Concurrent;
using System.IO;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.Services.Scanning;

/// <summary>
/// High-performance directory scanning engine.
///
/// Design:
///  - Native FindFirstFileW/FindNextFileW enumeration (Unicode, long-path via \\?\ prefix).
///  - Bounded parallelism: a work queue of directories consumed by a configurable number
///    of worker tasks. Local disk uses MaxParallelism; UNC roots use NetworkParallelism.
///  - Aggregation: each enumerated directory pushes its totals into its parent DirectoryNode
///    using Interlocked operations, so the tree builds bottom-up as scanning proceeds.
///  - Cancellation is cooperative (checked every 256 entries); pause uses a gate event.
///  - Errors are counted by category and sampled (capped) — a scan never aborts on error.
///  - No file handles are opened for size calculation except GetCompressedFileSizeW for
///    files flagged Compressed/Sparse/Reparse/Offline (never hydrates cloud files).
/// </summary>
public sealed class ScanEngine : IDisposable
{
    private const int MaxStoredErrors = 10_000;
    private const int CancellationCheckInterval = 256;

    private CancellationTokenSource? _cts;
    private ManualResetEventSlim _gate = new(true);
    private readonly object _gateLock = new();

    // Progress counters (Interlocked)
    private long _filesFound, _foldersFound, _bytesScanned, _bytesAllocated, _errors;
    private long _lastReportTicks;
    private string _currentPath = "";
    private volatile string _statusText = "Idle";

    public bool IsScanning { get; private set; }
    public event Action<ScanProgress>? ProgressRaised;

    /// <summary>Runs a scan. Returns when complete, cancelled, or stopped.</summary>
    public async Task<ScanResult> ScanAsync(ScanOptions options, IProgress<ScanProgress>? progress = null,
                                            CancellationToken externalToken = default)
    {
        if (IsScanning) throw new InvalidOperationException("A scan is already running.");
        IsScanning = true;

        var result = new ScanResult { RootPath = options.RootPaths.Length > 0 ? options.RootPaths[0] : "" };
        var nodeByPath = new ConcurrentDictionary<string, DirectoryNode>(StringComparer.OrdinalIgnoreCase);
        var pending = new ConcurrentQueue<string>();
        var visitedRoots = new ConcurrentDictionary<string, byte>(StringComparer.OrdinalIgnoreCase);

        using var linked = CancellationTokenSource.CreateLinkedTokenSource(externalToken);
        _cts = linked;
        _gate = new ManualResetEventSlim(true);
        ResetCounters();
        _statusText = "Scanning";

        // Seed root nodes
        foreach (var root in options.RootPaths)
        {
            var normalized = NormalizeRoot(root);
            if (normalized.Length == 0) continue;
            var rootNode = new DirectoryNode(GetLeafName(normalized), normalized, null, true);
            rootNode.Enumerated = true;
            // Root directories never pass through the find-data path that stamps child
            // nodes' CreatedUtc, so query the root's actual creation timestamp once per
            // scan root (spec §11). Failure leaves DateTime.MinValue, which the UI
            // presents as an em dash — never as a real date.
            rootNode.CreatedUtc = TryGetDirectoryCreatedUtc(normalized);
            result.Root = result.Root.Path.Length == 0 ? rootNode : result.Root;
            nodeByPath[normalized] = rootNode;
            pending.Enqueue(normalized);
            visitedRoots[normalized] = 0;
        }

        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        var errorsLock = new object();
        var filesLock = new object();

        try
        {
            // NOTE: work is pulled from `pending` by explicit worker tasks using TryDequeue.
            // Do NOT use Parallel.ForEach(pending, ...): Parallel.ForEach consumes the
            // ConcurrentQueue's enumerator, which terminates permanently once it observes an
            // empty tail — silently dropping every directory the loop body itself enqueues
            // (this dropped all first-level child directories of every scan root).
            int workerCount = Math.Max(1, options.MaxParallelism);
            int inFlight = 0;
            var workers = new Task[workerCount];
            for (int w = 0; w < workerCount; w++)
            {
                workers[w] = Task.Run(() =>
                {
                    try
                    {
                        while (true)
                        {
                            linked.Token.ThrowIfCancellationRequested();
                            if (!pending.TryDequeue(out string? directory))
                            {
                                if (Volatile.Read(ref inFlight) == 0) break; // all work done
                                Thread.SpinWait(64);
                                continue;
                            }

                            Interlocked.Increment(ref inFlight);
                            try
                            {
                                ScanDirectory(directory, options, result, nodeByPath, pending,
                                    errorsLock, filesLock, visitedRoots);
                            }
                            finally
                            {
                                Interlocked.Decrement(ref inFlight);
                            }
                            ReportProgress(progress, result, stopwatch);
                        }
                    }
                    catch (OperationCanceledException)
                    {
                        // Cooperative cancellation: this worker exits cleanly; the scan
                        // result is marked cancelled once all workers have finished.
                    }
                });
            }
            Task.WaitAll(workers);
            if (linked.Token.IsCancellationRequested)
            {
                result.Cancelled = true;
                _statusText = "Cancelled";
            }
        }
        catch (OperationCanceledException)
        {
            result.Cancelled = true;
            _statusText = "Cancelled";
        }
        catch (Exception ex)
        {
            AppLogger.Error("Scan failed fatally", ex);
            _statusText = "Failed";
            throw;
        }
        finally
        {
            IsScanning = false;
            _gate.Dispose();
            _cts = null;
            MarkRootsIncomplete(result, nodeByPath);
        }

        result.EndedUtc = DateTime.UtcNow;
        result.StartedUtc = result.EndedUtc - stopwatch.Elapsed;
        result.FileCount = Interlocked.Read(ref _filesFound);
        result.FolderCount = Interlocked.Read(ref _foldersFound);
        result.TotalLogicalSize = Interlocked.Read(ref _bytesScanned);
        result.TotalAllocatedSize = Interlocked.Read(ref _bytesAllocated);
        result.ErrorCount = Interlocked.Read(ref _errors);
        ReportProgress(progress, result, stopwatch, force: true);
        _statusText = result.Cancelled ? "Cancelled" : "Completed";
        return result;
    }

    public void Pause()
    {
        lock (_gateLock) { if (IsScanning) _gate.Reset(); }
        _statusText = "Paused";
    }

    public void Resume()
    {
        lock (_gateLock) { if (IsScanning) _gate.Set(); }
        _statusText = "Scanning";
    }

    public void Stop()
    {
        try { _cts?.Cancel(); } catch { /* disposed */ }
    }

    private void ResetCounters()
    {
        Interlocked.Exchange(ref _filesFound, 0);
        Interlocked.Exchange(ref _foldersFound, 0);
        Interlocked.Exchange(ref _bytesScanned, 0);
        Interlocked.Exchange(ref _bytesAllocated, 0);
        Interlocked.Exchange(ref _errors, 0);
    }

    private static string NormalizeRoot(string path)
    {
        if (string.IsNullOrWhiteSpace(path)) return "";
        path = path.Trim();
        // Collapse duplicate trailing separators but keep drive roots ("C:\") intact.
        if (path.Length > 3 && path.EndsWith(@"\\") && !path.EndsWith(@":\\"))
            path = path.TrimEnd('\\');
        return path;
    }

    private static string GetLeafName(string path)
    {
        var trimmed = path.TrimEnd('\\', '/');
        var idx = trimmed.LastIndexOfAny(new[] { '\\', '/' });
        return idx >= 0 && idx < trimmed.Length - 1 ? trimmed.Substring(idx + 1) : trimmed;
    }

    /// <summary>
    /// Best-effort actual creation timestamp for a scan root (spec §11). Returns
    /// DateTime.MinValue when the metadata is inaccessible (permissions, offline
    /// network locations, reparse targets) — the UI then shows an em dash instead
    /// of a bogus 0001-01-01 date. Never throws: a scan must not abort on one failure.
    /// </summary>
    private static DateTime TryGetDirectoryCreatedUtc(string path)
    {
        try { return Directory.GetCreationTimeUtc(path); }
        catch (Exception) { return default; }
    }

    /// <summary>Builds the \\?\ extended path used for enumeration (handles UNC).</summary>
    private static string ToExtendedPath(string path)
    {
        if (path.StartsWith(@"\\", StringComparison.Ordinal))
            return @"\\?\UNC\" + path.TrimStart('\\');
        return @"\\?\" + path;
    }

    private void ScanDirectory(string directory, ScanOptions options, ScanResult result,
        ConcurrentDictionary<string, DirectoryNode> nodeByPath, ConcurrentQueue<string> pending,
        object errorsLock, object filesLock, ConcurrentDictionary<string, byte> visitedRoots)
    {
        var token = _cts?.Token ?? CancellationToken.None;

        // Pause gate: blocks workers while paused; cancellation still works.
        try { _gate.Wait(token); }
        catch (OperationCanceledException) { throw; }

        token.ThrowIfCancellationRequested();

        DirectoryNode parentNode;
        if (!nodeByPath.TryGetValue(directory, out parentNode!))
        {
            // Should not happen; treat as unexpected and record.
            RecordError(result, errorsLock, directory, "Unexpected", "Directory node missing.");
            return;
        }

        string pattern = directory.TrimEnd('\\') + @"\*";
        string searchPath = ToExtendedPath(pattern);

        IntPtr handle = NativeMethods.FindFirstFileW(searchPath, out var data);
        // NOTE: FindFirstFileW fails with INVALID_HANDLE_VALUE == (IntPtr)(-1), NOT 0xFFFFFFFF.
        if (handle == new IntPtr(-1))
        {
            int err = Marshal.GetLastWin32Error();
            RecordError(result, errorsLock, directory, ClassifyError(err), $"Win32 error {err}");
            parentNode.Incomplete = true;
            parentNode.Enumerated = true;
            return;
        }

        long dirLogical = 0, dirAllocated = 0, dirFiles = 0, dirFolders = 0;
        DateTime newest = DateTime.MinValue, oldest = DateTime.MaxValue;
        var dirCategoryBytes = new long[12];
        int counter = 0;

        try
        {
            // NOTE: every entry must reach FindNextFileW exactly once — filters below use
            // skip flags, never `continue` (a `continue` here would skip the FindNextFileW
            // call and spin forever on the same entry). FindFirstFileW with the \\?\ prefix
            // also surfaces "." and "..", which are filtered explicitly.
            while (true)
            {
                token.ThrowIfCancellationRequested();
                if (++counter % CancellationCheckInterval == 0) token.ThrowIfCancellationRequested();

                bool isDir = (data.dwFileAttributes & NativeMethods.FILE_ATTRIBUTE_DIRECTORY) != 0;
                uint attrs = data.dwFileAttributes;

                if (isDir)
                {
                    string childName = data.cFileName;
                    bool isReparse = (attrs & NativeMethods.FILE_ATTRIBUTE_REPARSE_POINT) != 0;

                    // Junctions/symlinks/mount points are not traversed by default (prevents
                    // loops and cross-volume traversal); "." and ".." are never real entries.
                    bool skip = childName is "." or ".."
                        || (isReparse && !options.FollowReparsePoints)
                        || options.ExcludedDirectories.Contains(childName)
                        || (!options.IncludeHidden && (attrs & NativeMethods.FILE_ATTRIBUTE_HIDDEN) != 0)
                        || (!options.IncludeSystem && (attrs & NativeMethods.FILE_ATTRIBUTE_SYSTEM) != 0);

                    if (!skip)
                    {
                        string childPath = CombineChild(directory, childName);
                        var childNode = new DirectoryNode(childName, childPath, parentNode, true);
                        childNode.Enumerated = false;
                        childNode.CreatedUtc = data.ftCreationTime.ToDateTimeUtc();

                        if (nodeByPath.TryAdd(childPath, childNode) && parentNode.TryRegisterChild(childNode))
                        {
                            Interlocked.Increment(ref _foldersFound);
                            pending.Enqueue(childPath);
                            dirFolders++;
                        }
                    }
                }
                else
                {
                    string childName = data.cFileName;
                    long logical = ((long)data.nFileSizeHigh << 32) | data.nFileSizeLow;
                    string ext = GetExtension(childName);

                    bool skip = childName is "." or ".."
                        || (ext.Length > 0 && options.ExcludedExtensions.Contains(ext))
                        || (!options.IncludeHidden && (attrs & NativeMethods.FILE_ATTRIBUTE_HIDDEN) != 0)
                        || (!options.IncludeSystem && (attrs & NativeMethods.FILE_ATTRIBUTE_SYSTEM) != 0);

                    if (!skip)
                    {
                        long allocated = logical;
                        bool needsAllocationQuery =
                            (attrs & (NativeMethods.FILE_ATTRIBUTE_COMPRESSED |
                                      NativeMethods.FILE_ATTRIBUTE_SPARSE_FILE |
                                      NativeMethods.FILE_ATTRIBUTE_REPARSE_POINT |
                                      NativeMethods.FILE_ATTRIBUTE_OFFLINE)) != 0;
                        if (needsAllocationQuery)
                        {
                            long queried = QueryAllocatedSize(directory, childName);
                            if (queried >= 0) allocated = queried; // -1 = unavailable; keep logical size
                        }

                        var entry = new FileEntry
                        {
                            Path = CombineChild(directory, childName),
                            Extension = ext,
                            LogicalSize = logical,
                            AllocatedSize = allocated,
                            LastWriteUtc = data.ftLastWriteTime.ToDateTimeUtc(),
                            CreatedUtc = data.ftCreationTime.ToDateTimeUtc(),
                            LastAccessUtc = data.ftLastAccessTime.ToDateTimeUtc(),
                            Attributes = attrs
                        };

                        lock (filesLock) { result.Files.Add(entry); }

                        dirLogical += logical;
                        dirAllocated += allocated;
                        dirFiles++;
                        if (ext.Length > 0)
                        {
                            int cat = (int)Analysis.AnalysisService.Categorize(ext);
                            if (cat >= 0 && cat < 12) dirCategoryBytes[cat] += logical;
                        }
                        DateTime m = entry.LastWriteUtc;
                        if (m > newest) newest = m;
                        if (m < oldest) oldest = m;
                    }
                }

                if (!NativeMethods.FindNextFileW(handle, out data))
                {
                    int err = Marshal.GetLastWin32Error();
                    if (err != 0 && err != ERROR_NO_MORE_FILES)
                    {
                        RecordError(result, errorsLock, directory, ClassifyError(err), $"FindNextFile Win32 error {err}");
                    }
                    break;
                }
            }
        }
        finally
        {
            NativeMethods.FindClose(handle);
        }

        // Propagate this directory's own contents up through every ancestor, including itself.
        // Every file/directory belongs to exactly one enumerated directory, and that directory
        // contributes its totals to its whole ancestor chain, so each node ends up with the
        // exact subtree total once its scan completes (and a correct partial total while live).
        // FolderCount semantics: proper descendant directories — a node contributes 0 to its
        // own FolderCount and 1 to each ancestor's, which keeps node.FolderCount == the number
        // of subfolders beneath it and root.FolderCount == the _foldersFound counter.
        parentNode.Enumerated = true;
        bool isSelf = true;
        for (var n = parentNode; n is not null; n = n.Parent)
        {
            n.Accumulate(dirLogical, dirAllocated, dirFiles, isSelf ? 0 : 1, newest, oldest, dirCategoryBytes);
            isSelf = false;
        }

        Volatile.Write(ref _currentPath, directory);
        Interlocked.Add(ref _bytesScanned, dirLogical);
        Interlocked.Add(ref _bytesAllocated, dirAllocated);
        Interlocked.Add(ref _filesFound, dirFiles);
    }

    private const int ERROR_NO_MORE_FILES = 18;
    private const int ERROR_ACCESS_DENIED = 5;
    private const int ERROR_PATH_NOT_FOUND = 3;
    private const int ERROR_FILE_NOT_FOUND = 2;
    private const int ERROR_SHARING_VIOLATION = 32;
    private const int ERROR_BAD_PATHNAME = 123;

    private static string ClassifyError(int win32Error) => win32Error switch
    {
        ERROR_ACCESS_DENIED => "AccessDenied",
        ERROR_FILE_NOT_FOUND or ERROR_PATH_NOT_FOUND => "NotFound",
        ERROR_SHARING_VIOLATION => "Locked",
        ERROR_BAD_PATHNAME => "InvalidPath",
        _ => "Other"
    };

    private void RecordError(ScanResult result, object gate, string path, string category, string message)
    {
        lock (gate)
        {
            if (result.Errors.Count < MaxStoredErrors)
                result.Errors.Add(new ScanError(path, category, message));
        }
        result.ErrorCategories.AddOrUpdate(category, 1, (_, c) => c + 1);
        Interlocked.Increment(ref _errors);
    }

    private static long QueryAllocatedSize(string directory, string fileName)
    {
        try
        {
            string full = directory.TrimEnd('\\') + "\\" + fileName;
            uint high;
            uint low = NativeMethods.GetCompressedFileSizeW(full, out high);
            if (low == 0xFFFFFFFF && Marshal.GetLastWin32Error() != 0)
                return -1; // unavailable; caller treats as 0 and marks incomplete
            return ((long)high << 32) | low;
        }
        catch { return -1; }
    }

    private static string GetExtension(string fileName)
    {
        int dot = fileName.LastIndexOf('.');
        return dot > 0 ? fileName.Substring(dot).ToLowerInvariant() : "";
    }

    private static string CombineChild(string parent, string child)
    {
        if (parent.EndsWith(@"\", StringComparison.Ordinal)) return parent + child;
        return parent + "\\" + child;
    }

    private void ReportProgress(IProgress<ScanProgress>? progress, ScanResult result,
                                System.Diagnostics.Stopwatch sw, bool force = false)
    {
        if (progress is null && ProgressRaised is null) return;
        long nowTicks = DateTime.UtcNow.Ticks;
        long last = Interlocked.Read(ref _lastReportTicks);
        if (!force && nowTicks - last < TimeSpan.TicksPerMillisecond * 200) return;
        Interlocked.Exchange(ref _lastReportTicks, nowTicks);

        var p = new ScanProgress(
            Interlocked.Read(ref _filesFound),
            Interlocked.Read(ref _foldersFound),
            Interlocked.Read(ref _bytesScanned),
            Interlocked.Read(ref _errors),
            Volatile.Read(ref _currentPath),
            -1, // total size is unknown up front — indeterminate by design
            _statusText);

        try { progress?.Report(p); } catch { }
        try { ProgressRaised?.Invoke(p); } catch { }
    }

    private static void MarkRootsIncomplete(ScanResult result, ConcurrentDictionary<string, DirectoryNode> nodeByPath)
    {
        // Any directory still not enumerated when the scan stopped is incomplete.
        foreach (var kv in nodeByPath)
        {
            if (!kv.Value.Enumerated) kv.Value.Incomplete = true;
        }
    }

    public void Dispose()
    {
        try { _gate.Dispose(); } catch { }
        try { _cts?.Dispose(); } catch { }
    }
}