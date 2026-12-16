using ABDiskAnalyzer.Models;

namespace ABDiskAnalyzer.Services.Analysis;

/// <summary>Pure analysis functions over scan results. No UI dependencies.</summary>
public static class AnalysisService
{
    // ---------- File categories ----------

    private static readonly Dictionary<string, FileCategory> ExtensionMap =
        new(StringComparer.OrdinalIgnoreCase)
    {
        // Documents
        [".pdf"] = FileCategory.Documents, [".doc"] = FileCategory.Documents, [".docx"] = FileCategory.Documents,
        [".docm"] = FileCategory.Documents, [".xls"] = FileCategory.Documents, [".xlsx"] = FileCategory.Documents,
        [".ppt"] = FileCategory.Documents, [".pptx"] = FileCategory.Documents, [".txt"] = FileCategory.Documents,
        [".rtf"] = FileCategory.Documents, [".odt"] = FileCategory.Documents, [".csv"] = FileCategory.Documents,
        [".md"] = FileCategory.Documents, [".xml"] = FileCategory.Documents, [".json"] = FileCategory.Documents,
        [".yml"] = FileCategory.Documents, [".yaml"] = FileCategory.Documents,
        // Images
        [".jpg"] = FileCategory.Images, [".jpeg"] = FileCategory.Images, [".png"] = FileCategory.Images,
        [".gif"] = FileCategory.Images, [".bmp"] = FileCategory.Images, [".tif"] = FileCategory.Images,
        [".tiff"] = FileCategory.Images, [".webp"] = FileCategory.Images, [".svg"] = FileCategory.Images,
        [".ico"] = FileCategory.Images, [".raw"] = FileCategory.Images, [".cr2"] = FileCategory.Images,
        [".nef"] = FileCategory.Images, [".psd"] = FileCategory.Images,
        // Videos
        [".mp4"] = FileCategory.Videos, [".mkv"] = FileCategory.Videos, [".avi"] = FileCategory.Videos,
        [".mov"] = FileCategory.Videos, [".wmv"] = FileCategory.Videos, [".flv"] = FileCategory.Videos,
        [".webm"] = FileCategory.Videos, [".m4v"] = FileCategory.Videos, [".ts"] = FileCategory.Videos,
        // Audio
        [".mp3"] = FileCategory.Audio, [".wav"] = FileCategory.Audio, [".flac"] = FileCategory.Audio,
        [".aac"] = FileCategory.Audio, [".m4a"] = FileCategory.Audio, [".ogg"] = FileCategory.Audio,
        [".wma"] = FileCategory.Audio, [".mid"] = FileCategory.Audio, [".midi"] = FileCategory.Audio,
        // Archives
        [".zip"] = FileCategory.Archives, [".rar"] = FileCategory.Archives, [".7z"] = FileCategory.Archives,
        [".gz"] = FileCategory.Archives, [".tar"] = FileCategory.Archives, [".bz2"] = FileCategory.Archives,
        [".xz"] = FileCategory.Archives, [".cab"] = FileCategory.Archives, [".iso"] = FileCategory.Archives,
        // Applications
        [".exe"] = FileCategory.Applications, [".dll"] = FileCategory.Applications, [".msi"] = FileCategory.Applications,
        [".msix"] = FileCategory.Applications, [".appx"] = FileCategory.Applications, [".sys"] = FileCategory.Applications,
        [".drv"] = FileCategory.Applications, [".ocx"] = FileCategory.Applications, [".cpl"] = FileCategory.Applications,
        [".ps1"] = FileCategory.Applications, [".bat"] = FileCategory.Applications, [".cmd"] = FileCategory.Applications,
        [".jar"] = FileCategory.Applications,
        // System files
        [".dat"] = FileCategory.SystemFiles, [".ini"] = FileCategory.SystemFiles, [".cfg"] = FileCategory.SystemFiles,
        [".config"] = FileCategory.SystemFiles, [".etl"] = FileCategory.SystemFiles, [".evtx"] = FileCategory.SystemFiles,
        // Databases
        [".mdf"] = FileCategory.Databases, [".ldf"] = FileCategory.Databases, [".bak"] = FileCategory.Databases,
        [".trn"] = FileCategory.Databases, [".db"] = FileCategory.Databases, [".sqlite"] = FileCategory.Databases,
        [".edb"] = FileCategory.Databases, [".mdb"] = FileCategory.Databases, [".accdb"] = FileCategory.Databases,
        // Virtual disks
        [".vhd"] = FileCategory.VirtualDisks, [".vhdx"] = FileCategory.VirtualDisks, [".vmdk"] = FileCategory.VirtualDisks,
        [".vdi"] = FileCategory.VirtualDisks, [".vbox"] = FileCategory.VirtualDisks, [".img"] = FileCategory.VirtualDisks,
        [".avhdx"] = FileCategory.VirtualDisks, [".v2i"] = FileCategory.VirtualDisks, [".v2v"] = FileCategory.VirtualDisks,
        // Logs
        [".log"] = FileCategory.Logs, [".etlx"] = FileCategory.Logs, [".trace"] = FileCategory.Logs,
        [".out"] = FileCategory.Logs, [".err"] = FileCategory.Logs,
        // Temporary
        [".tmp"] = FileCategory.Temporary, [".temp"] = FileCategory.Temporary, [".chk"] = FileCategory.Temporary,
        [".dmp"] = FileCategory.Temporary, [".old"] = FileCategory.Temporary, [".~tmp"] = FileCategory.Temporary,
    };

