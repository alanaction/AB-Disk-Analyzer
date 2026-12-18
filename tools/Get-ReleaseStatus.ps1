<#
.SYNOPSIS
    Read-only release status report for AB Disk Analyzer.

.DESCRIPTION
    Aggregates the current release-management state and prints a status table using
    the fixed vocabulary: PASS / FAIL / WARNING / PENDING / NOT APPLICABLE / UNKNOWN.
    An UNKNOWN or PENDING item is NEVER reported as success. This script changes
    nothing: it does not build, sign, upload, publish or write release state
    (the only write is the standard release log entry).

    Checks performed:
      * pending release state (tools\pending-release.json) vs the authoritative csproj version;
      * app.manifest / csproj version consistency;
      * git branch (development expected);
      * authenticated production baseline over HTTPS (failure => WARNING/FAIL, never assumed);
      * candidate artifacts under E:\ABServers\Deployment\DiskAnalyzer\<version>\:
        exe, zip, latest.json, latest.json.sig, .sha256 files, RELEASE-NOTES.md, RELEASE-SUMMARY.json;
      * signed candidate: RSA-PSS signature verified against the production public trust key;
      * manifest contract (version, sha256/fileSize of the exe, downloadUrl references the EXE);
      * ZIP-embedded exe byte-identity with the standalone exe (only when both exist).

.EXAMPLE
    .\tools\Get-ReleaseStatus.ps1
    .\tools\Get-ReleaseStatus.ps1 -Version 1.2.0

    Exit codes: 0 = no FAIL rows; 1 = at least one FAIL row.
#>
[CmdletBinding()]
param(
    [string]$Version = '',
    [string]$Workspace = '',
    [string]$PendingStatePath = '',
    [string]$ProjectRoot = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

$rows = @()
function Add-Status([string]$Check, [string]$Status, [string]$Detail = '') {
    $script:rows += [pscustomobject]@{ Check = $Check; Status = $Status; Detail = $Detail }
    $colors = @{ 'PASS' = 'Green'; 'FAIL' = 'Red'; 'WARNING' = 'Yellow'; 'PENDING' = 'Cyan'; 'NOT APPLICABLE' = 'Gray'; 'UNKNOWN' = 'Gray' }
    $c = $colors[$Status]; if (-not $c) { $c = 'White' }
    Write-Host ("  [{0}] {1}" -f $Status, $Check) -ForegroundColor $c
    if ($Detail) { Write-Host ("         {0}" -f $Detail) -ForegroundColor DarkGray }
}

$effectiveRoot = $ReleaseConfig.ProjectRoot
if ($ProjectRoot) { $effectiveRoot = [System.IO.Path]::GetFullPath($ProjectRoot) }
$workspace = if ($Workspace) { [System.IO.Path]::GetFullPath($Workspace) } else { $ReleaseConfig.DeploymentWorkspace }
$statePath = if ($PendingStatePath) { [System.IO.Path]::GetFullPath($PendingStatePath) } else { $ReleaseConfig.PendingStatePath }

Write-Host "=== Release status: $($ReleaseConfig.AppName) ==="

# ---------- 1. pending state vs version source ----------------------------------------------------

$state = Read-PendingReleaseState -StatePath $statePath
$csprojVersion = ''
$csprojPath = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.VersionSourceRelPath))
try {
    $csp = Get-CspROVersionFromProject -ProjectPath $csprojPath
    $csprojVersion = $csp.Version
    if ($state.pendingVersion -and $state.pendingVersion -ne $csprojVersion) {
        Add-Status 'Pending state vs csproj' 'FAIL' ("pending-release.json says {0} but csproj says {1}; run Update-Version.ps1" -f $state.pendingVersion, $csprojVersion)
    } else {
        Add-Status 'Pending state vs csproj' 'PASS' ("pending {0}; classification {1}" -f $csprojVersion, $state.classification)
    }
}
catch { Add-Status 'Version source (csproj)' 'FAIL' $_.Exception.Message }

try {
    $amVersion = Get-AppManifestAssemblyVersion -ManifestPath ([System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.AppManifestRelPath)))
    $expectedAssembly = ($csprojVersion.Split('.') | ForEach-Object { $_ }) -join '.'
    $four = $csprojVersion + '.0'
    if ($amVersion -and $amVersion -ne $four -and $amVersion -ne $csprojVersion) {
        Add-Status 'app.manifest consistency' 'FAIL' ("manifest {0} vs csproj {1}" -f $amVersion, $csprojVersion)
    } else {
        Add-Status 'app.manifest consistency' 'PASS' $amVersion
    }
}
catch { Add-Status 'app.manifest consistency' 'FAIL' $_.Exception.Message }

