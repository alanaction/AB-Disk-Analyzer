<#
.SYNOPSIS
    Stages a SIGNED AB Disk Analyzer release candidate to the abservers.com staging
    area over OpenSSH SFTP (alias: abservers-deploy).

.DESCRIPTION
    NORMAL STAGING PATH (no -Rehearse):
        Uploads the release finals (EXE + manifest + signature, plus the portable
        ZIP with -IncludeZip) to /staging/disk-analyzer/ under UNIQUE
        temporary names, verifies the transfers (remote sizes AND download-back
        SHA-256 comparison against the local files), renames them into their final
        names, and ONLY THEN creates the VALIDATE trigger:
            ABDiskAnalyzer-<version>.exe
            latest.json
            latest.json.sig
        The VALIDATE trigger content is "{manifest SHA-256}  {version}" - the
        publication authorization hash over the EXACT signed manifest bytes.

    REHEARSAL PATH (-Rehearse):
        A SEPARATE request, used only AFTER the server validation of the normal staging
        has been independently confirmed by a human. It NEVER re-uploads the release
        artifacts and NEVER creates or touches VALIDATE. It verifies that the release
        artifacts are already staged remotely (download-back SHA-256 comparison) and
        ONLY THEN commits the correlated rehearsal request (its OWN requestId,
        operation='rehearsal', bound to the exact staged artifact identity - when
        server integration is explicitly enabled) and creates the DEPLOY-DRYRUN
        trigger. If the artifacts are not staged (or do not match), it refuses. The
        validation and rehearsal request identities remain separately retrievable on
        the server; a rehearsal result can never satisfy the validation requirement.

    SAFETY DESIGN (all fail closed):
      * refuses to stage anything unless the local candidate is complete, SIGNED and
        the signature verifies against the production public trust key;
      * refuses to stage a version that is not strictly newer than the authenticated
        production baseline;
      * the initial remote directory listing is fail-closed: a failed, timed-out or
        unparseable listing ABORTS staging before ANY transfer - remote state that is
        UNKNOWN is never treated as "empty", and a genuinely empty directory (listing
        succeeds, zero entries) is the only empty state accepted;
      * ONE shared structural listing parser (used by the initial inspection AND every
        recovery inspection/confirmation) accepts both conventional Unix `ls -l` output
        and Windows OpenSSH output (masked permissions, '?' link counts, numeric uid/gid,
        absolute remote paths, 'sftp>' command echoes, 'Mon DD HH:MM' and 'Mon DD YYYY'
        dates, filenames containing spaces) and normalizes everything to the exact
        immediate-child filenames of the configured staging directory; foreign paths,
        traversal, ambiguous duplicates and unsupported file types are rejected fail-closed;
      * trigger files (VALIDATE / DEPLOY-DRYRUN) NEVER participate in artifact backup
        or failure recovery: an unsuccessful staging operation cannot rewrite, remove
        or re-activate an existing trigger; recovery restores RELEASE ARTIFACTS only;
      * remote rename semantics are NEVER assumed: existing remote finals are handled
        explicitly (listed, backed down to a local backup directory before being
        replaced, and re-verified after replacement);
      * interrupted/failed transfers are cleaned up (this run's unique temporary
        uploads are removed; previously staged finals are protected by the local
        backup);
      * a same-session named mutex refuses CONCURRENT staging runs (STEP 69B.1.1);
        the durable journal remains the authoritative fail-closed gate across
        sessions and reboots;
      * the VALIDATE trigger is created ONLY after all three final artifacts are
        verified in place BY HASH; this script NEVER creates a production DEPLOY
        trigger;
      * SSH host identity verification is NEVER disabled (no -o options that weaken
        it); the operator's ~/.ssh/config must define the abservers-deploy alias
        with its known host key;
      * SFTP success proves TRANSFER only - this script never claims the server-side
        validation succeeded; after staging it reports the trigger state as PENDING
        and the operator must confirm the server validator outcome separately.

    NOTE: Claude must not run this against the production server without the explicit
    user authorization recorded for the staging step (see CLAUDE.md branch protection).
    The script hard-refuses to create VALIDATE or DEPLOY without explicit human
    invocation of this tool.

.EXAMPLE
    .\tools\Stage-Release.ps1                   # NORMAL staging upload (creates VALIDATE)
    .\tools\Stage-Release.ps1 -IncludeZip       # NORMAL staging upload + portable ZIP final
    .\tools\Stage-Release.ps1 -Rehearse         # SEPARATE rehearsal request (DEPLOY-DRYRUN),
                                                 # only after validation was independently confirmed

    Exit codes: 0 = staged + trigger created (validation PENDING); 1 = refused/failed.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$Version = '',
    [switch]$Rehearse,

    # Also stage the portable ZIP artifact (ABDiskAnalyzer-{version}-win-x64.zip) as a
    # fourth remote final. The signed manifest still authenticates the EXE only (the
    # v1.2.0 contract is unchanged); see ZIP-TRUST note below and SERVER-INTEGRATION-
    # CONTRACT.md for the proposed ZIP authentication mechanism (Step 69B).
    [switch]$IncludeZip,

    # Isolation seams (tests use a stub sftp and temp workspace).
    [string]$Workspace = '',
    [string]$PendingStatePath = '',
    [string]$ProjectRoot = '',
    [string]$SftpPath = 'sftp',
    [string]$TrustKeyPath = '',
    [string]$ProductionManifestUrl = '',
    [string]$ProductionSignatureUrl = '',

    # Upper bound for the UNCOMPRESSED size of the ZIP's single entry (decompression-
    # bomb defence). Enforced while streaming the entry; the archive's declared sizes
    # are never trusted. 0 = use the configured server-side maximum executable size.
    [long]$MaxEntryBytes = 0
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

$toolName = 'stage-release'

# Trigger files must NEVER participate in artifact backup or failure recovery: restoring
# an existing VALIDATE via an SFTP put could unintentionally re-activate the server-side
# systemd validation service during an unsuccessful staging operation. DEPLOY must never
# be created by this tool under any circumstances.
$triggerNames = @($ReleaseConfig.ValidateTriggerFile, $ReleaseConfig.RehearseTriggerFile, 'DEPLOY') | Select-Object -Unique

function Fail-Stage([string]$Message) {
    Write-Host "[FAIL] $Message" -ForegroundColor Red
    Write-ReleaseLog -Tool $toolName -Message $Message -Level 'ERROR'
    exit 1
}

# Normalizes a Windows local path for the OpenSSH sftp client (forward slashes are
# always accepted; backslashes inside quoted batch lines are not reliable across
# sftp client versions).
function ConvertTo-SftpLocalPath([string]$Path) {
    return ($Path -replace '\\', '/')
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
$zipName = "{0}-{1}-win-x64.zip" -f $ReleaseConfig.ExecutableBaseName, $targetVersion
$zipLocal = Join-Path $candidateDir $zipName
$manifestLocal = Join-Path $candidateDir 'latest.json'
$sigLocal = Join-Path $candidateDir 'latest.json.sig'
$remoteDir = $ReleaseConfig.RemoteStagingDir   # /staging/disk-analyzer/ (trailing slash)

Write-Host ("=== {0} {1} {2} ===" -f $(if ($Rehearse) { 'Rehearsal request' } else { 'Staging' }), $ReleaseConfig.AppName, $targetVersion)
Write-Host ("Candidate : {0}" -f $candidateDir)
Write-Host ("Remote    : {0}@{1}:{2}" -f '<ssh-alias>', $ReleaseConfig.SftpAlias, $remoteDir)

# ---------- preflight: complete, signed, verified candidate -------------------------------------------------

$requiredLocal = @($exeLocal, $manifestLocal, $sigLocal)
if ($IncludeZip) { $requiredLocal += $zipLocal }
foreach ($f in $requiredLocal) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) {
        Fail-Stage "required candidate artifact missing: $f (run Prepare-Release.ps1 then Sign-PreparedRelease.ps1)."
    }
}

