<#
.SYNOPSIS
    Builds, tests and assembles a complete AB Disk Analyzer release candidate.

.DESCRIPTION
    One command from development tree to a complete, UNSIGNED release candidate under
    E:\ABServers\Deployment\DiskAnalyzer\<version>\ :

        ABDiskAnalyzer-<version>.exe              (standalone portable executable)
        ABDiskAnalyzer-<version>-win-x64.zip      (ZIP; its exe is byte-identical)
        *.sha256                                   (checksums for both)
        latest.json                                 (update manifest, references the EXE)
        RELEASE-NOTES.md                              (human-readable notes)
        RELEASE-SUMMARY.json                            (machine-readable summary)

    Preflight (all fail closed, nothing is written on refusal):
      * git branch is the development branch and the remote is the expected URL
        (checked only when running inside a real git checkout);
      * csproj / app.manifest / pending-release.json versions are consistent;
      * the PRODUCTION baseline is cryptographically authenticated (RSA-PSS over the
        live manifest with the embedded public trust key) BEFORE its version is trusted;
      * the prepared version is strictly NEWER than the authenticated production version;
      * no release candidate for that version already exists (never overwrite);
      * free disk space on the deployment drive;
      * the full test suite is run and must pass (real results only - never fabricated);
      * publish uses the MANDATORY win-x64 profile (the manual single-file command
        produces an uncompressed exe that crashes at startup - see CLAUDE.md).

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

# ---------- resolve paths ------------------------------------------------------------------------

$effectiveRoot = $ReleaseConfig.ProjectRoot
if ($ProjectRoot) { $effectiveRoot = [System.IO.Path]::GetFullPath($ProjectRoot) }
$csprojPath   = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.VersionSourceRelPath))
$manifestPath = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.AppManifestRelPath))
$statePath    = if ($PendingStatePath) { [System.IO.Path]::GetFullPath($PendingStatePath) } else { $ReleaseConfig.PendingStatePath }
$workspace    = if ($Workspace) { [System.IO.Path]::GetFullPath($Workspace) } else { $ReleaseConfig.DeploymentWorkspace }
$changelogPath = $ReleaseConfig.ChangelogPath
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

# ---------- preflight 3: authenticated production baseline -----------------------------------------------------

$prodInfo = $null
try { $prodInfo = Get-AuthenticatedProductionManifest }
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

# ---------- preflight 4: workspace / no overwrite ------------------------------------------------------------------

$candidateDir = Join-Path $workspace $targetVersion
if (Test-Path -LiteralPath $candidateDir) {
    Write-Check 'Existing candidate' 'FAIL' $candidateDir
    Fail-Prepare "a release candidate already exists at $candidateDir; never overwrite existing release candidates. Review/remove it manually first."
}
$free = Get-FreeSpaceBytes -Path $workspace
$need = 2GB
Write-Check 'Free disk space' $(if ($free -ge $need) { 'PASS' } else { 'FAIL' }) ("{0:N0} bytes free on the deployment drive" -f $free)
if ($free -lt $need) { Fail-Prepare "insufficient free space on $workspace (need ~2 GB for exe + zip + checksums)." }

# ---------- preflight 5: test suite ------------------------------------------------------------------------------------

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

# ---------- build / publish (MANDATORY profile) ---------------------------------------------------------------------------

Write-Host ''
Write-Host '=== Publish (win-x64 profile - mandatory) ==='
$publishExit = 1
try {
    & dotnet publish $appProject -c Release -p:PublishProfile=win-x64 2>&1 | Tee-Object -FilePath ($testOut + '.publish.txt') | Out-Null
    $publishExit = $LASTEXITCODE
}
catch { $publishExit = 1 }
if ($publishExit -ne 0) {
    Write-Check 'Publish' 'FAIL' 'dotnet publish failed (see output above)'
    Fail-Prepare 'publish failed; nothing assembled.' 3
}
# Locate the published executable (profile-defined path).
$publishedExe = Get-ChildItem -LiteralPath (Join-Path $effectiveRoot 'src\ABDiskAnalyzer\bin\Release') -Recurse -Filter ($ReleaseConfig.ExecutableBaseName + '.exe') -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match 'publish' } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
if (-not $publishedExe) { Fail-Prepare 'published executable not found under bin\Release\...\publish.' 3 }
Write-Check 'Publish' 'PASS' ("{0} ({1:N0} bytes)" -f $publishedExe.FullName, $publishedExe.Length)
if ($publishedExe.Length -gt $ReleaseConfig.MaxExecutableBytes) {
    Fail-Prepare ("published exe exceeds the {0}-byte server contract limit." -f $ReleaseConfig.MaxExecutableBytes) 4
}

