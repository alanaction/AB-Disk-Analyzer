<#
.SYNOPSIS
    Stages a SIGNED AB Disk Analyzer release candidate to the abservers.com staging
    area over OpenSSH SFTP (alias: abservers-deploy).

.DESCRIPTION
    Uploads EXACTLY three artifacts to /staging/disk-analyzer/ :
        ABDiskAnalyzer-<version>.exe
        latest.json
        latest.json.sig

    Safety design (all fail closed):
      * refuses to stage anything unless the local candidate is complete, SIGNED and
        the signature verifies against the production public trust key (Test-UpdateManifest.ps1);
      * refuses to stage a version that is not strictly newer than the authenticated
        production baseline;
      * uploads each artifact under a UNIQUE temporary name, verifies remote sizes,
        and only renames to final names after ALL three transfers succeeded;
      * the VALIDATE trigger file is created ONLY after all three final artifacts are
        verified in place; -Rehearse creates DEPLOY-DRYRUN instead; this script NEVER
        creates a production DEPLOY trigger;
      * SSH host identity verification is NEVER disabled (no -o options that weaken it);
        the operator's ~/.ssh/config must define the abservers-deploy alias with its
        known host key;
      * SFTP success proves TRANSFER only - this script never claims the server-side
        validation succeeded; after staging it reports the trigger state as PENDING and
        the operator must confirm the server validator outcome separately.

    NOTE: Claude must not run this against the production server without the explicit
    user authorization recorded for the staging step (see CLAUDE.md branch protection).

.EXAMPLE
    .\tools\Stage-Release.ps1 -Rehearse        # deployment rehearsal (DEPLOY-DRYRUN)
    .\tools\Stage-Release.ps1                   # staging upload (VALIDATE trigger)

    Exit codes: 0 = staged + trigger created (validation PENDING); 1 = refused/failed.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$Version = '',
    [switch]$Rehearse,

    # Isolation seams (tests use a stub sftp and temp workspace).
    [string]$Workspace = '',
    [string]$PendingStatePath = '',
    [string]$ProjectRoot = '',
    [string]$SftpPath = 'sftp',
    [string]$TrustKeyPath = '',
    [string]$ProductionManifestUrl = '',
    [string]$ProductionSignatureUrl = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

$toolName = 'stage-release'

function Fail-Stage([string]$Message) {
    Write-Host "[FAIL] $Message" -ForegroundColor Red
    Write-ReleaseLog -Tool $toolName -Message $Message -Level 'ERROR'
    exit 1
}

# ---------- resolve ------------------------------------------------------------------------

$effectiveRoot = $ReleaseConfig.ProjectRoot
if ($ProjectRoot) { $effectiveRoot = [System.IO.Path]::GetFullPath($ProjectRoot) }
$workspace = if ($Workspace) { [System.IO.Path]::GetFullPath($Workspace) } else { $ReleaseConfig.DeploymentWorkspace }
$statePath = if ($PendingStatePath) { [System.IO.Path]::GetFullPath($PendingStatePath) } else { $ReleaseConfig.PendingStatePath }
$trustKeyPath = if ($TrustKeyPath) { [System.IO.Path]::GetFullPath($TrustKeyPath) } else { $ReleaseConfig.TrustKeyPath }

$targetVersion = $Version
if (-not $targetVersion) {
    $targetVersion = (Read-PendingReleaseState -StatePath $statePath).pendingVersion
}
if (-not $targetVersion) {
    $csprojPath = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.VersionSourceRelPath))
    $targetVersion = (Get-CspROVersionFromProject -ProjectPath $csprojPath).Version
}
if (-not (Test-ReleaseVersionFormat -Version $targetVersion)) { Fail-Stage "cannot resolve a valid target version (got '$targetVersion')." }

$candidateDir = Join-Path $workspace $targetVersion
$exeName = "{0}-{1}.exe" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
$exeLocal = Join-Path $candidateDir $exeName
$manifestLocal = Join-Path $candidateDir 'latest.json'
$sigLocal = Join-Path $candidateDir 'latest.json.sig'
$remoteDir = $ReleaseConfig.RemoteStagingDir   # /staging/disk-analyzer/ (trailing slash)

