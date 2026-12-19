<#
.SYNOPSIS
    Builds, tests and assembles a complete AB Disk Analyzer release candidate.

.DESCRIPTION
    One command from development tree to a complete, UNSIGNED release candidate under
    E:\ABServers\Deployment\DiskAnalyzer\<version>\ :

        ABDiskAnalyzer-<version>.exe              (standalone portable executable)
        ABDiskAnalyzer-<version>-win-x64.zip      (ZIP; its single entry is the
                                                   UNVERSIONED ABDiskAnalyzer.exe,
                                                   byte-identical to the standalone exe)
        *.sha256                                   (checksums for both)
        latest.json                                 (update manifest, references the EXE)
        RELEASE-NOTES.md                              (human-readable notes, from the
                                                   changelog section for this version)
        RELEASE-SUMMARY.json                            (machine-readable summary)

    DETERMINISTIC BUILD (no "most recently modified file" searches):
      * publish uses the MANDATORY win-x64 profile AND an isolated -p:PublishDir override,
        so the executable selected is always the one THIS build produced (the manual
        single-file command produces an uncompressed exe that crashes at startup - see
        CLAUDE.md);
      * the selected executable is verified: product/company metadata, file version
        matches the target version, PE machine type is x64 (0x8664), the embedded
        production trust configuration is present in the intermediate managed assembly,
        and the executable passes a launch smoke test;
      * the candidate is assembled entirely in a hidden staging directory next to the
        final location and MOVED (renamed) into place only after every validation
        succeeds - a failed preparation never leaves a directory that looks
        release-ready, and existing candidates are never overwritten.

    Preflight (all fail closed, nothing is written on refusal):
      * git branch is the development branch and the remote is the expected URL
        (checked only when running inside a real git checkout);
      * csproj / app.manifest / pending-release.json versions are consistent;
      * the PRODUCTION baseline is cryptographically authenticated (RSA-PSS over the
        live manifest with the public trust key) BEFORE its version is trusted;
      * the prepared version is strictly NEWER than the authenticated production version;
      * no release candidate for that version already exists (never overwrite);
      * free disk space on the deployment drive;
      * MEANINGFUL release notes exist: the CHANGELOG.md section for this version must
        contain at least one real entry (generic placeholder notes are never produced);
      * the full test suite is run and must pass (real results only - never fabricated).

    This script NEVER signs (Sign-PreparedRelease.ps1 is human-operator only), NEVER
    uploads anything, and NEVER creates production triggers. Signing/staging are separate,
    explicitly authorized steps.

.EXAMPLE
    .\tools\Prepare-Release.ps1                 # prepare the current pending version
    .\tools\Prepare-Release.ps1 -Version 1.2.0 # explicit (must match pending state)
    .\tools\Prepare-Release.ps1 -WhatIf

    Exit codes: 0 = ready; 1 = preflight refusal; 2 = test-suite failure;
                3 = build/publish failure; 4 = artifact verification failure.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$Version = '',

    # Isolation seams (tests point these at temp locations; production runs use defaults).
    [string]$ProjectRoot = '',
    [string]$Workspace = '',
    [string]$PendingStatePath = '',
    [string]$TrustKeyPath = '',
    [string]$ProductionManifestUrl = '',
    [string]$ProductionSignatureUrl = '',

    # Isolation seam for the automated test harness ONLY: replaces the approved production
    # SPKI fingerprint the embedded trust key must match. EMPTY (default) = the approved
    # production fingerprint is enforced. A production run must NEVER set this.
    [string]$ApprovedTrustSpkiFingerprint = '',
    [switch]$SkipGitChecks   # only meaningful outside a git checkout (isolated tests)
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

$toolName = 'prepare-release'

function Fail-Prepare([string]$Message, [int]$Code = 1) {
    Write-Host "[FAIL] $Message" -ForegroundColor Red
    Write-ReleaseLog -Tool $toolName -Message $Message -Level 'ERROR'
    exit $Code
}

# Retries transient file locks (antivirus real-time scanning) without ever masking real failures.
function Invoke-WithRetry([scriptblock]$Op, [string]$What) {
    $attempts = 0
    while ($true) {
        $attempts++
        try { & $Op; return }
        catch {
            if ($attempts -ge 8) {
                Write-ReleaseLog -Tool $toolName -Message ("operation '{0}' failed after {1} attempts: {2}" -f $What, $attempts, $_.Exception.Message) -Level 'ERROR'
                throw
            }
            Start-Sleep -Milliseconds (500 * $attempts)
        }
    }
}

function Copy-ItemWithRetry([string]$Source, [string]$Destination) {
    Invoke-WithRetry -Op { Copy-Item -LiteralPath $Source -Destination $Destination -Force } -What 'copy'
}

