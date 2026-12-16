using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;

namespace ABDiskAnalyzer.Tests;

/// <summary>Thrown when an assertion fails. Counts as FAIL.</summary>
public sealed class AssertionException : Exception
{
    public AssertionException(string message) : base(message) { }
}

/// <summary>Thrown when a test cannot run in this environment. Counts as SKIP.</summary>
public sealed class SkipTestException : Exception
{
    public SkipTestException(string message) : base(message) { }
}

/// <summary>Minimal dependency-free test harness: PASS / FAIL / SKIP counters.</summary>
public static class Harness
{
    public static int Passed;
    public static int Failed;
    public static int Skipped;
    public static readonly List<string> FailureLines = new();

    public static void Run(string id, string name, Action body)
    {
        try
        {
            body();
            Passed++;
            Console.WriteLine($"PASS  {id,-4} {name}");
        }
        catch (SkipTestException ex)
        {
            Skipped++;
            Console.WriteLine($"SKIP  {id,-4} {name} — {ex.Message}");
        }
        catch (Exception ex)
        {
            Failed++;
            var line = $"FAIL  {id,-4} {name} — {ex.Message}";
            FailureLines.Add(line);
            Console.WriteLine(line);
        }
    }

    public static void RunAsync(string id, string name, Func<Task> body)
    {
        try
        {
            body().GetAwaiter().GetResult();
            Passed++;
            Console.WriteLine($"PASS  {id,-4} {name}");
        }
        catch (SkipTestException ex)
        {
            Skipped++;
            Console.WriteLine($"SKIP  {id,-4} {name} — {ex.Message}");
        }
        catch (Exception ex)
        {
            Failed++;
            var line = $"FAIL  {id,-4} {name} — {ex.Message}";
            FailureLines.Add(line);
            Console.WriteLine(line);
        }
    }

    public static void Assert(bool condition, string message)
    {
        if (!condition) throw new AssertionException(message);
    }

    public static void AssertEqual<T>(T expected, T actual, string what)
    {
        if (!EqualityComparer<T>.Default.Equals(expected, actual))
            throw new AssertionException($"{what}: expected <{expected}> but got <{actual}>");
    }

    public static void AssertContains(string haystack, string needle, string what)
    {
        if (haystack is null || !haystack.Contains(needle, StringComparison.Ordinal))
            throw new AssertionException($"{what}: expected content containing <{needle}>");
    }
}

/// <summary>Test data root and file helpers. Everything lives under TestData\ and is wiped at start/end.</summary>
public static class TestData
{
    public static string Root => Path.Combine(AppContext.BaseDirectory, "TestData");

    public static void Wipe()
    {
        try
        {
            if (Directory.Exists(Root)) ForceDeleteTree(Root);
        }
        catch { /* best effort; individual tests recreate what they need */ }
        Directory.CreateDirectory(Root);
    }

    /// <summary>Deletes a tree, clearing any deny ACEs first so locked test dirs can be removed.</summary>
    public static void ForceDeleteTree(string path)
    {
        if (!Directory.Exists(path)) return;
        foreach (var dir in EnumerateDirsDeep(path))
        {
            try
            {
                var di = new DirectoryInfo(dir);
                var ds = di.GetAccessControl();
                bool changed = false;
                foreach (AuthorizationRule existing in ds.GetAccessRules(true, true,
                             typeof(System.Security.Principal.SecurityIdentifier)))
                {
                    if (existing is FileSystemAccessRule far &&
                        far.AccessControlType == AccessControlType.Deny)
                    {
                        ds.RemoveAccessRuleSpecific(far);
                        changed = true;
                    }
                }
                if (changed) di.SetAccessControl(ds);
            }
            catch { /* best effort */ }
        }
        Directory.Delete(path, true);
    }

    private static IEnumerable<string> EnumerateDirsDeep(string root)
    {
        var stack = new Stack<string>();
        stack.Push(root);
        while (stack.Count > 0)
        {
            var current = stack.Pop();
            yield return current;
            try
            {
                foreach (var d in Directory.EnumerateDirectories(current))
                    stack.Push(d);
            }
            catch { /* denied or vanished */ }
        }
    }

    public static string Dir(string relative)
    {
        var path = Path.Combine(Root, relative);
        Directory.CreateDirectory(path);
        return path;
    }

    /// <summary>Creates a file of exactly <paramref name="size"/> bytes with deterministic
    /// LCG-patterned content, so equal (seed, size) pairs produce byte-identical files.</summary>
    public static string MakeFile(string relativeOrFull, long size, int seed)
    {
        var path = Path.IsPathRooted(relativeOrFull) ? relativeOrFull : Path.Combine(Root, relativeOrFull);
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        using var fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 65536);
        if (size <= 0) return path;