Write-Host ("=== Staging {0} {1} ({2}) ===" -f $ReleaseConfig.AppName, $targetVersion, $(if ($Rehearse) { 'REHEARSAL' } else { 'STAGING' }))
Write-Host ("Candidate : {0}" -f $candidateDir)
Write-Host ("Remote    : {0}@{1}:{2}" -f '<ssh-alias>', $ReleaseConfig.SftpAlias, $remoteDir)

# ---------- preflight: complete, signed, verified candidate -------------------------------------------------

foreach ($f in @($exeLocal, $manifestLocal, $sigLocal)) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) {
        Fail-Stage "required candidate artifact missing: $f (run Prepare-Release.ps1 then Sign-PreparedRelease.ps1)."
    }
}

# Signature must verify against the production public trust key BEFORE anything is uploaded.
& (Join-Path $PSScriptRoot 'Test-UpdateManifest.ps1') -ManifestPath $manifestLocal -SignaturePath $sigLocal -TrustKeyPath $trustKeyPath -ExpectedApplication $ReleaseConfig.AppName -TrustedHosts $ReleaseConfig.TrustedHosts
if ($LASTEXITCODE -ne 0) { Fail-Stage 'candidate signature failed verification; refusing to stage.' }
Write-Host 'Signature verification: PASS' -ForegroundColor Green

# Manifest/exe consistency (version, sha256, fileSize, downloadUrl references the EXE).
try {
    $mJson = ([System.IO.File]::ReadAllText($manifestLocal)) | ConvertFrom-Json
    if ([string]$mJson.version -ne $targetVersion) { Fail-Stage 'manifest version mismatch.' }
    if ([string]$mJson.sha256 -ne (Get-Sha256Hex $exeLocal)) { Fail-Stage 'manifest sha256 does not match the staged exe.' }
    if ([long]$mJson.fileSize -ne (Get-Item -LiteralPath $exeLocal).Length) { Fail-Stage 'manifest fileSize does not match the staged exe.' }
    $expectedUrl = $ReleaseConfig.DownloadUrlFormat.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $targetVersion)
    if ([string]$mJson.downloadUrl -ne $expectedUrl) { Fail-Stage 'manifest downloadUrl does not match the configured EXE download URL.' }
    Write-Host 'Manifest/exe consistency: PASS' -ForegroundColor Green
}
catch { Fail-Stage "manifest validation failed: $($_.Exception.Message)" }

# Version must be strictly newer than the authenticated production baseline.
if ($ProductionManifestUrl -and $ProductionSignatureUrl) {
    $prodInfo = Get-AuthenticatedProductionManifest -ManifestUrl $ProductionManifestUrl -SignatureUrl $ProductionSignatureUrl -TrustKeyPath $ReleaseConfig.TrustKeyPath
}
else {
    $prodInfo = Get-AuthenticatedProductionManifest
}
if ($null -eq $prodInfo) {
    Fail-Stage 'production baseline could not be authenticated; staging is BLOCKED (never assume the production version).'
}
if ((Compare-ReleaseVersion -Left $targetVersion -Right $prodInfo.Version) -le 0) {
    Fail-Stage ("{0} is not newer than the authenticated production version {1}; refusing to stage." -f $targetVersion, $prodInfo.Version)
}
Write-Host ("Production baseline: {0} (authenticated)" -f $prodInfo.Version) -ForegroundColor Green

if (-not $PSCmdlet.ShouldProcess($remoteDir, 'Stage release artifacts to the server')) {
    Write-Host 'WhatIf: all preflight checks passed; no artifacts would be uploaded and no trigger created.'
    exit 0
}

# ---------- sftp batch transfer ----------------------------------------------------------------------------------

$guid = [Guid]::NewGuid().ToString('N')
$artifacts = @(
    [pscustomobject]@{ Local = $exeLocal;     Final = $exeName;          Remote = ($remoteDir + $exeName) },
    [pscustomobject]@{ Local = $manifestLocal; Final = 'latest.json';    Remote = ($remoteDir + 'latest.json') },
    [pscustomobject]@{ Local = $sigLocal;      Final = 'latest.json.sig'; Remote = ($remoteDir + 'latest.json.sig') }
)

