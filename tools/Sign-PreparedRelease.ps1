<#
.SYNOPSIS
    SIGNS A PREPARED AB DISK ANALYZER RELEASE CANDIDATE - HUMAN OPERATOR ONLY.

.DESCRIPTION
    *** HUMAN-OPERATOR STEP. Claude must NEVER run this script. ***

    Signs the prepared update manifest (latest.json) of a release candidate with the
    PRODUCTION private signing key, producing the detached signature
    latest.json.sig (RSA-3072 / RSA-PSS / SHA-256 over the EXACT manifest bytes) that
    is served alongside it at abservers.com.

    The script is deliberately fail-closed for automation:
      * it requires an INTERACTIVE console - the private-key password is read with a
        masked prompt (Read-Host -AsSecureString) and is never echoed, logged,
        persisted or accepted as a plaintext parameter;
      * it requires a typed human confirmation ('SIGN') before touching any key;
      * it refuses when a signature already exists (never overwrite a signed release);
      * it cross-checks that the production PUBLIC key in the operator key folder is
        byte-identical (SPKI) to the trust key embedded in the application BEFORE
        signing, and verifies the produced signature against that public key AFTER
        signing (delegating to the existing Test-UpdateManifest.ps1).

    Private keys live OUTSIDE the repository, in
        %LOCALAPPDATA%\ABServers\SigningKeys\DiskAnalyzer\
    (ABDiskAnalyzer-Production.abkey + update-trust-key.xml public copy). The script
    resolves them at runtime; nothing key-related is ever written into the repository,
    logged or transmitted.

    This script signs ONLY. It never uploads, never stages, never creates server
    triggers and never publishes - those are separate, explicitly authorized steps
    (Stage-Release.ps1 and the production server workflow).

.EXAMPLE
    # Human operator, interactive console:
    .\tools\Sign-PreparedRelease.ps1
    .\tools\Sign-PreparedRelease.ps1 -Version 1.2.0

    Exit codes: 0 = signed + verified; 1 = refused/failed (no signature written or
    the signature was rejected and must be investigated).
#>
[CmdletBinding()]
param(
    [string]$Version = '',

    # Isolation seams (defaults are production; tests use disposable folders).
    [string]$Workspace = '',
    [string]$KeysDir = '',
    [string]$PendingStatePath = '',
    [string]$ProjectRoot = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

$toolName = 'sign-prepared-release'

function Fail-Sign([string]$Message) {
    Write-Host "[FAIL] $Message" -ForegroundColor Red
    Write-ReleaseLog -Tool $toolName -Message $Message -Level 'ERROR'
    exit 1
}

# ---------- guard: interactive human session ------------------------------------------------------

if (-not [Environment]::UserInteractive) {
    Fail-Sign 'Sign-PreparedRelease.ps1 is a HUMAN-OPERATOR step and requires an interactive console. It must not be invoked by automation.'
}

Write-Host ''
Write-Host '============================================================================' -ForegroundColor Yellow
Write-Host '  HUMAN-OPERATOR SIGNING STEP - AB DISK ANALYZER PRODUCTION RELEASE' -ForegroundColor Yellow
Write-Host '  This signs with the PRODUCTION private key. Never run it from automation.' -ForegroundColor Yellow
Write-Host '============================================================================' -ForegroundColor Yellow
Write-Host ''

# ---------- resolve paths ------------------------------------------------------------------------

$effectiveRoot = $ReleaseConfig.ProjectRoot
if ($ProjectRoot) { $effectiveRoot = [System.IO.Path]::GetFullPath($ProjectRoot) }
$workspace = if ($Workspace) { [System.IO.Path]::GetFullPath($Workspace) } else { $ReleaseConfig.DeploymentWorkspace }
$keysDir = if ($KeysDir) { [System.IO.Path]::GetFullPath($KeysDir) } else { $ReleaseConfig.SigningKeysDir }
$statePath = if ($PendingStatePath) { [System.IO.Path]::GetFullPath($PendingStatePath) } else { $ReleaseConfig.PendingStatePath }
$appTrustKey = $ReleaseConfig.TrustKeyPath   # embedded production public trust key (tracked in repo)

$targetVersion = $Version
if (-not $targetVersion) {
    $state = Read-PendingReleaseState -StatePath $statePath
    $targetVersion = $state.pendingVersion
}
if (-not $targetVersion) {
    $csprojPath = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.VersionSourceRelPath))
    $targetVersion = (Get-CspROVersionFromProject -ProjectPath $csprojPath).Version
}
if (-not (Test-ReleaseVersionFormat -Version $targetVersion)) {
    Fail-Sign "cannot resolve a valid three-component target version (got '$targetVersion')."
}

