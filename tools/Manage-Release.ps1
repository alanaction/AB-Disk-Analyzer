<#
.SYNOPSIS
    Central release-management entry point for AB Disk Analyzer (Windows release management automation).

.DESCRIPTION
    Single entry point that consolidates the existing release toolchain:
      - Update-Version.ps1, Update-Changelog.ps1, Get-ReleaseStatus.ps1,
        Prepare-Release.ps1, Sign-PreparedRelease.ps1, Stage-Release.ps1,
        Test-UpdateManifest.ps1, Test-ReleaseAutomation.ps1, Test-ProductionRelease.ps1
    Provides (a) an interactive menu, (b) individually invocable -Action values, and
    (c) a guided 20-stage release workflow with safe resume.

    DESIGN RULES ENFORCED HERE:
      - Child tools are ALWAYS invoked as separate powershell.exe processes (never
        dot-sourced), so a child calling `exit` can never terminate this session.
      - All repository paths resolve from $PSScriptRoot, never from the current
        working directory (ISE / System32 / arbitrary CWD safe).
      - Interactive input uses Read-Host only (ISE compatible; no RawUI.ReadKey).
      - Production signing is HUMAN-OPERATOR ONLY: this script never handles
        passwords, never runs Sign-PreparedRelease.ps1 for a non-interactive
        caller, and never performs any server-side publication.
      - Never reports success for an operation that was not verified; unknown is
        never success. Vocabulary: PASS / FAIL / WARNING / PENDING / NOT RUN /
        UNKNOWN / NOT APPLICABLE.
      - Structured release history (JSONL) is written under the deployment
        workspace; secrets are never logged.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Manage-Release.ps1
    (interactive menu)

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Manage-Release.ps1 -Action readiness
    (read-only release readiness dashboard)

.NOTES
    Windows PowerShell 5.1 / ISE compatible. No module dependencies.

    EXIT CODES (-Action mode):
      0  success (for readiness: zero FAIL rows)
      1  failure (a stage/action failed; workflow state saved for resume)
      2  unknown action name
      3  halted-pending-external-confirmation: the guided workflow paused at a
         stage whose outcome can only be confirmed outside Windows in this
         phase (server validation / rehearsal). PENDING is never success;
         re-running resumes from the unresolved stage without repeating any
         upload or trigger.
#>
[CmdletBinding()]
param(
    # Non-interactive action name. Empty = interactive menu.
    [string]$Action = '',

    # Target version for candidate-oriented actions (defaults to pending state).
    [string]$Version = '',

    # Isolation seams (automated test harness points these at temp locations).
    [string]$ProjectRoot = '',
    [string]$Workspace = '',
    [string]$PendingStatePath = '',
    [string]$ProductionManifestUrl = '',
    [string]$ProductionSignatureUrl = '',
    # Trust-key seam for baseline authentication (empty = the approved production
    # trust key location). Used ONLY by the automated test harness.
    [string]$TrustKeyPath = '',

    # SFTP client seam for the read-only protected-results retrieval (Step 69B.1).
    # Empty = the real 'sftp' client; the automated test harness points this at the
    # mocked stub. Manage-Release NEVER uploads, renames or removes anything through
    # this client - it only lists and downloads (read-only retrieval).
    [string]$SftpPath = '',

    # Bounded polling for the server status actions (validation-status /
    # rehearsal-status). NEVER infinite: PollSeconds > 0 enables polling at that
    # interval; PollTimeoutSeconds bounds the TOTAL wait (default 300 s when
    # polling is enabled). 0/0 (the default) = a single read-only inspection.
    [int]$ServerStatusPollSeconds = 0,
    [int]$ServerStatusPollTimeoutSeconds = 0,

    # Stage-Release pass-through controls.
    [switch]$IncludeZip,
    [switch]$Rehearse,

    # List the supported -Action values and exit.
    [switch]$ListActions,

    # Explicit correlation-record lookup (STEP 69B.1.2 section 3): the exact
    # 32-hex request ID whose durable correlation record is to be displayed by
    # -Action correlation-lookup. Empty = list every durable record (read-only).
    [string]$RequestId = ''
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Paths: everything anchors to the SCRIPT location, never the CWD (§7).
# ---------------------------------------------------------------------------
$script:ToolsDir = $PSScriptRoot
if ($ProjectRoot) {
    $script:RepoRoot = [System.IO.Path]::GetFullPath($ProjectRoot)
} else {
    $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
}

# ReleaseConfiguration is a pure library (functions + $ReleaseConfig); dot-sourcing
# it is safe and gives us the shared config, version helpers, hashing and logging.
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

if ($Workspace) { $script:Workspace = [System.IO.Path]::GetFullPath($Workspace) }
else { $script:Workspace = $ReleaseConfig.DeploymentWorkspace }
if ($PendingStatePath) { $script:PendingStatePath = [System.IO.Path]::GetFullPath($PendingStatePath) }
else { $script:PendingStatePath = $ReleaseConfig.PendingStatePath }
if ($TrustKeyPath) { $script:TrustKeyPath = [System.IO.Path]::GetFullPath($TrustKeyPath) }
else { $script:TrustKeyPath = $ReleaseConfig.TrustKeyPath }

$script:HistoryPath  = Join-Path $script:Workspace 'release-history.jsonl'
$script:WorkflowPath = Join-Path $script:Workspace 'release-workflow-state.json'
$script:ValidationRequestsDir = Join-Path $script:Workspace 'validation-requests'

# ---------------------------------------------------------------------------
# Step 69B.1 protected server status infrastructure (client side).
#
# Everything below is READ-ONLY with respect to the server: the only remote
# operations this tool performs are `ls -l` listings and `get` downloads of
# protected result files. The new integration is DISABLED BY DEFAULT: nothing
# here ever connects remotely unless a human explicitly enabled the gate
# ({workspace}\server-integration.json) via -Action enable-server-integration.
# ---------------------------------------------------------------------------
$script:SftpPath = if ($SftpPath) { $SftpPath } else { 'sftp' }
$script:JournalPath = Join-Path $script:Workspace 'staging-operation.json'
$script:JournalHistory = Join-Path $script:Workspace 'staging-operations.jsonl'
$script:ServerResultStatesTerminal = @('PASS', 'FAIL', 'UNKNOWN')
# STEP 69B.1.2 section 3: durable per-request correlation records written by
# Stage-Release.ps1 at {workspace}\correlation\<requestId>.json. They are NEVER
# deleted by any tool in this repository, so validation and rehearsal identities
# remain independently retrievable long after the single-file journal was replaced.
$script:CorrelationDir = Join-Path $script:Workspace 'correlation'

# Bounded polling normalization: polling is only active when an explicit positive
# interval is given; the total wait is always bounded (default 300 s).
$script:PollSeconds = 0
$script:PollTimeoutSeconds = 0
if ($ServerStatusPollSeconds -gt 0) {
    $script:PollSeconds = $ServerStatusPollSeconds
    if ($ServerStatusPollTimeoutSeconds -gt 0) { $script:PollTimeoutSeconds = $ServerStatusPollTimeoutSeconds }
    else { $script:PollTimeoutSeconds = 300 }
}

# ---------------------------------------------------------------------------
# Console helpers (§5 colors: Green success, Yellow warning/pending, Red failure,
# Cyan headings, White info). Write-Host -ForegroundColor works in ISE.
# ---------------------------------------------------------------------------
function Write-Heading([string]$Text) { Write-Host ''; Write-Host $Text -ForegroundColor Cyan }
function Write-Info([string]$Text) { Write-Host $Text -ForegroundColor White }
function Write-Ok([string]$Text) { Write-Host $Text -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host $Text -ForegroundColor Yellow }
function Write-Bad([string]$Text) { Write-Host $Text -ForegroundColor Red }

function Write-Row([string]$Status, [string]$Item, [string]$Detail) {
    $color = 'White'
    switch ($Status) {
        'PASS' { $color = 'Green' }
        'FAIL' { $color = 'Red' }
        { $_ -in @('WARNING','PENDING','NOT RUN') } { $color = 'Yellow' }
        { $_ -in @('UNKNOWN','NOT APPLICABLE') } { $color = 'Gray' }
    }
    Write-Host ("  {0,-14} {1,-34} {2}" -f $Status, $Item, $Detail) -ForegroundColor $color
}

# Read-Host wrapper that degrades gracefully in non-interactive hosts.
function Read-Required([string]$Prompt, [string]$Expected) {
    if (-not [Environment]::UserInteractive) {
        throw "This action requires an interactive operator session (non-interactive host detected). Run it manually in a console or ISE."
    }
    $answer = Read-Host $Prompt
    if ($answer -ne $Expected) { throw "Confirmation text did not match ('$Expected' required). Action aborted; nothing was changed." }
}

# ---------------------------------------------------------------------------
# Child tool invocation: ALWAYS a separate process so a child `exit` cannot end
# this session (§5). Interactive children inherit the console (so Sign-Prepared
# Release can prompt the operator for the key password itself).
# ---------------------------------------------------------------------------
function Invoke-ChildTool([string]$ScriptName, [string[]]$ToolArgs) {
    $path = Join-Path $script:ToolsDir $ScriptName
    if (-not (Test-Path -LiteralPath $path)) { throw ("Tool not found: " + $path) }
    $psiArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $path) + $ToolArgs
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # Stream the child's stdout line-by-line AS IT ARRIVES. Capturing the whole
        # output first would hide an interactive child prompt (e.g. the production
        # signing password prompt) until the child exits - the operator would face
        # an apparently hung process and could deadlock. Streaming keeps every prompt
        # visible immediately; stdin stays inherited so the child can still prompt.
        # Because nothing is captured, child output can NEVER pollute this function's
        # return value: only the child's numeric exit code is returned.
        & powershell.exe @psiArgs 2>&1 | ForEach-Object { if ($null -ne $_) { Write-Host ([string]$_) } }
        $code = $LASTEXITCODE
        return $code
    } finally {
        $ErrorActionPreference = $prevEap
    }
}