function Invoke-SftpBatch([string[]]$Lines, [string]$What) {
    $batch = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-sftp-' + [Guid]::NewGuid().ToString('N') + '.txt')
    try {
        # ASCII batch file; remote paths are quoted by the caller where needed.
        $lines | ForEach-Object { $_ } | Set-Content -LiteralPath $batch -Encoding ascii
        Write-Host ("sftp ({0}) ..." -f $What)
        & $SftpPath -b $batch ("{0}:" -f $ReleaseConfig.SftpAlias) 2>&1 | ForEach-Object { Write-Host ("  " + $_) }
        $code = $LASTEXITCODE
        Write-ReleaseLog -Tool $toolName -Message ("sftp batch '{0}': exit {1}" -f $What, $code)
        return $code
    }
    finally { try { Remove-Item -LiteralPath $batch -Force } catch { } }
}

# Stage 1: upload each artifact under a UNIQUE temporary name (never clobber finals directly).
$uploads = @()
foreach ($a in $artifacts) {
    $tmpName = $a.Final + '.upload-' + $guid
    $lines = @('put "{0}" "{1}"' -f $a.Local, ($remoteDir + $tmpName))
    $code = Invoke-SftpBatch -Lines $lines -What ("upload " + $a.Final)
    if ($code -ne 0) { Fail-Stage ("SFTP upload failed for {0} (exit {1}); no final names were touched." -f $a.Final, $code) }
    $uploads += [pscustomobject]@{ Local = $a; Tmp = $tmpName }
}
Write-Host 'All three artifacts uploaded under unique temporary names.' -ForegroundColor Green

# Stage 2: verify remote sizes before renaming (explicit ls -l per temp file;
# remote glob support varies by server, so nothing is assumed; UNKNOWN never counts as success).
$verifyLines = @()
foreach ($u in $uploads) { $verifyLines += ('ls -l "{0}"' -f ($remoteDir + $u.Tmp)) }
$verifyBatch = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-sftp-ls-' + [Guid]::NewGuid().ToString('N') + '.txt')
try {
    $verifyLines | Set-Content -LiteralPath $verifyBatch -Encoding ascii
    $lsOut = & $SftpPath -b $verifyBatch ("{0}:" -f $ReleaseConfig.SftpAlias) 2>&1
    $lsExit = $LASTEXITCODE
}
finally { try { Remove-Item -LiteralPath $verifyBatch -Force } catch { } }
if ($lsExit -ne 0) { Fail-Stage "remote verification listing failed (exit $lsExit); temporary uploads left in place for inspection." }

$allVerified = $true
foreach ($u in $uploads) {
    $localSize = (Get-Item -LiteralPath $u.Local.Local).Length
    $line = @($lsOut | Where-Object { "$_" -match [regex]::Escape($u.Tmp) } | Select-Object -First 1)
    if ($line.Count -eq 0) { Write-Host ("  [UNKNOWN] remote listing did not show {0}" -f $u.Tmp) -ForegroundColor Yellow; $allVerified = $false; continue }
    # OpenSSH ls -l layout: perms links owner group size month day time name -> size is token 4.
    $tokens = @($line[0].ToString() -split '\s+' | Where-Object { $_ -ne '' })
    $remoteSize = -1
    if ($tokens.Count -ge 5 -and $tokens[4] -match '^\d+$') { $remoteSize = [long]$tokens[4] }
    if ($remoteSize -ne $localSize) {
        Write-Host ("  [MISMATCH/UNKNOWN] {0}: remote {1} vs local {2} bytes" -f $u.Tmp, $remoteSize, $localSize) -ForegroundColor Red
        $allVerified = $false
    }
}
if (-not $allVerified) { Fail-Stage 'remote size verification failed or was UNKNOWN; refusing to rename to final names or create any trigger.' }
Write-Host 'Remote size verification: PASS (all three artifacts)' -ForegroundColor Green