# When staging the ZIP, re-verify its structure locally BEFORE any upload: exactly one
# entry named ABDiskAnalyzer.exe (unversioned), byte-identical to the standalone exe.
# The signed manifest authenticates the EXE only; the ZIP travels as an unauthenticated
# convenience artifact until the Step 69B trust mechanism lands (see docs).
if ($IncludeZip) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = $null
    try {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($zipLocal)
        $entries = @($zip.Entries)
        if ($entries.Count -ne 1 -or $entries[0].FullName -ne 'ABDiskAnalyzer.exe') {
            Fail-Stage ("ZIP structure invalid: expected exactly one entry named ABDiskAnalyzer.exe, got {0} entr(ies)." -f (@($entries | ForEach-Object { $_.FullName }) -join ','))
        }
        # Bounded streaming verification (Step 69A.1 section 4): count the UNCOMPRESSED
        # bytes while reading and hash incrementally. Never expand the entry into an
        # unbounded in-memory buffer; never trust the archive's declared sizes.
        $entryCap = if ($MaxEntryBytes -gt 0) { $MaxEntryBytes } else { [long]$ReleaseConfig.MaxExecutableBytes }
        $embeddedSha = (Get-Sha256Hex $exeLocal)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $s = $entries[0].Open()
            try {
                $buffer = New-Object byte[] 65536
                $total = [long]0
                $overLimit = $false
                while ($true) {
                    $read = $s.Read($buffer, 0, $buffer.Length)
                    if ($read -le 0) { break }
                    $total += $read
                    if ($total -gt $entryCap) { $overLimit = $true; break }
                    $null = $sha.TransformBlock($buffer, 0, $read, $null, 0)
                }
            } finally { $s.Dispose() }
            if ($overLimit) {
                Fail-Stage ("ZIP entry '{0}' exceeds the {1}-byte decompression limit." -f $entries[0].FullName, $entryCap)
            }
            $finalInput = New-Object byte[] 0
            $null = $sha.TransformFinalBlock($finalInput, 0, 0)
            $zipSha = ($sha.Hash | ForEach-Object { $_.ToString('x2') }) -join ''
        } finally { $sha.Dispose() }
        if ($zipSha -ne $embeddedSha) {
            Fail-Stage 'ZIP embedded executable is not byte-identical to the standalone signed executable.'
        }
    } finally { if ($zip) { $zip.Dispose() } }
    Write-Host ("ZIP preflight  : {0} OK (single unversioned entry, byte-identical to the standalone exe)" -f $zipName) -ForegroundColor Green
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
    $prodInfo = Get-AuthenticatedProductionManifest -ManifestUrl $ProductionManifestUrl -SignatureUrl $ProductionSignatureUrl -TrustKeyPath $trustKeyPath
}
else {
    $prodInfo = Get-AuthenticatedProductionManifest -TrustKeyPath $trustKeyPath
}
if ($null -eq $prodInfo) {
    Fail-Stage 'production baseline could not be authenticated; staging is BLOCKED (never assume the production version).'
}
if ((Compare-ReleaseVersion -Left $targetVersion -Right $prodInfo.Version) -le 0) {
    Fail-Stage ("{0} is not newer than the authenticated production version {1}; refusing to stage." -f $targetVersion, $prodInfo.Version)
}
Write-Host ("Production baseline: {0} (authenticated)" -f $prodInfo.Version) -ForegroundColor Green

if (-not $PSCmdlet.ShouldProcess($remoteDir, $(if ($Rehearse) { 'Create rehearsal trigger (no artifact uploads)' } else { 'Stage release artifacts to the server' }))) {
    Write-Host 'WhatIf: all preflight checks passed; no artifacts uploaded and no trigger created.'
    exit 0
}

# ---------- sftp helpers ----------------------------------------------------------------------------------

function Invoke-SftpBatchCapture([string[]]$Lines, [string]$What) {
    <# Runs one sftp batch and returns [pscustomobject]@{ Exit; Output } (Output = merged
       stdout+stderr lines). Invoke-SftpBatch is the exit-code-only wrapper over this. #>
    $batch = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-sftp-' + [Guid]::NewGuid().ToString('N') + '.txt')
    try {
        # ASCII batch file; local Windows paths are normalized to forward slashes.
        $lines | ForEach-Object { $_ } | Set-Content -LiteralPath $batch -Encoding ascii
        Write-Host ("sftp ({0}) ..." -f $What)
        $out = & $SftpPath -b $batch ("{0}:" -f $ReleaseConfig.SftpAlias) 2>&1
        $code = $LASTEXITCODE
        $out | ForEach-Object { Write-Host ("  " + $_) }
        Write-ReleaseLog -Tool $toolName -Message ("sftp batch '{0}': exit {1}" -f $What, $code)
        return [pscustomobject]@{ Exit = $code; Output = @($out) }
    }
    finally { try { Remove-Item -LiteralPath $batch -Force } catch { } }
}

function Invoke-SftpBatch([string[]]$Lines, [string]$What) {
    return (Invoke-SftpBatchCapture -Lines $Lines -What $What).Exit
}

# Resolve-RemoteListingName and Convert-RemoteListingToChildNames (the shared
# fail-closed `ls -l` parser) live in ReleaseConfiguration.ps1 so that ONE parser
# serves every tool that consumes remote listing output (Step 69B.1).

function Get-RemoteChildNames([string]$RemoteDirPath) {
    <#
        Returns the array of exact child NAMES currently present in a remote directory
        ($null when the listing failed or its output cannot be established reliably).
        Absence of a file is confirmed by a SUCCESSFUL directory listing that omits
        the name - never by a failed single-path probe (whose exit code cannot
        distinguish "absent" from "listing failed").
    #>
    $dir = $RemoteDirPath.TrimEnd('/')
    $res = Invoke-SftpBatchCapture -Lines @('ls -l "{0}"' -f $dir) -What ('listing ' + $dir)
    if ($res.Exit -ne 0) { return $null }
    # FAIL CLOSED: only a fully trusted listing (every line parsed, no ambiguous
    # duplicates) is accepted; anything else returns $null so callers can never treat
    # unknown as "absent".
    Convert-RemoteListingToChildNames -Lines $res.Output -ExpectedDir $dir
}

function Restore-RemoteFinalsFromBackup {
    <#
        Best-effort AUTOMATIC restoration of the remote staging directory after a
        failed (possibly partial) rename batch:
          * RestoreNames: every remote FINAL whose pre-run content was backed up
            locally is re-uploaded from that verified backup (put-overwrite) and
            re-verified by download-back SHA-256 comparison against the backup.
          * RemoveNames: every remote FINAL that did NOT exist before this run
            (created by a partially successful rename) is removed; its absence is
            then CONFIRMED by listing the staging directory.
        Trigger files (VALIDATE / DEPLOY-DRYRUN / DEPLOY) are NEVER restored and
        NEVER removed by this function, even if a caller passes their names: an
        unsuccessful staging operation must not rewrite or re-activate a trigger.
        Returns [pscustomobject]@{ Restored; Removed; Unresolved } - name arrays.
        A name lands in Unresolved when it could not be provably restored or
        removed; callers MUST report Unresolved as the exact remaining state.
    #>
    param(
        [string]$RemoteDir,
        [string]$BackupDir,
        [string[]]$RestoreNames,
        [string[]]$RemoveNames
    )
    $restored = @()
    $removed = @()
    $unresolved = @()

    foreach ($name in @($RestoreNames)) {
        if ($triggerNames -contains $name) { continue }
        $backupPath = Join-Path $BackupDir $name
        $verified = $false
        if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
            $expectedSha = Get-Sha256Hex $backupPath
            $code = Invoke-SftpBatch -Lines @('put "{0}" "{1}"' -f (ConvertTo-SftpLocalPath $backupPath), ($RemoteDir + $name)) -What ('restore ' + $name)
            if ($code -eq 0) {
                $probe = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-restore-probe-' + [Guid]::NewGuid().ToString('N'))
                $sha = Get-SftpDownloaded -RemotePath ($RemoteDir + $name) -LocalDest $probe
                try { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue } catch { }
                if ($null -ne $sha -and $sha -eq $expectedSha) { $verified = $true }
            }
        }
        if ($verified) { $restored += $name } else { $unresolved += $name }
    }

    # Best effort removal of unexpected finals. The rm exit code is deliberately NOT
    # trusted (an already-absent file makes sftp report failure); absence is confirmed
    # by the directory listing below. Trigger names are filtered out: recovery must
    # never remove an existing trigger.
    $RemoveNames = @($RemoveNames | Where-Object { $triggerNames -notcontains $_ })
    foreach ($name in @($RemoveNames)) {
        $null = Invoke-SftpBatch -Lines @('rm "{0}"' -f ($RemoteDir + $name)) -What ('restore: remove unexpected ' + $name)
    }
    $children = Get-RemoteChildNames -RemoteDirPath $RemoteDir
    foreach ($name in @($RemoveNames)) {
        if ($null -ne $children -and -not ($children -contains $name)) { $removed += $name }
        else { $unresolved += $name }
    }

    return [pscustomobject]@{ Restored = $restored; Removed = $removed; Unresolved = $unresolved }
}