# ---------------------------------------------------------------------------
# Structured release history (§17): one JSON object per line under the
# deployment workspace. Never logs secrets, passwords or key material.
# ---------------------------------------------------------------------------
function Write-History([string]$Operation, [string]$Result, [string]$Detail, [hashtable]$Extra) {
    try {
        New-Item -ItemType Directory -Path $script:Workspace -Force | Out-Null
        # Rotate at ~2 MB (keep one .1 backup).
        if ((Test-Path -LiteralPath $script:HistoryPath) -and
            ((Get-Item -LiteralPath $script:HistoryPath).Length -gt 2MB)) {
            if (Test-Path -LiteralPath ($script:HistoryPath + '.1')) { Remove-Item -LiteralPath ($script:HistoryPath + '.1') -Force }
            Move-Item -LiteralPath $script:HistoryPath -Destination ($script:HistoryPath + '.1') -Force
        }
        $commit = ''
        try { $commit = (& git -C $script:RepoRoot rev-parse HEAD 2>$null) | Select-Object -First 1 } catch { }
        $entry = [ordered]@{
            utc         = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            application = $ReleaseConfig.AppName
            version     = (Get-EffectivePendingVersion)
            operation   = $Operation
            result      = $Result   # Prepared/Signed/Staged/Validated/Rehearsed/Published/Verified/Failed/Pending/Unknown
            commit      = ([string]$commit).Trim()
            detail      = $Detail
        }
        if ($Extra) { foreach ($k in $Extra.Keys) { $entry[$k] = $Extra[$k] } }
        $json = ($entry | ConvertTo-Json -Compress -Depth 5)
        [System.IO.File]::AppendAllText($script:HistoryPath, $json + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Warn ("WARNING: could not append release history entry: " + $_.Exception.Message)
    }
}

function Get-EffectivePendingVersion {
    try {
        $state = Read-PendingReleaseState -StatePath $script:PendingStatePath
        if ($state -and $state.pendingVersion) { return [string]$state.pendingVersion }
    } catch { }
    # Fall back to the authoritative csproj version.
    try {
        $csproj = Join-Path $script:RepoRoot $ReleaseConfig.VersionSourceRelPath
        $v = Get-CspROVersionFromProject -ProjectPath $csproj
        if ($v) { return [string]$v.Version }
    } catch { }
    return ''
}

function Get-TargetVersion {
    if ($Version) {
        if (-not (Test-ReleaseVersionFormat -Version $Version)) { throw ("Invalid version format: " + $Version) }
        return $Version
    }
    $v = Get-EffectivePendingVersion
    if (-not $v) { throw "No target version: pending state is empty and the csproj version could not be read." }
    return $v
}

# ---------------------------------------------------------------------------
# Git helpers (read-only)
# ---------------------------------------------------------------------------
function Get-GitInfo {
    $info = [ordered]@{ Branch = ''; Commit = ''; Clean = 'UNKNOWN'; Sync = 'UNKNOWN' }
    try {
        $info.Branch = ((& git -C $script:RepoRoot rev-parse --abbrev-ref HEAD 2>$null) | Select-Object -First 1)
        $info.Commit = ((& git -C $script:RepoRoot rev-parse HEAD 2>$null) | Select-Object -First 1)
        $porcelain = (& git -C $script:RepoRoot status --porcelain 2>$null)
        $info.Clean = if ($null -eq $porcelain -or ($porcelain | Where-Object { $_ }).Count -eq 0) { 'PASS' } else { 'WARNING' }
        $counts = (& git -C $script:RepoRoot rev-list --count --left-right '@{u}...HEAD' 2>$null)
        if ($LASTEXITCODE -eq 0 -and $counts) {
            $parts = ($counts -split '\s+')
            $info.Sync = ("{0} behind / {1} ahead of upstream" -f $parts[0], $parts[1])
        }
    } catch { }
    return $info
}

# ---------------------------------------------------------------------------
# CHANGELOG readiness
# ---------------------------------------------------------------------------
function Get-ChangelogReadiness {
    try {
        $path = Join-Path $script:RepoRoot $ReleaseConfig.ChangelogRelPath
        if (-not (Test-Path -LiteralPath $path)) { return @{ Status = 'FAIL'; Detail = 'CHANGELOG.md not found' } }
        $text = [System.IO.File]::ReadAllText($path)
        if ($text -notmatch '(?m)^##\s+\[Unreleased\]') { return @{ Status = 'WARNING'; Detail = 'No [Unreleased] section' } }
        # Count non-empty bullet lines between [Unreleased] and the next ## heading.
        $m = [regex]::Match($text, '(?ms)^##\s+\[Unreleased\]\s*(.*?)(?=^##\s|\z)')
        $body = $m.Groups[1].Value
        $entries = @([regex]::Matches($body, '(?m)^\s*-\s+\S') ).Count
        if ($entries -gt 0) { return @{ Status = 'PASS'; Detail = ("[Unreleased] section has {0} entr(ies)" -f $entries) } }
        return @{ Status = 'WARNING'; Detail = '[Unreleased] section is empty' }
    } catch {
        return @{ Status = 'UNKNOWN'; Detail = $_.Exception.Message }
    }
}

# ---------------------------------------------------------------------------
# Candidate inspection helpers
# ---------------------------------------------------------------------------
function Get-CandidateInfo([string]$TargetVersion) {
    $dir = Join-Path $script:Workspace $TargetVersion
    $info = [ordered]@{ Exists = $false; Dir = $dir; Files = @(); ExeSha = ''; ZipSha = ''; ManifestSha = ''; SignatureSha = ''; ReceiptSha = ''; SignatureValid = 'NOT RUN' }
    if (-not (Test-Path -LiteralPath $dir)) { return $info }
    $info.Exists = $true
    $exeName = '{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, $TargetVersion
    $zipName = '{0}-{1}-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName, $TargetVersion
    foreach ($n in @($exeName, $zipName, "$exeName.sha256", "$zipName.sha256", 'latest.json', 'latest.json.sig', 'RELEASE-SUMMARY.json', 'RELEASE-NOTES.md', 'SIGNING-RECEIPT.txt')) {
        $p = Join-Path $dir $n
        if (Test-Path -LiteralPath $p) { $info.Files += $n }
    }
    try { if (Test-Path -LiteralPath (Join-Path $dir $exeName)) { $info.ExeSha = Get-Sha256Hex (Join-Path $dir $exeName) } } catch { }
    try { if (Test-Path -LiteralPath (Join-Path $dir $zipName)) { $info.ZipSha = Get-Sha256Hex (Join-Path $dir $zipName) } } catch { }
    try { if (Test-Path -LiteralPath (Join-Path $dir 'latest.json')) { $info.ManifestSha = Get-Sha256Hex (Join-Path $dir 'latest.json') } } catch { }
    try { if (Test-Path -LiteralPath (Join-Path $dir 'latest.json.sig')) { $info.SignatureSha = Get-Sha256Hex (Join-Path $dir 'latest.json.sig') } } catch { }
    try { if (Test-Path -LiteralPath (Join-Path $dir 'SIGNING-RECEIPT.txt')) { $info.ReceiptSha = Get-Sha256Hex (Join-Path $dir 'SIGNING-RECEIPT.txt') } } catch { }
    # Signature verification is delegated to the ONE crypto contract tool.
    # STEP 69A.2: -TrustKeyPath is MANDATORY for Test-UpdateManifest.ps1; without
    # it the child always fails parameter binding, which silently turned every
    # candidate signature check into 'FAIL' (approval always blocked, readiness
    # row always FAIL). Pass the manager's seam-resolved trust key so both the
    # production default and the -TrustKeyPath override work.
    if ((Test-Path -LiteralPath (Join-Path $dir 'latest.json')) -and (Test-Path -LiteralPath (Join-Path $dir 'latest.json.sig'))) {
        $code = Invoke-ChildTool 'Test-UpdateManifest.ps1' @('-ManifestPath', (Join-Path $dir 'latest.json'), '-SignaturePath', (Join-Path $dir 'latest.json.sig'), '-TrustKeyPath', $script:TrustKeyPath, '-ExpectedApplication', $ReleaseConfig.AppName, '-TrustedHosts', $ReleaseConfig.TrustedHosts)
        $info.SignatureValid = if ($code -eq 0) { 'PASS' } else { 'FAIL' }
    }
    return $info
}

function Get-SigningReceipt([string]$TargetVersion) {
    <#
        Step 69A.2 section 2: parses SIGNING-RECEIPT.txt in the EXACT format
        written by Sign-PreparedRelease.ps1. The production signing tool appends
        the explanatory annotation '<-- production deployment authorization value'
        to the Manifest SHA-256 line; the OLD parser kept that annotation inside
        the checksum value, so every legitimate production receipt reported a
        spurious MISMATCH. This parser recognises the supported format and fails
        CLOSED (returns $null) unless:
          - every required hash field (Manifest / Executable / ZIP / Signature
            SHA-256) is present EXACTLY ONCE (duplicate = ambiguous = reject),
          - every hash value is EXACTLY 64 hexadecimal characters (the trailing
            annotation / byte-count suffix is stripped, never retained),
          - the 'Signature verification against the production public trust key'
            field is present and reports PASS.
        Unknown extra lines are tolerated (the format may gain fields); the
        required fields above are the enforced contract.
    #>
    $dir = Join-Path $script:Workspace $TargetVersion
    $p = Join-Path $dir 'SIGNING-RECEIPT.txt'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try {
        $seen = @{}          # normalized key -> occurrence count
        $firstValue = @{}    # normalized key -> first raw value
        $order = New-Object System.Collections.ArrayList
        foreach ($line in [System.IO.File]::ReadAllLines($p)) {
            $idx = $line.IndexOf(':')
            if ($idx -le 0) { continue }
            $key = $line.Substring(0, $idx).Trim()
            $val = $line.Substring($idx + 1).Trim()
            $nk = $key.ToLowerInvariant()
            if ($seen.ContainsKey($nk)) { $seen[$nk] = $seen[$nk] + 1 }
            else { $seen[$nk] = 1; $firstValue[$nk] = $val; $null = $order.Add($nk) }
        }
        # Required hash fields: exactly one occurrence each, exactly 64 hex chars.
        $required = @('manifest sha-256', 'executable sha-256', 'zip sha-256', 'signature sha-256')
        $hashes = [ordered]@{}
        foreach ($rk in $required) {
            if (-not $seen.ContainsKey($rk)) { return $null }
            if ($seen[$rk] -ne 1) { return $null }
            $val = [string]$firstValue[$rk]
            $m = [regex]::Match($val, '^([0-9a-fA-F]{64})(\s|$)')
            if (-not $m.Success) { return $null }
            $hashes[$rk] = $m.Groups[1].Value
        }
        # The receipt's own verification line must be present and PASS.
        $verKey = 'signature verification against the production public trust key'
        if (-not $seen.ContainsKey($verKey)) { return $null }
        if ($seen[$verKey] -ne 1) { return $null }
        if (([string]$firstValue[$verKey]).Trim() -ine 'PASS') { return $null }
        # Informational fields (tolerated when absent; duplicated = reject).
        $receipt = [ordered]@{
            ManifestSha256    = $hashes['manifest sha-256']
            ExecutableSha256  = $hashes['executable sha-256']
            ZipSha256         = $hashes['zip sha-256']
            SignatureSha256   = $hashes['signature sha-256']
            SignatureVerification = ([string]$firstValue[$verKey]).Trim()
        }
        foreach ($opt in @('signed (utc)', 'candidate dir', 'trust anchor', 'production baseline')) {
            if ($seen.ContainsKey($opt) -and ($seen[$opt] -ne 1)) { return $null }
            $receipt[$opt] = if ($seen.ContainsKey($opt)) { [string]$firstValue[$opt] } else { '' }
        }
        return $receipt
    } catch {
        return $null
    }
}

# ---------------------------------------------------------------------------
# ACTIONS
# ---------------------------------------------------------------------------

function Show-Status {
    Write-Heading 'Release status (Get-ReleaseStatus.ps1)'
    $code = Invoke-ChildTool 'Get-ReleaseStatus.ps1' @('-ProjectRoot', $script:RepoRoot, '-Workspace', $script:Workspace, '-PendingStatePath', $script:PendingStatePath)
    Write-History 'status' $(if ($code -eq 0) { 'Verified' } else { 'Failed' }) ("exit {0}" -f $code)
    if ($code -ne 0) { Write-Warn 'Status reported at least one FAIL row (see above). Unknown is never success.' }
    return $code
}

function Show-Readiness {
    Write-Heading 'Release readiness dashboard'
    $rows = @()

    # 1. Identity + versions
    $rows += ,@('PASS', 'Application', $ReleaseConfig.AppName)
    $csprojVersion = ''
    try {
        $csproj = Join-Path $script:RepoRoot $ReleaseConfig.VersionSourceRelPath
        $csprojVersion = (Get-CspROVersionFromProject -ProjectPath $csproj).Version
        $rows += ,@('PASS', 'Local version (csproj)', $csprojVersion)
    } catch { $rows += ,@('FAIL', 'Local version (csproj)', $_.Exception.Message) }

    try {
        $amVersion = Get-AppManifestAssemblyVersion -ManifestPath (Join-Path $script:RepoRoot $ReleaseConfig.AppManifestRelPath)
        if ($csprojVersion -and ($amVersion -eq ($csprojVersion + '.0'))) { $rows += ,@('PASS', 'Manifest identity', ($amVersion)) }
        else { $rows += ,@('FAIL', 'Manifest identity', ("csproj={0} manifest={1}" -f $csprojVersion, $amVersion)) }
    } catch { $rows += ,@('FAIL', 'Manifest identity', $_.Exception.Message) }

    # 2. Pending state
    try {
        $state = Read-PendingReleaseState -StatePath $script:PendingStatePath
        if ($state.pendingVersion) {
            $rows += ,@('PASS', 'Pending version', ("{0} (classification: {1}; baseline: {2})" -f $state.pendingVersion, $state.classification, $state.baselineProductionVersion))
        } else { $rows += ,@('WARNING', 'Pending state', 'pending-release.json missing, unreadable or carries no pending version') }
    } catch { $rows += ,@('WARNING', 'Pending state', $_.Exception.Message) }

    # 3. Git
    $git = Get-GitInfo
    $rows += ,@($(if ($git.Branch -eq 'development') { 'PASS' } else { 'WARNING' }), 'Branch', $git.Branch)
    $rows += ,@($(if ($git.Commit) { 'PASS' } else { 'UNKNOWN' }), 'HEAD commit', $git.Commit)
    $rows += ,@($git.Clean, 'Working tree', $(if ($git.Clean -eq 'PASS') { 'clean' } else { 'uncommitted changes present' }))
    $rows += ,@($(if ($git.Sync -eq 'UNKNOWN') { 'UNKNOWN' } else { 'PASS' }), 'Remote sync', $git.Sync)

    # 4. Changelog
    $cl = Get-ChangelogReadiness
    $rows += ,@($cl.Status, 'Changelog', $cl.Detail)

    # 5. Authenticated production baseline (read-only HTTPS GETs)
    $prodInfo = $null
    try {
        $prodInfo = Get-AuthenticatedProductionManifest -ManifestUrl $(if ($ProductionManifestUrl) { $ProductionManifestUrl } else { $ReleaseConfig.ProductionManifestUrl }) -SignatureUrl $(if ($ProductionSignatureUrl) { $ProductionSignatureUrl } else { $ReleaseConfig.ProductionSignatureUrl }) -TrustKeyPath $script:TrustKeyPath
    } catch { }
    if ($prodInfo) {
        $rows += ,@('PASS', 'Production baseline (authenticated)', $prodInfo.Version)
    } else {
        $rows += ,@('UNKNOWN', 'Production baseline (authenticated)', 'manifest+signature could not be authenticated (offline, unreachable or signature failure)')
    }

    # 6. Trust key (the approved production public trust anchor).
    # Deliberately checks $ReleaseConfig.TrustKeyPath (the repository-embedded
    # PUBLIC anchor, resolved via the -ProjectRoot seam) rather than the caller
    # -TrustKeyPath override: this dashboard row must always report whether the
    # repo's committed anchor matches the approved SPKI fingerprint. A test-only
    # disposable key passed via -TrustKeyPath must never make this row PASS.
    try {
        $null = Test-ApprovedProductionTrustKey -TrustKeyXmlPath $ReleaseConfig.TrustKeyPath
        $rows += ,@('PASS', 'Production trust key', 'embedded public key matches the approved SPKI fingerprint')
    } catch { $rows += ,@('FAIL', 'Production trust key', $_.Exception.Message) }

    # 7. Candidate for the target version
    $target = ''
    try { $target = Get-TargetVersion } catch { }
    if ($target) {
        $cand = Get-CandidateInfo $target
        if ($cand.Exists) {
            $rows += ,@('PASS', ("Candidate {0}" -f $target), ("{0} expected artifact(s): {1}" -f $cand.Files.Count, ($cand.Files -join ', ')))
            $rows += ,@($cand.SignatureValid, 'Candidate signature', $(if ($cand.SignatureValid -eq 'PASS') { 'RSA-PSS verification passed' } elseif ($cand.SignatureValid -eq 'NOT RUN') { 'no manifest+signature pair present' } else { 'signature verification FAILED - do not stage' }))
            if ($cand.ExeSha) { $rows += ,@('PASS', 'EXE SHA-256', $cand.ExeSha) } else { $rows += ,@('PENDING', 'EXE SHA-256', 'not built yet') }
            if ($cand.ZipSha) { $rows += ,@('PASS', 'ZIP SHA-256', $cand.ZipSha) } else { $rows += ,@('PENDING', 'ZIP SHA-256', 'not present') }
        } else {
            $rows += ,@('PENDING', ("Candidate {0}" -f $target), 'candidate directory does not exist yet')
        }
    }

    # 8. Server validation / rehearsal (Step 69B.1 protected status infrastructure;
    #    the integration gate is DISABLED by default - PENDING until results are
    #    retrieved and correlated, never assumed).
    $gate = Get-ServerIntegrationState -WorkspaceOverride $script:Workspace
    if ($gate.Enabled) {
        $rows += ,@('PENDING', 'Server validation', 'integration ENABLED - retrieve protected results with -Action validation-status')
        $rows += ,@('PENDING', 'Server rehearsal', 'integration ENABLED - retrieve protected results with -Action rehearsal-status')
    }
    else {
        $rows += ,@('PENDING', 'Server validation', 'server integration DISABLED (default) - legacy trigger flow; see server\linux\INSTALLATION-PLAN.md')
        $rows += ,@('PENDING', 'Server rehearsal', 'DEPLOY-DRYRUN results are reported only when independently confirmed')
    }

    Write-Heading 'Readiness rows'
    foreach ($r in $rows) { Write-Row $r[0] $r[1] ([string]$r[2]) }
    $failCount = @($rows | Where-Object { $_[0] -eq 'FAIL' }).Count
    Write-History 'readiness' $(if ($failCount -eq 0) { 'Verified' } else { 'Failed' }) ("{0} row(s), {1} FAIL" -f $rows.Count, $failCount)
    if ($failCount -gt 0) { Write-Warn ("{0} FAIL row(s) above - resolve before preparing a candidate." -f $failCount) }
    # Step 69A.1: normalize to a 0/1 success flag so a standalone -Action readiness
    # never returns a raw FAIL count that could collide with the reserved exit codes
    # (2 = unknown action, 3 = paused pending external confirmation).
    return $(if ($failCount -gt 0) { 1 } else { 0 })
}

function Invoke-AppTests {
    Write-Heading 'Application test suite (dotnet run --project tests\ABDiskAnalyzer.Tests -c Release)'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & dotnet run --project (Join-Path $script:RepoRoot 'tests\ABDiskAnalyzer.Tests') -c Release
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prevEap }
    $sw.Stop()
    Write-History 'app-tests' $(if ($code -eq 0) { 'Verified' } else { 'Failed' }) ("exit {0}, {1:N1}s" -f $code, $sw.Elapsed.TotalSeconds)
    if ($code -eq 0) { Write-Ok 'Application test suite passed.' } else { Write-Bad 'Application test suite reported failures.' }
    return $code
}

function Invoke-AutomationTests {
    Write-Heading 'Release automation test suite (Test-ReleaseAutomation.ps1)'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $code = Invoke-ChildTool 'Test-ReleaseAutomation.ps1' @()
    $sw.Stop()
    Write-History 'automation-tests' $(if ($code -eq 0) { 'Verified' } else { 'Failed' }) ("exit {0}, {1:N1}s" -f $code, $sw.Elapsed.TotalSeconds)
    if ($code -eq 0) { Write-Ok 'Release automation test suite passed.' } else { Write-Bad 'Release automation test suite reported failures.' }
    return $code
}

function Invoke-VersionAction([string]$ChangeType) {
    Write-Heading ("Version management (Update-Version.ps1, change type: {0})" -f $ChangeType)
    $args = @('-ChangeType', $ChangeType, '-ProjectRoot', $script:RepoRoot, '-PendingStatePath', $script:PendingStatePath)
    $code = Invoke-ChildTool 'Update-Version.ps1' $args
    Write-History 'version' $(if ($code -eq 0) { 'Prepared' } else { 'Failed' }) ("changeType={0} exit {1}" -f $ChangeType, $code)
    return $code
}

function Invoke-Prepare {
    $target = Get-TargetVersion
    Write-Heading ("Candidate preparation (Prepare-Release.ps1, version {0})" -f $target)
    Write-Warn 'Preparation refuses to overwrite an existing candidate and gates on the full app test suite + win-x64 publish profile.'
    $args = @('-Version', $target, '-ProjectRoot', $script:RepoRoot, '-Workspace', $script:Workspace, '-PendingStatePath', $script:PendingStatePath)
    $code = Invoke-ChildTool 'Prepare-Release.ps1' $args
    Write-History 'prepare-candidate' $(if ($code -eq 0) { 'Prepared' } else { 'Failed' }) ("version {0} exit {1}" -f $target, $code)
    return $code
}

function Invoke-VerifyCandidate {
    $target = Get-TargetVersion
    Write-Heading ("Candidate verification (Get-ReleaseStatus.ps1, version {0})" -f $target)
    $code = Invoke-ChildTool 'Get-ReleaseStatus.ps1' @('-Version', $target, '-ProjectRoot', $script:RepoRoot, '-Workspace', $script:Workspace, '-PendingStatePath', $script:PendingStatePath)
    Write-History 'verify-candidate' $(if ($code -eq 0) { 'Verified' } else { 'Failed' }) ("version {0} exit {1}" -f $target, $code)
    if ($code -eq 0) { Write-Ok 'Candidate verification passed.' } else { Write-Bad 'Candidate verification reported FAIL rows.' }
    return $code
}

function Invoke-SignAction {
    # Step 69A.2 section 4: Windows PowerShell ISE 5.1 cannot reliably deliver an
    # interactive password prompt to a child console process (ISE hosts its own
    # script pane; the child's Read-Host does not attach to a real console the way
    # a normal powershell.exe window does). Fail CLOSED here rather than risk an
    # apparently-hung signing process or an insecure workaround. The ABDA_SIMULATE_ISE_HOST
    # seam lets the automated test harness exercise this refusal offline; faking it
    # can only ever cause a refusal, never bypass one.
    $isIseHost = ($Host.Name -eq 'Windows PowerShell ISE Host') -or ($env:ABDA_SIMULATE_ISE_HOST -eq '1')
    if ($isIseHost) {
        Write-Bad 'Windows PowerShell ISE detected - interactive production signing is REFUSED in ISE.'
        Write-Info 'Production signing requires a real interactive console so Sign-PreparedRelease.ps1 can prompt for the key password securely.'
        Write-Info 'Open a NORMAL Windows PowerShell console (powershell.exe, not ISE) and run:'
        Write-Info ("  powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""{0}"" -Action sign" -f (Join-Path $script:ToolsDir 'Manage-Release.ps1'))
        Write-Info 'Never pass the signing password on the command line and never store it in plaintext; the prompt is the only supported channel.'
        Write-History 'sign' 'Failed' 'ISE host refused - interactive password prompting is not supported inside ISE; use a normal Windows PowerShell console'
        return 1
    }
    Write-Heading 'Production signing - HUMAN OPERATOR ONLY'
    Write-Bad 'This action signs the prepared candidate for production deployment.'
    Write-Info 'The private signing key never leaves this workstation; the password is prompted by Sign-PreparedRelease.ps1 itself.'
    Write-Info 'This toolchain NEVER stores, transmits or logs the password. Claude must never run this action.'
    Read-Required 'Type SIGN to authorize production signing: ' 'SIGN'
    Write-History 'sign' 'Pending' 'operator authorized; delegating to Sign-PreparedRelease.ps1'
    $target = Get-TargetVersion
    $code = Invoke-ChildTool 'Sign-PreparedRelease.ps1' @('-Version', $target, '-ProjectRoot', $script:RepoRoot, '-Workspace', $script:Workspace, '-PendingStatePath', $script:PendingStatePath)
    Write-History 'sign' $(if ($code -eq 0) { 'Signed' } else { 'Failed' }) ("version {0} exit {1}" -f $target, $code)
    if ($code -eq 0) { Write-Ok 'Signing completed and post-sign verification passed.' } else { Write-Bad 'Signing failed or was aborted; candidate remains unsigned.' }
    return $code
}

function Invoke-StageAction {
    Write-Heading 'Staging (Stage-Release.ps1 - SFTP upload to /staging/disk-analyzer/)'
    Read-Required 'Type STAGE to authorize the SFTP staging upload: ' 'STAGE'
    $target = Get-TargetVersion
    $args = @('-Version', $target, '-ProjectRoot', $script:RepoRoot, '-Workspace', $script:Workspace, '-PendingStatePath', $script:PendingStatePath)
    if ($IncludeZip) { $args += '-IncludeZip' }
    # Step 69B.1: forward the SFTP client seam so the automated test harness (or an
    # operator pointing at a custom client) reaches Stage-Release through the SAME
    # mocked/selected client. The default ('sftp') is never forwarded.
    if ($SftpPath) { $args += @('-SftpPath', $script:SftpPath) }
    Write-History 'stage' 'Pending' ("version {0} exit-pending" -f $target)
    $code = Invoke-ChildTool 'Stage-Release.ps1' $args
    Write-History 'stage' $(if ($code -eq 0) { 'Staged' } else { 'Failed' }) ("version {0} exit {1}" -f $target, $code)
    if ($code -eq 0) {
        Write-Ok 'Staging completed with size + download-back verification. SFTP success proves TRANSFER only - server-side validation is still PENDING.'
    } else { Write-Bad 'Staging failed. See the output above; recovery rules are reported verbatim.' }
    return $code
}

function Invoke-RehearsalAction {
    Write-Heading 'Deployment rehearsal request (DEPLOY-DRYRUN)'
    Write-Info 'A rehearsal requires the signed artifacts to be ALREADY STAGED. Stage-Release.ps1 -Rehearse uploads only the DEPLOY-DRYRUN trigger.'
    Read-Required 'Type DRYRUN to request a deployment rehearsal: ' 'DRYRUN'
    $target = Get-TargetVersion
    $stageArgs = @('-Version', $target, '-ProjectRoot', $script:RepoRoot, '-Workspace', $script:Workspace, '-PendingStatePath', $script:PendingStatePath, '-Rehearse')
    # STEP 69B.1.1 section 4: preserve the IncludeZip preference through the manager.
    # The rehearsal identity must carry the SAME artifact set that was staged, so the
    # ZIP must be part of the rehearsal request exactly when it was part of staging.
    if ($IncludeZip) { $stageArgs += '-IncludeZip' }
    if ($SftpPath) { $stageArgs += @('-SftpPath', $script:SftpPath) }
    $code = Invoke-ChildTool 'Stage-Release.ps1' $stageArgs
    Write-History 'rehearsal-request' $(if ($code -eq 0) { 'Pending' } else { 'Failed' }) ("version {0} exit {1}" -f $target, $code)
    if ($code -eq 0) { Write-Warn 'DEPLOY-DRYRUN trigger uploaded. Rehearsal outcome is PENDING until independently confirmed on the server.' }
    return $code
}

