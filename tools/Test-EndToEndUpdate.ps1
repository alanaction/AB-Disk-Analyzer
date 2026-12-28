<#
.SYNOPSIS
    Isolated end-to-end self-update test for AB Disk Analyzer v1.2.0.

.DESCRIPTION
    Runs the REAL production update code path end to end in a fully isolated
    environment:

      * Workspace: a fresh directory under %TEMP% (outside the repository).
      * Disposable signing keys: an RSA-3072 key pair is generated IN MEMORY,
        stored in the workspace using the authenticated ABUPRK2 format with a
        random in-memory password (never written to disk, never prompted, never
        logged), read back to verify the storage format round-trips, and used to
        sign the test update manifest. The production trust key in the repository
        is NEVER touched.
      * Two separately published disposable application builds: OLD (99.0.0) and
        NEW (99.0.1), both embedding a DISPOSABLE TEST trust key
        (keyOrigin="test") via -p:UpdateTrustKeyFile, published with the
        mandatory win-x64 profile. The existing bin publish folder (which may
        hold a production release) is snapshotted before publishing and restored
        afterwards.
      * A local update feed served through the built-in E2E test channel
        (--ab-update-e2e): the channel replaces ONLY the HTTP transport; every
        cryptographic step (signature verification, manifest validation, SHA-256
        verification, helper handshake, executable replacement, health
        confirmation, rollback) is the real production code.
      * Child processes run with TEMP/TMP redirected into the workspace, so
        staging directories, helper copies and .NET single-file extraction stay
        contained and are removed with the workspace.

    Scenarios:
      A. Successful update: installation, executable replacement, restart,
         version confirmation, settings preservation, temporary-file cleanup.
      B. Invalid signature rejection (corrupt .sig).
      C. Modified executable rejection (downloaded file does not match the
         signed manifest SHA-256/size).
      D. Failed startup detection + automatic rollback (the newly installed
         application is terminated before it can confirm startup health; the
         helper must restore the previous executable, record the rollback and
         relaunch the previous version).
      E. Update cancellation: documented only - cancellation paths are covered
         by the automated unit tests (T41 download cancellation, T29/T38);
         the E2E channel is deliberately non-interactive.
      F. UI-driven update installation (STEP 71.1 phase 2): the REAL WPF
         UpdateWindow is shown by the real automatic/manual update-check path
         inside the disposable OLD build; the in-app UI driver clicks the REAL
         "Update now" button through its real WPF command path; the harness
         verifies all 16 numbered steps (launch, discovery, window, versions,
         notes/size, enabled button, command click, progress, integrity,
         helper execution, replacement, restart, new version launch, settings
         preservation, health confirmation, temp cleanup).
      G. Skip this version (UI command path): the real Skip button click
         persists SkippedUpdateVersion; a relaunch with the automatic startup
         check proves suppression (the feed is requested but no window
         appears); a third launch with a MANUAL check still shows the window
         (manual checks are never suppressed).
      H. Remind me later (UI command path): the real Remind button click
         persists RemindLaterUntilUtc; a relaunch with the automatic startup
         check proves suppression (feed requested, no window).

    The script never modifies the production release, the live update server or
    any production signing credential, and it never touches the repository
    trust key. It exits 0 only when every scenario passes.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\Test-EndToEndUpdate.ps1
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\Test-EndToEndUpdate.ps1 -KeepWorkspace
#>
[CmdletBinding()]
param(
    # Keep the workspace (including the disposable private key) for inspection.
    [switch]$KeepWorkspace,

    # Maximum attempts for the scenario D startup-failure kill race.
    [int]$RollbackRaceAttempts = 3
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'UpdateSigningCommon.ps1')

# ---------------------------------------------------------------------------
# Constants and workspace
# ---------------------------------------------------------------------------
$RepoRoot   = Split-Path -Parent $PSScriptRoot
$ProjectDir = Join-Path $RepoRoot 'src\ABDiskAnalyzer'
$PublishDir = Join-Path $ProjectDir 'bin\Release\net8.0-windows\win-x64\publish'
$AppNameExe = 'ABDiskAnalyzer.exe'

$OldVersion     = '99.0.0'
$OldFileVersion = '99.0.0.0'
$NewVersion     = '99.0.1'
$NewFileVersion = '99.0.1.0'

$Workspace = Join-Path $env:TEMP ('ABDiskAnalyzer-E2E-' + [guid]::NewGuid().ToString('N'))
$TmpDir        = Join-Path $Workspace 'tmp'
$KeysDir       = Join-Path $Workspace 'keys'
$TrustDir      = Join-Path $Workspace 'trust'
$FeedDir       = Join-Path $Workspace 'feed'
$BadSigFeedDir = Join-Path $Workspace 'feed-badsig'
$BadDlFeedDir  = Join-Path $Workspace 'feed-baddl'
$PristineDir   = Join-Path $Workspace 'pristine'
$AppDir        = Join-Path $Workspace 'app'
$BackupDir     = Join-Path $Workspace 'publish-original-backup'

foreach ($d in @($Workspace, $TmpDir, $KeysDir, $TrustDir, $FeedDir, $BadSigFeedDir, $BadDlFeedDir, $PristineDir, $AppDir)) {
    New-Item -ItemType Directory -Path $d -Force | Out-Null
}
New-Item -ItemType Directory -Path (Join-Path $FeedDir 'downloads') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $PristineDir 'old') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $PristineDir 'new') -Force | Out-Null

Write-Host "E2E workspace: $Workspace" -ForegroundColor Cyan

# Result collection: each entry is "PASS|FAIL|NOTE <scenario> <check> <detail>"
$script:Results = New-Object System.Collections.Generic.List[string]
function Add-Result {
    param([string]$Status, [string]$Scenario, [string]$Check, [string]$Detail = '')
    $script:Results.Add(("{0,-4} [{1}] {2} {3}" -f $Status, $Scenario, $Check, $(if ($Detail) { '-- ' + $Detail } else { '' }))) | Out-Null
    $color = 'Green'
    if ($Status -eq 'FAIL') { $color = 'Red' } elseif ($Status -eq 'NOTE') { $color = 'Yellow' }
    Write-Host ("[{0}] {1} {2} {3}" -f $Status, $Scenario, $Check, $(if ($Detail) { '-- ' + $Detail } else { '' })) -ForegroundColor $color
}
function Add-Pass { param([string]$Scenario, [string]$Check, [string]$Detail = '') Add-Result 'PASS' $Scenario $Check $Detail }
function Add-Fail { param([string]$Scenario, [string]$Check, [string]$Detail = '') Add-Result 'FAIL' $Scenario $Check $Detail }
function Add-Note { param([string]$Scenario, [string]$Check, [string]$Detail = '') Add-Result 'NOTE' $Scenario $Check $Detail }

