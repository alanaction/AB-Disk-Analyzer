<#
.SYNOPSIS
    SIGNS A PREPARED AB DISK ANALYZER RELEASE CANDIDATE - HUMAN OPERATOR ONLY.

.DESCRIPTION
    *** HUMAN-OPERATOR STEP. Claude must NEVER run this script. ***

    Signs the prepared update manifest (latest.json) of a release candidate with the
    PRODUCTION private signing key, producing the detached signature
    latest.json.sig (RSA-3072 / RSA-PSS / SHA-256 over the EXACT manifest bytes) that
    is served alongside it at abservers.com.

    FAIL-CLOSED VALIDATION ORDER (every check below runs BEFORE the production private
    key is opened or any password prompt appears; the first failure aborts with exit 1
    and leaves the candidate exactly as it was):

      1.  the prepared release candidate directory exists;
      2.  RELEASE-SUMMARY.json is present and parses as JSON;
      3.  the standalone executable is present;
      4.  the executable's product/file version metadata matches the target version;
      5.  the executable's SHA-256 and file size match the release summary AND the
          unsigned manifest;
      6.  the ZIP archive is present;
      7.  the ZIP's SHA-256 matches the release summary;
      8.  the ZIP contains EXACTLY ONE file, named <ExecutableBaseName>.exe
          (unversioned, stable across releases), byte-identical to the standalone exe
          (no unexpected additional files, no unsafe paths);
      9.  the manifest application identity, version, executable checksum and
          executable size are correct;
      10. the manifest download URL is EXACTLY the approved production URL and the
          release-notes URL is the approved trusted URL;
      11. the manifest SHA-256 recorded in the release summary matches the actual
          manifest bytes;
      12. all required manifest fields are present and the manifest is within the
          server-side size contract;
      13. the release summary records a SUCCESSFUL test-suite run (0 failed);
      14. the embedded application trust key is the APPROVED production trust anchor
          (keyOrigin="prod" + approved SPKI fingerprint) AND the operator's public key
          copy is present and identical (a missing copy is a hard refusal - it is never
          reported as a successful comparison);
      15. the production baseline is cryptographically authenticated and the target
          version is strictly newer than it (release eligibility);
      16. the production private key FILE exists (existence/metadata only — its content
          is never read before every check above has passed).

    Only after every check passes does the script require a typed human confirmation
    ('SIGN') and read the private-key password with a masked prompt (never echoed,
    logged, persisted or accepted as a plaintext parameter).

    POST-SIGNING: the produced signature is verified immediately against the production
    public trust key; all signed-artifact relationships are revalidated; the exe,
    manifest and signature SHA-256 values are displayed and the manifest SHA-256 is
    identified as the production deployment authorization value; a human-readable
    SIGNING-RECEIPT.txt is written and RELEASE-SUMMARY.json is updated reliably. If any
    post-signing verification fails, the signature created by THIS run is removed and
    the candidate is left in its original UNSIGNED state - an unsuccessful verification
    never leaves a candidate marked as successfully signed. Signed manifest bytes are
    never modified (the signature is a separate file over the exact manifest bytes).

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

    Exit codes: 0 = signed + verified; 1 = refused/failed (the candidate is left in its
    pre-sign state: unsigned, with no signature file from this run).