function Write-Check([string]$Name, [string]$Status, [string]$Detail = '') {
    $colors = @{ 'PASS' = 'Green'; 'FAIL' = 'Red'; 'WARNING' = 'Yellow'; 'NOT APPLICABLE' = 'Gray'; 'UNKNOWN' = 'Gray' }
    $c = $colors[$Status]; if (-not $c) { $c = 'White' }
    if ($Detail) { Write-Host ("  [{0}] {1} - {2}" -f $Status, $Name, $Detail) -ForegroundColor $c }
    else { Write-Host ("  [{0}] {1}" -f $Status, $Name) -ForegroundColor $c }
    Write-ReleaseLog -Tool $toolName -Message ("{0}: {1} {2}" -f $Name, $Status, $Detail) -Level $(if ($Status -eq 'FAIL') { 'ERROR' } else { 'INFO' })
}

# PE machine type (0x8664 = x64) read directly from the executable header.
function Get-PEMachineType([string]$Path) {
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $br = New-Object System.IO.BinaryReader($fs)
        $fs.Position = 0x3C
        $peOffset = $br.ReadInt32()
        if ($peOffset -lt 0 -or $peOffset -gt ($fs.Length - 8)) { return -1 }
        $fs.Position = $peOffset
        $sig = $br.ReadUInt32()
        if ($sig -ne 0x00004550) { return -1 }   # 'PE\0\0'
        $fs.Position = $peOffset + 4
        return $br.ReadUInt16()
    }
    finally { $fs.Dispose() }
}

# ---------- resolve paths ------------------------------------------------------------------------

$effectiveRoot = $ReleaseConfig.ProjectRoot
if ($ProjectRoot) { $effectiveRoot = [System.IO.Path]::GetFullPath($ProjectRoot) }
$csprojPath   = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.VersionSourceRelPath))
$manifestPath = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.AppManifestRelPath))
$statePath    = if ($PendingStatePath) { [System.IO.Path]::GetFullPath($PendingStatePath) } else { $ReleaseConfig.PendingStatePath }
$workspace    = if ($Workspace) { [System.IO.Path]::GetFullPath($Workspace) } else { $ReleaseConfig.DeploymentWorkspace }
# Changelog follows the PROJECT ROOT when one is supplied (isolated test fixtures must
# never read the real repository's CHANGELOG.md); production runs use the repo changelog.
$changelogPath = if ($ProjectRoot) { [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.ChangelogRelPath)) } else { $ReleaseConfig.ChangelogPath }
$appTrustKey  = if ($TrustKeyPath) { [System.IO.Path]::GetFullPath($TrustKeyPath) } else { $ReleaseConfig.TrustKeyPath }
$testsProject = Join-Path $effectiveRoot 'tests\ABDiskAnalyzer.Tests'
$appProject   = Join-Path $effectiveRoot 'src\ABDiskAnalyzer'

$gitDir = Join-Path $effectiveRoot '.git'
$inGitCheckout = Test-Path -LiteralPath $gitDir

Write-Host ('=== Preparing release of {0} ===' -f $ReleaseConfig.AppName)

# ---------- preflight 1: version consistency ------------------------------------------------------

if (-not (Test-Path -LiteralPath $csprojPath -PathType Leaf)) { Fail-Prepare "version source not found: $csprojPath" }
$proj = Get-CspROVersionFromProject -ProjectPath $csprojPath   # throws on inconsistency
$devVersion = $proj.Version
Write-Check 'Version source (csproj)' 'PASS' ("authoritative version {0}" -f $devVersion)

$appManifestVersion = Get-AppManifestAssemblyVersion -ManifestPath $manifestPath
$expectedFour = ($devVersion -split '\.')[0..2] -join '.'
if ($appManifestVersion -ne ($expectedFour + '.0')) {
    Write-Check 'app.manifest consistency' 'FAIL' ("assemblyIdentity '{0}' vs expected '{1}.0'" -f $appManifestVersion, $expectedFour)
    Fail-Prepare 'app.manifest is inconsistent with the csproj version.'
}
Write-Check 'app.manifest consistency' 'PASS'

$state = Read-PendingReleaseState -StatePath $statePath
$targetVersion = $devVersion
if ($Version) {
    if (-not (Test-ReleaseVersionFormat -Version $Version)) { Fail-Prepare "-Version '$Version' is not a valid MAJOR.MINOR.PATCH version." }
    if ($state.pendingVersion -and ($Version -ne $state.pendingVersion)) {
        Fail-Prepare ("-Version '{0}' does not match the pending release state ('{1}'); run Update-Version.ps1 first - Prepare-Release never invents versions." -f $Version, $state.pendingVersion)
    }
    if ((Compare-ReleaseVersion -Left $Version -Right $devVersion) -ne 0) {
        Fail-Prepare ("-Version '{0}' does not match the authoritative csproj version '{1}'." -f $Version, $devVersion)
    }
    $targetVersion = $Version
}
Write-Check 'Target version' 'PASS' $targetVersion

