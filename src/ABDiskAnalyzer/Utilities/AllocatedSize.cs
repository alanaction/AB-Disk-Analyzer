using System.Runtime.InteropServices;
using ABDiskAnalyzer.Infrastructure;

namespace ABDiskAnalyzer.Utilities;

/// <summary>Queries actual on-disk allocation (compression/sparse aware).</summary>
public static class AllocatedSize
{
    /// <summary>Returns allocated size in bytes, or -1 when unavailable.</summary>
    public static long Query(string fullPath)
    {
        try
        {
            uint high;
            uint low = NativeMethods.GetCompressedFileSizeW(fullPath, out high);
            if (low == 0xFFFFFFFF && Marshal.GetLastWin32Error() != 0) return -1;
            return ((long)high << 32) | low;
        }
        catch { return -1; }
    }
}