function Invoke-StagingFailureRecovery {
    <#
        Best-effort AUTOMATIC restoration of the remote staging directory after an
        unsuccessful staging step (failed rename batch, failed final listing or failed
        final hash verification), followed by an unconditional Fail-Stage: an
        unsuccessful staging operation NEVER initiates validation - no VALIDATE trigger
        is created and no rehearsal may follow. Trigger files never participate in the
        restoration (see $triggerNames); only RELEASE ARTIFACTS are restored/removed.
        Callers pass a $Headline describing the failure; the exact remaining remote
        state (Unresolved) is always reported verbatim.
    #>
    param([Parameter(Mandatory = $true)][string]$Headline)

    # Finals that did NOT exist before this run (created by this run's renames).
    $unexpectedFinals = @($finalNames | Where-Object { $existingRemote -notcontains $_ })
    $restore = $null
    try {
        $restore = Restore-RemoteFinalsFromBackup -RemoteDir $remoteDir -BackupDir $backupDir -RestoreNames $backupMade -RemoveNames $unexpectedFinals
    }
    catch { $restore = $null }
    $backupNote = if ($backupMade.Count -gt 0) {
        "The pre-run content of the replaced remote file(s) [{0}] is preserved in the local backup {1}." -f ($backupMade -join ', '), $backupDir
    } else {
        'No pre-run remote finals were replaced, so no content backup exists.'
    }
    $joinList = { param($arr) if (@($arr).Count -gt 0) { (@($arr) -join ', ') } else { 'none' } }
    if ($null -eq $restore) {
        Fail-Stage ("{0}; automatic restoration could NOT be performed. Inspect {1} before retrying. {2} Do NOT create VALIDATE or DEPLOY-DRYRUN." -f $Headline, $remoteDir, $backupNote)
    }
    if (@($restore.Unresolved).Count -gt 0) {
        Fail-Stage ("{0}; automatic restoration could NOT be completed. EXACT remaining remote state in {1} - UNRESOLVED: {2}; restored+verified: {3}; removed+confirmed absent: {4}. Recovery: {5} Do NOT create VALIDATE or DEPLOY-DRYRUN; resolve the unresolved file(s) and re-run Stage-Release.ps1." -f $Headline, $remoteDir, (& $joinList $restore.Unresolved), (& $joinList $restore.Restored), (& $joinList $restore.Removed), $backupNote)
    }
    Fail-Stage ("{0}; automatic restoration COMPLETED - remote staging is back to its verified pre-run state (restored: {1}; removed: {2}). Inspect {3} before retrying. No VALIDATE trigger was created." -f $Headline, (& $joinList $restore.Restored), (& $joinList $restore.Removed), $remoteDir)
}

function Get-SftpLsSizes([string[]]$RemotePaths) {
    <#
        Returns a hashtable remote-path -> size (or -1 when the listing did not show
        the file exactly once). Remote glob support varies by server, so each path is
        listed explicitly; UNKNOWN never counts as success. EVERY output line is
        parsed structurally by the shared listing parser (command echoes ignored,
        absolute paths normalized to the configured staging directory); an untrusted
        line makes the whole result $null - the caller then fails closed. Matching is
        by exact normalized child filename, never by a loose end-of-line regex.
    #>
    $result = @{}
    foreach ($p in $RemotePaths) { $result[$p] = -1 }
    $lines = @($RemotePaths | ForEach-Object { 'ls -l "{0}"' -f $_ })
    $batch = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-sftp-ls-' + [Guid]::NewGuid().ToString('N') + '.txt')
    try {
        $lines | Set-Content -LiteralPath $batch -Encoding ascii
        $out = & $SftpPath -b $batch ("{0}:" -f $ReleaseConfig.SftpAlias) 2>&1
        $code = $LASTEXITCODE
    }
    finally { try { Remove-Item -LiteralPath $batch -Force } catch { } }
    if ($code -ne 0) { return $null }
    $entries = @()
    foreach ($line in @($out)) {
        if ($null -eq $line) { continue }
        $text = $line.ToString()
        if ($text.Trim() -eq '') { continue }
        $r = Resolve-RemoteListingName -Line $text -ExpectedDir $remoteDir
        if ($null -eq $r) { return $null }   # untrusted line: fail closed
        if ($r -is [string]) { continue }    # recognized command echo
        $entries += $r
    }
    foreach ($p in $RemotePaths) {
        $leaf = Split-Path -Leaf $p
        $hits = @($entries | Where-Object { $_.Name -eq $leaf })
        if ($hits.Count -eq 1) { $result[$p] = [long]$hits[0].Size }
        # 0 hits or ambiguous duplicates leave -1 (UNKNOWN never counts as success).
    }
    return $result
}

function Remove-RemotePaths([string[]]$RemotePaths, [string]$Why) {
    <# Best-effort removal of THIS run's temporary uploads (failed-transfer cleanup). #>
    if ($RemotePaths.Count -eq 0) { return }
    $lines = @($RemotePaths | ForEach-Object { 'rm "{0}"' -f $_ })
    $code = Invoke-SftpBatch -Lines $lines -What ("cleanup: $Why")
    if ($code -ne 0) {
        Write-Host ("  [WARNING] remote cleanup failed (exit {0}); temporary files may remain for inspection." -f $code) -ForegroundColor Yellow
    }
}

function Get-SftpDownloaded([string]$RemotePath, [string]$LocalDest) {
    $code = Invoke-SftpBatch -Lines @('get "{0}" "{1}"' -f $RemotePath, (ConvertTo-SftpLocalPath $LocalDest)) -What ("download " + (Split-Path -Leaf $RemotePath))
    if ($code -ne 0 -or -not (Test-Path -LiteralPath $LocalDest -PathType Leaf)) { return $null }
    return (Get-Sha256Hex $LocalDest)
}

# ---------- durable operation journal (STEP 69B.1 interrupted-staging recovery) ----------------
#
# The journal ({workspace}\staging-operation.json) is written BEFORE the first
# externally visible SFTP operation of this run and records the request ID plus
# the COMPLETE candidate identity. Every state replacement is atomic (unique temp
# file + flush-to-disk + same-volume Move-Item rename) so a workstation crash can
# never lose the fact that an operation was ATTEMPTED. The journal records LOCAL
# FACTS only: it never claims external success, and a missing server result alone
# never proves a request was never received. An unresolved journal BLOCKS the
# next staging run until a human reconciles it via Manage-Release.ps1
# -Action reconcile (the one automatic exception: state INTENT where a
# fail-closed remote inspection positively proves no externally visible effect).