    public static FileCategory Categorize(string extension)
    {
        if (string.IsNullOrEmpty(extension)) return FileCategory.Other;
        return ExtensionMap.TryGetValue(extension, out var cat) ? cat : FileCategory.Other;
    }

    // ---------- Groupings ----------

    public static List<FileTypeRow> GroupByType(List<FileEntry> files, long totalSize)
    {
        var map = new Dictionary<string, FileTypeRow>(StringComparer.OrdinalIgnoreCase);
        foreach (var f in files)
        {
            string ext = f.Extension.Length == 0 ? "(none)" : f.Extension;
            if (!map.TryGetValue(ext, out var row))
            {
                row = new FileTypeRow
                {
                    Extension = ext,
                    Category = f.Extension.Length == 0 ? FileCategory.Other : Categorize(f.Extension)
                };
                map[ext] = row;
            }
            row.FileCount++;
            row.TotalSize += f.LogicalSize;
            row.TotalAllocated += Math.Max(0, f.AllocatedSize);
        }

        // Largest file per extension (second pass)
        var largest = new Dictionary<string, (long size, string path)>(StringComparer.OrdinalIgnoreCase);
        foreach (var f in files)
        {
            string ext = f.Extension.Length == 0 ? "(none)" : f.Extension;
            if (!largest.TryGetValue(ext, out var cur) || f.LogicalSize > cur.size)
                largest[ext] = (f.LogicalSize, f.Path);
        }

        var rows = map.Values.ToList();
        foreach (var r in rows)
        {
            if (largest.TryGetValue(r.Extension, out var lf))
            {
                r.LargestFilePath = lf.path;
                r.LargestFileSize = lf.size;
            }
            r.PercentOfTotal = totalSize > 0 ? (double)r.TotalSize / totalSize * 100.0 : 0;
        }
        rows.Sort((a, b) => b.TotalSize.CompareTo(a.TotalSize));
        return rows;
    }

    public static List<FileAgeRow> GroupByAge(List<FileEntry> files, long totalSize, DateTime nowUtc)
    {
        // Buckets by last-write time (UTC).
        var buckets = new (string Label, DateTime Min, DateTime Max)[]
        {
            ("Last 24 hours", nowUtc.AddHours(-24), nowUtc.AddHours(1)),
            ("1 to 7 days", nowUtc.AddDays(-7), nowUtc.AddHours(-24)),
            ("7 to 30 days", nowUtc.AddDays(-30), nowUtc.AddDays(-7)),
            ("30 to 90 days", nowUtc.AddDays(-90), nowUtc.AddDays(-30)),
            ("90 to 180 days", nowUtc.AddDays(-180), nowUtc.AddDays(-90)),
            ("180 to 365 days", nowUtc.AddDays(-365), nowUtc.AddDays(-180)),
            ("1 to 2 years", nowUtc.AddYears(-2), nowUtc.AddDays(-365)),
            ("Over 2 years", DateTime.MinValue, nowUtc.AddYears(-2)),
        };

        var counts = new long[buckets.Length];
        var sizes = new long[buckets.Length];

        foreach (var f in files)
        {
            DateTime m = f.LastWriteUtc == default ? nowUtc : f.LastWriteUtc;
            for (int i = 0; i < buckets.Length; i++)
            {
                if (m >= buckets[i].Min && m < buckets[i].Max)
                {
                    counts[i]++;
                    sizes[i] += f.LogicalSize;
                    break;
                }
            }
        }

        var rows = new List<FileAgeRow>(buckets.Length);
        for (int i = 0; i < buckets.Length; i++)
        {
            rows.Add(new FileAgeRow
            {
                Label = buckets[i].Label,
                FileCount = counts[i],
                TotalSize = sizes[i],
                PercentOfTotal = totalSize > 0 ? (double)sizes[i] / totalSize * 100.0 : 0
            });
        }
        return rows;
    }

    /// <summary>Top-N largest files by logical size (descending).</summary>
    public static List<FileEntry> TopFiles(List<FileEntry> files, int count, long minSize)
    {
        if (count <= 0) count = files.Count;
        count = Math.Min(count, files.Count);

        // Partial selection: keep a min-heap of the top `count` by size.
        var heap = new List<FileEntry>(count);
        foreach (var f in files)
        {
            if (f.LogicalSize < minSize) continue;
            if (heap.Count < count)
            {
                heap.Add(f);
                if (heap.Count == count) HeapifyUp(heap);
            }
            else if (f.LogicalSize > heap[0].LogicalSize)
            {
                heap[0] = f;
                HeapifyDown(heap, 0);
            }
        }
        heap.Sort((a, b) => b.LogicalSize.CompareTo(a.LogicalSize));
        return heap;
    }

    private static void HeapifyUp(List<FileEntry> heap)
    {
        int i = heap.Count - 1;
        while (i > 0)
        {
            int parent = (i - 1) / 2;
            if (heap[i].LogicalSize >= heap[parent].LogicalSize) break;
            (heap[i], heap[parent]) = (heap[parent], heap[i]);
            i = parent;
        }
    }

    private static void HeapifyDown(List<FileEntry> heap, int start)
    {
        int i = start;
        int n = heap.Count;
        while (true)
        {
            int l = 2 * i + 1, r = 2 * i + 2, smallest = i;
            if (l < n && heap[l].LogicalSize < heap[smallest].LogicalSize) smallest = l;
            if (r < n && heap[r].LogicalSize < heap[smallest].LogicalSize) smallest = r;
            if (smallest == i) break;
            (heap[i], heap[smallest]) = (heap[smallest], heap[i]);
            i = smallest;
        }
    }
}