function Invoke-RequestValidation([string]$Kind = 'server-validation') {
    Write-Heading 'Server validation request'
    $target = Get-TargetVersion
    $requestId = [Guid]::NewGuid().ToString('N').Substring(0, 12)
    try {
        New-Item -ItemType Directory -Path $script:ValidationRequestsDir -Force | Out-Null
        $cand = Get-CandidateInfo $target
        # De-duplication: if a PENDING request record for the SAME version and
        # kind already exists, reuse it instead of piling up duplicates. A resumed
        # or retried workflow must never multiply external request records.
        $existing = $null
        foreach ($f in @(Get-ChildItem -LiteralPath $script:ValidationRequestsDir -Filter ('{0}-*.json' -f $target) -File -ErrorAction SilentlyContinue)) {
            try {
                $r = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json
                if ($r.status -eq 'PENDING' -and ([string]$r.kind -eq $Kind)) { $existing = $f.FullName; break }
            } catch { }
        }
        if ($existing) {
            Write-History 'request-validation' 'Pending' ("reusing existing PENDING request for kind {0}" -f $Kind)
            Write-Info ("An identical PENDING request already exists: " + (Split-Path -Leaf $existing))
        } else {
            $record = [ordered]@{
                schemaVersion   = 1
                requestId       = $requestId
                requestedUtc    = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                application     = $ReleaseConfig.AppName
                version         = $target
                kind            = $Kind
                exeSha256       = $cand.ExeSha
                zipSha256       = $cand.ZipSha
                manifestSha256  = $cand.ManifestSha
                status          = 'PENDING'
                note            = 'LOCAL tracking record only - this is NOT a submitted request. The actual correlated request is uploaded by Stage-Release.ps1 exclusively when the server integration gate is explicitly enabled (disabled by default). See SERVER-INTEGRATION-CONTRACT.md.'
            }
            $p = Join-Path $script:ValidationRequestsDir ("{0}-{1}.json" -f $target, $requestId)
            $record | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $p -Encoding ASCII
            Write-History 'request-validation' 'Pending' ("requestId {0}" -f $requestId)
        }
    } catch { Write-Warn ("WARNING: could not write validation request record: " + $_.Exception.Message) }
    Write-Warn 'This local record does NOT mean a request was submitted. Server integration is DISABLED by default; when explicitly enabled, Stage-Release.ps1 uploads the correlated request and outcomes are read from the protected result store. Manual verification steps:'
    Write-Info ("  1. Confirm the staged finals exist remotely: sftp {0} 'ls -l {1}'" -f $ReleaseConfig.SftpAlias, $ReleaseConfig.RemoteStagingDir)
    Write-Info '  2. Server-side validation (ab-publish pipeline) runs out-of-band; record the outcome in the validation-requests record.'
    Write-Info '  3. Never create a DEPLOY trigger from Windows; production publication is a separate explicit server-side action.'
    return 0
}

function Show-ApprovalSummary {
    # Returns 1 when the summary identifies a BLOCKING problem (missing candidate,
    # unverified signature, missing signing receipt, or receipt/manifest hash
    # mismatch) and 0 otherwise. Callers that gate progress MUST use the return
    # value - unknown/failed checks are never treated as approval.
    $blocking = 0
    $target = Get-TargetVersion
    Write-Heading ("Deployment approval summary (version {0})" -f $target)
    $cand = Get-CandidateInfo $target
    if (-not $cand.Exists) { Write-Warn 'No candidate directory exists yet (PENDING).'; Write-History 'approval-summary' 'Failed' ("version {0} - no candidate" -f $target); return 1 }
    Write-Info ("Candidate directory : {0}" -f $cand.Dir)
    Write-Info ("Artifacts present   : {0}" -f ($cand.Files -join ', '))
    Write-Info ("EXE SHA-256         : {0}" -f $(if ($cand.ExeSha) { $cand.ExeSha } else { '(not built)' }))
    Write-Info ("ZIP SHA-256         : {0}" -f $(if ($cand.ZipSha) { $cand.ZipSha } else { '(not present)' }))
    Write-Info ("Manifest SHA-256    : {0}" -f $(if ($cand.ManifestSha) { $cand.ManifestSha } else { '(not present)' }))
    Write-Info ("Signature SHA-256   : {0}" -f $(if ($cand.SignatureSha) { $cand.SignatureSha } else { '(unsigned)' }))
    Write-Row $cand.SignatureValid 'Signature verification' $(if ($cand.SignatureValid -eq 'PASS') { 'RSA-PSS verified against the approved trust key' } else { 'see status rows above' })
    if ($cand.SignatureValid -ne 'PASS') { $blocking = 1 }
    $receipt = Get-SigningReceipt $target
    if ($receipt) {
        Write-Info '--- SIGNING-RECEIPT.txt (independent authorization source) ---'
        foreach ($k in $receipt.Keys) { Write-Info ("  {0}: {1}" -f $k, $receipt[$k]) }
        # Step 69A.2 section 2: cross-check EVERY applicable receipt hash against the
        # artifact actually on disk now (case-insensitive). An empty candidate hash
        # (artifact missing/changed) is a MISMATCH, never a pass.
        $checks = @(
            @('Manifest SHA-256',    $receipt.ManifestSha256,   $cand.ManifestSha,   'latest.json'),
            @('Executable SHA-256',  $receipt.ExecutableSha256,  $cand.ExeSha,        'executable'),
            @('ZIP SHA-256',         $receipt.ZipSha256,          $cand.ZipSha,        'portable ZIP'),
            @('Signature SHA-256',   $receipt.SignatureSha256,   $cand.SignatureSha,  'detached signature')
        )
        foreach ($chk in $checks) {
            $name = $chk[0]; $want = $chk[1]; $have = [string]$chk[2]
            if (-not $have) {
                Write-Bad ("MISMATCH: signing receipt {0} field is present but the {1} is missing from the candidate directory - do NOT stage." -f $name, $chk[3])
                $blocking = 1
            } elseif ($want -ine $have) {
                Write-Bad ("MISMATCH: signing receipt {0} differs from the {1} on disk - candidate changed after signing. Do NOT stage." -f $name, $chk[3])
                $blocking = 1
            } else {
                Write-Ok ("Signing receipt {0} matches the {1} currently on disk." -f $name, $chk[3])
            }
        }
    } else {
        Write-Warn 'No SIGNING-RECEIPT.txt (or the receipt does not match the supported format) - candidate is NOT signed or evidence is invalid. Staging must not proceed.'
        $blocking = 1
    }
    $git = Get-GitInfo
    Write-Info ("Source commit         : {0} (branch {1})" -f $git.Commit, $git.Branch)
    Write-Info 'Server validation       : PENDING (protected status infrastructure; -Action validation-status)'
    Write-Info 'Rehearsal              : PENDING until independently confirmed (-Action rehearsal-status)'
    Write-Warn 'Production publication (DEPLOY) is a SEPARATE explicit human action on the server. This tool never performs it.'
    Write-History 'approval-summary' $(if ($blocking -eq 0) { 'Pending' } else { 'Failed' }) ("version {0}; blocking={1}" -f $target, $blocking)
    return $blocking
}

function Invoke-VerifyPublished {
    Write-Heading 'Production HTTPS verification (Test-ProductionRelease.ps1 - read-only, STRICT)'
    $args = @('-ProjectRoot', $script:RepoRoot)
    if ($ProductionManifestUrl) { $args += @('-ManifestUrl', $ProductionManifestUrl) }
    if ($ProductionSignatureUrl) { $args += @('-SignatureUrl', $ProductionSignatureUrl) }
    # STRICT mode is ALWAYS on for this action: post-publication verification must
    # prove production EQUALS the intended release version. An older published
    # version is PENDING at best (a newer candidate may still be in preparation),
    # never a success; mandatory rows that are NOT RUN/UNKNOWN escalate to FAIL.
    $args += '-Strict'
    # Resolve the target version even when the caller did not pass -Version: an
    # unversioned run would leave the 'Expected version match' row NOT RUN, and a
    # mandatory gate must never silently become NOT RUN.
    $effVersion = $Version
    if (-not $effVersion) { try { $effVersion = Get-TargetVersion } catch { $effVersion = '' } }
    if ($effVersion) {
        $args += @('-ExpectedVersion', $effVersion)
        # Step 69A.2 section 3: pass the candidate directory derived from the resolved
        # workspace + target version so the strict candidate evidence rows compare the
        # INTENDED candidate byte-for-byte (missing candidate fails closed under -Strict).
        $args += @('-CandidateDir', (Join-Path $script:Workspace $effVersion))
    }
    $code = Invoke-ChildTool 'Test-ProductionRelease.ps1' $args
    Write-History 'verify-published' $(if ($code -eq 0) { 'Verified' } else { 'Failed' }) ("exit {0}; expected {1}" -f $code, $(if ($effVersion) { $effVersion } else { '(unresolved)' }))
    return $code
}

function Show-GitHubInfo {
    Write-Heading 'GitHub release preparation (READ-ONLY readiness)'
    $target = Get-TargetVersion
    $cand = Get-CandidateInfo $target
    Write-Info ("Repository            : {0} (private)" -f $ReleaseConfig.RepoName)
    Write-Info ("Proposed tag          : v{0}" -f $target)
    Write-Info ("Proposed release title: {0} v{1}" -f $ReleaseConfig.AppName, $target)
    Write-Info 'Proposed asset inventory (preserve the v1.2.0 pattern):'
    foreach ($n in @(('{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, $target), ('{0}-{1}-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName, $target), ('{0}-{1}.exe.sha256' -f $ReleaseConfig.ExecutableBaseName, $target), ('{0}-{1}-win-x64.zip.sha256' -f $ReleaseConfig.ExecutableBaseName, $target), 'latest.json', 'latest.json.sig')) {
        $present = if ($cand.Exists) { Test-Path -LiteralPath (Join-Path $cand.Dir $n) } else { $false }
        Write-Row $(if ($present) { 'PASS' } else { 'PENDING' }) 'asset' $n
    }
    Write-Info 'Internal receipts/summaries (SIGNING-RECEIPT.txt, RELEASE-SUMMARY.json) are NEVER attached to a GitHub release.'
    # Read-only collision checks when gh is available.
    $gh = Get-Command gh -ErrorAction SilentlyContinue
    if (-not $gh) { Write-Warn 'gh CLI not available - tag/release collision checks NOT RUN.' }
    else {
        try {
            $tags = ((& gh api ("repos/{0}/tags?per_page=100" -f $ReleaseConfig.RepoName) --jq '.[].name' 2>$null) | Out-String)
            if ($tags -match ('(?m)^v' + [regex]::Escape($target) + '\s*$')) { Write-Bad 'TAG COLLISION: tag already exists. Do not create another.' } else { Write-Ok 'No tag collision for the proposed tag.' }
            $relCheck = & gh api ("repos/{0}/releases/tags/v{1}" -f $ReleaseConfig.RepoName, $target 2>$null)
            if ($LASTEXITCODE -eq 0) { Write-Bad 'RELEASE COLLISION: a GitHub release already exists for this tag.' } else { Write-Ok 'No existing GitHub release for the proposed tag.' }
        } catch { Write-Warn ("GitHub read-only checks could not run: " + $_.Exception.Message) }
    }
    Write-Warn 'Creating the tag / publishing the release is approval-controlled and performed only by explicit human action.'
    Write-History 'github-info' 'Pending' ("version {0}" -f $target)
}

function Show-History {
    Write-Heading 'Release history (most recent last)'
    if (-not (Test-Path -LiteralPath $script:HistoryPath)) { Write-Info 'No history file yet.'; return }
    $lines = [System.IO.File]::ReadAllLines($script:HistoryPath) | Where-Object { $_.Trim() }
    $tail = @($lines | Select-Object -Last 30)
    foreach ($l in $tail) {
        try {
            $o = $l | ConvertFrom-Json
            Write-Info ("{0}  {1,-22} {2,-10} {3}  {4}" -f $o.utc, $o.operation, $o.result, $o.version, $o.detail)
        } catch { Write-Warn ("unparseable history line: " + $l) }
    }
    Write-Info ("History file: {0} ({1} line(s) shown of {2})" -f $script:HistoryPath, $tail.Count, @($lines).Count)
}

function Open-WorkspaceDir {
    $target = ''
    try { $target = Get-TargetVersion } catch { }
    $paths = @($script:Workspace)
    if ($target) { $candDir = Join-Path $script:Workspace $target; if (Test-Path -LiteralPath $candDir) { $paths = @($candDir, $script:Workspace) } }
    foreach ($p in $paths) {
        try { Start-Process explorer.exe -ArgumentList ('"{0}"' -f $p) | Out-Null } catch { Write-Warn ("Could not open: " + $p) }
    }
}

# ---------------------------------------------------------------------------
# STEP 69B.1 — protected server status infrastructure (client side).
#
# SECURITY BOUNDARIES ENFORCED HERE:
#   * Everything remote is READ-ONLY: `ls -l` listings and `get` downloads of
#     protected result files. Manage-Release NEVER uploads, renames, removes or
#     triggers anything remotely through the -SftpPath seam.
#   * The correlated request/response integration is DISABLED BY DEFAULT. No
#     remote connection is ever made unless a human explicitly enabled the gate
#     ({workspace}\server-integration.json) via -Action enable-server-integration.
#   * Legacy trigger compatibility is preserved: while the gate is disabled,
#     staging/rehearsal behaviour is exactly as before (SFTP success proves
#     TRANSFER only; server outcome must be confirmed out-of-band).
#   * A server result authorizes ONLY the exact release-candidate identity it
#     echoes (requestId + operation + application + version + all hashes).
#     Previous-release results, rehearsal results in a validation question and
#     vice versa can never establish success; legacy 12-character request IDs
#     are informational only and never establish automated success.
#   * Missing / malformed / oversized / uncorrelated results are never success.
#     A missing result alone does NOT prove a request was never received.
# ---------------------------------------------------------------------------

function ConvertTo-ManagedSftpLocalPath([string]$Path) {
    # Forward slashes are always accepted by the OpenSSH sftp client; backslashes
    # inside quoted batch lines are not reliable across client versions.
    return ($Path -replace '\\', '/')
}

function Invoke-ManagedSftpBatch {
    <# Runs one READ-ONLY sftp batch through the -SftpPath seam and returns
       [pscustomobject]@{ Exit; Output }. The batch file is ASCII and removed in
       finally. Only exit codes are logged (never content that could carry
       credentials). #>
    param(
        [Parameter(Mandatory = $true)][string[]]$Lines,
        [Parameter(Mandatory = $true)][string]$What
    )
    $batch = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-manage-sftp-' + [Guid]::NewGuid().ToString('N') + '.txt')
    try {
        $Lines | ForEach-Object { $_ } | Set-Content -LiteralPath $batch -Encoding ascii
        $out = & $script:SftpPath -b $batch ("{0}:" -f $ReleaseConfig.SftpAlias) 2>&1
        $code = $LASTEXITCODE
        Write-ReleaseLog -Tool 'Manage-Release' -Message ("sftp batch '{0}': exit {1}" -f $What, $code)
        return [pscustomobject]@{ Exit = $code; Output = @($out) }
    }
    finally { try { Remove-Item -LiteralPath $batch -Force } catch { } }
}

function Read-ManageJournal {
    <# Returns the staging journal object, $null when absent, or a Malformed
       sentinel. Fail closed: an unreadable journal is treated as UNRESOLVED,
       never silently ignored. #>
    if (-not (Test-Path -LiteralPath $script:JournalPath -PathType Leaf)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($script:JournalPath)
        $obj = $text | ConvertFrom-Json
        if ($null -eq $obj) { throw 'empty JSON' }
        return $obj
    }
    catch {
        return [pscustomobject]@{ Malformed = $true; Error = $_.Exception.Message }
    }
}

function Get-JournalCorrelationIdentity {
    <# Builds the EXACT requested identity carried by a journal-bound operation
       (for correlation of retrieved server results), or $null when the journal
       cannot supply a complete identity. The journal records local facts only;
       this identity is used solely to check that any retrieved result echoes it. #>
    param($Journal)
    if ($null -eq $Journal) { return $null }
    if ($Journal.Malformed) { return $null }
    if (-not (Test-ServerRequestId -RequestId ([string]$Journal.requestId))) { return $null }
    $id = $Journal.identity
    if ($null -eq $id) { return $null }
    $exe = [string]$id.exeSha256
    $man = [string]$id.manifestSha256
    $sig = [string]$id.signatureSha256
    $includeZip = [bool]$Journal.includeZip
    $zip = ''
    if ($includeZip) { $zip = [string]$id.zipSha256 }
    if (-not (Test-ServerSha256Hex $exe)) { return $null }
    if (-not (Test-ServerSha256Hex $man)) { return $null }
    if (-not (Test-ServerSha256Hex $sig)) { return $null }
    if ($includeZip -and -not (Test-ServerSha256Hex $zip)) { return $null }
    $app = [string]$Journal.application
    if (-not $app) { $app = $ReleaseConfig.AppName }
    return [ordered]@{
        requestId      = [string]$Journal.requestId
        operation      = [string]$Journal.operation
        application    = $app
        version        = [string]$Journal.version
        manifestSha256 = $man
        signatureSha256 = $sig
        exeSha256      = $exe
        zipSha256      = $zip
        includeZip     = $(if ($includeZip) { 'true' } else { 'false' })
    }
}

function Get-CorrelationRecords {
    <#
        STEP 69B.1.2 section 3: read-only enumeration of the durable
        per-request correlation records ({workspace}\correlation\<requestId>.json).
        Every child file is parsed fail-closed: a malformed record is reported as
        Malformed and can NEVER establish anything. Child names that do not match
        the strict '<32-hex-lowercase>.json' contract are reported as unexpected
        and are never processed. Records are never deleted by any tool here.
    #>
    $records = @()
    $unexpected = @()
    if (-not (Test-Path -LiteralPath $script:CorrelationDir -PathType Container)) {
        return [pscustomobject]@{ Records = $records; Unexpected = $unexpected; DirExists = $false }
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $script:CorrelationDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        if ($f.Name -cnotmatch '^[0-9a-f]{32}\.json$') { $unexpected += $f.Name; continue }
        try {
            $text = [System.IO.File]::ReadAllText($f.FullName)
            $obj = $text | ConvertFrom-Json
            if ($null -eq $obj) { throw 'empty JSON' }
            $rid = [string]$obj.requestId
            if (-not (Test-ServerRequestId -RequestId $rid)) { throw 'requestId property does not match the 32-hex contract' }
            if ($rid -cne $f.Name.Substring(0, 32)) { throw 'requestId property does not match the file name' }
            $records += [pscustomobject]@{ File = $f.FullName; RequestId = $rid; Record = $obj; Malformed = $false }
        }
        catch {
            $records += [pscustomobject]@{ File = $f.FullName; RequestId = ''; Record = $null; Malformed = $true; Error = $_.Exception.Message }
        }
    }
    return [pscustomobject]@{ Records = $records; Unexpected = $unexpected; DirExists = $true }
}