# Stage 3: rename temporary -> final (OpenSSH sftp rename fails if the target exists,
# which is the desired no-clobber behaviour).
$renameLines = @()
foreach ($u in $uploads) { $renameLines += ('rename "{0}" "{1}"' -f ($remoteDir + $u.Tmp), ($remoteDir + $u.Local.Final)) }
$code = Invoke-SftpBatch -Lines $renameLines -What 'rename to final names'
if ($code -ne 0) { Fail-Stage "remote rename failed (exit $code); temporary uploads remain - inspect /staging/disk-analyzer/ before retrying." }

# Stage 4: confirm finals are in place, then create the trigger (VALIDATE or DEPLOY-DRYRUN).
$finalLines = @()
foreach ($a in $artifacts) { $finalLines += ('ls -l "{0}"' -f $a.Remote) }
$finalBatch = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-sftp-final-' + [Guid]::NewGuid().ToString('N') + '.txt')
try {
    $finalLines | Set-Content -LiteralPath $finalBatch -Encoding ascii
    $finalOut = & $SftpPath -b $finalBatch ("{0}:" -f $ReleaseConfig.SftpAlias) 2>&1
    $finalExit = $LASTEXITCODE
}
finally { try { Remove-Item -LiteralPath $finalBatch -Force } catch { } }
if ($finalExit -ne 0) { Fail-Stage "final listing failed (exit $finalExit); trigger NOT created." }

$finalsOk = $true
foreach ($a in $artifacts) {
    $found = @($finalOut | Where-Object { $_ -match [regex]::Escape($a.Final) }).Count
    if ($found -lt 1) { Write-Host ("  [MISSING] {0}" -f $a.Final) -ForegroundColor Red; $finalsOk = $false }
}
if (-not $finalsOk) { Fail-Stage 'one or more final artifacts were not confirmed in place; trigger NOT created.' }

# Trigger file: DEPLOY-DRYRUN for rehearsal, VALIDATE for staging; NEVER 'DEPLOY'.
$triggerName = if ($Rehearse) { $ReleaseConfig.RehearseTriggerFile } else { $ReleaseConfig.ValidateTriggerFile }
if ($triggerName -eq 'DEPLOY') { Fail-Stage 'internal error: trigger name must never be DEPLOY.' }
# Publication authorization hash = SHA-256 of the EXACT signed latest.json bytes (server contract).
$triggerContent = ('{0}  {1}' -f (Get-Sha256Hex $manifestLocal), $targetVersion)
$triggerLocal = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-trigger-' + [Guid]::NewGuid().ToString('N') + '.txt')
try {
    Write-TextNoBom -Path $triggerLocal -Text $triggerContent
    $triggerTmp = $triggerName + '.upload-' + $guid
    $code = Invoke-SftpBatch -Lines @('put "{0}" "{1}"' -f $triggerLocal, ($remoteDir + $triggerTmp)) -What 'trigger upload'
    if ($code -ne 0) { Fail-Stage "trigger upload failed (exit $code); artifacts are staged but the trigger was NOT created." }
    $code = Invoke-SftpBatch -Lines @('rename "{0}" "{1}"' -f ($remoteDir + $triggerTmp), ($remoteDir + $triggerName)) -What 'trigger rename'
    if ($code -ne 0) { Fail-Stage "trigger rename failed (exit $code); artifacts are staged but the trigger was NOT confirmed." }
}
finally { try { Remove-Item -LiteralPath $triggerLocal -Force } catch { } }

Write-Host ''
Write-Host ("=== Staged {0} {1} -> {2} ; trigger '{3}' created ===" -f $ReleaseConfig.AppName, $targetVersion, $remoteDir, $triggerName) -ForegroundColor Green
Write-Host 'IMPORTANT: SFTP success proves TRANSFER only. The server-side validation outcome is'
Write-Host 'PENDING - confirm it on the server (validator logs / publication status) before any'
Write-Host 'further step. This script never claims the validation succeeded.' -ForegroundColor Yellow
Write-ReleaseLog -Tool $toolName -Message ("staged {0}; trigger={1}; validation=PENDING" -f $targetVersion, $triggerName)
exit 0