# ---------- preflight 2: git state (real checkouts only) ------------------------------------------------

if ($inGitCheckout -and -not $SkipGitChecks) {
    $branch = (& git -C $effectiveRoot rev-parse --abbrev-ref HEAD 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $branch) { Fail-Prepare 'could not determine the active git branch.' }
    if ($branch -ne $ReleaseConfig.ExpectedBranch) {
        Write-Check 'Git branch' 'FAIL' ("active branch '{0}', expected '{1}'" -f $branch, $ReleaseConfig.ExpectedBranch)
        Fail-Prepare 'development work must happen on the development branch (see CLAUDE.md).'
    }
    Write-Check 'Git branch' 'PASS' $branch
    $remoteUrl = (& git -C $effectiveRoot remote get-url origin 2>$null)
    if ($remoteUrl -ne $ReleaseConfig.RemoteUrl) {
        Write-Check 'Git remote' 'FAIL' ("origin is '{0}'" -f $remoteUrl)
        Fail-Prepare "origin remote is not exactly $($ReleaseConfig.RemoteUrl)."
    }
    Write-Check 'Git remote' 'PASS'
    $commit = (& git -C $effectiveRoot rev-parse HEAD 2>$null)
}
else {
    $commit = ''
    Write-Check 'Git branch/remote' 'NOT APPLICABLE' 'not a git checkout (isolated preparation)'
}

# ---------- preflight 3: trust key + authenticated production baseline -----------------------------------------------------

$effectiveApprovedFingerprint = if ($ApprovedTrustSpkiFingerprint) { $ApprovedTrustSpkiFingerprint.Trim().ToLowerInvariant() } else { $ReleaseConfig.ApprovedProductionSpkiFingerprint }
if ($effectiveApprovedFingerprint -notmatch '^[0-9a-f]{64}$') { Fail-Prepare 'the approved production SPKI fingerprint is malformed.' }
if (-not (Test-Path -LiteralPath $appTrustKey -PathType Leaf)) { Fail-Prepare "trust key file not found: $appTrustKey" }
try {
    $trustInfo = Get-TrustKeyInfo -TrustKeyXmlPath $appTrustKey
    if ($trustInfo.Origin -ne 'prod') {
        Fail-Prepare ("the trust key is keyOrigin='{0}', not 'prod'; a production release must never be prepared against non-production trust material." -f $trustInfo.Origin)
    }
    $trustFp = Get-SpkiFingerprintHex -SpkiBase64 $trustInfo.Spki
    if ($trustFp -ne $effectiveApprovedFingerprint) {
        Fail-Prepare "the trust key SPKI fingerprint ($trustFp) does not match the approved fingerprint ($effectiveApprovedFingerprint)."
    }
}
catch { Fail-Prepare "trust key verification failed: $($_.Exception.Message)" }
Write-Check 'Production trust key' 'PASS' ("keyOrigin=prod, SPKI SHA-256 {0}" -f $trustFp)

$manifestUrlArg = if ($ProductionManifestUrl) { $ProductionManifestUrl } else { $ReleaseConfig.ProductionManifestUrl }
$sigUrlArg = if ($ProductionSignatureUrl) { $ProductionSignatureUrl } else { $ReleaseConfig.ProductionSignatureUrl }
$prodInfo = $null
try { $prodInfo = Get-AuthenticatedProductionManifest -ManifestUrl $manifestUrlArg -SignatureUrl $sigUrlArg -TrustKeyPath $appTrustKey }
catch { Write-Host "[WARNING] production baseline authentication error: $($_.Exception.Message)" -ForegroundColor Yellow }
if ($null -eq $prodInfo) {
    Write-Check 'Production baseline' 'FAIL' 'manifest + signature could not be authenticated over HTTPS'
    Fail-Prepare 'production baseline cannot be authenticated; release preparation is BLOCKED (never assume the production version).'
}
$prodVersion = $prodInfo.Version
Write-Check 'Production baseline' 'PASS' ("authenticated production version {0}" -f $prodVersion)

$cmp = Compare-ReleaseVersion -Left $targetVersion -Right $prodVersion
if ($cmp -le 0) {
    Write-Check 'Version > production' 'FAIL' ("{0} <= {1}" -f $targetVersion, $prodVersion)
    Fail-Prepare "prepared version must be strictly newer than the authenticated production version $prodVersion."
}
Write-Check 'Version > production' 'PASS'

