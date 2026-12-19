<#
.SYNOPSIS
    Automation test harness for the AB Disk Analyzer release-management tools.

.DESCRIPTION
    Runs isolated, disposable tests of tools\Update-Version.ps1, Update-Changelog.ps1,
    Prepare-Release.ps1, Sign-PreparedRelease.ps1, Stage-Release.ps1 and
    Get-ReleaseStatus.ps1 using:
      * temporary fixture repositories (csproj / app.manifest / pending state / changelog);
      * a fully publishable fixture WPF-free console application (Product/Company metadata,
        win-x64 publish profile, embedded trust-key needle) for end-to-end preparation tests;
      * disposable in-memory RSA-3072 signing keys with keyOrigin="prod" (NEVER production keys);
      * a MOCKED production baseline served over file:/// URLs (deterministic, offline, no
        network dependency) - every tool accepts -ProductionManifestUrl / -ProductionSignatureUrl
        seams, so baseline authentication is exercised cryptographically without touching
        production infrastructure;
      * a MOCKED sftp (stub-sftp.ps1 generated into a temp folder at runtime) implementing
        put/rename/get/rm/ls -l with failure modes (fail-put, truncate-put, corrupt-put,
        fail-rename, fail-rename-partial [STUB_SFTP_FAIL_RENAME_AT], fail-put-final
        [STUB_SFTP_FAIL_PUT_FINAL_LEAF]; modes combine comma-separated) and per-test
        isolated remote roots.

    Hard rules honoured by this harness:
      * never accesses production private signing keys;
      * never requests, collects, displays or stores any password;
      * never uploads to the web server (the sftp stub is local);
      * never creates production DEPLOY / VALIDATE / DEPLOY-DRYRUN triggers on a server;
      * never signs, publishes, merges, tags or changes version state of the real repo.

    Exit code: 0 = no test FAILED; 1 = >=1 FAIL.

.EXAMPLE
    .\tools\Test-ReleaseAutomation.ps1
    .\tools\Test-ReleaseAutomation.ps1 -Filter Version
#>
[CmdletBinding()]
param(
    [string]$Filter = ''
)

. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')
. (Join-Path $PSScriptRoot 'UpdateSigningCommon.ps1')
$ErrorActionPreference = 'Continue'

$script:Results = New-Object System.Collections.Generic.List[object]
$fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-relauto-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixtureRoot | Out-Null

# ---------- harness helpers ----------------------------------------------------------------------------------

function Add-Result([string]$Name, [string]$Status, [string]$Detail) {
    $script:Results.Add([pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail })
    $colors = @{ 'PASS' = 'Green'; 'FAIL' = 'Red'; 'UNKNOWN' = 'Yellow'; 'SKIPPED' = 'Gray' }
    $c = $colors[$Status]; if (-not $c) { $c = 'White' }
    Write-Host ("[{0}] {1}" -f $Status, $Name) -ForegroundColor $c
    if ($Detail) { Write-Host ("       {0}" -f $Detail) -ForegroundColor DarkGray }
}

function Invoke-Tool([string]$ToolName, [string[]]$ToolArgs, [string[]]$StdinLines = $null) {
    # Default stdin: a single empty line. Piped stdin makes Read-Host deterministic - an
    # empty line yields '' immediately (never hangs), so interactive gates are testable
    # without a console. Pass explicit lines ('APPROVE'/'WRONG'/'SIGN') to drive prompts.
    $toolPath = Join-Path $PSScriptRoot $ToolName
    if ($null -eq $StdinLines) { $StdinLines = @('') }
    $out = $StdinLines | & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $toolPath @ToolArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Exit = $code; Output = (@($out) -join "`r`n") }
}

function New-FixtureRepo([string]$Name, [string]$Version = '1.2.0', [string]$PendingVersion = '', [string]$Classification = 'minor') {
    $root = Join-Path $fixtureRoot $Name
    New-Item -ItemType Directory -Path (Join-Path $root 'src\ABDiskAnalyzer') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'tools') -Force | Out-Null
    $asm = $Version + '.0'
    $csproj = @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0-windows</TargetFramework>
    <Version>$Version</Version>
    <FileVersion>$asm</FileVersion>
    <AssemblyVersion>$asm</AssemblyVersion>
  </PropertyGroup>
</Project>
"@
    [System.IO.File]::WriteAllText((Join-Path $root 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'), $csproj, (New-Object System.Text.UTF8Encoding($false)))
    $manifest = @"
<?xml version="1.0" encoding="utf-8"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity version="$asm" name="ABDiskAnalyzer.app" />
</assembly>
"@
    [System.IO.File]::WriteAllText((Join-Path $root 'src\ABDiskAnalyzer\app.manifest'), $manifest, (New-Object System.Text.UTF8Encoding($false)))
    $pv = if ($PendingVersion) { $PendingVersion } else { $Version }
    $state = [pscustomobject]@{
        schemaVersion             = 1
        pendingVersion            = $pv
        classification            = $Classification
        baselineProductionVersion = '1.1.0'
        lastUpdatedUtc            = ''
        notes                    = 'automation fixture'
    }
    Write-TextNoBom -Path (Join-Path $root 'tools\pending-release.json') -Text ($state | ConvertTo-Json)
    return $root
}

function Get-FixtureCommonArgs([string]$Root) {
    return @(
        '-ProjectRoot', $Root,
        '-PendingStatePath', (Join-Path $Root 'tools\pending-release.json'),
        '-ProductionManifestUrl', 'https://127.0.0.1:9/latest.json',
        '-ProductionSignatureUrl', 'https://127.0.0.1:9/latest.json.sig'
    )
}

function Get-FixtureBaselineArgs([string]$Root, $SigningFixture, $Baseline) {
    return @(
        '-ProjectRoot', $Root,
        '-PendingStatePath', (Join-Path $Root 'tools\pending-release.json'),
        '-ProductionManifestUrl', $Baseline.ManifestUrl,
        '-ProductionSignatureUrl', $Baseline.SignatureUrl,
        '-TrustKeyPath', $SigningFixture.TrustKeyPath
    )
}

function Read-FixtureVersion([string]$Root) {
    $text = [System.IO.File]::ReadAllText((Join-Path $Root 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'))
    if ($text -match '<Version>([^<]+)</Version>') { return $Matches[1] }
    return ''
}

function Read-FixtureManifestVersion([string]$Root) {
    $text = [System.IO.File]::ReadAllText((Join-Path $Root 'src\ABDiskAnalyzer\app.manifest'))
    if ($text -match '<assemblyIdentity\s+version="([^"]+)"') { return $Matches[1] }
    return ''
}

function Read-FixturePendingVersion([string]$Root) {
    $text = [System.IO.File]::ReadAllText((Join-Path $Root 'tools\pending-release.json'))
    try { return ([string]($text | ConvertFrom-Json).pendingVersion) } catch { return '' }
}

function Read-FixturePendingClassification([string]$Root) {
    $text = [System.IO.File]::ReadAllText((Join-Path $Root 'tools\pending-release.json'))
    try { return ([string]($text | ConvertFrom-Json).classification) } catch { return '' }
}

# Disposable RSA-3072 key pair with keyOrigin="prod" (the tools fail closed on any
# non-production trust material, so fixtures must present production-origin keys to be
# accepted - they are disposable, in-memory and NEVER production keys). Also provides a
# KeysDir layout matching %LOCALAPPDATA%\ABServers\SigningKeys\DiskAnalyzer so the
# sign-gate tests exercise the real key-location contract (existence-only check).
function New-DisposableSigningFixture([string]$Name) {
    $dir = Join-Path $fixtureRoot $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $csp = [System.Security.Cryptography.RSA]::Create(3072)
    try {
        # includePrivateKey:=$true - the fixture signs with the private half; the public
        # trust key (SPKI built from N/E only) is exported separately below.
        $parameters = $csp.ExportParameters($true)
    }
    finally { $csp.Dispose() }
    $rsa = New-Object System.Security.Cryptography.RSACng
    $rsa.ImportParameters($parameters)
    $spki = New-SpkiDer -Parameters $parameters
    $spkiB64 = [Convert]::ToBase64String($spki)
    $trustXml = ('<?xml version="1.0" encoding="utf-8"?><UpdateTrustKey keyOrigin="prod"><PublicKey>' + $spkiB64 + '</PublicKey></UpdateTrustKey>')
    $trustPath = Join-Path $dir 'update-trust-key.xml'
    Write-TextNoBom -Path $trustPath -Text $trustXml
    $keysDir = Join-Path $dir 'keys'
    New-Item -ItemType Directory -Path $keysDir -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $keysDir 'ABDiskAnalyzer-Production.abkey'), 'DISPOSABLE TEST PLACEHOLDER - NOT production key material', (New-Object System.Text.UTF8Encoding($false)))
    Copy-Item -LiteralPath $trustPath -Destination (Join-Path $keysDir 'update-trust-key.xml') -Force
    $fp = Get-SpkiFingerprintHex -SpkiBase64 $spkiB64
    return [pscustomobject]@{
        Rsa = $rsa; TrustKeyPath = $trustPath; Dir = $dir; KeysDir = $keysDir
        SpkiBase64 = $spkiB64; Fingerprint = $fp; Parameters = $parameters
    }
}

# Mocked production baseline: a manifest satisfying the FULL Test-UpdateManifest contract,
# signed with the fixture private key, served over file:/// URLs through the tools'
# -ProductionManifestUrl / -ProductionSignatureUrl seams. Deterministic and offline.
function New-MockProductionBaseline([string]$Name, $SigningFixture, [string]$Version, [string]$DownloadUrl = '', [string]$NotesUrl = '', [string]$ZipUrl = '', [switch]$RealExe) {
    $dir = Join-Path $fixtureRoot ('baseline-' + $Name)
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    # Optional URL overrides let contract-row tests place the manifest URLs on a seam
    # trusted host (e.g. 127.0.0.1 with -TrustedHosts). Defaults are unchanged.
    $downloadUrl = if ($DownloadUrl) { $DownloadUrl } else { $ReleaseConfig.DownloadUrlFormat.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $Version) }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    # Step 69A.1: -RealExe writes a deterministic real executable whose true SHA-256 and
    # size become the manifest contract values, and switches downloadUrl to a file:/// seam
    # so the full download + ZIP verification paths execute fully offline.
    $exePath = ''; $exeUrl = ''; $fileSize = 1024
    if ($RealExe) {
        $exePath = Join-Path $dir ('{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, $Version)
        $exeBytes = New-Object byte[] 4096
        for ($i = 0; $i -lt 4096; $i++) { $exeBytes[$i] = [byte](($i * 37 + 11) % 256) }
        [System.IO.File]::WriteAllBytes($exePath, $exeBytes)
        $downloadUrl = 'file:///' + ($exePath -replace '\\', '/')
        try { $hashBytes = $sha.ComputeHash($exeBytes) } finally { $sha.Dispose() }
        $fileSize = $exeBytes.Length
        $exeUrl = 'file:///' + ($exePath -replace '\\', '/')
    } else {
        try { $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Version)) } finally { $sha.Dispose() }
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $hashBytes) { [void]$sb.Append($b.ToString('x2')) }
    $manifest = [ordered]@{
        application     = $ReleaseConfig.AppName
        version         = $Version
        releaseDate     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        downloadUrl     = $downloadUrl
        releaseNotesUrl = $(if ($NotesUrl) { $NotesUrl } else { $ReleaseConfig.ReleaseNotesUrl })
        sha256          = $sb.ToString()
        fileSize        = $fileSize
        mandatory       = $false
        changelog       = @('mock production baseline entry')
    }
    # Step 69A.1: an optional zipDownloadUrl field exercises the canonical portable ZIP
    # verification path offline (the field is additive; older manifests without it are
    # handled by Test-ProductionRelease falling back to the canonical template only
    # outside seam mode).
    if ($ZipUrl) { $manifest['zipDownloadUrl'] = $ZipUrl }
    $manifestPath = Join-Path $dir 'latest.json'
    Write-TextNoBom -Path $manifestPath -Text ($manifest | ConvertTo-Json -Depth 5)
    $bytes = [System.IO.File]::ReadAllBytes($manifestPath)
    $sigBytes = $SigningFixture.Rsa.SignData($bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
    $sigPath = Join-Path $dir 'latest.json.sig'
    [System.IO.File]::WriteAllText($sigPath, [Convert]::ToBase64String($sigBytes), (New-Object System.Text.UTF8Encoding($false)))
    return [pscustomobject]@{
        Dir = $dir; ManifestPath = $manifestPath; SignaturePath = $sigPath; Version = $Version
        ManifestUrl  = 'file:///' + ($manifestPath -replace '\\', '/')
        SignatureUrl = 'file:///' + ($sigPath -replace '\\', '/')
        ExePath = $exePath; ExeUrl = $exeUrl; ZipUrl = $ZipUrl
    }
}

# A fully publishable fixture application repository: consistent versions, Product/Company
# metadata, an embedded trust-key needle, a win-x64 publish profile mirroring the real one,
# a console test project (ABDA_FIXTURE_TESTS_FAIL=1 forces a failing run), a CHANGELOG with
# the release section and a pending-release state. No .git => git checks not applicable.
function New-PublishableFixtureApp([string]$Name, [string]$Version, $SigningFixture) {
    $root = Join-Path $fixtureRoot $Name
    $appDir = Join-Path $root 'src\ABDiskAnalyzer'
    New-Item -ItemType Directory -Path $appDir -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $appDir 'Properties\PublishProfiles') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'tests\ABDiskAnalyzer.Tests') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'tools') -Force | Out-Null
    $asm = $Version + '.0'
    $csproj = @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0-windows</TargetFramework>
    <Version>$Version</Version>
    <FileVersion>$asm</FileVersion>
    <AssemblyVersion>$asm</AssemblyVersion>
    <Product>AB Disk Analyzer</Product>
    <Company>ABServers</Company>
    <AssemblyName>ABDiskAnalyzer</AssemblyName>
  </PropertyGroup>
  <ItemGroup>
    <EmbeddedResource Include="trust-spki.txt" />
  </ItemGroup>
</Project>
"@
    Write-TextNoBom -Path (Join-Path $appDir 'ABDiskAnalyzer.csproj') -Text $csproj
    $program = @'
using System.Threading;
namespace ABDiskAnalyzerFixture
{
    public static class Program
    {
        public static void Main()
        {
            Thread.Sleep(Timeout.Infinite);
        }
    }
}
'@
    Write-TextNoBom -Path (Join-Path $appDir 'Program.cs') -Text $program
    Write-TextNoBom -Path (Join-Path $appDir 'trust-spki.txt') -Text $SigningFixture.SpkiBase64
    $pubxml = @"
<?xml version="1.0" encoding="utf-8"?>
<Project ToolsVersion="4.0" xmlns="http://schemas.microsoft.com/developer/msbuild/2003">
  <PropertyGroup>
    <Configuration>Release</Configuration>
    <Platform>x64</Platform>
    <TargetFramework>net8.0-windows</TargetFramework>
    <RuntimeIdentifier>win-x64</RuntimeIdentifier>
    <SelfContained>true</SelfContained>
    <PublishSingleFile>true</PublishSingleFile>
    <IncludeNativeLibrariesForSelfExtract>true</IncludeNativeLibrariesForSelfExtract>
    <EnableCompressionInSingleFile>true</EnableCompressionInSingleFile>
    <PublishTrimmed>false</PublishTrimmed>
    <DebugType>embedded</DebugType>
    <SatelliteResourceLanguages>en</SatelliteResourceLanguages>
  </PropertyGroup>
</Project>
"@
    Write-TextNoBom -Path (Join-Path $appDir 'Properties\PublishProfiles\win-x64.pubxml') -Text $pubxml
    $appManifest = @"
<?xml version="1.0" encoding="utf-8"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity version="$asm" name="ABDiskAnalyzer.app" />
</assembly>
"@
    Write-TextNoBom -Path (Join-Path $appDir 'app.manifest') -Text $appManifest
    $testsCsproj = @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
  </PropertyGroup>
</Project>
"@
    Write-TextNoBom -Path (Join-Path $root 'tests\ABDiskAnalyzer.Tests\ABDiskAnalyzer.Tests.csproj') -Text $testsCsproj
    $testsProgram = @'
using System;
namespace ABDiskAnalyzer.Tests
{
    public static class Program
    {
        public static void Main()
        {
            if (Environment.GetEnvironmentVariable("ABDA_FIXTURE_TESTS_FAIL") == "1")
            {
                Console.WriteLine("Passed: 0 / Failed: 1 / Skipped: 0");
                Environment.Exit(1);
            }
            Console.WriteLine("Passed: 3 / Failed: 0 / Skipped: 0");
        }
    }
}
'@
    Write-TextNoBom -Path (Join-Path $root 'tests\ABDiskAnalyzer.Tests\Program.cs') -Text $testsProgram
    $changelog = "# CHANGELOG`r`n`r`n## $Version - 2026-12-17`r`n`r`n### Added`r`n- fixture release entry alpha`r`n- fixture release entry beta`r`n"
    Write-TextNoBom -Path (Join-Path $root 'CHANGELOG.md') -Text $changelog
    $state = [pscustomobject]@{
        schemaVersion             = 1
        pendingVersion            = $Version
        classification            = 'minor'
        baselineProductionVersion = '1.1.0'
        lastUpdatedUtc            = ''
        notes                    = 'automation fixture'
    }
    Write-TextNoBom -Path (Join-Path $root 'tools\pending-release.json') -Text ($state | ConvertTo-Json)
    return $root
}

function New-SignedCandidateFixture([string]$Root, [string]$Version, $SigningFixture, [string]$ExeContent = 'disposable test executable bytes') {
    $candidate = Join-Path $Root $Version
    New-Item -ItemType Directory -Path $candidate -Force | Out-Null
    $exePath = Join-Path $candidate ("{0}-{1}.exe" -f $ReleaseConfig.ExecutableBaseName, $Version)
    [System.IO.File]::WriteAllBytes($exePath, [System.Text.Encoding]::ASCII.GetBytes($ExeContent))
    $sha = (Get-Sha256Hex $exePath)
    $downloadUrl = $ReleaseConfig.DownloadUrlFormat.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $Version)
    $manifest = [ordered]@{
        application     = $ReleaseConfig.AppName
        version         = $Version
        releaseDate     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        downloadUrl     = $downloadUrl
        releaseNotesUrl = $ReleaseConfig.ReleaseNotesUrl
        sha256          = $sha
        fileSize        = (Get-Item -LiteralPath $exePath).Length
        mandatory       = $false
        changelog       = @('automation fixture entry')
    }
    $manifestPath = Join-Path $candidate 'latest.json'
    $text = ($manifest | ConvertTo-Json -Depth 5)
    Write-TextNoBom -Path $manifestPath -Text $text
    if ($null -ne $SigningFixture) {
        $bytes = [System.IO.File]::ReadAllBytes($manifestPath)
        $sigBytes = $SigningFixture.Rsa.SignData($bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
        [System.IO.File]::WriteAllText((Join-Path $candidate 'latest.json.sig'), [Convert]::ToBase64String($sigBytes), (New-Object System.Text.UTF8Encoding($false)))
    }
    return $candidate
}

# Mocked sftp: a local stub implementing put/rename/get/rm/ls -l against per-test
# isolated directory trees. Modes (comma-separated to combine): normal | fail-put |
# truncate-put | corrupt-put | fail-rename | fail-rename-partial | fail-put-final |
# fail-ls-dir | timeout-ls-dir | junk-ls-dir | corrupt-final | winopenssh-ls |
# size-final | fail-rm | badpath-ls | dup-ls | bad-echo-ls.
# fail-rename-partial fails the Nth-and-later rename of each batch (N from
# STUB_SFTP_FAIL_RENAME_AT; unset/invalid fails ALL renames - fail closed).
# fail-put-final fails every put whose REMOTE target leaf is listed in
# STUB_SFTP_FAIL_PUT_FINAL_LEAF (comma-separated leaf names).
# Directory-LISTING failure-injection modes (they affect only CONTAINER-target ls):
# fail-ls-dir fails every container listing (exit 1); timeout-ls-dir sleeps then
# fails every container listing; junk-ls-dir prints an unparseable line but exits 0
# (the CALLER must fail closed); STUB_SFTP_FAIL_LS_AT=N fails the Nth-and-later
# container listing (counter persisted in a file across stub invocations).
# corrupt-final flips the last byte of every rename OUTPUT (sizes unchanged), so the
# final download-back hash verification fails while size verification passes.
# winopenssh-ls makes EVERY ls -l (file and container targets) print the Windows
# OpenSSH client shape: an 'sftp>' command echo, masked permissions (-rw-******),
# '?' link counts, numeric uid/gid, ABSOLUTE remote paths, 'Dec 17 11:09' dates,
# and a final 'sftp> bye' echo - the shared parser must normalize all of it.
# size-final appends one byte to every rename OUTPUT, so the final SIZE verification
# fails (after successful renames) while hashes would still pass.
# fail-rm fails every rm command (exit 1), so recovery removal confirmations must
# report the files as still PRESENT (UNRESOLVED), never as removed.
# badpath-ls prints listing lines with FOREIGN (/etc/passwd) and TRAVERSAL
# (../evil) paths but exits 0 (the CALLER must fail closed).
# dup-ls prints the SAME entry twice (ambiguous duplicate names); exits 0 (the
# CALLER must fail closed rather than trust an ambiguous listing).
# bad-echo-ls prints an UNRECOGNIZED command echo ('sftp> rm ...' - a command
# this tool never issues as an echo); exits 0 (the CALLER must fail closed: only
# echoes of the commands the tool itself issues may be ignored).
# Normal-mode rename is POSIX-overwrite (copy + delete) so repeated staging works.
# Every batch line is appended to the log for ordering assertions.
function New-SftpStub {
    $stubDir = Join-Path $fixtureRoot 'stub'
    New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
    $remoteRoot = Join-Path $stubDir 'remote'
    New-Item -ItemType Directory -Path $remoteRoot -Force | Out-Null
    $stubPath = Join-Path $stubDir 'stub-sftp.ps1'
    $code = @'
param([string]$b, [string]$target)
$ErrorActionPreference = 'Continue'
$root = $env:STUB_SFTP_ROOT
$modes = @(($env:STUB_SFTP_MODE -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$log  = $env:STUB_SFTP_LOG
$fail = 0
$failAt = 0
if ($env:STUB_SFTP_FAIL_RENAME_AT) { [void][int]::TryParse($env:STUB_SFTP_FAIL_RENAME_AT, [ref]$failAt) }
$failFinalLeaves = @()
if ($env:STUB_SFTP_FAIL_PUT_FINAL_LEAF) {
    $failFinalLeaves = @(($env:STUB_SFTP_FAIL_PUT_FINAL_LEAF -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
$failLsAt = 0
if ($env:STUB_SFTP_FAIL_LS_AT) { [void][int]::TryParse($env:STUB_SFTP_FAIL_LS_AT, [ref]$failLsAt) }
$lsCounterFile = $env:STUB_SFTP_LS_COUNTER
$renameSeen = 0
$winMode = $modes -contains 'winopenssh-ls'
function Map-Remote([string]$remote) {
    $rel = $remote.TrimStart('/') -replace '/', '\'
    return (Join-Path $root $rel)
}
function Show-RemotePath([string]$localPath) {
    # Inverse of Map-Remote: rebuild the ABSOLUTE remote path for display.
    $rel = $localPath.Substring($root.Length).TrimStart('\')
    return ('/' + ($rel -replace '\\', '/'))
}
function Write-RemoteBytes([string]$src, [string]$dst) {
    $parent = Split-Path -Parent $dst
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $bytes = [System.IO.File]::ReadAllBytes($src)
    if (($modes -contains 'truncate-put') -and $bytes.Length -gt 0) {
        $half = [int]($bytes.Length / 2)
        if ($half -lt 1) { $half = 1 }
        $bytes = $bytes[0..($half - 1)]
    }
    [System.IO.File]::WriteAllBytes($dst, $bytes)
    if ($modes -contains 'corrupt-put') {
        $b2 = [System.IO.File]::ReadAllBytes($dst)
        if ($b2.Length -gt 0) { $b2[$b2.Length - 1] = ($b2[$b2.Length - 1] -bxor 0xFF); [System.IO.File]::WriteAllBytes($dst, $b2) }
    }
}
$lines = @()
if (Test-Path -LiteralPath $b -PathType Leaf) { $lines = @(Get-Content -LiteralPath $b) }
foreach ($line in $lines) {
    $line = $line.Trim()
    if (-not $line) { continue }
    if ($log) { Add-Content -LiteralPath $log -Value $line -Encoding ascii }
    if ($line -match '^put\s+"([^"]+)"\s+"([^"]+)"$') {
        if ($modes -contains 'fail-put') { $fail = 1; continue }
        $remoteLeaf = (@($Matches[2] -split '/') | Select-Object -Last 1)
        if ($failFinalLeaves -contains $remoteLeaf) { $fail = 1; continue }
        Write-RemoteBytes $Matches[1] (Map-Remote $Matches[2])
    }
    elseif ($line -match '^rename\s+"([^"]+)"\s+"([^"]+)"$') {
        $renameSeen++
        $blockRename = $false
        if ($modes -contains 'fail-rename') { $blockRename = $true }
        if ($modes -contains 'fail-rename-partial') {
            if ($failAt -ge 1) { if ($renameSeen -ge $failAt) { $blockRename = $true } }
            else { $blockRename = $true }
        }
        if ($blockRename) { $fail = 1; continue }
        $old = Map-Remote $Matches[1]; $new = Map-Remote $Matches[2]
        if (-not (Test-Path -LiteralPath $old -PathType Leaf)) { $fail = 1; continue }
        $parent = Split-Path -Parent $new
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $old -Destination $new -Force
        Remove-Item -LiteralPath $old -Force
        if ($modes -contains 'corrupt-final') {
            $nb = [System.IO.File]::ReadAllBytes($new)
            if ($nb.Length -gt 0) { $nb[$nb.Length - 1] = ($nb[$nb.Length - 1] -bxor 0xFF); [System.IO.File]::WriteAllBytes($new, $nb) }
        }
        if ($modes -contains 'size-final') {
            # Append one byte so the final SIZE verification fails while hashes would pass.
            $nb = [System.IO.File]::ReadAllBytes($new)
            $padded = New-Object byte[] ($nb.Length + 1)
            [Array]::Copy($nb, $padded, $nb.Length)
            [System.IO.File]::WriteAllBytes($new, $padded)
        }
    }
    elseif ($line -match '^get\s+"([^"]+)"\s+"([^"]+)"$') {
        $src = Map-Remote $Matches[1]; $dst = $Matches[2]
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { $fail = 1; continue }
        $parent = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $src -Destination $dst -Force
    }
    elseif ($line -match '^rm\s+"([^"]+)"$') {
        $p = Map-Remote $Matches[1]
        if ($modes -contains 'fail-rm') { $fail = 1; continue }
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { $fail = 1; continue }
        Remove-Item -LiteralPath $p -Force
    }
    elseif ($line -match '^mkdir\s+"([^"]+)"$') {
        # Faithful sftp semantics: mkdir of an EXISTING directory fails (the real
        # client returns an error); the tools ignore this expected exit code.
        $p = Map-Remote $Matches[1]
        if (Test-Path -LiteralPath $p -PathType Container) { $fail = 1 }
        else { try { New-Item -ItemType Directory -Path $p -Force | Out-Null } catch { $fail = 1 } }
    }
    elseif ($line -match '^ls -l\s+"([^"]+)"$') {
        $p = Map-Remote $Matches[1]
        if ($winMode) { Write-Output ('sftp> ls -l ' + $Matches[1]) }
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            $fi = Get-Item -LiteralPath $p
            if ($winMode) {
                Write-Output ('-rw-******    ? 1001 1001 ' + $fi.Length + ' Dec 17 11:09 ' + (Show-RemotePath $p))
            } else {
                Write-Output ('-rw-r--r-- 1 stub stub ' + $fi.Length + ' Dec 17 00:00 ' + $fi.Name)
            }
        }
        elseif (Test-Path -LiteralPath $p -PathType Container) {
            # Directory-listing failure-injection modes (container targets only;
            # file-target ls above is never affected by these modes).
            $blockLs = $false
            if (($modes -contains 'fail-ls-dir') -or ($modes -contains 'timeout-ls-dir')) { $blockLs = $true }
            if (-not $blockLs -and $failLsAt -ge 1) {
                $count = 0
                if ($lsCounterFile -and (Test-Path -LiteralPath $lsCounterFile -PathType Leaf)) {
                    $txt = ([System.IO.File]::ReadAllText($lsCounterFile)).Trim()
                    [void][int]::TryParse($txt, [ref]$count)
                }
                $count++
                if ($lsCounterFile) { [System.IO.File]::WriteAllText($lsCounterFile, [string]$count) }
                if ($count -ge $failLsAt) { $blockLs = $true }
            }
            if ($blockLs) {
                if ($modes -contains 'timeout-ls-dir') { Start-Sleep -Milliseconds 300 }
                $fail = 1
            }
            elseif ($modes -contains 'junk-ls-dir') {
                # Exit stays 0: unparseable output must fail CLOSED in the caller.
                Write-Output 'LS-OUTPUT-CORRUPTED-DO-NOT-TRUST'
            }
            elseif ($modes -contains 'badpath-ls') {
                # Exit stays 0: foreign paths and traversal must fail CLOSED in the caller.
                Write-Output '-rw-******    ? 1001 1001 10 Dec 17 11:09 /etc/passwd'
                Write-Output '-rw-******    ? 1001 1001 10 Dec 17 11:09 /staging/disk-analyzer/../evil.exe'
                Write-Output '-rw-******    ? 1001 1001 10 Dec 17 11:09 /staging/disk-analyzer/ABDiskAnalyzer-1.2.0.exe'
            }
            elseif ($modes -contains 'dup-ls') {
                # Exit stays 0: AMBIGUOUS duplicate entries must fail CLOSED in the caller.
                Write-Output '-rw-r--r-- 1 stub stub 10 Dec 17 00:00 ABDiskAnalyzer-1.2.0.exe'
                Write-Output '-rw-r--r-- 1 stub stub 10 Dec 17 00:00 ABDiskAnalyzer-1.2.0.exe'
            }
            elseif ($modes -contains 'bad-echo-ls') {
                # Exit stays 0: an echo of a command the tool NEVER issues must fail
                # CLOSED in the caller (only recognized echoes of the tool's own
                # commands may be ignored).
                Write-Output 'sftp> rm /staging/disk-analyzer/VALIDATE'
            }
            else {
                foreach ($child in @(Get-ChildItem -LiteralPath $p -Force)) {
                    if ($winMode) {
                        $rpath = Show-RemotePath (Join-Path $p $child.Name)
                        if ($child.PSIsContainer) { Write-Output ('drwx------    ? 1001 1001 0 Dec 17 11:09 ' + $rpath) }
                        else { Write-Output ('-rw-******    ? 1001 1001 ' + $child.Length + ' Dec 17 11:09 ' + $rpath) }
                    }
                    elseif ($child.PSIsContainer) { Write-Output ('drwxr-xr-x 1 stub stub 0 Dec 17 00:00 ' + $child.Name) }
                    else { Write-Output ('-rw-r--r-- 1 stub stub ' + $child.Length + ' Dec 17 00:00 ' + $child.Name) }
                }
            }
        }
        else { $fail = 1 }
    }
    else { $fail = 1 }
}
if ($winMode) { Write-Output 'sftp> bye' }
exit $fail
'@
    [System.IO.File]::WriteAllText($stubPath, $code, (New-Object System.Text.UTF8Encoding($false)))
    $env:STUB_SFTP_ROOT = $remoteRoot
    $env:STUB_SFTP_MODE = 'normal'
    $env:STUB_SFTP_LOG = ''
    return [pscustomobject]@{ StubPath = $stubPath; RemoteRoot = $remoteRoot }
}

function Set-StubEnv([string]$Mode, [string]$Root, [string]$Log, [int]$FailRenameAt = 0, [string]$FailPutFinalLeaves = '', [int]$FailLsAt = 0) {
    if ($Root) {
        if (-not (Test-Path -LiteralPath $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }
        $env:STUB_SFTP_ROOT = $Root
    }
    $env:STUB_SFTP_MODE = $Mode
    $env:STUB_SFTP_LOG = $Log
    # Failure-injection knobs (empty = disabled). These persist for every stub invocation
    # in the process, so tests MUST reset them via Set-StubEnv in a finally block.
    $env:STUB_SFTP_FAIL_RENAME_AT = if ($FailRenameAt -ge 1) { [string]$FailRenameAt } else { '' }
    $env:STUB_SFTP_FAIL_PUT_FINAL_LEAF = $FailPutFinalLeaves
    # Container-listing failure knob: FailLsAt >= 1 makes the Nth-and-later container
    # listing fail. The counter is persisted in a per-process file so it survives across
    # separate stub invocations; it is reset here whenever the knob is (re)set.
    $counterFile = Join-Path $fixtureRoot 'stub-ls-counter.txt'
    if ($FailLsAt -ge 1) {
        $env:STUB_SFTP_FAIL_LS_AT = [string]$FailLsAt
        $env:STUB_SFTP_LS_COUNTER = $counterFile
        [System.IO.File]::WriteAllText($counterFile, '0')
    }
    else {
        $env:STUB_SFTP_FAIL_LS_AT = ''
        $env:STUB_SFTP_LS_COUNTER = ''
        try { Remove-Item -LiteralPath $counterFile -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Get-StubStagedDir {
    $rel = $ReleaseConfig.RemoteStagingDir.TrimStart('/') -replace '/', '\'
    return (Join-Path $env:STUB_SFTP_ROOT $rel)
}

# ---------- test runner ----------------------------------------------------------------------------------------

function Invoke-Test([string]$Name, [scriptblock]$Body) {
    if ($Filter -and ($Name -notlike "*$Filter*")) { return }
    Write-Host ''
    Write-Host ("--- {0} ---" -f $Name)
    try {
        $result = & $Body
        Add-Result $Name $result.Status $result.Detail
    }
    catch {
        Add-Result $Name 'FAIL' ("harness exception: " + $_.Exception.Message)
    }
}
# ---------- versioning tests (Update-Version.ps1) ----------------------------------------------------------------

Invoke-Test 'V1 auto-patch floor retains pending version' {
    $fx = New-FixtureRepo 'v1' -Version '1.2.0' -PendingVersion '1.2.0'
    $args = @(Get-FixtureCommonArgs $fx) + @('-ChangeType', 'Patch')
    $r = Invoke-Tool 'Update-Version.ps1' $args
    $ok = ($r.Exit -eq 0) -and ((Read-FixtureVersion $fx) -eq '1.2.0') -and ((Read-FixturePendingVersion $fx) -eq '1.2.0')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'patch floor retained 1.2.0 (no downgrade/no duplicate increment)' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}; pending {2}" -f $r.Exit, (Read-FixtureVersion $fx), (Read-FixturePendingVersion $fx)) }
}

Invoke-Test 'V2 explicit target version applied consistently' {
    $fx = New-FixtureRepo 'v2' -Version '1.2.0' -PendingVersion '1.2.0'
    $args = @(Get-FixtureCommonArgs $fx) + @('-TargetVersion', '1.3.0')
    $r = Invoke-Tool 'Update-Version.ps1' $args
    $ok = ($r.Exit -eq 0) -and ((Read-FixtureVersion $fx) -eq '1.3.0') -and ((Read-FixtureManifestVersion $fx) -eq '1.3.0.0') -and ((Read-FixturePendingVersion $fx) -eq '1.3.0')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'csproj 1.3.0 / manifest 1.3.0.0 / pending 1.3.0' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}; manifest {2}; pending {3}" -f $r.Exit, (Read-FixtureVersion $fx), (Read-FixtureManifestVersion $fx), (Read-FixturePendingVersion $fx)) }
}

Invoke-Test 'V3 downgrade refused' {
    $fx = New-FixtureRepo 'v3' -Version '1.2.0' -PendingVersion '1.2.0'
    $args = @(Get-FixtureCommonArgs $fx) + @('-TargetVersion', '1.0.0')
    $r = Invoke-Tool 'Update-Version.ps1' $args
    $ok = ($r.Exit -ne 0) -and ((Read-FixtureVersion $fx) -eq '1.2.0')
    if ($ok) { return @{ Status = 'PASS'; Detail = '1.0.0 refused; files unchanged' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}" -f $r.Exit, (Read-FixtureVersion $fx)) }
}

Invoke-Test 'V4 major increment gated without approval' {
    $fxA = New-FixtureRepo 'v4a' -Version '1.2.0' -PendingVersion '1.2.0'
    $rA = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureCommonArgs $fxA) + @('-ChangeType', 'Major')))
    $fxB = New-FixtureRepo 'v4b' -Version '1.2.0' -PendingVersion '1.2.0'
    $signingB = New-DisposableSigningFixture 'v4b-keys'
    $baselineB = New-MockProductionBaseline 'v4b' $signingB '1.1.0'
    $rB = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureBaselineArgs $fxB $signingB $baselineB) + @('-ChangeType', 'Major', '-ConfirmMajor')))
    $okA = ($rA.Exit -ne 0) -and ((Read-FixtureVersion $fxA) -eq '1.2.0')
    $okB = ($rB.Exit -eq 0) -and ((Read-FixtureVersion $fxB) -eq '2.0.0')
    if ($okA -and $okB) { return @{ Status = 'PASS'; Detail = 'unapproved MAJOR refused; -ConfirmMajor applied 2.0.0' } }
    return @{ Status = 'FAIL'; Detail = ("unapproved exit {0} ver {1}; confirmed exit {2} ver {3}" -f $rA.Exit, (Read-FixtureVersion $fxA), $rB.Exit, (Read-FixtureVersion $fxB)) }
}

Invoke-Test 'V5 VerifyOnly leaves files unchanged' {
    $fx = New-FixtureRepo 'v5' -Version '1.2.0' -PendingVersion '1.2.0'
    $before = [System.IO.File]::ReadAllBytes((Join-Path $fx 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'))
    $r = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureCommonArgs $fx) + @('-ChangeType', 'Major', '-VerifyOnly')))
    $after = [System.IO.File]::ReadAllBytes((Join-Path $fx 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'))
    $same = ($before.Length -eq $after.Length)
    if ($same) { for ($i = 0; $i -lt $before.Length; $i++) { if ($before[$i] -ne $after[$i]) { $same = $false; break } } }
    if ($same) { return @{ Status = 'PASS'; Detail = 'csproj bytes unchanged under -VerifyOnly' } }
    return @{ Status = 'FAIL'; Detail = 'csproj was modified by -VerifyOnly' }
}

Invoke-Test 'V6 typed major approval via stdin (APPROVE applies, anything else refuses)' {
    $fxA = New-FixtureRepo 'v6a' -Version '1.2.0' -PendingVersion '1.2.0'
    $rA = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureCommonArgs $fxA) + @('-TargetVersion', '2.0.0'))) -StdinLines @('APPROVE')
    $okA = ($rA.Exit -eq 0) -and ((Read-FixtureVersion $fxA) -eq '2.0.0') -and ((Read-FixtureManifestVersion $fxA) -eq '2.0.0.0') -and ((Read-FixturePendingVersion $fxA) -eq '2.0.0')
    $fxB = New-FixtureRepo 'v6b' -Version '1.2.0' -PendingVersion '1.2.0'
    $rB = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureCommonArgs $fxB) + @('-TargetVersion', '2.0.0'))) -StdinLines @('WRONG')
    $okB = ($rB.Exit -ne 0) -and ((Read-FixtureVersion $fxB) -eq '1.2.0') -and ($rB.Output -match 'not authorized')
    if ($okA -and $okB) { return @{ Status = 'PASS'; Detail = 'typed APPROVE applied 2.0.0; wrong answer refused, version unchanged' } }
    return @{ Status = 'FAIL'; Detail = ("approve exit {0} ver {1}; wrong exit {2} ver {3}" -f $rA.Exit, (Read-FixtureVersion $fxA), $rB.Exit, (Read-FixtureVersion $fxB)) }
}