function Resolve-CorrelationIdentity {
    <#
        STEP 69B.1.2 section 3: resolve the correlation identity for ONE server
        operation ('validate' | 'rehearsal') from the durable correlation records,
        independently of the single-file journal. Fail-closed rules:
          * no record for this operation            -> Identity $null (source 'none');
          * the latest record(s) tie on updatedUtc -> AMBIGUOUS: Identity $null,
            nothing is established (source 'ambiguous');
          * the latest record lacks a complete, well-formed identity -> $null
            (source 'invalid');
          * exactly one latest record                -> its identity (source
            'durable-record'). Operations never cross-authorize: only records
            whose operation matches EXACTLY (case-sensitively) are considered.
        A resolved identity is used ONLY to check that retrieved server results
        echo it; it is never itself authoritative server success.
    #>
    param([Parameter(Mandatory = $true)][string]$Operation)
    $result = [pscustomobject]@{ Identity = $null; Source = 'none'; Detail = ''; Candidates = 0 }
    $enum = Get-CorrelationRecords
    if (-not $enum.DirExists) { return $result }
    if (@($enum.Unexpected).Count -gt 0) {
        $result.Detail = ('{0} unexpected child name(s) in {1} (ignored, never processed)' -f @($enum.Unexpected).Count, $script:CorrelationDir)
        Write-Warn $result.Detail
    }
    $malformed = @($enum.Records | Where-Object { $_.Malformed })
    if ($malformed.Count -gt 0) {
        Write-Warn ('{0} MALFORMED correlation record file(s) - ignored for correlation, never silently trusted: {1}' -f $malformed.Count, (($malformed | ForEach-Object { Split-Path -Leaf $_.File }) -join ', '))
    }
    $matching = @($enum.Records | Where-Object {
        (-not $_.Malformed) -and
        ([string]$_.Record.operation -ceq $Operation) -and
        (Test-ServerRequestId -RequestId ([string]$_.Record.requestId))
    })
    $result.Candidates = $matching.Count
    if ($matching.Count -eq 0) { return $result }
    # Latest record by updatedUtc ('yyyy-MM-ddTHH:mm:ssZ' stamps compare
    # lexicographically). Ties at the latest stamp are AMBIGUOUS - never resolved
    # by guessing.
    $maxUtc = ''
    foreach ($m in $matching) { $u = [string]$m.Record.updatedUtc; if ($u -gt $maxUtc) { $maxUtc = $u } }
    $latest = @($matching | Where-Object { [string]$_.Record.updatedUtc -ceq $maxUtc })
    if ($latest.Count -gt 1) {
        $result.Source = 'ambiguous'
        $result.Detail = ("{0} durable records for operation '{1}' share the latest updatedUtc ({2}); the identity is AMBIGUOUS - nothing is established" -f $latest.Count, $Operation, $maxUtc)
        return $result
    }
    $identity = Get-JournalCorrelationIdentity $latest[0].Record
    if ($null -eq $identity) {
        $result.Source = 'invalid'
        $result.Detail = ('the latest durable record for operation ''{0}'' does not carry a complete, well-formed identity; nothing is established' -f $Operation)
        return $result
    }
    $result.Identity = $identity
    $result.Source = 'durable-record'
    $result.Detail = ("requestId={0} version={1} updated={2}" -f $identity.requestId, $identity.version, $maxUtc)
    return $result
}

function Show-CorrelationLookup {
    <#
        STEP 69B.1.2 section 3: explicit correlation-record lookup (menu 22 /
        -Action correlation-lookup, optionally with -RequestId <32-hex>). Read-only:
        nothing is written, moved or deleted. A requested record that does not
        exist is reported NOT FOUND and exits 1 (absence is never success); an
        invalid or foreign request ID fails closed the same way.
    #>
    Write-Heading 'Correlation record lookup (read-only)'
    $explicit = -not [string]::IsNullOrWhiteSpace($RequestId)
    if ($explicit -and -not (Test-ServerRequestId -RequestId $RequestId.Trim())) {
        Write-Bad ("-RequestId '{0}' is not a valid 32-hex lowercase request ID - refusing to guess a record." -f $RequestId)
        Write-History 'correlation-lookup' 'Failed' 'invalid request ID supplied'
        return 1
    }
    $enum = Get-CorrelationRecords
    if (-not $enum.DirExists) {
        Write-Row 'NOT FOUND' 'correlation records' 'no durable correlation records exist yet (Stage-Release.ps1 writes them at INTENT)'
        if ($explicit) {
            Write-Warn ("No correlation record exists for requestId {0} - absence is never success." -f $RequestId.Trim())
            Write-History 'correlation-lookup' 'Failed' ("no record for requestId {0}" -f $RequestId.Trim())
            return 1
        }
        Write-History 'correlation-lookup' 'None' 'no correlation records directory'
        return 0
    }
    if (@($enum.Unexpected).Count -gt 0) {
        Write-Warn ('{0} unexpected child name(s) in the correlation directory (ignored, never processed): {1}' -f @($enum.Unexpected).Count, (($enum.Unexpected | Select-Object -First 10) -join ', '))
    }
    $malformed = @($enum.Records | Where-Object { $_.Malformed })
    if ($malformed.Count -gt 0) {
        Write-Bad ('{0} MALFORMED correlation record file(s) - treated as untrusted, never as evidence: {1}' -f $malformed.Count, (($malformed | ForEach-Object { Split-Path -Leaf $_.File }) -join ', '))
        foreach ($m in $malformed) { Write-Info ("  malformed: {0} ({1})" -f (Split-Path -Leaf $m.File), $m.Error) }
    }
    if ($explicit) {
        $id = $RequestId.Trim()
        $hit = @($enum.Records | Where-Object { -not $_.Malformed -and $_.RequestId -ceq $id })
        if ($hit.Count -eq 0) {
            Write-Row 'NOT FOUND' ("requestId {0}" -f $id) 'no durable correlation record exists for this request ID - absence is never success'
            Write-History 'correlation-lookup' 'Failed' ("no record for requestId {0}" -f $id)
            return 1
        }
        if ($hit.Count -gt 1) {
            Write-Bad ("{0} records claim requestId {1} - ambiguous; nothing is established." -f $hit.Count, $id)
            Write-History 'correlation-lookup' 'Failed' ("ambiguous duplicate records for requestId {0}" -f $id)
            return 1
        }
        $rec = $hit[0].Record
        Write-Ok ("Correlation record {0}.json" -f $id)
        Write-Info ("  operation    : {0}" -f [string]$rec.operation)
        Write-Info ("  application  : {0}" -f [string]$rec.application)
        Write-Info ("  version      : {0}" -f [string]$rec.version)
        Write-Info ("  state        : {0} (LOCAL FACT ONLY - never authoritative server success)" -f [string]$rec.state)
        Write-Info ("  includeZip   : {0}" -f [string]$rec.includeZip)
        Write-Info ("  updatedUtc   : {0}" -f [string]$rec.updatedUtc)
        Write-Info ("  exeSha256    : {0}" -f [string]$rec.identity.exeSha256)
        Write-Info ("  manifestSha256: {0}" -f [string]$rec.identity.manifestSha256)
        Write-Info ("  signatureSha256: {0}" -f [string]$rec.identity.signatureSha256)
        Write-Info ("  zipSha256    : {0}" -f $(if ($null -eq $rec.identity.zipSha256) { '(none)' } else { [string]$rec.identity.zipSha256 }))
        Write-History 'correlation-lookup' 'Verified' ("record found for requestId {0} (local fact; not server success)" -f $id)
        return 0
    }
    # Listing mode: every well-formed durable record, oldest first.
    $valid = @($enum.Records | Where-Object { -not $_.Malformed } | Sort-Object { [string]$_.Record.updatedUtc })
    Write-Row $(if ($valid.Count -eq 0) { 'NOT FOUND' } else { 'PASS' }) 'correlation records' ("{0} well-formed record(s); {1} malformed" -f $valid.Count, $malformed.Count)
    foreach ($v in $valid) {
        $r = $v.Record
        Write-Info ("  {0}  operation={1,-9} version={2,-8} state={3,-14} updated={4}" -f $v.RequestId, [string]$r.operation, [string]$r.version, [string]$r.state, [string]$r.updatedUtc)
    }
    Write-Info 'Records are LOCAL FACTS only; use the server status actions (17/18) for independently confirmed outcomes.'
    Write-History 'correlation-lookup' 'None' ("listed {0} record(s) (read-only)" -f $valid.Count)
    return 0
}

function Get-LegacyRequestRecords([string]$Kind) {
    <# Read-only scan of LEGACY validation-request records of one kind. Legacy
       records carry 12-character truncated IDs and no signature identity: they
       are INFORMATIONAL ONLY and can never establish automated success. #>
    $records = @()
    if (-not (Test-Path -LiteralPath $script:ValidationRequestsDir)) { return ,$records }
    foreach ($f in @(Get-ChildItem -LiteralPath $script:ValidationRequestsDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $r = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($null -ne $r -and [string]$r.kind -eq $Kind -and [string]$r.status -eq 'PENDING') {
                $records += [pscustomobject]@{
                    File        = $f.FullName
                    RequestId   = [string]$r.requestId
                    Version     = [string]$r.version
                    RequestedUtc = [string]$r.requestedUtc
                }
            }
        }
        catch { }
    }
    return ,$records
}

function Get-ProtectedResultSnapshot {
    <#
        READ-ONLY retrieval of the protected result store ($ReleaseConfig.RemoteResultsDir,
        SFTP-visible /results/disk-analyzer/):
          1. one `ls -l` of the directory, parsed by the SHARED fail-closed
             listing parser (unknown/traversal/foreign output => NOT available);
          2. bounded `get` of every child named exactly result-<32-hex>.json,
             size-checked against $ReleaseConfig.MaxResultBytes BEFORE parsing.
        Returns [pscustomobject]@{ Available; ListNote; Unexpected; Results } where
        Results items are @{ Name; SizeBytes; ShapeErrors; Obj }. Children with
        unexpected names are reported in Unexpected and NEVER processed.
    #>
    param([string]$RemoteDir)
    $snap = [pscustomobject]@{
        Available  = $false
        ListNote   = ''
        Unexpected = @()
        Results    = @()
    }
    try {
        $res = Invoke-ManagedSftpBatch -Lines @('ls -l "{0}"' -f $RemoteDir.TrimEnd('/')) -What ('listing ' + $RemoteDir)
    }
    catch {
        $snap.ListNote = ('remote listing could not be attempted: ' + $_.Exception.Message)
        return $snap
    }
    if ($res.Exit -ne 0) {
        $snap.ListNote = ("remote listing failed (exit {0}); the result store state is UNKNOWN - this does NOT prove any request was never received" -f $res.Exit)
        return $snap
    }
    $children = Convert-RemoteListingToChildNames -Lines $res.Output -ExpectedDir $RemoteDir
    if ($null -eq $children) {
        $snap.ListNote = 'remote listing output could not be established (untrusted, foreign or ambiguous lines); state is UNKNOWN'
        return $snap
    }
    $snap.Available = $true
    $snap.Unexpected = @($children | Where-Object { $_ -cnotmatch '^result-[0-9a-f]{32}\.json$' })
    foreach ($name in @($children)) {
        if ($name -cnotmatch '^result-[0-9a-f]{32}\.json$') { continue }
        $local = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-result-' + [Guid]::NewGuid().ToString('N') + '.json')
        try {
            $res = Invoke-ManagedSftpBatch -Lines @('get "{0}{1}" "{2}"' -f $RemoteDir, $name, (ConvertTo-ManagedSftpLocalPath $local)) -What ('download ' + $name)
            if ($res.Exit -ne 0 -or -not (Test-Path -LiteralPath $local -PathType Leaf)) {
                $snap.Results += [pscustomobject]@{ Name = $name; SizeBytes = -1; ShapeErrors = @('download failed or produced no file'); Obj = $null }
                continue
            }
            $sizeBytes = (Get-Item -LiteralPath $local).Length
            $shapeErrors = @()
            $obj = $null
            if ($sizeBytes -gt $ReleaseConfig.MaxResultBytes) {
                $shapeErrors += ("result exceeds the configured maximum size ({0} bytes)" -f $ReleaseConfig.MaxResultBytes)
            }
            else {
                $text = [System.IO.File]::ReadAllText($local)
                $shapeErrors = @(Get-ServerResultContractErrors -JsonText $text)
                if ($shapeErrors.Count -eq 0) { $obj = $text | ConvertFrom-Json }
            }
            $snap.Results += [pscustomobject]@{ Name = $name; SizeBytes = $sizeBytes; ShapeErrors = @($shapeErrors); Obj = $obj }
        }
        finally { try { Remove-Item -LiteralPath $local -Force } catch { } }
    }
    return $snap
}

function Get-ExternalStageEvidence {
    <#
        STEP 69B.2 section 10, HARDENED by STEP 69B.2.1 section 7: authoritative
        external-evidence decision for the guided workflow's external-confirmation
        stages ('server-validation' / 'rehearsal-request' / 'rehearsal-confirm').
        Fail-closed by design:
          * the server integration gate is DISABLED (the default) -> never
            established; NO remote connection is made and the legacy
            out-of-band confirmation behaviour is preserved;
          * the gate is ENABLED -> the protected result store is retrieved
            read-only and a stage may advance ONLY when the store contains a
            result that satisfies EVERY one of the following:
              - contract shape valid (schemaVersion must equal the CURRENT
                contract version, so historical request-only PASS records
                created under the incomplete Step 69B.2 contract are rejected
                by shape alone);
              - operation matches exactly (operations never cross-authorize);
              - full identity correlation against the locally resolved request
                identity (durable correlation records preferred, active journal
                as the compatibility fallback);
              - the identity's version is the CURRENT pending/target version;
              - the identity's hashes are the CURRENT candidate's hashes
                (manifest/signature/EXE/ZIP, case-normalized);
              - the identity's ZIP-inclusion policy is the CURRENT policy;
              - for rehearsal: the result's baselineVersion is exactly the
                current authenticated baseline (empty for first-install);
              - the result carries EVERY mandatory check name for the
                operation, each recorded PASS (a structurally valid request
                alone can never accumulate the earned set);
              - terminal state PASS.
        Absence, PENDING, RUNNING, UNKNOWN, FAIL, malformed, uncorrelated,
        wrong-version, wrong-hash, wrong-policy, incomplete-check-set or
        baseline-mismatched results NEVER establish a stage advance.
        Returns [pscustomobject]@{ Established; GateEnabled; IdentityResolved; Reason; ResultName }.
        This function performs read-only retrieval only and never mutates anything.
    #>
    param([Parameter(Mandatory = $true)][string]$Operation)
    $out = [pscustomobject]@{ Established = $false; GateEnabled = $false; IdentityResolved = $false; Reason = ''; ResultName = '' }
    $gate = Get-ServerIntegrationState -WorkspaceOverride $script:Workspace
    $out.GateEnabled = [bool]$gate.Enabled
    if (-not $gate.Enabled) {
        $out.Reason = 'server integration gate is DISABLED (the default) - the external outcome remains PENDING and legacy out-of-band confirmation applies'
        return $out
    }
    # STEP 69B.2.1: the CURRENT authoritative local state the evidence must
    # correlate against. Anything that cannot be established fails closed.
    $expectedVersion = Get-EffectivePendingVersion
    if (-not $expectedVersion) {
        $out.Reason = 'the current pending/target version could not be established; external evidence cannot be correlated (fail closed)'
        return $out
    }
    $currentZipPolicy = if ($IncludeZip) { 'true' } else { 'false' }
    $cand = Get-CandidateInfo -TargetVersion $expectedVersion
    if (-not $cand.Exists) {
        $out.Reason = ("the current candidate workspace for version {0} does not exist; evidence cannot be correlated against current candidate hashes (fail closed)" -f $expectedVersion)
        return $out
    }
    $candExe = ([string]$cand.ExeSha).ToLowerInvariant()
    $candManifest = ([string]$cand.ManifestSha).ToLowerInvariant()
    $candSignature = ([string]$cand.SignatureSha).ToLowerInvariant()
    $candZip = ([string]$cand.ZipSha).ToLowerInvariant()
    if (-not (Test-ServerSha256Hex $candExe) -or -not (Test-ServerSha256Hex $candManifest) -or -not (Test-ServerSha256Hex $candSignature)) {
        $out.Reason = ("the current candidate hashes for version {0} could not be established (EXE/manifest/signature); evidence cannot be correlated (fail closed)" -f $expectedVersion)
        return $out
    }
    if ($currentZipPolicy -eq 'true' -and -not (Test-ServerSha256Hex $candZip)) {
        $out.Reason = 'the current ZIP inclusion policy requires a portable ZIP but the current candidate ZIP hash could not be established (fail closed)'
        return $out
    }
    # Rehearsal evidence additionally correlates against the authenticated
    # baseline identity version (empty for first-install semantics).
    $currentBaseline = ''
    if ($Operation -ceq 'rehearsal') {
        try {
            $pendState = Read-PendingReleaseState -StatePath $script:PendingStatePath
            $currentBaseline = ([string]$pendState.baselineProductionVersion)
        } catch { $currentBaseline = '' }
    }
    # Local identity resolution: durable per-request correlation records first
    # (they survive independently of the single-file journal), active journal as
    # the compatibility fallback - the same resolution order as the status actions.
    $identity = $null
    $resolved = Resolve-CorrelationIdentity -Operation $Operation
    if ($null -ne $resolved.Identity) { $identity = $resolved.Identity; $out.IdentityResolved = $true }
    else {
        $journal = Read-ManageJournal
        if ($null -ne $journal -and -not $journal.Malformed -and [string]$journal.operation -eq $Operation) {
            $identity = Get-JournalCorrelationIdentity $journal
            if ($null -ne $identity) { $out.IdentityResolved = $true }
        }
    }
    $snap = Get-ProtectedResultSnapshot -RemoteDir $ReleaseConfig.RemoteResultsDir
    if (-not $snap.Available) {
        $out.Reason = ('protected result store could not be established read-only: ' + $snap.ListNote + ' (absence is never success)')
        return $out
    }
    foreach ($r in @($snap.Results)) {
        if ($null -eq $r.Obj -or @($r.ShapeErrors).Count -gt 0) { continue }   # malformed: never trusted
        $opProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'operation'
        $rop = if ($null -ne $opProp) { [string]$opProp.Value } else { '' }
        if ($rop -cne $Operation) { continue }                                   # operations never cross-authorize
        if ($null -eq $identity) { continue }                                      # no local identity: nothing can correlate
        $corr = @(Get-ServerResultCorrelationFailures -ResultObj $r.Obj -RequestedIdentity $identity)
        if ($corr.Count -gt 0) { continue }                                         # mismatched identity: never authorizes
        # STEP 69B.2.1 section 7: exact correlation against the CURRENT local
        # state - pending version, candidate hashes, ZIP policy, baseline and
        # the complete mandatory check set. Any gap fails closed.
        if ([string]$identity['version'] -cne $expectedVersion) { continue }          # a previous candidate can never authorize
        if (([string]$identity['exeSha256']).ToLowerInvariant() -cne $candExe) { continue }
        if (([string]$identity['manifestSha256']).ToLowerInvariant() -cne $candManifest) { continue }
        if (([string]$identity['signatureSha256']).ToLowerInvariant() -cne $candSignature) { continue }
        if ($currentZipPolicy -eq 'true') {
            if (([string]$identity['zipSha256']).ToLowerInvariant() -cne $candZip) { continue }
        } elseif (([string]$identity['zipSha256']) -cne '') { continue }
        if ([string]$identity['includeZip'] -cne $currentZipPolicy) { continue }      # ZIP inclusion policy must be the current one
        if ($Operation -ceq 'rehearsal') {
            $bvProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'baselineVersion'
            $bv = if ($null -ne $bvProp -and $null -ne $bvProp.Value) { [string]$bvProp.Value } else { '' }
            if ($bv -cne $currentBaseline) { continue }                                 # wrong authenticated baseline: never authorizes
        }
        $mcFailures = @(Get-ServerResultMandatoryCheckFailures -ResultObj $r.Obj -Operation $Operation -IncludeZip ([bool]$IncludeZip))
        if ($mcFailures.Count -gt 0) { continue }                                         # incomplete earned check set: never authorizes
        $stateProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'result'
        $state = if ($null -ne $stateProp) { [string]$stateProp.Value } else { 'UNKNOWN' }
        if ($state -ceq 'PASS') {
            $ridProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'requestId'
            $rid = if ($null -ne $ridProp) { [string]$ridProp.Value } else { '?' }
            $out.Established = $true
            $out.ResultName = $r.Name
            $out.Reason = ('correlated PASS result {0} (requestId={1}) authorizes this stage for the EXACT current identity, candidate hashes, ZIP policy, baseline and complete mandatory check set' -f $r.Name, $rid)
            return $out
        }
    }
    $out.Reason = 'no correlated PASS result exists in the protected result store for this operation; the stage remains PENDING (absence is never success)'
    return $out
}