$journalPath    = Join-Path $workspace 'staging-operation.json'
$journalHistory = Join-Path $workspace 'staging-operations.jsonl'
$journalStates  = @('INTENT', 'UPLOADS_DONE', 'FINALS_VERIFIED', 'REQUEST_SENT', 'TRIGGER_CREATED', 'COMPLETED')

# ---------- durable per-request correlation records (STEP 69B.1.2 section 3) --------
#
# The single-file journal is REPLACED by every new staging operation, so a later
# operation would otherwise destroy the correlation identity of an earlier one
# (e.g. starting a rehearsal replaces the active validate journal). Every
# operation therefore ALSO writes a durable, independently retrievable record to
# {workspace}\correlation\<requestId>.json. Records are NEVER deleted - not by
# staging, not by reconciliation, not by quarantine - so incomplete and
# interrupted operations retain their identity forever. Like the journal, the
# records are LOCAL FACTS ONLY: a record (even at state COMPLETED) never claims
# or establishes server-side success; only an independently retrieved protected
# server result can do that.
$correlationDir = Join-Path $workspace 'correlation'

function Read-StagingJournal {
    <# Returns the journal object, or $null when absent. A MALFORMED journal is
       returned as a sentinel with Malformed=$true (fail closed: treated as
       unresolved - never silently ignored). #>
    if (-not (Test-Path -LiteralPath $journalPath -PathType Leaf)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($journalPath)
        $obj = $text | ConvertFrom-Json
        if ($null -eq $obj) { throw 'empty JSON' }
        return $obj
    }
    catch {
        return [pscustomobject]@{ Malformed = $true; Error = $_.Exception.Message }
    }
}

function Write-StagingJournalAtomic {
    <# Atomic durable replacement: unique temp file, flush-to-disk, same-volume rename. #>
    param([Parameter(Mandatory = $true)][pscustomobject]$Journal)
    $dir = Split-Path -Parent $journalPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $Journal | ConvertTo-Json -Depth 8
    $tmp = $journalPath + '.tmp-' + [Guid]::NewGuid().ToString('N')
    Write-TextNoBom -Path $tmp -Text $json
    $fs = [System.IO.File]::Open($tmp, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $fs.Flush($true) } finally { $fs.Dispose() }
    Move-Item -LiteralPath $tmp -Destination $journalPath -Force
}

function Append-StagingHistory {
    <# Append-only operation history (one JSON object per line); never replaces. #>
    param([Parameter(Mandatory = $true)][pscustomobject]$Record)
    $dir = Split-Path -Parent $journalHistory
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $line = ($Record | ConvertTo-Json -Depth 8 -Compress)
    [System.IO.File]::AppendAllText($journalHistory, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-CorrelationRecordAtomic {
    <#
        STEP 69B.1.2 section 3: durable, independently retrievable correlation
        record {workspace}\correlation\<requestId>.json. Atomic durable
        replacement (unique temp + flush-to-disk + same-volume rename), keyed by
        the operation's EXACT request ID, so validation and rehearsal identities
        survive independently of the replaced single-file journal. Records are
        NEVER deleted (including records stuck at INTENT or any interrupted
        state) and are LOCAL FACTS ONLY - they never establish server success.
    #>
    param([Parameter(Mandatory = $true)][pscustomobject]$Journal)
    if (-not (Test-Path -LiteralPath $correlationDir)) { New-Item -ItemType Directory -Path $correlationDir -Force | Out-Null }
    $recordPath = Join-Path $correlationDir ([string]$Journal.requestId + '.json')
    $json = $Journal | ConvertTo-Json -Depth 8
    $tmp = $recordPath + '.tmp-' + [Guid]::NewGuid().ToString('N')
    Write-TextNoBom -Path $tmp -Text $json
    $fs = [System.IO.File]::Open($tmp, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $fs.Flush($true) } finally { $fs.Dispose() }
    Move-Item -LiteralPath $tmp -Destination $recordPath -Force
}

function New-StagingJournal {
    <# Builds the INTENT journal for THIS operation (request ID + full candidate identity). #>
    param(
        [Parameter(Mandatory = $true)][string]$Operation,   # 'validate' | 'rehearsal'
        [Parameter(Mandatory = $true)][string]$RequestId,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $true)][bool]$IncludeZip,
        [Parameter(Mandatory = $true)][hashtable]$Identity
    )
    $now = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    return [pscustomobject]@{
        schemaVersion = $ReleaseConfig.ServerContractSchemaVersion
        requestId     = $RequestId
        operation     = $Operation
        application   = $ReleaseConfig.AppName
        version       = $Version
        includeZip    = $IncludeZip
        identity      = [pscustomobject]$Identity
        state         = 'INTENT'
        history       = @([pscustomobject]@{ state = 'INTENT'; utc = $now })
        updatedUtc    = $now
        note          = 'journal written BEFORE the first externally visible SFTP operation; local facts only - never claims external success'
    }
}

function Set-JournalState {
    <# Records a forward state transition (atomic replacement + history append). #>
    param(
        [Parameter(Mandatory = $true)][pscustomobject]$Journal,
        [Parameter(Mandatory = $true)][string]$NewState
    )
    if ($journalStates -notcontains $NewState) { throw "unknown journal state: $NewState" }
    $oldIndex = [array]::IndexOf($journalStates, [string]$Journal.state)
    $newIndex = [array]::IndexOf($journalStates, $NewState)
    if ($newIndex -le $oldIndex -and $NewState -ne 'COMPLETED') {
        throw "journal state may only move forward ($($Journal.state) -> $NewState refused)"
    }
    $now = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $Journal.state = $NewState
    $Journal.updatedUtc = $now
    $Journal.history = @($Journal.history) + @([pscustomobject]@{ state = $NewState; utc = $now })
    Write-StagingJournalAtomic -Journal $Journal
    Append-StagingHistory -Record $Journal
    # STEP 69B.1.2 section 3: keep the durable per-request correlation record in
    # step with every journal transition (records are never deleted).
    Write-CorrelationRecordAtomic -Journal $Journal
    Write-Host ("  [journal] state={0} requestId={1}" -f $NewState, $Journal.requestId) -ForegroundColor DarkGray
}

