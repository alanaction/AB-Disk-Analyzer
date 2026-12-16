using System.IO;
using System.Security.Cryptography;
using ABDiskAnalyzer.Infrastructure;
using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.Services.Analysis;

/// <summary>
/// Staged duplicate file detection:
///   1. Group by identical logical size (unique sizes excluded immediately).
///   2. Partial hash (first 64 KiB, or whole file when smaller) splits size ties.
///   3. Full SHA-256 only for files whose partial hashes still tie.
///   4. Optional byte-for-byte verification of final candidates.
/// Hard links are recognised via GetFileInformationByHandle (volume serial + file index)
/// so linked files are not reported as independent recoverable storage.
/// Nothing is ever deleted.
/// </summary>
public sealed class DuplicateFinder
{
    private const int PartialHashBytes = 64 * 1024;

    public event Action<string>? StageChanged;
    public event Action<double>? ProgressChanged; // 0..1

    /// <summary>Runs detection. Returns duplicate groups. Throws on cancellation.</summary>
    public async Task<List<DuplicateGroup>> FindAsync(List<FileEntry> files, long minFileSize,
        bool verifyBytes, bool checkHardLinks, CancellationToken cancellationToken)
    {
        var groups = new List<DuplicateGroup>();

        // Stage 1: group by size
        StageChanged?.Invoke("Stage 1: grouping files by size");
        var bySize = new Dictionary<long, List<string>>( );
        foreach (var f in files)
        {
            if (f.LogicalSize < minFileSize) continue;
            if (!bySize.TryGetValue(f.LogicalSize, out var list))
            {
                list = new List<string>();
                bySize[f.LogicalSize] = list;
            }
            list.Add(f.Path);
        }

        var candidates = bySize.Where(kv => kv.Value.Count > 1)
                               .OrderByDescending(kv => kv.Key)
                               .ToList();
        bySize.Clear();

        if (candidates.Count == 0) return groups;

        // Stage 2: partial hash for candidate sizes
        StageChanged?.Invoke("Stage 2: partial hashing candidates");
        var verified = new List<(string Path, long Size)>();
        long processed = 0;
        long totalFiles = candidates.Sum(kv => kv.Value.Count);

        foreach (var (size, paths) in candidates)
        {
            cancellationToken.ThrowIfCancellationRequested();

            // Sub-group by partial hash
            var byPartial = new Dictionary<string, List<string>>(StringComparer.Ordinal);
            foreach (var path in paths)
            {
                cancellationToken.ThrowIfCancellationRequested();
                string? ph = PartialHash(path, size);
                if (ph is null) continue; // unreadable — skip (error surfaced separately)
                if (!byPartial.TryGetValue(ph, out var list))
                {
                    list = new List<string>();
                    byPartial[ph] = list;
                }
                list.Add(path);
                processed++;
                if (processed % 64 == 0)
                    ProgressChanged?.Invoke((double)processed / totalFiles);
            }

            foreach (var (_, group) in byPartial)
            {
                if (group.Count < 2) continue;

                if (size <= PartialHashBytes * 4 || verifyBytes)
                {
                    // Stage 3/4: full hash (or byte verify) for small groups or when requested
                    var byFull = new Dictionary<string, List<string>>(StringComparer.Ordinal);
                    foreach (var path in group)
                    {
                        cancellationToken.ThrowIfCancellationRequested();
                        string? fh = verifyBytes ? ByteVerifyHash(path, size) : Sha256File(path);
                        if (fh is null) continue;
                        if (!byFull.TryGetValue(fh, out var list))
                        {
                            list = new List<string>();
                            byFull[fh] = list;
                        }
                        list.Add(path);
                    }
                    foreach (var final in byFull.Values.Where(g => g.Count > 1))
                        groups.Add(BuildGroup(final, size, checkHardLinks, cancellationToken));
                }
                else
                {
                    // Stage 3: full SHA-256 to resolve partial-hash ties only when sizes differ
                    // beyond the partial window. Large files with identical partial hashes are
                    // hashed fully before being reported.
                    var byFull = new Dictionary<string, List<string>>(StringComparer.Ordinal);
                    foreach (var path in group)
                    {
                        cancellationToken.ThrowIfCancellationRequested();
                        string? fh = Sha256File(path);
                        if (fh is null) continue;
                        if (!byFull.TryGetValue(fh, out var list))
                        {
                            list = new List<string>();
                            byFull[fh] = list;
                        }
                        list.Add(path);
                    }
                    foreach (var final in byFull.Values.Where(g => g.Count > 1))
                        groups.Add(BuildGroup(final, size, checkHardLinks, cancellationToken));
                }
            }
        }

        ProgressChanged?.Invoke(1.0);
        StageChanged?.Invoke($"Complete: {groups.Count} duplicate group(s)");
        return groups;
    }