function Invoke-ServerOperationStatus([string]$Operation) {
    <#
        validation-status / rehearsal-status. Read-only retrieval + bounded
        polling of the protected result store for ONE operation ('validate' or
        'rehearsal'). Legacy trigger compatibility: when the integration gate
        is disabled this reports the legacy out-of-band confirmation guidance
        and makes NO remote connection.
    #>
    if ($Operation -notin @('validate', 'rehearsal')) { throw "unknown server operation: $Operation" }
    $opLabel = if ($Operation -eq 'validate') { 'validation' } else { 'rehearsal (DEPLOY-DRYRUN)' }
    Write-Heading ("Server {0} status (protected result store: {1})" -f $opLabel, $ReleaseConfig.RemoteResultsDir)

    $gate = Get-ServerIntegrationState -WorkspaceOverride $script:Workspace
    Write-Info ("Server integration gate: {0} ({1})" -f $gate.State, $gate.Reason)
    if (-not $gate.Enabled) {
        Write-Warn 'Server integration is DISABLED (the default). No remote connection was made.'
        Write-Info 'Legacy behaviour is preserved: staging success proves TRANSFER only; the server-side outcome must be confirmed out-of-band.'
        Write-Info 'Enablement is an explicit human action (-Action enable-server-integration) AFTER the server infrastructure in server\linux\INSTALLATION-PLAN.md is installed.'
        Write-Info ("  Manual inspection: sftp {0} 'ls -l {1}'" -f $ReleaseConfig.SftpAlias, $ReleaseConfig.RemoteStagingDir)
        Write-History ("server-{0}-status" -f $Operation) 'Pending' 'integration disabled; no remote inspection performed'
        return 0
    }

    # Local evidence for correlation. STEP 69B.1.2 section 3: the PRIMARY source
    # is the durable per-request correlation records ({workspace}\correlation\),
    # which survive independently of the single-file journal - starting a rehearsal
    # replaces the active validate journal but can NEVER destroy the validation
    # identity, and vice versa. The active journal remains a COMPATIBILITY fallback
    # for workspaces created before correlation records existed. Legacy 12-char
    # request records are shown as informational context and can never establish
    # automated success. A local record is NEVER authoritative server success: only
    # a retrieved protected server result that echoes the exact identity can
    # establish an outcome (enforced below, unchanged).
    $identity = $null
    $resolved = Resolve-CorrelationIdentity -Operation $Operation
    if ($null -ne $resolved.Identity) {
        $identity = $resolved.Identity
        Write-Info ("Correlation identity resolved from DURABLE RECORDS ({0} candidate record(s) for operation '{1}'; latest: {2})" -f $resolved.Candidates, $Operation, $resolved.Detail)
    }
    elseif ($resolved.Source -eq 'ambiguous' -or $resolved.Source -eq 'invalid') {
        Write-Bad ("Correlation identity for operation '{0}' could NOT be established ({1}): {2}. Retrieved results will be treated as UNVERIFIED." -f $Operation, $resolved.Source, $resolved.Detail)
    }
    else {
        # Compatibility fallback: no durable record for this operation (workspace
        # predates 69B.1.2) - fall back to the active journal when it describes
        # THIS operation.
        $journal = Read-ManageJournal
        if ($null -ne $journal -and -not $journal.Malformed -and [string]$journal.operation -eq $Operation) {
            $identity = Get-JournalCorrelationIdentity $journal
            if ($null -ne $identity) { Write-Info 'Correlation identity resolved from the ACTIVE JOURNAL (compatibility fallback - no durable correlation record exists for this operation).' }
        }
    }
    $legacyKind = if ($Operation -eq 'validate') { 'server-validation' } else { 'rehearsal-request' }
    # NOTE: no @() wrapper - Get-LegacyRequestRecords uses the comma-output idiom
    # and already returns a proper array (empty or not).
    $legacyRecords = Get-LegacyRequestRecords $legacyKind
    if ($legacyRecords.Count -gt 0) {
        Write-Warn ("{0} LEGACY request record(s) exist (12-character IDs, no signature identity). They are informational only and NEVER establish automated success." -f $legacyRecords.Count)
        foreach ($lr in $legacyRecords) { Write-Info ("  legacy {0}  requestId={1}  version={2}  requested={3}" -f $legacyKind, $lr.RequestId, $lr.Version, $lr.RequestedUtc) }
    }
    if ($null -eq $identity) {
        Write-Warn 'No fully correlated local identity is available for this operation (no durable correlation record and no matching journal). Retrieved results will be treated as UNVERIFIED context - they can never establish automated success.'
    }

    $failCount = 0
    $sawCorrelatedTerminal = $false
    $deadline = if ($script:PollSeconds -gt 0) { (Get-Date).AddSeconds($script:PollTimeoutSeconds) } else { $null }
    $iteration = 0

    while ($true) {
        $iteration++
        Write-Heading ("Inspection pass {0} ({1})" -f $iteration, $(if ($deadline) { ("polling every {0}s until {1:o}" -f $script:PollSeconds, $deadline) } else { 'single-shot' }))
        $snap = Get-ProtectedResultSnapshot -RemoteDir $ReleaseConfig.RemoteResultsDir
        $passThisPass = $false
        $failThisPass = 0

        if (-not $snap.Available) {
            Write-Row 'UNKNOWN' 'protected result store' $snap.ListNote
            Write-Info 'A missing or unreachable result does NOT prove the request was never received. Nothing is inferred as success.'
        }
        else {
            if ($snap.Unexpected.Count -gt 0) {
                Write-Warn ("{0} unexpected child name(s) in the protected result store (ignored, never processed): {1}" -f $snap.Unexpected.Count, (($snap.Unexpected | Select-Object -First 10) -join ', '))
            }
            if ($snap.Results.Count -eq 0) {
                Write-Row 'PENDING' 'protected result store' 'the store is readable and contains no result-<32-hex>.json child; the request outcome is still PENDING (absence is never failure and never success)'
            }
            foreach ($r in @($snap.Results)) {
                $rid = ''
                if ($r.Obj -ne $null) {
                    $p = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'requestId'
                    if ($null -ne $p) { $rid = [string]$p.Value }
                }
                if ($r.Obj -eq $null -or @($r.ShapeErrors).Count -gt 0) {
                    Write-Bad ("MALFORMED/UNTRUSTED result {0}: {1}" -f $r.Name, (@($r.ShapeErrors) -join '; '))
                    $failThisPass++
                    continue
                }
                # Operation separation: a rehearsal result can never satisfy a
                # validation requirement and vice versa.
                $opProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'operation'
                $rop = if ($null -ne $opProp) { [string]$opProp.Value } else { '' }
                if ($rop -cne $Operation) {
                    Write-Warn ("result {0} is for operation '{1}' - ignored for this query (operations never cross-authorize)" -f $r.Name, $rop)
                    continue
                }
                if ($null -ne $identity) {
                    $corr = @(Get-ServerResultCorrelationFailures -ResultObj $r.Obj -RequestedIdentity $identity)
                    if ($corr.Count -gt 0) {
                        Write-Bad ("result {0} does NOT authorize the expected release-candidate identity: {1}" -f $r.Name, ($corr -join '; '))
                        $failThisPass++
                        continue
                    }
                }
                $stateProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'result'
                $state = if ($null -ne $stateProp) { [string]$stateProp.Value } else { 'UNKNOWN' }
                if ($state -eq 'PASS') {
                    if ($null -ne $identity) {
                        Write-Ok ("PASS: server {0} completed for the EXACT requested identity (requestId={1})." -f $opLabel, $rid)
                        $passThisPass = $true
                    }
                    else {
                        Write-Warn ("result {0} reports PASS but NO local identity is available to correlate - treated as UNVERIFIED; it can never establish automated success." -f $r.Name)
                    }
                }
                elseif ($state -eq 'FAIL') {
                    $ecProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'errorCode'
                    $msgProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'message'
                    Write-Bad ("FAIL: server {0} failed (requestId={1}; errorCode={2}; message={3})" -f $opLabel, $rid, $(if ($null -ne $ecProp) { [string]$ecProp.Value } else { '' }), $(if ($null -ne $msgProp) { [string]$msgProp.Value } else { '' }))
                    $failThisPass++
                }
                elseif ($state -eq 'UNKNOWN') {
                    Write-Row 'UNKNOWN' ("server result {0}" -f $r.Name) 'the server reported UNKNOWN for this request; UNKNOWN is never success - explicit human reconciliation may be required'
                    $sawCorrelatedTerminal = $true
                }
                else {
                    Write-Row 'PENDING' ("server result {0}" -f $r.Name) ("state {0} - in progress" -f $state)
                }
            }
        }

        $failCount += $failThisPass
        if ($passThisPass) { $sawCorrelatedTerminal = $true }
        Write-Info ("Pass {0}: {1} FAIL row(s) so far." -f $iteration, $failCount)

        if ($sawCorrelatedTerminal) { break }
        if ($null -eq $deadline) { break }                      # single-shot (default)
        if ((Get-Date) -ge $deadline) {
            Write-Warn ("Bounded polling timed out after {0}s; the last observed state is reported above. PENDING is never success." -f $script:PollTimeoutSeconds)
            break
        }
        Start-Sleep -Seconds $script:PollSeconds
    }

    Write-History ("server-{0}-status" -f $Operation) $(if ($failCount -gt 0) { 'Failed' } else { 'Pending' }) ("{0} pass(es), {1} FAIL row(s)" -f $iteration, $failCount)
    if ($failCount -eq 0) { Write-Warn 'No FAIL rows - but PENDING/UNKNOWN is never success; only a fully correlated PASS establishes the outcome.' }
    return $(if ($failCount -gt 0) { 1 } else { 0 })
}

function Get-ReconcileEvidence {
    <#
        STEP 69B.1.1 section 5: evidence-based reconciliation of an interrupted
        staging operation. Gathers AUTHORITATIVE evidence about the external
        outcome - but ONLY when the server integration gate is explicitly ENABLED
        and the journal carries a complete correlation identity:
          1. the protected result store is retrieved read-only; a result matching
             the journal's requestId + operation AND the journal's exact requested
             identity is authoritative evidence of the server-side outcome;
          2. the remotely staged finals named by the identity are download-back
             hashed (bounded) and compared against the identity's SHA-256 values;
          3. trigger presence is OBSERVED only - a trigger file proves the local
             transfer completed, never that the server processed the request.
        With the gate DISABLED (the default) or an incomplete identity, no
        authoritative evidence can exist: the outcome stays UNKNOWN and nothing is
        connected remotely. This function performs read-only retrieval only and
        never mutates anything - remotely or locally. Filenames and sizes alone
        NEVER establish success.
    #>
    param(
        $Journal,
        [object[]]$StagedChildren,          # parsed remote staging child names; $null = unknown
        [long]$MaxArtifactBytes = 268435456  # 256 MiB per-file download-back bound
    )
    $ev = [ordered]@{
        GateEnabled      = $false
        IdentityComplete = $false
        ResultState      = ''
        ResultNote       = ''
        FinalsNote       = ''
        FinalsVerified   = $false
        TriggerNote      = ''
        TriggerObserved  = $false
        Overall          = 'Unknown'
        OverallNote      = ''
        IntegrityFailed  = $false
    }
    $gate = Get-ServerIntegrationState -WorkspaceOverride $script:Workspace
    if (-not $gate.Enabled) {
        $ev.OverallNote = 'server integration is DISABLED (the default): no authoritative evidence can exist; the external outcome stays UNKNOWN and must be established out-of-band'
        return $ev
    }
    $ev.GateEnabled = $true
    $identity = Get-JournalCorrelationIdentity $Journal
    if ($null -eq $identity) {
        $ev.OverallNote = 'the journal cannot supply a complete correlation identity; the external outcome stays UNKNOWN'
        return $ev
    }
    $ev.IdentityComplete = $true
    $op = [string]$identity.operation
    $rid = [string]$identity.requestId
    $ver = [string]$identity.version

    # (1) protected result store: the ONLY authoritative source of a server outcome.
    $resultNotes = @()
    $authoritative = @()
    $snap = Get-ProtectedResultSnapshot -RemoteDir $ReleaseConfig.RemoteResultsDir
    if (-not $snap.Available) {
        $resultNotes += ('authoritative result store unavailable: ' + $snap.ListNote)
    }
    else {
        if (@($snap.Unexpected).Count -gt 0) {
            $resultNotes += ('{0} unexpected child name(s) in the result store (ignored, never processed)' -f @($snap.Unexpected).Count)
        }
        foreach ($r in @($snap.Results)) {
            if ($r.Obj -eq $null -or @($r.ShapeErrors).Count -gt 0) {
                $resultNotes += ('result {0} is malformed/untrusted (shape errors: {1})' -f $r.Name, (@($r.ShapeErrors) -join '; '))
                continue
            }
            $ridProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'requestId'
            $opProp = Get-ServerContractPropertyValue -Obj $r.Obj -Name 'operation'
            if ($null -eq $ridProp -or [string]$ridProp.Value -cne $rid) { continue }
            if ($null -eq $opProp -or [string]$opProp.Value -cne $op) { continue }
            $corr = @(Get-ServerResultCorrelationFailures -ResultObj $r.Obj -RequestedIdentity $identity)
            if ($corr.Count -eq 0) { $authoritative += $r }
            else { $resultNotes += ('result {0} carries requestId {1} but does NOT match the journal identity: {2}' -f $r.Name, $rid, ($corr -join '; ')) }
        }
        if ($authoritative.Count -eq 1) {
            $stProp = Get-ServerContractPropertyValue -Obj $authoritative[0].Obj -Name 'result'
            $ev.ResultState = $(if ($null -ne $stProp) { [string]$stProp.Value } else { 'UNKNOWN' })
            $resultNotes += ('authoritative result {0} matches the journal identity exactly; server state={1}' -f $authoritative[0].Name, $ev.ResultState)
        }
        elseif ($authoritative.Count -gt 1) {
            $ev.ResultState = ''
            $resultNotes += ('{0} authoritative results carry the SAME requestId and operation - ambiguous; the outcome stays UNKNOWN' -f $authoritative.Count)
        }
        else {
            $resultNotes += ('no authoritative result for requestId={0} exists in the store (absence is never failure and never success)' -f $rid)
        }
    }
    $ev.ResultNote = ($resultNotes -join ' | ')

    # (2) staged finals: bounded download-back hash comparison against the identity.
    if ($null -eq $StagedChildren) {
        $ev.FinalsNote = 'the remote staging listing could not be established; the staged finals cannot be hash-verified'
    }
    else {
        $exeName = '{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, $ver
        $zipName = '{0}-{1}-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName, $ver
        $expected = [ordered]@{ }
        $expected[$exeName] = [string]$identity.exeSha256
        $expected['latest.json'] = [string]$identity.manifestSha256
        $expected['latest.json.sig'] = [string]$identity.signatureSha256
        if ([string]$identity.includeZip -eq 'true') { $expected[$zipName] = [string]$identity.zipSha256 }
        $notes = @()
        $allVerified = $true
        foreach ($name in @($expected.Keys)) {
            $expSha = [string]$expected[$name]
            if (@($StagedChildren) -notcontains $name) {
                $notes += ('{0}: MISSING remotely' -f $name)
                $allVerified = $false
                continue
            }
            $local = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-recon-' + [Guid]::NewGuid().ToString('N'))
            try {
                $res = Invoke-ManagedSftpBatch -Lines @('get "{0}{1}" "{2}"' -f $ReleaseConfig.RemoteStagingDir, $name, (ConvertTo-ManagedSftpLocalPath $local)) -What ('reconcile download-back ' + $name)
                if ($res.Exit -ne 0 -or -not (Test-Path -LiteralPath $local -PathType Leaf)) {
                    $notes += ('{0}: download-back failed (exit {1})' -f $name, $res.Exit)
                    $allVerified = $false
                    continue
                }
                $size = (Get-Item -LiteralPath $local).Length
                if ($size -gt $MaxArtifactBytes) {
                    $notes += ('{0}: exceeds the {1}-byte download-back bound; not hashed' -f $name, $MaxArtifactBytes)
                    $allVerified = $false
                    continue
                }
                $sha = Get-Sha256Hex $local
                if ($sha -ceq $expSha) { $notes += ('{0}: SHA-256 matches the journal identity' -f $name) }
                else {
                    # STEP 69B.1.3 section 4: an EXPLICIT SHA-256 mismatch against
                    # the journal identity is a CONFIRMED integrity failure (exit 1),
                    # not an unresolved one. A missing file or a failed download-back
                    # stays UNRESOLVED (exit 3) - absence is never failure.
                    $notes += ('{0}: SHA-256 MISMATCH (remote {1} != identity {2})' -f $name, $sha, $expSha)
                    $allVerified = $false
                    $ev.IntegrityFailed = $true
                }
            }
            finally { try { Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue } catch { } }
        }
        $ev.FinalsVerified = [bool]$allVerified
        $ev.FinalsNote = ($notes -join ' | ')
    }

    # (3) trigger presence: OBSERVATION ONLY - never establishes submission or processing.
    $triggerName = if ($op -eq 'validate') { $ReleaseConfig.ValidateTriggerFile } else { $ReleaseConfig.RehearseTriggerFile }
    if ($null -eq $StagedChildren) {
        $ev.TriggerNote = 'unknown (the remote staging listing could not be established)'
    }
    elseif (@($StagedChildren) -contains $triggerName) {
        $ev.TriggerObserved = $true
        $ev.TriggerNote = ('{0} trigger observed remotely - proves the local transfer completed, NEVER that the server processed the request' -f $triggerName)
    }
    else {
        $ev.TriggerNote = ('no {0} trigger observed remotely' -f $triggerName)
    }
    if ($null -ne $StagedChildren) {
        $temps = @($StagedChildren | Where-Object { $_ -like '*.upload-*' })
        if ($temps.Count -gt 0) { $ev.TriggerNote += ('; {0} incomplete upload temp(s) observed (leftovers are never removed by reconciliation)' -f $temps.Count) }
    }

    # Overall determination: authoritative evidence ONLY.
    if ($ev.ResultState -ceq 'PASS' -and $ev.FinalsVerified) {
        $ev.Overall = $(if ($op -eq 'validate') { 'Validated' } else { 'Rehearsed' })
        $ev.OverallNote = 'authoritative correlated PASS result + all applicable staged finals hash-verified'
    }
    elseif ($ev.ResultState -ceq 'FAIL') {
        $ev.Overall = 'Failed'
        $ev.OverallNote = 'authoritative correlated FAIL result for the journal identity'
    }
    else {
        $ev.Overall = 'Unknown'
        $parts = @()
        if ($ev.ResultNote) { $parts += $ev.ResultNote }
        if ($ev.FinalsNote) { $parts += $ev.FinalsNote }
        $ev.OverallNote = $(if ($parts.Count -gt 0) { ($parts -join ' | ') } else { 'no authoritative evidence available' })
    }
    return $ev
}

