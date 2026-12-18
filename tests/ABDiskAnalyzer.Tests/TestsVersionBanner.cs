using System.IO;
using System.Text.RegularExpressions;

namespace ABDiskAnalyzer.Tests;

/// <summary>
/// Regression coverage for the test-harness version banner (release-management task §4).
/// The banner must be derived from the authoritative app assembly version, never a
/// hardcoded literal, so it cannot drift when the version is incremented.
/// </summary>
public static partial class Tests
{
    public static void RunVersionBanner()
    {
        T58_BannerMatchesAssemblyVersion();
        T58_BannerSourceHasNoHardcodedVersion();
    }

    // T58: the banner displayed by the harness equals the app assembly's authoritative version,
    // and that version matches the app.manifest assembly identity (single-source check).
    private static void T58_BannerMatchesAssemblyVersion()
    {
        Harness.Run("T58", "Banner version matches authoritative assembly + manifest identity", () =>
        {
            var expected = BuildInfo.AppVersion;
            Harness.Assert(Regex.IsMatch(expected, @"^\d+\.\d+\.\d+$"),
                $"app assembly version is not a clean X.Y.Z triple: <{expected}>");
            Harness.Assert(BuildInfo.BannerLine.Contains(expected),
                $"banner line does not contain the assembly version: <{BuildInfo.BannerLine}>");

            // Cross-check against the application manifest's assemblyIdentity (X.Y.Z.0),
            // the same consistency gate tools\Update-Version.ps1 enforces.
            var root = BuildInfo.FindSolutionRoot();
            var manifestPath = Path.Combine(root, "src", "ABDiskAnalyzer", "app.manifest");
            Harness.Assert(File.Exists(manifestPath), "app.manifest not found beside the app project");
            var manifest = File.ReadAllText(manifestPath);
            var m = Regex.Match(manifest, @"version=""(\d+\.\d+\.\d+)\.0""");
            Harness.Assert(m.Success, "app.manifest assemblyIdentity version not found");
            Harness.AssertEqual(m.Groups[1].Value, expected, "app.manifest identity vs app assembly version");
        });
    }

    // T58b: the harness entry point (Program.cs) must not hardcode any X.Y.Z version literal
    // in its banner; drift prevention is structural, and this test fails if a literal reappears.
    private static void T58_BannerSourceHasNoHardcodedVersion()
    {
        Harness.Run("T58", "Harness banner source contains no hardcoded version literal", () =>
        {
            var root = BuildInfo.FindSolutionRoot();
            var programCs = Path.Combine(root, "tests", "ABDiskAnalyzer.Tests", "Program.cs");
            Harness.Assert(File.Exists(programCs), "Program.cs not found in the tests project");
            var source = File.ReadAllText(programCs);
            foreach (var line in source.Split('\n'))
            {
                if (!line.Contains("Console.WriteLine") || !line.Contains("harness")) continue;
                Harness.Assert(!Regex.IsMatch(line, @"\d+\.\d+\.\d+"),
                    $"banner line hardcodes a version literal: <{line.Trim()}>");
                Harness.Assert(line.Contains("BuildInfo.BannerLine"),
                    $"banner line must use the shared BuildInfo provider: <{line.Trim()}>");
            }
        });
    }
}