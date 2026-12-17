<#
.SYNOPSIS
    Semantic version manager for AB Disk Analyzer (MAJOR.MINOR.PATCH).

.DESCRIPTION
    Applies the project's semantic versioning policy (VERSIONING.md):

      * the AUTHORITATIVE version source is src\ABDiskAnalyzer\ABDiskAnalyzer.csproj
        (<Version>, <FileVersion>, <AssemblyVersion>), kept in sync with the
        app.manifest assemblyIdentity;
      * the baseline is the AUTHENTICATED production version - the production update
        manifest is fetched over HTTPS and its RSA-PSS signature is verified BEFORE
        its version field is trusted (Get-AuthenticatedProductionManifest);
      * cumulative pending change classifications are persisted in
        tools\pending-release.json (committed to Git) so decisions survive sessions
        and context compaction;
      * the pending version is the HIGHEST applicable classification since the last
        public release; it is never incremented per-commit, never downgraded, and an
        already-published version is never reused.

    Classification values: None (no increment), Patch, Minor, Major (requires explicit
    human approval), Auto (use the recorded cumulative classification), or an explicit
    -TargetVersion.

    Version files are edited byte-preservingly (encoding and line endings kept); a
    failure part-way through restores the previous contents of every touched file.

.EXAMPLE
    .\tools\Update-Version.ps1 -ChangeType Patch
    .\tools\Update-Version.ps1 -ChangeType Minor
    .\tools\Update-Version.ps1 -ChangeType Auto -WhatIf
    .\tools\Update-Version.ps1 -VerifyOnly
    .\tools\Update-Version.ps1 -TargetVersion 1.3.0

    Exit codes: 0 = success or intentional no-op; 1 = refused/failed (nothing applied).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet('Auto', 'Patch', 'Minor', 'Major', 'None')]
    [string]$ChangeType = 'Auto',

    [string]$TargetVersion = '',

    [switch]$VerifyOnly,

    # --- test/isolation seams (defaults are the real project; tests point these at temp dirs) ---
    [string]$ProjectRoot = '',
    [string]$PendingStatePath = '',
    [string]$TrustKeyPath = '',
    [string]$ProductionManifestUrl = '',
    [string]$ProductionSignatureUrl = '',

    # Non-interactive approval for MAJOR increments (an interactive prompt is used otherwise;
    # a MAJOR increment is never applied without either this switch or a typed approval).
    [switch]$ConfirmMajor
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

# ---------- helper: byte-preserving file edit (defined before first use) -------------------------

function Set-FileTextPreservingEncoding {
    <#
        Applies a text transformation to a file, preserving its encoding (BOM or no
        BOM) and line endings. The transform receives the decoded text (BOM stripped)
        and returns the new text; CRLF/LF survive untouched because only matched
        substrings are replaced.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][scriptblock]$Transform
    )
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $enc = New-Object System.Text.UTF8Encoding($false)
    $text = $enc.GetString($bytes)
    if ($hasBom -and $text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    $newText = & $Transform $text
    $outEnc = New-Object System.Text.UTF8Encoding($hasBom)
    [System.IO.File]::WriteAllText($Path, $newText, $outEnc)
}

# ---------- resolve effective paths --------------------------------------------------------

$effectiveRoot = $ReleaseConfig.ProjectRoot
if ($ProjectRoot) { $effectiveRoot = [System.IO.Path]::GetFullPath($ProjectRoot) }

$csprojPath    = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.VersionSourceRelPath))
$manifestPath  = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.AppManifestRelPath))
$statePath     = if ($PendingStatePath) { [System.IO.Path]::GetFullPath($PendingStatePath) } else { $ReleaseConfig.PendingStatePath }
$trustKey      = if ($TrustKeyPath) { [System.IO.Path]::GetFullPath($TrustKeyPath) } else { $ReleaseConfig.TrustKeyPath }
$prodManifestUrl = if ($ProductionManifestUrl) { $ProductionManifestUrl } else { $ReleaseConfig.ProductionManifestUrl }
$prodSigUrl      = if ($ProductionSignatureUrl) { $ProductionSignatureUrl } else { $ReleaseConfig.ProductionSignatureUrl }
$toolName = 'update-version'