function Get-ReconcileExitCode([object]$Ev) {
    <#
        STEP 69B.1.3 section 4: consistent reconciliation exit-code propagation.
        The exit code ALWAYS reflects the authoritative evidence outcome, never
        merely the local action taken:
          0 = applicable authoritative verification succeeded
              (Overall is Validated or Rehearsed);
          1 = authoritative failure (Overall 'Failed') or a CONFIRMED integrity
              failure (an explicit SHA-256 mismatch against the journal identity);
          3 = unresolved, unknown or pending external evidence.
        A successful local transfer alone NEVER yields 0, and a successful manual
        quarantine NEVER yields 0 unless authoritative evidence establishes it.
    #>
    if ($null -eq $Ev) { return 3 }
    if ([string]$Ev.Overall -ceq 'Failed' -or [bool]$Ev.IntegrityFailed) { return 1 }
    if ([string]$Ev.Overall -ceq 'Validated' -or [string]$Ev.Overall -ceq 'Rehearsed') { return 0 }
    return 3
}

function Describe-ReconcileExitCode([int]$Code) {
    <# Human-readable meaning of a reconciliation exit code (CLI callers). #>
    if ($Code -eq 0) { return '0 = applicable authoritative verification succeeded' }
    if ($Code -eq 1) { return '1 = authoritative failure or confirmed integrity failure' }
    if ($Code -eq 3) { return '3 = unresolved, unknown or pending external evidence' }
    return ('{0} = non-standard reconciliation exit code' -f $Code)
}

function Show-ReconcileEvidence([object]$Ev) {
    Write-Info ("Reconciliation evidence: integration gate={0}; journal identity complete={1}; overall={2}" -f $(if ($Ev.GateEnabled) { 'enabled' } else { 'disabled' }), $(if ($Ev.IdentityComplete) { 'yes' } else { 'no' }), $Ev.Overall)
    if ($Ev.ResultNote) { Write-Info ('  result store: ' + $Ev.ResultNote) }
    if ($Ev.FinalsNote) { Write-Info ('  staged finals: ' + $Ev.FinalsNote) }
    if ($Ev.TriggerNote) { Write-Info ('  trigger: ' + $Ev.TriggerNote) }
    if ($Ev.OverallNote) { Write-Info ('  overall: ' + $Ev.OverallNote) }
    if ($Ev.Overall -ne 'Unknown') {
        Write-Warn ("Authoritative evidence establishes the external outcome as {0}; the quarantine history record reflects that and is NEVER recorded as Verified." -f $Ev.Overall)
    }
}