function Assert-JournalGate {
    <#
        Fail-closed interrupted-staging gate, invoked BEFORE the first externally
        visible SFTP operation of this run:
          * no journal                       -> begin (INTENT recorded by caller);
          * journal COMPLETED                 -> begin (previous operation finished);
          * journal unresolved, state INTENT  -> the crashed run recorded intent but
            nothing was proven externally. A READ-ONLY fail-closed remote inspection
            decides: only a successful listing that positively shows NO externally
            visible effect (no finals for a validate operation, no trigger, no
            temporary uploads) may proceed; anything else refuses;
          * journal unresolved, later state   -> ALWAYS refuses: the external outcome
            cannot be established locally and must never be inferred. A human must
            reconcile with tools\Manage-Release.ps1 -Action reconcile.
        A missing server result alone NEVER establishes that a request was never
        received; this gate never treats absence as success.
    #>
    $journal = Read-StagingJournal
    if ($null -eq $journal) { return }
    if ($journal.PSObject.Properties['Malformed'] -and $journal.Malformed) {
        Fail-Stage ("the local staging-operation journal is MALFORMED ({0}); remote state cannot be established from local facts. Reconcile with tools\Manage-Release.ps1 -Action reconcile (which quarantines the corrupt journal after human confirmation) before staging again." -f $journal.Error)
    }
    $state = [string]$journal.state
    if ($state -eq 'COMPLETED') { return }
    if ($state -eq 'INTENT') {
        # Read-only proof attempt: list the remote staging directory with the shared
        # fail-closed parser. Only a SUCCESSFUL, fully-parsed listing that shows no
        # externally visible effect of the interrupted operation may proceed.
        Write-Host 'An unresolved INTENT journal was found (previous run crashed before recording any completed step).' -ForegroundColor Yellow
        Write-Host 'Performing a read-only remote inspection to decide whether the interrupted operation had any external effect ...' -ForegroundColor Yellow
        $probeBatch = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-sftp-journalprobe-' + [Guid]::NewGuid().ToString('N') + '.txt')
        try {
            @('ls -l "{0}"' -f $remoteDir.TrimEnd('/')) | Set-Content -LiteralPath $probeBatch -Encoding ascii
            $probeOut = & $SftpPath -b $probeBatch ("{0}:" -f $ReleaseConfig.SftpAlias) 2>&1
            $probeExit = $LASTEXITCODE
        }
        finally { try { Remove-Item -LiteralPath $probeBatch -Force } catch { } }
        $parsed = $null
        if ($probeExit -eq 0) {
            $parsed = Convert-RemoteListingToChildNames -Lines $probeOut -ExpectedDir $remoteDir
        }
        if ($null -eq $parsed) {
            Fail-Stage 'remote inspection for the unresolved INTENT journal failed or produced untrusted output; remote state is UNKNOWN - staging is BLOCKED. Reconcile with tools\Manage-Release.ps1 -Action reconcile.'
        }
        $suspicious = @($parsed | Where-Object {
            ($finalNames -contains $_) -or ($_ -eq $triggerName) -or ($_ -like '*.upload-*')
        })
        if ($Rehearse.IsPresent) {
            # Rehearsal uploads NOTHING: finals are EXPECTED to exist from the prior
            # staging; only trigger artifacts would be externally visible effects.
            $suspicious = @($parsed | Where-Object { ($_ -eq $triggerName) -or ($_ -like '*.upload-*') })
        }
        if ($suspicious.Count -gt 0) {
            Fail-Stage ("the unresolved INTENT journal cannot be cleared automatically: the remote staging directory shows entries consistent with the interrupted operation [{0}]. Reconcile with tools\Manage-Release.ps1 -Action reconcile." -f ($suspicious -join ', '))
        }
        Write-Host 'Remote inspection positively shows no externally visible effect of the interrupted operation; proceeding (recorded in the journal history).' -ForegroundColor Green
        return
    }
    Fail-Stage ("an UNRESOLVED staging operation is recorded in the local journal (state={0}, requestId={1}, version={2}). The external outcome of that operation CANNOT be established from local facts and must never be inferred or blindly repeated. Reconcile it explicitly with tools\Manage-Release.ps1 -Action reconcile (read-only inspection + human confirmation) before staging again." -f $state, $journal.requestId, $journal.version)
}

function Send-CorrelatedRequestFile {
    <#
        Uploads the versioned correlated request file request-<requestId>.json to
        the server request area - ONLY when the server integration has been
        explicitly enabled by a human (gate file; default DISABLED). The request
        is committed atomically (unique temp name -> rename) AFTER all staging
        artifacts were verified. When integration is disabled this is a no-op and
        the legacy trigger path is unaffected (migration compatibility).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RequestId,
        [Parameter(Mandatory = $true)][string]$Operation,
        [Parameter(Mandatory = $true)][string]$Version,
        [Parameter(Mandatory = $true)][bool]$IncludeZip,
        [Parameter(Mandatory = $true)][hashtable]$Identity,
        # Name of the trigger that this request gates (VALIDATE or DEPLOY-DRYRUN);
        # failure messages must never claim the wrong trigger was affected.
        [string]$TriggerLabel = 'VALIDATE'
    )
    $gate = Get-ServerIntegrationState -WorkspaceOverride $workspace
    if (-not $gate.Enabled) {
        Write-Host ('Server integration is DISABLED ({0}) - the correlated request file is NOT sent; legacy trigger behaviour is unchanged.' -f $gate.Reason) -ForegroundColor Yellow
        return 'skipped'
    }
    $request = [ordered]@{
        schemaVersion  = $ReleaseConfig.ServerContractSchemaVersion
        requestId      = $RequestId
        operation      = $Operation
        application    = $ReleaseConfig.AppName
        version        = $Version
        requestedUtc   = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
        manifestSha256 = $Identity.manifestSha256
        signatureSha256 = $Identity.signatureSha256
        exeSha256      = $Identity.exeSha256
        includeZip     = $IncludeZip
    }
    if ($IncludeZip) { $request['zipSha256'] = $Identity.zipSha256 } else { $request['zipSha256'] = $null }
    $json = ($request | ConvertTo-Json -Depth 5 -Compress)
    if ($json.Length -gt $ReleaseConfig.MaxRequestBytes) {
        Fail-Stage 'internal error: correlated request JSON exceeds the configured size bound.'
    }
    $reqName = 'request-' + $RequestId + '.json'
    $reqLocal = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-request-' + [Guid]::NewGuid().ToString('N') + '.txt')
    try {
        Write-TextNoBom -Path $reqLocal -Text $json
        $remoteReqDir = $ReleaseConfig.RemoteRequestsDir
        # Ensure the request area exists (server infrastructure must already be
        # installed; mkdir failure on an existing directory is expected and ignored).
        $null = Invoke-SftpBatch -Lines @('mkdir "{0}"' -f $remoteReqDir.TrimEnd('/')) -What 'mkdir requests area'
        $tmpRemote = $remoteReqDir + $reqName + '.upload-' + [Guid]::NewGuid().ToString('N')
        $code = Invoke-SftpBatch -Lines @('put "{0}" "{1}"' -f (ConvertTo-SftpLocalPath $reqLocal), $tmpRemote) -What 'correlated request upload'
        if ($code -ne 0) { Fail-Stage "correlated $Operation request upload failed (exit $code); the $TriggerLabel trigger was NOT created - fix the server request area and re-run." }
        $code = Invoke-SftpBatch -Lines @('rename "{0}" "{1}"' -f $tmpRemote, ($remoteReqDir + $reqName)) -What 'correlated request rename'
        if ($code -ne 0) {
            Remove-RemotePaths @($tmpRemote) -Why 'correlated request rename failed'
            Fail-Stage "correlated $Operation request rename failed (exit $code); the $TriggerLabel trigger was NOT created - inspect $remoteReqDir."
        }
        # Verify the request landed with the exact expected bytes (download-back).
        $backLocal = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-request-back-' + [Guid]::NewGuid().ToString('N') + '.txt')
        $sha = Get-SftpDownloaded -RemotePath ($remoteReqDir + $reqName) -LocalDest $backLocal
        $expectedSha = Get-Sha256Hex $reqLocal
        if ($null -eq $sha -or $sha -ne $expectedSha) {
            Fail-Stage "the correlated $Operation request file could not be verified in place (download-back mismatch); the $TriggerLabel trigger was NOT created - inspect $remoteReqDir."
        }
        try { Remove-Item -LiteralPath $backLocal -Force } catch { }
        Write-Host ("Correlated request file committed: {0}{1} (requestId={2})" -f $remoteReqDir, $reqName, $RequestId) -ForegroundColor Green
        return 'sent'
    }
    finally { try { Remove-Item -LiteralPath $reqLocal -Force } catch { } }
}

# ---------- remote pre-inspection (explicit collision handling) ------------------------------------------------

$finalNames = @($exeName, 'latest.json', 'latest.json.sig')
if ($IncludeZip) { $finalNames += $zipName }
$triggerName = if ($Rehearse) { $ReleaseConfig.RehearseTriggerFile } else { $ReleaseConfig.ValidateTriggerFile }
if ($triggerName -eq 'DEPLOY') { Fail-Stage 'internal error: trigger name must never be DEPLOY.' }