# ---------- 2. git branch ---------------------------------------------------------------------------------

$gitDir = Join-Path $effectiveRoot '.git'
if (Test-Path -LiteralPath $gitDir) {
    $branch = (& git -C $effectiveRoot rev-parse --abbrev-ref HEAD 2>$null) | Select-Object -First 1
    if ($branch -eq $ReleaseConfig.ExpectedBranch) { Add-Status 'Git branch' 'PASS' $branch }
    else { Add-Status 'Git branch' 'WARNING' ("on '{0}' (expected {1})" -f $branch, $ReleaseConfig.ExpectedBranch) }
}
else { Add-Status 'Git branch' 'NOT APPLICABLE' 'no .git directory' }

# ---------- 3. production baseline (authenticated, read-only HTTPS) -------------------------------------------------

$prodInfo = $null
$prodStatus = 'UNKNOWN'
try { $prodInfo = Get-AuthenticatedProductionManifest } catch { $prodInfo = $null }
if ($prodInfo) {
    Add-Status 'Production baseline' 'PASS' ("authenticated production version {0}" -f $prodInfo.Version)
    $prodStatus = 'PASS'
} else {
    Add-Status 'Production baseline' 'WARNING' 'production manifest could not be authenticated (network/TLS/signature); production version is UNKNOWN - nothing is assumed'
    $prodStatus = 'UNKNOWN'
}

# ---------- 4. candidate artifacts ----------------------------------------------------------------------------------

$targetVersion = $Version
if (-not $targetVersion) { $targetVersion = $state.pendingVersion }
if (-not $targetVersion) { $targetVersion = $csprojVersion }
if (-not $targetVersion) { $targetVersion = 'UNKNOWN' }