function Invoke-ReconcileInterruptedStaging {
    <#
        Human reconciliation of an UNRESOLVED staging journal (workstation crash
        after a successful SFTP transfer, or an interrupted operation). Performs a
        READ-ONLY remote inspection of the staging directory, shows the local
        journal facts, and gathers EVIDENCE-BASED authoritative context when the
        server integration gate is enabled (protected result store + bounded
        download-back hash comparison). ONLY after explicit operator confirmation
        it QUARANTINES the journal (active file moved aside; malformed -> .corrupt)
        so the next staging run can proceed. It NEVER uploads, triggers, removes
        or restores anything remotely, and never infers publication from staging
        contents. A quarantined journal is NEVER recorded as 'Verified': the
        external outcome is recorded as Unknown unless authoritative correlated
        evidence establishes it (Validated/Rehearsed) or refutes it (Failed).
        STEP 69B.1.3 section 4: the process exit code PROPAGATES the authoritative
        evidence outcome - 0 = applicable authoritative verification succeeded,
        1 = authoritative failure or confirmed integrity failure, 3 = unresolved,
        unknown or pending external evidence. A successful local transfer alone
        can never yield 0, and a successful manual quarantine can never yield 0
        unless authoritative evidence establishes it.
    #>
    Write-Heading 'Reconcile interrupted staging operation (read-only inspection + evidence + explicit human confirmation)'
    # Concurrency guard (STEP 69B.1.1 section 5): refuse to move the journal while
    # a Stage-Release.ps1 run holds the staging journal mutex in this Windows
    # session. Best effort only: the durable journal remains the authoritative gate.
    $reconMutex = $null
    try {
        $reconMutex = [System.Threading.Mutex]::OpenExisting('Local\ABDA-Stage-Release-Journal')
        try {
            if (-not $reconMutex.WaitOne(0)) {
                Write-Bad 'A Stage-Release.ps1 staging operation is IN PROGRESS (the staging journal mutex is held); reconciliation is refused.'
                Write-History 'reconcile' 'Failed' 'refused: a concurrent staging operation is in progress'
                return 1
            }
            $null = $reconMutex.ReleaseMutex()
        }
        finally { $reconMutex.Dispose() }
    }
    catch { <# OpenExisting failed: no staging run holds the mutex in this session. #> }

    $journal = Read-ManageJournal
    if ($null -eq $journal) {
        Write-Ok 'No staging journal is present - nothing to reconcile.'
        Write-History 'reconcile' 'None' 'no journal; nothing to reconcile'
        return 0
    }
    if ($journal.Malformed) {
        Write-Bad ('The staging journal is MALFORMED and is treated as UNRESOLVED: ' + $journal.Error)
    }
    else {
        Write-Info ("Journal: state={0} requestId={1} operation={2} version={3} updatedUtc={4}" -f $journal.state, $journal.requestId, $journal.operation, $journal.version, $journal.updatedUtc)
        Write-Info 'The journal records LOCAL FACTS only - it never claims external success.'
        if ([string]$journal.state -eq 'COMPLETED') {
            # A COMPLETED journal proves the LOCAL transfer finished; it NEVER proves
            # the external outcome (the guided-workflow completion record may not have
            # been saved - STEP 69B.1.1 section 5). With the gate enabled, evidence is
            # gathered read-only; the journal itself is left byte-identical.
            $ev = Get-ReconcileEvidence -Journal $journal -StagedChildren $null
            Show-ReconcileEvidence $ev
            $histResult = [string]$ev.Overall
            if ($histResult -eq 'Unknown') { $histResult = 'Pending' }
            Write-History 'reconcile' $histResult ("journal COMPLETED (local transfer record only); evidence-based outcome: {0}" -f [string]$ev.Overall)
            Write-Ok 'Journal state is COMPLETED (the previous staging operation finished locally). Nothing to reconcile.'
            # STEP 69B.1.3 section 4: the exit code PROPAGATES the authoritative
            # evidence outcome. A COMPLETED journal is a LOCAL transfer record only
            # and this branch never download-back hash-verifies the staged finals,
            # so it can only ever exit 1 (authoritative failure / confirmed
            # integrity failure) or 3 (unresolved) - never 0. A successful local
            # transfer alone cannot establish successful server verification.
            $exitCode = Get-ReconcileExitCode $ev
            Write-Info ('Reconciliation exit code {0} ({1})' -f $exitCode, (Describe-ReconcileExitCode $exitCode))
            return $exitCode
        }
    }

    # READ-ONLY remote inspection (fail-closed shared parser). Observations are
    # INFORMATION ONLY: the presence of staged finals or a trigger file proves
    # nothing about validation/publication and is never treated as success.
    Write-Info ("Inspecting the remote staging directory {0} (read-only) ..." -f $ReleaseConfig.RemoteStagingDir)
    $remoteNote = ''
    $stagedChildren = $null
    try {
        $res = Invoke-ManagedSftpBatch -Lines @('ls -l "{0}"' -f $ReleaseConfig.RemoteStagingDir.TrimEnd('/')) -What 'reconcile: staging listing'
        if ($res.Exit -ne 0) {
            $remoteNote = ("listing failed (exit {0}); remote state is UNKNOWN" -f $res.Exit)
        }
        else {
            $children = Convert-RemoteListingToChildNames -Lines $res.Output -ExpectedDir $ReleaseConfig.RemoteStagingDir
            if ($null -eq $children) { $remoteNote = 'listing output could not be established; remote state is UNKNOWN' }
            else {
                $stagedChildren = @($children)
                $remoteNote = ("{0} child name(s): {1}" -f $stagedChildren.Count, ($stagedChildren -join ', '))
                Write-Warn 'Remote staging contents are INFORMATION ONLY - they never establish validation or publication success.'
            }
        }
    }
    catch { $remoteNote = ('remote inspection could not be attempted: ' + $_.Exception.Message) }
    Write-Info ("Remote staging observation: " + $remoteNote)

    # Evidence-based reconciliation (STEP 69B.1.1 section 5). Only AUTHORITATIVE
    # evidence (a correlated protected result, plus bounded download-back hash
    # verification of the staged finals) can upgrade the outcome beyond UNKNOWN;
    # filenames and sizes alone NEVER establish success.
    $ev = Get-ReconcileEvidence -Journal $journal -StagedChildren $stagedChildren
    Show-ReconcileEvidence $ev
    Write-Warn 'Reconciliation NEVER repeats an upload or trigger automatically, and never infers that a server operation succeeded.'
    Write-Warn 'After reconciliation, verify the external outcome independently (server validation pipeline, production HTTPS verification) before publishing.'

    if (-not [Environment]::UserInteractive) {
        throw 'Reconciliation requires an interactive operator session (non-interactive host detected). The journal was NOT changed.'
    }
    Write-Info 'Reconciliation QUARANTINES the unresolved journal (it is moved aside, never deleted) and clears the local gate so staging can proceed after independent verification.'
    Read-Required 'Type RECONCILE to quarantine the unresolved journal: ' 'RECONCILE'

    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss') + 'Z'
    # Quarantine naming keeps the .json extension (staging-operation.<kind>-<stamp>.json)
    # so quarantined files match the 'staging-operation.*.json' filter used by the
    # outstanding-operations report and by the regression suite.
    $jDir = Split-Path -Parent $script:JournalPath
    $jBase = [System.IO.Path]::GetFileNameWithoutExtension($script:JournalPath)
    $quarantineName = if ($journal.Malformed) { ("{0}.corrupt-{1}.json" -f $jBase, $stamp) } else { ("{0}.reconciled-{1}.json" -f $jBase, $stamp) }
    $quarantine = Join-Path $jDir $quarantineName
    Move-Item -LiteralPath $script:JournalPath -Destination $quarantine -Force
    Write-Ok ("Journal quarantined: " + (Split-Path -Leaf $quarantine))
    try {
        $dir = Split-Path -Parent $script:JournalHistory
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $record = [ordered]@{
            state        = 'RECONCILED'
            requestId    = [string]$journal.requestId
            operation    = [string]$journal.operation
            version      = [string]$journal.version
            evidence     = [string]$ev.Overall
            evidenceNote = [string]$ev.OverallNote
            utc          = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            note         = 'journal quarantined by explicit operator reconciliation; external outcome must be established independently'
        }
        $line = ($record | ConvertTo-Json -Depth 5 -Compress)
        [System.IO.File]::AppendAllText($script:JournalHistory, $line + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
    }
    catch { Write-Warn ('WARNING: could not append the reconciliation record to the operation history: ' + $_.Exception.Message) }
    # STEP 69B.1.1 section 5: the quarantine history result is the EVIDENCE-BASED
    # outcome (Unknown unless authoritative correlated evidence establishes it),
    # and is NEVER 'Verified' - a quarantined journal is not proof of success.
    Write-History 'reconcile' ([string]$ev.Overall) ("journal quarantined as {0}; remote observation: {1}" -f (Split-Path -Leaf $quarantine), $remoteNote)
    Write-Ok 'Reconciliation complete. No remote write operation was performed; the next staging run will record a fresh INTENT journal.'
    # STEP 69B.1.3 section 4: the exit code PROPAGATES the authoritative evidence
    # outcome. A successful manual quarantine does NOT establish successful server
    # validation: exit 0 only when authoritative correlated evidence establishes
    # Validated/Rehearsed; 1 on an authoritative failure or confirmed integrity
    # failure; 3 whenever the external evidence is unresolved/unknown/pending.
    $exitCode = Get-ReconcileExitCode $ev
    Write-Info ('Reconciliation exit code {0} ({1})' -f $exitCode, (Describe-ReconcileExitCode $exitCode))
    return $exitCode
}

function Show-OutstandingOperations {
    <# Read-only display of everything locally outstanding: the integration
       gate, the staging journal, quarantined journals, legacy PENDING request
       records, and (only when the gate is ENABLED) the protected result store. #>
    Write-Heading 'Outstanding operations (read-only)'
    $gate = Get-ServerIntegrationState -WorkspaceOverride $script:Workspace
    Write-Row $gate.State 'server integration gate' $gate.Reason
    Write-Info ("Gate file: " + (Get-ServerIntegrationGatePath -WorkspaceOverride $script:Workspace))

    $journal = Read-ManageJournal
    if ($null -eq $journal) { Write-Row 'PASS' 'staging journal' 'none present - no unresolved operation' }
    elseif ($journal.Malformed) { Write-Row 'FAIL' 'staging journal' ('MALFORMED (treated as unresolved): ' + $journal.Error) }
    elseif ([string]$journal.state -eq 'COMPLETED') {
        Write-Row 'PASS' 'staging journal' ("COMPLETED (requestId={0}, operation={1}, version={2}, updated={3})" -f $journal.requestId, $journal.operation, $journal.version, $journal.updatedUtc)
    }
    else {
        Write-Row 'PENDING' 'staging journal' ("UNRESOLVED state={0} (requestId={1}, operation={2}, version={3}, updated={4}) - reconcile with -Action reconcile before staging again" -f $journal.state, $journal.requestId, $journal.operation, $journal.version, $journal.updatedUtc)
    }
    $quarantined = @(Get-ChildItem -LiteralPath $script:Workspace -Filter 'staging-operation.*.json' -File -ErrorAction SilentlyContinue)
    Write-Row $(if ($quarantined.Count -eq 0) { 'PASS' } else { 'WARNING' }) 'quarantined journals' ("{0} file(s)" -f $quarantined.Count)
    foreach ($q in $quarantined) { Write-Info ("  " + $q.Name) }

    foreach ($kind in @('server-validation', 'rehearsal-request')) {
        # NOTE: no @() wrapper - see Get-LegacyRequestRecords (comma-output idiom).
        $legacy = Get-LegacyRequestRecords $kind
        Write-Row $(if ($legacy.Count -eq 0) { 'PASS' } else { 'PENDING' }) ("legacy request records ({0})" -f $kind) ("{0} PENDING (informational only; never establish automated success)" -f $legacy.Count)
    }

    if ($gate.Enabled) {
        Write-Info ("Protected result store ({0}):" -f $ReleaseConfig.RemoteResultsDir)
        $snap = Get-ProtectedResultSnapshot -RemoteDir $ReleaseConfig.RemoteResultsDir
        if (-not $snap.Available) { Write-Row 'UNKNOWN' 'protected result store' $snap.ListNote }
        else {
            Write-Row 'PASS' 'protected result store' ("readable; {0} result file(s), {1} unexpected child name(s)" -f @($snap.Results).Count, @($snap.Unexpected).Count)
        }
    }
    else {
        Write-Row 'NOT APPLICABLE' 'protected result store' 'server integration is disabled - no remote inspection performed (default state)'
    }
    Write-History 'operations' 'Pending' 'read-only outstanding-operations report'
    return 0
}

function Invoke-SetServerIntegrationGate {
    <# HUMAN ACTION: enables or disables the correlated server integration gate.
       Default state is DISABLED; nothing connects remotely until an operator
       explicitly enables it here (after the server infrastructure described in
       server\linux\INSTALLATION-PLAN.md is installed). Enabling never changes
       application functionality and never touches the server directly - the
       gate only controls whether the Windows tools transmit correlated request
       files and retrieve protected results. #>
    Write-Heading 'Server integration enable-gate (HUMAN ACTION)'
    $gatePath = Get-ServerIntegrationGatePath -WorkspaceOverride $script:Workspace
    $gate = Get-ServerIntegrationState -WorkspaceOverride $script:Workspace
    Write-Info ("Current state: {0} ({1})" -f $gate.State, $gate.Reason)
    Write-Info 'Enable ONLY after the protected server status infrastructure (server\linux\INSTALLATION-PLAN.md) is installed and reviewed.'
    Write-Info 'While disabled, staging/rehearsal behaviour is exactly the legacy trigger flow (SFTP success proves TRANSFER only).'
    if (-not [Environment]::UserInteractive) {
        throw 'Changing the server integration gate requires an interactive operator session. The gate was NOT changed.'
    }
    $answer = Read-Host 'Type ENABLE to enable, DISABLE to disable, or anything else to abort'
    if ($answer -eq 'ENABLE') {
        $record = [ordered]@{
            schemaVersion = 1
            enabled       = $true
            enabledUtc    = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            note          = 'explicitly enabled by an interactive operator (Step 69B.1 protected server status infrastructure)'
        }
        New-Item -ItemType Directory -Path (Split-Path -Parent $gatePath) -Force | Out-Null
        Write-TextNoBom -Path $gatePath -Text ($record | ConvertTo-Json -Depth 4)
        Write-Ok 'Server integration ENABLED. The Windows tools may now transmit correlated request files and retrieve protected results.'
        Write-History 'server-integration' 'Verified' 'gate ENABLED by explicit operator action'
    }
    elseif ($answer -eq 'DISABLE') {
        if (Test-Path -LiteralPath $gatePath -PathType Leaf) { Remove-Item -LiteralPath $gatePath -Force }
        Write-Ok 'Server integration DISABLED (gate file removed). Legacy trigger behaviour restored.'
        Write-History 'server-integration' 'Verified' 'gate DISABLED by explicit operator action'
    }
    else {
        Write-Warn 'Aborted - the gate was NOT changed (fail closed).'
    }
    return 0
}

# ---------------------------------------------------------------------------
# Guided 20-stage workflow (§9) with safe resume.
# ---------------------------------------------------------------------------
function Test-StagingCrashWindow {
    <#
        STEP 69B.1.2 section 4: detect the exact interruption window in which
        Stage-Release.ps1 successfully finished a staging upload and recorded the
        journal COMPLETED, but Manage-Release.ps1 terminated BEFORE saving the
        guided workflow's 'stage' completion. The completed journal is compared
        against the CURRENT candidate, operation, version and ZIP preference:
          'confirmed'    - the journal positively describes a COMPLETED validate
                           transfer of the CURRENT candidate (every identity hash
                           matches; ZIP preference matches). The upload must NOT
                           repeat; the workflow resumes at the validation gate.
          'insufficient' - the journal describes a COMPLETED validate operation for
                           the CURRENT version but its identity or ZIP preference
                           CONTRADICTS current reality. Nothing may be inferred:
                           the workflow pauses for human reconciliation.
          'unrelated'    - the journal does not describe this candidate's validate
                           operation (different version, rehearsal operation,
                           malformed, or not COMPLETED); normal staging rules apply.
        A confirmed window prevents a DUPLICATE UPLOAD only - transfer completion is
        never server validation, and the workflow still pauses at the
        server-validation stage for independent server evidence (exit code 3).
    #>
    param($Journal, [string]$Target)
    if ($null -eq $Journal -or $Journal.Malformed) { return 'unrelated' }
    if ([string]$Journal.state -cne 'COMPLETED') { return 'unrelated' }
    if ([string]$Journal.operation -cne 'validate') { return 'unrelated' }
    if ([string]$Journal.version -cne $Target) { return 'unrelated' }
    $identity = Get-JournalCorrelationIdentity $Journal
    if ($null -eq $identity) { return 'insufficient' }
    $cand = Get-CandidateInfo $Target
    if (-not $cand -or -not $cand.Exists) { return 'insufficient' }
    $currentZip = if ($IncludeZip) { 'true' } else { 'false' }
    if ([string]$identity.includeZip -cne $currentZip) { return 'insufficient' }
    if ([string]$identity.exeSha256 -cne [string]$cand.ExeSha) { return 'insufficient' }
    if ([string]$identity.manifestSha256 -cne [string]$cand.ManifestSha) { return 'insufficient' }
    if ([string]$identity.signatureSha256 -cne [string]$cand.SignatureSha) { return 'insufficient' }
    if ($currentZip -eq 'true' -and [string]$identity.zipSha256 -cne [string]$cand.ZipSha) { return 'insufficient' }
    return 'confirmed'
}

function Get-WorkflowStages {
    return @(
        [pscustomobject]@{ Key = 'repo-version-validate';   Label = 'Repository + version validation';                Kind = 'auto' }
        [pscustomobject]@{ Key = 'production-baseline';      Label = 'Authenticated production baseline';                Kind = 'auto' }
        [pscustomobject]@{ Key = 'readiness';                 Label = 'Release readiness dashboard';                      Kind = 'auto' }
        [pscustomobject]@{ Key = 'build';                     Label = 'Build solution (Release, 0 warnings)';              Kind = 'auto' }
        [pscustomobject]@{ Key = 'app-tests';                 Label = 'Application test suite';                            Kind = 'auto' }
        [pscustomobject]@{ Key = 'automation-tests';          Label = 'Release automation test suite';                      Kind = 'auto' }
        [pscustomobject]@{ Key = 'manual-testing';            Label = 'Owner manual-testing confirmation';                  Kind = 'gate' }
        [pscustomobject]@{ Key = 'prepare-candidate';         Label = 'Prepare release candidate';                         Kind = 'gate' }
        [pscustomobject]@{ Key = 'verify-candidate';          Label = 'Verify candidate integrity';                         Kind = 'auto' }
        [pscustomobject]@{ Key = 'signing-authorize';         Label = 'Signing authorization (human)';                      Kind = 'gate' }
        [pscustomobject]@{ Key = 'sign';                      Label = 'Production signing (Sign-PreparedRelease)';           Kind = 'gate' }
        [pscustomobject]@{ Key = 'verify-signed';             Label = 'Verify signed candidate';                            Kind = 'auto' }
        [pscustomobject]@{ Key = 'staging-authorize';         Label = 'Staging authorization (human)';                       Kind = 'gate' }
        [pscustomobject]@{ Key = 'stage';                     Label = 'SFTP staging upload';                                 Kind = 'gate' }
        [pscustomobject]@{ Key = 'server-validation';         Label = 'Server validation confirmation';                      Kind = 'gate' }
        [pscustomobject]@{ Key = 'rehearsal-request';         Label = 'Deployment rehearsal request (DEPLOY-DRYRUN)';        Kind = 'gate' }
        [pscustomobject]@{ Key = 'rehearsal-confirm';         Label = 'Rehearsal outcome confirmation';                       Kind = 'gate' }
        [pscustomobject]@{ Key = 'approval-info';              Label = 'Deployment approval summary';                          Kind = 'auto' }
        [pscustomobject]@{ Key = 'published-verification';    Label = 'Post-publication HTTPS verification';                  Kind = 'gate' }
        [pscustomobject]@{ Key = 'github-release';            Label = 'GitHub release preparation (read-only)';               Kind = 'gate' }
    )
}

function Read-WorkflowState {
    if (Test-Path -LiteralPath $script:WorkflowPath) {
        try { return (Get-Content -LiteralPath $script:WorkflowPath -Raw | ConvertFrom-Json) }
        catch {
            # Corrupt workflow state must fail SAFE and be visible: quarantine the
            # unreadable file (forensics preserved) and start a fresh workflow.
            # Never silently treat corrupt state as valid completed stages.
            Write-Bad ('Workflow state file is corrupt or unreadable; starting a FRESH workflow. Nothing from the corrupt state is trusted.')
            try { Move-Item -LiteralPath $script:WorkflowPath -Destination ($script:WorkflowPath + '.corrupt') -Force } catch { }
        }
    }
    return $null
}

function Save-WorkflowState($State) {
    New-Item -ItemType Directory -Path $script:Workspace -Force | Out-Null
    $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:WorkflowPath -Encoding ASCII
}

function Invoke-GuidedWorkflow {
    $target = Get-TargetVersion
    $stages = Get-WorkflowStages
    $stageKeys = @($stages | ForEach-Object { $_.Key })
    $state = Read-WorkflowState
    $completed = @()
    $pendingPause = $false
    # Step 69A.2 §1: identity fields recorded in a PREVIOUS session must survive
    # this run's state rebuild. The flag is set only for a structurally valid resume
    # of the SAME target version; a fresh start or a version-mismatch restart never
    # trusts prior state.
    $trustedResume = $false
    if ($state -and $state.schemaVersion -eq 1) {
        # SAFE RESUME: never blindly trust prior records - revalidate identity.
        if ($state.pendingVersion -ne $target) {
            Write-Warn ("Saved workflow targets version {0} but the current pending version is {1}. Restarting the workflow." -f $state.pendingVersion, $target)
        } else {
            # Sanitize the recorded list: drop unknown stage keys and truncate to
            # the contiguous canonical-order prefix. A gap or an out-of-order list
            # means every stage at/after the gap must re-execute.
            $raw = @($state.completedStages | Where-Object { $stageKeys -contains $_ })
            $unknown = @($state.completedStages | Where-Object { $stageKeys -notcontains $_ })
            if ($unknown.Count -gt 0) { Write-Warn ("Workflow state listed unknown stage key(s), ignored: {0}" -f ($unknown -join ', ')) }
            $sanitized = @()
            foreach ($k in $stageKeys) { if ($raw -contains $k) { $sanitized += $k } else { break } }
            $dropped = @($raw | Where-Object { $sanitized -notcontains $_ })
            if ($dropped.Count -gt 0) { Write-Warn ("Workflow state gap detected; stages from '{0}' onward will re-execute." -f $dropped[0]) }
            $completed = $sanitized
            $trustedResume = $true
            Write-Info ("Resuming workflow. Completed stages: {0}" -f ($completed -join ', '))
            # STEP 69A.2 §1: external-confirmation stages are NEVER trusted from
            # recorded state, even when the completedStages array is contiguous and
            # well-formed. Server validation, rehearsal request and rehearsal
            # confirmation require independent server-side evidence that does not
            # exist on this workstation until Step 69B, so any claimed completion
            # is truncated at the first external stage and re-executed (pausing the
            # workflow for independent confirmation).
            $externalKeys = @('server-validation', 'rehearsal-request', 'rehearsal-confirm')
            $firstExternal = -1
            for ($i = 0; $i -lt $completed.Count; $i++) { if ($externalKeys -contains $completed[$i]) { $firstExternal = $i; break } }
            if ($firstExternal -ge 0) {
                Write-Warn ("Workflow state claimed completion of external-confirmation stage(s) starting at '{0}'. External outcomes are never trusted from local state - that stage re-executes and PAUSES the workflow for independent confirmation." -f $completed[$firstExternal])
                $completed = @($completed | Select-Object -First $firstExternal)
            }
            # DEPENDENCY-AWARE INVALIDATION: a recorded identity value that is
            # non-empty and no longer matches current reality invalidates that
            # dependency's stage AND every downstream stage - including previously
            # recorded human authorizations. Empty recorded values mean 'not
            # recorded yet' and never trigger invalidation.
            $driftStages = @()
            # STEP 69A.2 §1: EVIDENCE REQUIREMENT. A stage claimed completed in the
            # state file must carry its corresponding identity evidence; a missing
            # field invalidates that stage and every downstream stage (earliest-cut
            # truncation below). An editable completedStages array alone can never
            # establish signing, verification or staging success.
            $evidenceMap = [ordered]@{
                'production-baseline' = @('baselineVersion')
                'build'               = @('sourceCommit')
                'verify-candidate'     = @('exeSha256', 'manifestSha256')
                'sign'                 = @('signingReceiptSha256')
                'verify-signed'         = @('signatureSha256')
                'stage'                 = @('zipSha256')
            }
            foreach ($k in $completed) {
                if ($evidenceMap.Contains($k)) {
                    foreach ($f in $evidenceMap[$k]) {
                        if ([string]::IsNullOrWhiteSpace([string]$state.$f)) {
                            Write-Bad ("Completed stage '{0}' is claimed but its required identity evidence '{1}' is missing from workflow state - the stage and all downstream stages are invalidated." -f $k, $f)
                            $driftStages += $k
                        }
                    }
                }
            }
            $cand = $null
            $needCand = (-not [string]::IsNullOrWhiteSpace([string]$state.exeSha256)) -or
                        (-not [string]::IsNullOrWhiteSpace([string]$state.manifestSha256)) -or
                        (-not [string]::IsNullOrWhiteSpace([string]$state.signatureSha256)) -or
                        (-not [string]::IsNullOrWhiteSpace([string]$state.zipSha256))
            if ($needCand) { $cand = Get-CandidateInfo $target }
            if (-not [string]::IsNullOrWhiteSpace([string]$state.exeSha256)) {
                $cur = if ($cand -and $cand.Exists) { [string]$cand.ExeSha } else { '' }
                if ([string]$state.exeSha256 -ne $cur) { $driftStages += 'build'; Write-Bad 'Recorded EXE SHA-256 no longer matches the candidate on disk (changed or missing) - stages from build onward are invalidated.' }
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$state.manifestSha256)) {
                $cur = if ($cand -and $cand.Exists) { [string]$cand.ManifestSha } else { '' }
                if ([string]$state.manifestSha256 -ne $cur) { $driftStages += 'prepare-candidate'; Write-Bad 'Recorded manifest SHA-256 no longer matches the candidate on disk (changed or missing) - stages from prepare-candidate onward are invalidated.' }
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$state.signatureSha256)) {
                $cur = if ($cand -and $cand.Exists) { [string]$cand.SignatureSha } else { '' }
                if ([string]$state.signatureSha256 -ne $cur) { $driftStages += 'verify-signed'; Write-Bad 'Recorded signature SHA-256 no longer matches the candidate on disk (signature/receipt changed or missing) - stages from verify-signed onward are invalidated.' }
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$state.zipSha256)) {
                $cur = if ($cand -and $cand.Exists) { [string]$cand.ZipSha } else { '' }
                if ([string]$state.zipSha256 -ne $cur) { $driftStages += 'staging-authorize'; Write-Bad 'Recorded ZIP SHA-256 no longer matches the candidate on disk (ZIP changed or missing) - stages from staging-authorize onward are invalidated.' }
            }
            # STEP 69A.2 §1: the signing receipt is independent authorization
            # evidence. A recorded receipt identity that no longer matches the
            # receipt file on disk (changed, replaced or deleted) invalidates the
            # sign stage and everything downstream.
            if (-not [string]::IsNullOrWhiteSpace([string]$state.signingReceiptSha256)) {
                $cur = ''
                try {
                    $rcpt = Join-Path (Join-Path $script:Workspace $target) 'SIGNING-RECEIPT.txt'
                    if (Test-Path -LiteralPath $rcpt) { $cur = Get-Sha256Hex $rcpt }
                } catch { }
                if ([string]$state.signingReceiptSha256 -ne $cur) { $driftStages += 'sign'; Write-Bad 'Recorded signing-receipt identity no longer matches the receipt on disk (receipt changed or missing) - stages from sign onward are invalidated.' }
            }
            # STEP 69A.2 §1: the IncludeZip preference is part of the staging
            # decision. A recorded preference that differs from the current
            # invocation invalidates staging-authorize and everything downstream -
            # a staging authorization must never carry over to a different ZIP policy.
            if (-not [string]::IsNullOrWhiteSpace([string]$state.includeZip)) {
                $cur = if ($IncludeZip) { 'true' } else { 'false' }
                if ([string]$state.includeZip -ne $cur) { $driftStages += 'staging-authorize'; Write-Bad ("Recorded IncludeZip preference ('{0}') differs from the current invocation ('{1}') - stages from staging-authorize onward are invalidated." -f [string]$state.includeZip, $cur) }
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$state.sourceCommit)) {
                $cur = ''
                try { $cur = [string](Get-GitInfo).Commit } catch { $cur = '' }
                if ([string]$state.sourceCommit -ne $cur) { $driftStages += 'build'; Write-Bad 'Recorded source commit differs from the current HEAD (or HEAD is unavailable) - stages from build onward are invalidated.' }
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$state.baselineVersion)) {
                $cur = ''
                try {
                    $p = Get-AuthenticatedProductionManifest -ManifestUrl $(if ($ProductionManifestUrl) { $ProductionManifestUrl } else { $ReleaseConfig.ProductionManifestUrl }) -SignatureUrl $(if ($ProductionSignatureUrl) { $ProductionSignatureUrl } else { $ReleaseConfig.ProductionSignatureUrl }) -TrustKeyPath $script:TrustKeyPath
                    if ($p) { $cur = [string]$p.Version }
                } catch { $cur = '' }
                if ([string]$state.baselineVersion -ne $cur) { $driftStages += 'production-baseline'; Write-Bad 'Recorded production baseline differs from the currently authenticated baseline (or it could not be re-authenticated) - stages from production-baseline onward are invalidated.' }
            }
            if ($driftStages.Count -gt 0) {
                # Cut at the EARLIEST invalidated stage so every affected
                # downstream stage - including earlier authorizations - re-executes.
                $earliest = $driftStages[0]
                foreach ($d in $driftStages) { if ($stageKeys.IndexOf($d) -lt $stageKeys.IndexOf($earliest)) { $earliest = $d } }
                $idx = $stageKeys.IndexOf($earliest)
                $completed = @($completed | Where-Object { $stageKeys.IndexOf($_) -lt $idx })
                Write-Warn ("Workflow state invalidated from stage '{0}' onward. Resuming with completed stages: {1}" -f $earliest, $(if ($completed.Count -gt 0) { $completed -join ', ' } else { '(none)' }))
            }
        }
    }
    # STEP 69A.2 §1: the rebuilt state MUST preserve previously validated identity
    # fields across successive resumes. The old code rebuilt every identity field
    # empty, so the FIRST resume silently destroyed the drift-detection evidence
    # (all downstream invalidation checks saw empty values and could never fire).
    # Preservation is one-way per field: a recorded value is carried forward only
    # when it was non-empty; re-executing stages overwrite it with fresh reality.
    $newState = [ordered]@{ schemaVersion = 1; pendingVersion = $target; completedStages = @(); baselineVersion = ''; sourceCommit = ''; exeSha256 = ''; manifestSha256 = ''; signatureSha256 = ''; zipSha256 = ''; signingReceiptSha256 = ''; includeZip = ''; updatedUtc = '' }
    if ($trustedResume) {
        foreach ($f in @('baselineVersion', 'sourceCommit', 'exeSha256', 'manifestSha256', 'signatureSha256', 'zipSha256', 'signingReceiptSha256', 'includeZip')) {
            $v = [string]$state.$f
            if (-not [string]::IsNullOrWhiteSpace($v)) { $newState[$f] = $v }
        }
    }
    foreach ($s in $stages) {
        if ($completed -contains $s.Key) { Write-Info ("[done]   {0}" -f $s.Label); $newState.completedStages += $s.Key; continue }
        Write-Heading ("Stage: {0}  [{1}]" -f $s.Label, $s.Key)
        $ok = $false
        try {
            switch ($s.Key) {
                'repo-version-validate' { $ok = ((Invoke-ChildTool 'Update-Version.ps1' @('-ChangeType','None','-VerifyOnly','-ProjectRoot',$script:RepoRoot,'-PendingStatePath',$script:PendingStatePath)) -eq 0) }
                'production-baseline' {
                    try {
                        $p = Get-AuthenticatedProductionManifest -ManifestUrl $(if ($ProductionManifestUrl) { $ProductionManifestUrl } else { $ReleaseConfig.ProductionManifestUrl }) -SignatureUrl $(if ($ProductionSignatureUrl) { $ProductionSignatureUrl } else { $ReleaseConfig.ProductionSignatureUrl }) -TrustKeyPath $script:TrustKeyPath -ThrowOnUnauthenticated
                        $ok = $true; Write-Ok ("Authenticated production baseline: {0}" -f $p.Version)
                        $newState.baselineVersion = $p.Version
                    } catch { Write-Bad ('Production baseline could not be authenticated: ' + $_.Exception.Message); $ok = $false }
                }
                # Readiness FAIL rows BLOCK the workflow (unknown is never success).
                # PENDING/UNKNOWN rows for future stages (candidate not built yet,
                # server validation not yet possible) are diagnostic and must NOT
                # block earlier stages - only FAIL rows count.
                'readiness' { $ok = ((Show-Readiness) -eq 0) }
                'build' {
                    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                    try { & dotnet build (Join-Path $script:RepoRoot 'ABDiskAnalyzer.slnx') -c Release; $ok = ($LASTEXITCODE -eq 0) } finally { $ErrorActionPreference = $prevEap }
                    if ($ok) { try { $newState.sourceCommit = [string](Get-GitInfo).Commit } catch { } }
                }
                'app-tests' { $ok = ((Invoke-AppTests) -eq 0) }
                'automation-tests' { $ok = ((Invoke-AutomationTests) -eq 0) }
                'manual-testing' {
                    Write-Info 'Confirm that the owner has manually tested this build (non-elevated session recommended).'
                    Read-Required 'Type CONFIRM once manual testing is complete: ' 'CONFIRM'; $ok = $true
                }
                'prepare-candidate' { Read-Required 'Type PREPARE to build the candidate: ' 'PREPARE'; $ok = ((Invoke-Prepare) -eq 0) }
                'verify-candidate' {
                    $ok = ((Invoke-VerifyCandidate) -eq 0)
                    # FAIL-CLOSED: Get-ReleaseStatus.ps1 exits 0 when the candidate is
                    # merely PENDING (absent) because it is a diagnostic tool. A
                    # mandatory workflow stage must never pass on a missing candidate.
                    $cand = Get-CandidateInfo $target
                    if ($ok -and -not $cand.Exists) { Write-Bad 'No prepared candidate exists on disk - verification cannot pass with a missing candidate.'; $ok = $false }
                    if ($ok) { $newState.exeSha256 = [string]$cand.ExeSha; $newState.manifestSha256 = [string]$cand.ManifestSha }
                }
                'signing-authorize' { Read-Required 'Type AUTHORIZE-SIGN to proceed to signing: ' 'AUTHORIZE-SIGN'; $ok = $true }
                'sign' {
                    $ok = ((Invoke-SignAction) -eq 0)
                    # STEP 69A.2 §1: record the signing receipt's identity so a
                    # later resume can revalidate it against the file on disk.
                    if ($ok) {
                        try {
                            $rcpt = Join-Path (Join-Path $script:Workspace $target) 'SIGNING-RECEIPT.txt'
                            if (Test-Path -LiteralPath $rcpt) { $newState.signingReceiptSha256 = Get-Sha256Hex $rcpt }
                        } catch { }
                    }
                }
                'verify-signed' {
                    $ok = ((Invoke-VerifyCandidate) -eq 0)
                    # FAIL-CLOSED: a missing signature must never cause signed-candidate
                    # verification to be silently skipped (an unsigned candidate is
                    # reported PENDING with exit 0 by the diagnostic status tool).
                    $cand = Get-CandidateInfo $target
                    if ($ok -and [string]::IsNullOrWhiteSpace([string]$cand.SignatureSha)) { Write-Bad 'No signed candidate exists on disk - verification cannot pass with a missing signature.'; $ok = $false }
                    if ($ok) { try { $newState.signatureSha256 = [string]$cand.SignatureSha } catch { } }
                }
                'staging-authorize' { Read-Required 'Type AUTHORIZE-STAGE to proceed to staging: ' 'AUTHORIZE-STAGE'; $ok = $true }
                'stage' {
                    # STEP 69B.1.2 section 4: crash-window detection runs BEFORE
                    # offering or performing another staging upload. When the previous
                    # run's journal is COMPLETED for THIS candidate, the transfer fact
                    # is accepted without repeating the upload; the workflow still pauses
                    # at the server-validation stage because transfer completion is
                    # never server validation. Contradictory evidence pauses the
                    # workflow for human reconciliation instead of guessing.
                    $journal = Read-ManageJournal
                    $window = Test-StagingCrashWindow -Journal $journal -Target $target
                    if ($window -eq 'confirmed') {
                        Write-Warn ("Crash-window detection: the staging journal is COMPLETED for requestId={0} (operation=validate, version={1}) and its identity matches the CURRENT candidate exactly - the previous transfer already happened. The upload will NOT repeat." -f [string]$journal.requestId, $target)
                        if ((Get-ServerIntegrationState -WorkspaceOverride $script:Workspace).Enabled) {
                            Write-Info 'Server integration is ENABLED - gathering read-only evidence for context (observations never establish success):'
                            Show-ReconcileEvidence (Get-ReconcileEvidence -Journal $journal -StagedChildren $null)
                        }
                        Write-Info 'The workflow resumes at the server-validation gate, which still PENDINGs for independent server evidence (exit code 3).'
                        $ok = $true
                        try {
                            $newState.zipSha256 = $(if ($IncludeZip) { [string](Get-CandidateInfo $target).ZipSha } else { '' })
                            $newState.includeZip = if ($IncludeZip) { 'true' } else { 'false' }
                        } catch { }
                    }
                    elseif ($window -eq 'insufficient') {
                        Write-Bad 'Crash-window detection: the COMPLETED staging journal for this version CONTRADICTS the current candidate (identity or ZIP preference mismatch). The evidence is insufficient to establish the previous transfer - nothing is inferred and no upload repeats automatically.'
                        Write-Info 'Inspect the remote state read-only (-Action operations), then reconcile deliberately. If a re-transfer IS intended, run staging explicitly (menu 08 / -Action stage); the guided workflow will then detect the fresh COMPLETED journal and resume at the validation gate without uploading twice.'
                        $pendingPause = $true
                        $ok = $false
                    }
                    else {
                        $ok = ((Invoke-StageAction) -eq 0)
                    }
                    if ($ok) {
                        try {
                            if ($window -ne 'confirmed') {
                                $newState.zipSha256 = [string](Get-CandidateInfo $target).ZipSha
                            }
                            # STEP 69A.2 §1: the ZIP policy in effect is part of the
                            # staging decision; record it so a resume with a different
                            # -IncludeZip preference invalidates staging onward.
                            $newState.includeZip = if ($IncludeZip) { 'true' } else { 'false' }
                        } catch { }
                    }
                }
                # FAIL-CLOSED EXTERNAL-CONFIRMATION STAGES (Step 69A.1, extended by
                # Step 69B.2 section 10). A successful SFTP transfer proves TRANSFER
                # ONLY. STEP 69B.2: the Windows client-side status infrastructure now
                # EXISTS (protected result retrieval, correlation records, the
                # disabled-by-default integration gate), so these stages advance ONLY
                # when the gate is explicitly ENABLED and the protected result store
                # yields a fully correlated PASS for the exact requested identity
                # (Get-ExternalStageEvidence). With the gate disabled (the default)
                # - or when no correlated PASS exists - the stage records a
                # de-duplicated PENDING request and PAUSES the workflow (exit code 3).
                # They are never recorded as Verified/Completed without that positive
                # evidence, and an upload or trigger is never automatically repeated
                # because a result is pending. Resume re-enters the same unresolved
                # stage safely.
                'server-validation' {
                    Invoke-RequestValidation -Kind 'server-validation' | Out-Null
                    $ev = Get-ExternalStageEvidence -Operation 'validate'
                    if ($ev.Established) {
                        Write-Ok ('Authoritative server evidence: ' + $ev.Reason)
                        # No separate history line here: the generic stage-completion
                        # record ('stage server-validation') below is the single
                        # per-stage history entry, exactly like every other stage.
                        $ok = $true
                    }
                    else {
                        Write-Warn ('INTEGRATION LIMITATION: ' + $ev.Reason + '. Server validation outcome is PENDING - nothing is fabricated and the workflow PAUSES here (exit code 3).')
                        $ok = $false; $pendingPause = $true
                    }
                }
                'rehearsal-request' {
                    Invoke-RequestValidation -Kind 'rehearsal-request' | Out-Null
                    $ev = Get-ExternalStageEvidence -Operation 'rehearsal'
                    if ($ev.Established) {
                        Write-Ok ('Authoritative server evidence: ' + $ev.Reason + ' - the DEPLOY-DRYRUN rehearsal request is satisfied.')
                        # Single per-stage history entry: the generic completion record below.
                        $ok = $true
                    }
                    else {
                        Write-Warn ('INTEGRATION LIMITATION: ' + $ev.Reason + '. The DEPLOY-DRYRUN rehearsal outcome requires independent server confirmation. The trigger upload itself remains a human-invoked standalone action (menu 10); the guided workflow PAUSES here (exit code 3) and never repeats an upload automatically.')
                        $ok = $false; $pendingPause = $true
                    }
                }
                'rehearsal-confirm' {
                    $ev = Get-ExternalStageEvidence -Operation 'rehearsal'
                    if ($ev.Established) {
                        Write-Ok ('Authoritative server evidence: ' + $ev.Reason + ' - the rehearsal outcome is confirmed.')
                        # Single per-stage history entry: the generic completion record below.
                        $ok = $true
                    }
                    else {
                        Write-Warn ('INTEGRATION LIMITATION: ' + $ev.Reason + '. Rehearsal outcome is PENDING until independently confirmed on the server. Never assume success; the workflow PAUSES here (exit code 3).')
                        $ok = $false; $pendingPause = $true
                    }
                }
                'approval-info' { $ok = ((Show-ApprovalSummary) -eq 0) }
                'published-verification' {
                    Write-Info 'Run this AFTER production publication has been performed by explicit human approval.'
                    Read-Required 'Type PUBLISHED only if publication is complete: ' 'PUBLISHED'
                    try { $ok = ((Invoke-VerifyPublished) -eq 0) } catch { Write-Bad 'Production verification did not complete cleanly.'; $ok = $false }
                }
                'github-release' { Show-GitHubInfo; $ok = $true }
                default { Write-Bad ('Unknown stage: ' + $s.Key); $ok = $false }
            }
        } catch {
            Write-Bad ('Stage failed: ' + $_.Exception.Message)
            $ok = $false
        }
        if (-not $ok) {
            $newState.completedStages = @($newState.completedStages)
            $newState.updatedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
            Save-WorkflowState $newState
            if ($pendingPause) {
                # PENDING external confirmation is NOT success: the workflow pauses,
                # the stage stays OUT of completedStages, and the exit code is 3
                # (halted-pending-external-confirmation) so scripts can distinguish
                # it from a hard failure (1) or an unknown action (2).
                Write-Bad ("Workflow PAUSED at stage '{0}' - PENDING external confirmation (exit code 3). No success is claimed for an unconfirmed external operation." -f $s.Key)
                Write-History 'guided-workflow' 'Pending' ("paused at {0}" -f $s.Key)
                return 3
            }
            Write-Bad ("Workflow stopped at stage '{0}'. State saved; re-run to resume (failed stages are re-executed, completed ones revalidated)." -f $s.Key)
            Write-History 'guided-workflow' 'Failed' ("stopped at {0}" -f $s.Key)
            return 1
        }
        $newState.completedStages += $s.Key
        $newState.updatedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        Save-WorkflowState $newState
        Write-History 'guided-workflow-stage' 'Verified' ("stage {0}" -f $s.Key)
    }
    Write-Ok 'Guided workflow completed through GitHub release preparation. Production publication remains a separate explicit human action.'
    Write-History 'guided-workflow' 'Verified' 'all stages complete'
    return 0
}