#>
[CmdletBinding()]
param(
    [string]$Version = '',

    # Isolation seams (defaults are production; tests use disposable folders).
    [string]$Workspace = '',
    [string]$KeysDir = '',
    [string]$PendingStatePath = '',
    [string]$ProjectRoot = '',
    [string]$TrustKeyPath = '',
    [string]$ProductionManifestUrl = '',
    [string]$ProductionSignatureUrl = '',

    # Isolation seam for the automated test harness ONLY: replaces the approved production
    # SPKI fingerprint that the trust key must match. EMPTY (the default) = the approved
    # production fingerprint from ReleaseConfiguration.ps1 is enforced. A production run
    # must NEVER set this parameter.
    [string]$ApprovedTrustSpkiFingerprint = ''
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
$appTrustKey = if ($TrustKeyPath) { [System.IO.Path]::GetFullPath($TrustKeyPath) } else { $ReleaseConfig.TrustKeyPath }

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
$exeName   = "{0}-{1}.exe" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
$zipName   = "{0}-{1}-win-x64.zip" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
$internalExeName = $ReleaseConfig.ExecutableBaseName + '.exe'   # ZIP-internal name: unversioned, stable across releases
$exePath   = Join-Path $candidateDir $exeName
$zipPath   = Join-Path $candidateDir $zipName
$manifestPath = Join-Path $candidateDir 'latest.json'
$sigPath      = Join-Path $candidateDir 'latest.json.sig'
$summaryPath  = Join-Path $candidateDir 'RELEASE-SUMMARY.json'
$privateKeyPath = Join-Path $keysDir $ReleaseConfig.PrivateKeyFileName
$publicKeyCopy  = Join-Path $keysDir $ReleaseConfig.PublicKeyFileName

Write-Host ("Target version : {0}" -f $targetVersion)
Write-Host ("Candidate dir  : {0}" -f $candidateDir)
Write-Host ("Keys dir       : {0}" -f $keysDir)

# =====================================================================================================
# PRE-SIGN VALIDATION - everything below runs BEFORE any private key access or password prompt.
# =====================================================================================================

# 1. candidate directory ---------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $candidateDir -PathType Container)) {
    Fail-Sign "prepared release candidate directory not found: $candidateDir (run Prepare-Release.ps1 first)."
}
if (Test-Path -LiteralPath $sigPath -PathType Leaf) {
    Fail-Sign 'latest.json.sig ALREADY EXISTS for this candidate; a signed candidate must not be signed again. If re-signing is genuinely intended, the human operator must first remove the existing signature per SIGNING-KEY-MANAGEMENT.md.'
}

# 2. release summary present + valid -----------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $summaryPath -PathType Leaf)) {
    Fail-Sign "RELEASE-SUMMARY.json not found in the candidate directory; the candidate is incomplete and must not be signed."
}
$summary = $null
try { $summary = ([System.IO.File]::ReadAllText($summaryPath)) | ConvertFrom-Json }
catch { Fail-Sign "RELEASE-SUMMARY.json is not valid JSON: $($_.Exception.Message)" }
if ($null -eq $summary) { Fail-Sign 'RELEASE-SUMMARY.json parsed to nothing; refusing.' }

# 4. executable present --------------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
    Fail-Sign "prepared manifest found but the standalone executable is missing: $exeName"
}

# 5. executable metadata: product/file version ------------------------------------------------------------------
$fvi = $null
try { $fvi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($exePath) } catch { }
if ($null -eq $fvi) { Fail-Sign 'could not read the executable version resource; the executable is not a valid versioned build.' }
if ($fvi.ProductName -ne $ReleaseConfig.AppName) {
    Fail-Sign ("executable product name '{0}' does not match '{1}'; the executable is not a production build of this application." -f $fvi.ProductName, $ReleaseConfig.AppName)
}
if ($fvi.CompanyName -ne 'ABServers') {
    Fail-Sign ("executable company name '{0}' is not 'ABServers'." -f $fvi.CompanyName)
}
$fileVersion = [string]$fvi.FileVersion
if (-not (Test-ExecutableVersionMatch -AppVersion $targetVersion -FileVersion $fileVersion)) {
    Fail-Sign ("executable file version '{0}' does not match the target version '{1}'; this is a STALE or mismatched executable." -f $fileVersion, $targetVersion)
}

# 6/7. executable SHA-256 + size vs summary AND manifest -----------------------------------------------------------
$exeSha = Get-Sha256Hex $exePath
$exeBytes = (Get-Item -LiteralPath $exePath).Length
$summaryExeSha = ''
$summaryExeBytes = -1
if ($summary.PSObject.Properties['artifacts'] -and $summary.artifacts.PSObject.Properties['executable']) {
    $summaryExeSha = [string]$summary.artifacts.executable.sha256
    $summaryExeBytes = [long]$summary.artifacts.executable.bytes
}
if ($summaryExeSha -ne $exeSha) {
    Fail-Sign ("the executable's SHA-256 does not match the release summary (summary '{0}' vs actual '{1}'); the candidate has been modified since preparation." -f $summaryExeSha, $exeSha)
}
if ($summaryExeBytes -ne $exeBytes) {
    Fail-Sign ("the executable's size does not match the release summary (summary {0} vs actual {1} bytes)." -f $summaryExeBytes, $exeBytes)
}

# 8. ZIP presence + SHA-256 vs summary --------------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf)) {
    Fail-Sign "prepared ZIP archive not found: $zipName"
}
$zipSha = Get-Sha256Hex $zipPath
$summaryZipSha = ''
if ($summary.PSObject.Properties['artifacts'] -and $summary.artifacts.PSObject.Properties['zip']) {
    $summaryZipSha = [string]$summary.artifacts.zip.sha256
}
if ($summaryZipSha -ne $zipSha) {
    Fail-Sign ("the ZIP's SHA-256 does not match the release summary (summary '{0}' vs actual '{1}'); the candidate has been modified since preparation." -f $summaryZipSha, $zipSha)
}