# ---------- preflight 4: meaningful release notes (changelog section) ------------------------------------------------
# Release notes MUST be extracted from the CHANGELOG.md section for this version. A
# missing or empty section is a hard refusal - generic placeholder production release
# notes are never generated.

$changelogLines = @()
if (-not (Test-Path -LiteralPath $changelogPath -PathType Leaf)) {
    Fail-Prepare "CHANGELOG.md not found: $changelogPath - release notes must be authored with Update-Changelog.ps1 before preparation."
}
$clText = [System.IO.File]::ReadAllText($changelogPath)
$clLines = @($clText -split "`r`n|`n")
$secStart = -1; $secEnd = $clLines.Count
for ($i = 0; $i -lt $clLines.Count; $i++) {
    if ($clLines[$i] -match ('^## ' + [regex]::Escape($targetVersion) + '(\s|-)')) { $secStart = $i; continue }
    if ($secStart -ge 0 -and $clLines[$i] -match '^## ') { $secEnd = $i; break }
}
if ($secStart -ge 0) {
    for ($i = $secStart + 1; $i -lt $secEnd; $i++) {
        $t = $clLines[$i].Trim()
        if (-not $t) { continue }
        if ($t -match '^#{1,6}\s') { continue }   # sub-headings are structure, not entries
        if ($t -match '^[-*]\s+') {
            $changelogLines += ($t.Substring($t.IndexOf(' ') + 1).Trim())
        }
        elseif ($changelogLines.Count -gt 0) {
            # Wrapped continuation line: join into the previous entry (changelog prose wraps).
            $changelogLines[$changelogLines.Count - 1] = $changelogLines[$changelogLines.Count - 1] + ' ' + $t
        }
        else { $changelogLines += $t }
    }
}
if ($changelogLines.Count -eq 0) {
    Fail-Prepare ("CHANGELOG.md has no '## {0}' section with at least one entry; meaningful release notes are REQUIRED - author them with tools\Update-Changelog.ps1 before preparing." -f $targetVersion)
}
Write-Check 'Changelog section' 'PASS' ("{0} entries from CHANGELOG.md" -f $changelogLines.Count)

# ---------- preflight 5: workspace / no overwrite ------------------------------------------------------------------

$candidateDir = Join-Path $workspace $targetVersion
if (Test-Path -LiteralPath $candidateDir) {
    Write-Check 'Existing candidate' 'FAIL' $candidateDir
    Fail-Prepare "a release candidate already exists at $candidateDir; never overwrite existing release candidates. Review/remove it manually first."
}
$free = Get-FreeSpaceBytes -Path $workspace
$need = 2GB
Write-Check 'Free disk space' $(if ($free -ge $need) { 'PASS' } else { 'FAIL' }) ("{0:N0} bytes free on the deployment drive" -f $free)
if ($free -lt $need) { Fail-Prepare "insufficient free space on $workspace (need ~2 GB for exe + zip + checksums)." }

# ---------- preflight 6: test suite ------------------------------------------------------------------------------------

Write-Host ''
Write-Host '=== Running the full test suite (real results only) ==='
$testOut = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-tests-' + [Guid]::NewGuid().ToString('N') + '.txt')
$testExit = 1
$testSummary = 'UNKNOWN'
try {
    & dotnet run --project $testsProject -c Release 2>&1 | Tee-Object -FilePath $testOut | Out-Null
    $testExit = $LASTEXITCODE
}
catch {
    $_ | Out-File -FilePath $testOut -Encoding utf8
    $testExit = 1
}
$raw = ''
if (Test-Path -LiteralPath $testOut) { $raw = [System.IO.File]::ReadAllText($testOut) }
$pM = [regex]::Match($raw, 'Passed:\s*(\d+)')
$fM = [regex]::Match($raw, 'Failed:\s*(\d+)')
$sM = [regex]::Match($raw, 'Skipped:\s*(\d+)')
if ($pM.Success -and $fM.Success) {
    $testSummary = "{0} passed / {1} failed / {2} skipped" -f $pM.Groups[1].Value, $fM.Groups[1].Value, $(if ($sM.Success) { $sM.Groups[1].Value } else { '?' })
}
if ($testExit -ne 0) {
    Write-Check 'Test suite' 'FAIL' ("exit {0}; {1}" -f $testExit, $testSummary)
    Write-Host 'Test output (tail):' -ForegroundColor Yellow
    if ($raw) { ($raw -split "`r?`n" | Select-Object -Last 15) | ForEach-Object { Write-Host "  $_" } }
    Fail-Prepare 'the test suite failed; release preparation aborted (never publish over failing tests).' 2
}
Write-Check 'Test suite' 'PASS' $testSummary

# ---------- build / publish (MANDATORY profile, ISOLATED deterministic output) ---------------------------------------------------------------------------