$candidateDir = Join-Path $workspace $targetVersion
if (-not (Test-Path -LiteralPath $candidateDir -PathType Container)) {
    Add-Status ("Candidate {0}" -f $targetVersion) 'PENDING' ("no prepared candidate at {0}; run Prepare-Release.ps1" -f $candidateDir)
}
else {
    $exeName = "{0}-{1}.exe" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
    $exePath = Join-Path $candidateDir $exeName
    $zipPath = Join-Path $candidateDir ("{0}-{1}-win-x64.zip" -f $ReleaseConfig.ExecutableBaseName, $targetVersion)
    $manifestPath = Join-Path $candidateDir 'latest.json'
    $sigPath = Join-Path $candidateDir 'latest.json.sig'

    foreach ($f in @($exePath, $zipPath, $manifestPath)) {
        if (Test-Path -LiteralPath $f -PathType Leaf) { Add-Status ("Artifact " + (Split-Path -Leaf $f)) 'PASS' ("{0:N0} bytes" -f (Get-Item -LiteralPath $f).Length) }
        else { Add-Status ("Artifact " + (Split-Path -Leaf $f)) 'FAIL' 'missing from the candidate directory' }
    }

    # version ordering vs production
    if ($prodStatus -eq 'PASS' -and (Compare-ReleaseVersion -Left $targetVersion -Right $prodInfo.Version) -gt 0) {
        Add-Status 'Version > production' 'PASS' ("{0} > {1}" -f $targetVersion, $prodInfo.Version)
    }
    elseif ($prodStatus -eq 'PASS') { Add-Status 'Version > production' 'FAIL' ("{0} is not newer than production {1}" -f $targetVersion, $prodInfo.Version) }
    else { Add-Status 'Version > production' 'UNKNOWN' 'production baseline unavailable' }

    # signature
    if ((Test-Path -LiteralPath $sigPath -PathType Leaf)) {
        & (Join-Path $PSScriptRoot 'Test-UpdateManifest.ps1') -ManifestPath $manifestPath -SignaturePath $sigPath -TrustKeyPath $ReleaseConfig.TrustKeyPath -ExpectedApplication $ReleaseConfig.AppName -TrustedHosts $ReleaseConfig.TrustedHosts | Out-Null
        if ($LASTEXITCODE -eq 0) { Add-Status 'Signature' 'PASS' 'RSA-PSS signature verifies against the production public trust key' }
        else { Add-Status 'Signature' 'FAIL' 'signature verification failed - candidate must NOT be staged' }
    }
    else { Add-Status 'Signature' 'PENDING' 'candidate is unsigned (Sign-PreparedRelease.ps1 is HUMAN-OPERATOR ONLY)' }

    # manifest contract
    if ((Test-Path -LiteralPath $manifestPath -PathType Leaf) -and (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        try {
            $m = ([System.IO.File]::ReadAllText($manifestPath)) | ConvertFrom-Json
            $problems = @()
            if ([string]$m.version -ne $targetVersion) { $problems += 'version mismatch' }
            if ((Test-Path -LiteralPath $exePath -PathType Leaf) -and [string]$m.sha256 -ne (Get-Sha256Hex $exePath)) { $problems += 'sha256 mismatch' }
            if ([long]$m.fileSize -ne (Get-Item -LiteralPath $exePath).Length) { $problems += 'fileSize mismatch' }
            $expectedUrl = $ReleaseConfig.DownloadUrlFormat.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $targetVersion)
            if ([string]$m.downloadUrl -ne $expectedUrl) { $problems += 'downloadUrl mismatch' }
            if ($problems.Count -eq 0) { Add-Status 'Manifest contract' 'PASS' 'version/sha256/fileSize/downloadUrl all consistent' }
            else { Add-Status 'Manifest contract' 'FAIL' ($problems -join '; ') }
        }
        catch { Add-Status 'Manifest contract' 'FAIL' $_.Exception.Message }

        # zip content contract: the ZIP must contain EXACTLY ONE file, named
        # ABDiskAnalyzer.exe (unversioned, stable across future releases), which must be
        # byte-identical to the standalone versioned exe.
        if ((Test-Path -LiteralPath $zipPath -PathType Leaf)) {
            $zipTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-status-zip-' + [Guid]::NewGuid().ToString('N'))
            try {
                New-Item -ItemType Directory -Path $zipTmp | Out-Null
                Expand-Archive -LiteralPath $zipPath -DestinationPath $zipTmp -Force
                $innerName = $ReleaseConfig.ExecutableBaseName + '.exe'
                $entries = @(Get-ChildItem -LiteralPath $zipTmp -Recurse -File)
                $extracted = Join-Path $zipTmp $innerName
                if ($entries.Count -eq 1 -and (Test-Path -LiteralPath $extracted -PathType Leaf) -and (Get-Sha256Hex $extracted) -eq (Get-Sha256Hex $exePath)) {
                    Add-Status 'ZIP byte-identity' 'PASS' ("ZIP contains exactly one file ({0}) byte-identical to the standalone exe" -f $innerName)
                } elseif ($entries.Count -ne 1) {
                    Add-Status 'ZIP byte-identity' 'FAIL' ("ZIP must contain exactly 1 entry ({0}); found {1}" -f $innerName, $entries.Count)
                } else { Add-Status 'ZIP byte-identity' 'FAIL' ("ZIP-embedded exe differs from the standalone exe, or has an unexpected name (expected {0})" -f $innerName) }
            }
            catch { Add-Status 'ZIP byte-identity' 'UNKNOWN' $_.Exception.Message }
            finally { try { Remove-Item -LiteralPath $zipTmp -Recurse -Force } catch { } }
        }
    }
}

# ---------- 5. summary ------------------------------------------------------------------------------------------

$failCount = @($rows | Where-Object { $_.Status -eq 'FAIL' }).Count
$warnCount = @($rows | Where-Object { $_.Status -eq 'WARNING' }).Count
$pendCount = @($rows | Where-Object { $_.Status -in @('PENDING', 'UNKNOWN') }).Count
Write-Host ''
Write-Host ("=== Summary: {0} rows | FAIL {1} | WARNING {2} | PENDING/UNKNOWN {3} ===" -f $rows.Count, $failCount, $warnCount, $pendCount)
if ($failCount -gt 0) { Write-Host 'Overall: FAIL (do not stage/publish until resolved.)' -ForegroundColor Red; exit 1 }
if ($pendCount -gt 0) { Write-Host 'Overall: PENDING (nothing has failed, but the release is not complete.)' -ForegroundColor Cyan; exit 0 }
Write-Host 'Overall: PASS' -ForegroundColor Green
Write-ReleaseLog -Tool 'get-release-status' -Message ("status: {0} rows, FAIL {1}, WARNING {2}, PENDING/UNKNOWN {3}" -f $rows.Count, $failCount, $warnCount, $pendCount)
exit 0