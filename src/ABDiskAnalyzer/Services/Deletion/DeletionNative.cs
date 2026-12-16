using System.Runtime.InteropServices;

namespace ABDiskAnalyzer.Services.Deletion;

/// <summary>
/// Minimal Win32 shell interop needed for file deletion.
/// Uses SHFileOperationW with FOF_ALLOWUNDO for Recycle Bin moves.
/// </summary>
internal static class DeletionNative
{
    // SHFILEOPSTRUCT wFunc values
    public const uint FO_DELETE = 0x0003;

    // FOF flags
    public const uint FOF_SILENT = 0x0004;             // no progress dialog
    public const uint FOF_ALLOWUNDO = 0x0040;          // honour the Recycle Bin
    public const uint FOF_NOCONFIRMATION = 0x0010;     // no "are you sure" shell UI
    public const uint FOF_NOERRORUI = 0x0400;          // no error UI (we report errors ourselves)
    public const uint FOF_NOCONFIRMMKDIR = 0x0200;     // no "create folder?" prompt

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct SHFILEOPSTRUCT
    {
        [MarshalAs(UnmanagedType.LPWStr)] public string? hwnd;
        public uint wFunc;
        [MarshalAs(UnmanagedType.LPWStr)] public string? pFrom;   // double-null-terminated path list
        [MarshalAs(UnmanagedType.LPWStr)] public string? pTo;      // null for deletion
        public uint fFlags;
        [MarshalAs(UnmanagedType.Bool)] public bool fAnyOperationsAborted;
        public IntPtr hNameMappings;
        [MarshalAs(UnmanagedType.LPWStr)] public string? lpszProgressTitle;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = false)]
    public static extern int SHFileOperationW(ref SHFILEOPSTRUCT lpFileOp);

    /// <summary>
    /// Builds the double-null-terminated, multi-string path buffer required by
    /// SHFileOperationW for pFrom. A single trailing null is NOT sufficient —
    /// the buffer must end with two null characters.
    /// </summary>
    public static string BuildPathBuffer(IEnumerable<string> paths)
    {
        // Each path separated by a single null; the whole buffer ends with a double null.
        return string.Join('\0', paths) + "\0\0";
    }

    /// <summary>
    /// Deletes a single path via the shell, honouring the Recycle Bin when possible.
    /// SHFileOperationW is path-based, so this works for both files and folders
    /// (folders moved with FOF_ALLOWUNDO land in the Recycle Bin as recoverable items).
    /// Returns the raw SHFileOperationW result code (0 = success).
    /// </summary>
    public static int DeletePath(string path, bool allowUndo)
    {
        var op = new SHFILEOPSTRUCT
        {
            hwnd = null,
            wFunc = FO_DELETE,
            pFrom = BuildPathBuffer(new[] { path }),
            pTo = null,
            fFlags = FOF_ALLOWUNDO * (allowUndo ? 1u : 0u) | FOF_SILENT | FOF_NOCONFIRMATION | FOF_NOERRORUI | FOF_NOCONFIRMMKDIR,
            fAnyOperationsAborted = false,
            hNameMappings = IntPtr.Zero,
            lpszProgressTitle = null
        };
        return SHFileOperationW(ref op);
    }
}