Write-Host ''
Write-Host '=== Publish (win-x64 profile - mandatory; isolated deterministic output) ==='
$publishOutDir = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-publish-' + [Guid]::NewGuid().ToString('N') + '\')
New-Item -ItemType Directory -Path $publishOutDir | Out-Null
$publishExit = 1
try {
    # -p:PublishDir is an MSBuild global property and overrides the profile's output
    # location, so the selected executable is ALWAYS the one this build produced -
    # never a stale file found by a "most recently modified" search.
    & dotnet publish $appProject -c Release -p:PublishProfile=win-x64 "-p:PublishDir=$publishOutDir" 2>&1 | Tee-Object -FilePath ($testOut + '.publish.txt') | Out-Null
    $publishExit = $LASTEXITCODE
}
catch { $publishExit = 1 }
if ($publishExit -ne 0) {
    Write-Check 'Publish' 'FAIL' 'dotnet publish failed (see output above)'
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare 'publish failed; nothing assembled.' 3
}
$publishedExe = Join-Path $publishOutDir ($ReleaseConfig.ExecutableBaseName + '.exe')
if (-not (Test-Path -LiteralPath $publishedExe -PathType Leaf)) {
    Write-Check 'Publish' 'FAIL' "the isolated publish directory does not contain $($ReleaseConfig.ExecutableBaseName).exe"
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare 'published executable not found in the isolated publish output.' 3
}
$publishedExeInfo = Get-Item -LiteralPath $publishedExe
Write-Check 'Publish' 'PASS' ("{0} ({1:N0} bytes)" -f $publishedExe, $publishedExeInfo.Length)
if ($publishedExeInfo.Length -gt $ReleaseConfig.MaxExecutableBytes) {
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare ("published exe exceeds the {0}-byte server contract limit." -f $ReleaseConfig.MaxExecutableBytes) 4
}

# ---------- executable verification (metadata / architecture / trust / smoke) -------------------------------------

$fvi = $null
try { $fvi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($publishedExe) } catch { }
if ($null -eq $fvi -or $fvi.ProductName -ne $ReleaseConfig.AppName -or $fvi.CompanyName -ne 'ABServers') {
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare 'published executable metadata (product/company) is incorrect; this is not a production build of this application.' 4
}
if (-not (Test-ExecutableVersionMatch -AppVersion $targetVersion -FileVersion ([string]$fvi.FileVersion))) {
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare ("published executable file version '{0}' does not match the target version '{1}'; stale or mismatched build." -f [string]$fvi.FileVersion, $targetVersion) 4
}
Write-Check 'Executable metadata' 'PASS' ("product='{0}' company='{1}' file version='{2}'" -f $fvi.ProductName, $fvi.CompanyName, [string]$fvi.FileVersion)

$machine = Get-PEMachineType $publishedExe
if ($machine -ne 0x8664) {
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare ("published executable PE machine type 0x{0:x4} is not x64 (0x8664); the win-x64 profile did not produce an x64 build." -f $machine) 4
}
Write-Check 'Publish architecture' 'PASS' 'PE machine type x64 (0x8664)'

