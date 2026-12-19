<#
.SYNOPSIS
    STEP 69B.2 section 4: proves whether the ACTUAL v1.2.0 RELEASED updater
    implementation accepts the additional authenticated JSON fields (zipSha256 /
    zipSize) that ZIP-enabled releases add to the signed update manifest.

.DESCRIPTION
    This is a faithful historical-source test, never an assumption:

      1. The EXACT source bytes of the v1.2.0 updater's manifest parser are
         extracted from the historical release commit
         7085a129382fe567cf5e9c735fa6caa880ba2919 with `git cat-file blob`
         (raw bytes, byte-exact — no re-encoding).
      2. Those extracted historical files are compiled into a disposable net8.0
         console harness (the ONLY code compiled is the historical source plus a
         tiny test driver — no current-tree code participates).
      3. The harness feeds the historical parser:
           A. the exact historical v1.2.0 manifest field set (legacy)      -> must be accepted
           B. the same manifest PLUS zipSha256/zipSize (+ an unknown field) -> must be accepted
           C. a manifest with GARBAGE zip fields                           -> still accepted
              (documents that the v1.2.0 client does NOT validate them; field
              enforcement therefore lives in the release tooling and the
              server-side components, never assumed of the old client)
      4. Exit code 0 only when every check passes. Any extraction, build or
         tolerance failure is a hard failure (fail closed).

    The v1.2.0 client parses the manifest with System.Text.Json DEFAULT options,
    which ignore unmapped JSON members; this test proves that behaviour against
    the released source rather than relying on it.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-HistoricalUpdaterCompat.ps1
#>
[CmdletBinding()]
param(
    # The historical release commit that contains the v1.2.0 updater source.
    [string]$CommitHash = '7085a129382fe567cf5e9c735fa6caa880ba2919',

    # Repository root (defaults to the parent of the tools directory; resolved in
    # the script body because $PSScriptRoot is not available during param binding).
    [string]$RepoRoot = '',

    # Optional directory to KEEP the extracted historical source + harness in
    # (for inspection). When omitted a temp directory is used and removed.
    [string]$WorkDir = '',

    [switch]$KeepWork
)

$ErrorActionPreference = 'Stop'

function Fail([string]$message) {
    Write-Host "[FAIL] $message" -ForegroundColor Red
    exit 1
}

# ---------- 0. Preconditions ----------

$git = Get-Command git -ErrorAction SilentlyContinue
if (-not $git) { Fail 'git is required to extract the historical source bytes.' }

if (-not $RepoRoot) {
    if (-not $PSCommandPath) { Fail 'cannot determine the repository root (pass -RepoRoot explicitly).' }
    $RepoRoot = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
}
$repo = (Resolve-Path -LiteralPath $RepoRoot).Path
$gitArgs = @('-C', $repo)

# The commit must exist locally — fail closed, never skip silently.
# Native git invocations may write to stderr; under $ErrorActionPreference='Stop'
# Windows PowerShell 5.1 converts each native stderr line into a TERMINATING
# NativeCommandError, which would abort the script before the explicit
# fail-closed check below can run (HV2 observed exactly that). Relax EAP only
# around the native invocation, then branch on the exit code explicitly.
$ErrorActionPreference = 'Continue'
$null = & git @gitArgs rev-parse --verify "$CommitHash^{commit}" 2>$null
$revCode = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
if ($revCode -ne 0) {
    Fail ("historical commit {0} is not present in the local repository; the compatibility proof cannot run (fail closed)." -f $CommitHash)
}

$files = @(
    'src/ABDiskAnalyzer/Services/Updates/UpdateManifest.cs',
    'src/ABDiskAnalyzer/Services/Updates/UpdateConfiguration.cs',
    'src/ABDiskAnalyzer/Services/Updates/UpdateVersion.cs'
)

# ---------- 1. Extract the EXACT historical source bytes ----------