function Get-Sha256Hex {
    param([string]$Path)
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Write-JsonNoBom {
    param([string]$Path, [string]$Text)
    Write-TextNoBom -Path $Path -Text $Text
}

# ---------------------------------------------------------------------------
# Step 1 - Disposable signing credentials (in-memory password; ABUPRK2 format)
# ---------------------------------------------------------------------------
Write-Host "`n=== Step 1: disposable signing keys ===" -ForegroundColor Cyan

$rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$passwordBytes = New-Object byte[] 32
$rng.GetBytes($passwordBytes)
$script:KeyPassword = [Convert]::ToBase64String($passwordBytes)   # in memory only
$rng.Dispose()

$rsa = [System.Security.Cryptography.RSA]::Create(3072)
try {
    $parameters = $rsa.ExportParameters($true)

    # Store with the authenticated ABUPRK2 format and read back: this exercises
    # the production private-key storage mechanism itself.
    $PrivateKeyPath = Join-Path $KeysDir 'e2e-disposable-private.abkey'
    Save-EncryptedPrivateKey -Path $PrivateKeyPath -Parameters $parameters -Password $script:KeyPassword
    $magicBytes = [System.IO.File]::ReadAllBytes($PrivateKeyPath)
    $magicText = [System.Text.Encoding]::ASCII.GetString($magicBytes[0..6])
    if ($magicText -ne 'ABUPRK2') { throw "Private key file magic is '$magicText', expected ABUPRK2." }

    $readBack = Read-EncryptedPrivateKey -Path $PrivateKeyPath -Password $script:KeyPassword
    if ([Convert]::ToBase64String($readBack.Modulus) -ne [Convert]::ToBase64String($parameters.Modulus) -or
        [Convert]::ToBase64String($readBack.D) -ne [Convert]::ToBase64String($parameters.D)) {
        throw 'ABUPRK2 round-trip failed: read-back parameters differ.'
    }
    Add-Pass 'KEYS' 'ABUPRK2 authenticated private-key storage round-trips (write -> read -> identical parameters)'

    # Public trust key XML (keyOrigin="test") - embedded into BOTH disposable
    # builds via -p:UpdateTrustKeyFile. The repository trust key is untouched.
    $spki = New-SpkiDer -Parameters $parameters
    $spkiBase64 = [Convert]::ToBase64String($spki)
    $TrustKeyPath = Join-Path $TrustDir 'e2e-test-trust-key.xml'
    $trustXml = @"
<?xml version="1.0" encoding="utf-8"?>
<!--
  E2E TEST trust key (PUBLIC key only). keyOrigin="test".
  Generated by tools/Test-EndToEndUpdate.ps1 for an isolated disposable-key run.
  This key must never be used for a production release.
-->
<UpdateTrustKey keyOrigin="test">
  <PublicKey>$spkiBase64</PublicKey>
</UpdateTrustKey>
"@
    Write-JsonNoBom -Path $TrustKeyPath -Text $trustXml
    Add-Pass 'KEYS' 'Disposable test trust key generated (keyOrigin="test"); repository production key untouched'
}
finally {
    $rsa.Dispose()
}

# Keep one RSA instance alive for signing the feed manifests. An explicit RSACng
# is required: on Windows PowerShell 5.1 / .NET Framework, [RSA]::Create()
# returns the CAPI-based RSACryptoServiceProvider, whose SignData rejects
# RSASignaturePadding.Pss ("Specified padding mode is not valid"). RSACng
# supports PSS on this platform.
$rsaSigner = New-Object System.Security.Cryptography.RSACng
try {
    $rsaSigner.ImportParameters((Read-EncryptedPrivateKey -Path (Join-Path $KeysDir 'e2e-disposable-private.abkey') -Password $script:KeyPassword))
}
catch {
    $rsaSigner.Dispose()
    throw
}

function New-SignedFeedManifest {
    <#  Builds a manifest + detached base64 signature for the E2E feed. The
         signature covers the EXACT raw manifest bytes (RSA-PSS, SHA-256) - the
         same contract as tools/Sign-UpdateManifest.ps1. #>
    param(
        [string]$FeedDirectory,
        [string]$DownloadExePath,
        [string]$Version
    )
    $exeBytes = [System.IO.File]::ReadAllBytes($DownloadExePath)
    $sha = (Get-FileHash -Algorithm SHA256 -LiteralPath $DownloadExePath).Hash.ToLowerInvariant()

    $manifest = [ordered]@{
        application     = 'AB Disk Analyzer'
        version         = $Version
        releaseDate     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
        downloadUrl     = 'https://abservers.com/downloads/disk-analyzer/' + $AppNameExe
        releaseNotesUrl = 'https://abservers.com/updates/disk-analyzer/releases/' + $Version
        sha256          = $sha
        fileSize        = $exeBytes.Length
        mandatory       = $false
        changelog       = @('E2E disposable-key test build ' + $Version)
    }
    $json = $manifest | ConvertTo-Json -Compress
    $manifestBytes = [System.Text.Encoding]::UTF8.GetBytes($json)

    $manifestPath = Join-Path $FeedDirectory 'latest.json'
    [System.IO.File]::WriteAllBytes($manifestPath, $manifestBytes)

    $signature = $rsaSigner.SignData($manifestBytes,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pss)
    Write-TextNoBom -Path ($manifestPath + '.sig') -Text ([Convert]::ToBase64String($signature))
}

# ---------------------------------------------------------------------------
# Step 2 - Publish the two disposable builds
# ---------------------------------------------------------------------------
Write-Host "`n=== Step 2: publishing disposable builds (OLD $OldVersion / NEW $NewVersion) ===" -ForegroundColor Cyan

# Snapshot the existing publish folder so any production release living there is
# restored byte-for-byte when the script finishes.
$script:PublishDirExisted = Test-Path -LiteralPath $PublishDir
if ($script:PublishDirExisted) {
    Copy-Item -LiteralPath $PublishDir -Destination $BackupDir -Recurse -Force
    Write-Host 'Existing publish folder snapshotted for restoration.' -ForegroundColor Gray
}

function Publish-DisposableBuild {
    param([string]$Version, [string]$FileVersionValue, [string]$OutExePath, [string]$Label)
    Write-Host "Publishing $Label (version $Version)..." -ForegroundColor Gray
    & dotnet publish (Join-Path $ProjectDir 'ABDiskAnalyzer.csproj') -c Release `
        -p:PublishProfile=win-x64 `
        "-p:UpdateTrustKeyFile=$TrustKeyPath" `
        -p:AllowTestUpdateTrust=true `
        "-p:Version=$Version" `
        "-p:FileVersion=$FileVersionValue" `
        "-p:AssemblyVersion=$FileVersionValue"
    if ($LASTEXITCODE -ne 0) { throw "Publish of $Label failed (dotnet exit code $LASTEXITCODE)." }

    $publishedExe = Join-Path $PublishDir $AppNameExe
    if (-not (Test-Path -LiteralPath $publishedExe)) { throw "Published executable not found: $publishedExe" }
    Copy-Item -LiteralPath $publishedExe -Destination $OutExePath -Force

    $fv = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($OutExePath).FileVersion
    if (-not $fv.StartsWith($Version)) {
        throw "Version override did not take effect for ${Label}: FileVersion='$fv' (expected to start with '$Version')."
    }
    $size = (Get-Item -LiteralPath $OutExePath).Length
    Write-Host ("{0} published: {1} ({2:N0} bytes, FileVersion {3})" -f $Label, $OutExePath, $size, $fv) -ForegroundColor Green
}

$OldExe = Join-Path $PristineDir ('old\' + $AppNameExe)
$NewExe = Join-Path $PristineDir ('new\' + $AppNameExe)
try {
    Publish-DisposableBuild -Version $OldVersion -FileVersionValue $OldFileVersion -OutExePath $OldExe -Label 'OLD build'
    Publish-DisposableBuild -Version $NewVersion -FileVersionValue $NewFileVersion -OutExePath $NewExe -Label 'NEW build'
    Add-Pass 'BUILD' "Two disposable builds published with the disposable TEST trust key embedded (OLD $OldVersion / NEW $NewVersion)"
}
catch {
    Add-Fail 'BUILD' 'Publishing disposable builds' $_.Exception.Message
    throw
}

# ---------------------------------------------------------------------------
# Step 3 - Build the update feeds
# ---------------------------------------------------------------------------
Write-Host "`n=== Step 3: building local update feeds ===" -ForegroundColor Cyan

# Main feed: valid manifest + valid signature + genuine NEW executable.
New-SignedFeedManifest -FeedDirectory $FeedDir -DownloadExePath $NewExe -Version $NewVersion
Copy-Item -LiteralPath $NewExe -Destination (Join-Path $FeedDir ('downloads\' + $AppNameExe)) -Force
Add-Pass 'FEED' 'Main feed built (valid manifest, valid base64 signature, genuine NEW executable)'

# Invalid-signature feed: valid manifest, CORRUPT signature document.
New-SignedFeedManifest -FeedDirectory $BadSigFeedDir -DownloadExePath $NewExe -Version $NewVersion
$rng2 = [System.Security.Cryptography.RandomNumberGenerator]::Create()
$garbage = New-Object byte[] 384
$rng2.GetBytes($garbage)
$rng2.Dispose()
Write-TextNoBom -Path (Join-Path $BadSigFeedDir 'latest.json.sig') -Text ([Convert]::ToBase64String($garbage))
New-Item -ItemType Directory -Path (Join-Path $BadSigFeedDir 'downloads') -Force | Out-Null
Copy-Item -LiteralPath $NewExe -Destination (Join-Path $BadSigFeedDir ('downloads\' + $AppNameExe)) -Force
Add-Pass 'FEED' 'Invalid-signature feed built (signature replaced with random bytes)'

# Modified-executable feed: valid manifest + valid signature, but the download
# is the OLD executable (SHA-256 and size disagree with the signed manifest).
New-SignedFeedManifest -FeedDirectory $BadDlFeedDir -DownloadExePath $NewExe -Version $NewVersion
New-Item -ItemType Directory -Path (Join-Path $BadDlFeedDir 'downloads') -Force | Out-Null
Copy-Item -LiteralPath $OldExe -Destination (Join-Path $BadDlFeedDir ('downloads\' + $AppNameExe)) -Force
Add-Pass 'FEED' 'Modified-download feed built (downloaded executable does not match the signed manifest)'

# ---------------------------------------------------------------------------
# Step 4 - Scenario helpers
# ---------------------------------------------------------------------------
$AppExe = Join-Path $AppDir $AppNameExe
$StateFile = Join-Path $AppDir 'ABDiskAnalyzer.update-state.json'
$SettingsFile = Join-Path $AppDir 'ABDiskAnalyzer.settings.json'
$UpdateLog = Join-Path $AppDir 'ABDiskAnalyzer-update.log'

# Seeded portable settings. Enums MUST be numbers (STJ string enums break load).
# CheckForUpdatesOnStartup=false keeps the test fully offline: no background
# update check ever contacts abservers.com during the test.
$SeedSettings = @'
{
  "Theme": 1,
  "Language": "en",
  "ReadOnlyMode": false,
  "MaxConcurrency": 2,
  "UpdateCheckFrequency": 1,
  "CheckForUpdatesOnStartup": false,
  "DecimalPrecision": 3
}
'@

# Seeded settings for the UI-driver scenarios whose launches must prove the
# AUTOMATIC startup check behaviour: CheckForUpdatesOnStartup=true and
# UpdateCheckFrequency=0 (EveryLaunch). Enums MUST stay numbers (STJ string
# enums break the settings load and silently fall back to defaults).
$SeedSettingsAuto = @'
{
  "Theme": 1,
  "Language": "en",
  "ReadOnlyMode": false,
  "MaxConcurrency": 2,
  "UpdateCheckFrequency": 0,
  "CheckForUpdatesOnStartup": true,
  "DecimalPrecision": 3
}
'@

function Remove-AppDirectoryWithRetry {
    # A force-killed process can keep its image file locked for a short while, so
    # retry the removal instead of failing a scenario on a transient lock.
    for ($attempt = 1; $attempt -le 20; $attempt++) {
        try {
            if (Test-Path -LiteralPath $AppDir) { Remove-Item -LiteralPath $AppDir -Recurse -Force -ErrorAction Stop }
            break
        } catch {
            Start-Sleep -Milliseconds 500
        }
    }
    if (Test-Path -LiteralPath $AppDir) { throw "Could not remove the application directory: $AppDir" }
}

function Reset-AppDirectory {
    param([string]$Seed = $SeedSettings)
    # Fresh application directory: pristine OLD executable + seeded settings,
    # no state/backup/bundle/log leftovers from previous scenarios.
    Remove-AppDirectoryWithRetry
    New-Item -ItemType Directory -Path $AppDir -Force | Out-Null
    Copy-Item -LiteralPath $OldExe -Destination $AppExe -Force
    Write-JsonNoBom -Path $SettingsFile -Text $Seed
}

function Invoke-E2EChannelApp {
    <#  Launches the OLD build with the E2E channel argument. Returns a hashtable
        with ExitCode, StdOut, StdErr. Child TEMP/TMP point into the workspace so
        staging, helper copies and single-file extraction stay contained. #>
    param([string]$FeedDirectory, [int]$TimeoutSec = 180)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AppExe
    $psi.Arguments = '--ab-update-e2e "' + $FeedDirectory + '"'
    $psi.WorkingDirectory = $AppDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['TEMP'] = $TmpDir
    $psi.EnvironmentVariables['TMP'] = $TmpDir
    $psi.EnvironmentVariables['TMPDIR'] = $TmpDir

    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch { }
        throw "E2E channel application did not exit within $TimeoutSec s."
    }
    # The application the update helper relaunches inherits this process's stdout/
    # stderr pipe handles and keeps them open, so the read tasks may never reach
    # EOF. The exit code is the authoritative result and captured output is only
    # diagnostic, so bound the reads instead of deadlocking on inherited handles.
    $stdout = ''
    $stderr = ''
    try { if ($outTask.Wait(5000)) { $stdout = $outTask.Result } } catch { }
    try { if ($errTask.Wait(5000)) { $stderr = $errTask.Result } } catch { }
    return @{ ExitCode = $p.ExitCode; StdOut = $stdout; StdErr = $stderr }
}

function Invoke-E2EUiApp {
    <#  Launches the workspace application in UI-driver mode: the REAL WPF
        update notification window is shown by the real update-check path and
        driven through its real WPF command paths by the in-app driver. Returns
        a hashtable with ExitCode, StdOut, StdErr. Child TEMP/TMP point into the
        workspace so staging, helper copies and single-file extraction stay
        contained. The driver mode is selected via AB_E2E_UI_ACTION. #>
    param([string]$FeedDirectory, [string]$Action = 'install', [int]$TimeoutSec = 360)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AppExe
    $psi.Arguments = '--ab-update-e2e-ui "' + $FeedDirectory + '"'
    $psi.WorkingDirectory = $AppDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['TEMP'] = $TmpDir
    $psi.EnvironmentVariables['TMP'] = $TmpDir
    $psi.EnvironmentVariables['TMPDIR'] = $TmpDir
    $psi.EnvironmentVariables['AB_E2E_UI_ACTION'] = $Action

    # The driver truncates its durable protocol mirror at start (see
    # UpdateE2EUiDriver.Emit); delete any stale file first so a launch that never
    # reaches the driver cannot leave the previous launch's protocol lines behind
    # to be mistaken for this launch's result.
    $protocolPath = Join-Path $TmpDir ('ab-e2e-ui-protocol-' + $Action.ToLowerInvariant() + '.log')
    if (Test-Path -LiteralPath $protocolPath) { Remove-Item -LiteralPath $protocolPath -Force }

    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        try { $p.Kill() } catch { }
        throw "UI-driver application (action '$Action') did not exit within $TimeoutSec s."
    }
    $stopwatch.Stop()
    $stdout = ''
    $stderr = ''
    # In install mode the post-update relaunch inherits the stdout pipe write
    # handles, so the pipe never reaches EOF and the bounded ReadToEndAsync reads
    # above can yield '' even though the driver emitted its full protocol. Prefer
    # the driver's durable file mirror (immune to pipe EOF); fall back to the pipe
    # capture when the file is absent.
    if (Test-Path -LiteralPath $protocolPath) {
        try { $stdout = [System.IO.File]::ReadAllText($protocolPath) } catch { $stdout = '' }
    }
    if ($stdout -eq '') {
        try { if ($outTask.Wait(5000)) { $stdout = $outTask.Result } } catch { }
    }
    try { if ($errTask.Wait(5000)) { $stderr = $errTask.Result } } catch { }
    $protoExists = Test-Path -LiteralPath $protocolPath
    $protoLen = -1
    if ($protoExists) { try { $protoLen = (Get-Item -LiteralPath $protocolPath).Length } catch { $protoLen = -2 } }
    return @{ ExitCode = $p.ExitCode; StdOut = $stdout; StdErr = $stderr;
               ElapsedMs = $stopwatch.ElapsedMilliseconds; ProtocolPath = $protocolPath;
               ProtocolExists = $protoExists; ProtocolLength = $protoLen }
}

function Get-UiE2ELines {
    # Extracts the driver's machine-readable "UI-E2E|..." lines from captured output.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    return @($Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_.StartsWith('UI-E2E|') })
}

function Get-UiE2ECount {
    # Counts driver output lines whose payload starts with the given token.
    # $Lines can be $null: PowerShell unrolls an EMPTY array returned by
    # Get-UiE2ELines into $null at the assignment site.
    param([string[]]$Lines, [string]$Token)
    if ($null -eq $Lines) { return 0 }
    return @($Lines | Where-Object { $_.StartsWith(('UI-E2E|' + $Token)) }).Count
}

function Get-UiE2EFirst {
    # First driver output line whose payload starts with the given token.
    # Null-safe for the same reason as Get-UiE2ECount.
    param([string[]]$Lines, [string]$Token)
    if ($null -eq $Lines) { return '' }
    $match = @($Lines | Where-Object { $_.StartsWith(('UI-E2E|' + $Token)) } | Select-Object -First 1)
    if ($match.Count -gt 0) { return $match[0] }
    return ''
}

function Get-ErrSnippet {
    # First non-empty line of captured stderr, length-capped - diagnostic only,
    # so a failed launch explains itself instead of showing an empty detail.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $first = @($Text -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1)
    if ($first.Count -eq 0) { return '' }
    $s = $first[0].Trim()
    if ($s.Length -gt 300) { $s = $s.Substring(0, 300) }
    return $s
}

function Get-WorkspaceAppProcess {
    # Processes whose image is the workspace application executable - i.e. only
    # processes THIS script caused to run. Never touches any other instance.
    $found = @()
    Get-Process -Name 'ABDiskAnalyzer' -ErrorAction SilentlyContinue | ForEach-Object {
        try { if ($_.Path -eq $AppExe) { $found += $_ } } catch { }
    }
    return $found
}

function Wait-ForState {
    param([string]$ExpectedState, [int]$TimeoutSec = 180)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $StateFile) {
            try {
                $state = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
                if ($state.state -eq $ExpectedState) { return $state }
            } catch { }
        }
        Start-Sleep -Milliseconds 200
    }
    return $null
}

function Stop-WorkspaceAppProcesses {
    # Stops ONLY the processes this script caused to run (image path == workspace exe).
    Get-WorkspaceAppProcess | ForEach-Object {
        try { Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
    # Wait for the killed processes to fully exit so their image files are released
    # before the next scenario removes the application directory.
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if ((Get-WorkspaceAppProcess).Count -eq 0) { break }
        Start-Sleep -Milliseconds 250
    }
}

function Get-UpdateLogText {
    if (Test-Path -LiteralPath $UpdateLog) {
        try { return (Get-Content -LiteralPath $UpdateLog -Raw) } catch { return '' }
    }
    return ''
}

# ---------------------------------------------------------------------------
# Scenario A - successful update, replacement, restart, version, settings, cleanup
# ---------------------------------------------------------------------------
Write-Host "`n=== Scenario A: successful update installation ===" -ForegroundColor Cyan
Reset-AppDirectory
$oldSha = Get-Sha256Hex $OldExe
$newSha = Get-Sha256Hex $NewExe

try {
    $run = Invoke-E2EChannelApp -FeedDirectory $FeedDir
    $combined = $run.StdOut + "`n" + $run.StdErr
    if ($run.ExitCode -ne 0) {
        Add-Fail 'A' 'Update check + installation pipeline reports success' "exit code $($run.ExitCode); output: $combined"
    } else {
        Add-Pass 'A' 'Update check + installation pipeline reports success (exit 0)'
    }

    # The helper replaces the executable, relaunches the NEW application and the
    # new application confirms startup health after its window renders.
    $state = Wait-ForState -ExpectedState 'confirmed' -TimeoutSec 180
    if ($null -eq $state) {
        Add-Fail 'A' 'Startup health confirmed (state file reaches "confirmed")' "log: $(Get-UpdateLogText)"
    } else {
        Add-Pass 'A' 'Startup health confirmed (state file reaches "confirmed")' "newVersion=$($state.newVersion) rollbackCount=$($state.rollbackCount)"

        # Executable replacement: SHA-256 and FileVersion of the file in place.
        $actualSha = Get-Sha256Hex $AppExe
        $fv = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($AppExe).FileVersion
        if ($actualSha -eq $newSha -and $fv.StartsWith($NewVersion)) {
            Add-Pass 'A' 'Executable replacement verified (SHA-256 matches NEW build, FileVersion ' + $fv + ')'
        } else {
            Add-Fail 'A' 'Executable replacement verified' "sha match=$($actualSha -eq $newSha) fileVersion=$fv"
        }

        # Successful application restart + correct running version: capture the
        # version reported by the relaunched process image before stopping it.
        $procs = Get-WorkspaceAppProcess
        $runningVersion = ''
        if ($procs.Count -ge 1) {
            try { $runningVersion = $procs[0].MainModule.FileVersionInfo.FileVersion } catch { }
            Add-Pass 'A' 'Application restarted successfully after update (process running from the replaced executable)' "process FileVersion='$runningVersion'"
            if ($runningVersion.StartsWith($NewVersion)) {
                Add-Pass 'A' 'Correct version following restart (running process reports ' + $NewVersion + ')'
            } else {
                Add-Fail 'A' 'Correct version following restart' "running FileVersion='$runningVersion'"
            }
            Stop-WorkspaceAppProcesses
        } else {
            Add-Fail 'A' 'Application restarted successfully after update' 'no workspace application process found'
            Add-Fail 'A' 'Correct version following restart' 'no running process to inspect'
        }

        # Settings preservation: the seeded portable settings survive the update.
        if (Test-Path -LiteralPath $SettingsFile) {
            try {
                $saved = Get-Content -LiteralPath $SettingsFile -Raw | ConvertFrom-Json
                $themeOk = ($saved.Theme -eq 1)
                $readOnlyOk = ($saved.ReadOnlyMode -eq $false)
                $precisionOk = ($saved.DecimalPrecision -eq 3)
                $updateOk = ($saved.CheckForUpdatesOnStartup -eq $false)
                if ($themeOk -and $readOnlyOk -and $precisionOk -and $updateOk) {
                    Add-Pass 'A' 'Application settings preserved across the update (Theme=1, ReadOnlyMode=false, DecimalPrecision=3, CheckForUpdatesOnStartup=false)'
                } else {
                    Add-Fail 'A' 'Application settings preserved across the update' "Theme=$($saved.Theme) ReadOnlyMode=$($saved.ReadOnlyMode) DecimalPrecision=$($saved.DecimalPrecision) CheckForUpdatesOnStartup=$($saved.CheckForUpdatesOnStartup)"
                }
            } catch {
                Add-Fail 'A' 'Application settings preserved across the update' $_.Exception.Message
            }
        } else {
            Add-Fail 'A' 'Application settings preserved across the update' 'settings file missing'
        }

        # Cleanup of temporary update files: no .pending, no rollback backup left
        # behind (the backup is removed only after health confirmation), no
        # helper/staging leftovers in the redirected temp folder.
        $pending = Test-Path -LiteralPath ($AppExe + '.pending')
        $rollback = Test-Path -LiteralPath ($AppExe + '.abrollback')
        if (-not $pending -and -not $rollback) {
            Add-Pass 'A' 'Temporary update files cleaned (no .pending, no .abrollback beside the executable)'
        } else {
            Add-Fail 'A' 'Temporary update files cleaned' "pending=$pending backup=$rollback"
        }

        $helperDirs = @(Get-ChildItem -Path $TmpDir -Directory -Filter 'ABDiskAnalyzer-update-*' -ErrorAction SilentlyContinue)
        if ($helperDirs.Count -eq 0) {
            Add-Pass 'A' 'Helper/staging temporary directories cleaned (%TEMP% contains no ABDiskAnalyzer-update-* leftovers)'
        } else {
            Add-Note 'A' 'Helper/staging temporary directories cleaned' "$($helperDirs.Count) leftover directory(ies) - helper deletes its copy best-effort"
        }
    }
}
catch {
    Add-Fail 'A' 'Scenario execution' $_.Exception.Message
}
finally {
    Stop-WorkspaceAppProcesses
}

# ---------------------------------------------------------------------------
# Scenario B - invalid signature rejection
# ---------------------------------------------------------------------------
Write-Host "`n=== Scenario B: invalid signature rejection ===" -ForegroundColor Cyan
Reset-AppDirectory
try {
    $run = Invoke-E2EChannelApp -FeedDirectory $BadSigFeedDir
    $combined = ($run.StdOut + "`n" + $run.StdErr).Trim()
    if ($run.ExitCode -eq 1) {
        Add-Pass 'B' 'Invalid signature rejected (update refused, exit code 1)'
    } else {
        Add-Fail 'B' 'Invalid signature rejected' "exit code $($run.ExitCode); output: $combined"
    }
    $shaAfter = Get-Sha256Hex $AppExe
    $stateExists = Test-Path -LiteralPath $StateFile
    $pendingExists = Test-Path -LiteralPath ($AppExe + '.pending')
    if ($shaAfter -eq $oldSha -and -not $stateExists -and -not $pendingExists) {
        Add-Pass 'B' 'No side effects: executable unchanged, no state file, no staged pending file'
    } else {
        Add-Fail 'B' 'No side effects' "shaUnchanged=$($shaAfter -eq $oldSha) stateExists=$stateExists pendingExists=$pendingExists"
    }
    if ($combined -match 'signature') {
        Add-Pass 'B' 'Rejection is reported as a signature verification failure'
    } else {
        Add-Note 'B' 'Rejection message mentions the signature' "output: $combined"
    }
}
catch {
    Add-Fail 'B' 'Scenario execution' $_.Exception.Message
}

# ---------------------------------------------------------------------------
# Scenario C - modified executable rejection (SHA-256 mismatch)
# ---------------------------------------------------------------------------
Write-Host "`n=== Scenario C: modified executable rejection ===" -ForegroundColor Cyan
Reset-AppDirectory
try {
    $run = Invoke-E2EChannelApp -FeedDirectory $BadDlFeedDir
    $combined = ($run.StdOut + "`n" + $run.StdErr).Trim()
    if ($run.ExitCode -eq 1) {
        Add-Pass 'C' 'Modified downloaded executable rejected (installation refused, exit code 1)'
    } else {
        Add-Fail 'C' 'Modified downloaded executable rejected' "exit code $($run.ExitCode); output: $combined"
    }
    $shaAfter = Get-Sha256Hex $AppExe
    $stateExists = Test-Path -LiteralPath $StateFile
    $pendingExists = Test-Path -LiteralPath ($AppExe + '.pending')
    if ($shaAfter -eq $oldSha -and -not $stateExists -and -not $pendingExists) {
        Add-Pass 'C' 'No side effects: executable unchanged, no state file, no staged pending file'
    } else {
        Add-Fail 'C' 'No side effects' "shaUnchanged=$($shaAfter -eq $oldSha) stateExists=$stateExists pendingExists=$pendingExists"
    }
}
catch {
    Add-Fail 'C' 'Scenario execution' $_.Exception.Message
}

# ---------------------------------------------------------------------------
# Scenario D - failed startup detection + automatic rollback
# ---------------------------------------------------------------------------
Write-Host "`n=== Scenario D: failed startup detection + automatic rollback ===" -ForegroundColor Cyan
$scenarioD = $false
for ($attempt = 1; $attempt -le $RollbackRaceAttempts -and -not $scenarioD; $attempt++) {
    Write-Host "  attempt $attempt of $RollbackRaceAttempts" -ForegroundColor Gray
    Reset-AppDirectory
    try {
        $run = Invoke-E2EChannelApp -FeedDirectory $FeedDir
        if ($run.ExitCode -ne 0) {
            Add-Fail 'D' "Attempt ${attempt}: update pipeline reports success" "exit code $($run.ExitCode); output: $(($run.StdOut + "`n" + $run.StdErr).Trim())"
            continue
        }

        # Kill race: terminate the newly installed application as soon as it
        # appears, BEFORE it can render and confirm startup health. Only
        # processes whose image is the workspace executable are ever stopped.
        $killed = $false
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline -and -not $killed) {
            foreach ($proc in (Get-WorkspaceAppProcess)) {
                try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; $killed = $true } catch { }
            }
            Start-Sleep -Milliseconds 50
        }
        if (-not $killed) {
            Add-Fail 'D' "Attempt ${attempt}: failed-startup injection" 'the new application never appeared as a process (or could not be stopped)'
            continue
        }

        # The helper must detect the abnormal termination, restore the backup and
        # record the rollback. It then relaunches the previous version.
        $state = Wait-ForState -ExpectedState 'rolled-back' -TimeoutSec 90
        if ($null -eq $state) {
            Add-Fail 'D' "Attempt ${attempt}: rollback recorded" "state never reached 'rolled-back'; log: $(Get-UpdateLogText)"
            continue
        }

        $shaAfter = Get-Sha256Hex $AppExe
        $failedExists = Test-Path -LiteralPath ($AppExe + '.failed')
        $logText = Get-UpdateLogText
        Stop-WorkspaceAppProcesses   # the helper relaunched the previous version; stop it
        Start-Sleep -Milliseconds 500
        Stop-WorkspaceAppProcesses

        if ($shaAfter -eq $oldSha) {
            Add-Pass 'D' "Attempt ${attempt}: failed startup detected; previous executable restored automatically (SHA-256 matches OLD build)"
            if ($state.rollbackCount -ge 1) {
                Add-Pass 'D' "Attempt ${attempt}: rollback recorded in state (rollbackCount=$($state.rollbackCount), lastError present=$([bool]$state.lastError))"
            } else {
                Add-Fail 'D' "Attempt ${attempt}: rollback recorded in state" "rollbackCount=$($state.rollbackCount)"
            }
            if ($failedExists) {
                Add-Pass 'D' "Attempt ${attempt}: failed new executable preserved as diagnostics (.failed)"
            } else {
                Add-Note 'D' "Attempt ${attempt}: failed new executable preserved as diagnostics" '.failed file not present'
            }
            if ($logText -match 'roll') {
                Add-Pass 'D' "Attempt ${attempt}: helper diagnostics log records the rollback"
            } else {
                Add-Note 'D' "Attempt ${attempt}: helper diagnostics log records the rollback" "log: $logText"
            }
            $scenarioD = $true
        } else {
            Add-Fail 'D' "Attempt ${attempt}: failed startup detected; previous executable restored" "executable SHA does not match the OLD build after rollback"
            # Keep trying: the loop guard / restore may still be in flight.
        }
    }
    catch {
        Add-Fail 'D' "Attempt ${attempt}: scenario execution" $_.Exception.Message
    }
    finally {
        Stop-WorkspaceAppProcesses
    }
}
if (-not $scenarioD) {
    Add-Fail 'D' 'Failed startup detection + automatic rollback' "no attempt within $RollbackRaceAttempts produced a verified rollback"
}

# ---------------------------------------------------------------------------
# Scenario E - cancellation (documented)
# ---------------------------------------------------------------------------
Add-Note 'E' 'Update cancellation' 'Cancellation paths are covered by the automated unit tests (T41 download cancellation, T29/T38 cancellation guards); the E2E channel is deliberately non-interactive, so cancellation is not re-tested here.'

# ---------------------------------------------------------------------------
# Scenario F - UI-driven update installation (STEP 71.1 phase 2)
#
# The REAL WPF UpdateWindow is shown by the real update-check path inside the
# disposable OLD build; the in-app UI driver clicks the REAL "Update now"
# button through its real WPF command path. Verifies the 16 numbered steps of
# the phase-2 contract. The standard seed (CheckForUpdatesOnStartup=false)
# keeps the test offline: the driver triggers the check through the REAL manual
# check command path, and the post-update relaunched application (running
# WITHOUT the driver and WITHOUT the transport override) never contacts the
# real feed.
# ---------------------------------------------------------------------------
Write-Host "`n=== Scenario F: UI-driven update installation (16-step contract) ===" -ForegroundColor Cyan
Reset-AppDirectory
$oldSha = Get-Sha256Hex $OldExe
$newSha = Get-Sha256Hex $NewExe

try {
    $run = Invoke-E2EUiApp -FeedDirectory $FeedDir -Action 'install' -TimeoutSec 360
    $uiLines = Get-UiE2ELines -Text ($run.StdOut + "`n" + $run.StdErr)
    $failLines = @($uiLines | Where-Object { $_.StartsWith('UI-E2E|FAIL') })

    # Out-of-process facts for steps 10-16, gathered once after the driver exits.
    $state = Wait-ForState -ExpectedState 'confirmed' -TimeoutSec 180
    $actualSha = ''
    $fvAfter = ''
    if (Test-Path -LiteralPath $AppExe) {
        $actualSha = Get-Sha256Hex $AppExe
        $fvAfter = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($AppExe).FileVersion
    }

    # Steps 12/13: wait for a process running the NEW version. The update helper
    # shares the image path during the replacement window, so a process match
    # alone is not sufficient evidence of the NEW version - poll for the version.
    $procsAfter = @()
    $runningVersion = ''
    $deadlineF = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadlineF) {
        $procsAfter = @(Get-WorkspaceAppProcess)
        $runningVersion = ''
        foreach ($p in $procsAfter) {
            try {
                $fv = $p.MainModule.FileVersionInfo.FileVersion
                if ($fv -and $fv.StartsWith($NewVersion)) { $runningVersion = $fv; break }
            } catch { }
        }
        if ($runningVersion) { break }
        Start-Sleep -Milliseconds 500
    }

    # Step 1 - launch: the disposable OLD build started and the driver took control.
    if ($run.ExitCode -eq 0 -and
        (Get-UiE2ECount $uiLines 'MODE install') -ge 1 -and
        (Get-UiE2ECount $uiLines ('INSTALLEDVERSION ' + $OldVersion)) -ge 1 -and
        $failLines.Count -eq 0) {
        Add-Pass 'F' 'Step 1: disposable OLD build launched; UI driver entered install mode (exit 0, no FAIL lines)'
    } else {
        Add-Fail 'F' 'Step 1: launch' "exit=$($run.ExitCode) failLines=$($failLines -join '; ') stderr=$(Get-ErrSnippet $run.StdErr)"
    }

    # Step 2 - discovery: the newer disposable signed release was discovered
    # through the real check path (manifest + signature fetched via the trusted transport).
    $feedCount = Get-UiE2ECount $uiLines 'FEEDREQUEST'
    if ($feedCount -ge 2 -and $failLines.Count -eq 0) {
        Add-Pass 'F' 'Step 2: newer signed release discovered through the real check path' "feedRequests=$feedCount"
    } else {
        Add-Fail 'F' 'Step 2: discovery' "feedRequests=$feedCount failLines=$($failLines -join '; ')"
    }

    # Step 3 - the real UpdateWindow was displayed.
    $windowLine = Get-UiE2EFirst $uiLines 'WINDOW title='
    if ($windowLine -ne '' -and (Get-UiE2ECount $uiLines 'WINDOWSEEN count=1') -eq 1) {
        Add-Pass 'F' 'Step 3: the real UpdateWindow was displayed by the real update-check path' $windowLine
    } else {
        Add-Fail 'F' 'Step 3: UpdateWindow displayed' "windowLine='$windowLine' windowsSeenCount=$((Get-UiE2ECount $uiLines 'WINDOWSEEN count=1'))"
    }

    # Step 4 - current and available versions confirmed.
    $versionsLine = Get-UiE2EFirst $uiLines ('VERSIONS current=' + $OldVersion + ' latest=' + $NewVersion)
    if ($versionsLine -ne '') {
        Add-Pass 'F' 'Step 4: current and available versions confirmed in the window' $versionsLine
    } else {
        Add-Fail 'F' 'Step 4: versions confirmed' "versionsLine='$versionsLine'"
    }

    # Step 5 - release date and download size shown.
    $notesLine = Get-UiE2EFirst $uiLines 'NOTES releaseDate='
    if ($notesLine -match 'releaseDate=\d{4}-\d{2}-\d{2}' -and $notesLine -match 'downloadSize=\S') {
        Add-Pass 'F' 'Step 5: release notes metadata and download size shown' $notesLine
    } else {
        Add-Fail 'F' 'Step 5: release notes metadata' "notesLine='$notesLine'"
    }

    # Step 6 - "Update now" enabled.
    $buttonLine = Get-UiE2EFirst $uiLines 'BUTTON UPDATE enabled=True visible=True'
    if ($buttonLine -ne '') {
        Add-Pass 'F' 'Step 6: "Update now" button enabled and visible' $buttonLine
    } else {
        Add-Fail 'F' 'Step 6: "Update now" enabled' "buttonLine='$buttonLine'"
    }

    # Step 7 - the actual button was invoked through its real WPF command path.
    $clickedLine = Get-UiE2EFirst $uiLines 'CLICKED UPDATE'
    if ($clickedLine -ne '' -and $failLines.Count -eq 0) {
        Add-Pass 'F' 'Step 7: "Update now" invoked through the real WPF command path' $clickedLine
    } else {
        Add-Fail 'F' 'Step 7: command invocation' "clickedLine='$clickedLine' failLines=$($failLines -join '; ')"
    }

    # Step 8 - download progress observed.
    $progressLines = @($uiLines | Where-Object { $_.StartsWith('UI-E2E|PROGRESS value=') })
    $maxProgress = 0.0
    foreach ($pl in $progressLines) {
        if ($pl -match 'value=([0-9]+(?:\.[0-9]+)?)') {
            $v = [double]$Matches[1]
            if ($v -gt $maxProgress) { $maxProgress = $v }
        }
    }
    if ($progressLines.Count -ge 2 -and $maxProgress -gt 0) {
        Add-Pass 'F' 'Step 8: download progress observed on the real progress UI' "observations=$($progressLines.Count) maxValue=$maxProgress"
    } else {
        Add-Fail 'F' 'Step 8: download progress' "observations=$($progressLines.Count) maxValue=$maxProgress"
    }

    # Steps 9 + 11 - signature and executable integrity. The installation pipeline
    # verifies the RSA-PSS signature BEFORE any field is trusted and the download's
    # SHA-256/size against the signed manifest; a successful install plus the
    # byte-identical replacement is the proof that both gates ran and passed.
    if ($actualSha -eq $newSha) {
        Add-Pass 'F' 'Step 9: signature verified before any field was trusted and download SHA-256 matched the signed manifest (installation proceeded only after both gates)' "exeSha=$actualSha"
    } else {
        Add-Fail 'F' 'Step 9: signature/integrity gates' "exeSha=$actualSha expectedSha=$newSha"
    }
    if ($actualSha -eq $newSha -and $fvAfter.StartsWith($NewVersion)) {
        Add-Pass 'F' 'Step 11: executable replacement verified (SHA-256 matches NEW build, FileVersion ' + $fvAfter + ')'
    } else {
        Add-Fail 'F' 'Step 11: executable replacement' "exeSha=$actualSha fileVersion=$fvAfter"
    }

    # Step 10 - the installation helper executed. The helper is an independent
    # temporary copy of the executable run with --ab-update-helper; it writes its
    # own diagnostics ("Helper: ..." lines) to ABDiskAnalyzer-update.log beside
    # the updated executable, and on the success path records "Helper: startup
    # health confirmed by the new application; update complete." shortly after
    # the state file reaches "confirmed". ONLY the helper writes that log, so its
    # "Helper:" lines are direct out-of-process evidence of helper execution.
    # Poll briefly: the helper writes the line just after the state confirmation
    # that Wait-ForState (gathered above) already observed.
    $logTextF10 = ''
    $step10Deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $step10Deadline) {
        $logTextF10 = Get-UpdateLogText
        if ($logTextF10 -match 'Helper:') { break }
        Start-Sleep -Milliseconds 500
    }
    if ($logTextF10 -match 'Helper:') {
        Add-Pass 'F' 'Step 10: installation helper executed (helper diagnostics log beside the updated executable records the handoff)' "logText=$($logTextF10 -replace "`r?`n", ' / ')"
    } else {
        Add-Fail 'F' 'Step 10: installation helper execution' "no 'Helper:' lines in the update log; logText=$($logTextF10 -replace "`r?`n", ' / ')"
    }

    # Steps 12 + 13 - automatic application restart and successful new-version launch.
    if ($procsAfter.Count -ge 1) {
        Add-Pass 'F' 'Step 12: application restarted automatically after update' 'relaunched process found (image = workspace executable)'
        if ($runningVersion.StartsWith($NewVersion)) {
            Add-Pass 'F' 'Step 13: the new version launched successfully (running process FileVersion ' + $runningVersion + ')'
        } else {
            Add-Fail 'F' 'Step 13: new version launch' "running FileVersion='$runningVersion'"
        }
    } else {
        Add-Fail 'F' 'Step 12: automatic restart' 'no workspace application process found'
        Add-Fail 'F' 'Step 13: new version launch' 'no running process to inspect'
    }

    # Step 14 - settings preservation.
    if (Test-Path -LiteralPath $SettingsFile) {
        try {
            $saved = Get-Content -LiteralPath $SettingsFile -Raw | ConvertFrom-Json
            if ($saved.Theme -eq 1 -and $saved.ReadOnlyMode -eq $false -and
                $saved.DecimalPrecision -eq 3 -and $saved.CheckForUpdatesOnStartup -eq $false) {
                Add-Pass 'F' 'Step 14: application settings preserved across the update (Theme=1, ReadOnlyMode=false, DecimalPrecision=3, CheckForUpdatesOnStartup=false)'
            } else {
                Add-Fail 'F' 'Step 14: settings preservation' "Theme=$($saved.Theme) ReadOnlyMode=$($saved.ReadOnlyMode) DecimalPrecision=$($saved.DecimalPrecision) CheckForUpdatesOnStartup=$($saved.CheckForUpdatesOnStartup)"
            }
        } catch {
            Add-Fail 'F' 'Step 14: settings preservation' $_.Exception.Message
        }
    } else {
        Add-Fail 'F' 'Step 14: settings preservation' 'settings file missing'
    }

    # Step 15 - post-update health confirmation.
    if ($null -ne $state) {
        Add-Pass 'F' 'Step 15: post-update health confirmed (state file reaches "confirmed")' "newVersion=$($state.newVersion) rollbackCount=$($state.rollbackCount)"
    } else {
        Add-Fail 'F' 'Step 15: health confirmation' "state never reached 'confirmed'; log: $(Get-UpdateLogText)"
    }

    # Step 16 - obsolete temporary update artifacts cleaned up as designed.
    $pendingLeft = Test-Path -LiteralPath ($AppExe + '.pending')
    $rollbackLeft = Test-Path -LiteralPath ($AppExe + '.abrollback')
    if (-not $pendingLeft -and -not $rollbackLeft) {
        Add-Pass 'F' 'Step 16: temporary update files cleaned (no .pending, no .abrollback beside the executable)'
    } else {
        Add-Fail 'F' 'Step 16: temporary file cleanup' "pending=$pendingLeft rollback=$rollbackLeft"
    }
    $helperDirs = @(Get-ChildItem -Path $TmpDir -Directory -Filter 'ABDiskAnalyzer-update-*' -ErrorAction SilentlyContinue)
    if ($helperDirs.Count -eq 0) {
        Add-Pass 'F' 'Step 16: helper/staging temporary directories cleaned (%TEMP% contains no ABDiskAnalyzer-update-* leftovers)'
    } else {
        Add-Note 'F' 'Step 16: helper/staging temporary directories cleaned' "$($helperDirs.Count) leftover directory(ies) - helper deletes its copy best-effort"
    }

    if ($failLines.Count -gt 0) {
        Add-Fail 'F' 'Driver reported failure line(s)' ($failLines -join ' | ')
    }
}
catch {
    Add-Fail 'F' 'Scenario execution' $_.Exception.Message
}
finally {
    Stop-WorkspaceAppProcesses
}

# ---------------------------------------------------------------------------
# Scenario G - Skip this version (UI command path): suppression + manual check
# ---------------------------------------------------------------------------
Write-Host "`n=== Scenario G: Skip this version (UI) -> automatic suppression -> manual check still shows ===" -ForegroundColor Cyan
Reset-AppDirectory -Seed $SeedSettingsAuto
$oldShaG = Get-Sha256Hex $OldExe
try {
    # Launch 1: the AUTOMATIC startup check shows the window; the driver clicks the
    # REAL "Skip this version" button through its real WPF command path.
    $runG1 = Invoke-E2EUiApp -FeedDirectory $FeedDir -Action 'skip' -TimeoutSec 120
    $uiG1 = Get-UiE2ELines -Text ($runG1.StdOut + "`n" + $runG1.StdErr)
    $failG1 = @($uiG1 | Where-Object { $_.StartsWith('UI-E2E|FAIL') })
    if ($runG1.ExitCode -eq 0 -and
        (Get-UiE2ECount $uiG1 'WINDOWSEEN count=1') -eq 1 -and
        (Get-UiE2ECount $uiG1 'BUTTON SKIP enabled=True') -ge 1 -and
        (Get-UiE2ECount $uiG1 'CLICKED SKIP') -ge 1 -and
        (Get-UiE2ECount $uiG1 'WINDOWCLOSED mode=skip') -ge 1 -and
        (Get-UiE2ECount $uiG1 'DONE') -eq 1 -and $failG1.Count -eq 0) {
        Add-Pass 'G' 'Skip button clicked through the real WPF command path (window shown, click honoured, window closed, clean exit)'
    } else {
        Add-Fail 'G' 'Skip button click' "exit=$($runG1.ExitCode) fail=$($failG1 -join '; ') stderr=$(Get-ErrSnippet $runG1.StdErr) lines=$($uiG1 -join ' | ')"
    }

    # The skipped version is persisted in the portable settings file.
    $skippedOk = $false
    if (Test-Path -LiteralPath $SettingsFile) {
        try {
            $savedG = Get-Content -LiteralPath $SettingsFile -Raw | ConvertFrom-Json
            $skippedOk = ($savedG.SkippedUpdateVersion -eq $NewVersion)
        } catch { }
    }
    if ($skippedOk) {
        Add-Pass 'G' "SkippedUpdateVersion persisted in the portable settings file (= $NewVersion)"
    } else {
        Add-Fail 'G' 'SkippedUpdateVersion persisted' 'settings file missing or SkippedUpdateVersion differs'
    }

    # No installation side effects: the executable is untouched, no state file.
    $shaAfterG = Get-Sha256Hex $AppExe
    if ($shaAfterG -eq $oldShaG -and -not (Test-Path -LiteralPath $StateFile)) {
        Add-Pass 'G' 'No installation side effects from skipping (executable unchanged, no state file)'
    } else {
        Add-Fail 'G' 'No installation side effects from skipping' "shaUnchanged=$($shaAfterG -eq $oldShaG) stateExists=$(Test-Path -LiteralPath $StateFile)"
    }
    Stop-WorkspaceAppProcesses

    # Launch 2: observe-only. The automatic startup check must be SUPPRESSED: the
    # feed is still requested (the check runs), but no notification window appears.
    $runG2 = Invoke-E2EUiApp -FeedDirectory $FeedDir -Action 'observe-only' -TimeoutSec 120
    $uiG2 = Get-UiE2ELines -Text ($runG2.StdOut + "`n" + $runG2.StdErr)
    $failG2 = @($uiG2 | Where-Object { $_.StartsWith('UI-E2E|FAIL') })
    $observeG2 = Get-UiE2EFirst $uiG2 'OBSERVE feedRequests='
    $obsFeed = -1; $obsWindows = -1
    if ($observeG2 -match 'feedRequests=([0-9]+) windowsSeen=([0-9]+)') {
        $obsFeed = [int]$Matches[1]; $obsWindows = [int]$Matches[2]
    }
    if ($runG2.ExitCode -eq 0 -and $obsWindows -eq 0 -and $obsFeed -ge 1 -and
        (Get-UiE2ECount $uiG2 'WINDOWSEEN count=') -eq 0 -and $failG2.Count -eq 0) {
        Add-Pass 'G' 'Automatic startup check suppressed after Skip (feed requested but no notification window)' "feedRequests=$obsFeed windowsSeen=$obsWindows"
    } else {
        # Diagnostics: elapsedMs separates an early clean exit (<5 s: rollback /
        # no-driver path) from a full 60 s observe-only watchdog run; proto shows
        # whether the driver's durable mirror file was created; orphans counts
        # workspace-image processes still alive at failure time (the App.xaml.cs
        # rollback path relaunches the exe without arguments, leaving an orphan).
        $orphG2 = @(Get-WorkspaceAppProcess).Count
        Add-Fail 'G' 'Automatic suppression after Skip' "exit=$($runG2.ExitCode) observe='$observeG2' fail=$($failG2 -join '; ') elapsedMs=$($runG2.ElapsedMs) proto=$($runG2.ProtocolExists)/$($runG2.ProtocolLength) orphans=$orphG2 lines=$($uiG2 -join ' | ')"
    }
    Stop-WorkspaceAppProcesses

    # Launch 3: observe-manual. A MANUAL check must still show the window even
    # though the version is skipped (manual checks are never suppressed). The
    # automatic check at startup is suppressed, so exactly ONE window appears.
    $runG3 = Invoke-E2EUiApp -FeedDirectory $FeedDir -Action 'observe-manual' -TimeoutSec 120
    $uiG3 = Get-UiE2ELines -Text ($runG3.StdOut + "`n" + $runG3.StdErr)
    $failG3 = @($uiG3 | Where-Object { $_.StartsWith('UI-E2E|FAIL') })
    if ($runG3.ExitCode -eq 0 -and
        (Get-UiE2ECount $uiG3 'MANUALWINDOW seen=yes') -eq 1 -and
        (Get-UiE2ECount $uiG3 'WINDOWSEEN count=1') -eq 1 -and $failG3.Count -eq 0) {
        Add-Pass 'G' 'Manual check after skipping still shows the update window (exactly one window: the automatic check was suppressed, the manual check was not)'
    } else {
        Add-Fail 'G' 'Manual check after skipping' "exit=$($runG3.ExitCode) fail=$($failG3 -join '; ') lines=$($uiG3 -join ' | ')"
    }
}
catch {
    Add-Fail 'G' 'Scenario execution' $_.Exception.Message
}
finally {
    Stop-WorkspaceAppProcesses
}

# ---------------------------------------------------------------------------
# Scenario H - Remind me later (UI command path): automatic suppression
# ---------------------------------------------------------------------------
Write-Host "`n=== Scenario H: Remind me later (UI) -> automatic suppression ===" -ForegroundColor Cyan
Reset-AppDirectory -Seed $SeedSettingsAuto
$oldShaH = Get-Sha256Hex $OldExe
try {
    # Launch 1: the automatic startup check shows the window; the driver clicks the
    # REAL "Remind me later" button through its real WPF command path.
    $runH1 = Invoke-E2EUiApp -FeedDirectory $FeedDir -Action 'remind' -TimeoutSec 120
    $uiH1 = Get-UiE2ELines -Text ($runH1.StdOut + "`n" + $runH1.StdErr)
    $failH1 = @($uiH1 | Where-Object { $_.StartsWith('UI-E2E|FAIL') })
    if ($runH1.ExitCode -eq 0 -and
        (Get-UiE2ECount $uiH1 'WINDOWSEEN count=1') -eq 1 -and
        (Get-UiE2ECount $uiH1 'BUTTON REMIND enabled=True') -ge 1 -and
        (Get-UiE2ECount $uiH1 'CLICKED REMIND') -ge 1 -and
        (Get-UiE2ECount $uiH1 'WINDOWCLOSED mode=remind') -ge 1 -and
        (Get-UiE2ECount $uiH1 'DONE') -eq 1 -and $failH1.Count -eq 0) {
        Add-Pass 'H' 'Remind button clicked through the real WPF command path (window shown, click honoured, window closed, clean exit)'
    } else {
        Add-Fail 'H' 'Remind button click' "exit=$($runH1.ExitCode) fail=$($failH1 -join '; ') stderr=$(Get-ErrSnippet $runH1.StdErr) lines=$($uiH1 -join ' | ')"
    }

    # RemindLaterUntilUtc persisted as a future UTC timestamp.
    $remindOk = $false
    if (Test-Path -LiteralPath $SettingsFile) {
        try {
            $savedH = Get-Content -LiteralPath $SettingsFile -Raw | ConvertFrom-Json
            $raw = $savedH.RemindLaterUntilUtc
            if ($raw) {
                $remindUtc = [datetime]::Parse([string]$raw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
                $remindOk = ($remindUtc -gt [datetime]::UtcNow)
            }
        } catch { }
    }
    if ($remindOk) {
        Add-Pass 'H' 'RemindLaterUntilUtc persisted in the portable settings file (future UTC deadline)'
    } else {
        Add-Fail 'H' 'RemindLaterUntilUtc persisted' 'settings file missing, absent or not a future deadline'
    }

    # No installation side effects: the executable is untouched, no state file.
    $shaAfterH = Get-Sha256Hex $AppExe
    if ($shaAfterH -eq $oldShaH -and -not (Test-Path -LiteralPath $StateFile)) {
        Add-Pass 'H' 'No installation side effects from reminding (executable unchanged, no state file)'
    } else {
        Add-Fail 'H' 'No installation side effects from reminding' "shaUnchanged=$($shaAfterH -eq $oldShaH) stateExists=$(Test-Path -LiteralPath $StateFile)"
    }
    Stop-WorkspaceAppProcesses

    # Launch 2: observe-only. The automatic startup check must be SUPPRESSED while
    # the reminder window is active: the feed is still requested, no window appears.
    $runH2 = Invoke-E2EUiApp -FeedDirectory $FeedDir -Action 'observe-only' -TimeoutSec 120
    $uiH2 = Get-UiE2ELines -Text ($runH2.StdOut + "`n" + $runH2.StdErr)
    $failH2 = @($uiH2 | Where-Object { $_.StartsWith('UI-E2E|FAIL') })
    $observeH2 = Get-UiE2EFirst $uiH2 'OBSERVE feedRequests='
    $obsFeedH = -1; $obsWindowsH = -1
    if ($observeH2 -match 'feedRequests=([0-9]+) windowsSeen=([0-9]+)') {
        $obsFeedH = [int]$Matches[1]; $obsWindowsH = [int]$Matches[2]
    }
    if ($runH2.ExitCode -eq 0 -and $obsWindowsH -eq 0 -and $obsFeedH -ge 1 -and
        (Get-UiE2ECount $uiH2 'WINDOWSEEN count=') -eq 0 -and $failH2.Count -eq 0) {
        Add-Pass 'H' 'Automatic startup check suppressed while the reminder is active (feed requested but no notification window)' "feedRequests=$obsFeedH windowsSeen=$obsWindowsH"
    } else {
        $orphH2 = @(Get-WorkspaceAppProcess).Count
        Add-Fail 'H' 'Automatic suppression while reminding' "exit=$($runH2.ExitCode) observe='$observeH2' fail=$($failH2 -join '; ') elapsedMs=$($runH2.ElapsedMs) proto=$($runH2.ProtocolExists)/$($runH2.ProtocolLength) orphans=$orphH2 lines=$($uiH2 -join ' | ')"
    }
}
catch {
    Add-Fail 'H' 'Scenario execution' $_.Exception.Message
}
finally {
    Stop-WorkspaceAppProcesses
}

# ---------------------------------------------------------------------------
# Summary + cleanup
# ---------------------------------------------------------------------------
Write-Host "`n=== Summary ===" -ForegroundColor Cyan
$failCount = 0
foreach ($line in $script:Results) {
    Write-Host $line
    if ($line.StartsWith('FAIL')) { $failCount++ }
}

# Restore the pre-test publish folder (a production release may live there).
try {
    if ($script:PublishDirExisted) {
        if (Test-Path -LiteralPath $PublishDir) { Remove-Item -LiteralPath $PublishDir -Recurse -Force }
        Copy-Item -LiteralPath $BackupDir -Destination $PublishDir -Recurse -Force
        Write-Host 'Original publish folder restored.' -ForegroundColor Gray
    } elseif (Test-Path -LiteralPath $PublishDir) {
        Remove-Item -LiteralPath $PublishDir -Recurse -Force
        Write-Host 'Disposable publish output removed (publish folder did not exist before the test).' -ForegroundColor Gray
    }
}
catch {
    Write-Warning "Could not restore the publish folder automatically: $($_.Exception.Message)"
}

# Workspace cleanup includes the disposable private key.
if ($KeepWorkspace) {
    Write-Host "Workspace kept: $Workspace (contains the DISPOSABLE private key - delete it when done)." -ForegroundColor Yellow
} else {
    Stop-WorkspaceAppProcesses
    Start-Sleep -Milliseconds 500
    try { Remove-Item -LiteralPath $Workspace -Recurse -Force } catch { Write-Warning "Workspace cleanup incomplete: $($_.Exception.Message) - remove manually: $Workspace" }
    Write-Host 'Workspace removed (including the disposable private key).' -ForegroundColor Gray
}

if ($failCount -gt 0) {
    Write-Host "`nE2E RESULT: $failCount check(s) FAILED." -ForegroundColor Red
    exit 1
}
Write-Host "`nE2E RESULT: all checks passed." -ForegroundColor Green
exit 0