function Fail-Version([string]$Message) {
    Write-Host "[FAIL] $Message" -ForegroundColor Red
    Write-ReleaseLog -Tool $toolName -Message $Message -Level 'ERROR'
    exit 1
}

# ---------- 1. current development version (authoritative source) ------------------------------

if (-not (Test-Path -LiteralPath $csprojPath -PathType Leaf)) {
    Fail-Version "version source not found: $csprojPath"
}
$projVersion = $null
try {
    $projVersion = Get-CspROVersionFromProject -ProjectPath $csprojPath
}
catch {
    Fail-Version "project version metadata is inconsistent: $($_.Exception.Message)"
}
$devVersion = $projVersion.Version
Write-Host ("Current development version : {0}" -f $devVersion)

$appManifestVersion = $null
try { $appManifestVersion = Get-AppManifestAssemblyVersion -ManifestPath $manifestPath }
catch { Fail-Version "app.manifest: $($_.Exception.Message)" }
$expectedFour = ($devVersion -split '\.')[0..2] -join '.'
$manifestOk = ($appManifestVersion -eq ($expectedFour + '.0'))
if (-not $manifestOk) {
    Fail-Version ("app.manifest assemblyIdentity version '{0}' is inconsistent with csproj version '{1}' (expected '{2}.0'). Fix before proceeding." -f $appManifestVersion, $devVersion, $expectedFour)
}
Write-Host 'Version consistency (csproj <-> app.manifest) : PASS'

# ---------- 2. authenticated production baseline ------------------------------------------------

$state = Read-PendingReleaseState -StatePath $statePath
$prodInfo = $null
$baselineAuthenticated = $false
try {
    $prodInfo = Get-AuthenticatedProductionManifest -ManifestUrl $prodManifestUrl -SignatureUrl $prodSigUrl -TrustKeyPath $trustKey
}
catch {
    Write-Host "[WARNING] production manifest authentication raised: $($_.Exception.Message)" -ForegroundColor Yellow
}
if ($null -ne $prodInfo) {
    $baselineAuthenticated = $true
    $baselineVersion = $prodInfo.Version
    if (-not (Test-ReleaseVersionFormat -Version $baselineVersion)) {
        Fail-Version "the authenticated production manifest reports a non-three-component version: '$baselineVersion'"
    }
    Write-Host ("Authenticated production version : {0} (signature verified)" -f $baselineVersion) -ForegroundColor Green
}
else {
    $baselineVersion = ''
    if ($state.baselineProductionVersion) { $baselineVersion = $state.baselineProductionVersion }
    Write-Host '[WARNING] production manifest could not be authenticated; using the recorded pending-state baseline (informational only).' -ForegroundColor Yellow
    Write-Host '[WARNING] production release preparation is BLOCKED while the production baseline cannot be authenticated.' -ForegroundColor Yellow
}

# ---------- 3. classification handling ----------------------------------------------------------

$rankOrder = @{ 'none' = 0; 'patch' = 1; 'minor' = 2; 'major' = 3 }
function Get-ClassificationRank([string]$Value) {
    if ($null -eq $Value) { return 0 }
    $key = $Value.Trim().ToLowerInvariant()
    if ($rankOrder.ContainsKey($key)) { return $rankOrder[$key] }
    return 0
}

$recorded = if ($state.classification) { $state.classification.ToString().ToLowerInvariant() } else { 'none' }
$requested = $ChangeType.ToLowerInvariant()

# Merge: the pending classification is the HIGHEST of recorded and requested (rule 7),
# except an explicit target version, which replaces the classification outright.
$effective = $recorded
if ($requested -ne 'none' -and $requested -ne 'auto') {
    if ((Get-ClassificationRank $requested) -gt (Get-ClassificationRank $effective)) { $effective = $requested }
}

$majorAuthorized = $false
if ($effective -eq 'major') {
    if ($ConfirmMajor) {
        $majorAuthorized = $true
    }
    else {
        Write-Host ''
        Write-Host 'A MAJOR version increment requires explicit human approval.' -ForegroundColor Yellow
        Write-Host 'It signals BREAKING changes (settings/snapshot/CLI incompatibility or removed functionality).' -ForegroundColor Yellow
        try {
            $answer = Read-Host -Prompt 'Type APPROVE to authorize the MAJOR increment (anything else cancels)'
        }
        catch {
            $answer = ''
        }
        if ($answer -ne 'APPROVE') {
            Fail-Version 'MAJOR increment not authorized; version unchanged.'
        }
        $majorAuthorized = $true
    }
}
if ($requested -eq 'major' -and -not $majorAuthorized) { Fail-Version 'MAJOR increment not authorized.' }

