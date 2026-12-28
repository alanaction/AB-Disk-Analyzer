using System.Text;
using ABDiskAnalyzer.Tests;

// AB Disk Analyzer — dependency-free test harness (spec §21).
// All test data lives under TestData\ beside this executable and is wiped at start and end.

try { Console.OutputEncoding = Encoding.UTF8; } catch { /* console encoding is best-effort */ }

TestData.Wipe();

Console.WriteLine(BuildInfo.BannerLine);
Console.WriteLine($"Runtime: {Environment.Version}  64-bit: {Environment.Is64BitProcess}  Date: {DateTime.UtcNow:O}");
Console.WriteLine(new string('-', 72));

var startedUtc = DateTime.UtcNow;

Tests.RunScanning();
Tests.RunAnalysis();
Tests.RunPersistence();
Tests.RunCli();
Tests.RunDeletion();
Tests.RunTreemap();
Tests.RunUpdates();
Tests.RunHierarchy();
Tests.RunVersionBanner();
Tests.RunUpdateCommands(); // shares the WPF runtime with RunUpdateUi, which shuts it down last
Tests.RunUpdateUi();

TestData.Wipe(); // final cleanup; individual tests recreate what they need

var elapsed = DateTime.UtcNow - startedUtc;
Console.WriteLine(new string('-', 72));
Console.WriteLine($"Passed: {Harness.Passed}   Failed: {Harness.Failed}   Skipped: {Harness.Skipped}   Elapsed: {elapsed.TotalSeconds:F1}s");
foreach (var line in Harness.FailureLines)
    Console.WriteLine(line);

return Harness.Failed == 0 ? 0 : 1;