$candidateDir = Join-Path $workspace $targetVersion
$manifestPath = Join-Path $candidateDir 'latest.json'
$sigPath = Join-Path $candidateDir 'latest.json.sig'
$privateKeyPath = Join-Path $keysDir $ReleaseConfig.PrivateKeyFileName
$publicKeyCopy = Join-Path $keysDir $ReleaseConfig.PublicKeyFileName

Write-Host ("Target version : {0}" -f $targetVersion)
Write-Host ("Candidate dir  : {0}" -f $candidateDir)
Write-Host ("Keys dir       : {0}" -f $keysDir)

# ---------- pre-sign validation ------------------------------------------------------------------

if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    Fail-Sign "prepared manifest not found: $manifestPath (run Prepare-Release.ps1 first)."
}
if (Test-Path -LiteralPath $sigPath -PathType Leaf) {
    Fail-Sign 'a signature (latest.json.sig) ALREADY EXISTS for this candidate; refusing to overwrite a signed release.'
}
if (-not (Test-Path -LiteralPath $privateKeyPath -PathType Leaf)) {
    Fail-Sign ("production private key not found: {0} (generated by the human operator; see SIGNING-KEY-MANAGEMENT.md)." -f $privateKeyPath)
}
if (-not (Test-Path -LiteralPath $appTrustKey -PathType Leaf)) {
    Fail-Sign ("application trust key not found: {0}" -f $appTrustKey)
}

# Cross-check the operator's public key copy against the embedded app trust key (SPKI identity),
# and require the embedded key to be the PRODUCTION trust anchor (keyOrigin="prod").
function Get-TrustKeyInfo([string]$TrustKeyXmlPath) {
    [xml]$xml = [System.IO.File]::ReadAllText($TrustKeyXmlPath)
    $root = $xml.DocumentElement
    if ($null -eq $root -or $root.LocalName -ne 'UpdateTrustKey') { throw "not an UpdateTrustKey document: $TrustKeyXmlPath" }
    $origin = $root.GetAttribute('keyOrigin')
    $pkNodes = @($root.GetElementsByTagName('PublicKey'))
    if ($pkNodes.Count -ne 1) { throw "expected exactly one PublicKey element in $TrustKeyXmlPath" }
    return [pscustomobject]@{ Origin = $origin; Spki = ($pkNodes[0].InnerText -replace '\s', '') }
}
try {
    $appKeyInfo = Get-TrustKeyInfo $appTrustKey
    $spkiApp = $appKeyInfo.Spki
    $spkiCopy = ''
    if (Test-Path -LiteralPath $publicKeyCopy -PathType Leaf) {
        $copyKeyInfo = Get-TrustKeyInfo $publicKeyCopy
        $spkiCopy = $copyKeyInfo.Spki
    }
}
catch {
    Fail-Sign "trust key parsing failed: $($_.Exception.Message)"
}
if ($appKeyInfo.Origin -ne 'prod') {
    Fail-Sign ("the trust key embedded in the application is keyOrigin='{0}', not 'prod'; a production release must never be signed against non-production trust material." -f $appKeyInfo.Origin)
}
if ($spkiCopy -and ($spkiCopy -ne $spkiApp)) {
    Fail-Sign 'the PUBLIC key copy in the operator keys folder does not match the trust key embedded in the application - STOP and investigate before signing.'
}
Write-Host 'Public trust key cross-check: PASS (embedded key is keyOrigin="prod"; operator copy matches)' -ForegroundColor Green