        uint state = (uint)seed * 2654435761u + 1013904223u;
        var buffer = new byte[65536];
        long written = 0;
        while (written < size)
        {
            int n = (int)Math.Min(buffer.Length, size - written);
            for (int i = 0; i < n; i++)
            {
                state = state * 1664525u + 1013904223u;
                buffer[i] = (byte)(state >> 24);
            }
            fs.Write(buffer, 0, n);
            written += n;
        }
        return path;
    }
}

/// <summary>Native interop needed by the tests (hard links, sparse files, deny ACEs).</summary>
public static class Native
{
    public const uint FSCTL_SET_SPARSE = 0x000900C4;
    public const uint GENERIC_READ = 0x80000000;
    public const uint GENERIC_WRITE = 0x40000000;
    public const uint OPEN_EXISTING = 3;
    public const uint CREATE_ALWAYS = 2;
    public const uint FILE_ATTRIBUTE_NORMAL = 0x80;
    public const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool CreateHardLinkW(string lpNewFileName, string lpExistingFileName, IntPtr lpSecurityAttributes);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool DeviceIoControl(IntPtr hDevice, uint dwIoControlCode,
        IntPtr lpInBuffer, uint nInBufferSize, IntPtr lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CloseHandle(IntPtr hObject);

    public static void CreateHardLink(string link, string target)
    {
        if (!CreateHardLinkW(link, target, IntPtr.Zero))
            throw new AssertionException($"CreateHardLink failed (Win32 error {Marshal.GetLastWin32Error()})");
    }

    /// <summary>Creates an empty file and marks it sparse via FSCTL_SET_SPARSE.
    /// Throws SkipTestException if the filesystem does not support sparse files.</summary>
    public static string MakeSparseFile(string path, long sparseOffset, int trailingBytes)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        IntPtr h = CreateFileW(path, GENERIC_WRITE, 0, IntPtr.Zero, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, IntPtr.Zero);
        if (h == new IntPtr(-1))
            throw new AssertionException($"CreateFile failed (Win32 error {Marshal.GetLastWin32Error()})");
        try
        {
            if (!DeviceIoControl(h, FSCTL_SET_SPARSE, IntPtr.Zero, 0, IntPtr.Zero, 0, out _, IntPtr.Zero))
                throw new SkipTestException($"FSCTL_SET_SPARSE failed (Win32 error {Marshal.GetLastWin32Error()}) — filesystem may not support sparse files");
        }
        finally
        {
            CloseHandle(h);
        }

        // Write trailing bytes at the sparse offset, leaving the region before it as a hole.
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.Write, FileShare.None))
        {
            fs.Seek(sparseOffset, SeekOrigin.Begin);
            var data = new byte[trailingBytes];
            fs.Write(data, 0, data.Length);
        }
        return path;
    }

    /// <summary>Applies a deny ACE (ReadData + ListDirectory) for the current user on a directory.
    /// Returns the original security descriptor so the caller can restore it.</summary>
    public static DirectorySecurity DenyReadForCurrentUser(string directory)
    {
        var di = new DirectoryInfo(directory);
        var original = di.GetAccessControl();
        var ds = new DirectorySecurity();
        ds.SetAccessRuleProtection(false, true); // unprotected → inheritance stays enabled
        ds.AddAccessRule(new FileSystemAccessRule(
            WindowsIdentity.GetCurrent().User!,
            FileSystemRights.ReadData | FileSystemRights.ListDirectory,
            AccessControlType.Deny));
        di.SetAccessControl(ds);
        return original;
    }

    public static void RestoreAccess(string directory, DirectorySecurity original)
    {
        try { new DirectoryInfo(directory).SetAccessControl(original); } catch { /* best effort */ }
    }
}

/// <summary>Runs cmd.exe-style commands and returns the exit code plus combined output.</summary>
public static class Cmd
{
    public static (int ExitCode, string Output) Run(string arguments, int timeoutMs = 60000)
    {
        var psi = new ProcessStartInfo("cmd.exe", arguments)
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true
        };
        using var p = Process.Start(psi)!;
        string stdout = p.StandardOutput.ReadToEnd();
        string stderr = p.StandardError.ReadToEnd();
        if (!p.WaitForExit(timeoutMs))
        {
            try { p.Kill(entireProcessTree: true); } catch { }
            throw new AssertionException($"cmd.exe timed out: {arguments}");
        }
        return (p.ExitCode, stdout + stderr);
    }
}