# ---------- durable journal gate (STEP 69B.1): record intent BEFORE the first externally
# visible SFTP operation; an unresolved journal from an interrupted run blocks blind repeats.
$operationName = if ($Rehearse) { 'rehearsal' } else { 'validate' }
$operationRequestId = New-ServerRequestId
$operationIdentity = @{
    exeSha256      = (Get-Sha256Hex $exeLocal)
    manifestSha256 = (Get-Sha256Hex $manifestLocal)
    signatureSha256 = (Get-Sha256Hex $sigLocal)
    zipSha256      = $(if ($IncludeZip) { Get-Sha256Hex $zipLocal } else { $null })
}
# Concurrency guard (STEP 69B.1.1 section 5): a same-session named mutex prevents
# two concurrent Stage-Release.ps1 runs from racing the journal gate within one
# Windows session. The kernel releases a mutex when its owning process exits (even
# after a crash), so an abandoned lock can never block later runs. The durable
# journal remains the authoritative fail-closed gate ACROSS sessions and reboots;
# the mutex is an additional same-session guarantee only.
$stageMutex = $null
try {
    $stageMutex = New-Object System.Threading.Mutex($false, 'Local\ABDA-Stage-Release-Journal')
    if (-not $stageMutex.WaitOne(0)) {
        Fail-Stage 'another Stage-Release.ps1 is already running in this Windows session (staging journal mutex held); concurrent staging is refused. Wait for the running operation to finish, then retry.'
    }
}
catch {
    Fail-Stage ("could not acquire the staging journal mutex: $($_.Exception.Message)")
}
Assert-JournalGate
$journalObj = New-StagingJournal -Operation $operationName -RequestId $operationRequestId -Version $targetVersion -IncludeZip ([bool]$IncludeZip) -Identity $operationIdentity
Write-StagingJournalAtomic -Journal $journalObj
Append-StagingHistory -Record $journalObj
# STEP 69B.1.2 section 3: the durable correlation record for THIS request ID is
# written at INTENT and updated on every transition; it outlives the journal.
Write-CorrelationRecordAtomic -Journal $journalObj
Write-Host ("  [journal] state=INTENT requestId={0} operation={1} (written before the first externally visible SFTP operation)" -f $operationRequestId, $operationName) -ForegroundColor DarkGray

Write-Host 'Inspecting the remote staging directory (existing contents are handled explicitly, never assumed away) ...'
$remoteListing = $null
$lsBatch = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-sftp-dir-' + [Guid]::NewGuid().ToString('N') + '.txt')
try {
    @('ls -l "{0}"' -f $remoteDir.TrimEnd('/')) | Set-Content -LiteralPath $lsBatch -Encoding ascii
    $remoteListing = & $SftpPath -b $lsBatch ("{0}:" -f $ReleaseConfig.SftpAlias) 2>&1
    $lsDirExit = $LASTEXITCODE
}
finally { try { Remove-Item -LiteralPath $lsBatch -Force } catch { } }
# FAIL CLOSED on the initial listing: a failed/timed-out listing (nonzero exit) or a
# listing containing unparseable output ABORTS staging BEFORE any transfer. Remote
# state that is UNKNOWN is never treated as "empty"; only a successful listing with
# zero parseable entries (a genuinely empty directory) is accepted as empty.
$existingRemote = @()
if ($lsDirExit -ne 0) {
    Fail-Stage ("initial remote directory listing of {0} failed (exit {1}); remote state is UNKNOWN - staging is BLOCKED. An unknown listing is never treated as 'empty'; no upload, rename, removal, restoration or trigger operation was performed." -f $remoteDir, $lsDirExit)
}
# The shared structural parser (Resolve-RemoteListingName / Convert-RemoteListingToChildNames)
# normalizes BOTH conventional Unix and Windows OpenSSH listing output (masked
# permissions, '?' link counts, numeric uid/gid, absolute remote paths, command
# echoes) to exact immediate-child filenames, and rejects foreign paths, traversal,
# ambiguous duplicates and unsupported file types.
$parsedListing = Convert-RemoteListingToChildNames -Lines $remoteListing -ExpectedDir $remoteDir
if ($null -eq $parsedListing) {
    Fail-Stage ("initial remote directory listing of {0} produced unexpected, unparseable line(s) or entries that cannot be established reliably - remote state is UNKNOWN; staging is BLOCKED. No upload, rename, removal, restoration or trigger operation was performed." -f $remoteDir)
}
$existingRemote = @($parsedListing)
$colliding = @($finalNames | Where-Object { $existingRemote -contains $_ })
if ($existingRemote -contains $triggerName) { $colliding += $triggerName }
if ($colliding.Count -gt 0) {
    Write-Host ("Remote collisions (existing files that will be REPLACED): {0}" -f ($colliding -join ', ')) -ForegroundColor Yellow
}
else {
    Write-Host 'No remote collisions.' -ForegroundColor Green
}

# Local backup of every existing remote FINAL that will be replaced: protects
# previously staged valid artifacts against a failed transfer. Trigger files are
# deliberately NOT backed up: they must never enter the backup collection that
# failure recovery passes to Restore-RemoteFinalsFromBackup (a restored VALIDATE
# could unintentionally re-activate the server-side validation service).
$backupDir = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-staging-backup-' + [Guid]::NewGuid().ToString('N'))
$backupMade = @()
if (-not $Rehearse -and $colliding.Count -gt 0) {
    New-Item -ItemType Directory -Path $backupDir | Out-Null
    foreach ($name in $finalNames) {
        if ($existingRemote -notcontains $name) { continue }
        $localBackup = Join-Path $backupDir $name
        $sha = Get-SftpDownloaded -RemotePath ($remoteDir + $name) -LocalDest $localBackup
        if ($null -eq $sha) {
            Fail-Stage ("could not back up the existing remote file '{0}' before replacing it; refusing (previously staged valid artifacts must be protected)." -f $name)
        }
        $backupMade += $name
    }
    Write-Host ("Backup of replaced remote files: {0} -> {1}" -f ($backupMade -join ', '), $backupDir) -ForegroundColor Green
}

# ---------- REHEARSAL PATH: verify staged artifacts, create DEPLOY-DRYRUN, upload NOTHING else -----------------------