# 9. ZIP internal identity + integrity ---------------------------------------------------------------------------------
$zipExtract = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-sign-zip-' + [Guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $zipExtract | Out-Null
    try { Expand-Archive -LiteralPath $zipPath -DestinationPath $zipExtract -Force }
    catch { Fail-Sign "the ZIP archive could not be extracted (integrity failure): $($_.Exception.Message)" }
    $zipFiles = @(Get-ChildItem -LiteralPath $zipExtract -Recurse -File)
    if ($zipFiles.Count -ne 1) {
        Fail-Sign ("the ZIP must contain EXACTLY ONE file ({0}); found {1} - unexpected additional files are refused." -f $internalExeName, $zipFiles.Count)
    }
    $zipExe = $zipFiles[0]
    if ($zipExe.Name -ne $internalExeName) {
        Fail-Sign ("the ZIP-internal executable must be named '{0}' (unversioned, stable across releases); found '{1}'." -f $internalExeName, $zipExe.Name)
    }
    $zipExeSha = Get-Sha256Hex $zipExe.FullName
    if ($zipExeSha -ne $exeSha) {
        Fail-Sign ("the ZIP-embedded executable is NOT byte-identical to the standalone executable ({0} vs {1})." -f $zipExeSha, $exeSha)
    }
}
finally { try { Remove-Item -LiteralPath $zipExtract -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
Write-Host 'Pre-sign checks 1-9 (candidate, summary, exe metadata/hashes, ZIP identity): PASS' -ForegroundColor Green

# 10. manifest: structure, identity, version, checksums, size cap, URLs ---------------------------------------------------
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    Fail-Sign "prepared manifest not found: $manifestPath (run Prepare-Release.ps1 first)."
}
$mBytes = (Get-Item -LiteralPath $manifestPath).Length
if ($mBytes -gt $ReleaseConfig.MaxManifestBytes) {
    Fail-Sign ("the manifest exceeds the {0}-byte server-side contract limit." -f $ReleaseConfig.MaxManifestBytes)
}
$manifest = $null
try { $manifest = ([System.IO.File]::ReadAllText($manifestPath)) | ConvertFrom-Json }
catch { Fail-Sign "prepared manifest is not valid JSON: $($_.Exception.Message)" }
if ($null -eq $manifest) { Fail-Sign 'the manifest parsed to nothing; refusing.' }

foreach ($field in @('application', 'version', 'releaseDate', 'downloadUrl', 'releaseNotesUrl', 'sha256', 'fileSize')) {
    if (-not $manifest.PSObject.Properties[$field]) { Fail-Sign "manifest is missing required field '$field'." }
}
if ([string]$manifest.application -ne $ReleaseConfig.AppName) {
    Fail-Sign ("manifest application identity '{0}' does not match '{1}'." -f [string]$manifest.application, $ReleaseConfig.AppName)
}
if ([string]$manifest.version -ne $targetVersion) {
    Fail-Sign ("manifest version '{0}' does not match the target version '{1}'." -f [string]$manifest.version, $targetVersion)
}
if ([string]$manifest.sha256 -ne $exeSha) {
    Fail-Sign 'manifest executable checksum does not match the actual executable.'
}
if ([long]$manifest.fileSize -ne $exeBytes) {
    Fail-Sign 'manifest executable size does not match the actual executable.'
}
$expectedDownloadUrl = $ReleaseConfig.DownloadUrlFormat.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $targetVersion)
if ([string]$manifest.downloadUrl -ne $expectedDownloadUrl) {
    Fail-Sign ("manifest downloadUrl '{0}' is not exactly the approved production URL '{1}'." -f [string]$manifest.downloadUrl, $expectedDownloadUrl)
}
if ([string]$manifest.releaseNotesUrl -ne $ReleaseConfig.ReleaseNotesUrl) {
    Fail-Sign ("manifest releaseNotesUrl '{0}' is not the approved trusted URL '{1}'." -f [string]$manifest.releaseNotesUrl, $ReleaseConfig.ReleaseNotesUrl)
}
Write-Host 'Pre-sign checks 10 (manifest identity/version/checksum/size/URLs): PASS' -ForegroundColor Green

