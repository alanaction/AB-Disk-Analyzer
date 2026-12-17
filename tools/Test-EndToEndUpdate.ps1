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
    # Fresh application directory: pristine OLD executable + seeded settings,
    # no state/backup/bundle/log leftovers from previous scenarios.
    Remove-AppDirectoryWithRetry
    New-Item -ItemType Directory -Path $AppDir -Force | Out-Null
    Copy-Item -LiteralPath $OldExe -Destination $AppExe -Force
    Write-JsonNoBom -Path $SettingsFile -Text $SeedSettings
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