if ($Rehearse) {
    Write-Host ''
    Write-Host 'Rehearsal path: verifying the already-staged artifacts by download-back hash comparison (NO artifact re-upload).' -ForegroundColor Cyan

    $verifyDir = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-rehearse-verify-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $verifyDir | Out-Null
    try {
        $expected = @{
            ($exeName)        = (Get-Sha256Hex $exeLocal)
            'latest.json'     = (Get-Sha256Hex $manifestLocal)
            'latest.json.sig' = (Get-Sha256Hex $sigLocal)
        }
        if ($IncludeZip) { $expected[$zipName] = (Get-Sha256Hex $zipLocal) }
        $allMatch = $true
        foreach ($name in $finalNames) {
            $localDest = Join-Path $verifyDir $name
            $sha = Get-SftpDownloaded -RemotePath ($remoteDir + $name) -LocalDest $localDest
            if ($null -eq $sha) {
                Write-Host ("  [MISSING] {0} is not present in the remote staging directory." -f $name) -ForegroundColor Red
                $allMatch = $false; continue
            }
            if ($sha -ne $expected[$name]) {
                Write-Host ("  [MISMATCH] {0}: remote SHA-256 {1} does not match the local candidate {2}." -f $name, $sha, $expected[$name]) -ForegroundColor Red
                $allMatch = $false
            }
            else {
                Write-Host ("  [MATCH] {0}" -f $name) -ForegroundColor Green
            }
        }
        if (-not $allMatch) {
            Fail-Stage 'the release artifacts are not staged remotely (missing or hash mismatch); run the NORMAL staging path first (tools\Stage-Release.ps1 without -Rehearse), confirm the validation outcome, and only then request a rehearsal.'
        }

        # Step R1 (STEP 69B.1.1 section 4): commit the CORRELATED REHEARSAL request
        # AFTER the staged finals were verified by download-back hash and BEFORE the
        # DEPLOY-DRYRUN trigger. Gated by the human-controlled server-integration
        # enablement (default DISABLED -> legacy rehearsal behaviour unchanged). The
        # rehearsal request carries its OWN requestId and operation='rehearsal', so it
        # can never satisfy or overwrite the validation requirement, and both request
        # files remain separately retrievable on the server. One run = one logical
        # rehearsal operation = exactly one request file (the journal gate prevents a
        # blind repeat of an interrupted one).
        $requestFileState = Send-CorrelatedRequestFile -RequestId $operationRequestId -Operation 'rehearsal' -Version $targetVersion -IncludeZip ([bool]$IncludeZip) -Identity $operationIdentity -TriggerLabel 'DEPLOY-DRYRUN'
        if ($requestFileState -eq 'sent') { Set-JournalState -Journal $journalObj -NewState 'REQUEST_SENT' }

        # Publication authorization hash = SHA-256 of the EXACT signed latest.json bytes.
        $triggerContent = ('{0}  {1}' -f (Get-Sha256Hex $manifestLocal), $targetVersion)
        $triggerLocal = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-trigger-' + [Guid]::NewGuid().ToString('N') + '.txt')
        $triggerTmp = $triggerName + '.upload-' + [Guid]::NewGuid().ToString('N')
        try {
            Write-TextNoBom -Path $triggerLocal -Text $triggerContent
            $code = Invoke-SftpBatch -Lines @('put "{0}" "{1}"' -f (ConvertTo-SftpLocalPath $triggerLocal), ($remoteDir + $triggerTmp)) -What 'trigger upload'
            if ($code -ne 0) { Remove-RemotePaths @(($remoteDir + $triggerTmp)) -Why 'trigger upload failed'; Fail-Stage "trigger upload failed (exit $code); DEPLOY-DRYRUN was NOT created." }
            $code = Invoke-SftpBatch -Lines @('rename "{0}" "{1}"' -f ($remoteDir + $triggerTmp), ($remoteDir + $triggerName)) -What 'trigger rename'
            if ($code -ne 0) {
                Remove-RemotePaths @(($remoteDir + $triggerTmp)) -Why 'trigger rename failed'
                Fail-Stage "trigger rename failed (exit $code); DEPLOY-DRYRUN was NOT confirmed. Remote rename semantics vary by server; inspect $remoteDir before retrying."
            }
            # Verify the trigger landed with the exact expected content (download-back).
            $triggerBack = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-trigger-back-' + [Guid]::NewGuid().ToString('N') + '.txt')
            $sha = Get-SftpDownloaded -RemotePath ($remoteDir + $triggerName) -LocalDest $triggerBack
            $expectedTriggerSha = Get-Sha256Hex $triggerLocal
            if ($null -eq $sha -or $sha -ne $expectedTriggerSha) {
                Fail-Stage "the DEPLOY-DRYRUN trigger could not be verified in place (download-back mismatch); inspect $remoteDir."
            }
            try { Remove-Item -LiteralPath $triggerBack -Force } catch { }
            Set-JournalState -Journal $journalObj -NewState 'TRIGGER_CREATED'
        }
        finally { try { Remove-Item -LiteralPath $triggerLocal -Force } catch { } }
    }
    finally { try { Remove-Item -LiteralPath $verifyDir -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
    Set-JournalState -Journal $journalObj -NewState 'COMPLETED'

    Write-Host ''
    Write-Host ("=== Rehearsal trigger '{0}' created for {1} {2} ===" -f $triggerName, $ReleaseConfig.AppName, $targetVersion) -ForegroundColor Green
    Write-Host 'The rehearsal does NOT modify VALIDATE and does NOT re-upload release artifacts.'
    Write-Host 'SFTP success proves TRANSFER only - the server-side rehearsal outcome is PENDING;'
    Write-Host 'confirm it on the server before any deployment step.' -ForegroundColor Yellow
    Write-ReleaseLog -Tool $toolName -Message ("rehearsal trigger created: {0} {1}; validation=PENDING" -f $ReleaseConfig.AppName, $targetVersion)
    exit 0
}

# ---------- NORMAL STAGING PATH --------------------------------------------------------------------------------

$guid = [Guid]::NewGuid().ToString('N')
$artifacts = @(
    [pscustomobject]@{ Local = $exeLocal;     Final = $exeName;          Remote = ($remoteDir + $exeName) },
    [pscustomobject]@{ Local = $manifestLocal; Final = 'latest.json';    Remote = ($remoteDir + 'latest.json') },
    [pscustomobject]@{ Local = $sigLocal;      Final = 'latest.json.sig'; Remote = ($remoteDir + 'latest.json.sig') }
)
if ($IncludeZip) {
    $artifacts += [pscustomobject]@{ Local = $zipLocal; Final = $zipName; Remote = ($remoteDir + $zipName) }
}

# Step 1: upload each artifact under a UNIQUE temporary name (never clobber finals directly;
# an interrupted transfer leaves only a uniquely-named temporary file behind).
$uploads = @()
$tmpRemotePaths = @()
foreach ($a in $artifacts) {
    $tmpName = $a.Final + '.upload-' + $guid
    $lines = @('put "{0}" "{1}"' -f (ConvertTo-SftpLocalPath $a.Local), ($remoteDir + $tmpName))
    $code = Invoke-SftpBatch -Lines $lines -What ("upload " + $a.Final)
    if ($code -ne 0) {
        Remove-RemotePaths @($tmpRemotePaths + (@(($remoteDir + $tmpName)) | Where-Object { $_ })) -Why ("upload failed for " + $a.Final)
        Fail-Stage ("SFTP upload failed for {0} (exit {1}); this run's temporary uploads were removed; final names were NOT touched." -f $a.Final, $code)
    }
    $uploads += [pscustomobject]@{ Local = $a; Tmp = $tmpName }
    $tmpRemotePaths += ($remoteDir + $tmpName)
}
Write-Host ("All {0} artifact(s) uploaded under unique temporary names." -f @($artifacts).Count) -ForegroundColor Green
Set-JournalState -Journal $journalObj -NewState 'UPLOADS_DONE'

# Step 2: verify remote sizes before renaming (UNKNOWN never counts as success).
$sizes = Get-SftpLsSizes -RemotePaths $tmpRemotePaths
if ($null -eq $sizes) {
    Remove-RemotePaths $tmpRemotePaths -Why 'size verification listing failed'
    Fail-Stage 'remote verification listing failed; this run''s temporary uploads were removed; no final name was touched.'
}
$allVerified = $true
foreach ($u in $uploads) {
    $localSize = (Get-Item -LiteralPath $u.Local.Local).Length
    $remoteSize = $sizes[$remoteDir + $u.Tmp]
    if ($remoteSize -ne $localSize) {
        Write-Host ("  [MISMATCH/UNKNOWN] {0}: remote {1} vs local {2} bytes" -f $u.Tmp, $remoteSize, $localSize) -ForegroundColor Red
        $allVerified = $false
    }
}
if (-not $allVerified) {
    Remove-RemotePaths $tmpRemotePaths -Why 'size verification mismatch'
    Fail-Stage 'remote size verification failed or was UNKNOWN; this run''s temporary uploads were removed; no trigger was created.'
}
Write-Host ("Remote size verification: PASS (all {0} artifact(s))" -f @($artifacts).Count) -ForegroundColor Green

# Step 3: download-back hash verification in an isolated local directory - the strongest
# practical proof that the transfer completed intact (handles interrupted transfers and
# silent corruption). A mismatch means a partially completed upload can NEVER initiate
# validation: nothing is renamed and no trigger is created.
$verifyDir = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-verify-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $verifyDir | Out-Null
$hashesOk = $true
try {
    foreach ($u in $uploads) {
        $localDest = Join-Path $verifyDir $u.Tmp
        $sha = Get-SftpDownloaded -RemotePath ($remoteDir + $u.Tmp) -LocalDest $localDest
        $expectedSha = Get-Sha256Hex $u.Local.Local
        if ($null -eq $sha -or $sha -ne $expectedSha) {
            Write-Host ("  [CORRUPT/MISSING] {0}: download-back verification failed." -f $u.Tmp) -ForegroundColor Red
            $hashesOk = $false
        }
    }
}
finally { try { Remove-Item -LiteralPath $verifyDir -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
if (-not $hashesOk) {
    Remove-RemotePaths $tmpRemotePaths -Why 'download-back hash mismatch'
    Fail-Stage 'download-back hash verification failed; this run''s temporary uploads were removed; no final name was touched and no trigger was created.'
}
Write-Host ("Download-back hash verification: PASS (all {0} artifact(s))" -f @($artifacts).Count) -ForegroundColor Green

# Step 4: rename temporary -> final. OpenSSH sftp rename semantics for an EXISTING
# target are NOT assumed (they vary: some servers refuse, some overwrite). Each rename
# is followed by an explicit size verification of the final name, and the pre-rename
# backup (above) protects the replaced content.
$renameLines = @()
foreach ($u in $uploads) { $renameLines += ('rename "{0}" "{1}"' -f ($remoteDir + $u.Tmp), ($remoteDir + $u.Local.Final)) }
$code = Invoke-SftpBatch -Lines $renameLines -What 'rename to final names'
if ($code -ne 0) {
    Remove-RemotePaths $tmpRemotePaths -Why 'rename failed'
    # A failed (possibly PARTIAL) rename batch can leave the remote staging directory
    # inconsistent: some finals replaced, some not, this run's temp uploads partly
    # consumed. Attempt best-effort AUTOMATIC restoration from the verified pre-run
    # backup, then report the exact remaining remote state. Staging ALWAYS fails here:
    # no VALIDATE trigger is created and no rehearsal may follow an unsuccessful
    # staging operation. Trigger files are never restored/removed during recovery.
    Invoke-StagingFailureRecovery -Headline ("remote rename failed (exit {0}); this run's temporary uploads were removed" -f $code)
}

# Step 5: confirm finals are in place BY SIZE, then by download-back hash. Any failure
# here initiates the same automatic recovery BEFORE any validation trigger: the trigger
# is created only after all three finals are verified in place by hash.
$finalSizes = Get-SftpLsSizes -RemotePaths @($artifacts | ForEach-Object { $_.Remote })
if ($null -eq $finalSizes) { Invoke-StagingFailureRecovery -Headline 'final artifact listing failed (remote state is UNKNOWN; finals could not be confirmed)' }
$finalsOk = $true
foreach ($a in $artifacts) {
    $remoteSize = $finalSizes[$a.Remote]
    $localSize = (Get-Item -LiteralPath $a.Local).Length
    if ($remoteSize -ne $localSize) {
        Write-Host ("  [MISSING/MISMATCH] {0}: remote {1} vs local {2} bytes" -f $a.Final, $remoteSize, $localSize) -ForegroundColor Red
        $finalsOk = $false
    }
}
if (-not $finalsOk) { Invoke-StagingFailureRecovery -Headline 'final artifact size verification failed (one or more finals were missing or had the wrong size); the VALIDATE trigger was NOT created' }

$finalVerifyDir = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-final-verify-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $finalVerifyDir | Out-Null
try {
    foreach ($a in $artifacts) {
        $localDest = Join-Path $finalVerifyDir $a.Final
        $sha = Get-SftpDownloaded -RemotePath $a.Remote -LocalDest $localDest
        $expectedSha = Get-Sha256Hex $a.Local
        if ($null -eq $sha -or $sha -ne $expectedSha) {
            Write-Host ("  [CORRUPT] {0}: final download-back verification failed." -f $a.Final) -ForegroundColor Red
            $finalsOk = $false
        }
    }
}
finally { try { Remove-Item -LiteralPath $finalVerifyDir -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
if (-not $finalsOk) { Invoke-StagingFailureRecovery -Headline 'final artifact hash verification failed (one or more finals could not be confirmed by download-back hash)' }
Write-Host 'Final artifact verification (size + download-back hash): PASS' -ForegroundColor Green
Set-JournalState -Journal $journalObj -NewState 'FINALS_VERIFIED'

# Step 5b: commit the correlated request file (STEP 69B.1) AFTER all staging
# artifacts are verified and BEFORE the trigger. Gated by the human-controlled
# server-integration enablement (default DISABLED -> legacy behaviour unchanged).
$requestFileState = Send-CorrelatedRequestFile -RequestId $operationRequestId -Operation 'validate' -Version $targetVersion -IncludeZip ([bool]$IncludeZip) -Identity $operationIdentity
if ($requestFileState -eq 'sent') { Set-JournalState -Journal $journalObj -NewState 'REQUEST_SENT' }

# Step 6: create the VALIDATE trigger ONLY after all finals are verified by hash.
# Publication authorization hash = SHA-256 of the EXACT signed latest.json bytes (server contract).
$triggerContent = ('{0}  {1}' -f (Get-Sha256Hex $manifestLocal), $targetVersion)
$triggerLocal = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-trigger-' + [Guid]::NewGuid().ToString('N') + '.txt')
$triggerTmp = $triggerName + '.upload-' + $guid
try {
    Write-TextNoBom -Path $triggerLocal -Text $triggerContent
    $code = Invoke-SftpBatch -Lines @('put "{0}" "{1}"' -f (ConvertTo-SftpLocalPath $triggerLocal), ($remoteDir + $triggerTmp)) -What 'trigger upload'
    if ($code -ne 0) { Remove-RemotePaths @(($remoteDir + $triggerTmp)) -Why 'trigger upload failed'; Fail-Stage "trigger upload failed (exit $code); artifacts are staged but the VALIDATE trigger was NOT created." }
    $code = Invoke-SftpBatch -Lines @('rename "{0}" "{1}"' -f ($remoteDir + $triggerTmp), ($remoteDir + $triggerName)) -What 'trigger rename'
    if ($code -ne 0) {
        Remove-RemotePaths @(($remoteDir + $triggerTmp)) -Why 'trigger rename failed'
        Fail-Stage "trigger rename failed (exit $code); artifacts are staged but the VALIDATE trigger was NOT confirmed."
    }
    # Verify the trigger content landed exactly (download-back comparison).
    $triggerBack = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-trigger-back-' + [Guid]::NewGuid().ToString('N') + '.txt')
    $sha = Get-SftpDownloaded -RemotePath ($remoteDir + $triggerName) -LocalDest $triggerBack
    $expectedTriggerSha = Get-Sha256Hex $triggerLocal
    if ($null -eq $sha -or $sha -ne $expectedTriggerSha) {
        Fail-Stage "the VALIDATE trigger could not be verified in place (download-back mismatch); artifacts are staged - inspect $remoteDir."
    }
    try { Remove-Item -LiteralPath $triggerBack -Force } catch { }
    Set-JournalState -Journal $journalObj -NewState 'TRIGGER_CREATED'
}
finally { try { Remove-Item -LiteralPath $triggerLocal -Force } catch { } }
Set-JournalState -Journal $journalObj -NewState 'COMPLETED'

Write-Host ''
Write-Host ("=== Staged {0} {1} -> {2} ; trigger '{3}' created ===" -f $ReleaseConfig.AppName, $targetVersion, $remoteDir, $triggerName) -ForegroundColor Green
if ($backupMade.Count -gt 0) {
    Write-Host ("Replaced remote files were backed down to: {0}" -f $backupDir)
}
Write-Host 'IMPORTANT: SFTP success proves TRANSFER only. The server-side validation outcome is'
Write-Host 'PENDING - confirm it on the server (validator logs / publication status) before any'
Write-Host 'further step. This script never claims the validation succeeded.' -ForegroundColor Yellow
Write-Host 'After the validation outcome is independently confirmed, request the rehearsal with:'
Write-Host '  tools\Stage-Release.ps1 -Rehearse   (creates DEPLOY-DRYRUN; re-uploads NOTHING)' -ForegroundColor Yellow
Write-ReleaseLog -Tool $toolName -Message ("staged {0}; trigger={1}; validation=PENDING" -f $targetVersion, $triggerName)
exit 0