# 11. manifest SHA-256 vs release summary ----------------------------------------------------------------------------------
$manifestSha = Get-Sha256Hex $manifestPath
$summaryManifestSha = ''
if ($summary.PSObject.Properties['artifacts'] -and $summary.artifacts.PSObject.Properties['manifest']) {
    $summaryManifestSha = [string]$summary.artifacts.manifest.sha256
}
if ($summaryManifestSha -ne $manifestSha) {
    Fail-Sign ("the manifest SHA-256 recorded in the release summary ('{0}') does not match the actual manifest ('{1}')." -f $summaryManifestSha, $manifestSha)
}
if ([string]$summary.version -ne $targetVersion -or [string]$summary.application -ne $ReleaseConfig.AppName) {
    Fail-Sign 'the release summary describes a different application/version than the candidate; refusing.'
}

# 12. successful recorded test results ---------------------------------------------------------------------------------------
$testSuiteText = [string]$summary.testSuite
if (-not ($testSuiteText -match '(\d+)\s+passed\s*/\s*(\d+)\s+failed')) {
    Fail-Sign ("the release summary does not record a successful test-suite run (testSuite='{0}')." -f $testSuiteText)
}
if ([int]$Matches[2] -ne 0) {
    Fail-Sign ("the release summary records a FAILING test suite ({0} failed); release preparation must not have completed." -f $Matches[2])
}
Write-Host ("Pre-sign checks 11-12 (summary cross-checks, test record '{0}'): PASS" -f $testSuiteText) -ForegroundColor Green

# 13/14. trust keys: approved production anchor + operator copy present and identical -------------------------------------------------
$effectiveApprovedFingerprint = if ($ApprovedTrustSpkiFingerprint) { $ApprovedTrustSpkiFingerprint.Trim().ToLowerInvariant() } else { $ReleaseConfig.ApprovedProductionSpkiFingerprint }
if ($effectiveApprovedFingerprint -notmatch '^[0-9a-f]{64}$') {
    Fail-Sign "the approved production SPKI fingerprint is malformed."
}
if (-not (Test-Path -LiteralPath $appTrustKey -PathType Leaf)) {
    Fail-Sign ("application trust key not found: {0}" -f $appTrustKey)
}
try {
    $appKeyInfo = Get-TrustKeyInfo -TrustKeyXmlPath $appTrustKey
    if ($appKeyInfo.Origin -ne 'prod') {
        throw "the application trust key is keyOrigin='$($appKeyInfo.Origin)', not 'prod'; production releases must never be signed against non-production trust material."
    }
    $appSpkiFp = Get-SpkiFingerprintHex -SpkiBase64 $appKeyInfo.Spki
    if ($appSpkiFp -ne $effectiveApprovedFingerprint) {
        throw "the application trust key SPKI fingerprint ($appSpkiFp) does not match the approved fingerprint ($effectiveApprovedFingerprint)."
    }
}
catch { Fail-Sign "production trust key verification failed: $($_.Exception.Message)" }
$spkiFingerprint = $effectiveApprovedFingerprint

if (-not (Test-Path -LiteralPath $publicKeyCopy -PathType Leaf)) {
    Fail-Sign ("the operator's PUBLIC key copy is MISSING from {0}; a missing copy is NEVER treated as a successful comparison. Restore it (see SIGNING-KEY-MANAGEMENT.md) before signing." -f $keysDir)
}
try {
    $copyKeyInfo = Get-TrustKeyInfo -TrustKeyXmlPath $publicKeyCopy
    if ($copyKeyInfo.Origin -ne 'prod') {
        Fail-Sign ("the operator's public key copy is keyOrigin='{0}', not 'prod'." -f $copyKeyInfo.Origin)
    }
    if ($copyKeyInfo.Spki -ne $appKeyInfo.Spki) {
        Fail-Sign 'the PUBLIC key copy in the operator keys folder does not match the trust key embedded in the application - STOP and investigate before signing.'
    }
    $copyFingerprint = Get-SpkiFingerprintHex -SpkiBase64 $copyKeyInfo.Spki
    if ($copyFingerprint -ne $effectiveApprovedFingerprint) {
        Fail-Sign ("the operator's public key copy fingerprint does not match the approved production fingerprint.")
    }
}
catch { Fail-Sign "operator public key copy verification failed: $($_.Exception.Message)" }
Write-Host ("Pre-sign check 13 (production trust anchor, SPKI fingerprint {0}): PASS" -f $spkiFingerprint) -ForegroundColor Green