# ---------- assemble artifacts --------------------------------------------------------------------------------------

if (-not $PSCmdlet.ShouldProcess($candidateDir, 'Assemble release candidate')) {
    Write-Host 'WhatIf: no artifacts assembled.'
    exit 0
}

New-Item -ItemType Directory -Path $candidateDir -Force | Out-Null

$exeName   = "{0}-{1}.exe" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
$zipName   = "{0}-{1}-win-x64.zip" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
$exeOut    = Join-Path $candidateDir $exeName
$zipOut    = Join-Path $candidateDir $zipName

# ZIP containing the exe: stage the exe under its VERSIONED release name first
# (Compress-Archive names entries after the source leaf, and the published file is
# named ABDiskAnalyzer.exe), compress from there, then copy both into the candidate dir.
$zipStageDir = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-zipstage-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $zipStageDir | Out-Null
$zipBuildTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-zipbuild-' + [Guid]::NewGuid().ToString('N') + '.zip')
try {
    Copy-ItemWithRetry -Source $publishedExe.FullName -Destination (Join-Path $zipStageDir $exeName)
    Invoke-WithRetry -What 'compress' -Op {
        Compress-Archive -LiteralPath (Join-Path $zipStageDir $exeName) -DestinationPath $zipBuildTmp -CompressionLevel Optimal
    }
    Copy-ItemWithRetry -Source $zipBuildTmp -Destination $zipOut
}
finally { try { Remove-Item -LiteralPath $zipBuildTmp -Force; Remove-Item -LiteralPath $zipStageDir -Recurse -Force } catch { } }
Copy-ItemWithRetry -Source $publishedExe.FullName -Destination $exeOut
Write-Check 'Standalone exe' 'PASS' ("{0} ({1:N0} bytes, SHA-256 {2})" -f $exeName, (Get-Item $exeOut).Length, (Get-Sha256Hex $exeOut))
$zipExeSha = ''
$zipTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-zip-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $zipTmp | Out-Null
try {
    Invoke-WithRetry -What 'expand' -Op {
        Expand-Archive -LiteralPath $zipOut -DestinationPath $zipTmp -Force
    }
    $extracted = Join-Path $zipTmp $exeName
    if (-not (Test-Path -LiteralPath $extracted -PathType Leaf)) { Fail-Prepare 'ZIP extraction did not produce the executable.' 4 }
    $zipExeSha = Get-Sha256Hex $extracted
    $standaloneSha = Get-Sha256Hex $exeOut
    if ($zipExeSha -ne $standaloneSha) {
        Fail-Prepare ("ZIP-embedded exe is NOT byte-identical to the standalone exe ({0} vs {1})." -f $zipExeSha, $standaloneSha) 4
    }
}
finally { try { Remove-Item -LiteralPath $zipTmp -Recurse -Force } catch { } }
Write-Check 'ZIP byte-identity' 'PASS' ("SHA-256 {0}" -f $zipExeSha)

# Checksum files (hex + two spaces + file name, sfc-style).
foreach ($f in @($exeOut, $zipOut)) {
    $sha = Get-Sha256Hex $f
    $name = Split-Path -Leaf $f
    Write-TextNoBom -Path ($f + '.sha256') -Text ("{0}  {1}" -f $sha, $name)
}
Write-Check 'Checksum files' 'PASS' '*.sha256 written beside each artifact'

# ---------- changelog entries + manifest -----------------------------------------------------------------------------

# Extract the changelog section for this version (plain text lines -> manifest changelog array).
$changelogLines = @()
if (Test-Path -LiteralPath $changelogPath -PathType Leaf) {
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
        Write-Check 'Changelog section' 'PASS' ("{0} entries from CHANGELOG.md" -f $changelogLines.Count)
    }
    else {
        Write-Check 'Changelog section' 'WARNING' ("CHANGELOG.md has no '## {0}' section; manifest changelog will be empty - add entries with Update-Changelog.ps1" -f $targetVersion)
    }
}