Invoke-Test 'V7 published-version transition resets stale classification' {
    $fx = New-FixtureRepo 'v7' -Version '1.2.0' -PendingVersion '1.2.0' -Classification 'minor'
    $signing = New-DisposableSigningFixture 'v7-keys'
    $baseline = New-MockProductionBaseline 'v7' $signing '1.2.0'
    $r = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureBaselineArgs $fx $signing $baseline) + @('-ChangeType', 'Auto')))
    $ok = ($r.Exit -eq 0) -and ((Read-FixtureVersion $fx) -eq '1.2.0') -and ($r.Output -match 'transition detected') -and ((Read-FixturePendingClassification $fx) -eq 'none')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'authenticated production 1.2.0 == dev; stale classification reset to none; version preserved' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}; pending classification '{2}'; tail: {3}" -f $r.Exit, (Read-FixtureVersion $fx), (Read-FixturePendingClassification $fx), (@($r.Output -split "`r?`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'V8 newer authenticated baseline refuses versioning' {
    $fx = New-FixtureRepo 'v8' -Version '1.2.0' -PendingVersion '1.2.0'
    $signing = New-DisposableSigningFixture 'v8-keys'
    $baseline = New-MockProductionBaseline 'v8' $signing '1.3.0'
    $r = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureBaselineArgs $fx $signing $baseline) + @('-ChangeType', 'Auto')))
    $ok = ($r.Exit -ne 0) -and ((Read-FixtureVersion $fx) -eq '1.2.0') -and ($r.Output -match 'NEWER than the development version')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'production 1.3.0 newer than dev 1.2.0; versioning refused, files unchanged' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}" -f $r.Exit, (Read-FixtureVersion $fx)) }
}

Invoke-Test 'V9 explicit target equal to published baseline refused' {
    $fx = New-FixtureRepo 'v9' -Version '1.2.0' -PendingVersion '1.2.0'
    $signing = New-DisposableSigningFixture 'v9-keys'
    $baseline = New-MockProductionBaseline 'v9' $signing '1.2.0'
    $r = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureBaselineArgs $fx $signing $baseline) + @('-TargetVersion', '1.2.0')))
    $ok = ($r.Exit -ne 0) -and ((Read-FixtureVersion $fx) -eq '1.2.0') -and ($r.Output -match 'never reuse/re-release')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'target equal to the authenticated production version refused' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}; tail: {2}" -f $r.Exit, (Read-FixtureVersion $fx), (@($r.Output -split "`r?`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'V10 offline auto-minor preserves version, records classification' {
    $fx = New-FixtureRepo 'v10' -Version '1.2.0' -PendingVersion '1.2.0' -Classification 'none'
    $r = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureCommonArgs $fx) + @('-ChangeType', 'Minor')))
    $ok = ($r.Exit -eq 0) -and ((Read-FixtureVersion $fx) -eq '1.2.0') -and ((Read-FixturePendingClassification $fx) -eq 'minor') -and ($r.Output -match 'PRESERVED')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'offline: version preserved, classification recorded separately' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}; classification '{2}'" -f $r.Exit, (Read-FixtureVersion $fx), (Read-FixturePendingClassification $fx)) }
}

# ---------- changelog tests (Update-Changelog.ps1) ----------------------------------------------------------------

Invoke-Test 'C1 changelog entry appended to pending section' {
    $fx = New-FixtureRepo 'c1'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n`r`n### Added`r`n- previous release entry`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Update-Changelog.ps1' @('-ChangelogPath', $clPath, '-Section', 'Added', '-Entry', 'automation test entry alpha')
    $text = [System.IO.File]::ReadAllText($clPath)
    $ok = ($r.Exit -eq 0) -and ($text -match 'automation test entry alpha') -and ($text -match '\[Unreleased\]')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'pending section created, entry recorded' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}" -f $r.Exit) }
}

Invoke-Test 'C2 duplicate changelog entry refused' {
    $fx = New-FixtureRepo 'c2'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $common = @('-ChangelogPath', $clPath, '-Section', 'Fixed', '-Entry', 'duplicate probe entry')
    $r1 = Invoke-Tool 'Update-Changelog.ps1' $common
    $r2 = Invoke-Tool 'Update-Changelog.ps1' $common
    $ok = ($r1.Exit -eq 0) -and ($r2.Exit -ne 0)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'first add accepted, duplicate refused' } }
    return @{ Status = 'FAIL'; Detail = ("exits {0} / {1}" -f $r1.Exit, $r2.Exit) }
}

Invoke-Test 'C3 credential-like changelog entry refused' {
    $fx = New-FixtureRepo 'c3'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Update-Changelog.ps1' @('-ChangelogPath', $clPath, '-Section', 'Fixed', '-Entry', 'password: hunter2 configured')
    if ($r.Exit -ne 0) { return @{ Status = 'PASS'; Detail = 'credential-looking entry refused' } }
    return @{ Status = 'FAIL'; Detail = 'credential-looking entry was accepted' }
}

Invoke-Test 'C4 absolute-path changelog entry refused' {
    $fx = New-FixtureRepo 'c4'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Update-Changelog.ps1' @('-ChangelogPath', $clPath, '-Section', 'Fixed', '-Entry', 'see C:\Users\someone\secret\file.txt')
    if ($r.Exit -ne 0) { return @{ Status = 'PASS'; Detail = 'drive-path entry refused' } }
    return @{ Status = 'FAIL'; Detail = 'drive-path entry was accepted' }
}

Invoke-Test 'C5 changelog release finalisation' {
    $fx = New-FixtureRepo 'c5' -Version '1.2.0'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r1 = Invoke-Tool 'Update-Changelog.ps1' @('-ProjectRoot', $fx, '-ChangelogPath', $clPath, '-Section', 'Added', '-Entry', 'release probe entry')
    $r2 = Invoke-Tool 'Update-Changelog.ps1' @('-ProjectRoot', $fx, '-ChangelogPath', $clPath, '-Release')
    $text = [System.IO.File]::ReadAllText($clPath)
    $r3 = Invoke-Tool 'Update-Changelog.ps1' @('-ProjectRoot', $fx, '-ChangelogPath', $clPath, '-Release')
    $ok = ($r1.Exit -eq 0) -and ($r2.Exit -eq 0) -and ($text -match '## 1\.2\.0') -and ($r3.Exit -ne 0)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'pending finalised into 1.2.0 section; duplicate release refused' } }
    return @{ Status = 'FAIL'; Detail = ("exits {0}/{1}/{2}" -f $r1.Exit, $r2.Exit, $r3.Exit) }
}

# ---------- prepare-release tests (Prepare-Release.ps1) ----------------------------------------------------------