# 15. authenticated production baseline + release eligibility ------------------------------------------------------------------------------------
$manifestUrlArg = if ($ProductionManifestUrl) { $ProductionManifestUrl } else { $ReleaseConfig.ProductionManifestUrl }
$sigUrlArg = if ($ProductionSignatureUrl) { $ProductionSignatureUrl } else { $ReleaseConfig.ProductionSignatureUrl }
$prodInfo = $null
try { $prodInfo = Get-AuthenticatedProductionManifest -ManifestUrl $manifestUrlArg -SignatureUrl $sigUrlArg -TrustKeyPath $appTrustKey }
catch { $prodInfo = $null }
if ($null -eq $prodInfo) {
    Fail-Sign 'the production baseline could not be authenticated; a production release must not be signed without an authenticated production version.'
}
if ((Compare-ReleaseVersion -Left $targetVersion -Right $prodInfo.Version) -le 0) {
    Fail-Sign ("{0} is not strictly newer than the authenticated production version {1}; release eligibility check failed." -f $targetVersion, $prodInfo.Version)
}
Write-Host ("Pre-sign check 14 (authenticated production baseline {0}, eligibility PASS): PASS" -f $prodInfo.Version) -ForegroundColor Green

# 16. private key existence (metadata only - the key content is never read before this point) ---------------------------------------
if (-not (Test-Path -LiteralPath $privateKeyPath -PathType Leaf)) {
    Fail-Sign ("production private key not found: {0} (generated by the human operator; see SIGNING-KEY-MANAGEMENT.md)." -f $privateKeyPath)
}
Write-Host 'All pre-sign validations passed.' -ForegroundColor Green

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