$work = if ($WorkDir) {
    New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
    (Resolve-Path -LiteralPath $WorkDir).Path
} else {
    (Join-Path ([System.IO.Path]::GetTempPath()) ('abda-histcompat-' + [Guid]::NewGuid().ToString('N')))
}
$srcDir = Join-Path $work 'historical-src'
New-Item -ItemType Directory -Path $srcDir -Force | Out-Null

$extracted = @{}
foreach ($f in $files) {
    $name = [System.IO.Path]::GetFileName($f)
    $out = Join-Path $srcDir $name
    # cmd redirection preserves the raw bytes exactly (no PowerShell re-encoding).
    $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/c', "git -C `"$repo`" cat-file blob `"$CommitHash`:$f`" > `"$out`"") `
        -NoNewWindow -Wait -PassThru
    if ($proc.ExitCode -ne 0) { Fail ("extraction of historical file {0} failed (git cat-file exit {1})." -f $f, $proc.ExitCode) }
    $len = (Get-Item -LiteralPath $out).Length
    if ($len -le 0) { Fail ("historical file {0} extracted as 0 bytes." -f $f) }
    $extracted[$f] = $out
    Write-Host ("[OK] Extracted historical bytes: {0} ({1} bytes)" -f $f, $len) -ForegroundColor Gray
}

# Informational: record whether these files still match HEAD (they are expected to be
# identical for the three parser files; this is recorded, never assumed).
# Same EAP relaxation as the preflight: native git stderr must never terminate the
# script under $ErrorActionPreference='Stop' before the checks below can run.
$ErrorActionPreference = 'Continue'
foreach ($f in $files) {
    $headBytes = & git @gitArgs show "HEAD:$f" 2>$null
    $histBytes = & git @gitArgs show "$CommitHash`:$f" 2>$null
    # Compare via git hash-object for byte exactness.
    $hHead = (& git @gitArgs hash-object --path $f -- $extracted[$f] 2>$null)
    $hHist = (& git @gitArgs rev-parse "$CommitHash`:$f" 2>$null)
    if ($hHead -eq $hHist) {
        Write-Host ("[INFO] {0}: historical blob == HEAD blob ({1})" -f [System.IO.Path]::GetFileName($f), $hHist.Substring(0, 12)) -ForegroundColor DarkGray
    } else {
        Write-Host ("[INFO] {0}: historical blob differs from HEAD ({1} vs {2}) — the HISTORICAL bytes are the authority for this proof." -f [System.IO.Path]::GetFileName($f), $hHist, $hHead) -ForegroundColor Yellow
    }
}
$ErrorActionPreference = 'Stop'

# ---------- 2. Disposable harness project (compiles ONLY the historical source) ----------

$projDir = Join-Path $work 'harness'
New-Item -ItemType Directory -Path $projDir -Force | Out-Null

$csproj = @'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <AssemblyName>HistoricalManifestCompat</AssemblyName>
    <RootNamespace>HistoricalManifestCompat</RootNamespace>
    <EnableDefaultCompileItems>false</EnableDefaultCompileItems>
  </PropertyGroup>
  <ItemGroup>
    <Compile Include="Program.cs" />
    <Compile Include="historical-src\UpdateManifest.cs" />
    <Compile Include="historical-src\UpdateConfiguration.cs" />
    <Compile Include="historical-src\UpdateVersion.cs" />
  </ItemGroup>
</Project>
'@
# The csproj references the extracted files by relative path.
$csprojPath = Join-Path $projDir 'HistoricalManifestCompat.csproj'
[System.IO.File]::WriteAllText($csprojPath, $csproj, (New-Object System.Text.UTF8Encoding($false)))