$manifestOut = Join-Path $candidateDir 'latest.json'
$downloadUrl = $ReleaseConfig.DownloadUrlFormat.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $targetVersion)
$clFile = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-changelog-' + [Guid]::NewGuid().ToString('N') + '.txt')
try {
    if ($changelogLines.Count -gt 0) { Write-TextNoBom -Path $clFile -Text ($changelogLines -join "`r`n") }
    $nmExit = 1
    if ($changelogLines.Count -gt 0) {
        & (Join-Path $PSScriptRoot 'New-UpdateManifest.ps1') -Version $targetVersion -OutputPath $manifestOut -DownloadUrl $downloadUrl -ReleaseNotesUrl $ReleaseConfig.ReleaseNotesUrl -ChangelogFile $clFile -PackagePath $exeOut
        $nmExit = $LASTEXITCODE
    }
    else {
        & (Join-Path $PSScriptRoot 'New-UpdateManifest.ps1') -Version $targetVersion -OutputPath $manifestOut -DownloadUrl $downloadUrl -ReleaseNotesUrl $ReleaseConfig.ReleaseNotesUrl -PackagePath $exeOut
        $nmExit = $LASTEXITCODE
    }
    if ($nmExit -ne 0) { Fail-Prepare 'manifest generation failed.' 4 }
}
finally { try { Remove-Item -LiteralPath $clFile -Force -ErrorAction SilentlyContinue } catch { } }
Write-Check 'Update manifest' 'PASS' ("latest.json (references the EXE; mandatory=false)")

# Manifest contract self-check: size cap + required fields (unsigned at this stage).
$mBytes = (Get-Item -LiteralPath $manifestOut).Length
if ($mBytes -gt $ReleaseConfig.MaxManifestBytes) { Fail-Prepare ("manifest exceeds the {0}-byte contract limit." -f $ReleaseConfig.MaxManifestBytes) 4 }
$mJson = ([System.IO.File]::ReadAllText($manifestOut)) | ConvertFrom-Json
foreach ($field in @('application', 'version', 'releaseDate', 'downloadUrl', 'releaseNotesUrl', 'sha256', 'fileSize')) {
    if (-not $mJson.PSObject.Properties[$field]) { Fail-Prepare "manifest is missing required field '$field'." 4 }
}
if ($mJson.version -ne $targetVersion) { Fail-Prepare 'manifest version mismatch.' 4 }
if ($mJson.downloadUrl -notmatch ([regex]::Escape($exeName) + '$')) { Fail-Prepare 'manifest downloadUrl does not reference the EXE.' 4 }
Write-Check 'Manifest contract' 'PASS' 'fields present; version/downloadUrl correct'

# ---------- RELEASE-NOTES.md + RELEASE-SUMMARY.json -------------------------------------------------------------------------

$notes = @()
$notes += ('# {0} {1} - Release Notes' -f $ReleaseConfig.AppName, $targetVersion)
$notes += ''
$notes += (('Release date: {0}' -f (Get-Date).ToString('yyyy-MM-dd')))
$notes += ('Download: {0}' -f $downloadUrl)
$notes += ('Release notes: {0}' -f $ReleaseConfig.ReleaseNotesUrl)
$notes += ''
if ($changelogLines.Count -gt 0) {
    $notes += '## Changes'
    foreach ($c in $changelogLines) { $notes += ('- ' + $c) }
    $notes += ''
}
$notes += '## Installation'
$notes += '- Portable: unpack/replace the existing ABDiskAnalyzer.exe beside your settings file; no installation, no elevation, no registry changes.'
$notes += '- In-application update: settings -> Updates -> Check for updates now (this release is discovered automatically once published).'
$notes += '- NOTE: versions 1.1.0 and earlier predate the built-in updater; those installations must obtain this release manually.'
Write-TextNoBom -Path (Join-Path $candidateDir 'RELEASE-NOTES.md') -Text ($notes -join "`r`n")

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
Write-TextNoBom -Path (Join-Path $candidateDir 'RELEASE-SUMMARY.json') -Text ($summary | ConvertTo-Json -Depth 6)

Write-Check 'Artifacts' 'PASS' ("{0} files under {1}" -f ((Get-ChildItem -LiteralPath $candidateDir -File).Count), $candidateDir)

Write-Host ''
Write-Host ('=== Release candidate {0} is READY (UNSIGNED) at {1} ===' -f $targetVersion, $candidateDir) -ForegroundColor Green
Write-Host 'Next steps (separate, explicitly authorized):'
Write-Host '  1. tools\Sign-PreparedRelease.ps1   - HUMAN OPERATOR ONLY (production private key + password).'
Write-Host '  2. tools\Stage-Release.ps1 -Rehearse  - deployment rehearsal (DEPLOY-DRYRUN).'
Write-Host '  3. tools\Stage-Release.ps1            - staging upload (only after rehearsal + human approval).'
Write-ReleaseLog -Tool $toolName -Message ("prepared {0}: {1}" -f $targetVersion, $candidateDir)
exit 0