# ---------- 4. compute the proposed version --------------------------------------------------------

$proposed = $devVersion
$reason = ''
$applyClassification = $effective

if ($TargetVersion) {
    # Explicit, operator-requested target (policy rule 14: respect valid requests).
    if (-not (Test-ReleaseVersionFormat -Version $TargetVersion)) {
        Fail-Version "-TargetVersion '$TargetVersion' is not a valid three-component MAJOR.MINOR.PATCH version."
    }
    $cmpDev = Compare-ReleaseVersion -Left $TargetVersion -Right $devVersion
    if ($cmpDev -lt 0) {
        Fail-Version ("target version {0} would DOWNGRADE the current development version {1}; refusing." -f $TargetVersion, $devVersion)
    }
    if ($baselineAuthenticated) {
        $cmpBase = Compare-ReleaseVersion -Left $TargetVersion -Right $baselineVersion
        if ($cmpBase -le 0) {
            Fail-Version ("target version {0} is not newer than the authenticated production version {1}; refusing (never reuse/re-release a published version)." -f $TargetVersion, $baselineVersion)
        }
    }
    elseif ($state.baselineProductionVersion -and (Compare-ReleaseVersion -Left $TargetVersion -Right $state.baselineProductionVersion) -le 0) {
        Fail-Version ("target version {0} is not newer than the recorded baseline {1}; refusing." -f $TargetVersion, $state.baselineProductionVersion)
    }
    $proposed = $TargetVersion
    $applyClassification = 'explicit-target'
    $reason = "operator requested target version $TargetVersion"
}
elseif ($baselineAuthenticated -or $state.baselineProductionVersion) {
    $base = if ($baselineAuthenticated) { $baselineVersion } else { $state.baselineProductionVersion }
    $segments = ConvertTo-VersionSegments -Version $base
    switch ($effective) {
        'patch' { $segments[2] = $segments[2] + 1; $reason = "PATCH increment (bug-fix/security/reliability classification) relative to baseline $base" }
        'minor' { $segments[1] = $segments[1] + 1; $segments[2] = 0; $reason = "MINOR increment (new user-facing functionality) relative to baseline $base" }
        'major' { $segments[0] = $segments[0] + 1; $segments[1] = 0; $segments[2] = 0; $reason = "MAJOR increment (BREAKING change; human-approved) relative to baseline $base" }
        default { $reason = 'no version-increment classification applies (documentation/tooling/internal-only changes)'; }
    }
    $candidate = ($segments -join '.')
    # Never downgrade: keep the highest known development version (rules 8-11).
    if ((Compare-ReleaseVersion -Left $candidate -Right $devVersion) -ge 0) {
        $proposed = $candidate
    }
    else {
        $proposed = $devVersion
        $reason += (" (candidate {0} is below the current development version {1}; retained)" -f $candidate, $devVersion)
    }
    if ($effective -eq 'none' -and $recorded -eq 'none') {
        $reason = 'documentation/tooling/internal-only change; no version increment required'
    }
}
else {
    $reason = 'no authenticated or recorded production baseline; current version preserved (rule: never invent a production version)'
}

# Auto with nothing recorded yet: explain the uncertainty and preserve (policy requirement).
if ($ChangeType -eq 'Auto' -and $recorded -eq 'none' -and -not $TargetVersion) {
    Write-Host '[NOTE] automatic classification found no recorded pending change classification.' -ForegroundColor Yellow
    Write-Host '[NOTE] filename inspection alone cannot determine semantic classification; Claude must classify user-facing changes explicitly (-ChangeType Patch|Minor|Major|None) and the decision is then persisted.' -ForegroundColor Yellow
}

# ---------- 5. report + apply --------------------------------------------------------------------

Write-Host ("Pending change classification : {0} (recorded: {1}, requested: {2})" -f $applyClassification, $recorded, $requested)
Write-Host ("Proposed application version  : {0}" -f $proposed)
Write-Host ("Reason                       : {0}" -f $reason)