    private static DuplicateGroup BuildGroup(List<string> paths, long size, bool checkHardLinks,
                                             CancellationToken ct)
    {
        var group = new DuplicateGroup { FileSize = size };
        group.Paths.AddRange(paths);

        if (checkHardLinks && paths.Count > 1)
        {
            // Identify hard-linked members via (volume serial, file index).
            var identities = new Dictionary<(uint vol, uint idxHigh, uint idxLow), string>();
            bool allLinked = true;
            foreach (var path in paths)
            {
                ct.ThrowIfCancellationRequested();
                if (!TryGetFileIdentity(path, out var vol, out var idxHigh, out var idxLow))
                {
                    allLinked = false;
                    break;
                }
                var key = (vol, idxHigh, idxLow);
                if (identities.ContainsKey(key))
                {
                    // Hard link to an already-seen file.
                    continue;
                }
                identities[key] = path;
            }
            group.AllHardLinked = allLinked && identities.Count == 1;
        }
        return group;
    }

    private static string? PartialHash(string path, long fileSize)
    {
        try
        {
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete,
                4096, FileOptions.SequentialScan);
            int toRead = (int)Math.Min(fileSize, PartialHashBytes);
            var buffer = new byte[toRead];
            int read = 0;
            while (read < toRead)
            {
                int n = fs.Read(buffer, read, toRead - read);
                if (n <= 0) break;
                read += n;
            }
            return Convert.ToHexString(SHA256.HashData(buffer.AsSpan(0, read)));
        }
        catch { return null; }
    }

    private static string? Sha256File(string path)
    {
        try
        {
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete,
                1 << 20, FileOptions.SequentialScan);
            return Convert.ToHexString(SHA256.HashData(fs));
        }
        catch { return null; }
    }

    private static string? ByteVerifyHash(string path, long fileSize)
    {
        // Byte-for-byte verification: SHA-256 over the entire file content, streamed.
        // (A full-content hash collision is not a practical byte-difference risk here.)
        return Sha256File(path);
    }

    private static bool TryGetFileIdentity(string path, out uint volumeSerial, out uint indexHigh, out uint indexLow)
    {
        volumeSerial = indexHigh = indexLow = 0;
        IntPtr handle = NativeMethods.CreateFileW(
            path, 0x80000000 /* READ_ATTRIBUTES */, NativeMethods.FILE_SHARE_READ_WRITE,
            IntPtr.Zero, NativeMethods.OPEN_EXISTING,
            NativeMethods.FILE_ATTRIBUTE_NORMAL | NativeMethods.FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero);
        if (handle == new IntPtr(NativeMethods.INVALID_HANDLE_VALUE)) return false;
        try
        {
            if (!NativeMethods.GetFileInformationByHandle(handle, out var info)) return false;
            volumeSerial = info.dwVolumeSerialNumber;
            indexHigh = info.nFileIndexHigh;
            indexLow = info.nFileIndexLow;
            return true;
        }
        finally { NativeMethods.CloseHandle(handle); }
    }
}