# Embedded production trust configuration: the PUBLIC trust key XML must be present in the
# intermediate managed assembly (searched as raw bytes; the resource is stored verbatim).
# Both layouts are checked: a plain build writes net8.0-windows\<name>.dll, while the
# RID-qualified publish profile build writes net8.0-windows\win-x64\<name>.dll.
$managedDllCandidates = @(
    (Join-Path $effectiveRoot ('src\ABDiskAnalyzer\bin\Release\net8.0-windows\' + $ReleaseConfig.ExecutableBaseName + '.dll')),
    (Join-Path $effectiveRoot ('src\ABDiskAnalyzer\obj\Release\net8.0-windows\' + $ReleaseConfig.ExecutableBaseName + '.dll')),
    (Join-Path $effectiveRoot ('src\ABDiskAnalyzer\bin\Release\net8.0-windows\win-x64\' + $ReleaseConfig.ExecutableBaseName + '.dll')),
    (Join-Path $effectiveRoot ('src\ABDiskAnalyzer\obj\Release\net8.0-windows\win-x64\' + $ReleaseConfig.ExecutableBaseName + '.dll'))
)
$trustProofFound = $false
$trustProofDll = ''
foreach ($cand in $managedDllCandidates) {
    if (-not (Test-Path -LiteralPath $cand -PathType Leaf)) { continue }
    try {
        $dllBytes = [System.IO.File]::ReadAllBytes($cand)
        $dllText = [System.Text.Encoding]::GetEncoding(28591).GetString($dllBytes)
        $needle = ($trustInfo.Spki -replace '\s', '')
        if ($dllText.Contains($needle)) { $trustProofFound = $true; $trustProofDll = $cand; break }
    }
    catch { }
}
if (-not $trustProofFound) {
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare 'the production trust key is NOT embedded in the built application; builds without usable production trust material must fail closed.' 4
}
Write-Check 'Embedded trust configuration' 'PASS' ("production trust key found in {0}" -f $trustProofDll)

# Smoke test: the executable must LAUNCH and stay alive. Process creation is not success -
# a crashing startup (e.g. the uncompressed single-file WPF failure mode) exits quickly.
$smokeProc = $null
try {
    $smokeProc = Start-Process -FilePath $publishedExe -PassThru
    Start-Sleep -Seconds 6
    $smokeProc.Refresh()
    if ($smokeProc.HasExited) {
        try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        Fail-Prepare ("the published executable exited during the smoke test (exit code {0}); it does not start correctly." -f $smokeProc.ExitCode) 4
    }
}
catch {
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare "the published executable failed the smoke test: $($_.Exception.Message)" 4
}
finally {
    if ($smokeProc -and -not $smokeProc.HasExited) {
        try { Stop-Process -Id $smokeProc.Id -Force -ErrorAction SilentlyContinue } catch { }
        try { $smokeProc.WaitForExit(5000) | Out-Null } catch { }
    }
}
Write-Check 'Smoke test' 'PASS' 'executable launched, stayed alive, was stopped by process id'

# ---------- assemble in a hidden staging directory; finalize only on success ------------------------------------------------

if (-not $PSCmdlet.ShouldProcess($candidateDir, 'Assemble release candidate')) {
    Write-Host 'WhatIf: no artifacts assembled.'
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    exit 0
}

$stagingDir = Join-Path $workspace ('.staging-' + $targetVersion + '-' + [Guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $stagingDir | Out-Null

    $exeName   = "{0}-{1}.exe" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
    $zipName   = "{0}-{1}-win-x64.zip" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
    $exeOut    = Join-Path $stagingDir $exeName
    $zipOut    = Join-Path $stagingDir $zipName

    # Standalone executable: the deterministic build output, renamed to the versioned
    # release name.
    Copy-ItemWithRetry -Source $publishedExe -Destination $exeOut

    # ZIP: compress the published file DIRECTLY so the single entry is the UNVERSIONED
    # ABDiskAnalyzer.exe (stable internal name across future releases, per the release
    # naming policy). The entry must be byte-identical to the standalone exe.
    $zipBuildTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-zipbuild-' + [Guid]::NewGuid().ToString('N') + '.zip')
    try {
        Invoke-WithRetry -What 'compress' -Op {
            Compress-Archive -LiteralPath $publishedExe -DestinationPath $zipBuildTmp -CompressionLevel Optimal
        }
        Copy-ItemWithRetry -Source $zipBuildTmp -Destination $zipOut
    }
    finally { try { Remove-Item -LiteralPath $zipBuildTmp -Force -ErrorAction SilentlyContinue } catch { } }

    # ZIP verification: EXACTLY ONE entry, named ABDiskAnalyzer.exe, byte-identical to
    # the standalone exe. Unexpected additional files or unsafe paths are refused.
    $zipExeSha = ''
    $zipTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-zip-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $zipTmp | Out-Null
    try {
        Invoke-WithRetry -What 'expand' -Op {
            Expand-Archive -LiteralPath $zipOut -DestinationPath $zipTmp -Force
        }
        $zipFiles = @(Get-ChildItem -LiteralPath $zipTmp -Recurse -File)
        if ($zipFiles.Count -ne 1) {
            Fail-Prepare ("the ZIP must contain EXACTLY ONE file ({0}.exe); found {1}." -f $ReleaseConfig.ExecutableBaseName, $zipFiles.Count) 4
        }
        $extracted = $zipFiles[0]
        if ($extracted.Name -ne ($ReleaseConfig.ExecutableBaseName + '.exe')) {
            Fail-Prepare ("the ZIP-internal executable must be named '{0}.exe' (unversioned); found '{1}'." -f $ReleaseConfig.ExecutableBaseName, $extracted.Name) 4
        }
        $zipExeSha = Get-Sha256Hex $extracted.FullName
        $standaloneSha = Get-Sha256Hex $exeOut
        if ($zipExeSha -ne $standaloneSha) {
            Fail-Prepare ("ZIP-embedded exe is NOT byte-identical to the standalone exe ({0} vs {1})." -f $zipExeSha, $standaloneSha) 4
        }
    }
    finally { try { Remove-Item -LiteralPath $zipTmp -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
    Write-Check 'ZIP byte-identity' 'PASS' ("single entry {0}.exe, SHA-256 {1}" -f $ReleaseConfig.ExecutableBaseName, $zipExeSha)

    # Checksum files (hex + two spaces + file name, sfc-style).
    foreach ($f in @($exeOut, $zipOut)) {
        $sha = Get-Sha256Hex $f
        $name = Split-Path -Leaf $f
        Write-TextNoBom -Path ($f + '.sha256') -Text ("{0}  {1}" -f $sha, $name)
    }
    Write-Check 'Checksum files' 'PASS' '*.sha256 written beside each artifact'

    # ---------- update manifest + contract self-check -----------------------------------------------------------------

    $manifestOut = Join-Path $stagingDir 'latest.json'
    $downloadUrl = $ReleaseConfig.DownloadUrlFormat.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $targetVersion)
    $clFile = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-changelog-' + [Guid]::NewGuid().ToString('N') + '.txt')
    try {
        Write-TextNoBom -Path $clFile -Text ($changelogLines -join "`r`n")
        $nmExit = 1
        # STEP 69B.2: -ZipPath authenticates the portable ZIP in the signed manifest
        # (optional zipSha256/zipSize pair, all-or-nothing; signature covers all bytes).
        & (Join-Path $PSScriptRoot 'New-UpdateManifest.ps1') -Version $targetVersion -OutputPath $manifestOut -DownloadUrl $downloadUrl -ReleaseNotesUrl $ReleaseConfig.ReleaseNotesUrl -ChangelogFile $clFile -PackagePath $exeOut -ZipPath $zipOut
        $nmExit = $LASTEXITCODE
        if ($nmExit -ne 0) { Fail-Prepare 'manifest generation failed.' 4 }
    }
    finally { try { Remove-Item -LiteralPath $clFile -Force -ErrorAction SilentlyContinue } catch { } }
    Write-Check 'Update manifest' 'PASS' ("latest.json (references the EXE; mandatory=false)")

    $mBytes = (Get-Item -LiteralPath $manifestOut).Length
    if ($mBytes -gt $ReleaseConfig.MaxManifestBytes) { Fail-Prepare ("manifest exceeds the {0}-byte contract limit." -f $ReleaseConfig.MaxManifestBytes) 4 }
    $mJson = ([System.IO.File]::ReadAllText($manifestOut)) | ConvertFrom-Json
    foreach ($field in @('application', 'version', 'releaseDate', 'downloadUrl', 'releaseNotesUrl', 'sha256', 'fileSize')) {
        if (-not $mJson.PSObject.Properties[$field]) { Fail-Prepare "manifest is missing required field '$field'." 4 }
    }
    if ($mJson.version -ne $targetVersion) { Fail-Prepare 'manifest version mismatch.' 4 }
    if ($mJson.sha256 -ne (Get-Sha256Hex $exeOut)) { Fail-Prepare 'manifest executable checksum mismatch.' 4 }
    if ([long]$mJson.fileSize -ne (Get-Item -LiteralPath $exeOut).Length) { Fail-Prepare 'manifest executable size mismatch.' 4 }
    if ($mJson.downloadUrl -notmatch ([regex]::Escape($exeName) + '$')) { Fail-Prepare 'manifest downloadUrl does not reference the EXE.' 4 }
    # STEP 69B.2: the authenticated ZIP pair must be present, complete and byte-true.
    $zipShaField = $null
    $zipSizeField = $null
    if ($mJson.PSObject.Properties['zipSha256']) { $zipShaField = [string]$mJson.zipSha256 }
    if ($mJson.PSObject.Properties['zipSize']) { $zipSizeField = [long]$mJson.zipSize }
    if (($null -eq $zipShaField) -xor ($null -eq $zipSizeField)) {
        Fail-Prepare 'manifest portable-ZIP metadata is partial (zipSha256/zipSize must appear together).' 4
    }
    if ($null -ne $zipShaField) {
        if ($zipShaField -notmatch '^[0-9a-fA-F]{64}$') { Fail-Prepare 'manifest zipSha256 is not 64 hexadecimal characters.' 4 }
        # Normalize BOTH sides: the manifest field is UPPERCASE by convention while
        # Get-Sha256Hex returns lowercase hex — a case-sensitive comparison of the
        # raw values would never match (observed in P3).
        if ($zipShaField.ToUpperInvariant() -cne (Get-Sha256Hex $zipOut).ToUpperInvariant()) { Fail-Prepare 'manifest zipSha256 does not match the actual ZIP bytes.' 4 }
        if ($zipSizeField -ne (Get-Item -LiteralPath $zipOut).Length) { Fail-Prepare 'manifest zipSize does not match the actual ZIP byte length.' 4 }
    }
    Write-Check 'Manifest contract' 'PASS' 'fields present; version/checksum/size/downloadUrl correct; authenticated ZIP pair complete and byte-true'

    # ---------- RELEASE-NOTES.md + RELEASE-SUMMARY.json -----------------------------------------------------------------------------

    $notes = @()
    $notes += ('# {0} {1} - Release Notes' -f $ReleaseConfig.AppName, $targetVersion)
    $notes += ''
    $notes += (('Release date: {0}' -f (Get-Date).ToString('yyyy-MM-dd')))
    $notes += ('Download: {0}' -f $downloadUrl)
    $notes += ('Release notes: {0}' -f $ReleaseConfig.ReleaseNotesUrl)
    $notes += ''
    $notes += '## Changes'
    foreach ($c in $changelogLines) { $notes += ('- ' + $c) }
    $notes += ''
    $notes += '## Installation'
    $notes += '- Portable: unpack/replace the existing ABDiskAnalyzer.exe beside your settings file; no installation, no elevation, no registry changes.'
    $notes += '- In-application update: settings -> Updates -> Check for updates now (this release is discovered automatically once published).'
    $notes += '- NOTE: versions 1.1.0 and earlier predate the built-in updater; those installations must obtain this release manually.'
    Write-TextNoBom -Path (Join-Path $stagingDir 'RELEASE-NOTES.md') -Text ($notes -join "`r`n")

    $summary = [ordered]@{
        schemaVersion        = 1
        application          = $ReleaseConfig.AppName
        version              = $targetVersion
        preparedUtc          = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        productionBaseline   = $prodVersion
        baselineAuthenticated = $true
        signed               = $false
        staged               = $false
        published            = $false
        testSuite            = $testSummary
        gitCommit            = $commit
        gitBranch            = $(if ($branch) { $branch } else { '' })
        artifacts            = [ordered]@{
            executable   = [ordered]@{ file = $exeName;   bytes = (Get-Item -LiteralPath $exeOut).Length; sha256 = (Get-Sha256Hex $exeOut) }
            zip          = [ordered]@{ file = $zipName;   bytes = (Get-Item -LiteralPath $zipOut).Length; sha256 = (Get-Sha256Hex $zipOut) }
            manifest     = [ordered]@{ file = 'latest.json'; bytes = $mBytes; sha256 = (Get-Sha256Hex $manifestOut) }
        }
        downloadUrl          = $downloadUrl
        releaseNotesUrl      = $ReleaseConfig.ReleaseNotesUrl
        mandatory            = $false
    }
    Write-TextNoBom -Path (Join-Path $stagingDir 'RELEASE-SUMMARY.json') -Text ($summary | ConvertTo-Json -Depth 6)

    # ---------- finalize: move the staging directory into place ONLY after every check passed ----------------------------

    if (Test-Path -LiteralPath $candidateDir) {
        # Re-check immediately before finalizing (never race an existing candidate).
        Fail-Prepare "a release candidate appeared at $candidateDir during preparation; refusing to overwrite." 4
    }
    Invoke-WithRetry -What 'finalize' -Op { Move-Item -LiteralPath $stagingDir -Destination $candidateDir }
    if (-not (Test-Path -LiteralPath $candidateDir)) { Fail-Prepare 'finalization failed: the candidate directory does not exist.' 4 }
}
catch {
    # Never leave an incomplete directory that could appear release-ready.
    try { Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    Fail-Prepare "release preparation failed and all temporary artifacts were removed: $($_.Exception.Message)" 4
}
finally {
    try { Remove-Item -LiteralPath $publishOutDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    if (Test-Path -LiteralPath $stagingDir) {
        try { Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

Write-Check 'Artifacts' 'PASS' ("{0} files under {1}" -f ((Get-ChildItem -LiteralPath $candidateDir -File).Count), $candidateDir)

Write-Host ''
Write-Host ('=== Release candidate {0} is READY (UNSIGNED) at {1} ===' -f $targetVersion, $candidateDir) -ForegroundColor Green
Write-Host 'Next steps (separate, explicitly authorized):'
Write-Host '  1. tools\Sign-PreparedRelease.ps1   - HUMAN OPERATOR ONLY (production private key + password).'
Write-Host '  2. tools\Stage-Release.ps1           - staging upload; this is the NORMAL path and requests VALIDATE.'
Write-Host '  3. Confirm the server validation outcome INDEPENDENTLY (validator logs / publication status).'
Write-Host '  4. tools\Stage-Release.ps1 -Rehearse - SEPARATE rehearsal request (DEPLOY-DRYRUN) only AFTER validation is confirmed;'
Write-Host '     it verifies the already-staged artifacts and does NOT re-upload them.'
Write-ReleaseLog -Tool $toolName -Message ("prepared {0}: {1}" -f $targetVersion, $candidateDir)
exit 0