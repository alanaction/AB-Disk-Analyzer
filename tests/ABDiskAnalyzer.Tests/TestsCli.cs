using System.Diagnostics;
using System.IO;
using ABDiskAnalyzer.Services.Snapshots;

namespace ABDiskAnalyzer.Tests;

/// <summary>End-to-end CLI tests against the real ABDiskAnalyzer.exe.</summary>
public static partial class Tests
{
    public static void RunCli()
    {
        T22_Cli();
    }

    private static string FindAppExe()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null && !File.Exists(Path.Combine(dir.FullName, "ABDiskAnalyzer.slnx")))
            dir = dir.Parent;
        if (dir is null) throw new SkipTestException("solution root (ABDiskAnalyzer.slnx) not found");
        foreach (var cfg in new[] { "Release", "Debug" })
        {
            var exe = Path.Combine(dir.FullName, "src", "ABDiskAnalyzer", "bin", cfg,
                "net8.0-windows", "ABDiskAnalyzer.exe");
            if (File.Exists(exe)) return exe;
        }
        throw new SkipTestException("ABDiskAnalyzer.exe is not built yet");
    }

    private static (int ExitCode, string Output) RunCli(string exe, params string[] args)
    {
        var psi = new ProcessStartInfo(exe)
        {
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
            WorkingDirectory = Path.GetDirectoryName(exe)!
        };
        foreach (var a in args) psi.ArgumentList.Add(a);

        using var p = new Process { StartInfo = psi };
        p.Start();
        var stdoutTask = p.StandardOutput.ReadToEndAsync();
        var stderrTask = p.StandardError.ReadToEndAsync();
        if (!p.WaitForExit(120000))
        {
            try { p.Kill(entireProcessTree: true); } catch { }
            throw new AssertionException("CLI process timed out after 120 s");
        }
        return (p.ExitCode, stdoutTask.Result + stderrTask.Result);
    }

    private static void T22_Cli()
    {
        Harness.Run("T22", "CLI headless mode: exit codes, snapshot, export", () =>
        {
            var exe = FindAppExe();
            var root = TestData.Dir("t22");
            TestData.MakeFile(@"t22\a.txt", 100, 1);
            TestData.MakeFile(@"t22\b.txt", 200, 2);
            TestData.MakeFile(@"t22\sub1\c.txt", 300, 3);
            TestData.MakeFile(@"t22\sub1\d.txt", 400, 4);
            TestData.MakeFile(@"t22\sub2\e.txt", 500, 5);

            // --help → 0
            var help = RunCli(exe, "--help");
            Harness.AssertEqual(0, help.ExitCode, "--help exit code");
            Harness.AssertContains(help.Output, "--scan", "usage mentions --scan");

            // --scan + --snapshot → 0 and the snapshot loads
            var snap = Path.Combine(TestData.Root, "t22.abscan");
            var r = RunCli(exe, "--scan", root, "--snapshot", snap);
            Harness.AssertEqual(0, r.ExitCode, "scan+snapshot exit code");
            var loaded = SnapshotService.Load(snap);
            Harness.AssertEqual(5L, loaded.FileCount, "snapshot file count");
            Harness.AssertEqual(1500L, loaded.TotalLogicalSize, "snapshot total size");

            // --scan + --export csv → 0 and a non-empty file
            var csv = Path.Combine(TestData.Root, "t22.csv");
            r = RunCli(exe, "--scan", root, "--export", csv);
            Harness.AssertEqual(0, r.ExitCode, "scan+export exit code");
            Harness.Assert(File.Exists(csv) && new FileInfo(csv).Length > 0, "csv export written");

            // Missing path → 2
            r = RunCli(exe, "--scan", @"C:\abservers-does-not-exist-xyz");
            Harness.AssertEqual(2, r.ExitCode, "missing scan path exit code");

            // Unknown argument → 1
            r = RunCli(exe, "--bogus");
            Harness.AssertEqual(1, r.ExitCode, "unknown argument exit code");

            // --scan without a value → 1
            r = RunCli(exe, "--scan");
            Harness.AssertEqual(1, r.ExitCode, "--scan without value exit code");
        });
    }
}