$sigCreatedThisRun = $false
try {
    Write-Host 'Signing manifest (password prompt is masked; do not share your screen) ...' -ForegroundColor Yellow
    & (Join-Path $PSScriptRoot 'Sign-UpdateManifest.ps1') -ManifestPath $manifestPath -PrivateKeyPath $privateKeyPath -SignaturePath $sigPath
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $sigPath -PathType Leaf)) {
        Fail-Sign 'Sign-UpdateManifest.ps1 did not produce a signature; investigate before proceeding.'
    }
    $sigCreatedThisRun = $true

    # ---------- post-sign verification with the PUBLIC trust key ------------------------------------------------

    Write-Host 'Verifying the produced signature against the production public trust key ...'
    & (Join-Path $PSScriptRoot 'Test-UpdateManifest.ps1') -ManifestPath $manifestPath -SignaturePath $sigPath -TrustKeyPath $appTrustKey -ExpectedApplication $ReleaseConfig.AppName -TrustedHosts $ReleaseConfig.TrustedHosts
    if ($LASTEXITCODE -ne 0) {
        throw 'the produced signature FAILED verification against the production trust key'
    }
    Write-Host 'Signature verification: PASS' -ForegroundColor Green

    # Revalidate ALL signed-artifact relationships (the manifest bytes must be untouched
    # by signing; the exe/zip/summary relationships must still hold).
    if ((Get-Sha256Hex $manifestPath) -ne $manifestSha) { throw 'the manifest bytes CHANGED during signing; signed manifest bytes must never be modified.' }
    if ((Get-Sha256Hex $exePath) -ne $exeSha) { throw 'the executable changed during signing.' }
    if ((Get-Sha256Hex $zipPath) -ne $zipSha) { throw 'the ZIP changed during signing.' }
    $recheck = ([System.IO.File]::ReadAllText($manifestPath)) | ConvertFrom-Json
    if ([string]$recheck.sha256 -ne $exeSha -or [string]$recheck.version -ne $targetVersion) { throw 'manifest content revalidation failed.' }

    # Display the three SHA-256 values; identify the deployment authorization value.
    $sigSha = Get-Sha256Hex $sigPath
    $sigBytes = (Get-Item -LiteralPath $sigPath).Length
    Write-Host ''
    Write-Host '--- Signed artifact digests (SHA-256) ---' -ForegroundColor Cyan
    Write-Host ("  executable  {0}  {1}" -f $exeSha, $exeName)
    Write-Host ("  manifest    {0}  latest.json" -f $manifestSha)
    Write-Host ("  signature   {0}  latest.json.sig ({1} bytes)" -f $sigSha, $sigBytes)
    Write-Host '============================================================================' -ForegroundColor Cyan
    Write-Host ("PRODUCTION DEPLOYMENT AUTHORIZATION VALUE (manifest SHA-256): {0}" -f $manifestSha) -ForegroundColor Yellow
    Write-Host 'The server validates publication against the SHA-256 of these EXACT manifest bytes.' -ForegroundColor Yellow

    # ---------- human-readable signing receipt -------------------------------------------------------------------------

    $receiptLines = @()
    $receiptLines += ('AB Disk Analyzer {0} - production signing receipt' -f $targetVersion)
    $receiptLines += ('Signed (UTC)     : {0}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss'))
    $receiptLines += ('Candidate dir     : {0}' -f $candidateDir)
    $receiptLines += ('Trust anchor      : keyOrigin=prod, SPKI SHA-256 {0}' -f $spkiFingerprint)
    $receiptLines += ('Production baseline: {0} (authenticated before signing)' -f $prodInfo.Version)
    $receiptLines += ('Executable SHA-256 : {0}  ({1:N0} bytes)' -f $exeSha, $exeBytes)
    $receiptLines += ('ZIP SHA-256        : {0}' -f $zipSha)
    $receiptLines += ('Manifest SHA-256   : {0}  <-- production deployment authorization value' -f $manifestSha)
    $receiptLines += ('Signature SHA-256  : {0}  ({1} bytes)' -f $sigSha, $sigBytes)
    $receiptLines += ('Signature verification against the production public trust key: PASS')
    $receiptLines += ('Manifest bytes were NOT modified by signing (detached signature over the exact manifest bytes).')
    Write-TextNoBom -Path (Join-Path $candidateDir 'SIGNING-RECEIPT.txt') -Text ($receiptLines -join "`r`n")

    # ---------- reliable summary update ------------------------------------------------------------------------------

    $summary | Add-Member -NotePropertyName 'signed' -NotePropertyValue $true -Force
    $summary | Add-Member -NotePropertyName 'signedUtc' -NotePropertyValue ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) -Force
    $summary | Add-Member -NotePropertyName 'signatureSha256' -NotePropertyValue $sigSha -Force
    $summary | Add-Member -NotePropertyName 'signatureBytes' -NotePropertyValue $sigBytes -Force
    $summary | Add-Member -NotePropertyName 'manifestSha256DeploymentValue' -NotePropertyValue $manifestSha -Force
    $summary | Add-Member -NotePropertyName 'spkiFingerprint' -NotePropertyValue $spkiFingerprint -Force
    Write-TextNoBom -Path $summaryPath -Text ($summary | ConvertTo-Json -Depth 6)
    # Verify the summary write landed (reliability: a failed update must not pass silently).
    $recheckSummary = ([System.IO.File]::ReadAllText($summaryPath)) | ConvertFrom-Json
    if (-not $recheckSummary.signed) { throw 'RELEASE-SUMMARY.json was not updated with signed=true.' }
}
catch {
    # An unsuccessful post-sign verification must NOT leave the candidate marked as
    # successfully signed: remove the signature created by THIS run, restoring the
    # pre-sign (unsigned) state, then refuse.
    if ($sigCreatedThisRun -and (Test-Path -LiteralPath $sigPath -PathType Leaf)) {
        try { Remove-Item -LiteralPath $sigPath -Force } catch { }
        Write-Host 'The signature created by this run was REMOVED; the candidate is back in its UNSIGNED state.' -ForegroundColor Yellow
    }
    Fail-Sign "post-signing verification failed: $($_.Exception.Message); the candidate was NOT marked as signed."
}

Write-Host ''
Write-Host ("=== {0} {1} is SIGNED and VERIFIED at {2} ===" -f $ReleaseConfig.AppName, $targetVersion, $candidateDir) -ForegroundColor Green
Write-Host 'Next steps (separate, explicitly authorized):'
Write-Host '  1. tools\Stage-Release.ps1           - staging upload; requests VALIDATE on the server.'
Write-Host '  2. Confirm the server validation outcome INDEPENDENTLY (validator logs / publication status).'
Write-Host '  3. tools\Stage-Release.ps1 -Rehearse - separate rehearsal request (DEPLOY-DRYRUN) AFTER validation is confirmed;'
Write-Host '     it verifies the already-staged artifacts and does NOT re-upload them.'
Write-ReleaseLog -Tool $toolName -Message ("signed + verified {0}; manifest SHA-256 {1}; signature SHA-256 {2}" -f $targetVersion, $manifestSha, $sigSha)
exit 0