$changed = ($proposed -ne $devVersion)

if ($VerifyOnly) {
    Write-Host 'Verify-only mode: no files modified.'
    Write-ReleaseLog -Tool $toolName -Message ("verify-only: dev={0} proposed={1} baseline={2} authenticated={3} classification={4}" -f $devVersion, $proposed, $baselineVersion, $baselineAuthenticated, $applyClassification)
    exit 0
}

if (-not $changed) {
    Write-Host 'No version change required (current development version already accommodates the pending changes).'
    Write-ReleaseLog -Tool $toolName -Message ("no-op: version retained at {0}; classification={1}" -f $devVersion, $applyClassification)
    exit 0
}

$newFour = ($proposed -split '\.')[0..2] -join '.'
Write-Host ("Files requiring modification  : {0}; {1}; {2}" -f $csprojPath, $manifestPath, $statePath)

if (-not $PSCmdlet.ShouldProcess("$proposed (from $devVersion)", 'Apply semantic version update')) {
    Write-Host 'WhatIf: no changes applied.'
    exit 0
}

# Byte-preserving edit with rollback: snapshot both files, apply, verify, restore on failure.
$csprojBytes = [System.IO.File]::ReadAllBytes($csprojPath)
$manifestBytes = [System.IO.File]::ReadAllBytes($manifestPath)
try {
    Set-FileTextPreservingEncoding -Path $csprojPath -Transform {
        param($text)
        $text = [regex]::Replace($text, '(<Version>)[^<]*(</Version>)', ('${1}' + $proposed + '${2}'))
        $text = [regex]::Replace($text, '(<FileVersion>)[^<]*(</FileVersion>)', ('${1}' + $newFour + '.0${2}'))
        $text = [regex]::Replace($text, '(<AssemblyVersion>)[^<]*(</AssemblyVersion>)', ('${1}' + $newFour + '.0${2}'))
        return $text
    }
    Set-FileTextPreservingEncoding -Path $manifestPath -Transform {
        param($text)
        return [regex]::Replace($text, '(<assemblyIdentity\s+version=")[^"]*(")', ('${1}' + $newFour + '.0${2}'))
    }

    # Post-apply verification (fail closed, restore on any mismatch).
    $verify = Get-CspROVersionFromProject -ProjectPath $csprojPath
    $verifyManifest = Get-AppManifestAssemblyVersion -ManifestPath $manifestPath
    if ($verify.Version -ne $proposed -or $verifyManifest -ne ($newFour + '.0')) {
        throw "post-apply verification failed (csproj='$($verify.Version)', manifest='$verifyManifest', expected '$proposed'/'$newFour.0')"
    }
}
catch {
    [System.IO.File]::WriteAllBytes($csprojPath, $csprojBytes)
    [System.IO.File]::WriteAllBytes($manifestPath, $manifestBytes)
    Fail-Version "version update failed and previous file contents were restored: $($_.Exception.Message)"
}

# Persist the classification decision (cumulative, highest-wins).
$newState = [pscustomobject]@{
    schemaVersion              = 1
    pendingVersion             = $proposed
    classification             = $applyClassification
    baselineProductionVersion  = $(if ($baselineAuthenticated) { $baselineVersion } else { $state.baselineProductionVersion })
    lastUpdatedUtc             = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    notes                      = ("Update-Version applied {0}: {1}" -f $devVersion, $reason)
}
try {
    Write-PendingReleaseState -State $newState -StatePath $statePath
}
catch {
    # Roll back the version files too - a partially applied update must not persist.
    [System.IO.File]::WriteAllBytes($csprojPath, $csprojBytes)
    [System.IO.File]::WriteAllBytes($manifestPath, $manifestBytes)
    Fail-Version "pending-state write failed and version files were restored: $($_.Exception.Message)"
}

Write-Host ("Version updated: {0} -> {1}" -f $devVersion, $proposed) -ForegroundColor Green
Write-ReleaseLog -Tool $toolName -Message ("applied: {0} -> {1}; classification={2}; baseline={3} (authenticated={4})" -f $devVersion, $proposed, $applyClassification, $baselineVersion, $baselineAuthenticated)
exit 0