# ---------------------------------------------------------------------------
# Menu (§5)
# ---------------------------------------------------------------------------
$script:MenuActions = [ordered]@{
    '01' = @{ Name = 'status';                Label = 'Release status';                 Fn = { Show-Status } }
    '02' = @{ Name = 'readiness';             Label = 'Release readiness dashboard';    Fn = { Show-Readiness } }
    '03' = @{ Name = 'app-tests';             Label = 'Run application test suite';     Fn = { Invoke-AppTests } }
    '04' = @{ Name = 'automation-tests';      Label = 'Run release automation tests';   Fn = { Invoke-AutomationTests } }
    '05' = @{ Name = 'prepare';               Label = 'Prepare release candidate';      Fn = { Invoke-Prepare } }
    '06' = @{ Name = 'verify';                Label = 'Verify prepared candidate';      Fn = { Invoke-VerifyCandidate } }
    '07' = @{ Name = 'sign';                  Label = 'Production signing (HUMAN ONLY)'; Fn = { Invoke-SignAction } }
    '08' = @{ Name = 'stage';                 Label = 'Stage signed release (SFTP)';    Fn = { Invoke-StageAction } }
    '09' = @{ Name = 'request-validation';    Label = 'Request server validation';      Fn = { Invoke-RequestValidation } }
    '10' = @{ Name = 'request-rehearsal';     Label = 'Request deployment rehearsal';   Fn = { Invoke-RehearsalAction } }
    '11' = @{ Name = 'approval';              Label = 'Deployment approval summary';    Fn = { Show-ApprovalSummary } }
    '12' = @{ Name = 'verify-published';      Label = 'Verify published release (HTTPS)'; Fn = { Invoke-VerifyPublished } }
    '13' = @{ Name = 'github-info';           Label = 'GitHub release readiness (read-only)'; Fn = { Show-GitHubInfo } }
    '14' = @{ Name = 'guided';                Label = 'Guided release workflow';        Fn = { Invoke-GuidedWorkflow } }
    '15' = @{ Name = 'history';               Label = 'Show release history';           Fn = { Show-History } }
    '16' = @{ Name = 'open-dir';              Label = 'Open candidate/workspace folder'; Fn = { Open-WorkspaceDir } }
    '17' = @{ Name = 'validation-status';     Label = 'Server validation status (protected results)'; Fn = { Invoke-ServerOperationStatus 'validate' } }
    '18' = @{ Name = 'rehearsal-status';     Label = 'Server rehearsal status (protected results)';   Fn = { Invoke-ServerOperationStatus 'rehearsal' } }
    '19' = @{ Name = 'reconcile';             Label = 'Reconcile interrupted staging (HUMAN)';         Fn = { Invoke-ReconcileInterruptedStaging } }
    '20' = @{ Name = 'operations';            Label = 'Show outstanding operations (read-only)';       Fn = { Show-OutstandingOperations } }
    '21' = @{ Name = 'enable-server-integration'; Label = 'Enable/disable server integration gate (HUMAN)'; Fn = { Invoke-SetServerIntegrationGate } }
    '22' = @{ Name = 'correlation-lookup'; Label = 'Correlation record lookup (read-only)'; Fn = { Show-CorrelationLookup } }
}

function Show-Menu {
    Write-Heading 'AB Disk Analyzer - Release Manager'
    Write-Info ("Repository : {0}" -f $script:RepoRoot)
    Write-Info ("Workspace  : {0}" -f $script:Workspace)
    Write-Info ("Pending    : {0}" -f (Get-EffectivePendingVersion))
    foreach ($k in $script:MenuActions.Keys) {
        Write-Info ("  {0}  {1}" -f $k, $script:MenuActions[$k].Label)
    }
    Write-Info '  00  Exit'
}

function Invoke-Action([string]$Name) {
    $name = $Name.ToLowerInvariant().Trim()
    if (-not $name) { return $null }
    if ($name -eq 'help' -or $name -eq '?') {
        Write-Heading 'Supported actions'
        foreach ($k in $script:MenuActions.Keys) { Write-Info ("  -Action {0,-20} {1}  (menu {2})" -f $script:MenuActions[$k].Name, $script:MenuActions[$k].Label, $k) }
        Write-Info '  -Action menu  (interactive menu)'
        return 0
    }
    $entry = $script:MenuActions.Keys | Where-Object { $script:MenuActions[$_].Name -eq $name } | Select-Object -First 1
    if (-not $entry) { Write-Bad ("Unknown action: " + $Name); Write-Info 'Use -Action help to list actions.'; return 2 }
    try {
        $r = & $script:MenuActions[$entry].Fn
        if ($null -ne $r) { return [int]$r }
        return 0
    } catch {
        Write-Bad ('Action ''{0}'' failed: {1}' -f $name, $_.Exception.Message)
        Write-History $name 'Failed' $_.Exception.Message
        return 1
    }
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------
if ($ListActions) { Invoke-Action 'help' | Out-Null; exit 0 }

try {
    New-Item -ItemType Directory -Path $script:Workspace -Force | Out-Null
} catch {
    Write-Warn ("WARNING: deployment workspace {0} is not writable; history will not persist." -f $script:Workspace)
}

if ($Action) {
    exit (Invoke-Action $Action)
}

# Interactive menu loop. Read-Host works in both a console and the ISE.
while ($true) {
    Show-Menu
    $choice = Read-Host 'Select an action (00 to exit)'
    if ($null -eq $choice) { continue }
    $choice = $choice.Trim()
    if ($choice -eq '00' -or $choice -eq 'q' -or $choice -eq 'quit') { break }
    if ($script:MenuActions.Contains($choice)) {
        Invoke-Action $script:MenuActions[$choice].Name | Out-Null
    } elseif ($choice -match '^\d+$' -and $choice.Length -le 2 -and [int]$choice -ge 1 -and [int]$choice -le 22) {
        $k = $choice.PadLeft(2, '0')
        if ($script:MenuActions.Contains($k)) { Invoke-Action $script:MenuActions[$k].Name | Out-Null }
        else { Write-Bad 'Invalid selection.' }
    } else {
        Write-Bad 'Invalid selection.'
    }
}
exit 0