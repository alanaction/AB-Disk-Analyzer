using System.IO;

namespace ABDiskAnalyzer.Infrastructure;

/// <summary>
/// Optional diagnostic logging. Disabled by default; when enabled writes a
/// rolling log file next to the executable. Never logs file contents.
/// </summary>
public static class AppLogger
{
    private static readonly object Gate = new();
    private static StreamWriter? _writer;
    public static bool Enabled { get; set; }

    public static void Configure(bool enabled)
    {
        lock (Gate)
        {
            Enabled = enabled;
            if (enabled && _writer is null)
            {
                try
                {
                    var path = Path.Combine(AppContext.BaseDirectory, "ABDiskAnalyzer.log");
                    _writer = new StreamWriter(path, append: true) { AutoFlush = true };
                }
                catch { Enabled = false; }
            }
            else if (!enabled)
            {
                _writer?.Dispose();
                _writer = null;
            }
        }
    }

    public static void Info(string message) => Write("INFO", message);
    public static void Warn(string message) => Write("WARN", message);
    public static void Error(string message, Exception? ex = null) =>
        Write("ERROR", ex is null ? message : message + " :: " + ex);

    private static void Write(string level, string message)
    {
        if (!Enabled) return;
        try
        {
            lock (Gate)
            {
                _writer?.WriteLine($"{DateTime.UtcNow:O} [{level}] {message}");
            }
        }
        catch { /* logging must never crash the app */ }
    }
}