Invoke-Test 'P1 prepare refuses version mismatch vs pending state' {
    $fx = New-FixtureRepo 'p1' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'p1-workspace'
    $r = Invoke-Tool 'Prepare-Release.ps1' @('-Version', '9.9.9', '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-Workspace', $ws)
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'does not match the pending release state')
    if ($ok) { return @{ Status = 'PASS'; Detail = '9.9.9 refused before any build; exit code non-zero' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; output tail: {1}" -f $r.Exit, ($r.Output -split "`r`n" | Select-Object -Last 1)) }
}

Invoke-Test 'P2 prepare refuses malformed version' {
    $fx = New-FixtureRepo 'p2' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'p2-workspace'
    $r = Invoke-Tool 'Prepare-Release.ps1' @('-Version', 'not-a-version', '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-Workspace', $ws)
    if ($r.Exit -ne 0) { return @{ Status = 'PASS'; Detail = 'malformed version refused' } }
    return @{ Status = 'FAIL'; Detail = 'malformed version was accepted' }
}

# P3: successful isolated end-to-end preparation of a publishable fixture application.
# Publishes via the win-x64 profile, runs the fixture test suite, and assembles the
# candidate directory. Reused by the sign-gate tests (SG3-SG5) via $script:P3.
Invoke-Test 'P3 successful isolated release preparation' {
    $signing = New-DisposableSigningFixture 'p3-keys'
    $fx = New-PublishableFixtureApp 'p3app' '1.2.0' $signing
    $baseline = New-MockProductionBaseline 'p3' $signing '1.1.0'
    $ws = Join-Path $fixtureRoot 'p3-workspace'
    $tArgs = @('-Version', '1.2.0', '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'),
        '-Workspace', $ws, '-TrustKeyPath', $signing.TrustKeyPath,
        '-ApprovedTrustSpkiFingerprint', $signing.Fingerprint,
        '-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl,
        '-SkipGitChecks')
    if ($env:ABDA_DEBUG_ARGS) { Write-Host ("DBG argcount={0}" -f $tArgs.Count); for ($i = 0; $i -lt $tArgs.Count; $i++) { Write-Host ("DBG [{0}] <{1}>" -f $i, $tArgs[$i]) } }
    $r = Invoke-Tool 'Prepare-Release.ps1' $tArgs
    $cand = Join-Path $ws '1.2.0'
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 4) -join ' | ')) }
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'ABDiskAnalyzer-1.2.0-win-x64.zip', 'ABDiskAnalyzer-1.2.0.exe.sha256',
            'ABDiskAnalyzer-1.2.0-win-x64.zip.sha256', 'latest.json', 'RELEASE-SUMMARY.json', 'RELEASE-NOTES.md')) {
        if (-not (Test-Path -LiteralPath (Join-Path $cand $n))) { $problems += "missing $n" }
    }
    # ZIP internal naming: exactly one entry, ABDiskAnalyzer.exe (unversioned), byte-identical to the standalone exe
    if ((Test-Path -LiteralPath (Join-Path $cand 'ABDiskAnalyzer-1.2.0-win-x64.zip'))) {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [System.IO.Compression.ZipFile]::OpenRead((Join-Path $cand 'ABDiskAnalyzer-1.2.0-win-x64.zip'))
        try {
            $entries = @($zip.Entries)
            if ($entries.Count -ne 1) { $problems += ("ZIP has {0} entries" -f $entries.Count) }
            elseif ($entries[0].FullName -ne 'ABDiskAnalyzer.exe') { $problems += ("ZIP entry is '{0}'" -f $entries[0].FullName) }
            else {
                $tmp = Join-Path $fixtureRoot 'p3-zipcheck'
                New-Item -ItemType Directory -Path $tmp -Force | Out-Null
                # .NET Framework 5.1: ExtractToFile is an extension method - call it on ZipFileExtensions.
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entries[0], (Join-Path $tmp 'ABDiskAnalyzer.exe'), $true)
                $a = Get-Sha256Hex (Join-Path $tmp 'ABDiskAnalyzer.exe')
                $b = Get-Sha256Hex (Join-Path $cand 'ABDiskAnalyzer-1.2.0.exe')
                if ($a -ne $b) { $problems += 'ZIP exe not byte-identical to standalone' }
            }
        } finally { $zip.Dispose() }
    }
    # RELEASE-SUMMARY.json content contract
    if ((Test-Path -LiteralPath (Join-Path $cand 'RELEASE-SUMMARY.json'))) {
        try {
            $sum = ([System.IO.File]::ReadAllText((Join-Path $cand 'RELEASE-SUMMARY.json'))) | ConvertFrom-Json
            if ([string]$sum.testSuite -notmatch '3\s+passed\s*/\s*0\s+failed') { $problems += ("testSuite '{0}'" -f $sum.testSuite) }
            if ([string]$sum.productionBaseline -ne '1.1.0') { $problems += ("productionBaseline '{0}'" -f $sum.productionBaseline) }
            if (-not $sum.baselineAuthenticated) { $problems += 'baselineAuthenticated false' }
            if ($sum.signed) { $problems += 'signed=true on an unsigned candidate' }
            $exeSha = Get-Sha256Hex (Join-Path $cand 'ABDiskAnalyzer-1.2.0.exe')
            $mJson = ([System.IO.File]::ReadAllText((Join-Path $cand 'latest.json'))) | ConvertFrom-Json
            if ([string]$mJson.sha256 -ne $exeSha) { $problems += 'manifest sha256 != exe sha256' }
        } catch { $problems += "summary parse: $($_.Exception.Message)" }
    }
    $stagingLeftovers = @(Get-ChildItem -LiteralPath $ws -Directory -Filter '.staging-*' -ErrorAction SilentlyContinue)
    if ($stagingLeftovers.Count -gt 0) { $problems += ("{0} staging dirs left behind" -f $stagingLeftovers.Count) }
    if ($problems.Count -eq 0) {
        $script:P3 = [pscustomobject]@{ Root = $fx; Workspace = $ws; Candidate = $cand; Signing = $signing; Baseline = $baseline }
        return @{ Status = 'PASS'; Detail = 'exe/zip/sha256/latest.json/RELEASE-SUMMARY/RELEASE-NOTES assembled; ZIP single unversioned entry byte-identical; summary contract OK' }
    }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'P4 failing test suite blocks preparation (exit 2, no candidate, no staging leftovers)' {
    $signing = New-DisposableSigningFixture 'p4-keys'
    $fx = New-PublishableFixtureApp 'p4app' '1.2.0' $signing
    $baseline = New-MockProductionBaseline 'p4' $signing '1.1.0'
    $ws = Join-Path $fixtureRoot 'p4-workspace'
    $env:ABDA_FIXTURE_TESTS_FAIL = '1'
    try {
        $r = Invoke-Tool 'Prepare-Release.ps1' @('-Version', '1.2.0', '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'),
            '-Workspace', $ws, '-TrustKeyPath', $signing.TrustKeyPath, '-ApprovedTrustSpkiFingerprint', $signing.Fingerprint,
            '-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl, '-SkipGitChecks')
    } finally { Remove-Item Env:ABDA_FIXTURE_TESTS_FAIL -ErrorAction SilentlyContinue }
    $noCandidate = -not (Test-Path -LiteralPath (Join-Path $ws '1.2.0'))
    $noStaging = @(Get-ChildItem -LiteralPath $ws -Directory -Filter '.staging-*' -ErrorAction SilentlyContinue).Count -eq 0
    $ok = ($r.Exit -eq 2) -and ($r.Output -match 'test suite failed') -and $noCandidate -and $noStaging
    if ($ok) { return @{ Status = 'PASS'; Detail = 'exit 2; no candidate; no hidden staging dir left behind' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; noCandidate {1}; noStaging {2}; tail: {3}" -f $r.Exit, $noCandidate, $noStaging, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'P5 placeholder-free changelog required for release notes' {
    $signing = New-DisposableSigningFixture 'p5-keys'
    $fx = New-PublishableFixtureApp 'p5app' '1.2.0' $signing
    $baseline = New-MockProductionBaseline 'p5' $signing '1.1.0'
    $ws = Join-Path $fixtureRoot 'p5-workspace'
    # overwrite the changelog with one that has NO 1.2.0 section (only an old one)
    [System.IO.File]::WriteAllText((Join-Path $fx 'CHANGELOG.md'), "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n`r`n### Added`r`n- old entry`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Prepare-Release.ps1' @('-Version', '1.2.0', '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'),
        '-Workspace', $ws, '-TrustKeyPath', $signing.TrustKeyPath, '-ApprovedTrustSpkiFingerprint', $signing.Fingerprint,
        '-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl, '-SkipGitChecks')
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'meaningful release notes are REQUIRED') -and (-not (Test-Path -LiteralPath (Join-Path $ws '1.2.0')))
    if ($ok) { return @{ Status = 'PASS'; Detail = 'missing changelog section refused before any build' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'P6 existing release candidate is never overwritten' {
    $signing = New-DisposableSigningFixture 'p6-keys'
    $fx = New-PublishableFixtureApp 'p6app' '1.2.0' $signing
    $baseline = New-MockProductionBaseline 'p6' $signing '1.1.0'
    $ws = Join-Path $fixtureRoot 'p6-workspace'
    $cand = Join-Path $ws '1.2.0'
    New-Item -ItemType Directory -Path $cand -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $cand 'keep-me.txt'), 'existing candidate content', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Prepare-Release.ps1' @('-Version', '1.2.0', '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'),
        '-Workspace', $ws, '-TrustKeyPath', $signing.TrustKeyPath, '-ApprovedTrustSpkiFingerprint', $signing.Fingerprint,
        '-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl, '-SkipGitChecks')
    $kept = (Test-Path -LiteralPath (Join-Path $cand 'keep-me.txt'))
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'never overwrite existing release candidates') -and $kept
    if ($ok) { return @{ Status = 'PASS'; Detail = 'pre-existing candidate refused; its content preserved' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; kept {1}; tail: {2}" -f $r.Exit, $kept, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

# ---------- sign-gate tests (Sign-PreparedRelease.ps1) ----------------------------------------------------------------

Invoke-Test 'SG1 sign refuses missing candidate' {
    $fx = New-FixtureRepo 'sg1'
    $ws = Join-Path $fixtureRoot 'sg1-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $r = Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $ws, '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-KeysDir', (Join-Path $fixtureRoot 'sg1-no-keys'))
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'candidate directory not found|HUMAN-OPERATOR')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'missing candidate refused before any prompt or key access' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'SG2 sign refuses to overwrite existing signature' {
    $fx = New-FixtureRepo 'sg2'
    $ws = Join-Path $fixtureRoot 'sg2-workspace'
    $cand = Join-Path $ws '1.2.0'
    New-Item -ItemType Directory -Path $cand -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $cand 'latest.json'), '{}', (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $cand 'latest.json.sig'), 'x', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $ws, '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-KeysDir', (Join-Path $fixtureRoot 'sg2-no-keys'))
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'ALREADY EXISTS|HUMAN-OPERATOR')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'existing signature never overwritten' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

# SG3: the full 16-check pre-sign validation runs against the REAL candidate produced by P3,
# then the human-confirmation gate must refuse on empty stdin WITHOUT signing anything.
Invoke-Test 'SG3 pre-sign gate: all validations pass, empty confirmation aborts, nothing signed' {
    if (-not $script:P3) { return @{ Status = 'SKIPPED'; Detail = 'P3 (successful preparation) unavailable; gate-refusal test needs a real candidate' } }
    $p3 = $script:P3
    $sig = Join-Path $p3.Candidate 'latest.json.sig'
    if (Test-Path -LiteralPath $sig) { Remove-Item -LiteralPath $sig -Force }
    $r = Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $p3.Workspace, '-ProjectRoot', $p3.Root,
        '-PendingStatePath', (Join-Path $p3.Root 'tools\pending-release.json'), '-KeysDir', $p3.Signing.KeysDir,
        '-TrustKeyPath', $p3.Signing.TrustKeyPath, '-ApprovedTrustSpkiFingerprint', $p3.Signing.Fingerprint,
        '-ProductionManifestUrl', $p3.Baseline.ManifestUrl, '-ProductionSignatureUrl', $p3.Baseline.SignatureUrl) -StdinLines @('')
    $gatePassed = $r.Output -match 'All pre-sign validations passed\.'
    $refused = $r.Output -match 'human confirmation not given; nothing was signed\.'
    $noSig = -not (Test-Path -LiteralPath $sig)
    $ok = ($r.Exit -ne 0) -and $gatePassed -and $refused -and $noSig
    if ($ok) { return @{ Status = 'PASS'; Detail = '16 checks passed; confirmation gate refused; no signature produced' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; gatePassed {1}; refused {2}; noSig {3}; tail: {4}" -f $r.Exit, $gatePassed, $refused, $noSig, (@($r.Output -split "`r`n" | Select-Object -Last 3) -join ' | ')) }
}

# SG4: tamper battery - each subcase gets its own pristine copy of the P3 candidate.
Invoke-Test 'SG4 tamper battery: every modified candidate component is refused' {
    if (-not $script:P3) { return @{ Status = 'SKIPPED'; Detail = 'P3 unavailable; tamper battery needs a real candidate' } }
    $p3 = $script:P3
    $results = @()
    $tamperRoot = Join-Path $fixtureRoot 'sg4-tamper'
    New-Item -ItemType Directory -Path $tamperRoot -Force | Out-Null

    function New-TamperCase([string]$Name) {
        $parent = Join-Path $tamperRoot $Name
        $cand = Join-Path $parent '1.2.0'
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
        Copy-Item -LiteralPath $p3.Candidate -Destination $cand -Recurse -Force
        return @{ Parent = $parent; Candidate = $cand }
    }
    function Invoke-SignCase($Case) {
        return Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $Case.Parent, '-ProjectRoot', $p3.Root,
            '-PendingStatePath', (Join-Path $p3.Root 'tools\pending-release.json'), '-KeysDir', $p3.Signing.KeysDir,
            '-TrustKeyPath', $p3.Signing.TrustKeyPath, '-ApprovedTrustSpkiFingerprint', $p3.Signing.Fingerprint,
            '-ProductionManifestUrl', $p3.Baseline.ManifestUrl, '-ProductionSignatureUrl', $p3.Baseline.SignatureUrl) -StdinLines @('')
    }

    # (a) missing RELEASE-SUMMARY.json
    $c = New-TamperCase 'a-missing-summary'
    Remove-Item -LiteralPath (Join-Path $c.Candidate 'RELEASE-SUMMARY.json') -Force
    $r = Invoke-SignCase $c
    $results += , @{ N = 'a'; Ok = (($r.Exit -ne 0) -and ($r.Output -match 'RELEASE-SUMMARY.json not found in the candidate directory')) }

    # (b) modified candidate executable (one appended byte)
    $c = New-TamperCase 'b-modified-exe'
    $exePath = Join-Path $c.Candidate 'ABDiskAnalyzer-1.2.0.exe'
    $bytes = [System.IO.File]::ReadAllBytes($exePath)
    [System.IO.File]::WriteAllBytes($exePath, ($bytes + [byte[]]@(0x00)))
    $r = Invoke-SignCase $c
    $results += , @{ N = 'b'; Ok = (($r.Exit -ne 0) -and ($r.Output -match "SHA-256 does not match the release summary")) }

    # (c) extra file injected into the ZIP (+ summary zip hash recomputed so ONLY the single-file check can catch it)
    $c = New-TamperCase 'c-extra-zip-entry'
    $zipPath = Join-Path $c.Candidate 'ABDiskAnalyzer-1.2.0-win-x64.zip'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $extra = Join-Path $fixtureRoot 'sg4-extra.txt'
    [System.IO.File]::WriteAllText($extra, 'injected', (New-Object System.Text.UTF8Encoding($false)))
    $za = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Update)
    try { [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($za, $extra, 'extra.txt') } finally { $za.Dispose() }
    $sumPath = Join-Path $c.Candidate 'RELEASE-SUMMARY.json'
    $sumText = [System.IO.File]::ReadAllText($sumPath)
    $sum = $sumText | ConvertFrom-Json
    $sum.artifacts.zip.sha256 = Get-Sha256Hex $zipPath
    Write-TextNoBom -Path $sumPath -Text ($sum | ConvertTo-Json -Depth 8)
    $r = Invoke-SignCase $c
    $results += , @{ N = 'c'; Ok = (($r.Exit -ne 0) -and ($r.Output -match 'must contain EXACTLY ONE file')) }

    # (d) corrupted manifest JSON
    $c = New-TamperCase 'd-bad-manifest'
    [System.IO.File]::WriteAllText((Join-Path $c.Candidate 'latest.json'), '{not valid json', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-SignCase $c
    $results += , @{ N = 'd'; Ok = (($r.Exit -ne 0) -and ($r.Output -match 'prepared manifest is not valid JSON')) }

    # (e) manifest downloadUrl not the approved production URL
    $c = New-TamperCase 'e-bad-url'
    $mp = Join-Path $c.Candidate 'latest.json'
    $m = ([System.IO.File]::ReadAllText($mp)) | ConvertFrom-Json
    $m.downloadUrl = 'https://evil.example.invalid/ABDiskAnalyzer-1.2.0.exe'
    Write-TextNoBom -Path $mp -Text ($m | ConvertTo-Json -Depth 6)
    $r = Invoke-SignCase $c
    $results += , @{ N = 'e'; Ok = (($r.Exit -ne 0) -and ($r.Output -match 'is not exactly the approved production URL')) }

    # (f) application trust key with keyOrigin != prod
    $c = New-TamperCase 'f-test-origin-key'
    $testKey = Join-Path $tamperRoot 'test-origin-trust-key.xml'
    $orig = [System.IO.File]::ReadAllText($p3.Signing.TrustKeyPath)
    [System.IO.File]::WriteAllText($testKey, ($orig -replace 'keyOrigin="prod"', 'keyOrigin="test"'), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $c.Parent, '-ProjectRoot', $p3.Root,
        '-PendingStatePath', (Join-Path $p3.Root 'tools\pending-release.json'), '-KeysDir', $p3.Signing.KeysDir,
        '-TrustKeyPath', $testKey, '-ApprovedTrustSpkiFingerprint', $p3.Signing.Fingerprint,
        '-ProductionManifestUrl', $p3.Baseline.ManifestUrl, '-ProductionSignatureUrl', $p3.Baseline.SignatureUrl) -StdinLines @('')
    $results += , @{ N = 'f'; Ok = (($r.Exit -ne 0) -and ($r.Output -match "keyOrigin='test', not 'prod'")) }

    # (g) wrong approved SPKI fingerprint
    $c = New-TamperCase 'g-wrong-fingerprint'
    $r = Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $c.Parent, '-ProjectRoot', $p3.Root,
        '-PendingStatePath', (Join-Path $p3.Root 'tools\pending-release.json'), '-KeysDir', $p3.Signing.KeysDir,
        '-TrustKeyPath', $p3.Signing.TrustKeyPath, '-ApprovedTrustSpkiFingerprint', ('0' * 64),
        '-ProductionManifestUrl', $p3.Baseline.ManifestUrl, '-ProductionSignatureUrl', $p3.Baseline.SignatureUrl) -StdinLines @('')
    $results += , @{ N = 'g'; Ok = (($r.Exit -ne 0) -and ($r.Output -match 'does not match the approved fingerprint')) }

    $bad = @($results | Where-Object { -not $_.Ok })
    if ($bad.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'all 7 tamper subcases refused (summary/exe/zip/manifest/url/origin/fingerprint)' } }
    return @{ Status = 'FAIL'; Detail = ('subcase(s) ' + (($bad | ForEach-Object { $_.N }) -join ',') + ' not refused as expected') }
}

# SG5: stale executable detection - an exe built for an OLD version must be refused.
Invoke-Test 'SG5 stale executable (old file version) is refused' {
    if (-not $script:P3) { return @{ Status = 'SKIPPED'; Detail = 'P3 unavailable; stale-exe test needs a real candidate' } }
    $p3 = $script:P3
    $exePath = Join-Path $p3.Candidate 'ABDiskAnalyzer-1.2.0.exe'
    $original = [System.IO.File]::ReadAllBytes($exePath)
    try {
        $old = New-PublishableFixtureApp 'sg5app' '1.1.0' $p3.Signing
        & dotnet build (Join-Path $old 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj') -c Release --nologo -v q 2>&1 | Out-Null
        $oldExe = Join-Path $old 'src\ABDiskAnalyzer\bin\Release\net8.0-windows\ABDiskAnalyzer.exe'
        if (-not (Test-Path -LiteralPath $oldExe)) { return @{ Status = 'FAIL'; Detail = 'fixture 1.1.0 build did not produce an executable' } }
        [System.IO.File]::WriteAllBytes($exePath, ([System.IO.File]::ReadAllBytes($oldExe)))
        $r = Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $p3.Workspace, '-ProjectRoot', $p3.Root,
            '-PendingStatePath', (Join-Path $p3.Root 'tools\pending-release.json'), '-KeysDir', $p3.Signing.KeysDir,
            '-TrustKeyPath', $p3.Signing.TrustKeyPath, '-ApprovedTrustSpkiFingerprint', $p3.Signing.Fingerprint,
            '-ProductionManifestUrl', $p3.Baseline.ManifestUrl, '-ProductionSignatureUrl', $p3.Baseline.SignatureUrl) -StdinLines @('')
        $ok = ($r.Exit -ne 0) -and ($r.Output -match 'STALE or mismatched executable')
        if ($ok) { return @{ Status = 'PASS'; Detail = 'exe with file version 1.1.0.0 refused as STALE' } }
        return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
    }
    finally { [System.IO.File]::WriteAllBytes($exePath, $original) }
}

# SG6: in-process crypto contract - encrypted private key roundtrip + PSS sign/verify against the SPKI trust key.
Invoke-Test 'SG6 in-process crypto: encrypted key roundtrip and PSS sign/verify' {
    $signing = New-DisposableSigningFixture 'sg6-keys'
    try {
        $keyPath = Join-Path $signing.Dir 'roundtrip.abkey'
        Save-EncryptedPrivateKey -Path $keyPath -Parameters $signing.Parameters -Password 'disposable-test-password'
        $back = Read-EncryptedPrivateKey -Path $keyPath -Password 'disposable-test-password'
        $modSame = ($null -ne $back) -and (@($back.Modulus) -join ',') -eq (@($signing.Parameters.Modulus) -join ',')
        $wrongPwThrew = $false
        try { Read-EncryptedPrivateKey -Path $keyPath -Password 'wrong-password' | Out-Null } catch { $wrongPwThrew = $true }
        $data = [System.Text.Encoding]::UTF8.GetBytes('AB Disk Analyzer release automation crypto probe')
        $sig = $signing.Rsa.SignData($data, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
        $pubParams = ConvertFrom-SpkiDer -Spki ([System.Convert]::FromBase64String($signing.SpkiBase64))
        $pub = New-Object System.Security.Cryptography.RSACng
        $pub.ImportParameters($pubParams)
        $verified = $pub.VerifyData($data, $sig, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
        $ok = $modSame -and $wrongPwThrew -and $verified
        if ($ok) { return @{ Status = 'PASS'; Detail = 'key roundtrip exact; wrong password rejected; PSS signature verifies against the SPKI public half' } }
        return @{ Status = 'FAIL'; Detail = ("modSame {0}; wrongPwThrew {1}; verified {2}" -f $modSame, $wrongPwThrew, $verified) }
    }
    finally { $signing.Rsa.Dispose() }
}

# SG7: Test-UpdateManifest.ps1 accepts the mock baseline and rejects a tampered manifest.
Invoke-Test 'SG7 manifest verifier accepts authentic, rejects tampered' {
    $signing = New-DisposableSigningFixture 'sg7-keys'
    $baseline = New-MockProductionBaseline 'sg7' $signing '1.2.0'
    $r = Invoke-Tool 'Test-UpdateManifest.ps1' @('-ManifestPath', $baseline.ManifestPath, '-SignaturePath', $baseline.SignaturePath,
        '-TrustKeyPath', $signing.TrustKeyPath, '-ExpectedApplication', 'AB Disk Analyzer', '-TrustedHosts', 'abservers.com')
    $okGood = ($r.Exit -eq 0)
    $bytes = [System.IO.File]::ReadAllBytes($baseline.ManifestPath)
    $bytes[10] = $bytes[10] -bxor 0xFF
    [System.IO.File]::WriteAllBytes($baseline.ManifestPath, $bytes)
    $r2 = Invoke-Tool 'Test-UpdateManifest.ps1' @('-ManifestPath', $baseline.ManifestPath, '-SignaturePath', $baseline.SignaturePath,
        '-TrustKeyPath', $signing.TrustKeyPath, '-ExpectedApplication', 'AB Disk Analyzer', '-TrustedHosts', 'abservers.com')
    $okBad = ($r2.Exit -ne 0)
    if ($okGood -and $okBad) { return @{ Status = 'PASS'; Detail = 'authentic manifest accepted; single-byte tamper rejected' } }
    return @{ Status = 'FAIL'; Detail = ("good exit {0}; tampered exit {1}" -f $r.Exit, $r2.Exit) }
}

# ---------- executable version comparison tests (Test-ExecutableVersionMatch) ---------------------------------------

Invoke-Test 'EV1 exact acceptance: 3-component app version matches its 4-component file version' {
    $problems = @()
    # The acceptance examples from the release-readiness task: 1.2.0 accepts 1.2.0.0
    # and 1.2.1 accepts 1.2.1.0. Also the identical 3-component form on both sides.
    # (Over-length inputs are covered by EV5: >4 segments fails closed on both sides.)
    foreach ($pair in @(@('1.2.0', '1.2.0.0'), @('1.2.1', '1.2.1.0'), @('1.2.0', '1.2.0'))) {
        if (-not (Test-ExecutableVersionMatch -AppVersion $pair[0] -FileVersion $pair[1])) {
            $problems += ("{0} vs {1} must MATCH" -f $pair[0], $pair[1])
        }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'all acceptance pairs match exactly' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'EV2 lexical/prefix trap: 1.2.1 must REJECT 1.2.10.0 and 1.2.11.0' {
    # A StartsWith-based comparison wrongly accepted both of these (prefix match);
    # exact numeric segment comparison must reject them.
    $problems = @()
    foreach ($file in @('1.2.10.0', '1.2.11.0', '1.2.1.0.1')) {
        if (Test-ExecutableVersionMatch -AppVersion '1.2.1' -FileVersion $file) {
            $problems += ("1.2.1 vs {0} must NOT match" -f $file)
        }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = '1.2.1 rejects 1.2.10.0 / 1.2.11.0 / 1.2.1.0.1 (prefix trap closed)' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'EV3 exactness: 1.2.0 must REJECT 1.2.0.1 and 1.3.0.0' {
    $problems = @()
    foreach ($file in @('1.2.0.1', '1.3.0.0', '1.2.0.0.1')) {
        if (Test-ExecutableVersionMatch -AppVersion '1.2.0' -FileVersion $file) {
            $problems += ("1.2.0 vs {0} must NOT match" -f $file)
        }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = '1.2.0 rejects 1.2.0.1 / 1.3.0.0 / 1.2.0.0.1 (exact numeric equality)' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'EV4 normalization: missing trailing segments compare as zero' {
    $problems = @()
    # 2-component app version, 4-component app version, and trailing-zero variants.
    if (-not (Test-ExecutableVersionMatch -AppVersion '1.2' -FileVersion '1.2.0.0')) { $problems += '1.2 vs 1.2.0.0 must match' }
    if (-not (Test-ExecutableVersionMatch -AppVersion '1.2.0.0' -FileVersion '1.2')) { $problems += '1.2.0.0 vs 1.2 must match' }
    if (-not (Test-ExecutableVersionMatch -AppVersion '1.2.0' -FileVersion '01.02.00.0')) { $problems += 'leading zeros must compare numerically' }
    if (-not (Test-ExecutableVersionMatch -AppVersion '1.2.0' -FileVersion '1.2.0.00')) { $problems += 'trailing-zero segment must compare numerically' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'segment normalization (missing/extra/leading zeros) is numeric' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'EV5 fail closed: malformed, empty and over-long versions never match' {
    $problems = @()
    $badApp = @('', '   ', 'abc', '1.2.x', '1..0', '1.2.0.0.0', $null, 'v1.2.0')
    foreach ($app in $badApp) {
        # With a well-formed file version, a malformed APP version must not match...
        $matchedWithGood = $false
        try { $matchedWithGood = Test-ExecutableVersionMatch -AppVersion $app -FileVersion '1.2.0.0' } catch { $problems += "app '$app' threw instead of returning `$false" }
        if ($matchedWithGood) { $problems += ("app '{0}' must fail closed" -f $app) }
    }
    $badFile = @('', '   ', 'abc', '1.2.x', '1..0', '1.2.0.0.0', $null, '1.2.0-beta')
    foreach ($file in $badFile) {
        $matchedWithGood = $false
        try { $matchedWithGood = Test-ExecutableVersionMatch -AppVersion '1.2.0' -FileVersion $file } catch { $problems += "file '$file' threw instead of returning `$false" }
        if ($matchedWithGood) { $problems += ("file '{0}' must fail closed" -f $file) }
    }
    if (Test-ExecutableVersionMatch -AppVersion '' -FileVersion '') { $problems += 'empty/empty must fail closed, not match' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'malformed/empty/>4-segment input fails closed on both sides' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'EV6 numeric-not-lexical: 1.10.0 vs 1.9.0 class boundaries behave numerically' {
    $problems = @()
    # Lexical comparison would call '1.2.10' < '1.2.9'; numeric must not. These are
    # MATCH tests only where the segments are numerically equal.
    if (-not (Test-ExecutableVersionMatch -AppVersion '1.2.10' -FileVersion '1.2.10.0')) { $problems += '1.2.10 vs 1.2.10.0 must match' }
    if (Test-ExecutableVersionMatch -AppVersion '1.2.10' -FileVersion '1.2.9.0') { $problems += '1.2.10 vs 1.2.9.0 must not match' }
    if (Test-ExecutableVersionMatch -AppVersion '1.2.0' -FileVersion '1.10.0.0') { $problems += '1.2.0 vs 1.10.0.0 must not match' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'segment comparison is numeric, not lexical' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'EV7 both exe-verifying tools use the shared helper (no StartsWith regression)' {
    $problems = @()
    foreach ($tool in @('Prepare-Release.ps1', 'Sign-PreparedRelease.ps1')) {
        $text = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot $tool))
        if ($text -match '\.StartsWith\(\s*\$targetVersion\s*\)') { $problems += ("$tool still uses StartsWith for the target version") }
        if ($text -notmatch 'Test-ExecutableVersionMatch') { $problems += ("$tool does not call Test-ExecutableVersionMatch") }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'Prepare-Release and Sign-PreparedRelease both use the shared numeric comparison' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- staging tests (Stage-Release.ps1, fully mocked sftp, mocked production baseline) ----------------------------

$stub = New-SftpStub

function New-StagingTestContext([string]$Name, [string]$BaselineVersion = '1.1.0') {
    $fx = New-FixtureRepo ($Name + '-fx') -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot ($Name + '-ws')
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $signing = New-DisposableSigningFixture ($Name + '-keys')
    New-SignedCandidateFixture $ws '1.2.0' $signing | Out-Null
    $baseline = New-MockProductionBaseline $Name $signing $BaselineVersion
    $remote = Join-Path $fixtureRoot ($Name + '-remote')
    Set-StubEnv 'normal' $remote ''
    # The initial remote listing is fail-closed: staging aborts when the remote staging
    # directory cannot be listed, so a MISSING remote directory now blocks staging (by
    # design). Tests therefore provision the directory up front, as a real deployment
    # would have it provisioned.
    New-Item -ItemType Directory -Path (Get-StubStagedDir) -Force | Out-Null
    $common = @('-Version', '1.2.0', '-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'),
        '-ProjectRoot', $fx, '-SftpPath', $stub.StubPath, '-TrustKeyPath', $signing.TrustKeyPath,
        '-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl)
    return [pscustomobject]@{ Fx = $fx; Ws = $ws; Signing = $signing; Baseline = $baseline; Remote = $remote; Common = $common }
}

Invoke-Test 'S1 staging refuses unsigned candidate before any transfer' {
    $ctx = New-StagingTestContext 's1'
    Remove-Item -LiteralPath (Join-Path $ctx.Ws '1.2.0\latest.json.sig') -Force
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'required candidate artifact missing') -and ($staged.Count -eq 0)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'unsigned candidate refused; remote staging dir untouched' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; staged {1}; tail: {2}" -f $r.Exit, $staged.Count, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S2 staging refuses a candidate signed with a DIFFERENT key' {
    $ctx = New-StagingTestContext 's2'
    $other = New-DisposableSigningFixture 's2-other-keys'
    # re-sign the candidate manifest with an unrelated key: signature verification must fail closed
    $manifest = Join-Path $ctx.Ws '1.2.0\latest.json'
    $bytes = [System.IO.File]::ReadAllBytes($manifest)
    $sig = $other.Rsa.SignData($bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
    [System.IO.File]::WriteAllText((Join-Path $ctx.Ws '1.2.0\latest.json.sig'), [Convert]::ToBase64String($sig), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'candidate signature failed verification; refusing to stage')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'foreign-key signature refused before any upload' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S3 rehearsal against an EMPTY remote is refused (never uploads artifacts)' {
    $ctx = New-StagingTestContext 's3'
    $r = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-Rehearse'))
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'the release artifacts are not staged remotely')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'rehearsal requires normally-staged artifacts; empty remote refused' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S4 failed upload (fail-put) creates no finals and no trigger' {
    $ctx = New-StagingTestContext 's4'
    Set-StubEnv 'fail-put' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $finals = @()
    if (Test-Path -LiteralPath (Get-StubStagedDir)) { $finals = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File) }
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'SFTP upload failed') -and ($finals.Count -eq 0)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'upload failure refused; no final names, no trigger' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; final files: {1}; tail: {2}" -f $r.Exit, $finals.Count, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S5 WhatIf passes preflight and performs zero transfers' {
    $ctx = New-StagingTestContext 's5'
    $logFile = Join-Path $fixtureRoot 's5-sftp.log'
    Set-StubEnv 'normal' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-WhatIf')) } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $noTransfers = -not (Test-Path -LiteralPath $logFile)
    $ok = ($r.Exit -eq 0) -and ($r.Output -match 'WhatIf: all preflight checks passed') -and $noTransfers
    if ($ok) { return @{ Status = 'PASS'; Detail = 'WhatIf: preflight ran, zero sftp operations, no trigger' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; noTransfers {1}; tail: {2}" -f $r.Exit, $noTransfers, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S6 normal staging succeeds: finals + VALIDATE trigger, correct ordering' {
    $ctx = New-StagingTestContext 's6'
    $logFile = Join-Path $fixtureRoot 's6-sftp.log'
    Set-StubEnv 'normal' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $staged = Get-StubStagedDir
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if (-not (Test-Path -LiteralPath (Join-Path $staged $n))) { $problems += "missing $n" }
    }
    # finals byte-identical to the local candidate
    if ((Test-Path -LiteralPath (Join-Path $staged 'ABDiskAnalyzer-1.2.0.exe'))) {
        if ((Get-Sha256Hex (Join-Path $staged 'ABDiskAnalyzer-1.2.0.exe')) -ne (Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe'))) { $problems += 'remote exe differs' }
        if ((Get-Sha256Hex (Join-Path $staged 'latest.json.sig')) -ne (Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json.sig'))) { $problems += 'remote sig differs' }
    }
    # VALIDATE trigger content: "{manifest sha256}  {version}" (two spaces)
    if ((Test-Path -LiteralPath (Join-Path $staged 'VALIDATE'))) {
        $tc = [System.IO.File]::ReadAllText((Join-Path $staged 'VALIDATE'))
        $expected = (Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json')) + '  1.2.0'
        if ($tc -ne $expected) { $problems += 'VALIDATE content mismatch' }
    }
    # no DEPLOY trigger ever
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    # ordering from the stub log. The trigger is itself uploaded put-then-rename, so the LAST
    # rename line is the trigger's own rename. The security property is: every artifact put
    # precedes the artifact finalisation renames, and the trigger is created only AFTER all
    # three final artifacts are confirmed in place.
    if (Test-Path -LiteralPath $logFile) {
        $lines = @(Get-Content -LiteralPath $logFile)
        $lastArtifactPut = -1; $firstArtifactRename = -1; $lastArtifactRename = -1; $triggerPut = -1; $triggerRename = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            $isTrigger = $line -match 'VALIDATE'
            if ($line -match '^put\s') { if ($isTrigger) { $triggerPut = $i } else { $lastArtifactPut = $i } }
            if ($line -match '^rename\s') {
                if ($isTrigger) { $triggerRename = $i }
                else { if ($firstArtifactRename -lt 0) { $firstArtifactRename = $i }; $lastArtifactRename = $i }
            }
        }
        $orderOk = ($lastArtifactPut -ge 0) -and
                   ($firstArtifactRename -gt $lastArtifactPut) -and
                   ($triggerPut -gt $lastArtifactRename) -and
                   ($triggerRename -gt $triggerPut)
        if (-not $orderOk) {
            $problems += ("ordering violated (artifactPut {0}, firstArtifactRename {1}, lastArtifactRename {2}, triggerPut {3}, triggerRename {4})" -f $lastArtifactPut, $firstArtifactRename, $lastArtifactRename, $triggerPut, $triggerRename)
        }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = '3 finals + VALIDATE (exact content); no DEPLOY; puts before renames before trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S7 pre-existing remote collision is backed up locally before replacement' {
    $ctx = New-StagingTestContext 's7'
    $staged = Get-StubStagedDir
    New-Item -ItemType Directory -Path $staged -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $staged 'ABDiskAnalyzer-1.2.0.exe'), 'OLD-EXE-CONTENT', (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $staged 'latest.json'), 'OLD-MANIFEST', (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $staged 'latest.json.sig'), 'OLD-SIG', (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $staged 'VALIDATE'), 'OLD-TRIGGER', (New-Object System.Text.UTF8Encoding($false)))
    $before = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-staging-backup-*' -ErrorAction SilentlyContinue)
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $after = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-staging-backup-*' -ErrorAction SilentlyContinue)
    $newBackups = @($after | Where-Object { $before.Name -notcontains $_.Name })
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($newBackups.Count -ne 1) { $problems += ("{0} new backup dirs" -f $newBackups.Count) }
    else {
        $bd = $newBackups[0].FullName
        if (-not ((Test-Path -LiteralPath (Join-Path $bd 'ABDiskAnalyzer-1.2.0.exe')) -and ([System.IO.File]::ReadAllText((Join-Path $bd 'ABDiskAnalyzer-1.2.0.exe')) -eq 'OLD-EXE-CONTENT'))) { $problems += 'backup exe content wrong' }
        # Trigger files must NEVER enter the backup collection: restoring a trigger via
        # failure recovery could unintentionally re-activate server validation.
        foreach ($trigger in @('VALIDATE', 'DEPLOY-DRYRUN', 'DEPLOY')) {
            if (Test-Path -LiteralPath (Join-Path $bd $trigger)) { $problems += "backup dir must never contain trigger file: $trigger" }
        }
        if ((Get-Sha256Hex (Join-Path $staged 'ABDiskAnalyzer-1.2.0.exe')) -eq (Get-Sha256Hex (Join-Path $bd 'ABDiskAnalyzer-1.2.0.exe'))) { $problems += 'final not replaced' }
    }
    # Successful staging intentionally REPLACES the trigger with the new authorization
    # trigger; what must never happen is the OLD trigger being backed up/re-restored.
    if (-not (Test-Path -LiteralPath (Join-Path $staged 'VALIDATE'))) { $problems += 'VALIDATE trigger missing after successful staging' }
    elseif ([System.IO.File]::ReadAllText((Join-Path $staged 'VALIDATE')) -eq 'OLD-TRIGGER') { $problems += 'old trigger content survived (trigger not re-authorized)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'old remote finals protected in the local backup (NO trigger backed up); finals replaced; trigger re-authorized' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S8 repeated staging is idempotent (no temp-name leftovers)' {
    $ctx = New-StagingTestContext 's8'
    $r1 = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $r2 = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $staged = Get-StubStagedDir
    $leftovers = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\.upload-' })
    $ok = ($r1.Exit -eq 0) -and ($r2.Exit -eq 0) -and ($leftovers.Count -eq 0)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'two consecutive staging runs succeed; no .upload-* files remain' } }
    return @{ Status = 'FAIL'; Detail = ("exits {0}/{1}; leftovers {2}" -f $r1.Exit, $r2.Exit, $leftovers.Count) }
}

Invoke-Test 'S9 truncated upload is caught by remote size verification' {
    $ctx = New-StagingTestContext 's9'
    Set-StubEnv 'truncate-put' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'remote size verification failed or was UNKNOWN')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'truncated transfer refused; no finals confirmed' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S10 corrupt upload is caught by download-back hash verification' {
    $ctx = New-StagingTestContext 's10'
    Set-StubEnv 'corrupt-put' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'download-back hash verification failed')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'bit-flipped transfer refused by hash verification' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S11 failed remote rename leaves no finals and no trigger' {
    $ctx = New-StagingTestContext 's11'
    Set-StubEnv 'fail-rename' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $finals = @()
    if (Test-Path -LiteralPath (Get-StubStagedDir)) { $finals = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File) }
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'remote rename failed') -and ($finals.Count -eq 0)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'rename failure refused; no final names, no trigger' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; finals {1}; tail: {2}" -f $r.Exit, $finals.Count, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S12 rehearsal after normal staging creates ONLY DEPLOY-DRYRUN' {
    $ctx = New-StagingTestContext 's12'
    $r1 = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    if ($r1.Exit -ne 0) { return @{ Status = 'FAIL'; Detail = ("prerequisite normal staging failed; exit {0}" -f $r1.Exit) } }
    $staged = Get-StubStagedDir
    $validateBefore = [System.IO.File]::ReadAllText((Join-Path $staged 'VALIDATE'))
    $rehearseLog = Join-Path $fixtureRoot 's12-rehearse.log'
    Set-StubEnv 'normal' $ctx.Remote $rehearseLog
    try { $r2 = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-Rehearse')) } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r2.Exit -ne 0) { $problems += ("rehearsal exit {0}" -f $r2.Exit) }
    if (-not (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY-DRYRUN'))) { $problems += 'DEPLOY-DRYRUN missing' }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if ((Test-Path -LiteralPath (Join-Path $staged 'VALIDATE')) -and ([System.IO.File]::ReadAllText((Join-Path $staged 'VALIDATE')) -ne $validateBefore)) { $problems += 'VALIDATE modified by rehearsal' }
    if (Test-Path -LiteralPath $rehearseLog) {
        $puts = @(Get-Content -LiteralPath $rehearseLog | Where-Object { $_ -match '^put\s' })
        if ($puts.Count -ne 1) { $problems += ("{0} put lines in rehearsal (expected exactly 1: the trigger)" -f $puts.Count) }
    } else { $problems += 'rehearsal log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'DEPLOY-DRYRUN created; VALIDATE untouched; no DEPLOY; rehearsal uploaded only the trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S13 partial rename failure is automatically restored to the verified pre-run state' {
    $ctx = New-StagingTestContext 's13'
    $staged = Get-StubStagedDir
    New-Item -ItemType Directory -Path $staged -Force | Out-Null
    # Pre-state: ONLY an old latest.json exists remotely (the exe final does not).
    [System.IO.File]::WriteAllText((Join-Path $staged 'latest.json'), 'OLD-MANIFEST', (New-Object System.Text.UTF8Encoding($false)))
    Set-StubEnv 'fail-rename-partial' $ctx.Remote '' 2
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'remote rename failed') { $problems += 'missing failure phrase' }
    if ($r.Output -notmatch 'automatic restoration COMPLETED') { $problems += 'missing restoration-completed report' }
    # Pre-run state must be preserved EXACTLY: only the old latest.json remains.
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 1 -or $files[0].Name -ne 'latest.json') {
        $problems += ("remote finals after restore: {0}" -f (@($files | ForEach-Object { $_.Name }) -join ','))
    }
    if ((Test-Path -LiteralPath (Join-Path $staged 'latest.json'))) {
        if ([System.IO.File]::ReadAllText((Join-Path $staged 'latest.json')) -ne 'OLD-MANIFEST') { $problems += 'restored latest.json content differs from the pre-run backup' }
    }
    foreach ($forbidden in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json.sig', 'VALIDATE', 'DEPLOY', 'DEPLOY-DRYRUN')) {
        if (Test-Path -LiteralPath (Join-Path $staged $forbidden)) { $problems += "unexpected remote file: $forbidden" }
    }
    $leftovers = @($files | Where-Object { $_.Name -match '\.upload-' })
    if ($leftovers.Count -gt 0) { $problems += ("tmp leftovers: {0}" -f (@($leftovers | ForEach-Object { $_.Name }) -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'partial rename failure auto-restored: pre-run state exact, no finals/trigger leaked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S14 total rename failure with pre-existing finals restores byte-identical pre-state' {
    $ctx = New-StagingTestContext 's14'
    $staged = Get-StubStagedDir
    New-Item -ItemType Directory -Path $staged -Force | Out-Null
    $pre = [ordered]@{ 'ABDiskAnalyzer-1.2.0.exe' = 'OLD-EXE-CONTENT'; 'latest.json' = 'OLD-MANIFEST'; 'latest.json.sig' = 'OLD-SIG'; 'VALIDATE' = 'OLD-TRIGGER' }
    foreach ($k in $pre.Keys) { [System.IO.File]::WriteAllText((Join-Path $staged $k), $pre[$k], (New-Object System.Text.UTF8Encoding($false))) }
    Set-StubEnv 'fail-rename' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'remote rename failed') { $problems += 'missing failure phrase' }
    if ($r.Output -notmatch 'automatic restoration COMPLETED') { $problems += 'missing restoration-completed report' }
    foreach ($k in $pre.Keys) {
        $p = Join-Path $staged $k
        if (-not (Test-Path -LiteralPath $p)) { $problems += "pre-existing remote file lost: $k" }
        elseif ([System.IO.File]::ReadAllText($p) -ne $pre[$k]) { $problems += "restored content differs: $k" }
    }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 4) { $problems += ("remote file count {0} (expected 4: 3 finals + old trigger)" -f $files.Count) }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY-DRYRUN')) { $problems += 'DEPLOY-DRYRUN exists (must never happen after failed staging)' }
    $leftovers = @($files | Where-Object { $_.Name -match '\.upload-' })
    if ($leftovers.Count -gt 0) { $problems += ("tmp leftovers: {0}" -f (@($leftovers | ForEach-Object { $_.Name }) -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'total rename failure auto-restored; pre-run remote state byte-identical; no trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S15 unresolvable restoration reports the exact remaining remote state and recovery instructions' {
    $ctx = New-StagingTestContext 's15'
    $staged = Get-StubStagedDir
    New-Item -ItemType Directory -Path $staged -Force | Out-Null
    # Pre-state: an old exe final exists. The exe rename SUCCEEDS (overwriting it);
    # the manifest/sig renames fail. The stub is then told to refuse puts to the exe
    # FINAL leaf, so the automatic restoration put CANNOT complete.
    [System.IO.File]::WriteAllText((Join-Path $staged 'ABDiskAnalyzer-1.2.0.exe'), 'OLD-EXE-CONTENT', (New-Object System.Text.UTF8Encoding($false)))
    Set-StubEnv 'fail-rename-partial,fail-put-final' $ctx.Remote '' 2 'ABDiskAnalyzer-1.2.0.exe'
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'remote rename failed') { $problems += 'missing failure phrase' }
    if ($r.Output -notmatch 'could NOT be completed') { $problems += 'missing incomplete-restoration report' }
    # The exact remaining state must be reported: the unresolved exe final is named.
    if ($r.Output -notmatch 'UNRESOLVED:.*ABDiskAnalyzer-1\.2\.0\.exe') { $problems += 'unresolved exe not reported in the remaining-state list' }
    # Recovery instructions must name the local backup directory.
    if ($r.Output -notmatch 'abda-staging-backup-') { $problems += 'recovery instructions do not name the backup directory' }
    # No trigger of any kind may exist after unsuccessful staging.
    foreach ($forbidden in @('VALIDATE', 'DEPLOY', 'DEPLOY-DRYRUN', 'latest.json', 'latest.json.sig')) {
        if (Test-Path -LiteralPath (Join-Path $staged $forbidden)) { $problems += "unexpected remote file: $forbidden" }
    }
    # The unexpected exe final remains (restoration could not revert it) - exactly one file.
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 1 -or $files[0].Name -ne 'ABDiskAnalyzer-1.2.0.exe') {
        $problems += ("remaining remote files: {0}" -f (@($files | ForEach-Object { $_.Name }) -join ','))
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'incomplete restoration reported with exact remaining state + backup recovery path; no trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S16 initial remote listing failure (nonzero exit) aborts staging before ANY transfer' {
    $ctx = New-StagingTestContext 's16'
    $logFile = Join-Path $fixtureRoot 's16-sftp.log'
    Set-StubEnv 'fail-ls-dir' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (a failed listing must abort staging)' }
    if ($r.Output -notmatch 'initial remote directory listing') { $problems += 'missing fail-closed abort phrase' }
    if ($r.Output -notmatch 'staging is BLOCKED') { $problems += 'missing BLOCKED phrase' }
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if ($staged.Count -ne 0) { $problems += ("{0} files in remote staging dir (expected 0)" -f $staged.Count) }
    if (Test-Path -LiteralPath $logFile) {
        $transferLines = @(Get-Content -LiteralPath $logFile | Where-Object { $_ -notmatch '^ls -l\s' })
        if ($transferLines.Count -ne 0) { $problems += ("{0} non-listing sftp operations logged (expected 0): {1}" -f $transferLines.Count, (@($transferLines | Select-Object -First 3) -join ' | ')) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'failed initial listing aborts before any upload/rename/removal; remote untouched' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S17 initial remote listing timeout/failure is never treated as an empty directory' {
    $ctx = New-StagingTestContext 's17'
    $logFile = Join-Path $fixtureRoot 's17-sftp.log'
    Set-StubEnv 'timeout-ls-dir' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (a timed-out listing must abort staging)' }
    if ($r.Output -notmatch 'initial remote directory listing') { $problems += 'missing fail-closed abort phrase' }
    if ($r.Output -notmatch 'UNKNOWN') { $problems += 'missing UNKNOWN-state phrase' }
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if ($staged.Count -ne 0) { $problems += ("{0} files in remote staging dir (expected 0)" -f $staged.Count) }
    if (Test-Path -LiteralPath $logFile) {
        $transferLines = @(Get-Content -LiteralPath $logFile | Where-Object { $_ -notmatch '^ls -l\s' })
        if ($transferLines.Count -ne 0) { $problems += ("{0} non-listing sftp operations logged (expected 0)" -f $transferLines.Count) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'timed-out listing fails closed; unknown remote state is never interpreted as empty' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S18 unexpected (unparseable) listing output fails closed even when the listing exits 0' {
    $ctx = New-StagingTestContext 's18'
    $logFile = Join-Path $fixtureRoot 's18-sftp.log'
    Set-StubEnv 'junk-ls-dir' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (unparseable listing output must abort staging)' }
    if ($r.Output -notmatch 'unexpected, unparseable line') { $problems += 'missing unparseable-line phrase' }
    if ($r.Output -notmatch 'staging is BLOCKED') { $problems += 'missing BLOCKED phrase' }
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if ($staged.Count -ne 0) { $problems += ("{0} files in remote staging dir (expected 0)" -f $staged.Count) }
    if (Test-Path -LiteralPath $logFile) {
        $transferLines = @(Get-Content -LiteralPath $logFile | Where-Object { $_ -notmatch '^ls -l\s' })
        if ($transferLines.Count -ne 0) { $problems += ("{0} non-listing sftp operations logged (expected 0)" -f $transferLines.Count) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'exit-0 listing with unparseable output cannot silently bypass collision detection; staging blocked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S19 a genuinely empty remote staging directory (successful listing, zero entries) is accepted and staging succeeds' {
    $ctx = New-StagingTestContext 's19'
    $staged = Get-StubStagedDir
    $pre = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    $problems = @()
    if ($pre.Count -ne 0) { $problems += ("pre-state not empty: {0}" -f $pre.Count) }
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if (-not (Test-Path -LiteralPath (Join-Path $staged $n))) { $problems += "missing $n" }
    }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'genuinely empty directory (the only accepted empty state) allows normal staging' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S20 a pre-existing VALIDATE trigger survives a partial rename failure untouched; recovery never rewrites it' {
    $ctx = New-StagingTestContext 's20'
    $staged = Get-StubStagedDir
    $logFile = Join-Path $fixtureRoot 's20-sftp.log'
    [System.IO.File]::WriteAllText((Join-Path $staged 'VALIDATE'), 'OLD-TRIGGER', (New-Object System.Text.UTF8Encoding($false)))
    Set-StubEnv 'fail-rename-partial' $ctx.Remote $logFile 2
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'remote rename failed') { $problems += 'missing failure phrase' }
    if (-not (Test-Path -LiteralPath (Join-Path $staged 'VALIDATE'))) { $problems += 'pre-existing VALIDATE trigger was removed' }
    elseif ([System.IO.File]::ReadAllText((Join-Path $staged 'VALIDATE')) -ne 'OLD-TRIGGER') { $problems += 'pre-existing VALIDATE trigger content was rewritten' }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY-DRYRUN')) { $problems += 'DEPLOY-DRYRUN exists (must never appear after failed staging)' }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 1 -or $files[0].Name -ne 'VALIDATE') { $problems += ("remote files after recovery: {0}" -f (@($files | ForEach-Object { $_.Name }) -join ',')) }
    # Log-level proof: recovery must never PUT, RENAME or RM a trigger file.
    if (Test-Path -LiteralPath $logFile) {
        $triggerWriteLines = @(Get-Content -LiteralPath $logFile | Where-Object { ($_ -match 'VALIDATE|DEPLOY') -and ($_ -notmatch '^ls -l\s') })
        if ($triggerWriteLines.Count -ne 0) { $problems += ("trigger write operations logged: {0}" -f (@($triggerWriteLines | Select-Object -First 3) -join ' | ')) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'pre-existing VALIDATE byte-identical after partial rename failure; recovery performed zero trigger writes' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S21 a pre-existing DEPLOY-DRYRUN trigger survives a total rename failure untouched; DEPLOY is never created' {
    $ctx = New-StagingTestContext 's21'
    $staged = Get-StubStagedDir
    $logFile = Join-Path $fixtureRoot 's21-sftp.log'
    [System.IO.File]::WriteAllText((Join-Path $staged 'DEPLOY-DRYRUN'), 'OLD-DRYRUN', (New-Object System.Text.UTF8Encoding($false)))
    Set-StubEnv 'fail-rename' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'remote rename failed') { $problems += 'missing failure phrase' }
    if (-not (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY-DRYRUN'))) { $problems += 'pre-existing DEPLOY-DRYRUN trigger was removed' }
    elseif ([System.IO.File]::ReadAllText((Join-Path $staged 'DEPLOY-DRYRUN')) -ne 'OLD-DRYRUN') { $problems += 'pre-existing DEPLOY-DRYRUN trigger content was rewritten' }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if (Test-Path -LiteralPath (Join-Path $staged 'VALIDATE')) { $problems += 'VALIDATE exists (must never appear after failed staging)' }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 1 -or $files[0].Name -ne 'DEPLOY-DRYRUN') { $problems += ("remote files after recovery: {0}" -f (@($files | ForEach-Object { $_.Name }) -join ',')) }
    if (Test-Path -LiteralPath $logFile) {
        $triggerWriteLines = @(Get-Content -LiteralPath $logFile | Where-Object { ($_ -match 'DEPLOY') -and ($_ -notmatch '^ls -l\s') })
        if ($triggerWriteLines.Count -ne 0) { $problems += ("trigger write operations logged: {0}" -f (@($triggerWriteLines | Select-Object -First 3) -join ' | ')) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'pre-existing DEPLOY-DRYRUN byte-identical after total rename failure; no DEPLOY, no VALIDATE' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S22 recovery never rewrites ANY trigger file (log-level proof across a partial rename failure)' {
    $ctx = New-StagingTestContext 's22'
    $staged = Get-StubStagedDir
    $logFile = Join-Path $fixtureRoot 's22-sftp.log'
    $pre = [ordered]@{ 'VALIDATE' = 'OLD-TRIGGER'; 'DEPLOY-DRYRUN' = 'OLD-DRYRUN'; 'latest.json' = 'OLD-MANIFEST' }
    foreach ($k in $pre.Keys) { [System.IO.File]::WriteAllText((Join-Path $staged $k), $pre[$k], (New-Object System.Text.UTF8Encoding($false))) }
    Set-StubEnv 'fail-rename-partial' $ctx.Remote $logFile 2
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if (-not ((Test-Path -LiteralPath (Join-Path $staged 'VALIDATE')) -and ([System.IO.File]::ReadAllText((Join-Path $staged 'VALIDATE')) -eq 'OLD-TRIGGER'))) { $problems += 'VALIDATE trigger not preserved byte-identically' }
    if (-not ((Test-Path -LiteralPath (Join-Path $staged 'DEPLOY-DRYRUN')) -and ([System.IO.File]::ReadAllText((Join-Path $staged 'DEPLOY-DRYRUN')) -eq 'OLD-DRYRUN'))) { $problems += 'DEPLOY-DRYRUN trigger not preserved byte-identically' }
    if (-not ((Test-Path -LiteralPath (Join-Path $staged 'latest.json')) -and ([System.IO.File]::ReadAllText((Join-Path $staged 'latest.json')) -eq 'OLD-MANIFEST'))) { $problems += 'pre-run latest.json not restored' }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if (Test-Path -LiteralPath $logFile) {
        $triggerWriteLines = @(Get-Content -LiteralPath $logFile | Where-Object { ($_ -match 'VALIDATE|DEPLOY') -and ($_ -notmatch '^ls -l\s') })
        if ($triggerWriteLines.Count -ne 0) { $problems += ("trigger write operations logged: {0}" -f (@($triggerWriteLines | Select-Object -First 3) -join ' | ')) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'both trigger types byte-identical after recovery; zero trigger writes at the sftp level' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S23 a failed directory listing during recovery is never interpreted as proof of absence' {
    $ctx = New-StagingTestContext 's23'
    $staged = Get-StubStagedDir
    # Container-listing #2 (the recovery listing) fails: the script must report the
    # exact UNRESOLVED state instead of assuming the removals succeeded.
    Set-StubEnv 'fail-rename' $ctx.Remote '' 0 '' 2
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'could NOT be completed') { $problems += 'missing incomplete-restoration report' }
    if ($r.Output -notmatch 'UNRESOLVED:.*ABDiskAnalyzer-1\.2\.0\.exe') { $problems += 'unresolved exe not reported' }
    if ($r.Output -notmatch 'UNRESOLVED:.*latest\.json\.sig') { $problems += 'unresolved sig not reported' }
    foreach ($forbidden in @('VALIDATE', 'DEPLOY', 'DEPLOY-DRYRUN')) {
        if (Test-Path -LiteralPath (Join-Path $staged $forbidden)) { $problems += "unexpected remote file: $forbidden" }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'failed recovery listing fails closed; unresolved finals reported verbatim, never assumed absent' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S24 failed final artifact verification initiates recovery BEFORE any validation trigger' {
    $ctx = New-StagingTestContext 's24'
    $staged = Get-StubStagedDir
    # corrupt-final flips the last byte of the rename OUTPUTS: sizes stay correct (size
    # verification passes) but the final download-back hash verification must fail.
    Set-StubEnv 'corrupt-final' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'final artifact hash verification failed') { $problems += 'missing hash-verification failure phrase' }
    if ($r.Output -notmatch 'automatic restoration COMPLETED') { $problems += 'missing restoration-completed report' }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 0) { $problems += ("remote files after recovery: {0}" -f (@($files | ForEach-Object { $_.Name }) -join ',')) }
    foreach ($forbidden in @('VALIDATE', 'DEPLOY', 'DEPLOY-DRYRUN')) {
        if (Test-Path -LiteralPath (Join-Path $staged $forbidden)) { $problems += "unexpected remote file: $forbidden" }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'corrupt finals caught by hash verification; recovery removed them; no trigger created' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S25 remote files outside the artifact set are never modified or removed' {
    $ctx = New-StagingTestContext 's25'
    $staged = Get-StubStagedDir
    $pre = [ordered]@{ 'README.txt' = 'KEEP-ME'; 'VALIDATE' = 'OLD-TRIGGER'; 'DEPLOY-DRYRUN' = 'OLD-DRYRUN' }
    foreach ($k in $pre.Keys) { [System.IO.File]::WriteAllText((Join-Path $staged $k), $pre[$k], (New-Object System.Text.UTF8Encoding($false))) }
    Set-StubEnv 'fail-rename' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    foreach ($k in $pre.Keys) {
        $p = Join-Path $staged $k
        if (-not (Test-Path -LiteralPath $p)) { $problems += "pre-existing remote file lost: $k" }
        elseif ([System.IO.File]::ReadAllText($p) -ne $pre[$k]) { $problems += "pre-existing remote file modified: $k" }
    }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 3) { $problems += ("remote file count {0} (expected exactly the 3 pre-existing files)" -f $files.Count) }
    $leftovers = @($files | Where-Object { $_.Name -match '\.upload-' })
    if ($leftovers.Count -gt 0) { $problems += ("tmp leftovers: {0}" -f (@($leftovers | ForEach-Object { $_.Name }) -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'unrelated remote files (README, triggers) byte-identical; nothing added or removed' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S26 an unsuccessful staging never requests validation (log-level guard for both trigger names)' {
    $ctx = New-StagingTestContext 's26'
    $staged = Get-StubStagedDir
    $logFile = Join-Path $fixtureRoot 's26-sftp.log'
    [System.IO.File]::WriteAllText((Join-Path $staged 'VALIDATE'), 'OLD-TRIGGER', (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $staged 'DEPLOY-DRYRUN'), 'OLD-DRYRUN', (New-Object System.Text.UTF8Encoding($false)))
    Set-StubEnv 'fail-rename-partial' $ctx.Remote $logFile 2
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'remote rename failed') { $problems += 'missing failure phrase' }
    if (Test-Path -LiteralPath $logFile) {
        $validationRequests = @(Get-Content -LiteralPath $logFile | Where-Object { ($_ -match 'VALIDATE|DEPLOY') -and ($_ -notmatch '^ls -l\s') })
        if ($validationRequests.Count -ne 0) { $problems += ("validation/trigger operations logged after unsuccessful staging: {0}" -f (@($validationRequests | Select-Object -First 3) -join ' | ')) }
    } else { $problems += 'stub log missing' }
    # The pre-existing triggers must be untouched (content identical).
    if ([System.IO.File]::ReadAllText((Join-Path $staged 'VALIDATE')) -ne 'OLD-TRIGGER') { $problems += 'VALIDATE modified' }
    if ([System.IO.File]::ReadAllText((Join-Path $staged 'DEPLOY-DRYRUN')) -ne 'OLD-DRYRUN') { $problems += 'DEPLOY-DRYRUN modified' }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'no put/rename/rm of any trigger after unsuccessful staging; pre-existing triggers untouched' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- Windows OpenSSH listing compatibility + size-verification recovery tests ----------------------------

Invoke-Test 'S27 Windows OpenSSH listing shape (echoes, masked perms, absolute paths) stages end-to-end with correct collision backups' {
    $ctx = New-StagingTestContext 's27'
    $staged = Get-StubStagedDir
    $logFile = Join-Path $fixtureRoot 's27-sftp.log'
    # Pre-state: OLD latest.json/.sig collide with the new finals; an old VALIDATE
    # trigger exists. The exe final does NOT pre-exist (new artifact of this run).
    $pre = [ordered]@{ 'latest.json' = 'OLD-MANIFEST'; 'latest.json.sig' = 'OLD-SIG'; 'VALIDATE' = 'OLD-TRIGGER' }
    foreach ($k in $pre.Keys) { [System.IO.File]::WriteAllText((Join-Path $staged $k), $pre[$k], (New-Object System.Text.UTF8Encoding($false))) }
    $backupsBefore = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-staging-backup-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    Set-StubEnv 'winopenssh-ls' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
    # Collision detection must work even though the listing prints ABSOLUTE remote paths
    # (the old parser stored full paths, so name-based collision detection silently failed).
    if ($r.Output -notmatch 'Remote collisions.*latest\.json\.sig.*VALIDATE') { $problems += 'collisions not detected/reported through the Windows-format listing' }
    # Size + hash verification must PASS through the echoed/masked/absolute-path output
    if ($r.Output -notmatch 'Remote size verification: PASS') { $problems += 'step-2 size verification did not pass through the Windows-format listing' }
    if ($r.Output -notmatch 'Download-back hash verification: PASS') { $problems += 'step-3 hash verification did not pass' }
    # All finals present; the exe is byte-identical to the local candidate; trigger re-authorized
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if (-not (Test-Path -LiteralPath (Join-Path $staged $n))) { $problems += "missing $n" }
    }
    if ((Test-Path -LiteralPath (Join-Path $staged 'ABDiskAnalyzer-1.2.0.exe'))) {
        if ((Get-Sha256Hex (Join-Path $staged 'ABDiskAnalyzer-1.2.0.exe')) -ne (Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe'))) { $problems += 'remote exe differs from the candidate' }
    }
    $expectedTrigger = ((Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json')) + '  1.2.0')
    if ((Test-Path -LiteralPath (Join-Path $staged 'VALIDATE'))) {
        if ([System.IO.File]::ReadAllText((Join-Path $staged 'VALIDATE')) -ne $expectedTrigger) { $problems += 'VALIDATE content is not the exact publication-authorization hash' }
    }
    # Exactly ONE new backup dir, containing exactly the two replaced FINAL files (never the trigger)
    $backupsAfter = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-staging-backup-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    $newBackups = @($backupsAfter | Where-Object { $backupsBefore -notcontains $_ })
    if ($newBackups.Count -ne 1) { $problems += ("{0} new backup dirs (expected exactly 1)" -f $newBackups.Count) }
    else {
        $bnames = @((Get-ChildItem -LiteralPath $newBackups[0] -File) | ForEach-Object { $_.Name } | Sort-Object)
        if (($bnames -join ',') -ne 'latest.json,latest.json.sig') { $problems += ("backup contains [{0}] (expected exactly latest.json,latest.json.sig - triggers are NEVER backed up)" -f ($bnames -join ',')) }
        if (-not ((Test-Path -LiteralPath (Join-Path $newBackups[0] 'latest.json')) -and ([System.IO.File]::ReadAllText((Join-Path $newBackups[0] 'latest.json')) -eq 'OLD-MANIFEST'))) { $problems += 'backup latest.json is not the verified pre-run content' }
        if (-not ((Test-Path -LiteralPath (Join-Path $newBackups[0] 'latest.json.sig')) -and ([System.IO.File]::ReadAllText((Join-Path $newBackups[0] 'latest.json.sig')) -eq 'OLD-SIG'))) { $problems += 'backup latest.json.sig is not the verified pre-run content' }
    }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY-DRYRUN')) { $problems += 'DEPLOY-DRYRUN exists (must never appear after a plain staging run)' }
    $leftovers = @(Get-ChildItem -LiteralPath $staged -File | Where-Object { $_.Name -match '\.upload-' })
    if ($leftovers.Count -gt 0) { $problems += ("tmp leftovers: {0}" -f (@($leftovers | ForEach-Object { $_.Name }) -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'Windows OpenSSH listing shape fully normalized: echoes ignored, collisions detected by name, backups correct, size verification accurate' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S28 Windows OpenSSH listing of a genuinely empty remote directory (echo-only output) is accepted as empty' {
    $ctx = New-StagingTestContext 's28'
    $staged = Get-StubStagedDir
    $pre = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    $problems = @()
    if ($pre.Count -ne 0) { $problems += ("pre-state not empty: {0}" -f $pre.Count) }
    Set-StubEnv 'winopenssh-ls' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
    if ($r.Output -notmatch 'No remote collisions') { $problems += 'empty remote should report no collisions' }
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if (-not (Test-Path -LiteralPath (Join-Path $staged $n))) { $problems += "missing $n" }
    }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'echo-only listing of an empty directory is a trusted empty state (never UNKNOWN); staging succeeds' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S29 a remote filename containing spaces survives staging intact (Windows OpenSSH absolute-path listing)' {
    $ctx = New-StagingTestContext 's29'
    $staged = Get-StubStagedDir
    [System.IO.File]::WriteAllText((Join-Path $staged 'release notes final.txt'), 'KEEP-ME', (New-Object System.Text.UTF8Encoding($false)))
    Set-StubEnv 'winopenssh-ls' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Select-Object -Last 2) -join ' | ')) }
    $p = Join-Path $staged 'release notes final.txt'
    if (-not (Test-Path -LiteralPath $p)) { $problems += 'spaced filename was removed' }
    elseif ([System.IO.File]::ReadAllText($p) -ne 'KEEP-ME') { $problems += 'spaced filename content changed' }
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if (-not (Test-Path -LiteralPath (Join-Path $staged $n))) { $problems += "missing $n" }
    }
    if (Test-Path -LiteralPath (Join-Path $staged 'DEPLOY')) { $problems += 'DEPLOY trigger exists (must never happen)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'filename with spaces parsed from the absolute-path listing and preserved byte-identically' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S30 listing output with foreign paths and traversal fails closed before ANY transfer' {
    $ctx = New-StagingTestContext 's30'
    $logFile = Join-Path $fixtureRoot 's30-sftp.log'
    Set-StubEnv 'badpath-ls' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (foreign/traversal listing output must abort staging)' }
    if ($r.Output -notmatch 'unexpected, unparseable line') { $problems += 'missing unparseable-line phrase' }
    if ($r.Output -notmatch 'staging is BLOCKED') { $problems += 'missing BLOCKED phrase' }
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if ($staged.Count -ne 0) { $problems += ("{0} files in remote staging dir (expected 0)" -f $staged.Count) }
    if (Test-Path -LiteralPath $logFile) {
        $transferLines = @(Get-Content -LiteralPath $logFile | Where-Object { $_ -notmatch '^ls -l\s' })
        if ($transferLines.Count -ne 0) { $problems += ("{0} non-listing sftp operations logged (expected 0): {1}" -f $transferLines.Count, (@($transferLines | Select-Object -First 3) -join ' | ')) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'foreign (/etc/passwd) and traversal (../evil) listing lines rejected; staging blocked before any transfer' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S31 ambiguous duplicate listing entries fail closed even when the listing exits 0' {
    $ctx = New-StagingTestContext 's31'
    $logFile = Join-Path $fixtureRoot 's31-sftp.log'
    Set-StubEnv 'dup-ls' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (ambiguous duplicate entries must abort staging)' }
    if ($r.Output -notmatch 'unexpected, unparseable line') { $problems += 'missing unparseable-line phrase' }
    if ($r.Output -notmatch 'staging is BLOCKED') { $problems += 'missing BLOCKED phrase' }
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if ($staged.Count -ne 0) { $problems += ("{0} files in remote staging dir (expected 0)" -f $staged.Count) }
    if (Test-Path -LiteralPath $logFile) {
        $transferLines = @(Get-Content -LiteralPath $logFile | Where-Object { $_ -notmatch '^ls -l\s' })
        if ($transferLines.Count -ne 0) { $problems += ("{0} non-listing sftp operations logged (expected 0)" -f $transferLines.Count) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'duplicate normalized names are ambiguous and fail closed; staging blocked before any transfer' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S32 an unrecognized command echo in listing output fails closed (only echoes of commands the tool itself issues are ignored)' {
    $ctx = New-StagingTestContext 's32'
    $logFile = Join-Path $fixtureRoot 's32-sftp.log'
    Set-StubEnv 'bad-echo-ls' $ctx.Remote $logFile
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (an unrecognized echo must abort staging)' }
    if ($r.Output -notmatch 'unexpected, unparseable line') { $problems += 'missing unparseable-line phrase' }
    if ($r.Output -notmatch 'staging is BLOCKED') { $problems += 'missing BLOCKED phrase' }
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if ($staged.Count -ne 0) { $problems += ("{0} files in remote staging dir (expected 0)" -f $staged.Count) }
    if (Test-Path -LiteralPath $logFile) {
        $transferLines = @(Get-Content -LiteralPath $logFile | Where-Object { $_ -notmatch '^ls -l\s' })
        if ($transferLines.Count -ne 0) { $problems += ("{0} non-listing sftp operations logged (expected 0)" -f $transferLines.Count) }
    } else { $problems += 'stub log missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'an echo of a command the tool never issues (sftp> rm ...) is untrusted; staging blocked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S33 final size mismatch after successful renames routes through automatic recovery (empty pre-state)' {
    $ctx = New-StagingTestContext 's33'
    $staged = Get-StubStagedDir
    # size-final appends one byte to every rename OUTPUT: renames succeed, so step 5's
    # final SIZE verification is the first failure point - it must now route through
    # Invoke-StagingFailureRecovery (previously it bypassed recovery entirely).
    Set-StubEnv 'size-final' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'final artifact size verification failed') { $problems += 'missing size-verification failure phrase' }
    if ($r.Output -notmatch 'automatic restoration COMPLETED') { $problems += 'missing restoration-completed report' }
    if ($r.Output -notmatch 'removed: ABDiskAnalyzer-1\.2\.0\.exe, latest\.json, latest\.json\.sig') { $problems += 'removed list does not name all three run-created finals' }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 0) { $problems += ("remote files after recovery: {0}" -f (@($files | ForEach-Object { $_.Name }) -join ',')) }
    foreach ($forbidden in @('VALIDATE', 'DEPLOY', 'DEPLOY-DRYRUN')) {
        if (Test-Path -LiteralPath (Join-Path $staged $forbidden)) { $problems += "unexpected remote file: $forbidden" }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'final size mismatch after successful renames triggered recovery; all three run-created finals removed+confirmed absent; no trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S34 final size mismatch restores replaced pre-run finals byte-identically' {
    $ctx = New-StagingTestContext 's34'
    $staged = Get-StubStagedDir
    $pre = [ordered]@{ 'ABDiskAnalyzer-1.2.0.exe' = 'OLD-EXE-CONTENT'; 'latest.json' = 'OLD-MANIFEST'; 'latest.json.sig' = 'OLD-SIG' }
    foreach ($k in $pre.Keys) { [System.IO.File]::WriteAllText((Join-Path $staged $k), $pre[$k], (New-Object System.Text.UTF8Encoding($false))) }
    $backupsBefore = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-staging-backup-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    Set-StubEnv 'size-final' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'final artifact size verification failed') { $problems += 'missing size-verification failure phrase' }
    if ($r.Output -notmatch 'automatic restoration COMPLETED') { $problems += 'missing restoration-completed report' }
    if ($r.Output -notmatch 'restored: ABDiskAnalyzer-1\.2\.0\.exe, latest\.json, latest\.json\.sig; removed: none') { $problems += 'restored list does not name all three replaced finals' }
    foreach ($k in $pre.Keys) {
        $p = Join-Path $staged $k
        if (-not (Test-Path -LiteralPath $p)) { $problems += "pre-existing remote file lost: $k" }
        elseif ([System.IO.File]::ReadAllText($p) -ne $pre[$k]) { $problems += "restored content differs: $k" }
    }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 3) { $problems += ("remote file count {0} (expected exactly the 3 pre-existing finals)" -f $files.Count) }
    foreach ($forbidden in @('VALIDATE', 'DEPLOY', 'DEPLOY-DRYRUN')) {
        if (Test-Path -LiteralPath (Join-Path $staged $forbidden)) { $problems += "unexpected remote file: $forbidden" }
    }
    # The verified pre-run backup must exist with exactly the three replaced finals.
    $backupsAfter = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-staging-backup-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    $newBackups = @($backupsAfter | Where-Object { $backupsBefore -notcontains $_ })
    if ($newBackups.Count -ne 1) { $problems += ("{0} new backup dirs (expected exactly 1)" -f $newBackups.Count) }
    else {
        $bnames = @((Get-ChildItem -LiteralPath $newBackups[0] -File) | ForEach-Object { $_.Name } | Sort-Object)
        if (($bnames -join ',') -ne 'ABDiskAnalyzer-1.2.0.exe,latest.json,latest.json.sig') { $problems += ("backup contains [{0}]" -f ($bnames -join ',')) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'size mismatch after renames restored all replaced finals byte-identically from the verified backup; no trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S35 unresolved removal failures are reported verbatim after a final size mismatch (fail-rm)' {
    $ctx = New-StagingTestContext 's35'
    $staged = Get-StubStagedDir
    # size-final fails step 5; fail-rm makes every recovery rm fail, so the three
    # run-created finals REMAIN and must be reported as UNRESOLVED - never as removed.
    Set-StubEnv 'size-final,fail-rm' $ctx.Remote ''
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'final artifact size verification failed') { $problems += 'missing size-verification failure phrase' }
    if ($r.Output -notmatch 'could NOT be completed') { $problems += 'missing incomplete-restoration report' }
    if ($r.Output -notmatch 'UNRESOLVED: ABDiskAnalyzer-1\.2\.0\.exe, latest\.json, latest\.json\.sig') { $problems += 'UNRESOLVED list does not name all three remaining finals' }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 3) { $problems += ("remote file count {0} (expected exactly the 3 unresolved finals)" -f $files.Count) }
    foreach ($forbidden in @('VALIDATE', 'DEPLOY', 'DEPLOY-DRYRUN')) {
        if (Test-Path -LiteralPath (Join-Path $staged $forbidden)) { $problems += "unexpected remote file: $forbidden" }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'rm failures during recovery are never reported as success; exact remaining state listed verbatim; no trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'S36 unresolved restoration failures are reported verbatim after a final size mismatch (fail-put-final)' {
    $ctx = New-StagingTestContext 's36'
    $staged = Get-StubStagedDir
    # Pre-state: only latest.json collides. size-final fails step 5; fail-put-final
    # refuses the restoration put of latest.json, so it must be reported UNRESOLVED
    # while the two run-created finals (exe, sig) are removed and confirmed absent.
    [System.IO.File]::WriteAllText((Join-Path $staged 'latest.json'), 'OLD-MANIFEST', (New-Object System.Text.UTF8Encoding($false)))
    $backupsBefore = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-staging-backup-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    Set-StubEnv 'size-final,fail-put-final' $ctx.Remote '' 0 'latest.json'
    try { $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common } finally { Set-StubEnv 'normal' $ctx.Remote '' }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 (staging must fail)' }
    if ($r.Output -notmatch 'final artifact size verification failed') { $problems += 'missing size-verification failure phrase' }
    if ($r.Output -notmatch 'could NOT be completed') { $problems += 'missing incomplete-restoration report' }
    if ($r.Output -notmatch 'UNRESOLVED: latest\.json') { $problems += 'UNRESOLVED list does not name latest.json' }
    if ($r.Output -notmatch 'removed\+confirmed absent: ABDiskAnalyzer-1\.2\.0\.exe, latest\.json\.sig') { $problems += 'removed list does not name the two removed finals' }
    $files = @(Get-ChildItem -LiteralPath $staged -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 1 -or $files[0].Name -ne 'latest.json') { $problems += ("remote files after recovery: {0}" -f (@($files | ForEach-Object { $_.Name }) -join ',')) }
    foreach ($forbidden in @('VALIDATE', 'DEPLOY', 'DEPLOY-DRYRUN')) {
        if (Test-Path -LiteralPath (Join-Path $staged $forbidden)) { $problems += "unexpected remote file: $forbidden" }
    }
    # The pre-run backup of the replaced final must still hold the verified OLD content.
    $backupsAfter = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-staging-backup-*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    $newBackups = @($backupsAfter | Where-Object { $backupsBefore -notcontains $_ })
    if ($newBackups.Count -ne 1) { $problems += ("{0} new backup dirs (expected exactly 1)" -f $newBackups.Count) }
    else {
        $bp = Join-Path $newBackups[0] 'latest.json'
        if (-not ((Test-Path -LiteralPath $bp) -and ([System.IO.File]::ReadAllText($bp) -eq 'OLD-MANIFEST'))) { $problems += 'backup latest.json is not the verified pre-run content' }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'failed restoration put reported UNRESOLVED verbatim; removed finals confirmed absent; backup preserved; no trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- status report tests (Get-ReleaseStatus.ps1) -------------------------------------------------------------------

Invoke-Test 'G1 status reports PENDING for missing candidate' {
    $fx = New-FixtureRepo 'g1' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'g1-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $r = Invoke-Tool 'Get-ReleaseStatus.ps1' @('-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-ProjectRoot', $fx)
    $ok = ($r.Exit -eq 0) -and ($r.Output -match 'PENDING') -and ($r.Output -match 'Overall: PENDING')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'missing candidate reported as PENDING (not success), exit 0' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}" -f $r.Exit) }
}

Invoke-Test 'G2 status reports FAIL for tampered candidate' {
    $fx = New-FixtureRepo 'g2' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'g2-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $signing = New-DisposableSigningFixture 'g2-keys'
    New-SignedCandidateFixture $ws '1.2.0' $signing | Out-Null
    $mp = Join-Path $ws '1.2.0\latest.json'
    $bytes = [System.IO.File]::ReadAllBytes($mp)
    $bytes[50] = $bytes[50] -bxor 0xFF
    [System.IO.File]::WriteAllBytes($mp, $bytes)
    $r = Invoke-Tool 'Get-ReleaseStatus.ps1' @('-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-ProjectRoot', $fx)
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'FAIL')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'tampered manifest reported as FAIL, exit non-zero' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}" -f $r.Exit) }
}

# ---------- release manager tests (Manage-Release.ps1) ----------------------------------------------------------------
# MG1-MG8 cover the central manager: action listing, fail-closed dispatch, status reporting,
# interactive-gate refusal under redirected stdin, request records, structured history logging
# and guided-workflow halt/resume. Everything is fixture-isolated; no production endpoint is
# contacted (the manager's -ProductionManifestUrl/-ProductionSignatureUrl seams point at
# fixture baselines wherever a stage needs one).

function Get-ManagerFixtureArgs([string]$Name, [string]$Version = '1.2.0') {
    # Isolated environment for the interactive manager: fixture repo + workspace + pending state.
    $fx = New-FixtureRepo ($Name + '-fx') -Version $Version -PendingVersion $Version
    # Step 69A.1: the readiness dashboard FAILS on a missing CHANGELOG.md and on a
    # missing/mismatched production trust key, and readiness FAIL rows now BLOCK the
    # guided workflow. Manager fixtures therefore provision BOTH so readiness carries
    # zero FAIL rows and the workflow halts exactly where each test intends.
    $changelog = "# Changelog`r`n`r`n## [Unreleased]`r`n`r`n- Automation fixture entry for release-tooling regression tests.`r`n"
    Write-TextNoBom -Path (Join-Path $fx 'CHANGELOG.md') -Text $changelog
    $srcTrustKey = Join-Path $PSScriptRoot '..\src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml'
    if (-not (Test-Path -LiteralPath $srcTrustKey)) { throw ("Committed public trust key not found: {0}" -f $srcTrustKey) }
    $dstTrustKey = Join-Path $fx 'src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml'
    New-Item -ItemType Directory -Path (Split-Path -Parent $dstTrustKey) -Force | Out-Null
    Copy-Item -LiteralPath $srcTrustKey -Destination $dstTrustKey -Force
    $ws = Join-Path $fixtureRoot ($Name + '-ws')
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    return [pscustomobject]@{
        Fx   = $fx
        Ws   = $ws
        Args = @('-ProjectRoot', $fx, '-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'))
    }
}

Invoke-Test 'MG1 manager -ListActions exits 0 and lists every supported action' {
    $f = Get-ManagerFixtureArgs 'mg1'
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-ListActions') + $f.Args)
    $names = @('status', 'readiness', 'app-tests', 'automation-tests', 'prepare', 'verify', 'sign', 'stage',
        'request-validation', 'request-rehearsal', 'approval', 'verify-published', 'github-info', 'guided',
        'history', 'open-dir')
    $missing = @($names | Where-Object { $r.Output -notmatch ('-Action\s+' + [regex]::Escape($_) + '\s') })
    if (($r.Exit -eq 0) -and ($missing.Count -eq 0)) {
        return @{ Status = 'PASS'; Detail = 'exit 0; all 16 action names listed' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; missing actions: {1}" -f $r.Exit, ($missing -join ',')) }
}

Invoke-Test 'MG2 manager unknown action fails closed with exit code 2' {
    $f = Get-ManagerFixtureArgs 'mg2'
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'no-such-action') + $f.Args)
    if (($r.Exit -eq 2) -and ($r.Output -match 'Unknown action:')) {
        return @{ Status = 'PASS'; Detail = 'unknown action refused with exit 2; nothing executed' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'MG3 manager status action reports PENDING and records history' {
    $f = Get-ManagerFixtureArgs 'mg3'
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'status') + $f.Args)
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'PENDING') { $problems += 'output lacks PENDING status rows' }
    $hp = Join-Path $f.Ws 'release-history.jsonl'
    $statusLines = 0
    if (Test-Path -LiteralPath $hp) {
        $statusLines = @([System.IO.File]::ReadAllLines($hp) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.operation -eq 'status' }).Count
    }
    if ($statusLines -lt 1) { $problems += 'no status history entry written' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'exit 0; PENDING rows reported verbatim; history records the status check' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'MG4 manager sign gate refuses without exact confirmation (signing child never runs)' {
    $f = Get-ManagerFixtureArgs 'mg4'
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'sign') + $f.Args)
    $failedLines = 0
    $hp = Join-Path $f.Ws 'release-history.jsonl'
    if (Test-Path -LiteralPath $hp) {
        $failedLines = @([System.IO.File]::ReadAllLines($hp) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.operation -eq 'sign' -and $_.result -eq 'Failed' }).Count
    }
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'Confirmation text did not match|non-interactive host detected') -and ($failedLines -ge 1)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'sign gate refused under redirected stdin; Sign-PreparedRelease.ps1 never invoked; failure recorded' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; refused={1}; failedHistory={2}" -f $r.Exit, ($r.Output -match 'Confirmation text did not match|non-interactive host detected'), $failedLines) }
}

Invoke-Test 'MG5 manager stage gate refuses without exact confirmation (no upload occurs)' {
    $f = Get-ManagerFixtureArgs 'mg5'
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'stage') + $f.Args)
    $failedLines = 0
    $hp = Join-Path $f.Ws 'release-history.jsonl'
    if (Test-Path -LiteralPath $hp) {
        $failedLines = @([System.IO.File]::ReadAllLines($hp) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.operation -eq 'stage' -and $_.result -eq 'Failed' }).Count
    }
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'Confirmation text did not match|non-interactive host detected') -and ($failedLines -ge 1)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'stage gate refused under redirected stdin; Stage-Release.ps1 never invoked; failure recorded' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; refused={1}; failedHistory={2}" -f $r.Exit, ($r.Output -match 'Confirmation text did not match|non-interactive host detected'), $failedLines) }
}

Invoke-Test 'MG6 manager request-validation writes a PENDING server-request record' {
    $f = Get-ManagerFixtureArgs 'mg6'
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'request-validation') + $f.Args)
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    $dir = Join-Path $f.Ws 'validation-requests'
    $recs = @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -ErrorAction SilentlyContinue)
    if ($recs.Count -ne 1) { $problems += ("{0} request record(s); expected exactly 1" -f $recs.Count) }
    else {
        $rec = ([System.IO.File]::ReadAllText($recs[0].FullName)) | ConvertFrom-Json
        if ([string]$rec.status -ne 'PENDING') { $problems += ("record status is '{0}', expected PENDING" -f $rec.status) }
        if ([string]$rec.version -ne '1.2.0') { $problems += ("record version is '{0}'" -f $rec.version) }
        if ([string]$rec.application -ne $ReleaseConfig.AppName) { $problems += 'record application mismatch' }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'one PENDING request record written; server outcome never fabricated' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'MG7 manager release history is structured JSONL and free of secret-like content' {
    $f = Get-ManagerFixtureArgs 'mg7'
    Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'status') + $f.Args) | Out-Null
    Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'request-validation') + $f.Args) | Out-Null
    Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'sign') + $f.Args) | Out-Null
    $problems = @()
    $hp = Join-Path $f.Ws 'release-history.jsonl'
    $lineCount = 0
    if (-not (Test-Path -LiteralPath $hp)) { $problems += 'history file missing' }
    else {
        $lines = @([System.IO.File]::ReadAllLines($hp) | Where-Object { $_.Trim() })
        $lineCount = $lines.Count
        if ($lines.Count -lt 3) { $problems += ("{0} history line(s); expected >= 3 (status, request-validation, sign)" -f $lines.Count) }
        foreach ($l in $lines) {
            $o = $null
            try { $o = $l | ConvertFrom-Json } catch { $problems += 'history line is not valid JSON'; continue }
            foreach ($k in @('utc', 'application', 'version', 'operation', 'result')) {
                if (-not $o.PSObject.Properties[$k]) { $problems += ("history line missing key '{0}'" -f $k); break }
            }
            if ($l -match '(?i)password|passphrase|secret|api[_-]?key|BEGIN (RSA|PRIVATE|OPENSSH)') { $problems += 'secret-like content found in history'; break }
        }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = ("{0} history lines, all structured, none secret-like" -f $lineCount) } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'MG8 guided workflow halts at the first failing stage and resumes safely' {
    $f = Get-ManagerFixtureArgs 'mg8'
    $signing = New-DisposableSigningFixture 'mg8-keys'
    $baseline = New-MockProductionBaseline 'mg8' $signing '1.2.0'
    $common = @('-Action', 'guided') + $f.Args + @('-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath)
    $problems = @()
    $r1 = Invoke-Tool 'Manage-Release.ps1' $common
    if ($r1.Exit -eq 0) { $problems += 'first run exited 0; the fixture repo has no solution so the build stage MUST halt the workflow' }
    if ($r1.Output -notmatch "Workflow stopped at stage 'build'") { $problems += 'halt did not occur at the build stage' }
    $sp = Join-Path $f.Ws 'release-workflow-state.json'
    if (-not (Test-Path -LiteralPath $sp)) { $problems += 'workflow state file was not saved' }
    else {
        $st = ([System.IO.File]::ReadAllText($sp)) | ConvertFrom-Json
        $expected = @('repo-version-validate', 'production-baseline', 'readiness')
        $got = @($st.completedStages)
        if (($got -join ',') -ne ($expected -join ',')) { $problems += ("completedStages = '{0}'" -f ($got -join ',')) }
        if ([string]$st.pendingVersion -ne '1.2.0') { $problems += ("state pendingVersion = '{0}'" -f $st.pendingVersion) }
    }
    $r2 = Invoke-Tool 'Manage-Release.ps1' $common
    if ($r2.Output -notmatch 'Resuming workflow') { $problems += 'resume run did not announce resumption' }
    $doneLines = @($r2.Output -split "`r`n" | Where-Object { $_ -match '\[done\]' }).Count
    if ($doneLines -lt 3) { $problems += ("resume run showed {0} [done] revalidations; expected >= 3" -f $doneLines) }
    if ($r2.Exit -eq 0) { $problems += 'resume run exited 0; the build stage must still halt' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'first run halted at build with state saved; resume revalidated completed stages then halted identically' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- guided workflow fail-closed behaviour tests (Step 69A.1-69A.2 sections 1-3) --------
# WF1-WF20 exercise the corrected guided workflow end-to-end: pending external
# outcomes are never recorded as success (exit code 3 + PENDING history lines),
# resume never repeats a completed upload or duplicates a request record,
# dependency-aware invalidation cuts every downstream stage (including earlier
# authorizations) when a recorded identity value drifts, corrupt state is
# quarantined and the workflow restarts fresh, readiness FAIL rows block the
# workflow, and post-publication verification runs strict and propagates its
# exit code. Every fixture is isolated: file:/// seams or dead ports only -
# nothing here contacts abservers.com.

$script:CanonicalStageKeys = @(
    'repo-version-validate', 'production-baseline', 'readiness', 'build', 'app-tests',
    'automation-tests', 'manual-testing', 'prepare-candidate', 'verify-candidate',
    'signing-authorize', 'sign', 'verify-signed', 'staging-authorize', 'stage',
    'server-validation', 'rehearsal-request', 'rehearsal-confirm', 'approval-info',
    'published-verification', 'github-release'
)

function Get-StagePrefix([int]$Count) {
    return @($script:CanonicalStageKeys[0..($Count - 1)])
}

function Seed-WorkflowState([string]$Workspace, [string[]]$CompletedStages, [hashtable]$Fields = $null) {
    $state = [ordered]@{
        schemaVersion   = 1
        pendingVersion  = '1.2.0'
        completedStages = @($CompletedStages)
        baselineVersion = ''
        sourceCommit    = ''
        exeSha256       = ''
        manifestSha256  = ''
        signatureSha256 = ''
        zipSha256       = ''
        signingReceiptSha256 = ''
        includeZip = ''
        updatedUtc      = ''
    }
    if ($Fields) { foreach ($k in $Fields.Keys) { $state[$k] = $Fields[$k] } }
    New-Item -ItemType Directory -Path $Workspace -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $Workspace 'release-workflow-state.json'), ($state | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
}

# Step 69A.2: evidence-fixture helpers. The fail-closed workflow gates cut whenever a
# recorded identity field drifts or an evidence field backing a claimed stage is EMPTY,
# so WF tests that expect a halt at a LATER stage than build need a fixture whose
# evidence is real and matches the on-disk candidate exactly. Everything below is
# synthetic and offline: throwaway git repo, in-memory disposable keys, file:/// seams.

function Initialize-FixtureGit([string]$ProjectRoot) {
    # Creates a throwaway git repo INSIDE the fixture project so the manager's
    # source-commit identity checks have a real HEAD to compare against. The commit
    # identity is supplied per-invocation with repo-local -c overrides ONLY; global
    # Git configuration is never read-modified or written. Returns the seeded HEAD.
    if (-not (Test-Path -LiteralPath (Join-Path $ProjectRoot '.git'))) {
        & git init $ProjectRoot 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw ("git init failed for fixture repo: {0}" -f $ProjectRoot) }
    }
    foreach ($stage in @(@('add', '-A'), @('commit', '-m', 'fixture commit for source-commit identity tests'))) {
        & git -C $ProjectRoot -c user.name='ABDA Fixture' -c user.email='fixture@invalid' @stage 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw ("git {0} failed for fixture repo: {1}" -f $stage[0], $ProjectRoot) }
    }
    $head = @(& git -C $ProjectRoot rev-parse HEAD 2>$null) | Select-Object -First 1
    if (-not $head) { throw ("git rev-parse HEAD produced no commit for fixture repo: {0}" -f $ProjectRoot) }
    return ([string]$head).Trim()
}

function New-SyntheticSigningReceiptText([string]$ManifestSha256, [string]$ExecutableSha256, [string]$ZipSha256, [string]$SignatureSha256, [string]$Verification = 'PASS') {
    # Mirrors the EXACT receipt format Sign-PreparedRelease.ps1 produces (including the
    # '<-- production deployment authorization value' annotation on the manifest line).
    # Synthetic fixture only - never production key material or a real authorization.
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('Signing receipt - AB Disk Analyzer release candidate (SYNTHETIC TEST FIXTURE - not a production authorization)')
    [void]$sb.AppendLine(('Manifest SHA-256: {0} <-- production deployment authorization value' -f $ManifestSha256))
    [void]$sb.AppendLine(('Executable SHA-256: {0}' -f $ExecutableSha256))
    [void]$sb.AppendLine(('ZIP SHA-256: {0}' -f $ZipSha256))
    [void]$sb.AppendLine(('Signature SHA-256: {0}' -f $SignatureSha256))
    [void]$sb.AppendLine(('Signature verification against the production public trust key: {0}' -f $Verification))
    [void]$sb.AppendLine('Signed (UTC): 2026-12-18T00:00:00Z')
    [void]$sb.AppendLine('Production baseline: 1.1.0')
    return $sb.ToString()
}

function New-EvidenceWorkflowFixture([string]$Name) {
    # A manager fixture whose recorded identity evidence is REAL, so the fail-closed
    # workflow gates cut only when the condition under test actually drifts:
    #   - a throwaway git repo with a seeded HEAD (source-commit identity),
    #   - a disposable in-memory RSA-3072 key pair (keyOrigin="prod"),
    #   - an authenticated file:/// mock production baseline (version 1.2.0),
    #   - a candidate directory whose EXE / manifest / detached signature / portable
    #     ZIP / SIGNING-RECEIPT.txt hashes all cross-check and match the state the
    #     tests seed.
    # The receipt carries the REAL on-disk hashes; tests that want drift pass a
    # corrupted value explicitly. Returns the fixture object plus every real hash.
    $f = Get-ManagerFixtureArgs $Name
    $head = Initialize-FixtureGit $f.Fx
    $signing = New-DisposableSigningFixture ($Name + '-keys')
    $baseline = New-MockProductionBaseline $Name $signing '1.2.0'
    $candDir = Join-Path $f.Ws '1.2.0'
    New-Item -ItemType Directory -Path $candDir -Force | Out-Null
    # Deterministic 4096-byte "executable" (same generator as the app baseline).
    $exeBytes = New-Object byte[] 4096
    for ($i = 0; $i -lt 4096; $i++) { $exeBytes[$i] = [byte](($i * 37 + 11) % 256) }
    $exePath = Join-Path $candDir ('{0}-1.2.0.exe' -f $ReleaseConfig.ExecutableBaseName)
    [System.IO.File]::WriteAllBytes($exePath, $exeBytes)
    $exeSha = Get-Sha256Hex $exePath
    # Full-contract update manifest; downloadUrl/releaseNotesUrl use the canonical
    # trusted-host template so Get-CandidateInfo's crypto check passes offline
    # (Get-CandidateInfo does NOT pass -AllowFileScheme, so https is required here).
    $manifest = [ordered]@{
        application     = $ReleaseConfig.AppName
        version         = '1.2.0'
        releaseDate     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        downloadUrl     = ('https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.0.exe')
        releaseNotesUrl = $ReleaseConfig.ReleaseNotesUrl
        sha256          = $exeSha
        fileSize        = $exeBytes.Length
        mandatory       = $false
        changelog       = @('synthetic evidence fixture - not a release note')
    }
    $manifestPath = Join-Path $candDir 'latest.json'
    Write-TextNoBom -Path $manifestPath -Text ($manifest | ConvertTo-Json -Depth 5)
    $manifestSha = Get-Sha256Hex $manifestPath
    $sigBytes = $signing.Rsa.SignData([System.IO.File]::ReadAllBytes($manifestPath), [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
    $sigPath = Join-Path $candDir 'latest.json.sig'
    [System.IO.File]::WriteAllText($sigPath, [Convert]::ToBase64String($sigBytes), (New-Object System.Text.UTF8Encoding($false)))
    $signatureSha = Get-Sha256Hex $sigPath
    # Portable ZIP: single unversioned entry, byte-identical to the standalone exe.
    # Built INLINE via System.IO.Compression (New-TestZip is defined much later in
    # this script, after the WF tests execute).
    Add-Type -AssemblyName System.IO.Compression
    $zipPath = Join-Path $candDir ('{0}-1.2.0-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName)
    $fs = [System.IO.File]::Open($zipPath, [System.IO.FileMode]::Create)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            $entry = $zip.CreateEntry('ABDiskAnalyzer.exe')
            $s = $entry.Open()
            try { $s.Write($exeBytes, 0, $exeBytes.Length) } finally { $s.Dispose() }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
    $zipSha = Get-Sha256Hex $zipPath
    # Synthetic signing receipt: every hash matches the candidate on disk.
    $receiptPath = Join-Path $candDir 'SIGNING-RECEIPT.txt'
    Write-TextNoBom -Path $receiptPath -Text (New-SyntheticSigningReceiptText $manifestSha $exeSha $zipSha $signatureSha)
    $receiptSha = Get-Sha256Hex $receiptPath
    $seamArgs = @('-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath)
    return [pscustomobject]@{
        Fx = $f.Fx; Ws = $f.Ws; Args = $f.Args; Head = $head; Signing = $signing; Baseline = $baseline
        CandidateDir = $candDir; ExePath = $exePath; ZipPath = $zipPath
        ManifestPath = $manifestPath; SignaturePath = $sigPath; ReceiptPath = $receiptPath
        ExeSha = $exeSha; ManifestSha = $manifestSha; SignatureSha = $signatureSha; ZipSha = $zipSha; ReceiptSha = $receiptSha
        SeamArgs = $seamArgs
    }
}

function Read-HistoryLines([string]$Workspace) {
    $p = Join-Path $Workspace 'release-history.jsonl'
    $lines = @()
    if (Test-Path -LiteralPath $p) {
        foreach ($l in @([System.IO.File]::ReadAllLines($p) | Where-Object { $_.Trim() })) {
            try { $lines += ($l | ConvertFrom-Json) } catch { }
        }
    }
    return $lines
}

function Read-WorkflowStateCompleted([string]$Workspace) {
    $p = Join-Path $Workspace 'release-workflow-state.json'
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    try { return @(([System.IO.File]::ReadAllText($p) | ConvertFrom-Json).completedStages) } catch { return @() }
}

function Read-ValidationRequests([string]$Workspace) {
    $dir = Join-Path $Workspace 'validation-requests'
    $records = @()
    if (Test-Path -LiteralPath $dir) {
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            try { $records += (Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json) } catch { }
        }
    }
    return $records
}

Invoke-Test 'WF1 pending server validation pauses the workflow and is never recorded as success' {
    # Step 69A.2: an evidence fixture whose identity fields are REAL and match the
    # on-disk candidate, so the pause at server-validation is caused by the external
    # confirmation gate itself - not by a missing-evidence invalidation.
    $ev = New-EvidenceWorkflowFixture 'wf1'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha; includeZip = 'false' }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Exit -ne 3) { $problems += ("exit {0}; expected 3 (halted pending external confirmation)" -f $r.Exit) }
    if ($r.Output -notmatch "Workflow PAUSED at stage 'server-validation'") { $problems += 'PAUSED message missing or names the wrong stage' }
    if ($r.Output -notmatch 'INTEGRATION LIMITATION') { $problems += 'integration limitation was not reported explicitly' }
    $hist = @(Read-HistoryLines $ev.Ws)
    if (@($hist | Where-Object { $_.result -eq 'Verified' }).Count -ne 0) { $problems += 'a pending external outcome was recorded as Verified' }
    if (@($hist | Where-Object { $_.operation -eq 'guided-workflow' -and $_.result -eq 'Pending' }).Count -lt 1) { $problems += 'no Pending guided-workflow history line' }
    $recs = @(Read-ValidationRequests $ev.Ws)
    if ($recs.Count -ne 1) { $problems += ("{0} validation request record(s); expected exactly 1" -f $recs.Count) }
    elseif (([string]$recs[0].kind -ne 'server-validation') -or ([string]$recs[0].status -ne 'PENDING')) { $problems += 'request record kind/status incorrect' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 14) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if (@($got | Where-Object { $_ -eq 'server-validation' }).Count -ne 0) { $problems += 'server-validation was recorded as completed' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'exit 3; PENDING recorded honestly; no Verified history line; one PENDING request record; stage left uncompleted' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF2 claimed external-confirmation completions are stripped and the workflow pauses at the first external stage' {
    # Step 69A.2: external-confirmation stages are NEVER trusted from local state.
    # A state file claiming completion through rehearsal-request (16 stages) must be
    # stripped at the FIRST external stage (server-validation), truncated to the
    # 14-stage prefix and paused there - the claimed rehearsal-request completion is
    # discarded, and the honest PENDING request record is written exactly once.
    $ev = New-EvidenceWorkflowFixture 'wf2'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 16) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Exit -ne 3) { $problems += ("exit {0}; expected 3 (halted pending external confirmation)" -f $r.Exit) }
    if ($r.Output -notmatch 'external-confirmation stage') { $problems += 'external-strip warning missing' }
    if ($r.Output -notmatch "Workflow PAUSED at stage 'server-validation'") { $problems += 'PAUSED message missing or names the wrong stage' }
    if ($r.Output -match "Workflow PAUSED at stage 'rehearsal-request'") { $problems += 'a claimed external stage was trusted as completed' }
    $hist = @(Read-HistoryLines $ev.Ws)
    if (@($hist | Where-Object { $_.result -eq 'Verified' }).Count -ne 0) { $problems += 'a pending external outcome was recorded as Verified' }
    $recs = @(Read-ValidationRequests $ev.Ws)
    if ($recs.Count -ne 1) { $problems += ("{0} request record(s); expected exactly 1" -f $recs.Count) }
    elseif (([string]$recs[0].kind -ne 'server-validation') -or ([string]$recs[0].status -ne 'PENDING')) { $problems += ("record kind/status is '{0}'/'{1}'" -f $recs[0].kind, $recs[0].status) }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 14) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'claimed external completions stripped at the first external stage; honest PENDING record; state truncated to the 14-stage prefix' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF3 resume never repeats a completed staging upload' {
    # Step 69A.2: with REAL evidence the claimed prefix survives resume intact, so the
    # staging upload is revalidated as [done] and Stage-Release.ps1 never runs again.
    $ev = New-EvidenceWorkflowFixture 'wf3'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Exit -ne 3) { $problems += ("exit {0}; expected 3" -f $r.Exit) }
    if ($r.Output -notmatch '\[done\]\s+SFTP staging upload') { $problems += 'completed staging upload was not revalidated as [done]' }
    $hist = @(Read-HistoryLines $ev.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'stage' }).Count -ne 0) { $problems += 'a stage history line was written for an upload that did not run' }
    if (@($hist | Where-Object { $_.operation -eq 'guided-workflow-stage' }).Count -ne 0) { $problems += 'a stage-verified history line was written for skipped stages' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'completed upload revalidated as [done]; Stage-Release.ps1 never invoked on resume' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF4 repeated server validation requests are de-duplicated' {
    $f = Get-ManagerFixtureArgs 'wf4'
    Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'request-validation') + $f.Args) | Out-Null
    $r2 = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'request-validation') + $f.Args)
    $problems = @()
    $recs = @(Read-ValidationRequests $f.Ws)
    if ($recs.Count -ne 1) { $problems += ("{0} request record(s); expected exactly 1" -f $recs.Count) }
    if ($r2.Output -notmatch 'An identical PENDING request already exists') { $problems += 'second request did not report the existing PENDING record' }
    $hist = @(Read-HistoryLines $f.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'request-validation' -and $_.result -eq 'Pending' }).Count -ne 2) { $problems += 'expected two Pending history lines (creation + reuse)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'one PENDING record after two requests; reuse reported honestly' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF5 changed executable identity invalidates every stage from build onward' {
    # Step 69A.2: every OTHER evidence field is real and matches the on-disk
    # candidate, so the ONLY invalidation cause is the drifted EXE hash.
    $ev = New-EvidenceWorkflowFixture 'wf5'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = ('a' * 64); manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; signingReceiptSha256 = $ev.ReceiptSha }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 12) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Output -notmatch 'Recorded EXE SHA-256 no longer matches') { $problems += 'EXE drift warning missing' }
    if ($r.Output -notmatch "invalidated from stage 'build'") { $problems += 'invalidation did not name the build stage' }
    if ($r.Output -notmatch "Workflow stopped at stage 'build'") { $problems += 'workflow did not halt at build' }
    if ($r.Exit -eq 0) { $problems += 'exit was 0; the fixture repo has no solution so build must halt' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 3) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'recorded EXE hash drift cut every downstream stage including earlier authorizations' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF6 changed manifest identity invalidates stages from prepare-candidate onward' {
    # Step 69A.2: EXE hash is seeded REAL so only the drifted manifest hash cuts.
    $ev = New-EvidenceWorkflowFixture 'wf6'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = ('b' * 64) }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 10) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Output -notmatch 'Recorded manifest SHA-256 no longer matches') { $problems += 'manifest drift warning missing' }
    if ($r.Output -notmatch "invalidated from stage 'prepare-candidate'") { $problems += 'invalidation did not name prepare-candidate' }
    if ($r.Output -notmatch "Workflow stopped at stage 'prepare-candidate'") { $problems += 'workflow did not halt at prepare-candidate' }
    if ($r.Exit -eq 0) { $problems += 'exit was 0; the gate must refuse under redirected stdin' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 7) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'recorded manifest hash drift cut prepare-candidate and everything downstream' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF7 changed ZIP identity invalidates stages from staging-authorize onward' {
    # Step 69A.2: EXE / manifest / signature / receipt evidence is seeded REAL so
    # only the drifted ZIP hash cuts.
    $ev = New-EvidenceWorkflowFixture 'wf7'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = ('c' * 64); signingReceiptSha256 = $ev.ReceiptSha }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Output -notmatch 'Recorded ZIP SHA-256 no longer matches') { $problems += 'ZIP drift warning missing' }
    if ($r.Output -notmatch "invalidated from stage 'staging-authorize'") { $problems += 'invalidation did not name staging-authorize' }
    if ($r.Output -notmatch "Workflow stopped at stage 'staging-authorize'") { $problems += 'workflow did not halt at staging-authorize' }
    if ($r.Exit -eq 0) { $problems += 'exit was 0; the gate must refuse under redirected stdin' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 12) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'recorded ZIP hash drift cut staging-authorize and everything downstream' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF8 changed signature identity invalidates stages from verify-signed onward' {
    # Step 69A.2: EXE / manifest / ZIP / receipt evidence is seeded REAL so only the
    # drifted signature hash cuts. The candidate's detached signature was made with the
    # DISPOSABLE fixture key while the fixture repo embeds the PRODUCTION trust key, so
    # the verify-signed stage itself fails honestly when it runs.
    $ev = New-EvidenceWorkflowFixture 'wf8'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = ('d' * 64); zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Output -notmatch 'Recorded signature SHA-256 no longer matches') { $problems += 'signature drift warning missing' }
    if ($r.Output -notmatch "invalidated from stage 'verify-signed'") { $problems += 'invalidation did not name verify-signed' }
    if ($r.Output -notmatch "Workflow stopped at stage 'verify-signed'") { $problems += 'workflow did not halt at verify-signed' }
    if ($r.Exit -eq 0) { $problems += 'exit was 0; the disposable-keyed candidate must fail verification against the embedded production trust key' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 11) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'recorded signature hash drift cut verify-signed and everything downstream' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF9 changed source commit invalidates stages from build onward' {
    # Step 69A.2: the fixture now HAS a real seeded HEAD (Initialize-FixtureGit) and the
    # recorded source commit is a forged 40-char value, so the drift is a genuine
    # mismatch against an available HEAD - the fail-closed intent, not an absence.
    $ev = New-EvidenceWorkflowFixture 'wf9'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = ('e' * 40); exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 5) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Output -notmatch 'Recorded source commit differs') { $problems += 'source-commit drift warning missing' }
    if ($r.Output -notmatch "invalidated from stage 'build'") { $problems += 'invalidation did not name the build stage' }
    if ($r.Output -notmatch "Workflow stopped at stage 'build'") { $problems += 'workflow did not halt at build' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 3) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'recorded HEAD differs from the actual fixture HEAD, cutting build and everything downstream' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF10 changed production baseline invalidates stages from production-baseline onward' {
    $f = Get-ManagerFixtureArgs 'wf10'
    $signing = New-DisposableSigningFixture 'wf10-keys'
    # The baseline manifest's downloadUrl field must SATISFY the trusted-hosts field
    # contract (Get-AuthenticatedProductionManifest validates it with the default
    # TrustedHosts); the URL is only validated, never fetched. The default canonical
    # abservers.com template value does that; a dead-port URL would fail field
    # validation and mask the baseline-version drift this test targets.
    $baseline = New-MockProductionBaseline 'wf10' $signing '1.2.0'
    Seed-WorkflowState $f.Ws (Get-StagePrefix 5) @{ baselineVersion = '9.9.9' }
    $common = @('-Action', 'guided') + $f.Args + @('-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath)
    $r = Invoke-Tool 'Manage-Release.ps1' $common
    $problems = @()
    if ($r.Output -notmatch 'Recorded production baseline differs') { $problems += 'baseline drift warning missing' }
    if ($r.Output -notmatch "invalidated from stage 'production-baseline'") { $problems += 'invalidation did not name production-baseline' }
    if ($r.Output -notmatch "Workflow stopped at stage 'build'") { $problems += 'workflow did not halt at build' }
    if ($r.Exit -eq 0) { $problems += 'exit was 0; the fixture repo has no solution so build must halt' }
    $got = @(Read-WorkflowStateCompleted $f.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 3) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'recorded baseline 9.9.9 vs authenticated 1.2.0 cut production-baseline and everything downstream' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF11 corrupt workflow state is quarantined and the workflow restarts fresh' {
    $f = Get-ManagerFixtureArgs 'wf11'
    New-Item -ItemType Directory -Path $f.Ws -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $f.Ws 'release-workflow-state.json'), '{ this is not valid json ]]]', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $f.Args)
    $problems = @()
    if ($r.Output -notmatch 'corrupt or unreadable') { $problems += 'corrupt-state warning missing' }
    if (-not (Test-Path -LiteralPath (Join-Path $f.Ws 'release-workflow-state.json.corrupt'))) { $problems += 'corrupt state was not quarantined for forensics' }
    if ($r.Output -notmatch "Workflow stopped at stage 'build'") { $problems += 'fresh workflow did not halt at build' }
    if ($r.Exit -eq 0) { $problems += 'exit was 0; the fixture repo has no solution so build must halt' }
    $got = @(Read-WorkflowStateCompleted $f.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 3) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'corrupt state quarantined as .corrupt; fresh workflow started; nothing trusted from the corrupt file' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF12 readiness FAIL rows block the workflow and standalone readiness exits non-zero' {
    # Bare fixture (no CHANGELOG, no embedded trust key): the readiness dashboard
    # must FAIL and the guided workflow must halt at readiness rather than proceed.
    $fx = New-FixtureRepo 'wf12-fx' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'wf12-ws'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $baseArgs = @('-ProjectRoot', $fx, '-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'),
        '-ProductionManifestUrl', 'https://127.0.0.1:9/latest.json', '-ProductionSignatureUrl', 'https://127.0.0.1:9/latest.json.sig')
    # The guided run additionally needs an AUTHENTICATED production baseline so the
    # workflow reaches the readiness stage (with dead-port seams the earlier
    # production-baseline stage would legitimately halt first and mask readiness).
    # Build the guided argument list separately: PS 5.1 REFUSES duplicate scalar
    # parameters, so the seam URLs must REPLACE the dead-port ones, not append.
    $signing = New-DisposableSigningFixture 'wf12-keys'
    $baseline = New-MockProductionBaseline 'wf12' $signing '1.2.0'
    $guidedArgs = @('-ProjectRoot', $fx, '-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'),
        '-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath)
    $problems = @()
    $r1 = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'readiness') + $baseArgs)
    if ($r1.Exit -eq 0) { $problems += 'standalone readiness exited 0 despite FAIL rows' }
    if ($r1.Output -notmatch 'FAIL\s+Changelog') { $problems += 'missing FAIL Changelog row' }
    if ($r1.Output -notmatch 'FAIL\s+Production trust key') { $problems += 'missing FAIL Production trust key row' }
    $r2 = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $guidedArgs)
    if ($r2.Output -notmatch "Workflow stopped at stage 'readiness'") { $problems += 'guided workflow did not halt at readiness' }
    if ($r2.Exit -eq 0) { $problems += 'guided run exited 0 despite readiness FAIL rows' }
    $got = @(Read-WorkflowStateCompleted $ws)
    if (($got -join ',') -ne ((Get-StagePrefix 2) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'readiness FAIL rows block both the standalone action (exit non-zero) and the guided workflow (halt at readiness)' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF13 verify-published resolves the target version and matches a strict production baseline' {
    $f = Get-ManagerFixtureArgs 'wf13'
    $signing = New-DisposableSigningFixture 'wf13-keys'
    $baseline = New-MockProductionBaseline 'wf13' $signing '1.2.0' -RealExe
    # The verify-published child resolves its trust key via -ProjectRoot, so the
    # fixture repo's embedded trust anchor must BE the disposable fixture key for
    # the offline baseline to authenticate.
    Copy-Item -LiteralPath $signing.TrustKeyPath -Destination (Join-Path $f.Fx 'src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml') -Force
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'verify-published') + $f.Args + @('-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl))
    $problems = @()
    if ($r.Output -notmatch 'PASS\s+Expected version match') { $problems += 'missing PASS expected-version row' }
    if ($r.Output -match 'FAIL\s+Expected version match') { $problems += 'expected-version row FAILed for a matching version' }
    $hist = @(Read-HistoryLines $f.Ws)
    $vp = @($hist | Where-Object { $_.operation -eq 'verify-published' })
    if ($vp.Count -ne 1) { $problems += ("{0} verify-published history line(s); expected 1" -f $vp.Count) }
    elseif ([string]$vp[0].detail -notmatch 'expected 1\.2\.0') { $problems += ("history detail = '{0}'" -f $vp[0].detail) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'target version resolved without -Version; matching baseline PASSes the strict expected-version gate; history records the expectation' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF14 strict verification refuses an older production version as success' {
    $f = Get-ManagerFixtureArgs 'wf14' -Version '1.2.1'
    $signing = New-DisposableSigningFixture 'wf14-keys'
    $baseline = New-MockProductionBaseline 'wf14' $signing '1.2.0' -RealExe
    Copy-Item -LiteralPath $signing.TrustKeyPath -Destination (Join-Path $f.Fx 'src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml') -Force
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'verify-published') + $f.Args + @('-ProductionManifestUrl', $baseline.ManifestUrl, '-ProductionSignatureUrl', $baseline.SignatureUrl))
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0; an older production version must never pass strict verification' }
    if ($r.Output -notmatch 'FAIL\s+Expected version match') { $problems += 'missing FAIL expected-version row (strict escalation)' }
    $hist = @(Read-HistoryLines $f.Ws)
    $vp = @($hist | Where-Object { $_.operation -eq 'verify-published' })
    if ($vp.Count -ne 1) { $problems += ("{0} verify-published history line(s); expected 1" -f $vp.Count) }
    elseif ([string]$vp[0].detail -notmatch 'expected 1\.2\.1') { $problems += ("history detail = '{0}'" -f $vp[0].detail) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'production 1.2.0 vs intended 1.2.1 escalated to FAIL under strict mode; exit non-zero; history records the expectation' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- Step 69A.2: identity-evidence carry-forward and resume drift tests -------------------
# WF15-WF20 exercise the evidence gate across successive resumes: identity evidence
# must survive repeated resumes, on-disk drift must invalidate exactly the affected
# dependency chain, empty evidence can never establish a claimed stage, and the
# interactive authorization gates (SIGN / STAGE) refuse a non-interactive session.

Invoke-Test 'WF15 three consecutive resumes preserve identity evidence and halt identically' {
    # The one-way carry-forward must preserve every recorded identity field across
    # repeated resumes, and each run must halt at the SAME unresolved external stage
    # with the SAME saved state - a resume must never silently erode evidence.
    $ev = New-EvidenceWorkflowFixture 'wf15'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha; includeZip = 'false' }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $statePath = Join-Path $ev.Ws 'release-workflow-state.json'
    $problems = @()
    for ($run = 1; $run -le 3; $run++) {
        $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
        if ($r.Exit -ne 3) { $problems += ("run {0}: exit {1}; expected 3 (halted pending external confirmation)" -f $run, $r.Exit) }
        if ($r.Output -notmatch "Workflow PAUSED at stage 'server-validation'") { $problems += ("run {0}: PAUSED message missing or names the wrong stage" -f $run) }
        $st = $null
        try { $st = [System.IO.File]::ReadAllText($statePath) | ConvertFrom-Json } catch { $problems += ("run {0}: saved state unreadable" -f $run) }
        if ($st) {
            if ([string]$st.baselineVersion -cne '1.2.0') { $problems += ("run {0}: baselineVersion not carried forward" -f $run) }
            if ([string]$st.sourceCommit -cne $ev.Head) { $problems += ("run {0}: sourceCommit not carried forward" -f $run) }
            if ([string]$st.exeSha256 -cne $ev.ExeSha) { $problems += ("run {0}: exeSha256 not carried forward" -f $run) }
            if ([string]$st.manifestSha256 -cne $ev.ManifestSha) { $problems += ("run {0}: manifestSha256 not carried forward" -f $run) }
            if ([string]$st.signatureSha256 -cne $ev.SignatureSha) { $problems += ("run {0}: signatureSha256 not carried forward" -f $run) }
            if ([string]$st.zipSha256 -cne $ev.ZipSha) { $problems += ("run {0}: zipSha256 not carried forward" -f $run) }
            if ([string]$st.signingReceiptSha256 -cne $ev.ReceiptSha) { $problems += ("run {0}: signingReceiptSha256 not carried forward" -f $run) }
            if ([string]$st.includeZip -cne 'false') { $problems += ("run {0}: includeZip not carried forward" -f $run) }
        }
        $got = @(Read-WorkflowStateCompleted $ev.Ws)
        if (($got -join ',') -ne ((Get-StagePrefix 14) -join ',')) { $problems += ("run {0}: state completedStages = '{1}'" -f $run, ($got -join ',')) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'three resumes: identical exit-3 pause at server-validation; every identity field carried forward case-sensitively; saved prefix stable at 14' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF16 replacing the candidate executable after a pause invalidates build onward' {
    # On-disk drift must be detected on the NEXT resume even when the previous run
    # paused honestly: the recorded EXE identity no longer matches, so build onward
    # is invalidated and the workflow restarts from build.
    $ev = New-EvidenceWorkflowFixture 'wf16'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha; includeZip = 'false' }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $r1 = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r1.Exit -ne 3) { $problems += ("run 1: exit {0}; expected 3 (pause at server-validation)" -f $r1.Exit) }
    if ($r1.Output -notmatch "Workflow PAUSED at stage 'server-validation'") { $problems += 'run 1: unexpected pause stage' }
    # Tamper: overwrite the candidate EXE with different bytes AFTER the pause.
    $tampered = New-Object byte[] 4096
    for ($i = 0; $i -lt 4096; $i++) { $tampered[$i] = [byte](($i * 7 + 3) % 256) }
    [System.IO.File]::WriteAllBytes($ev.ExePath, $tampered)
    $r2 = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    if ($r2.Exit -eq 0) { $problems += 'run 2: exit 0 despite the EXE identity drift' }
    if ($r2.Output -notmatch 'Recorded EXE SHA-256 no longer matches') { $problems += 'EXE drift warning missing' }
    if ($r2.Output -notmatch "invalidated from stage 'build' onward") { $problems += 'invalidation warning names the wrong cut stage' }
    if ($r2.Output -notmatch "Workflow stopped at stage 'build'") { $problems += 'workflow did not halt at build' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 3) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'post-pause EXE replacement detected on resume; build onward invalidated; state truncated to the 3-stage prefix' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF17 a claimed stage without its identity evidence is invalidated' {
    # An editable completedStages array alone can never establish signing success:
    # claiming 'sign' completed with an EMPTY signingReceiptSha256 must cut at sign.
    $ev = New-EvidenceWorkflowFixture 'wf17'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; includeZip = 'false' }
    # signingReceiptSha256 deliberately left EMPTY while 'sign' is claimed completed.
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the missing evidence' }
    if ($r.Output -notmatch "required identity evidence 'signingReceiptSha256' is missing") { $problems += 'missing-evidence warning absent' }
    if ($r.Output -notmatch "invalidated from stage 'sign' onward") { $problems += 'invalidation warning names the wrong cut stage' }
    if ($r.Output -notmatch "Workflow stopped at stage 'sign'") { $problems += 'workflow did not halt at sign' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 10) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    $hist = @(Read-HistoryLines $ev.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'sign' }).Count -ne 0) { $problems += 'a sign history line was written although the gate refused' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'empty evidence for a claimed stage cuts at that stage; sign re-executes and the interactive gate refuses; state truncated to the 10-stage prefix' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF18 an IncludeZip preference drift invalidates staging onward' {
    # A staging authorization must never carry over to a different ZIP policy: seeding
    # includeZip='true' and resuming WITHOUT -IncludeZip must cut at staging-authorize.
    $ev = New-EvidenceWorkflowFixture 'wf18'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha; includeZip = 'true' }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    # Invoke WITHOUT -IncludeZip: the current preference renders 'false'.
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the IncludeZip policy drift' }
    if ($r.Output -notmatch "Recorded IncludeZip preference \('true'\) differs") { $problems += 'IncludeZip drift warning missing' }
    if ($r.Output -notmatch "invalidated from stage 'staging-authorize' onward") { $problems += 'invalidation warning names the wrong cut stage' }
    if ($r.Output -notmatch "Workflow stopped at stage 'staging-authorize'") { $problems += 'workflow did not halt at staging-authorize' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 12) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'policy drift (''true'' recorded vs ''false'' current) cuts at staging-authorize; state truncated to the 12-stage prefix' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF19 a fully forged state file cannot establish success' {
    # All 20 stages claimed completed with EMPTY evidence must be stripped at the
    # first external stage, invalidated at the earliest evidence dependency and
    # re-executed honestly - ending in a genuine halt, never a fabricated success.
    $ev = New-EvidenceWorkflowFixture 'wf19'
    Seed-WorkflowState $ev.Ws $script:CanonicalStageKeys @{}
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite a fully forged state file' }
    if ($r.Output -notmatch 'external-confirmation stage') { $problems += 'external-strip warning missing' }
    if ($r.Output -notmatch "required identity evidence 'baselineVersion' is missing") { $problems += 'missing-evidence warning absent' }
    if ($r.Output -notmatch "invalidated from stage 'production-baseline' onward") { $problems += 'invalidation warning names the wrong cut stage' }
    if ($r.Output -notmatch "Workflow stopped at stage 'build'") { $problems += 'workflow did not halt at build (the fixture repo has no solution to build)' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 3) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    $recs = @(Read-ValidationRequests $ev.Ws)
    if ($recs.Count -ne 0) { $problems += ("{0} validation request record(s); the workflow never reached the external stage" -f $recs.Count) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'forged all-20 state stripped at the external gate, evidence-invalidated at production-baseline, re-executed and halted honestly at build' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF20 the staging gate refuses a non-interactive session' {
    # The STAGE authorization prompt is the last line of defence before any SFTP
    # upload: a non-interactive session must never write a 'stage' history line.
    $ev = New-EvidenceWorkflowFixture 'wf20'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; signingReceiptSha256 = $ev.ReceiptSha; includeZip = 'false' }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 13) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs)
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the refused staging gate' }
    if (@([regex]::Matches($r.Output, '\[done\]')).Count -ne 13) { $problems += ("{0} [done] line(s); expected 13" -f @([regex]::Matches($r.Output, '\[done\]')).Count) }
    if ($r.Output -notmatch "Workflow stopped at stage 'stage'") { $problems += 'workflow did not halt at stage' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 13) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    $hist = @(Read-HistoryLines $ev.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'stage' }).Count -ne 0) { $problems += 'a stage history line was written although the gate refused' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'STAGE prompt refused non-interactively before any history write; 13 completed stages revalidated; state unchanged' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF21 crash-window: a COMPLETED validate journal resumes at server-validation WITHOUT repeating the upload' {
    # STEP 69B.1.2 section 4: Stage-Release finishes the upload and the journal is
    # COMPLETED, but the guided workflow terminates before recording the 'stage'
    # completion. The next guided invocation must detect this BEFORE offering or
    # performing another upload: zero SFTP traffic, journal untouched, remote state
    # unchanged, and the workflow pauses at server-validation (exit 3) because a
    # completed transfer is never server validation.
    $ctx = New-StagingTestContext 'wf21'
    Set-StubEnv 'normal' $ctx.Remote ''
    $head = Initialize-FixtureGit $ctx.Fx
    $r1 = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common))
    $problems = @()
    if ($r1.Exit -ne 0) {
        return @{ Status = 'FAIL'; Detail = ("staging run exit {0}; tail: {1}" -f $r1.Exit, (@($r1.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
    }
    $journalPath = Join-Path $ctx.Ws 'staging-operation.json'
    if (-not (Test-Path -LiteralPath $journalPath)) { return @{ Status = 'FAIL'; Detail = 'no staging journal exists after a successful staging run' } }
    # Record the REAL candidate identities so the seeded workflow state revalidates
    # cleanly (any drift would invalidate stages and mask the crash-window path).
    $exeSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe')
    $manifestSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json')
    $sigSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json.sig')
    # The seeded state claims the 'sign' stage completed, and the STEP 69A.2
    # evidence map requires REAL signing-receipt evidence for it: without a
    # receipt file on disk whose hash is recorded, the fail-closed gate
    # truncates at 'sign' and masks the crash-window path under test.
    $receiptPath = Join-Path $ctx.Ws '1.2.0\SIGNING-RECEIPT.txt'
    Write-TextNoBom -Path $receiptPath -Text (New-SyntheticSigningReceiptText $manifestSha $exeSha '' $sigSha)
    $fields = @{ baselineVersion = '1.1.0'; sourceCommit = $head; exeSha256 = $exeSha; manifestSha256 = $manifestSha; signatureSha256 = $sigSha; signingReceiptSha256 = (Get-Sha256Hex $receiptPath); includeZip = 'false' }
    Seed-WorkflowState $ctx.Ws (Get-StagePrefix 13) $fields
    # Snapshot the externally visible state BEFORE the guided run.
    $beforeRemote = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object)
    $journalHash = Get-Sha256Hex $journalPath
    $log = Join-Path $fixtureRoot 'wf21-sftp.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    Set-StubEnv 'normal' $ctx.Remote $log
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ctx.Common)
    if ($r.Exit -ne 3) { $problems += ("exit {0}; expected 3 (halted-pending-external-confirmation)" -f $r.Exit) }
    if ($r.Output -notmatch 'Crash-window detection') { $problems += 'no crash-window detection notice' }
    if ($r.Output -notmatch 'The upload will NOT repeat') { $problems += 'missing the explicit no-repeat-upload statement' }
    if ($r.Output -notmatch "Workflow PAUSED at stage 'server-validation'") { $problems += 'workflow did not pause at server-validation' }
    if (@([regex]::Matches($r.Output, '\[done\]')).Count -ne 13) { $problems += ("{0} [done] line(s); expected 13" -f @([regex]::Matches($r.Output, '\[done\]')).Count) }
    if (Test-Path -LiteralPath $log) { $problems += 'the sftp stub was contacted during the guided run (duplicate upload would be visible here)' }
    $afterRemote = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object)
    if (($afterRemote -join ',') -ne ($beforeRemote -join ',')) { $problems += 'the remote staging contents changed during the guided run' }
    if ((Get-Sha256Hex $journalPath) -ne $journalHash) { $problems += 'the staging journal was modified by the guided run' }
    $got = @(Read-WorkflowStateCompleted $ctx.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 14) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    $hist = @(Read-HistoryLines $ctx.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'guided-workflow' -and $_.result -eq 'Pending' }).Count -ne 1) { $problems += 'expected exactly one guided-workflow Pending history line' }
    $recs = @(Read-ValidationRequests $ctx.Ws)
    if ($recs.Count -ne 1) { $problems += ("{0} validation request record(s); expected exactly 1" -f $recs.Count) }
    elseif ([string]$recs[0].status -ne 'PENDING' -or [string]$recs[0].kind -ne 'server-validation') { $problems += 'the validation request record is not PENDING server-validation' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'COMPLETED journal detected before any upload; zero stub traffic; remote state and journal untouched; workflow paused at server-validation (exit 3)' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF22 crash-window: contradictory journal evidence pauses at the stage gate without uploading' {
    # STEP 69B.1.2 section 4: the COMPLETED journal's identity CONTRADICTS the current
    # candidate (tampered EXE hash). The evidence is insufficient to establish the
    # previous transfer: nothing is inferred, no upload repeats automatically, and the
    # workflow pauses at the 'stage' gate for human reconciliation (exit 3).
    $ctx = New-StagingTestContext 'wf22'
    Set-StubEnv 'normal' $ctx.Remote ''
    $head = Initialize-FixtureGit $ctx.Fx
    $r1 = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common))
    $problems = @()
    if ($r1.Exit -ne 0) {
        return @{ Status = 'FAIL'; Detail = ("staging run exit {0}; tail: {1}" -f $r1.Exit, (@($r1.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
    }
    $journalPath = Join-Path $ctx.Ws 'staging-operation.json'
    if (-not (Test-Path -LiteralPath $journalPath)) { return @{ Status = 'FAIL'; Detail = 'no staging journal exists after a successful staging run' } }
    $exeSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe')
    $manifestSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json')
    $sigSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json.sig')
    # The seeded state claims the 'sign' stage completed, and the STEP 69A.2
    # evidence map requires REAL signing-receipt evidence for it: without a
    # receipt file on disk whose hash is recorded, the fail-closed gate
    # truncates at 'sign' and masks the crash-window path under test.
    $receiptPath = Join-Path $ctx.Ws '1.2.0\SIGNING-RECEIPT.txt'
    Write-TextNoBom -Path $receiptPath -Text (New-SyntheticSigningReceiptText $manifestSha $exeSha '' $sigSha)
    $fields = @{ baselineVersion = '1.1.0'; sourceCommit = $head; exeSha256 = $exeSha; manifestSha256 = $manifestSha; signatureSha256 = $sigSha; signingReceiptSha256 = (Get-Sha256Hex $receiptPath); includeZip = 'false' }
    Seed-WorkflowState $ctx.Ws (Get-StagePrefix 13) $fields
    # Tamper the journal's identity: it no longer matches the candidate on disk.
    $doc = [System.IO.File]::ReadAllText($journalPath) | ConvertFrom-Json
    $doc.identity.exeSha256 = 'a' * 64
    Write-TextNoBom -Path $journalPath -Text ($doc | ConvertTo-Json -Depth 8)
    $beforeRemote = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object)
    $journalHash = Get-Sha256Hex $journalPath
    $log = Join-Path $fixtureRoot 'wf22-sftp.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    Set-StubEnv 'normal' $ctx.Remote $log
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ctx.Common)
    if ($r.Exit -ne 3) { $problems += ("exit {0}; expected 3 (halted-pending-external-confirmation)" -f $r.Exit) }
    if ($r.Output -notmatch 'CONTRADICTS') { $problems += 'no contradiction notice for the insufficient evidence' }
    if ($r.Output -notmatch 'nothing is inferred') { $problems += 'missing the nothing-is-inferred statement' }
    if ($r.Output -notmatch "Workflow PAUSED at stage 'stage'") { $problems += 'workflow did not pause at the stage gate' }
    if (@([regex]::Matches($r.Output, '\[done\]')).Count -ne 13) { $problems += ("{0} [done] line(s); expected 13" -f @([regex]::Matches($r.Output, '\[done\]')).Count) }
    if (Test-Path -LiteralPath $log) { $problems += 'the sftp stub was contacted during the guided run' }
    $afterRemote = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object)
    if (($afterRemote -join ',') -ne ($beforeRemote -join ',')) { $problems += 'the remote staging contents changed during the guided run' }
    if ((Get-Sha256Hex $journalPath) -ne $journalHash) { $problems += 'the staging journal was modified by the guided run' }
    $got = @(Read-WorkflowStateCompleted $ctx.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 13) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    $hist = @(Read-HistoryLines $ctx.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'guided-workflow' -and $_.result -eq 'Pending' }).Count -ne 1) { $problems += 'expected exactly one guided-workflow Pending history line' }
    if (@($hist | Where-Object { $_.operation -eq 'stage' }).Count -ne 0) { $problems += 'a stage history line was written although the evidence was insufficient' }
    $recs = @(Read-ValidationRequests $ctx.Ws)
    if ($recs.Count -ne 0) { $problems += ("{0} validation request record(s); the workflow never reached the external stage" -f $recs.Count) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'contradictory journal evidence paused the workflow at the stage gate; zero stub traffic; nothing inferred, no upload repeated' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- deployment approval summary tests (Step 69A.2 section 2) ----------------------------
# RS1-RS8 exercise Show-ApprovalSummary's receipt contract: a valid synthetic receipt
# approves; every receipt defect (missing file, missing/duplicate/malformed field,
# failed verification) or post-signing candidate change blocks. All receipts are
# SYNTHETIC fixtures - no production key material or password is involved. The final
# test exercises the ISE refusal seam (ABDA_SIMULATE_ISE_HOST), which can only ever
# cause a refusal, never bypass one.

Invoke-Test 'RS1 approval summary passes with a valid synthetic receipt and records Pending' {
    $ev = New-EvidenceWorkflowFixture 'rs1'
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'approval') + $ev.Args + @('-TrustKeyPath', $ev.Signing.TrustKeyPath))
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; expected 0 for a fully matching synthetic receipt" -f $r.Exit) }
    $matches4 = @([regex]::Matches($r.Output, 'Signing receipt .+ matches the .+ currently on disk\.')).Count
    if ($matches4 -ne 4) { $problems += ("{0} receipt-match line(s); expected 4" -f $matches4) }
    $hist = @(Read-HistoryLines $ev.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'approval-summary' -and $_.result -eq 'Pending' }).Count -ne 1) { $problems += 'missing/incorrect approval-summary Pending history line' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'all four receipt hashes cross-check against disk; exit 0; Pending recorded' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'RS2 approval summary blocks when the signing receipt is deleted' {
    $ev = New-EvidenceWorkflowFixture 'rs2'
    Remove-Item -LiteralPath $ev.ReceiptPath -Force
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'approval') + $ev.Args + @('-TrustKeyPath', $ev.Signing.TrustKeyPath))
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the missing receipt' }
    if ($r.Output -notmatch 'No SIGNING-RECEIPT\.txt') { $problems += 'missing-receipt warning absent' }
    $hist = @(Read-HistoryLines $ev.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'approval-summary' -and $_.result -eq 'Failed' }).Count -ne 1) { $problems += 'missing/incorrect approval-summary Failed history line' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'deleted receipt blocks staging; Failed recorded' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'RS3 approval summary blocks when the receipt omits a required hash field' {
    $ev = New-EvidenceWorkflowFixture 'rs3'
    $text = [System.IO.File]::ReadAllText($ev.ReceiptPath)
    $mutated = (@($text -split "`r`n" | Where-Object { $_ -notmatch '^ZIP SHA-256:' }) -join "`r`n")
    if ($mutated -eq $text) { throw 'receipt mutation failed (ZIP line not found)' }
    Write-TextNoBom -Path $ev.ReceiptPath -Text $mutated
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'approval') + $ev.Args + @('-TrustKeyPath', $ev.Signing.TrustKeyPath))
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the malformed receipt (ZIP field removed)' }
    if ($r.Output -notmatch 'No SIGNING-RECEIPT\.txt') { $problems += 'receipt parser rejection not reported' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'receipt missing a required field is rejected as a whole; staging blocked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'RS4 approval summary blocks when the receipt duplicates a required field' {
    $ev = New-EvidenceWorkflowFixture 'rs4'
    $text = [System.IO.File]::ReadAllText($ev.ReceiptPath)
    Write-TextNoBom -Path $ev.ReceiptPath -Text ($text + "Executable SHA-256: $($ev.ExeSha)`r`n")
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'approval') + $ev.Args + @('-TrustKeyPath', $ev.Signing.TrustKeyPath))
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the duplicated receipt field' }
    if ($r.Output -notmatch 'No SIGNING-RECEIPT\.txt') { $problems += 'receipt parser rejection not reported' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'duplicated required field rejects the receipt; staging blocked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'RS5 approval summary blocks when a receipt hash is not 64 hex characters' {
    $ev = New-EvidenceWorkflowFixture 'rs5'
    $text = [System.IO.File]::ReadAllText($ev.ReceiptPath)
    $mutated = $text -replace 'Executable SHA-256: [0-9a-fA-F]{64}', ('Executable SHA-256: ' + ('a' * 63))
    if ($mutated -eq $text) { throw 'receipt mutation failed (Executable field not found)' }
    Write-TextNoBom -Path $ev.ReceiptPath -Text $mutated
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'approval') + $ev.Args + @('-TrustKeyPath', $ev.Signing.TrustKeyPath))
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the 63-character hash' }
    if ($r.Output -notmatch 'No SIGNING-RECEIPT\.txt') { $problems += 'receipt parser rejection not reported' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'a 63-character hash fails the value contract; receipt rejected; staging blocked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'RS6 approval summary blocks when the receipt reports a failed verification' {
    $ev = New-EvidenceWorkflowFixture 'rs6'
    Write-TextNoBom -Path $ev.ReceiptPath -Text (New-SyntheticSigningReceiptText $ev.ManifestSha $ev.ExeSha $ev.ZipSha $ev.SignatureSha -Verification 'FAIL')
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'approval') + $ev.Args + @('-TrustKeyPath', $ev.Signing.TrustKeyPath))
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the receipt reporting FAIL verification' }
    if ($r.Output -notmatch 'No SIGNING-RECEIPT\.txt') { $problems += 'receipt parser rejection not reported' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'a receipt whose verification line is not PASS is rejected; staging blocked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'RS7 approval summary tolerates uppercase receipt hashes (case-insensitive cross-check)' {
    $ev = New-EvidenceWorkflowFixture 'rs7'
    Write-TextNoBom -Path $ev.ReceiptPath -Text (New-SyntheticSigningReceiptText $ev.ManifestSha.ToUpperInvariant() $ev.ExeSha.ToUpperInvariant() $ev.ZipSha.ToUpperInvariant() $ev.SignatureSha.ToUpperInvariant())
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'approval') + $ev.Args + @('-TrustKeyPath', $ev.Signing.TrustKeyPath))
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; uppercase hashes must still cross-check" -f $r.Exit) }
    $matches4 = @([regex]::Matches($r.Output, 'Signing receipt .+ matches the .+ currently on disk\.')).Count
    if ($matches4 -ne 4) { $problems += ("{0} receipt-match line(s); expected 4" -f $matches4) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'uppercase hex values pass the value contract and the case-insensitive cross-check' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'RS8 approval summary blocks when the candidate changes after signing' {
    $ev = New-EvidenceWorkflowFixture 'rs8'
    # Overwrite the candidate EXE AFTER the synthetic receipt was written: the receipt
    # is valid format but no longer describes the artifact on disk - a MISMATCH.
    $tampered = New-Object byte[] 4096
    for ($i = 0; $i -lt 4096; $i++) { $tampered[$i] = [byte](($i * 7 + 3) % 256) }
    [System.IO.File]::WriteAllBytes($ev.ExePath, $tampered)
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'approval') + $ev.Args + @('-TrustKeyPath', $ev.Signing.TrustKeyPath))
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the post-signing candidate change' }
    if ($r.Output -notmatch 'MISMATCH: signing receipt Executable SHA-256 differs from the executable on disk') { $problems += 'MISMATCH line for the changed executable missing' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'a candidate changed after signing produces an explicit MISMATCH; staging blocked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'RS9 the sign action refuses a simulated ISE host and records the refusal' {
    # The ABDA_SIMULATE_ISE_HOST seam can only ever cause a refusal, never bypass one.
    $f = Get-ManagerFixtureArgs 'rs-ise'
    $env:ABDA_SIMULATE_ISE_HOST = '1'
    try {
        $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'sign') + $f.Args)
    } finally {
        Remove-Item Env:ABDA_SIMULATE_ISE_HOST -ErrorAction SilentlyContinue
    }
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit 0 despite the ISE refusal' }
    if ($r.Output -notmatch 'Windows PowerShell ISE detected') { $problems += 'ISE refusal message missing' }
    $hist = @(Read-HistoryLines $f.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'sign' -and $_.result -eq 'Failed' }).Count -ne 1) { $problems += 'missing/incorrect sign Failed history line' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'ISE host refused offline via the simulation seam; refusal recorded honestly' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- production verification tests (Test-ProductionRelease.ps1) ------------------------------------------------
# TP1-TP7 verify the read-only production verifier against dead endpoints and fixture
# baselines; TP8-TP12 (defined after the New-TestZip helper below) cover the canonical
# portable ZIP URL contract and bounded ZIP verification. Nothing here contacts
# abservers.com: every URL is either a closed local port or a file:/// fixture path.
# TLS verification is never disabled by these tests.

Invoke-Test 'TP1 production verification fails closed on unreachable transport' {
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', 'https://127.0.0.1:9/latest.json', '-SignatureUrl', 'https://127.0.0.1:9/latest.json.sig', '-TimeoutSec', '5')
    if (($r.Exit -ne 0) -and ($r.Output -match 'FAIL\s+Transport')) {
        return @{ Status = 'PASS'; Detail = 'transport failure reported as FAIL; exit non-zero; nothing trusted' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'TP2 production verification refuses a non-HTTPS download URL (fail closed)' {
    $signing = New-DisposableSigningFixture 'tp2-keys'
    # Step 69A.1: seam mode now accepts file:/// download URLs, so TP2 uses a plain
    # http:// URL instead - http is rejected unconditionally by the URL contract and
    # preserves the test's fail-closed intent (a non-HTTPS manifest field is never trusted).
    $baseline = New-MockProductionBaseline 'tp2' $signing '1.2.0' -DownloadUrl 'http://127.0.0.1:9/ABDiskAnalyzer-1.2.0.exe'
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-TimeoutSec', '5')
    if (($r.Exit -ne 0) -and ($r.Output -match 'authentication failed - no manifest field is trusted')) {
        return @{ Status = 'PASS'; Detail = 'non-HTTPS downloadUrl rejected by the contract check; no field trusted' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'TP3 production verification fails closed on a tampered signature' {
    $signing = New-DisposableSigningFixture 'tp3-keys'
    $baseline = New-MockProductionBaseline 'tp3' $signing '1.2.0'
    $txt = [System.IO.File]::ReadAllText($baseline.SignaturePath)
    $tampered = if ($txt.StartsWith('A')) { 'B' + $txt.Substring(1) } else { 'A' + $txt.Substring(1) }
    [System.IO.File]::WriteAllText($baseline.SignaturePath, $tampered, (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-TimeoutSec', '5')
    if (($r.Exit -ne 0) -and ($r.Output -match 'authentication failed - no manifest field is trusted')) {
        return @{ Status = 'PASS'; Detail = 'tampered signature rejected before any field was trusted' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'TP4 production verification enforces the manifest size cap' {
    $signing = New-DisposableSigningFixture 'tp4-keys'
    $baseline = New-MockProductionBaseline 'tp4' $signing '1.2.0'
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-MaxManifestBytes', '16', '-TimeoutSec', '5')
    if (($r.Exit -ne 0) -and ($r.Output -match 'exceeds the 16-byte limit')) {
        return @{ Status = 'PASS'; Detail = 'oversized manifest rejected before parsing; size cap enforced' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'TP5 production verification applies the trusted-host contract and reports PENDING for an older baseline' {
    $signing = New-DisposableSigningFixture 'tp5-keys'
    $baseline = New-MockProductionBaseline 'tp5' $signing '1.2.0' -DownloadUrl 'https://127.0.0.1:9/ABDiskAnalyzer-1.2.0.exe' -NotesUrl 'https://127.0.0.1:9/release-notes'
    $noCandidate = Join-Path $fixtureRoot 'tp5-no-candidate'
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-TrustedHosts', '127.0.0.1', '-ExpectedVersion', '1.2.1', '-CandidateDir', $noCandidate, '-TimeoutSec', '5')
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0; the executable download must honestly FAIL (nothing listens on 127.0.0.1:9)' }
    if ($r.Output -notmatch 'PENDING\s+Expected version match') { $problems += 'missing PENDING expected-version row' }
    if ($r.Output -notmatch 'PASS\s+Signature \(RSA-PSS') { $problems += 'missing authenticated signature row' }
    if ($r.Output -notmatch 'PASS\s+Download URL') { $problems += 'missing trusted download-URL row' }
    if ($r.Output -notmatch 'FAIL\s+Executable download verification') { $problems += 'missing honest executable-download FAIL row' }
    if ($r.Output -notmatch 'NOT RUN\s+Portable ZIP verification') { $problems += 'ZIP row must be NOT RUN when the executable hash check fails' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'contract rows PASS on the seam trusted host; older baseline reported PENDING; unreachable download reported FAIL, never fabricated' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP6 product page row reflects the authenticated manifest version' {
    $signing = New-DisposableSigningFixture 'tp6-keys'
    $baseline = New-MockProductionBaseline 'tp6' $signing '1.2.0' -DownloadUrl 'https://127.0.0.1:9/ABDiskAnalyzer-1.2.0.exe' -NotesUrl 'https://127.0.0.1:9/release-notes'
    $pageDir = Join-Path $fixtureRoot 'tp6-page'
    New-Item -ItemType Directory -Path $pageDir -Force | Out-Null
    $goodPage = Join-Path $pageDir 'product.html'
    [System.IO.File]::WriteAllText($goodPage, '<html><body><a href="/downloads/disk-analyzer/ABDiskAnalyzer-1.2.0.exe">Download</a></body></html>', (New-Object System.Text.UTF8Encoding($false)))
    $badPage = Join-Path $pageDir 'other.html'
    [System.IO.File]::WriteAllText($badPage, '<html><body>no download link here</body></html>', (New-Object System.Text.UTF8Encoding($false)))
    $common = @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-TrustedHosts', '127.0.0.1', '-TimeoutSec', '5')
    $rGood = Invoke-Tool 'Test-ProductionRelease.ps1' (@($common) + @('-ProductPageUrl', ('file:///' + ($goodPage -replace '\\', '/'))))
    $rBad = Invoke-Tool 'Test-ProductionRelease.ps1' (@($common) + @('-ProductPageUrl', ('file:///' + ($badPage -replace '\\', '/'))))
    $problems = @()
    if ($rGood.Output -notmatch 'PASS\s+Product page download link') { $problems += 'page referencing ABDiskAnalyzer-1.2.0.exe did not produce a PASS row' }
    if ($rBad.Output -notmatch 'WARNING\s+Product page download link') { $problems += 'page without the link did not produce a WARNING row' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'product page row PASSes only when the page references the authenticated version; otherwise WARNING' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP7 production verification cleans up its temporary directory' {
    $before = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-prodverify-*' -ErrorAction SilentlyContinue).Count
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', 'https://127.0.0.1:9/latest.json', '-SignatureUrl', 'https://127.0.0.1:9/latest.json.sig', '-TimeoutSec', '5')
    $after = @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Directory -Filter 'abda-prodverify-*' -ErrorAction SilentlyContinue).Count
    if (($after -le $before) -and ($r.Exit -ne 0)) {
        return @{ Status = 'PASS'; Detail = ("temp dirs before={0} after={1}; failed run left nothing behind" -f $before, $after) }
    }
    return @{ Status = 'FAIL'; Detail = ("temp dirs before={0} after={1}; exit {2}" -f $before, $after, $r.Exit) }
}

# ---------- ZIP staging tests (Stage-Release.ps1 -IncludeZip) -------------------------------------------------------------
# Z1-Z5 cover the transitional ZIP staging path: four verified finals, strict ZIP preflight
# (single unversioned entry, byte-identical to the standalone exe), and the unchanged
# three-final default workflow. All transfers go to the local sftp stub - never a server.

function New-TestZip([string]$Path, [object[]]$Entries) {
    # Creates a real ZIP archive. Entries: array of objects with Name + Bytes properties.
    Add-Type -AssemblyName System.IO.Compression
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Create)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($fs, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($e in $Entries) {
                $entry = $zip.CreateEntry([string]$e.Name)
                $s = $entry.Open()
                try { $s.Write($e.Bytes, 0, $e.Bytes.Length) } finally { $s.Dispose() }
            }
        } finally { $zip.Dispose() }
    } finally { $fs.Dispose() }
}

# ---------- production ZIP verification tests (Test-ProductionRelease.ps1, Step 69A.1) --------
# TP8-TP12 cover the canonical portable ZIP URL contract and the bounded ZIP verification
# path. TP8/TP9 exercise the shared URL builders in-process; TP10-TP12 run the child tool
# against file:/// fixtures only - never a network endpoint, never production.

Invoke-Test 'TP8 canonical portable ZIP download URL matches the approved template exactly' {
    $problems = @()
    $zip = Get-ReleaseDownloadUrl -Version '1.2.1' -Kind Zip
    if ($zip -cne 'https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1-win-x64.zip') { $problems += ("Zip URL = '{0}'" -f $zip) }
    $exe = Get-ReleaseDownloadUrl -Version '1.2.1'
    if ($exe -cne 'https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1.exe') { $problems += ("Exe URL = '{0}'" -f $exe) }
    $threw = $false
    try { Get-ReleaseDownloadUrl -Version '1.x' -Kind Zip | Out-Null } catch { $threw = $true }
    if (-not $threw) { $problems += 'malformed version did not fail closed' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'canonical EXE and ZIP URL shapes derive from the single configuration template; malformed versions throw' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP9 download URL contract rejects every non-approved URL shape (fail closed)' {
    $problems = @()
    $pin = 'ABDiskAnalyzer-1.2.1-win-x64.zip'
    $good = 'https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1-win-x64.zip'
    if (-not (Test-ApprovedDownloadUrl -Url $good -ExpectedFileName $pin)) { $problems += 'approved https URL rejected' }
    if (Test-ApprovedDownloadUrl -Url 'file:///C:/fixture/ABDiskAnalyzer-1.2.1-win-x64.zip' -ExpectedFileName $pin) { $problems += 'file:/// accepted without -AllowFileScheme' }
    if (-not (Test-ApprovedDownloadUrl -Url 'file:///C:/fixture/ABDiskAnalyzer-1.2.1-win-x64.zip' -ExpectedFileName $pin -AllowFileScheme)) { $problems += 'file:/// + exact filename pin rejected with -AllowFileScheme' }
    if (Test-ApprovedDownloadUrl -Url 'file:///C:/fixture/other.exe' -ExpectedFileName $pin -AllowFileScheme) { $problems += 'wrong filename accepted with -AllowFileScheme' }
    if (Test-ApprovedDownloadUrl -Url 'http://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1.exe') { $problems += 'http accepted' }
    if (Test-ApprovedDownloadUrl -Url 'https://evil.example.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1.exe') { $problems += 'untrusted host accepted' }
    if (Test-ApprovedDownloadUrl -Url 'https://sub.abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1.exe') { $problems += 'subdomain accepted (exact-match policy)' }
    if (Test-ApprovedDownloadUrl -Url 'https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1.exe?x=1') { $problems += 'query string accepted' }
    if (Test-ApprovedDownloadUrl -Url 'https://abservers.com:443/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1.exe') { $problems += 'explicit port accepted' }
    if (Test-ApprovedDownloadUrl -Url 'https://user@abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1.exe') { $problems += 'userinfo accepted' }
    if (Test-ApprovedDownloadUrl -Url 'https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-1.2.1.exe#frag') { $problems += 'fragment accepted' }
    if (Test-ApprovedDownloadUrl -Url '') { $problems += 'empty URL accepted' }
    if (Test-ApprovedDownloadUrl -Url 'https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-9.9.9.exe' -ExpectedFileName $pin) { $problems += 'wrong filename pin accepted' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'https + approved host + exact filename pin required; file scheme only with the explicit seam switch; every other shape rejected' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP10 production ZIP verification enforces the decompression limit' {
    $signing = New-DisposableSigningFixture 'tp10-keys'
    $zipPath = Join-Path (Join-Path $fixtureRoot 'baseline-tp10') 'ABDiskAnalyzer-1.2.0-win-x64.zip'
    $baseline = New-MockProductionBaseline 'tp10' $signing '1.2.0' -RealExe -ZipUrl ('file:///' + ($zipPath -replace '\\', '/'))
    New-TestZip -Path $zipPath -Entries @([pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = [System.IO.File]::ReadAllBytes($baseline.ExePath) })
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-CandidateDir', (Join-Path $fixtureRoot 'tp10-absent'), '-MaxEntryBytes', '64', '-TimeoutSec', '5')
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 despite the decompression-limit breach' }
    if ($r.Output -notmatch 'FAIL\s+ZIP decompression limit') { $problems += 'missing FAIL ZIP decompression limit row' }
    if ($r.Output -notmatch 'FAIL\s+Portable ZIP verification') { $problems += 'missing FAIL Portable ZIP verification row' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'the 4096-byte entry exceeds the 64-byte cap; streaming verification fails closed' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP11 production ZIP verification rejects an embedded exe that differs from the authenticated standalone' {
    $signing = New-DisposableSigningFixture 'tp11-keys'
    $zipPath = Join-Path (Join-Path $fixtureRoot 'baseline-tp11') 'ABDiskAnalyzer-1.2.0-win-x64.zip'
    $baseline = New-MockProductionBaseline 'tp11' $signing '1.2.0' -RealExe -ZipUrl ('file:///' + ($zipPath -replace '\\', '/'))
    $wrongBytes = New-Object byte[] 100
    for ($i = 0; $i -lt 100; $i++) { $wrongBytes[$i] = [byte]($i % 251) }
    New-TestZip -Path $zipPath -Entries @([pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = $wrongBytes })
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-CandidateDir', (Join-Path $fixtureRoot 'tp11-absent'), '-TimeoutSec', '5')
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'exit was 0 despite the embedded-exe mismatch' }
    if ($r.Output -notmatch 'FAIL\s+ZIP embedded exe size') { $problems += 'missing FAIL ZIP embedded exe size row' }
    if ($r.Output -notmatch 'FAIL\s+ZIP embedded exe identity') { $problems += 'missing FAIL ZIP embedded exe identity row' }
    if ($r.Output -notmatch 'PASS\s+ZIP structure \(single unversioned entry\)') { $problems += 'structure row should still PASS (the entry name is correct)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'the 100-byte wrong embedded exe is rejected on size and identity; the structure row stays PASS' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP12 production ZIP verification accepts a correctly formed portable ZIP (positive control)' {
    $signing = New-DisposableSigningFixture 'tp12-keys'
    $zipPath = Join-Path (Join-Path $fixtureRoot 'baseline-tp12') 'ABDiskAnalyzer-1.2.0-win-x64.zip'
    $baseline = New-MockProductionBaseline 'tp12' $signing '1.2.0' -RealExe -ZipUrl ('file:///' + ($zipPath -replace '\\', '/'))
    New-TestZip -Path $zipPath -Entries @([pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = [System.IO.File]::ReadAllBytes($baseline.ExePath) })
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-CandidateDir', (Join-Path $fixtureRoot 'tp12-absent'), '-TimeoutSec', '5')
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
    foreach ($row in @('ZIP structure \(single unversioned entry\)', 'ZIP decompression limit', 'ZIP embedded exe size', 'ZIP embedded exe identity')) {
        if ($r.Output -notmatch ("PASS\s+" + $row)) { $problems += ("missing PASS row: {0}" -f $row) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'correct ZIP fully verified offline: structure, decompression limit, embedded exe size and identity all PASS; exit 0' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- Step 69A.2: strict-mode and candidate-evidence tests (TP13-TP20) ----------------
# TP13-TP20 exercise the Step 69A.2 section-3 contracts of Test-ProductionRelease.ps1:
# the -Strict mandatory-gate escalation, byte-exact local-candidate evidence comparison,
# destination-exact product-page link validation and the -ExpectedVersion semantics.
# Everything runs against file:/// fixtures and dead local ports - never a network endpoint.

function New-PvCandidateFixture([string]$Name, [string]$Version = '1.2.0') {
    # Builds a fully consistent offline production-verification fixture: a signed mock
    # baseline (-RealExe, file:/// download URL, published ZIP URL) plus a byte-identical
    # local candidate directory. Returns the signing fixture, baseline, candidate directory
    # and the common argument list for Test-ProductionRelease.ps1.
    $signing = New-DisposableSigningFixture ($Name + '-keys')
    $zipPath = Join-Path (Join-Path $fixtureRoot ('baseline-' + $Name)) ('{0}-{1}-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName, $Version)
    $baseline = New-MockProductionBaseline $Name $signing $Version -RealExe -ZipUrl ('file:///' + ($zipPath -replace '\\', '/'))
    New-TestZip -Path $zipPath -Entries @([pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = [System.IO.File]::ReadAllBytes($baseline.ExePath) })
    $candidateDir = Join-Path $fixtureRoot ($Name + '-candidate')
    New-Item -ItemType Directory -Path $candidateDir -Force | Out-Null
    Copy-Item -LiteralPath $baseline.ExePath -Destination (Join-Path $candidateDir ('{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, $Version))
    Copy-Item -LiteralPath $baseline.ManifestPath -Destination (Join-Path $candidateDir 'latest.json')
    Copy-Item -LiteralPath $baseline.SignaturePath -Destination (Join-Path $candidateDir 'latest.json.sig')
    Copy-Item -LiteralPath $zipPath -Destination (Join-Path $candidateDir ('{0}-{1}-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName, $Version))
    return [pscustomobject]@{
        Signing = $signing; Baseline = $baseline; CandidateDir = $candidateDir
        Common = @('-ManifestUrl', $baseline.ManifestUrl, '-SignatureUrl', $baseline.SignatureUrl, '-TrustKeyPath', $signing.TrustKeyPath, '-CandidateDir', $candidateDir, '-TimeoutSec', '5')
    }
}

function New-PvPage([string]$Name, [string]$Html) {
    # Writes a product-page fixture (UTF-8, no BOM) and returns its file:/// URL.
    $page = Join-Path $fixtureRoot ($Name + '.html')
    [System.IO.File]::WriteAllText($page, $Html, (New-Object System.Text.UTF8Encoding($false)))
    return 'file:///' + ($page -replace '\\', '/')
}

Invoke-Test 'TP13 strict production verification passes end-to-end on a fully consistent offline fixture (positive control)' {
    $fx = New-PvCandidateFixture 'tp13'
    $page = New-PvPage 'tp13-page' ('<html><body><a href="/downloads/disk-analyzer/ABDiskAnalyzer-1.2.0.exe">EXE</a> <a href="/downloads/disk-analyzer/ABDiskAnalyzer-1.2.0-win-x64.zip">ZIP</a></body></html>')
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-Strict', '-ExpectedVersion', '1.2.0', '-ProductPageUrl', $page))
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
    foreach ($row in @('Signature \(RSA-PSS', 'Expected version match', 'Executable SHA-256 vs manifest', 'Executable size vs manifest', 'ZIP structure \(single unversioned entry\)', 'Local candidate vs production', 'Local candidate ZIP vs production', 'Local candidate manifest vs production', 'Local candidate signature vs production', 'Product page download link', 'Product page ZIP download link')) {
        if ($r.Output -notmatch ('PASS\s+' + $row)) { $problems += ('missing PASS row: ' + $row) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'strict run exits 0 only when every mandatory gate PASSes: signature, version, downloads, ZIP, all four candidate evidence pieces and both page links' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP14 a tampered candidate manifest is WARNING non-strict and FAIL under -Strict' {
    $fx = New-PvCandidateFixture 'tp14'
    $tampered = Join-Path $fx.CandidateDir 'latest.json'
    $txt = [System.IO.File]::ReadAllText($tampered)
    [System.IO.File]::WriteAllText($tampered, ($txt + ' '), (New-Object System.Text.UTF8Encoding($false)))
    $nonStrict = Invoke-Tool 'Test-ProductionRelease.ps1' @($fx.Common)
    $strict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-Strict'))
    $problems = @()
    if ($nonStrict.Exit -ne 0) { $problems += 'non-strict run exited 0-adjacent failure count changed' }
    if ($nonStrict.Output -notmatch 'WARNING\s+Local candidate manifest vs production') { $problems += 'missing WARNING candidate-manifest row (non-strict)' }
    if ($strict.Exit -eq 0) { $problems += 'strict run exited 0 despite the tampered candidate manifest' }
    if ($strict.Output -notmatch 'FAIL\s+Local candidate manifest vs production') { $problems += 'missing FAIL candidate-manifest row (strict)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'a different-but-plausible candidate manifest is caught by byte-exact comparison; WARNING stays diagnostic outside -Strict, FAIL inside it' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP15 a tampered candidate detached signature is WARNING non-strict and FAIL under -Strict' {
    $fx = New-PvCandidateFixture 'tp15'
    $sigPath = Join-Path $fx.CandidateDir 'latest.json.sig'
    $txt = [System.IO.File]::ReadAllText($sigPath)
    $tampered = if ($txt.StartsWith('A')) { 'B' + $txt.Substring(1) } else { 'A' + $txt.Substring(1) }
    [System.IO.File]::WriteAllText($sigPath, $tampered, (New-Object System.Text.UTF8Encoding($false)))
    $nonStrict = Invoke-Tool 'Test-ProductionRelease.ps1' @($fx.Common)
    $strict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-Strict'))
    $problems = @()
    if ($nonStrict.Exit -ne 0) { $problems += 'non-strict run reported an unexpected failure count' }
    if ($nonStrict.Output -notmatch 'WARNING\s+Local candidate signature vs production') { $problems += 'missing WARNING candidate-signature row (non-strict)' }
    if ($strict.Exit -eq 0) { $problems += 'strict run exited 0 despite the tampered candidate signature' }
    if ($strict.Output -notmatch 'FAIL\s+Local candidate signature vs production') { $problems += 'missing FAIL candidate-signature row (strict)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'a single-character change to the candidate detached signature is caught by byte-exact comparison in both modes' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP16 an absent candidate yields four NOT RUN evidence rows; -Strict escalates them to FAIL' {
    $fx = New-PvCandidateFixture 'tp16'
    $absent = Join-Path $fixtureRoot 'tp16-absent'
    $common = @('-ManifestUrl', $fx.Baseline.ManifestUrl, '-SignatureUrl', $fx.Baseline.SignatureUrl, '-TrustKeyPath', $fx.Signing.TrustKeyPath, '-CandidateDir', $absent, '-TimeoutSec', '5')
    $nonStrict = Invoke-Tool 'Test-ProductionRelease.ps1' @($common)
    $strict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($common) + @('-Strict'))
    $problems = @()
    $notRun = [regex]::Matches($nonStrict.Output, 'NOT RUN\s+Local candidate').Count
    if ($notRun -ne 4) { $problems += ("expected 4 NOT RUN candidate rows, saw {0}" -f $notRun) }
    if ($nonStrict.Exit -ne 0) { $problems += 'non-strict run with an absent candidate exited non-zero' }
    if ($strict.Exit -eq 0) { $problems += 'strict run exited 0 with an absent candidate - missing evidence must never be success' }
    $strictFail = [regex]::Matches($strict.Output, 'FAIL\s+Local candidate').Count
    if ($strictFail -ne 4) { $problems += ("strict run escalated {0}/4 candidate rows" -f $strictFail) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'four candidate evidence rows report NOT RUN honestly; under -Strict all four escalate to FAIL and the exit code becomes non-zero' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP17 a product-page link resolving outside the disk-analyzer directory is WARNING non-strict and FAIL under -Strict' {
    $fx = New-PvCandidateFixture 'tp17'
    $page = New-PvPage 'tp17-page' '<html><body><a href="/downloads/other-dir/ABDiskAnalyzer-1.2.0.exe">EXE</a> <a href="/downloads/other-dir/ABDiskAnalyzer-1.2.0-win-x64.zip">ZIP</a></body></html>'
    $nonStrict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-ProductPageUrl', $page))
    $strict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-Strict', '-ProductPageUrl', $page))
    $problems = @()
    if ($nonStrict.Exit -ne 0) { $problems += 'non-strict run reported an unexpected failure count' }
    $warnExe = [regex]::Matches($nonStrict.Output, 'WARNING\s+Product page download link').Count
    $warnZip = [regex]::Matches($nonStrict.Output, 'WARNING\s+Product page ZIP download link').Count
    if ($warnExe -ne 1 -or $warnZip -ne 1) { $problems += ("WARNING link rows exe={0} zip={1}" -f $warnExe, $warnZip) }
    if ($strict.Exit -eq 0) { $problems += 'strict run exited 0 despite the wrong-directory page links' }
    $failExe = [regex]::Matches($strict.Output, 'FAIL\s+Product page download link').Count
    $failZip = [regex]::Matches($strict.Output, 'FAIL\s+Product page ZIP download link').Count
    if ($failExe -ne 1 -or $failZip -ne 1) { $problems += ("strict FAIL link rows exe={0} zip={1}" -f $failExe, $failZip) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'link validation is destination-exact: the correct filename in the wrong directory never counts; -Strict escalates both rows to FAIL' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP18 a bare relative href on a page inside the disk-analyzer directory resolves and PASSes both link rows' {
    $fx = New-PvCandidateFixture 'tp18'
    $pageDir = Join-Path $fixtureRoot 'tp18-page\disk-analyzer'
    New-Item -ItemType Directory -Path $pageDir -Force | Out-Null
    $pagePath = Join-Path $pageDir 'product.html'
    [System.IO.File]::WriteAllText($pagePath, '<html><body><a href="ABDiskAnalyzer-1.2.0.exe">EXE</a> <a href="ABDiskAnalyzer-1.2.0-win-x64.zip">ZIP</a></body></html>', (New-Object System.Text.UTF8Encoding($false)))
    $page = 'file:///' + ($pagePath -replace '\\', '/')
    $r = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-ProductPageUrl', $page))
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
    if ($r.Output -notmatch 'PASS\s+Product page download link') { $problems += 'missing PASS exe link row' }
    if ($r.Output -notmatch 'PASS\s+Product page ZIP download link') { $problems += 'missing PASS ZIP link row' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'relative hrefs are resolved against the product-page URL before the destination check; a page living in the approved directory validates cleanly' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP19 a product page without download links is WARNING non-strict and FAIL under -Strict' {
    $fx = New-PvCandidateFixture 'tp19'
    $page = New-PvPage 'tp19-page' '<html><body><p>no download links here</p></body></html>'
    $nonStrict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-ProductPageUrl', $page))
    $strict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-Strict', '-ProductPageUrl', $page))
    $problems = @()
    if ($nonStrict.Exit -ne 0) { $problems += 'non-strict run reported an unexpected failure count' }
    $warn = [regex]::Matches($nonStrict.Output, 'WARNING\s+Product page').Count
    if ($warn -ne 2) { $problems += ("expected 2 WARNING page rows, saw {0}" -f $warn) }
    if ($strict.Exit -eq 0) { $problems += 'strict run exited 0 despite the linkless page' }
    $fail = [regex]::Matches($strict.Output, 'FAIL\s+Product page').Count
    if ($fail -ne 2) { $problems += ("expected 2 strict FAIL page rows, saw {0}" -f $fail) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'a page merely mentioning nothing never fabricates a link row; both link gates stay WARNING outside -Strict and FAIL inside it' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'TP20 -ExpectedVersion drives the expected-version row: newer PENDING, older FAIL' {
    $fx = New-PvCandidateFixture 'tp20'
    $problems = @()
    # (a) expected NEWER than production (1.2.1 vs 1.2.0): PENDING outside -Strict, FAIL inside.
    $pendingNonStrict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-ExpectedVersion', '1.2.1'))
    $pendingStrict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-Strict', '-ExpectedVersion', '1.2.1'))
    if ($pendingNonStrict.Output -notmatch 'PENDING\s+Expected version match') { $problems += 'expected-newer run did not report PENDING' }
    if ($pendingNonStrict.Exit -ne 0) { $problems += 'expected-newer non-strict run exited non-zero; PENDING must stay diagnostic' }
    if ($pendingStrict.Exit -eq 0) { $problems += 'expected-newer strict run exited 0; PENDING must escalate under -Strict' }
    if ($pendingStrict.Output -notmatch 'FAIL\s+Expected version match') { $problems += 'expected-newer strict run missing the FAIL row' }
    # (b) expected OLDER than production (1.1.0 vs 1.2.0): FAIL in BOTH modes.
    $olderNonStrict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-ExpectedVersion', '1.1.0'))
    $olderStrict = Invoke-Tool 'Test-ProductionRelease.ps1' (@($fx.Common) + @('-Strict', '-ExpectedVersion', '1.1.0'))
    if ($olderNonStrict.Output -notmatch 'FAIL\s+Expected version match') { $problems += 'expected-older run missing the FAIL row (non-strict)' }
    if ($olderNonStrict.Exit -eq 0) { $problems += 'expected-older non-strict run exited 0' }
    if ($olderStrict.Output -notmatch 'FAIL\s+Expected version match') { $problems += 'expected-older run missing the FAIL row (strict)' }
    if ($olderStrict.Exit -eq 0) { $problems += 'expected-older strict run exited 0' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'expected version newer than production reports PENDING (diagnostic outside -Strict, FAIL inside); expected version older than production FAILs in both modes' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'Z1 staging with -IncludeZip uploads four verified finals and creates VALIDATE' {
    $ctx = New-StagingTestContext 'z1'
    $exePath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe'
    $zipPath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0-win-x64.zip'
    New-TestZip -Path $zipPath -Entries @([pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = [System.IO.File]::ReadAllBytes($exePath) })
    $r = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-IncludeZip'))
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 2) -join ' | ')) }
    if ($r.Output -notmatch 'ZIP preflight') { $problems += 'missing ZIP preflight confirmation' }
    $files = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'ABDiskAnalyzer-1.2.0-win-x64.zip', 'VALIDATE')) {
        if ($files -notcontains $n) { $problems += "remote staging dir is missing: $n" }
    }
    if ($files -contains 'DEPLOY') { $problems += 'DEPLOY trigger exists (must never happen)' }
    $remoteZip = Join-Path (Get-StubStagedDir) 'ABDiskAnalyzer-1.2.0-win-x64.zip'
    if ((Test-Path -LiteralPath $remoteZip) -and ((Get-Sha256Hex $remoteZip) -ne (Get-Sha256Hex $zipPath))) { $problems += 'remote ZIP differs from the local ZIP' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'four finals + VALIDATE staged; ZIP downloaded back byte-identical; no DEPLOY trigger' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'Z2 staging with -IncludeZip refuses a missing ZIP before any transfer' {
    $ctx = New-StagingTestContext 'z2'
    $r = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-IncludeZip'))
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if (($r.Exit -ne 0) -and ($r.Output -match 'required candidate artifact missing') -and ($staged.Count -eq 0)) {
        return @{ Status = 'PASS'; Detail = 'missing ZIP refused in preflight; remote staging dir untouched' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; staged {1}; tail: {2}" -f $r.Exit, $staged.Count, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'Z3 staging refuses a multi-entry ZIP (exactly one unversioned entry required)' {
    $ctx = New-StagingTestContext 'z3'
    $exePath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe'
    $zipPath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0-win-x64.zip'
    New-TestZip -Path $zipPath -Entries @(
        [pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = [System.IO.File]::ReadAllBytes($exePath) },
        [pscustomobject]@{ Name = 'extra.txt'; Bytes = [System.Text.Encoding]::ASCII.GetBytes('unexpected entry') })
    $r = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-IncludeZip'))
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if (($r.Exit -ne 0) -and ($r.Output -match 'ZIP structure invalid') -and ($staged.Count -eq 0)) {
        return @{ Status = 'PASS'; Detail = 'multi-entry ZIP refused in preflight; remote staging dir untouched' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; staged {1}; tail: {2}" -f $r.Exit, $staged.Count, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'Z4 staging refuses a ZIP whose embedded exe is not byte-identical' {
    $ctx = New-StagingTestContext 'z4'
    $zipPath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0-win-x64.zip'
    New-TestZip -Path $zipPath -Entries @([pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = [System.Text.Encoding]::ASCII.GetBytes('DIFFERENT EMBEDDED CONTENT') })
    $r = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-IncludeZip'))
    $staged = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue)
    if (($r.Exit -ne 0) -and ($r.Output -match 'not byte-identical to the standalone signed executable') -and ($staged.Count -eq 0)) {
        return @{ Status = 'PASS'; Detail = 'mismatched embedded exe refused in preflight; remote staging dir untouched' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; staged {1}; tail: {2}" -f $r.Exit, $staged.Count, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'Z5 default staging keeps the three-final workflow even when a ZIP is present' {
    $ctx = New-StagingTestContext 'z5'
    $exePath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe'
    $zipPath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0-win-x64.zip'
    New-TestZip -Path $zipPath -Entries @([pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = [System.IO.File]::ReadAllBytes($exePath) })
    $r = Invoke-Tool 'Stage-Release.ps1' @($ctx.Common)
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
    $files = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if ($files -notcontains $n) { $problems += "remote staging dir is missing: $n" }
    }
    if ($files -contains 'ABDiskAnalyzer-1.2.0-win-x64.zip') { $problems += 'ZIP was uploaded without -IncludeZip (default workflow must stay three finals)' }
    if ($files -contains 'DEPLOY') { $problems += 'DEPLOY trigger exists (must never happen)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'default staging unchanged: three finals + VALIDATE; ZIP ignored without -IncludeZip' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- path-resilience tests (arbitrary working directories) -------------------------------------------------------
# PR1-PR3 prove the tools resolve everything from $PSScriptRoot and their explicit seam
# parameters: they work from a working directory containing spaces and from System32, and
# never write beside the executable or into the CWD.

Invoke-Test 'PR1 manager runs from a working directory containing spaces' {
    $f = Get-ManagerFixtureArgs 'pr1'
    $spaced = Join-Path $fixtureRoot 'cwd with spaces'
    New-Item -ItemType Directory -Path $spaced -Force | Out-Null
    $r = $null
    Push-Location -LiteralPath $spaced
    try { $r = Invoke-Tool 'Manage-Release.ps1' (@('-ListActions') + $f.Args) } finally { Pop-Location }
    if (($r.Exit -eq 0) -and ($r.Output -match '-Action\s+status\s')) {
        return @{ Status = 'PASS'; Detail = 'manager listed actions correctly from a spaced CWD' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'PR2 production verification runs from System32 without path assumptions' {
    $r = $null
    Push-Location -LiteralPath (Join-Path $env:SystemRoot 'System32')
    try {
        $r = Invoke-Tool 'Test-ProductionRelease.ps1' @('-ManifestUrl', 'https://127.0.0.1:9/latest.json', '-SignatureUrl', 'https://127.0.0.1:9/latest.json.sig', '-TimeoutSec', '5')
    } finally { Pop-Location }
    if (($r.Exit -ne 0) -and ($r.Output -match 'Production release verification') -and ($r.Output -match 'FAIL\s+Transport')) {
        return @{ Status = 'PASS'; Detail = 'verifier ran from System32; dead endpoint reported honestly as FAIL' }
    }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'PR3 manager writes history only to the configured workspace, never the CWD' {
    $f = Get-ManagerFixtureArgs 'pr3'
    $sys32 = Join-Path $env:SystemRoot 'System32'
    $r = $null
    Push-Location -LiteralPath $sys32
    try { $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'status') + $f.Args) } finally { Pop-Location }
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if (-not (Test-Path -LiteralPath (Join-Path $f.Ws 'release-history.jsonl'))) { $problems += 'history not written to the configured workspace' }
    if (Test-Path -LiteralPath (Join-Path $sys32 'release-history.jsonl')) { $problems += 'history leaked into System32' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'history confined to the -Workspace directory from any CWD' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- protected server status tests (STEP 69B.1) -------------------------------------------------------------------
# SR1-SR18 exercise the Windows CLIENT side of the protected server status architecture
# against the mocked sftp stub: the integration is DISABLED BY DEFAULT (disabled = no
# remote connection at all), a correlated server result establishes success ONLY for the
# exact requested identity, operations never cross-authorize, malformed/oversized/missing
# results are never success, and legacy 12-character request records stay informational.
# JR1-JR10 exercise the durable staging-operation journal: an unresolved journal blocks
# staging, the INTENT state clears only on POSITIVE remote proof, reconciliation is
# read-only + human-confirmed and quarantines (never deletes). Server-side semantics
# (request intake, result store, POSIX permissions) are covered by server\linux\tests.

$script:SRTestId = '0123456789abcdef0123456789abcdef'

function New-ServerResultDoc {
    # Contract-valid server result document bound to the SR fixture identity; mutations
    # are applied per-test through the parameters.
    param(
        [string]$RequestId = $script:SRTestId,
        [string]$Operation = 'validate',
        [string]$State = 'PASS',
        [string]$Version = '1.2.0',
        [string]$Application = $ReleaseConfig.AppName,
        [string]$ManifestSha256 = ('b' * 64),
        [string]$SignatureSha256 = ('c' * 64),
        [string]$ExeSha256 = ('e' * 64),
        [object]$ZipSha256 = $null,
        [bool]$IncludeZip = $false,
        [string]$BaselineVersion = $Version,
        [object[]]$Checks = @()
    )
    $completed = if ($State -in @('PASS', 'FAIL', 'UNKNOWN')) { '2026-12-18T00:01:00Z' } else { $null }
    $doc = [ordered]@{
        schemaVersion   = $ReleaseConfig.ServerContractSchemaVersion
        requestId       = $RequestId
        operation       = $Operation
        application     = $Application
        version         = $Version
        result          = $State
        startedUtc      = '2026-12-18T00:00:00Z'
        completedUtc    = $completed
        manifestSha256  = $ManifestSha256
        signatureSha256 = $SignatureSha256
        exeSha256       = $ExeSha256
        zipSha256       = $ZipSha256
        includeZip      = $IncludeZip
        baselineVersion = $BaselineVersion
        checks          = $Checks
        errorCode       = $null
        message         = $null
    }
    return ($doc | ConvertTo-Json -Depth 5 -Compress)
}

function New-ServerEarnedChecks {
    # STEP 69B.2.1: the COMPLETE mandatory check set for an operation, every name
    # recorded PASS - the Windows mirror of the Python earned_checks helper. A
    # structurally valid request alone can never accumulate these names; only a
    # result that actually earned the evidence carries them.
    param([string]$Operation = 'validate', [bool]$IncludeZip = $false)
    $names = @(Get-ServerMandatoryCheckNames -Operation $Operation -IncludeZip $IncludeZip)
    return @($names | ForEach-Object { [pscustomobject]@{ name = $_; status = 'PASS'; detail = 'earned evidence (test fixture)' } })
}

function New-ServerJournalDoc {
    # staging-operation.json fixture carrying a COMPLETE correlation identity.
    param(
        [string]$State = 'REQUEST_SENT',
        [string]$Operation = 'validate',
        [string]$RequestId = $script:SRTestId,
        [string]$Version = '1.2.0',
        [string]$ExeSha256 = ('e' * 64),
        [string]$ManifestSha256 = ('b' * 64),
        [string]$SignatureSha256 = ('c' * 64),
        [object]$ZipSha256 = $null,
        [bool]$IncludeZip = $false
    )
    $doc = [ordered]@{
        schemaVersion = 1
        requestId     = $RequestId
        operation     = $Operation
        application   = $ReleaseConfig.AppName
        version       = $Version
        includeZip    = $IncludeZip
        identity      = [ordered]@{ exeSha256 = $ExeSha256; manifestSha256 = $ManifestSha256; signatureSha256 = $SignatureSha256; zipSha256 = $ZipSha256 }
        state         = $State
        history       = @()
        updatedUtc    = '2026-12-18T00:00:00Z'
        note          = 'test fixture'
    }
    return ($doc | ConvertTo-Json -Depth 6 -Compress)
}

function Set-ServerIntegrationGateFixture([string]$Ws, $Enabled) {
    # $Enabled = $true -> explicit enablement; $null -> remove the gate (default state).
    $gatePath = Join-Path $Ws 'server-integration.json'
    if ($null -eq $Enabled) {
        if (Test-Path -LiteralPath $gatePath) { Remove-Item -LiteralPath $gatePath -Force }
        return
    }
    $doc = [ordered]@{ schemaVersion = 1; enabled = $Enabled; enabledUtc = '2026-12-18T00:00:00Z'; note = 'test fixture' }
    Write-TextNoBom -Path $gatePath -Text ($doc | ConvertTo-Json -Depth 4)
}

function Get-StubResultsDir {
    # Local directory backing the SFTP-visible PROTECTED results area /results/disk-analyzer/.
    return (Join-Path $env:STUB_SFTP_ROOT 'results\disk-analyzer')
}

function Invoke-ManagerActionWithStub([string]$Action, [string]$Ws, [string]$Fx, [string[]]$Extra = $null, [string[]]$StdinLines = $null) {
    $toolArgs = @('-Action', $Action, '-ProjectRoot', $Fx, '-Workspace', $Ws,
        '-PendingStatePath', (Join-Path $Fx 'tools\pending-release.json'),
        '-SftpPath', $stub.StubPath)
    if ($Extra) { $toolArgs += @($Extra) }
    return (Invoke-Tool 'Manage-Release.ps1' $toolArgs -StdinLines $StdinLines)
}

Invoke-Test 'SR1 server status actions default to DISABLED and never connect remotely' {
    $f = Get-ManagerFixtureArgs 'sr1'
    $log = Join-Path $fixtureRoot 'sr1-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr1-remote') $log
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'DISABLED') { $problems += 'output lacks the DISABLED guidance' }
    if ($r.Output -notmatch 'No remote connection was made') { $problems += 'missing the explicit no-connection notice' }
    if ($r.Output -notmatch 'Legacy behaviour is preserved') { $problems += 'missing legacy-compatibility notice' }
    if (Test-Path -LiteralPath $log) { $problems += 'the sftp stub was contacted while the gate was disabled' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'disabled default: guidance shown, zero remote connections' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR2 a malformed gate file is treated as DISABLED (fail closed)' {
    $f = Get-ManagerFixtureArgs 'sr2'
    $log = Join-Path $fixtureRoot 'sr2-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr2-remote') $log
    [System.IO.File]::WriteAllText((Join-Path $f.Ws 'server-integration.json'), '{ this is not json', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'malformed') { $problems += 'output does not report the malformed gate' }
    if ($r.Output -notmatch 'No remote connection was made') { $problems += 'a malformed gate must not enable remote access' }
    if (Test-Path -LiteralPath $log) { $problems += 'the sftp stub was contacted with a malformed gate' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'malformed gate treated as DISABLED; nothing connected' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR3 a correlated PASS result establishes the outcome for the exact identity' {
    $f = Get-ManagerFixtureArgs 'sr3'
    $log = Join-Path $fixtureRoot 'sr3-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr3-remote') $log
    Set-ServerIntegrationGateFixture $f.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'PASS')
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'PASS: server validation completed for the EXACT requested identity') { $problems += 'no correlated PASS line' }
    if ($r.Output -notmatch ([regex]::Escape($script:SRTestId))) { $problems += 'PASS line lacks the requestId' }
    # Read-only retrieval only: the stub log must contain ls/get lines and nothing else.
    if (Test-Path -LiteralPath $log) {
        $bad = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -notmatch '^(ls -l|get) ' })
        if ($bad.Count -gt 0) { $problems += ("non-read-only stub traffic: {0}" -f ($bad -join ' | ')) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'correlated PASS established; retrieval read-only' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR4 a result carrying a DIFFERENT requestId never authorizes the request' {
    $f = Get-ManagerFixtureArgs 'sr4'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr4-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-fedcba9876543210fedcba9876543210.json')) -Text (New-ServerResultDoc -RequestId 'fedcba9876543210fedcba9876543210')
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $ok = ($r.Exit -eq 1) -and ($r.Output -match 'does NOT authorize the expected release-candidate identity') -and ($r.Output -match 'requestId') -and ($r.Output -notmatch 'EXACT requested identity')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'foreign requestId result refused with a correlation failure' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'SR5 every correlated identity-field mismatch fails closed' {
    $f = Get-ManagerFixtureArgs 'sr5'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr5-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $cases = @(
        @{ Name = 'version';        Doc = (New-ServerResultDoc -Version '9.9.9') },
        @{ Name = 'manifestSha256'; Doc = (New-ServerResultDoc -ManifestSha256 ('a' * 64)) },
        @{ Name = 'exeSha256';      Doc = (New-ServerResultDoc -ExeSha256 ('a' * 64)) },
        @{ Name = 'signatureSha256'; Doc = (New-ServerResultDoc -SignatureSha256 ('a' * 64)) },
        @{ Name = 'includeZip';     Doc = (New-ServerResultDoc -IncludeZip $true -ZipSha256 ('d' * 64)) }
    )
    $problems = @()
    foreach ($case in $cases) {
        Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text $case.Doc
        $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
        $ok = ($r.Exit -eq 1) -and ($r.Output -match 'does NOT authorize the expected release-candidate identity') -and ($r.Output -notmatch 'EXACT requested identity')
        if (-not $ok) { $problems += ("{0}: exit {1}" -f $case.Name, $r.Exit) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'version/manifest/exe/signature/zip identity mismatches all refused' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR6 operations never cross-authorize (rehearsal result ignored for validation)' {
    $f = Get-ManagerFixtureArgs 'sr6'
    Set-ServerIntegrationGateFixture $f.Ws $true
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT' -Operation 'validate')
    $problems = @()
    # Direction 1: a fully valid PASS result for the REHEARSAL operation must be
    # ignored by a validation query - operations never cross-authorize.
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr6-rehearsal-store') ''
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -Operation 'rehearsal')
    $r1 = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    if ($r1.Exit -ne 0) { $problems += ("validation-status exit {0}" -f $r1.Exit) }
    if ($r1.Output -notmatch 'ignored for this query') { $problems += 'validation query did not ignore the rehearsal result' }
    if ($r1.Output -match 'EXACT requested identity') { $problems += 'a rehearsal result satisfied a validation query' }
    # Direction 2 (vice versa): a fully valid PASS result for the VALIDATE
    # operation must be ignored by a rehearsal query.
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr6-validate-store') ''
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -Operation 'validate')
    $r2 = Invoke-ManagerActionWithStub 'rehearsal-status' $f.Ws $f.Fx
    if ($r2.Exit -ne 0) { $problems += ("rehearsal-status exit {0}" -f $r2.Exit) }
    if ($r2.Output -notmatch 'ignored for this query') { $problems += 'rehearsal query did not ignore the mismatched operation' }
    if ($r2.Output -match 'EXACT requested identity') { $problems += 'the validate-operation result satisfied a rehearsal query' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'operation separation enforced in both directions' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR7 a missing/unreachable result store is UNKNOWN and never success' {
    $f = Get-ManagerFixtureArgs 'sr7'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr7-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    # The protected results area does not exist: the stub listing fails (exit 1).
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'UNKNOWN') { $problems += 'no UNKNOWN row for the unreachable store' }
    if ($r.Output -notmatch 'does NOT prove any request was never received') { $problems += 'missing the absence-is-not-proof notice' }
    if ($r.Output -match 'EXACT requested identity') { $problems += 'absence was treated as success' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'missing store reported UNKNOWN; nothing inferred' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR8 malformed and oversized results are FAIL rows, never success' {
    $f = Get-ManagerFixtureArgs 'sr8'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr8-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text '{ not valid json'
    $oversized = (New-ServerResultDoc -RequestId 'fedcba9876543210fedcba9876543210') + (' ' * 66000)
    Write-TextNoBom -Path (Join-Path $results 'result-fedcba9876543210fedcba9876543210.json') -Text $oversized
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $ok = ($r.Exit -eq 1) -and ($r.Output -match 'MALFORMED/UNTRUSTED') -and ($r.Output -notmatch 'EXACT requested identity')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'malformed + oversized results reported as failures' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'SR9 unexpected child names in the protected store are ignored, never processed' {
    $f = Get-ManagerFixtureArgs 'sr9'
    $log = Join-Path $fixtureRoot 'sr9-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr9-remote') $log
    Set-ServerIntegrationGateFixture $f.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results 'notes.txt') -Text 'not a result'
    Write-TextNoBom -Path (Join-Path $results 'result-ZZZ.json') -Text 'not a result name'
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'PASS')
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'unexpected child name') { $problems += 'unexpected children not reported' }
    if ($r.Output -notmatch 'EXACT requested identity') { $problems += 'the valid correlated result was not established' }
    if (Test-Path -LiteralPath $log) {
        $gets = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -match '^get ' })
        if ($gets.Count -ne 1) { $problems += ("expected exactly 1 download (the valid result); saw {0}" -f $gets.Count) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'unexpected children ignored; only the valid result downloaded' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR10 legacy 12-char request records are informational only' {
    $f = Get-ManagerFixtureArgs 'sr10'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr10-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    $legacyDir = Join-Path $f.Ws 'validation-requests'
    New-Item -ItemType Directory -Path $legacyDir -Force | Out-Null
    $legacy = [ordered]@{ kind = 'server-validation'; status = 'PENDING'; requestId = 'abc123def456'; version = '1.2.0'; requestedUtc = '2026-12-18T00:00:00Z' }
    Write-TextNoBom -Path (Join-Path $legacyDir 'legacy-validation.json') -Text ($legacy | ConvertTo-Json)
    # No journal and an EMPTY store: the legacy record must never become automated success.
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'LEGACY request record') { $problems += 'legacy record not surfaced' }
    if ($r.Output -notmatch 'informational only') { $problems += 'missing the informational-only warning' }
    if ($r.Output -match 'EXACT requested identity') { $problems += 'a legacy record established automated success' }
    if ($r.Output -notmatch 'PENDING') { $problems += 'no PENDING row for the absent result' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'legacy record informational; absence reported PENDING, never success' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR11 a PASS result without a local identity is UNVERIFIED' {
    $f = Get-ManagerFixtureArgs 'sr11'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr11-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'PASS')
    # No journal => no correlation identity.
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'UNVERIFIED') { $problems += 'PASS without identity not marked UNVERIFIED' }
    if ($r.Output -match 'EXACT requested identity') { $problems += 'an uncorrelated PASS established success' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'uncorrelated PASS treated as UNVERIFIED context only' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR12 a correlated FAIL result exits non-zero with the server errorCode' {
    $f = Get-ManagerFixtureArgs 'sr12'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr12-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    $doc = New-ServerResultDoc -State 'FAIL'
    $obj = $doc | ConvertFrom-Json
    $obj.PSObject.Properties['errorCode'].Value = 'SIGNATURE_MISMATCH'
    $obj.PSObject.Properties['message'].Value = 'fixture failure'
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text ($obj | ConvertTo-Json -Depth 5 -Compress)
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $ok = ($r.Exit -eq 1) -and ($r.Output -match 'FAIL: server validation failed') -and ($r.Output -match 'SIGNATURE_MISMATCH')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'correlated FAIL reported with errorCode; exit 1' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'SR13 a correlated UNKNOWN result is never success' {
    $f = Get-ManagerFixtureArgs 'sr13'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr13-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'UNKNOWN')
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $ok = ($r.Exit -eq 0) -and ($r.Output -match 'UNKNOWN is never success') -and ($r.Output -notmatch 'EXACT requested identity')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'UNKNOWN surfaced verbatim; never success' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r`n" | Where-Object { $_.Trim() } | Select-Object -Last 1))) }
}

Invoke-Test 'SR14 bounded polling terminates within the configured timeout' {
    $f = Get-ManagerFixtureArgs 'sr14'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr14-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    # Empty store + polling: PENDING never becomes terminal, so the TOTAL wait must be bounded.
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx @('-ServerStatusPollSeconds', '1', '-ServerStatusPollTimeoutSeconds', '2')
    $sw.Stop()
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'Bounded polling timed out after 2s') { $problems += 'no bounded-polling timeout notice' }
    $passes = @([regex]::Matches($r.Output, 'Inspection pass') ).Count
    if ($passes -lt 2) { $problems += ("expected multiple inspection passes; saw {0}" -f $passes) }
    if ($sw.Elapsed.TotalSeconds -gt 30) { $problems += ("polling ran {0:n1}s - not bounded" -f $sw.Elapsed.TotalSeconds) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = ("polling bounded: {0} passes in {1:n1}s" -f $passes, $sw.Elapsed.TotalSeconds) } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR15 staging with the gate DISABLED keeps the legacy three-finals + VALIDATE flow' {
    $ctx = New-StagingTestContext 'sr15'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $null
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'Server integration is DISABLED') { $problems += 'no DISABLED notice from staging' }
    $files = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File | ForEach-Object { $_.Name })
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if ($files -notcontains $n) { $problems += "remote staging dir is missing: $n" }
    }
    $requestsDir = Join-Path $env:STUB_SFTP_ROOT 'staging\disk-analyzer\requests'
    if (Test-Path -LiteralPath $requestsDir) { $problems += 'a requests area was created while the gate was disabled' }
    $journal = Join-Path $ctx.Ws 'staging-operation.json'
    if (-not (Test-Path -LiteralPath $journal)) { $problems += 'no journal written' }
    else {
        $j = [System.IO.File]::ReadAllText($journal) | ConvertFrom-Json
        if ([string]$j.state -ne 'COMPLETED') { $problems += ("journal state {0}" -f $j.state) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'legacy flow unchanged: three finals + VALIDATE; no requests area' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR16 staging with the gate ENABLED commits a correlated request file atomically' {
    $ctx = New-StagingTestContext 'sr16'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'Correlated request file committed') { $problems += 'no request-file commit notice' }
    $files = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File | ForEach-Object { $_.Name })
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if ($files -notcontains $n) { $problems += "remote staging dir is missing: $n" }
    }
    if ($files -contains 'DEPLOY') { $problems += 'DEPLOY trigger exists (must never happen)' }
    $requestsDir = Join-Path $env:STUB_SFTP_ROOT 'staging\disk-analyzer\requests'
    $reqFiles = @(Get-ChildItem -LiteralPath $requestsDir -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    if ($reqFiles.Count -ne 1) { $problems += ("expected exactly 1 request file; saw {0}" -f $reqFiles.Count) }
    elseif ($reqFiles[0] -notmatch '^request-[0-9a-f]{32}\.json$') { $problems += ("unexpected request file name: {0}" -f $reqFiles[0]) }
    else {
        $req = [System.IO.File]::ReadAllText((Join-Path $requestsDir $reqFiles[0])) | ConvertFrom-Json
        if ([string]$req.operation -ne 'validate') { $problems += ("request operation {0}" -f $req.operation) }
        if ([string]$req.version -ne '1.2.0') { $problems += ("request version {0}" -f $req.version) }
        if ([string]$req.requestId -notmatch '^[0-9a-f]{32}$') { $problems += 'request requestId not 32-hex' }
        $reqErrors = @(Get-ServerRequestContractErrors -JsonText ([System.IO.File]::ReadAllText((Join-Path $requestsDir $reqFiles[0]))))
        if ($reqErrors.Count -gt 0) { $problems += ("request file fails the contract: {0}" -f ($reqErrors -join '; ')) }
        # The journal must carry the SAME requestId (identity binding).
        $j = [System.IO.File]::ReadAllText((Join-Path $ctx.Ws 'staging-operation.json')) | ConvertFrom-Json
        if ([string]$j.requestId -ne [string]$req.requestId) { $problems += 'journal requestId does not match the committed request file' }
        if ([string]$j.state -ne 'COMPLETED') { $problems += ("journal state {0}" -f $j.state) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'correlated request committed atomically; journal bound to the same requestId' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR17 the enable-gate refuses a wrong confirmation and leaves the state unchanged' {
    $f = Get-ManagerFixtureArgs 'sr17'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr17-remote') ''
    $gatePath = Join-Path $f.Ws 'server-integration.json'
    $r = Invoke-ManagerActionWithStub 'enable-server-integration' $f.Ws $f.Fx @() @('WRONG')
    $problems = @()
    if ($r.Output -notmatch 'NOT changed') { $problems += 'no fail-closed abort notice' }
    if (Test-Path -LiteralPath $gatePath) { $problems += 'the gate was enabled despite a wrong confirmation' }
    # Empty stdin (default harness line) must also abort, not enable.
    $r2 = Invoke-ManagerActionWithStub 'enable-server-integration' $f.Ws $f.Fx
    if ($r2.Output -notmatch 'NOT changed') { $problems += 'empty confirmation did not abort' }
    if (Test-Path -LiteralPath $gatePath) { $problems += 'the gate was enabled on empty confirmation' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'gate enablement refused on wrong/empty confirmation (fail closed)' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR18 the enable-gate round-trips ENABLE then DISABLE explicitly' {
    $f = Get-ManagerFixtureArgs 'sr18'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr18-remote') ''
    $gatePath = Join-Path $f.Ws 'server-integration.json'
    $r1 = Invoke-ManagerActionWithStub 'enable-server-integration' $f.Ws $f.Fx @() @('ENABLE')
    $problems = @()
    if ($r1.Output -notmatch 'Server integration ENABLED') { $problems += 'ENABLE did not report success' }
    if (-not (Test-Path -LiteralPath $gatePath)) { $problems += 'gate file not created by ENABLE' }
    else {
        $g = [System.IO.File]::ReadAllText($gatePath) | ConvertFrom-Json
        if ($g.enabled -ne $true) { $problems += 'gate file does not record enabled=true' }
    }
    # With the gate enabled the status action now CONNECTS (read-only).
    $log = Join-Path $fixtureRoot 'sr18-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr18-remote') $log
    $r2 = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    if ($r2.Output -notmatch 'enabled') { $problems += 'status action did not see the enabled gate' }
    if (-not (Test-Path -LiteralPath $log)) { $problems += 'enabled gate did not permit the read-only inspection' }
    $r3 = Invoke-ManagerActionWithStub 'enable-server-integration' $f.Ws $f.Fx @() @('DISABLE')
    if ($r3.Output -notmatch 'Server integration DISABLED') { $problems += 'DISABLE did not report success' }
    if (Test-Path -LiteralPath $gatePath) { $problems += 'gate file not removed by DISABLE' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'gate ENABLE/DISABLE round-trip works; disable restores the default' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF23 enabled gate: a correlated server PASS advances server-validation and the workflow pauses at the next external stage' {
    # STEP 69B.2 section 10: with the integration gate EXPLICITLY enabled and a
    # fully correlated PASS result in the protected store, the server-validation
    # stage advances on positive evidence only. The rehearsal stages still have no
    # evidence, so the workflow must pause at 'rehearsal-request' (exit 3) - the
    # gate never advances a stage without its own correlated result.
    $ev = New-EvidenceWorkflowFixture 'wf23'
    $log = Join-Path $fixtureRoot 'wf23-sftp.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'wf23-remote') $log
    Set-ServerIntegrationGateFixture $ev.Ws $true
    # Correlation identity via the journal compatibility fallback + a correlated
    # PASS result for operation 'validate'. STEP 69B.2.1: the hardened external
    # gate correlates against the CURRENT pending version, the CURRENT candidate
    # hashes and the COMPLETE earned mandatory check set, so the fixture identity
    # carries the real candidate hashes and the result carries the full earned set.
    Write-TextNoBom -Path (Join-Path $ev.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT' -Operation 'validate' -ExeSha256 $ev.ExeSha -ManifestSha256 $ev.ManifestSha -SignatureSha256 $ev.SignatureSha)
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'PASS' -Operation 'validate' -ManifestSha256 $ev.ManifestSha -SignatureSha256 $ev.SignatureSha -ExeSha256 $ev.ExeSha -Checks (New-ServerEarnedChecks -Operation 'validate' -IncludeZip $false))
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha; includeZip = 'false' }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs + @('-SftpPath', $stub.StubPath))
    $problems = @()
    if ($r.Exit -ne 3) { $problems += ("exit {0}; expected 3 (the rehearsal stages still have no evidence)" -f $r.Exit) }
    if ($r.Output -notmatch 'Authoritative server evidence') { $problems += 'no authoritative-evidence notice for server-validation' }
    if ($r.Output -notmatch "Workflow PAUSED at stage 'rehearsal-request'") { $problems += 'workflow did not pause at rehearsal-request' }
    if ($r.Output -match "Workflow PAUSED at stage 'server-validation'") { $problems += 'server-validation paused despite the correlated PASS evidence' }
    $hist = @(Read-HistoryLines $ev.Ws)
    $svVerified = @($hist | Where-Object { $_.operation -eq 'guided-workflow-stage' -and $_.result -eq 'Verified' -and [string]$_.detail -match 'server-validation' })
    if ($svVerified.Count -ne 1) { $problems += ("{0} Verified history line(s) for server-validation; expected 1" -f $svVerified.Count) }
    if (@($hist | Where-Object { $_.operation -eq 'guided-workflow-stage' -and $_.result -eq 'Verified' -and [string]$_.detail -match 'rehearsal' }).Count -ne 0) { $problems += 'a rehearsal stage was recorded as Verified without evidence' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 15) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if (@($got | Where-Object { $_ -eq 'rehearsal-request' }).Count -ne 0) { $problems += 'rehearsal-request was recorded as completed' }
    if (-not (Test-Path -LiteralPath $log)) { $problems += 'the sftp stub was never contacted although the gate was enabled' }
    else {
        $bad = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -notmatch '^(ls -l|get) ' })
        if ($bad.Count -gt 0) { $problems += ("non-read-only stub traffic: {0}" -f ($bad -join ' | ')) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'enabled gate + correlated PASS advanced server-validation only; workflow paused at rehearsal-request (exit 3); retrieval read-only' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'WF24 enabled gate without correlated evidence still pauses (absence is never success)' {
    # STEP 69B.2 section 10: even with the gate ENABLED, a missing / uncorrelated
    # protected result must NOT advance the external stage. The workflow pauses at
    # server-validation exactly as with the gate disabled - enablement alone is
    # never success.
    $ev = New-EvidenceWorkflowFixture 'wf24'
    $log = Join-Path $fixtureRoot 'wf24-sftp.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'wf24-remote') $log
    Set-ServerIntegrationGateFixture $ev.Ws $true
    # Journal identity present, but the protected store holds only a FOREIGN
    # requestId result and a malformed child - neither may establish anything.
    Write-TextNoBom -Path (Join-Path $ev.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT' -Operation 'validate')
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results 'result-fedcba9876543210fedcba9876543210.json') -Text (New-ServerResultDoc -RequestId 'fedcba9876543210fedcba9876543210' -State 'PASS' -Operation 'validate')
    Write-TextNoBom -Path (Join-Path $results 'result-not-a-valid-name.json') -Text '{ not valid json'
    $fields = @{ baselineVersion = '1.2.0'; sourceCommit = $ev.Head; exeSha256 = $ev.ExeSha; manifestSha256 = $ev.ManifestSha; signatureSha256 = $ev.SignatureSha; zipSha256 = $ev.ZipSha; signingReceiptSha256 = $ev.ReceiptSha; includeZip = 'false' }
    Seed-WorkflowState $ev.Ws (Get-StagePrefix 14) $fields
    $r = Invoke-Tool 'Manage-Release.ps1' (@('-Action', 'guided') + $ev.Args + $ev.SeamArgs + @('-SftpPath', $stub.StubPath))
    $problems = @()
    if ($r.Exit -ne 3) { $problems += ("exit {0}; expected 3 (halted-pending-external-confirmation)" -f $r.Exit) }
    if ($r.Output -notmatch "Workflow PAUSED at stage 'server-validation'") { $problems += 'workflow did not pause at server-validation' }
    if ($r.Output -match 'Authoritative server evidence') { $problems += 'evidence was established without a correlated result' }
    $hist = @(Read-HistoryLines $ev.Ws)
    if (@($hist | Where-Object { $_.operation -eq 'guided-workflow-stage' -and $_.result -eq 'Verified' }).Count -ne 0) { $problems += 'an external stage was recorded as Verified without evidence' }
    $got = @(Read-WorkflowStateCompleted $ev.Ws)
    if (($got -join ',') -ne ((Get-StagePrefix 14) -join ',')) { $problems += ("state completedStages = '{0}'" -f ($got -join ',')) }
    if (@($got | Where-Object { $_ -in @('server-validation', 'rehearsal-request', 'rehearsal-confirm') }).Count -ne 0) { $problems += 'an external stage was recorded as completed' }
    if (-not (Test-Path -LiteralPath $log)) { $problems += 'the sftp stub was never contacted although the gate was enabled' }
    else {
        $bad = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -notmatch '^(ls -l|get) ' })
        if ($bad.Count -gt 0) { $problems += ("non-read-only stub traffic: {0}" -f ($bad -join ' | ')) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'enabled gate alone never establishes success; workflow paused at server-validation (exit 3); retrieval read-only' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- interrupted staging recovery tests (STEP 69B.1 journal) ----------------------------------------

Invoke-Test 'JR1 reconcile with no journal reports nothing to reconcile and connects nowhere' {
    $f = Get-ManagerFixtureArgs 'jr1'
    $log = Join-Path $fixtureRoot 'jr1-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'jr1-remote') $log
    $r = Invoke-ManagerActionWithStub 'reconcile' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'nothing to reconcile') { $problems += 'missing the nothing-to-reconcile notice' }
    if (Test-Path -LiteralPath (Join-Path $f.Ws 'staging-operation.json')) { $problems += 'a journal appeared from nowhere' }
    if (Test-Path -LiteralPath $log) { $problems += 'reconcile connected remotely with no journal' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'no journal: nothing to reconcile; zero remote traffic' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR2 reconcile leaves a COMPLETED journal untouched' {
    $f = Get-ManagerFixtureArgs 'jr2'
    $log = Join-Path $fixtureRoot 'jr2-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'jr2-remote') $log
    $journalPath = Join-Path $f.Ws 'staging-operation.json'
    Write-TextNoBom -Path $journalPath -Text (New-ServerJournalDoc -State 'COMPLETED')
    $before = [System.IO.File]::ReadAllText($journalPath)
    $r = Invoke-ManagerActionWithStub 'reconcile' $f.Ws $f.Fx
    $problems = @()
    # STEP 69B.1.3 section 4: a COMPLETED journal is a LOCAL transfer record only;
    # reconciliation must exit 3 (unresolved external evidence), never 0.
    if ($r.Exit -ne 3) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'Nothing to reconcile') { $problems += 'missing the COMPLETED notice' }
    $after = [System.IO.File]::ReadAllText($journalPath)
    if ($after -ne $before) { $problems += 'the COMPLETED journal was modified' }
    if (Test-Path -LiteralPath $log) { $problems += 'reconcile connected remotely for a COMPLETED journal' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'COMPLETED journal preserved verbatim; no remote traffic; exit 3 (local completion is never server success)' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR3 reconcile quarantines an unresolved journal only after RECONCILE confirmation' {
    $f = Get-ManagerFixtureArgs 'jr3'
    $log = Join-Path $fixtureRoot 'jr3-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'jr3-remote') $log
    $journalPath = Join-Path $f.Ws 'staging-operation.json'
    Write-TextNoBom -Path $journalPath -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    # Simulate a workstation crash after a successful transfer: the remote staging
    # directory holds the finals + trigger from the interrupted operation.
    $staged = Join-Path $env:STUB_SFTP_ROOT 'staging\disk-analyzer'
    New-Item -ItemType Directory -Path $staged -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $staged 'VALIDATE') -Text ('{0}  1.2.0' -f ('b' * 64))
    $r = Invoke-ManagerActionWithStub 'reconcile' $f.Ws $f.Fx @() @('RECONCILE')
    $problems = @()
    # STEP 69B.1.3 section 4: quarantining an unresolved journal does NOT establish
    # server success - the exit code must reflect the unresolved evidence (3).
    if ($r.Exit -ne 3) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'INFORMATION ONLY') { $problems += 'remote observations not marked as information-only' }
    if (Test-Path -LiteralPath $journalPath) { $problems += 'the unresolved journal was not moved aside' }
    $quarantined = @(Get-ChildItem -LiteralPath $f.Ws -Filter 'staging-operation.reconciled-*.json' -File)
    if ($quarantined.Count -ne 1) { $problems += ("expected 1 quarantined journal; saw {0}" -f $quarantined.Count) }
    $history = Join-Path $f.Ws 'staging-operations.jsonl'
    $reconciled = 0
    if (Test-Path -LiteralPath $history) {
        $reconciled = @([System.IO.File]::ReadAllLines($history) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.state -eq 'RECONCILED' }).Count
    }
    if ($reconciled -ne 1) { $problems += ("expected 1 RECONCILED history record; saw {0}" -f $reconciled) }
    if (Test-Path -LiteralPath $log) {
        $bad = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -notmatch '^ls -l ' })
        if ($bad.Count -gt 0) { $problems += ("reconcile performed non-read-only remote traffic: {0}" -f ($bad -join ' | ')) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'journal quarantined (moved, never deleted); RECONCILED recorded; inspection read-only' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR4 reconcile refuses a wrong confirmation and leaves the journal in place' {
    $f = Get-ManagerFixtureArgs 'jr4'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'jr4-remote') ''
    $journalPath = Join-Path $f.Ws 'staging-operation.json'
    Write-TextNoBom -Path $journalPath -Text (New-ServerJournalDoc -State 'TRIGGER_CREATED')
    $before = [System.IO.File]::ReadAllText($journalPath)
    $r = Invoke-ManagerActionWithStub 'reconcile' $f.Ws $f.Fx @() @('WRONG')
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'a wrong confirmation did not fail' }
    if ($r.Output -notmatch 'Confirmation text did not match') { $problems += 'missing the confirmation-refusal notice' }
    if (-not (Test-Path -LiteralPath $journalPath)) { $problems += 'the journal was moved despite the refused confirmation' }
    if ((Test-Path -LiteralPath $journalPath) -and ([System.IO.File]::ReadAllText($journalPath) -ne $before)) { $problems += 'the journal content changed' }
    if (@(Get-ChildItem -LiteralPath $f.Ws -Filter 'staging-operation.*.json' -File).Count -gt 0) { $problems += 'a quarantine file appeared despite the refusal' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'refused confirmation changed nothing' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR5 a MALFORMED journal is quarantined as corrupt after confirmation' {
    $f = Get-ManagerFixtureArgs 'jr5'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'jr5-remote') ''
    $journalPath = Join-Path $f.Ws 'staging-operation.json'
    [System.IO.File]::WriteAllText($journalPath, '{{{ not json', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-ManagerActionWithStub 'reconcile' $f.Ws $f.Fx @() @('RECONCILE')
    $problems = @()
    # STEP 69B.1.3 section 4: quarantining a corrupt journal leaves the external
    # outcome unresolved - exit 3, never 0.
    if ($r.Exit -ne 3) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'MALFORMED') { $problems += 'the malformed journal was not flagged' }
    if (Test-Path -LiteralPath $journalPath) { $problems += 'the malformed journal was not moved aside' }
    if (@(Get-ChildItem -LiteralPath $f.Ws -Filter 'staging-operation.corrupt-*.json' -File).Count -ne 1) { $problems += 'no .corrupt quarantine file' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'malformed journal quarantined as corrupt; staging unblocked' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR6 an unresolved journal BLOCKS staging before any remote operation' {
    $ctx = New-StagingTestContext 'jr6'
    $log = Join-Path $fixtureRoot 'jr6-sftp.log'
    Set-StubEnv 'normal' $ctx.Remote $log
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    # The interrupted operation left externally visible effects remotely.
    New-Item -ItemType Directory -Path (Get-StubStagedDir) -Force | Out-Null
    Write-TextNoBom -Path (Join-Path (Get-StubStagedDir) 'VALIDATE') -Text ('{0}  1.2.0' -f ('b' * 64))
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'staging proceeded despite an unresolved journal' }
    if ($r.Output -notmatch 'UNRESOLVED staging operation') { $problems += 'missing the unresolved-journal refusal' }
    if ($r.Output -notmatch 'reconcile') { $problems += 'the refusal does not point at reconciliation' }
    if (Test-Path -LiteralPath $log) { $problems += 'staging contacted the server before clearing the journal gate' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'unresolved journal blocks staging with zero remote traffic' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR7 an INTENT journal clears only on positive proof that nothing external happened' {
    $ctx = New-StagingTestContext 'jr7'
    Set-StubEnv 'normal' $ctx.Remote ''
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'INTENT')
    # The crashed run recorded INTENT but the remote staging directory is genuinely empty.
    New-Item -ItemType Directory -Path (Get-StubStagedDir) -Force | Out-Null
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'positively shows no externally visible effect') { $problems += 'missing the positive-proof notice' }
    $files = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File | ForEach-Object { $_.Name })
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', 'VALIDATE')) {
        if ($files -notcontains $n) { $problems += "remote staging dir is missing: $n" }
    }
    $j = $null
    if (Test-Path -LiteralPath (Join-Path $ctx.Ws 'staging-operation.json')) {
        $j = [System.IO.File]::ReadAllText((Join-Path $ctx.Ws 'staging-operation.json')) | ConvertFrom-Json
    }
    if ($null -eq $j) { $problems += 'no journal after the recovered run' }
    else {
        if ([string]$j.state -ne 'COMPLETED') { $problems += ("journal state {0}" -f $j.state) }
        if ([string]$j.requestId -eq $script:SRTestId) { $problems += 'the interrupted requestId was reused' }
        if ([string]$j.requestId -notmatch '^[0-9a-f]{32}$') { $problems += 'new requestId is not 32-hex' }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'INTENT cleared on positive proof; fresh requestId; staging completed' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR8 an INTENT journal is NOT cleared when the remote shows an external effect' {
    $ctx = New-StagingTestContext 'jr8'
    $log = Join-Path $fixtureRoot 'jr8-sftp.log'
    Set-StubEnv 'normal' $ctx.Remote $log
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'INTENT')
    # The crashed run DID create the trigger remotely: staging must refuse.
    New-Item -ItemType Directory -Path (Get-StubStagedDir) -Force | Out-Null
    Write-TextNoBom -Path (Join-Path (Get-StubStagedDir) 'VALIDATE') -Text ('{0}  1.2.0' -f ('b' * 64))
    $r = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $problems = @()
    if ($r.Exit -eq 0) { $problems += 'staging proceeded despite a remote trigger' }
    if ($r.Output -notmatch 'cannot be cleared automatically') { $problems += 'missing the refusal notice' }
    if (Test-Path -LiteralPath $log) {
        $bad = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -notmatch '^ls -l ' })
        if ($bad.Count -gt 0) { $problems += ("non-read-only remote traffic: {0}" -f ($bad -join ' | ')) }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'INTENT blocked by positive remote evidence; inspection read-only' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR9 a forged COMPLETED journal never establishes external success' {
    $f = Get-ManagerFixtureArgs 'jr9'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'jr9-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    # Local state is forgeable; it must never become server-side success. The store is
    # empty, so the only honest answer is PENDING/UNKNOWN.
    Write-TextNoBom -Path (Join-Path $f.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'COMPLETED')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("exit {0}" -f $r.Exit) }
    if ($r.Output -match 'EXACT requested identity') { $problems += 'a local journal established server success' }
    if ($r.Output -notmatch 'PENDING') { $problems += 'no PENDING row for the absent result' }
    if ($r.Output -notmatch 'never success') { $problems += 'missing the PENDING-is-never-success notice' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'forged local COMPLETED state cannot fabricate a server outcome' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR10 the full recovery chain: blocked staging -> reconcile -> resumed staging, no duplicates' {
    $ctx = New-StagingTestContext 'jr10'
    Set-StubEnv 'normal' $ctx.Remote ''
    # 1. A normal successful staging run.
    $r1 = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $problems = @()
    if ($r1.Exit -ne 0) { return @{ Status = 'FAIL'; Detail = ("baseline staging failed: exit {0}" -f $r1.Exit) } }
    # 2. Simulate the Step 69A.2 crash: the local completion record is replaced by an
    #    unresolved journal while the remote keeps the externally visible effects.
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $r2 = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    if ($r2.Exit -eq 0) { $problems += 'staging proceeded despite the unresolved journal' }
    # 3. Human reconciliation quarantines the journal.
    $r3 = Invoke-ManagerActionWithStub 'reconcile' $ctx.Ws $ctx.Fx @() @('RECONCILE')
    # STEP 69B.1.3 section 4: reconciliation of an unresolved journal exits 3
    # (external evidence unresolved), not 0.
    if ($r3.Exit -ne 3) { $problems += ("reconcile exit {0}" -f $r3.Exit) }
    if (@(Get-ChildItem -LiteralPath $ctx.Ws -Filter 'staging-operation.reconciled-*.json' -File).Count -ne 1) { $problems += 'no quarantined journal after reconciliation' }
    # 4. Resumed staging proceeds and must not duplicate anything remotely.
    $r4 = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    if ($r4.Exit -ne 0) { $problems += ("resumed staging exit {0}" -f $r4.Exit) }
    $files = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File | ForEach-Object { $_.Name })
    $validateCount = @($files | Where-Object { $_ -eq 'VALIDATE' }).Count
    $uploadTemps = @($files | Where-Object { $_ -like '*.upload-*' })
    if ($validateCount -ne 1) { $problems += ("expected exactly 1 VALIDATE trigger; saw {0}" -f $validateCount) }
    if ($uploadTemps.Count -gt 0) { $problems += ("leftover upload temps: {0}" -f ($uploadTemps -join ',')) }
    foreach ($n in @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig')) {
        if ($files -notcontains $n) { $problems += "remote staging dir is missing: $n" }
    }
    $history = Join-Path $ctx.Ws 'staging-operations.jsonl'
    $reconciled = 0
    if (Test-Path -LiteralPath $history) {
        $reconciled = @([System.IO.File]::ReadAllLines($history) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.state -eq 'RECONCILED' }).Count
    }
    if ($reconciled -ne 1) { $problems += ("expected 1 RECONCILED record; saw {0}" -f $reconciled) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'blocked -> reconciled -> resumed; exactly one trigger; no duplicate artifacts' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- STEP 69B.1.1 behavioral regression tests -----------------------------------------------------------------
# JR11-JR15: evidence-based interrupted-staging reconciliation (Manage-Release.ps1).
# MG9: manager -IncludeZip propagation to the rehearsal child.
# SR19-SR20: independent rehearsal request correlation and ZIP identity propagation.
# Every test below asserts the CORRECTED behaviour; none replaces or weakens an existing test.

Invoke-Test 'JR11 evidence-based reconciliation establishes Validated ONLY from authoritative correlated evidence' {
    $ctx = New-StagingTestContext 'jr11'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    # 1. One real staging run with the gate enabled: finals + correlated request + trigger.
    $r1 = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $problems = @()
    if ($r1.Exit -ne 0) { return @{ Status = 'FAIL'; Detail = ("baseline staging failed: exit {0}" -f $r1.Exit) } }
    # 2. Simulate the interruption: the local completion record was lost, leaving an
    #    unresolved journal that carries the REAL correlation identity of the staged
    #    candidate, and the protected store holds the authoritative correlated PASS.
    $exeSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe')
    $manifestSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json')
    $sigSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json.sig')
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT' -ExeSha256 $exeSha -ManifestSha256 $manifestSha -SignatureSha256 $sigSha)
    New-Item -ItemType Directory -Path (Get-StubResultsDir) -Force | Out-Null
    Write-TextNoBom -Path (Join-Path (Get-StubResultsDir) ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'PASS' -ExeSha256 $exeSha -ManifestSha256 $manifestSha -SignatureSha256 $sigSha)
    # 3. Reconcile: read-only remote traffic only; the outcome is established from
    #    authoritative evidence, never from filenames.
    $log = Join-Path $fixtureRoot 'jr11-sftp.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    Set-StubEnv 'normal' $ctx.Remote $log
    $r2 = Invoke-ManagerActionWithStub 'reconcile' $ctx.Ws $ctx.Fx @() @('RECONCILE')
    if ($r2.Exit -ne 0) { $problems += ("reconcile exit {0}" -f $r2.Exit) }
    if ($r2.Output -notmatch 'integration gate=enabled') { $problems += 'the evidence line does not show the enabled gate' }
    if ($r2.Output -notmatch 'journal identity complete=yes') { $problems += 'the evidence line does not show a complete identity' }
    if ($r2.Output -notmatch 'overall=Validated') { $problems += 'the outcome was not established as Validated' }
    if ($r2.Output -notmatch 'server state=PASS') { $problems += 'missing the authoritative PASS note' }
    if ($r2.Output -notmatch 'SHA-256 matches the journal identity') { $problems += 'the staged finals were not hash-verified' }
    if ($r2.Output -notmatch 'NEVER recorded as Verified') { $problems += 'missing the never-Verified notice' }
    if (@(Get-ChildItem -LiteralPath $ctx.Ws -Filter 'staging-operation.reconciled-*.json' -File).Count -ne 1) { $problems += 'no quarantined journal after reconciliation' }
    if (Test-Path -LiteralPath (Join-Path $ctx.Ws 'staging-operation.json')) { $problems += 'the active journal was not moved aside' }
    $history = Join-Path $ctx.Ws 'staging-operations.jsonl'
    $rec = @()
    if (Test-Path -LiteralPath $history) {
        $rec = @([System.IO.File]::ReadAllLines($history) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.state -eq 'RECONCILED' })
    }
    if ($rec.Count -ne 1) { $problems += ("expected 1 RECONCILED record; saw {0}" -f $rec.Count) }
    elseif ([string]$rec[0].evidence -ne 'Validated') { $problems += ("RECONCILED evidence is '{0}'" -f [string]$rec[0].evidence) }
    $relHist = Join-Path $ctx.Ws 'release-history.jsonl'
    $rows = @()
    if (Test-Path -LiteralPath $relHist) {
        $rows = @([System.IO.File]::ReadAllLines($relHist) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.operation -eq 'reconcile' })
    }
    if ($rows.Count -lt 1) { $problems += 'no reconcile row in the release history' }
    if (@($rows | Where-Object { $_.result -eq 'Verified' }).Count -gt 0) { $problems += 'the release history recorded the reconciliation as Verified' }
    # 4. Reconciliation must be read-only remotely: only listing and download-back.
    if (Test-Path -LiteralPath $log) {
        $bad = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -notmatch '^(ls -l |get )' })
        if ($bad.Count -gt 0) { $problems += ("non-read-only remote traffic during reconciliation: {0}" -f ($bad -join ' | ')) }
    } else { $problems += 'the sftp stub log was not written' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'correlated PASS + hash-verified finals -> Validated; journal quarantined; history never Verified' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR12 a remote hash mismatch keeps the reconciled outcome UNKNOWN despite an authoritative PASS' {
    $ctx = New-StagingTestContext 'jr12'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    # Synthetic journal identity + a correlated PASS result that MATCH each other, but
    # the remotely staged finals carry DIFFERENT bytes. Hash evidence must refuse to
    # upgrade the outcome: a PASS result alone is never enough while finals mismatch.
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    $staged = Get-StubStagedDir
    New-Item -ItemType Directory -Path $staged -Force | Out-Null
    $bad = [System.Text.Encoding]::ASCII.GetBytes('DIFFERENT REMOTE CONTENT - hash mismatch')
    [System.IO.File]::WriteAllBytes((Join-Path $staged 'ABDiskAnalyzer-1.2.0.exe'), $bad)
    [System.IO.File]::WriteAllBytes((Join-Path $staged 'latest.json'), $bad)
    [System.IO.File]::WriteAllBytes((Join-Path $staged 'latest.json.sig'), $bad)
    New-Item -ItemType Directory -Path (Get-StubResultsDir) -Force | Out-Null
    Write-TextNoBom -Path (Join-Path (Get-StubResultsDir) ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'PASS')
    $r = Invoke-ManagerActionWithStub 'reconcile' $ctx.Ws $ctx.Fx @() @('RECONCILE')
    $problems = @()
    # STEP 69B.1.3 section 4: an explicit SHA-256 mismatch against the journal
    # identity is a CONFIRMED integrity failure - exit 1, not 0.
    if ($r.Exit -ne 1) { $problems += ("reconcile exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'SHA-256 MISMATCH') { $problems += 'missing the hash-mismatch note' }
    if ($r.Output -match 'overall=Validated') { $problems += 'a PASS result alone upgraded the outcome despite the mismatch' }
    if ($r.Output -notmatch 'overall=Unknown') { $problems += 'the outcome was not recorded as Unknown' }
    $history = Join-Path $ctx.Ws 'staging-operations.jsonl'
    $rec = @()
    if (Test-Path -LiteralPath $history) {
        $rec = @([System.IO.File]::ReadAllLines($history) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.state -eq 'RECONCILED' })
    }
    if ($rec.Count -ne 1) { $problems += ("expected 1 RECONCILED record; saw {0}" -f $rec.Count) }
    elseif ([string]$rec[0].evidence -ne 'Unknown') { $problems += ("RECONCILED evidence is '{0}'" -f [string]$rec[0].evidence) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'hash mismatch forces UNKNOWN even with a correlated PASS result' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR13 absence of an authoritative result is never failure and never success (UNKNOWN)' {
    $ctx = New-StagingTestContext 'jr13'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    # Synthetic journal with a complete identity; the store holds only a result for a
    # DIFFERENT requestId, and no finals are staged remotely. Absence must stay UNKNOWN.
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    New-Item -ItemType Directory -Path (Get-StubResultsDir) -Force | Out-Null
    $foreign = 'ffffffffffffffffffffffffffffffff'
    Write-TextNoBom -Path (Join-Path (Get-StubResultsDir) ('result-' + $foreign + '.json')) -Text (New-ServerResultDoc -RequestId $foreign -State 'PASS')
    $r = Invoke-ManagerActionWithStub 'reconcile' $ctx.Ws $ctx.Fx @() @('RECONCILE')
    $problems = @()
    # STEP 69B.1.3 section 4: absence of an authoritative result is unresolved - exit 3.
    if ($r.Exit -ne 3) { $problems += ("reconcile exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'absence is never failure and never success') { $problems += 'missing the absence notice' }
    if ($r.Output -notmatch 'overall=Unknown') { $problems += 'the outcome was not recorded as Unknown' }
    # The store holds a PASS result for a DIFFERENT requestId. It must never be
    # treated as the journal's authoritative result: the match-confirmation phrase
    # ("matches the journal identity exactly") must NOT appear. (The finals notes may
    # legitimately read "MISSING remotely" because nothing is staged in this test -
    # that is the empty-remote case, not a foreign-result leak.)
    if ($r.Output -match 'matches the journal identity exactly') { $problems += 'a foreign store result was treated as the journal result' }
    $history = Join-Path $ctx.Ws 'staging-operations.jsonl'
    $rec = @()
    if (Test-Path -LiteralPath $history) {
        $rec = @([System.IO.File]::ReadAllLines($history) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.state -eq 'RECONCILED' })
    }
    if ($rec.Count -ne 1) { $problems += ("expected 1 RECONCILED record; saw {0}" -f $rec.Count) }
    elseif ([string]$rec[0].evidence -ne 'Unknown') { $problems += ("RECONCILED evidence is '{0}'" -f [string]$rec[0].evidence) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'a foreign requestId never authorizes the journal identity; absence stays UNKNOWN' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR14 a malformed authoritative result is never trusted (UNKNOWN)' {
    $ctx = New-StagingTestContext 'jr14'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    New-Item -ItemType Directory -Path (Get-StubResultsDir) -Force | Out-Null
    # The store child has the exact trusted NAME but untrusted CONTENT. A malformed
    # document must never become authoritative evidence.
    Write-TextNoBom -Path (Join-Path (Get-StubResultsDir) ('result-' + $script:SRTestId + '.json')) -Text '{ not valid json'
    $r = Invoke-ManagerActionWithStub 'reconcile' $ctx.Ws $ctx.Fx @() @('RECONCILE')
    $problems = @()
    # STEP 69B.1.3 section 4: a malformed authoritative result leaves the outcome
    # unresolved - exit 3.
    if ($r.Exit -ne 3) { $problems += ("reconcile exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'malformed/untrusted') { $problems += 'missing the malformed-result note' }
    if ($r.Output -notmatch 'overall=Unknown') { $problems += 'the outcome was not recorded as Unknown' }
    if ($r.Output -match 'overall=Validated') { $problems += 'a malformed result was trusted' }
    $history = Join-Path $ctx.Ws 'staging-operations.jsonl'
    $rec = @()
    if (Test-Path -LiteralPath $history) {
        $rec = @([System.IO.File]::ReadAllLines($history) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.state -eq 'RECONCILED' })
    }
    if ($rec.Count -ne 1) { $problems += ("expected 1 RECONCILED record; saw {0}" -f $rec.Count) }
    elseif ([string]$rec[0].evidence -ne 'Unknown') { $problems += ("RECONCILED evidence is '{0}'" -f [string]$rec[0].evidence) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'malformed store content is refused as evidence; outcome stays UNKNOWN' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR15 operations never cross-authorize: a validate result cannot rehearse a rehearsal journal' {
    $ctx = New-StagingTestContext 'jr15'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    # The journal records a REHEARSAL operation; the store holds a correlated PASS for
    # the VALIDATE operation of the same identity. The rehearsal must NOT be satisfied
    # by the validation result: the outcome stays UNKNOWN.
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT' -Operation 'rehearsal')
    New-Item -ItemType Directory -Path (Get-StubResultsDir) -Force | Out-Null
    Write-TextNoBom -Path (Join-Path (Get-StubResultsDir) ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'PASS' -Operation 'validate')
    $r = Invoke-ManagerActionWithStub 'reconcile' $ctx.Ws $ctx.Fx @() @('RECONCILE')
    $problems = @()
    # STEP 69B.1.3 section 4: cross-operation refusal leaves the outcome unresolved - exit 3.
    if ($r.Exit -ne 3) { $problems += ("reconcile exit {0}" -f $r.Exit) }
    if ($r.Output -match 'overall=Rehearsed') { $problems += 'a validate result authorized a rehearsal journal' }
    if ($r.Output -notmatch 'overall=Unknown') { $problems += 'the outcome was not recorded as Unknown' }
    if ($r.Output -notmatch 'absence is never failure and never success') { $problems += 'missing the absence notice for the unmatched operation' }
    $history = Join-Path $ctx.Ws 'staging-operations.jsonl'
    $rec = @()
    if (Test-Path -LiteralPath $history) {
        $rec = @([System.IO.File]::ReadAllLines($history) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.state -eq 'RECONCILED' })
    }
    if ($rec.Count -ne 1) { $problems += ("expected 1 RECONCILED record; saw {0}" -f $rec.Count) }
    elseif ([string]$rec[0].evidence -ne 'Unknown') { $problems += ("RECONCILED evidence is '{0}'" -f [string]$rec[0].evidence) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'validate and rehearsal identities stay separate; cross-operation authorization refused' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR16 an authoritative correlated FAIL result exits 1 (authoritative failure, never success)' {
    $ctx = New-StagingTestContext 'jr16'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    Write-TextNoBom -Path (Join-Path $ctx.Ws 'staging-operation.json') -Text (New-ServerJournalDoc -State 'REQUEST_SENT')
    New-Item -ItemType Directory -Path (Get-StubResultsDir) -Force | Out-Null
    Write-TextNoBom -Path (Join-Path (Get-StubResultsDir) ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'FAIL')
    $log = Join-Path $fixtureRoot 'jr16-sftp.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    Set-StubEnv 'normal' $ctx.Remote $log
    $r = Invoke-ManagerActionWithStub 'reconcile' $ctx.Ws $ctx.Fx @() @('RECONCILE')
    $problems = @()
    # STEP 69B.1.3 section 4: an authoritative FAIL is a definitive external outcome -
    # exit 1, never 0 and never 3.
    if ($r.Exit -ne 1) { $problems += ("reconcile exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'overall=Failed') { $problems += 'the outcome was not recorded as Failed' }
    if ($r.Output -notmatch 'server state=FAIL') { $problems += 'missing the authoritative FAIL note' }
    if (@(Get-ChildItem -LiteralPath $ctx.Ws -Filter 'staging-operation.reconciled-*.json' -File).Count -ne 1) { $problems += 'no quarantined journal after reconciliation' }
    if (Test-Path -LiteralPath (Join-Path $ctx.Ws 'staging-operation.json')) { $problems += 'the active journal was not moved aside' }
    $history = Join-Path $ctx.Ws 'staging-operations.jsonl'
    $rec = @()
    if (Test-Path -LiteralPath $history) {
        $rec = @([System.IO.File]::ReadAllLines($history) | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.state -eq 'RECONCILED' })
    }
    if ($rec.Count -ne 1) { $problems += ("expected 1 RECONCILED record; saw {0}" -f $rec.Count) }
    elseif ([string]$rec[0].evidence -ne 'Failed') { $problems += ("RECONCILED evidence is '{0}'" -f [string]$rec[0].evidence) }
    if (Test-Path -LiteralPath $log) {
        $bad = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -notmatch '^(ls -l |get )' })
        if ($bad.Count -gt 0) { $problems += ("non-read-only remote traffic during reconciliation: {0}" -f ($bad -join ' | ')) }
    } else { $problems += 'the sftp stub log was not written' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'authoritative correlated FAIL -> exit 1; journal quarantined; history Failed; read-only remote traffic' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'JR17 a COMPLETED journal never exits 0 on local transfer alone even with a correlated PASS in the store' {
    $f = Get-ManagerFixtureArgs 'jr17'
    $log = Join-Path $fixtureRoot 'jr17-sftp.log'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'jr17-remote') $log
    Set-ServerIntegrationGateFixture $f.Ws $true
    $journalPath = Join-Path $f.Ws 'staging-operation.json'
    Write-TextNoBom -Path $journalPath -Text (New-ServerJournalDoc -State 'COMPLETED')
    $before = [System.IO.File]::ReadAllText($journalPath)
    New-Item -ItemType Directory -Path (Get-StubResultsDir) -Force | Out-Null
    Write-TextNoBom -Path (Join-Path (Get-StubResultsDir) ('result-' + $script:SRTestId + '.json')) -Text (New-ServerResultDoc -State 'PASS')
    $r = Invoke-ManagerActionWithStub 'reconcile' $f.Ws $f.Fx
    $problems = @()
    # STEP 69B.1.3 section 4: the COMPLETED branch never download-back hash-verifies the
    # staged finals, so it can only exit 1 or 3 - NEVER 0. A successful local transfer
    # alone cannot establish successful server verification.
    if ($r.Exit -eq 0) { $problems += 'a COMPLETED journal exited 0 on local transfer alone' }
    if ($r.Exit -ne 3) { $problems += ("reconcile exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'Nothing to reconcile') { $problems += 'missing the COMPLETED notice' }
    if ($r.Output -notmatch 'overall=Unknown') { $problems += 'the COMPLETED-branch evidence did not stay Unknown' }
    $after = [System.IO.File]::ReadAllText($journalPath)
    if ($after -ne $before) { $problems += 'the COMPLETED journal was modified' }
    if (Test-Path -LiteralPath $log) {
        # Read-only retrieval only (listing + download-back get); any upload/mutation
        # would be a violation. The absence of a 'put' is the core guarantee here.
        $bad = @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -notmatch '^(ls -l |get )' })
        if ($bad.Count -gt 0) { $problems += ("non-read-only remote traffic: {0}" -f ($bad -join ' | ')) }
        if (@([System.IO.File]::ReadAllLines($log) | Where-Object { $_ -match '^put ' }).Count -gt 0) { $problems += 'an upload was attempted' }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'COMPLETED journal exits 3 even with a correlated PASS; journal untouched; read-only remote traffic only' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'MG9 the manager preserves -IncludeZip for rehearsal and never forwards a ZIP the candidate lacks' {
    $f = Get-ManagerFixtureArgs 'mg9'
    $signing = New-DisposableSigningFixture 'mg9-keys'
    New-SignedCandidateFixture $f.Ws '1.2.0' $signing | Out-Null
    $log = Join-Path $fixtureRoot 'mg9-sftp.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'mg9-remote') $log
    $problems = @()
    # (a) With -IncludeZip the child must demand the ZIP final before ANY transfer.
    $ra = Invoke-ManagerActionWithStub 'request-rehearsal' $f.Ws $f.Fx @('-IncludeZip') @('DRYRUN')
    if ($ra.Exit -eq 0) { $problems += '(a) the rehearsal proceeded with -IncludeZip despite the missing ZIP' }
    if ($ra.Output -notmatch 'required candidate artifact missing') { $problems += '(a) missing the required-artifact refusal' }
    if ($ra.Output -notmatch 'ABDiskAnalyzer-1\.2\.0-win-x64\.zip') { $problems += '(a) the refusal does not name the ZIP artifact' }
    # (b) Without -IncludeZip the ZIP is NOT required: the child must get past the
    #     required-local check and fail at candidate signature verification (disposable-key
    #     candidate vs the committed production trust key) - proving the ZIP was not demanded.
    $rb = Invoke-ManagerActionWithStub 'request-rehearsal' $f.Ws $f.Fx @() @('DRYRUN')
    if ($rb.Exit -eq 0) { $problems += '(b) the rehearsal proceeded without signature verification failing' }
    if ($rb.Output -notmatch 'candidate signature failed verification; refusing to stage') { $problems += '(b) missing the signature-verification refusal' }
    if ($rb.Output -match 'required candidate artifact missing') { $problems += '(b) the ZIP was demanded although -IncludeZip was not given' }
    # Neither run may touch the remote: staging preflight precedes every SFTP operation.
    if ((Test-Path -LiteralPath $log) -and ((Get-Item -LiteralPath $log).Length -gt 0)) { $problems += 'the sftp stub was contacted' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'IncludeZip propagates manager->child; ZIP demanded only when requested; no remote traffic' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR19 rehearsal correlation: a rehearsal run creates its OWN correlated request, separate from validation' {
    $ctx = New-StagingTestContext 'sr19'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    $r1 = Invoke-Tool 'Stage-Release.ps1' $ctx.Common
    $r2 = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-Rehearse'))
    $problems = @()
    if ($r1.Exit -ne 0) { $problems += ("staging run exit {0}" -f $r1.Exit) }
    if ($r2.Exit -ne 0) { $problems += ("rehearsal run exit {0}" -f $r2.Exit) }
    $requestsDir = Join-Path (Get-StubStagedDir) 'requests'
    $reqFiles = @(Get-ChildItem -LiteralPath $requestsDir -Filter 'request-*.json' -File -ErrorAction SilentlyContinue)
    if ($reqFiles.Count -ne 2) { $problems += ("expected exactly 2 correlated requests; saw {0}" -f $reqFiles.Count) }
    $reqIds = @()
    $parsed = @{}
    foreach ($rf in $reqFiles) {
        if ($rf.Name -notmatch '^request-([0-9a-f]{32})\.json$') { $problems += ("untrusted request file name: {0}" -f $rf.Name); continue }
        $reqIds += $Matches[1]
        try { $parsed[$Matches[1]] = [System.IO.File]::ReadAllText($rf.FullName) | ConvertFrom-Json }
        catch { $problems += ("request {0} is not valid JSON" -f $rf.Name) }
    }
    if (($reqIds | Select-Object -Unique).Count -ne $reqIds.Count) { $problems += 'the two runs reused the same requestId' }
    # Both requests must carry the exact identity of the staged candidate.
    $exeSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe')
    $manifestSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json')
    $sigSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json.sig')
    foreach ($rid in $reqIds) {
        $doc = $parsed[$rid]
        if ($null -eq $doc) { continue }
        if ([string]$doc.requestId -ne $rid) { $problems += ("request {0} carries requestId {1}" -f $rid, $doc.requestId) }
        if ([string]$doc.version -ne '1.2.0') { $problems += ("request {0} version {1}" -f $rid, $doc.version) }
        if ([string]$doc.exeSha256 -cne $exeSha) { $problems += ("request {0} exe hash does not match the candidate" -f $rid) }
        if ([string]$doc.manifestSha256 -cne $manifestSha) { $problems += ("request {0} manifest hash does not match the candidate" -f $rid) }
        if ([string]$doc.signatureSha256 -cne $sigSha) { $problems += ("request {0} signature hash does not match the candidate" -f $rid) }
        if ($doc.includeZip) { $problems += ("request {0} must not include a ZIP" -f $rid) }
        if ($null -ne $doc.zipSha256) { $problems += ("request {0} must not carry a zipSha256" -f $rid) }
    }
    $validateReq = @($parsed.Values | Where-Object { [string]$_.operation -eq 'validate' })
    $rehearsalReq = @($parsed.Values | Where-Object { [string]$_.operation -eq 'rehearsal' })
    if ($validateReq.Count -ne 1) { $problems += ("expected exactly 1 validate request; saw {0}" -f $validateReq.Count) }
    if ($rehearsalReq.Count -ne 1) { $problems += ("expected exactly 1 rehearsal request; saw {0}" -f $rehearsalReq.Count) }
    # Triggers: VALIDATE from the staging run and DEPLOY-DRYRUN from the rehearsal run;
    # a DEPLOY trigger must NEVER exist.
    $files = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File | ForEach-Object { $_.Name })
    foreach ($n in @('VALIDATE', 'DEPLOY-DRYRUN')) { if ($files -notcontains $n) { $problems += "remote staging dir is missing trigger: $n" } }
    if ($files -contains 'DEPLOY') { $problems += 'DEPLOY trigger exists (must never happen)' }
    # The active journal reflects the rehearsal run (its own requestId).
    $j = $null
    if (Test-Path -LiteralPath (Join-Path $ctx.Ws 'staging-operation.json')) {
        $j = [System.IO.File]::ReadAllText((Join-Path $ctx.Ws 'staging-operation.json')) | ConvertFrom-Json
    }
    if ($null -eq $j) { $problems += 'no journal after the rehearsal run' }
    else {
        if ([string]$j.state -ne 'COMPLETED') { $problems += ("journal state {0}" -f $j.state) }
        if ([string]$j.operation -ne 'rehearsal') { $problems += ("journal operation {0}" -f $j.operation) }
        if ($reqIds -notcontains [string]$j.requestId) { $problems += 'the journal requestId does not match either correlated request' }
    }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'validate + rehearsal requests correlated independently; distinct requestIds; identical candidate identity' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR20 -IncludeZip propagates end-to-end: both correlated requests carry the ZIP identity' {
    $ctx = New-StagingTestContext 'sr20'
    Set-StubEnv 'normal' $ctx.Remote ''
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    $exePath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe'
    $zipPath = Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0-win-x64.zip'
    New-TestZip -Path $zipPath -Entries @([pscustomobject]@{ Name = 'ABDiskAnalyzer.exe'; Bytes = [System.IO.File]::ReadAllBytes($exePath) })
    $r1 = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-IncludeZip'))
    $r2 = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-IncludeZip', '-Rehearse'))
    $problems = @()
    if ($r1.Exit -ne 0) { $problems += ("staging run exit {0}" -f $r1.Exit) }
    if ($r2.Exit -ne 0) { $problems += ("rehearsal run exit {0}" -f $r2.Exit) }
    $requestsDir = Join-Path (Get-StubStagedDir) 'requests'
    $reqFiles = @(Get-ChildItem -LiteralPath $requestsDir -Filter 'request-*.json' -File -ErrorAction SilentlyContinue)
    if ($reqFiles.Count -ne 2) { $problems += ("expected exactly 2 correlated requests; saw {0}" -f $reqFiles.Count) }
    $zipSha = Get-Sha256Hex $zipPath
    $reqIds = @()
    $parsed = @{}
    foreach ($rf in $reqFiles) {
        if ($rf.Name -notmatch '^request-([0-9a-f]{32})\.json$') { $problems += ("untrusted request file name: {0}" -f $rf.Name); continue }
        $reqIds += $Matches[1]
        try { $parsed[$Matches[1]] = [System.IO.File]::ReadAllText($rf.FullName) | ConvertFrom-Json }
        catch { $problems += ("request {0} is not valid JSON" -f $rf.Name) }
    }
    if (($reqIds | Select-Object -Unique).Count -ne $reqIds.Count) { $problems += 'the two runs reused the same requestId' }
    foreach ($rid in $reqIds) {
        $doc = $parsed[$rid]
        if ($null -eq $doc) { continue }
        if (-not $doc.includeZip) { $problems += ("request {0} must carry includeZip=true" -f $rid) }
        if ([string]$doc.zipSha256 -cne $zipSha) { $problems += ("request {0} zipSha256 does not match the staged ZIP" -f $rid) }
    }
    $validateReq = @($parsed.Values | Where-Object { [string]$_.operation -eq 'validate' })
    $rehearsalReq = @($parsed.Values | Where-Object { [string]$_.operation -eq 'rehearsal' })
    if ($validateReq.Count -ne 1) { $problems += ("expected exactly 1 validate request; saw {0}" -f $validateReq.Count) }
    if ($rehearsalReq.Count -ne 1) { $problems += ("expected exactly 1 rehearsal request; saw {0}" -f $rehearsalReq.Count) }
    # Remote finals include the ZIP; triggers VALIDATE + DEPLOY-DRYRUN; no DEPLOY.
    $files = @(Get-ChildItem -LiteralPath (Get-StubStagedDir) -File | ForEach-Object { $_.Name })
    if ($files -notcontains 'ABDiskAnalyzer-1.2.0-win-x64.zip') { $problems += 'the ZIP was not staged remotely' }
    foreach ($n in @('VALIDATE', 'DEPLOY-DRYRUN')) { if ($files -notcontains $n) { $problems += "remote staging dir is missing trigger: $n" } }
    if ($files -contains 'DEPLOY') { $problems += 'DEPLOY trigger exists (must never happen)' }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'both correlated requests carry the ZIP identity; IncludeZip survives manager and rehearsal paths' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR21 durable correlation records keep validation and rehearsal identities independent' {
    # STEP 69B.1.2 section 3: every staging operation writes a durable per-requestId
    # record that OUTLIVES the replaced single-file journal. A completed validation
    # followed by a rehearsal must leave BOTH identities independently resolvable, and
    # neither status action may be destroyed by the other. Records are never deleted.
    $ctx = New-StagingTestContext 'sr21'
    Set-StubEnv 'normal' $ctx.Remote ''
    $r1 = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common))
    $r2 = Invoke-Tool 'Stage-Release.ps1' (@($ctx.Common) + @('-Rehearse'))
    $problems = @()
    if ($r1.Exit -ne 0) { $problems += ("validate staging exit {0}" -f $r1.Exit) }
    if ($r2.Exit -ne 0) { $problems += ("rehearsal staging exit {0}" -f $r2.Exit) }
    if ($problems.Count -gt 0) { return @{ Status = 'FAIL'; Detail = ($problems -join '; ') } }
    $corrDir = Join-Path $ctx.Ws 'correlation'
    $files = @(Get-ChildItem -LiteralPath $corrDir -File -ErrorAction SilentlyContinue)
    if ($files.Count -ne 2) { return @{ Status = 'FAIL'; Detail = ("expected exactly 2 correlation records; saw {0}" -f $files.Count) } }
    $records = @{}
    foreach ($f in $files) {
        if ($f.Name -notmatch '^([0-9a-f]{32})\.json$') { $problems += ("untrusted record file name: {0}" -f $f.Name); continue }
        $rid = $Matches[1]
        if ($records.ContainsKey($rid)) { $problems += ("duplicate record file name: {0}" -f $f.Name); continue }
        try { $records[$rid] = (Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json) }
        catch { $problems += ("record {0} is not valid JSON" -f $f.Name) }
        if ($records.ContainsKey($rid) -and ([string]$records[$rid].requestId -cne $rid)) { $problems += ("record {0}: the requestId property does not match the file name" -f $rid) }
    }
    if ($records.Count -ne 2) { return @{ Status = 'FAIL'; Detail = ($problems -join '; ') } }
    $validateRid = @($records.Keys | Where-Object { [string]$records[$_].operation -ceq 'validate' })
    $rehearsalRid = @($records.Keys | Where-Object { [string]$records[$_].operation -ceq 'rehearsal' })
    if ($validateRid.Count -ne 1 -or $rehearsalRid.Count -ne 1) {
        return @{ Status = 'FAIL'; Detail = ("expected exactly 1 validate + 1 rehearsal record; saw {0} validate / {1} rehearsal" -f $validateRid.Count, $rehearsalRid.Count) }
    }
    $validateRid = [string]$validateRid[0]; $rehearsalRid = [string]$rehearsalRid[0]
    if ($validateRid -ceq $rehearsalRid) { $problems += 'the two operations reused the same requestId' }
    $exeSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\ABDiskAnalyzer-1.2.0.exe')
    $manifestSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json')
    $sigSha = Get-Sha256Hex (Join-Path $ctx.Ws '1.2.0\latest.json.sig')
    foreach ($rid in @($validateRid, $rehearsalRid)) {
        $rec = $records[$rid]
        if ([string]$rec.version -cne '1.2.0') { $problems += ("record {0}: version '{1}'" -f $rid, [string]$rec.version) }
        if ([string]$rec.includeZip -cne 'False' -and $rec.includeZip -ne $false) { $problems += ("record {0}: includeZip must be false for a no-ZIP staging run" -f $rid) }
        if ([string]$rec.state -cne 'COMPLETED') { $problems += ("record {0}: state '{1}'" -f $rid, [string]$rec.state) }
        if ([string]$rec.identity.exeSha256 -cne $exeSha) { $problems += ("record {0}: exe identity does not match the candidate" -f $rid) }
        if ([string]$rec.identity.manifestSha256 -cne $manifestSha) { $problems += ("record {0}: manifest identity does not match the candidate" -f $rid) }
        if ([string]$rec.identity.signatureSha256 -cne $sigSha) { $problems += ("record {0}: signature identity does not match the candidate" -f $rid) }
        if (-not [string]::IsNullOrEmpty([string]$rec.identity.zipSha256)) { $problems += ("record {0}: a no-ZIP run must not carry a ZIP identity" -f $rid) }
    }
    # INDEPENDENCE PROOF: the active journal now describes the REHEARSAL operation (it
    # replaced the validate journal), yet the validation query must still resolve the
    # validate identity from the durable records and establish a correlated PASS.
    Set-ServerIntegrationGateFixture $ctx.Ws $true
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $validateRid + '.json')) -Text (New-ServerResultDoc -RequestId $validateRid -Operation 'validate' -ManifestSha256 $manifestSha -SignatureSha256 $sigSha -ExeSha256 $exeSha)
    $rv = Invoke-ManagerActionWithStub 'validation-status' $ctx.Ws $ctx.Fx
    if ($rv.Exit -ne 0) { $problems += ("validation-status exit {0}" -f $rv.Exit) }
    if ($rv.Output -notmatch 'DURABLE RECORDS') { $problems += 'validation status did not resolve from the durable records' }
    if ($rv.Output -notmatch ([regex]::Escape('PASS: server validation completed for the EXACT requested identity (requestId=' + $validateRid + ')'))) { $problems += 'the correlated validation PASS was not established for the exact identity' }
    # The rehearsal query stays independently functional: it resolves the REHEARSAL
    # identity and never borrows the validate operation's result.
    $rh = Invoke-ManagerActionWithStub 'rehearsal-status' $ctx.Ws $ctx.Fx
    if ($rh.Exit -ne 0) { $problems += ("rehearsal-status exit {0}" -f $rh.Exit) }
    if ($rh.Output -notmatch 'DURABLE RECORDS') { $problems += 'rehearsal status did not resolve from the durable records' }
    if ($rh.Output -match 'EXACT requested identity') { $problems += 'the validate-operation result satisfied the rehearsal query' }
    # Explicit request-ID lookup: real records found; unknown/invalid refused.
    $lv = Invoke-ManagerActionWithStub 'correlation-lookup' $ctx.Ws $ctx.Fx @('-RequestId', $validateRid)
    if ($lv.Exit -ne 0 -or $lv.Output -notmatch 'LOCAL FACT ONLY') { $problems += 'lookup of the validate record did not succeed with the LOCAL FACT notice' }
    $lh = Invoke-ManagerActionWithStub 'correlation-lookup' $ctx.Ws $ctx.Fx @('-RequestId', $rehearsalRid)
    if ($lh.Exit -ne 0 -or $lh.Output -notmatch 'LOCAL FACT ONLY') { $problems += 'lookup of the rehearsal record did not succeed with the LOCAL FACT notice' }
    $lu = Invoke-ManagerActionWithStub 'correlation-lookup' $ctx.Ws $ctx.Fx @('-RequestId', ('f' * 32))
    if ($lu.Exit -eq 0) { $problems += 'an unknown requestId was treated as found' }
    $li = Invoke-ManagerActionWithStub 'correlation-lookup' $ctx.Ws $ctx.Fx @('-RequestId', 'not-a-valid-id')
    if ($li.Exit -eq 0) { $problems += 'an invalid requestId format was not refused' }
    # Records are NEVER deleted - both still exist after every lookup/status action.
    $final = @(Get-ChildItem -LiteralPath $corrDir -File -ErrorAction SilentlyContinue)
    if ($final.Count -ne 2) { $problems += ("correlation records were deleted: {0} remain" -f $final.Count) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'validate + rehearsal identities survive independently; both status actions functional; lookups fail closed; records never deleted' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

Invoke-Test 'SR22 malformed and foreign correlation records are never evidence; valid records resolve' {
    # STEP 69B.1.2 section 3: a record whose name does not match its requestId property
    # is MALFORMED, a foreign child name is UNEXPECTED - both are warned about and never
    # trusted, while the one valid record still resolves and can carry a correlated
    # PASS. Nothing is silently deleted.
    $f = Get-ManagerFixtureArgs 'sr22'
    Set-StubEnv 'normal' (Join-Path $fixtureRoot 'sr22-remote') ''
    Set-ServerIntegrationGateFixture $f.Ws $true
    $corrDir = Join-Path $f.Ws 'correlation'
    New-Item -ItemType Directory -Path $corrDir -Force | Out-Null
    $rid1 = '1' * 32   # valid record: name matches the requestId property
    $rid2 = '2' * 32   # file named after rid2 but the property says rid3 -> MALFORMED
    $rid3 = '3' * 32   # referenced only inside the malformed record; no file of its own
    Write-TextNoBom -Path (Join-Path $corrDir ($rid1 + '.json')) -Text (New-ServerJournalDoc -RequestId $rid1 -State 'COMPLETED')
    Write-TextNoBom -Path (Join-Path $corrDir ($rid2 + '.json')) -Text (New-ServerJournalDoc -RequestId $rid3)
    Write-TextNoBom -Path (Join-Path $corrDir 'not-a-valid-id.json') -Text '{}'
    $results = Get-StubResultsDir
    New-Item -ItemType Directory -Path $results -Force | Out-Null
    Write-TextNoBom -Path (Join-Path $results ('result-' + $rid1 + '.json')) -Text (New-ServerResultDoc -RequestId $rid1 -Operation 'validate')
    $r = Invoke-ManagerActionWithStub 'validation-status' $f.Ws $f.Fx
    $problems = @()
    if ($r.Exit -ne 0) { $problems += ("validation-status exit {0}" -f $r.Exit) }
    if ($r.Output -notmatch 'MALFORMED correlation record') { $problems += 'the name/property-mismatched record was not reported as MALFORMED' }
    if ($r.Output -notmatch 'unexpected child name') { $problems += 'the foreign child name was not reported' }
    if ($r.Output -notmatch 'DURABLE RECORDS') { $problems += 'the valid record did not resolve' }
    if ($r.Output -notmatch ([regex]::Escape('PASS: server validation completed for the EXACT requested identity (requestId=' + $rid1 + ')'))) { $problems += 'the correlated PASS for the valid record was not established' }
    # Lookups: the valid record is found; the malformed one and an absent one are NOT
    # success; an invalid format is refused.
    $l1 = Invoke-ManagerActionWithStub 'correlation-lookup' $f.Ws $f.Fx @('-RequestId', $rid1)
    if ($l1.Exit -ne 0 -or $l1.Output -notmatch 'LOCAL FACT ONLY') { $problems += 'lookup of the valid record did not succeed' }
    $l2 = Invoke-ManagerActionWithStub 'correlation-lookup' $f.Ws $f.Fx @('-RequestId', $rid2)
    if ($l2.Exit -eq 0 -or $l2.Output -match 'LOCAL FACT ONLY') { $problems += 'the malformed record was treated as found evidence' }
    $l3 = Invoke-ManagerActionWithStub 'correlation-lookup' $f.Ws $f.Fx @('-RequestId', $rid3)
    if ($l3.Exit -eq 0) { $problems += 'an absent record (rid3 has no file) was treated as found' }
    $l4 = Invoke-ManagerActionWithStub 'correlation-lookup' $f.Ws $f.Fx @('-RequestId', 'ZZ-ZZ')
    if ($l4.Exit -eq 0) { $problems += 'an invalid requestId format was not refused' }
    # Nothing is deleted or quarantined away by these read-only actions.
    $final = @(Get-ChildItem -LiteralPath $corrDir -File -ErrorAction SilentlyContinue)
    if ($final.Count -ne 3) { $problems += ("correlation children changed: {0} remain (expected 3)" -f $final.Count) }
    if ($problems.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'malformed + foreign records warned and never trusted; the valid record resolves to a correlated PASS; lookups fail closed; nothing deleted' } }
    return @{ Status = 'FAIL'; Detail = ($problems -join '; ') }
}

# ---------- historical updater compatibility (STEP 69B.2 section 4) ------------------------------------------------

Invoke-Test 'HV1 released v1.2.0 updater accepts the additional authenticated JSON fields (historical-source proof)' {
    # STEP 69B.2 section 4: the OPTIONAL zipSha256/zipSize manifest fields must not break the
    # RELEASED v1.2.0 client. This test does not assume compatibility - it extracts the exact
    # v1.2.0 updater source bytes from the historical release commit, compiles ONLY that source
    # into a disposable harness and proves the released parser tolerates the additional fields.
    $h = Invoke-Tool 'Test-HistoricalUpdaterCompat.ps1' @()
    if ($h.Exit -eq 0 -and $h.Output -match 'HISTORICAL-COMPAT: PASS') {
        return @{ Status = 'PASS'; Detail = 'historical v1.2.0 parser accepts the legacy field set, tolerates additional zip fields + unknown members, and still rejects invalid identity' }
    }
    $tail = (@($h.Output -split "`r?`n") | Select-Object -Last 3) -join ' | '
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $h.Exit, $tail) }
}

Invoke-Test 'HV2 historical compatibility harness fails closed on a missing historical commit' {
    # If the historical commit is not present locally the harness must FAIL CLOSED (non-zero
    # exit) rather than silently skip the proof. Never weaken this: an absent proof is not a pass.
    $h = Invoke-Tool 'Test-HistoricalUpdaterCompat.ps1' @('-CommitHash', '0000000000000000000000000000000000000000')
    if ($h.Exit -ne 0 -and $h.Output -match 'is not present in the local repository') {
        return @{ Status = 'PASS'; Detail = 'absent historical commit is refused fail-closed; the compatibility proof is never silently skipped' }
    }
    $tail = (@($h.Output -split "`r?`n") | Select-Object -Last 3) -join ' | '
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $h.Exit, $tail) }
}

# ---------- summary ------------------------------------------------------------------------------------------------

Write-Host ''
Write-Host '============================================='
$pass = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
$fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
$unk = @($script:Results | Where-Object { $_.Status -eq 'UNKNOWN' }).Count
$skip = @($script:Results | Where-Object { $_.Status -eq 'SKIPPED' }).Count
Write-Host ("Release automation: {0} tests | PASS {1} | FAIL {2} | UNKNOWN {3} | SKIPPED {4}" -f $script:Results.Count, $pass, $fail, $unk, $skip)
Write-Host ("Fixtures under: {0}" -f $fixtureRoot)
Write-Host '============================================='
Write-ReleaseLog -Tool 'test-release-automation' -Message ("results: {0} tests, PASS {1}, FAIL {2}, UNKNOWN {3}, SKIPPED {4}" -f $script:Results.Count, $pass, $fail, $unk, $skip)
if ($fail -gt 0) { exit 1 }
exit 0