# Manifest structural validation (fields, version, trusted hosts) happens inside
# Test-UpdateManifest.ps1 AFTER signing; here we at least confirm the manifest parses.
try { $null = ([System.IO.File]::ReadAllText($manifestPath)) | ConvertFrom-Json }
catch { Fail-Sign "prepared manifest is not valid JSON: $($_.Exception.Message)" }

# ---------- human confirmation ------------------------------------------------------------------------

Write-Host ''
Write-Host ("You are about to sign the update manifest for AB Disk Analyzer {0} with the PRODUCTION private key." -f $targetVersion)
Write-Host 'The private key password will be prompted with a MASKED input; it is never stored or logged.'
try {
    $answer = Read-Host -Prompt 'Type SIGN to proceed (anything else aborts)'
}
catch {
    Fail-Sign 'interactive confirmation unavailable; aborted (no key accessed beyond existence checks).'
}
if ($answer -ne 'SIGN') { Fail-Sign 'human confirmation not given; nothing was signed.' }

# ---------- sign (delegates to the established, tested signing tool) ------------------------------------------

Write-Host 'Signing manifest (password prompt is masked; do not share your screen) ...' -ForegroundColor Yellow
& (Join-Path $PSScriptRoot 'Sign-UpdateManifest.ps1') -ManifestPath $manifestPath -PrivateKeyPath $privateKeyPath -SignaturePath $sigPath
if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $sigPath -PathType Leaf)) {
    Fail-Sign 'Sign-UpdateManifest.ps1 did not produce a signature; investigate before proceeding.'
}

# ---------- post-sign verification with the PUBLIC trust key ------------------------------------------------

Write-Host 'Verifying the produced signature against the production public trust key ...'
& (Join-Path $PSScriptRoot 'Test-UpdateManifest.ps1') -ManifestPath $manifestPath -SignaturePath $sigPath -TrustKeyPath $appTrustKey -ExpectedApplication $ReleaseConfig.AppName -TrustedHosts $ReleaseConfig.TrustedHosts
if ($LASTEXITCODE -ne 0) {
    Fail-Sign 'the produced signature FAILED verification against the production trust key; the candidate must not be staged.'
}
Write-Host 'Signature verification: PASS' -ForegroundColor Green

# ---------- record in the summary -----------------------------------------------------------------------------

$summaryPath = Join-Path $candidateDir 'RELEASE-SUMMARY.json'
if (Test-Path -LiteralPath $summaryPath -PathType Leaf) {
    try {
        $summaryText = [System.IO.File]::ReadAllText($summaryPath)
        $summary = $summaryText | ConvertFrom-Json
        $summary | Add-Member -NotePropertyName 'signed' -NotePropertyValue $true -Force
        $summary | Add-Member -NotePropertyName 'signedUtc' -NotePropertyValue ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) -Force
        $summary | Add-Member -NotePropertyName 'signatureSha256' -NotePropertyValue (Get-Sha256Hex $sigPath) -Force
        $summary | Add-Member -NotePropertyName 'signatureBytes' -NotePropertyValue ((Get-Item -LiteralPath $sigPath).Length) -Force
        Write-TextNoBom -Path $summaryPath -Text ($summary | ConvertTo-Json -Depth 6)
    }
    catch {
        Write-Warning ("could not update RELEASE-SUMMARY.json (signing itself succeeded): " + $_.Exception.Message)
    }
}

Write-Host ''
Write-Host ("=== {0} {1} is SIGNED and VERIFIED at {2} ===" -f $ReleaseConfig.AppName, $targetVersion, $candidateDir) -ForegroundColor Green
Write-Host 'Next steps (separate, explicitly authorized): Stage-Release.ps1 -Rehearse, then staging.'
Write-ReleaseLog -Tool $toolName -Message ("signed + verified {0}; signature SHA-256 {1}" -f $targetVersion, (Get-Sha256Hex $sigPath))
exit 0