# Copy the extracted historical source next to the project at the relative path the
# csproj expects.
New-Item -ItemType Directory -Path (Join-Path $projDir 'historical-src') -Force | Out-Null
foreach ($f in $files) {
    Copy-Item -LiteralPath $extracted[$f] -Destination (Join-Path $projDir ('historical-src\' + [System.IO.Path]::GetFileName($f))) -Force
}

$program = @'
using System.Text;
using System.Text.Json;
using ABDiskAnalyzer.Services.Updates;

// STEP 69B.2 section 4: faithful historical-compatibility driver.
// Every check below runs against the v1.2.0 RELEASED parser source extracted
// byte-exactly from commit 7085a12 by the calling PowerShell script.
int failures = 0;

void Check(string name, bool ok, string detail)
{
    Console.WriteLine((ok ? "[OK] " : "[FAIL] ") + name + (detail.Length > 0 ? (" - " + detail) : ""));
    if (!ok) failures++;
}

// Base manifest template with the EXACT historical v1.2.0 field set. %TAIL% is the
// injection point for the optional authenticated ZIP fields (test variants).
const string Template = """
{
  "application": "AB Disk Analyzer",
  "version": "1.2.0",
  "releaseDate": "2026-12-16",
  "downloadUrl": "https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-win-x64-1.2.0.zip",
  "releaseNotesUrl": "https://abservers.com/releases/disk-analyzer/1.2.0",
  "sha256": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  "fileSize": 123456789,
  "mandatory": false,
  "changelog": ["First update-system release."]
  %TAIL%
}
""";

static string ManifestWithTail(string tail) => Template.Replace("  %TAIL%", tail);

var config = new UpdateConfiguration();

// A. Legacy v1.2.0 field set - the historical parser must accept it.
try
{
    var m = UpdateManifest.ParseJson(ManifestWithTail(""));
    var errors = m.Validate(config);
    Check("A. historical v1.2.0 parser accepts the legacy manifest field set", errors.Count == 0,
        errors.Count == 0 ? "0 validation errors" : string.Join("; ", errors));
}
catch (Exception ex)
{
    Check("A. historical v1.2.0 parser accepts the legacy manifest field set", false, ex.Message);
}

// B. Legacy field set PLUS the optional authenticated ZIP fields (plus an unrelated
//    unknown field to prove general unmapped-member tolerance). The released v1.2.0
//    client parses with System.Text.Json DEFAULT options, which ignore unmapped members.
try
{
    var tail = ",\n  \"zipSha256\": \"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB\",\n  \"zipSize\": 987654321,\n  \"zipDownloadUrl\": \"https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-win-x64-1.2.0.zip\"";
    var json = ManifestWithTail(tail);
    var m = UpdateManifest.ParseJson(json);
    var errors = m.Validate(config);
    Check("B. historical v1.2.0 parser TOLERATES additional zipSha256/zipSize (+ unknown) fields", errors.Count == 0,
        errors.Count == 0 ? "0 validation errors - additional fields are ignored, not rejected" : string.Join("; ", errors));

    // The tolerated fields are NOT surfaced by the historical parser (no mapping exists):
    // this is exactly why the new tooling validates them independently and why the old
    // client can never enforce them. Recorded as a fact, not a requirement.
    var raw = JsonSerializer.Deserialize<JsonElement>(json);
    Check("B2. additional fields remain in the raw bytes (the signature covers them)",
        raw.TryGetProperty("zipSha256", out _), "zipSha256 present in the raw JSON");
}
catch (Exception ex)
{
    Check("B. historical v1.2.0 parser TOLERATES additional zipSha256/zipSize (+ unknown) fields", false, ex.Message);
}

// C. Garbage ZIP field VALUES are also tolerated by the historical client (it never
//    maps them). This documents that ZIP-field enforcement must live in the NEW
//    tooling/server components - never assumed of the released v1.2.0 client.
try
{
    var tail = ",\n  \"zipSha256\": \"not-a-hash\",\n  \"zipSize\": -5";
    var m = UpdateManifest.ParseJson(ManifestWithTail(tail));
    var errors = m.Validate(config);
    Check("C. historical v1.2.0 parser tolerates malformed ZIP field values (documents non-enforcement)", errors.Count == 0,
        errors.Count == 0 ? "as expected - enforcement is a NEW-tooling responsibility" : string.Join("; ", errors));
}
catch (Exception ex)
{
    Check("C. historical v1.2.0 parser tolerates malformed ZIP field values", false, ex.Message);
}

// D. Negative control: the historical parser still REJECTS genuinely invalid legacy
//    fields (e.g. a bad application identity) - tolerance of extra fields must not
//    have weakened core validation.
try
{
    var bad = ManifestWithTail("").Replace("\"AB Disk Analyzer\"", "\"Wrong App\"");
    var m = UpdateManifest.ParseJson(bad);
    var errors = m.Validate(config);
    Check("D. historical v1.2.0 parser still rejects an invalid application identity", errors.Count > 0,
        errors.Count > 0 ? ("rejected: " + errors[0]) : "NOT rejected - unexpected");
}
catch (Exception ex)
{
    Check("D. historical v1.2.0 parser still rejects an invalid application identity", false, ex.Message);
}

Console.WriteLine(failures == 0 ? "HISTORICAL-COMPAT: PASS" : ("HISTORICAL-COMPAT: FAIL (" + failures + ")"));
return failures == 0 ? 0 : 1;
'@
$programPath = Join-Path $projDir 'Program.cs'
[System.IO.File]::WriteAllText($programPath, $program, (New-Object System.Text.UTF8Encoding($false)))

# ---------- 3. Build + run the historical harness ----------

$dotnet = Get-Command dotnet -ErrorAction SilentlyContinue
if (-not $dotnet) { Fail 'the .NET SDK (dotnet) is required to compile the historical source.' }

$buildLog = Join-Path $work 'build.log'
# NB: the redirection happens at the cmd.exe level, never via Start-Process
# -RedirectStandardOutput: the Roslyn build server (VBCSCompiler) grandchild
# process inherits the anonymous-pipe write handle that Start-Process creates,
# and Process.WaitForExit() then waits for a stream EOF that never arrives
# (observed deadlock — killing VBCSCompiler released the harness instantly).
# With cmd-level file redirection only file handles exist, so there is no
# pipe-EOF wait. EAP is relaxed only around the native invocation.
$ErrorActionPreference = 'Continue'
cmd.exe /c "dotnet build `"$csprojPath`" -c Release -v q --nologo > `"$buildLog`" 2>&1"
$buildExit = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
if ($buildExit -ne 0) {
    $txt = ''
    if (Test-Path $buildLog) { $txt = [System.IO.File]::ReadAllText($buildLog) }
    Fail ("the historical-source harness failed to build (exit {0}).{1}{2}" -f $buildExit, [Environment]::NewLine, $txt)
}
Write-Host '[OK] Historical-source harness built (only v1.2.0 source compiled).' -ForegroundColor Green

$runLog = Join-Path $work 'run.log'
# Same deadlock rationale as the build step: cmd-level file redirection, never
# Start-Process -RedirectStandardOutput (VBCSCompiler pipe-handle inheritance).
$ErrorActionPreference = 'Continue'
cmd.exe /c "dotnet run --project `"$csprojPath`" -c Release --no-build -v q --nologo > `"$runLog`" 2>&1"
$runExit = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
$runText = ''
if (Test-Path $runLog) { $runText = [System.IO.File]::ReadAllText($runLog) }
Write-Host $runText.TrimEnd()

if ($runExit -ne 0 -or $runText -notmatch 'HISTORICAL-COMPAT: PASS') {
    Fail ("the historical v1.2.0 updater does NOT accept the additional authenticated JSON fields (harness exit {0}). Do NOT adopt the ZIP fields into the production manifest contract until this is resolved." -f $runExit)
}

Write-Host ''
Write-Host '[OK] PROVEN: the v1.2.0 released updater (historical commit 7085a12) accepts additional' -ForegroundColor Green
Write-Host '     authenticated JSON fields (zipSha256/zipSize). ZIP-enabled manifests are backward' -ForegroundColor Green
Write-Host '     compatible with the released client. This is a proven fact, not an assumption.' -ForegroundColor Green

if (-not $KeepWork) {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
} else {
    Write-Host ("Work directory retained: {0}" -f $work) -ForegroundColor Gray
}
exit 0