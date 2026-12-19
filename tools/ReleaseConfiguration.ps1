# ReleaseConfiguration.ps1 - single source of application-specific release configuration
# for the AB Disk Analyzer release-management tooling.
#
# Windows PowerShell 5.1 compatible (no pwsh required). ASCII only. ISE compatible.
#
# Design note (future reusability across ABServers applications):
# Every application-specific value (names, URLs, paths, branding) lives HERE and only
# here. The release tools (Update-Version, Prepare-Release, Sign-PreparedRelease,
# Stage-Release, Get-ReleaseStatus) dot-source this file and never hardcode these
# values themselves. To adapt the tooling to another ABServers application, copy the
# tools and edit ONLY this file (plus the signing trust key paths).
#
# SECURITY: this file contains NO credentials, NO passwords and NO private key
# material. Private signing keys live OUTSIDE the repository
# (%LOCALAPPDATA%\ABServers\SigningKeys\<AppId>\) and are only ever read by the
# human-authorized signing workflow (Sign-PreparedRelease.ps1), never by Claude.

$ErrorActionPreference = 'Stop'

# ---------- application identity --------------------------------------------------------

$ReleaseConfig = [ordered]@{
    AppName              = 'AB Disk Analyzer'
    AppId                = 'disk-analyzer'          # URL path segment; stable identity
    ExecutableBaseName    = 'ABDiskAnalyzer'         # portable exe name (ABDiskAnalyzer.exe)
    RepoName             = 'alanaction/AB-Disk-Analyzer'
    RemoteUrl            = 'https://github.com/alanaction/AB-Disk-Analyzer.git'
    ExpectedBranch        = 'development'
    ProductionBranch      = 'main'

    # ---------- production endpoints (read-only verification; publication is manual) ------
    ProductionManifestUrl   = 'https://abservers.com/updates/disk-analyzer/latest.json'
    ProductionSignatureUrl  = 'https://abservers.com/updates/disk-analyzer/latest.json.sig'
    DownloadUrlFormat       = 'https://abservers.com/downloads/disk-analyzer/{ExecutableBaseName}-{Version}.exe'
    # Canonical portable ZIP download URL (named placeholders, same convention as above).
    # This is the ONE definition of the ZIP URL shape; Test-ProductionRelease.ps1 and
    # every other tool must derive ZIP URLs through Get-ReleaseDownloadUrl, never by
    # substituting into the EXE template.
    ZipDownloadUrlFormat    = 'https://abservers.com/downloads/disk-analyzer/{ExecutableBaseName}-{Version}-win-x64.zip'
    ReleaseNotesUrl          = 'https://abservers.com/tools/disk-analyzer/'
    TrustedHosts             = @('abservers.com')

    # ---------- local layout -----------------------------------------------------------
    # Project root = parent of the tools directory (overridable for isolated tests).
    DeploymentWorkspace      = 'E:\ABServers\Deployment\DiskAnalyzer'   # <workspace>\<version>\ candidates
    TrustKeyPath             = ''   # resolved at runtime (repo-relative, see below)
    SigningKeysDir            = ''   # resolved at runtime: %LOCALAPPDATA%\ABServers\SigningKeys\DiskAnalyzer
    PrivateKeyFileName        = 'ABDiskAnalyzer-Production.abkey'
    PublicKeyFileName         = 'update-trust-key.xml'
    SftpAlias                 = 'abservers-deploy'
    RemoteStagingDir          = '/staging/disk-analyzer/'
    ValidateTriggerFile       = 'VALIDATE'
    RehearseTriggerFile       = 'DEPLOY-DRYRUN'

    # ---------- server-side contract limits (mirror the Debian validator) -------------------
    MaxExecutableBytes     = 536870912    # 512 MiB
    MaxManifestBytes       = 65536
    MaxChangelogEntries    = 200
    MinTrustKeyBits        = 3072

    # ---------- protected server status contract (STEP 69B.1) --------------------------------
    # These values mirror server\linux\ab_server_contract.py exactly. The server-side
    # components live under server\linux\ (repository, version-controlled, separate from
    # application source). NOTHING here connects to the production server; the new
    # integration is DISABLED by default and can only be enabled by an explicit human
    # action (see Get-ServerIntegrationState in tools\Manage-Release.ps1).
    ServerContractSchemaVersion = 2
    MaxRequestBytes             = 16384      # 16 KiB - correlated request JSON bound
    MaxResultBytes              = 65536      # 64 KiB - server result JSON bound
    MaxResultChecks             = 200
    MaxFieldLen                 = 512        # max length of detail/errorCode strings
    MaxMessageLen               = 4096       # max length of the result message string
    RemoteRequestsDir           = '/staging/disk-analyzer/requests/'   # SFTP-visible request area (untrusted)
    RemoteResultsDir            = '/results/disk-analyzer/'             # SFTP-visible PROTECTED results area
    ServerResultStatePending    = 'PENDING'
    ServerResultStateRunning    = 'RUNNING'
    ServerResultStatePass       = 'PASS'
    ServerResultStateFail       = 'FAIL'
    ServerResultStateUnknown    = 'UNKNOWN'

    # ---------- approved production trust anchor -------------------------------------------
    # SHA-256 of the SubjectPublicKeyInfo (DER) of the PERMANENT production trust key
    # (RSA-3072, keyOrigin="prod", embedded in the application and installed by the user
    # 2026-12-17). Sign-PreparedRelease.ps1 verifies the operator's public key copy AND
    # the embedded application trust key against this value before any key material is
    # used. A production release must never be signed against any other anchor.
    ApprovedProductionSpkiFingerprint = 'ffa87ea1d68d21f9ff3a1fe2b653b357ba59eac7a6a9f127372c845c9dcc40e6'

    # ---------- version files (single authoritative source: the csproj) ----------------------
    # Relative to the project root.
    VersionSourceRelPath    = 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'
    AppManifestRelPath      = 'src\ABDiskAnalyzer\app.manifest'
    PendingStateRelPath     = 'tools\pending-release.json'
    ChangelogRelPath        = 'CHANGELOG.md'
}

# Resolve repo-relative paths against the actual project root (parent of tools\).
# HONOR a caller-provided root first: isolation-seam tools (Manage-Release.ps1,
# Test-ProductionRelease.ps1) set $script:RepoRoot from their -ProjectRoot parameter
# BEFORE dot-sourcing this library; overwriting it here would silently defeat the seam.
if (-not $script:RepoRoot) {
    $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
}
$ReleaseConfig['ProjectRoot']       = $script:RepoRoot
$ReleaseConfig['TrustKeyPath']      = [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot 'src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml'))
$ReleaseConfig['SigningKeysDir']    = [System.IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'ABServers\SigningKeys\DiskAnalyzer'))
$ReleaseConfig['LogDir']            = Join-Path $ReleaseConfig.DeploymentWorkspace 'Logs'
$ReleaseConfig['PendingStatePath']  = [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot $ReleaseConfig.PendingStateRelPath))
$ReleaseConfig['VersionSourcePath'] = [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot $ReleaseConfig.VersionSourceRelPath))
$ReleaseConfig['AppManifestPath']   = [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot $ReleaseConfig.AppManifestRelPath))
$ReleaseConfig['ChangelogPath']     = [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot $ReleaseConfig.ChangelogRelPath))

# ---------- shared helper functions --------------------------------------------------------

function Get-ReleaseConfigValue {
    <# Returns one configuration value by key. #>
    param([Parameter(Mandatory = $true)][string]$Key)
    if (-not $ReleaseConfig.Contains($Key)) { throw "Unknown release configuration key: $Key" }
    return $ReleaseConfig[$Key]
}

function Expand-DownloadUrlTemplate {
    <#
        Fills the NAMED placeholders ({ExecutableBaseName}, {Version}) of a download URL
        template. This is the ONLY supported way to turn a configured URL template into a
        concrete URL - templates use named placeholders, never positional {0} tokens.
        Malformed versions fail closed (throw).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Template,
        [Parameter(Mandatory = $true)][string]$Version
    )
    if (-not (Test-ReleaseVersionFormat -Version $Version)) {
        throw "cannot build a download URL for malformed version '$Version'."
    }
    if ($Template.Contains('{0}') -or $Template.Contains('{1}')) {
        throw 'download URL templates must use named placeholders ({ExecutableBaseName}, {Version}), not positional tokens.'
    }
    return $Template.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $Version)
}

function Get-ReleaseDownloadUrl {
    <#
        Returns the canonical production download URL for an application artifact kind:
          Exe -> $ReleaseConfig.DownloadUrlFormat    (ABDiskAnalyzer-<version>.exe)
          Zip -> $ReleaseConfig.ZipDownloadUrlFormat (ABDiskAnalyzer-<version>-win-x64.zip)
        Single shared source of the URL shapes; callers must never build these URLs
        themselves.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Version,
        [ValidateSet('Exe', 'Zip')][string]$Kind = 'Exe'
    )
    if ($Kind -eq 'Zip') {
        return (Expand-DownloadUrlTemplate -Template $ReleaseConfig.ZipDownloadUrlFormat -Version $Version)
    }
    return (Expand-DownloadUrlTemplate -Template $ReleaseConfig.DownloadUrlFormat -Version $Version)
}

function Test-ApprovedDownloadUrl {
    <#
        Fail-closed guard for a production download URL (release-tooling Step 69A.1):
          - must be an absolute https URL
          - host must be one of the approved production hostnames (case-insensitive,
            exact match - no subdomain wildcards)
          - rejects explicit ports, userinfo (@), query strings (?) and fragments (#)
          - when $ExpectedFileName is supplied, the URL path must end with exactly
            '/<ExpectedFileName>' (exact filename; $ExpectedDirectory optionally
            pins the exact directory as well)
        Returns $true/$false; never throws on malformed input (malformed = $false).
    #>
    param(
        [AllowEmptyString()][string]$Url,
        [string[]]$TrustedHosts = $ReleaseConfig.TrustedHosts,
        [string]$ExpectedFileName = '',
        [string]$ExpectedDirectory = '',
        [switch]$AllowFileScheme
    )
    if ([string]::IsNullOrWhiteSpace($Url)) { return $false }
    $u = $null
    try { $u = New-Object System.Uri($Url) } catch { return $false }
    if ($null -eq $u -or -not $u.IsAbsoluteUri) { return $false }
    if ($AllowFileScheme -and $u.Scheme -eq 'file') {
        # SEAM-MODE acceptance only (the automated harness serves artifacts from
        # file:/// URLs; no HTTP listener exists there). The network contract (https,
        # trusted host, no port/userinfo/query/fragment) does not apply, but the
        # exact path pins still do. Production callers never pass -AllowFileScheme.
        if ($ExpectedFileName) {
            $seg = $u.AbsolutePath.TrimEnd('/').Split('/')[-1]
            if (-not $seg.Equals($ExpectedFileName, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
        return $true
    }
    if ($u.Scheme -ne 'https') { return $false }

    # Host allow-list (exact, case-insensitive).
    $hostOk = $false
    foreach ($h in @($TrustedHosts)) {
        if ($h -and $u.Host.Equals([string]$h, [System.StringComparison]::OrdinalIgnoreCase)) { $hostOk = $true; break }
    }
    if (-not $hostOk) { return $false }

    # Structural enforcement on the raw string: the authority section must contain no
    # '@' (userinfo) and no ':' (explicit port - any explicit port is unexpected).
    $raw = $Url.Trim()
    $schemeEnd = $raw.IndexOf('://', [System.StringComparison]::OrdinalIgnoreCase)
    if ($schemeEnd -lt 0) { return $false }
    $authority = $raw.Substring($schemeEnd + 3)
    $qIndex = $authority.IndexOf('?')
    if ($qIndex -ge 0) { $authority = $authority.Substring(0, $qIndex); return $false }
    $hashIndex = $authority.IndexOf('#')
    if ($hashIndex -ge 0) { return $false }
    if ($authority.IndexOf('@') -ge 0) { return $false }
    if ($authority.IndexOf(':') -ge 0) { return $false }
    if ($u.Query) { return $false }
    if ($u.Fragment) { return $false }

    if ($ExpectedFileName) {
        $seg = $u.AbsolutePath.TrimEnd('/').Split('/')[-1]
        if (-not $seg.Equals($ExpectedFileName, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        if ($ExpectedDirectory) {
            $dir = ('/' + (($u.AbsolutePath.TrimEnd('/').Split('/') | Select-Object -SkipLast 1) -join '/'))
            if (-not $dir.Equals($ExpectedDirectory.TrimEnd('/'), [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
    }
    return $true
}

function ConvertTo-VersionSegments {
    <#
        Splits a dotted numeric version into an array of [long] segments.
        Numeric comparison only - never lexical (1.10.0 > 1.9.0).
        Throws on any non-numeric segment (fail closed on malformed input).
    #>
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { throw 'Version string is empty.' }
    $segments = @()
    foreach ($part in ($Version.Trim().Split('.'))) {
        if ($part -notmatch '^\d+$') { throw "Version segment '$part' is not numeric (version: '$Version')." }
        $segments += [long]$part
    }
    return ,$segments
}

function Compare-ReleaseVersion {
    <#
        Compares two dotted numeric versions segment-by-segment (missing trailing
        segments compare as zero). Returns -1, 0 or 1.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Left,
        [Parameter(Mandatory = $true)][string]$Right
    )
    $a = ConvertTo-VersionSegments -Version $Left
    $b = ConvertTo-VersionSegments -Version $Right
    $count = [Math]::Max($a.Count, $b.Count)
    for ($i = 0; $i -lt $count; $i++) {
        $x = if ($i -lt $a.Count) { $a[$i] } else { 0 }
        $y = if ($i -lt $b.Count) { $b[$i] } else { 0 }
        if ($x -lt $y) { return -1 }
        if ($x -gt $y) { return 1 }
    }
    return 0
}

function Test-ReleaseVersionFormat {
    <# True when the string is a well-formed three-component MAJOR.MINOR.PATCH version. #>
    param([AllowEmptyString()][string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { return $false }
    return ($Version.Trim() -match '^\d+\.\d+\.\d+$')
}

function Test-ExecutableVersionMatch {
    <#
        Exact numeric match between a three-component application version (e.g. 1.2.0)
        and a four-component Windows file version (e.g. 1.2.0.0). Both sides are
        normalised to four numeric segments (missing trailing segments = 0) and compared
        segment-wise as numbers - never by prefix or lexical matching, which would make
        1.2.1 wrongly match 1.2.10.0 / 1.2.11.0. Malformed or empty input fails closed
        ($false). This is the ONE shared comparison for exe file-version acceptance in
        Prepare-Release.ps1 and Sign-PreparedRelease.ps1.
    #>
    param(
        [AllowEmptyString()][string]$AppVersion,
        [AllowEmptyString()][string]$FileVersion
    )
    try {
        $app = ConvertTo-VersionSegments -Version $AppVersion
        $file = ConvertTo-VersionSegments -Version $FileVersion
    }
    catch {
        return $false
    }
    if ($null -eq $app -or $app.Count -lt 1 -or $app.Count -gt 4) { return $false }
    if ($null -eq $file -or $file.Count -lt 1 -or $file.Count -gt 4) { return $false }
    for ($i = 0; $i -lt 4; $i++) {
        $x = if ($i -lt $app.Count) { $app[$i] } else { 0 }
        $y = if ($i -lt $file.Count) { $file[$i] } else { 0 }
        if ($x -ne $y) { return $false }
    }
    return $true
}

function Get-AuthenticatedProductionManifest {
    <#
        Downloads the production update manifest and detached signature over HTTPS and
        cryptographically authenticates the signature with the embedded PUBLIC trust key
        BEFORE any field is trusted. Returns $null (never throws to the caller's flow
        control by default) when the manifest cannot be authenticated - callers that MUST
        have an authenticated baseline pass -ThrowOnUnauthenticated.

        NOTE: this performs read-only HTTPS GETs. It never uploads anything and never
        touches production infrastructure beyond reading the two public files.
    #>
    param(
        [string]$ManifestUrl = $ReleaseConfig.ProductionManifestUrl,
        [string]$SignatureUrl = $ReleaseConfig.ProductionSignatureUrl,
        [string]$TrustKeyPath = $ReleaseConfig.TrustKeyPath,
        [switch]$ThrowOnUnauthenticated,
        [int]$TimeoutSec = 30
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Stop'
    # This function is READ-ONLY with respect to production (two public HTTPS GETs) and
    # only writes local scratch files, so it must run even under -WhatIf (e.g. during a
    # Stage-Release rehearsal dry run). Suppress WhatIf inside the function body.
    $prevWhatIf = $WhatIfPreference
    $WhatIfPreference = $false
    try {
        # TLS 1.2+ for Windows PowerShell 5.1 on older-framework defaults.
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls
        } catch { }

        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-prod-manifest-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $manifestPath = Join-Path $tmp 'latest.json'
        $sigPath = Join-Path $tmp 'latest.json.sig'
        try {
            Invoke-WebRequest -UseBasicParsing -Uri $ManifestUrl -OutFile $manifestPath -TimeoutSec $TimeoutSec
            Invoke-WebRequest -UseBasicParsing -Uri $SignatureUrl -OutFile $sigPath -TimeoutSec $TimeoutSec

            # Reject absurd manifest sizes before parsing (server contract: 65,536 bytes).
            $manifestItem = Get-Item -LiteralPath $manifestPath
            if ($manifestItem.Length -gt $ReleaseConfig.MaxManifestBytes) {
                if ($ThrowOnUnauthenticated) { throw "Production manifest exceeds the $($ReleaseConfig.MaxManifestBytes)-byte contract limit." }
                return $null
            }

            # Signature verification is delegated to the EXISTING, already-tested tool
            # (Test-UpdateManifest.ps1) so there is exactly one implementation of the
            # cryptographic contract. Exit code 0 = authenticated.
            $testTool = Join-Path $PSScriptRoot 'Test-UpdateManifest.ps1'
            & $testTool -ManifestPath $manifestPath -SignaturePath $sigPath -TrustKeyPath $TrustKeyPath `
                -ExpectedApplication $ReleaseConfig.AppName -TrustedHosts $ReleaseConfig.TrustedHosts | Out-Null
            if ($LASTEXITCODE -ne 0) {
                if ($ThrowOnUnauthenticated) { throw 'Production manifest signature failed authentication.' }
                return $null
            }

            $manifest = ([System.IO.File]::ReadAllText($manifestPath)) | ConvertFrom-Json
            return [pscustomobject]@{
                Version   = [string]$manifest.version
                Manifest  = $manifest
                FilePath  = $manifestPath
                Authenticated = $true
            }
        }
        finally {
            try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
    catch {
        if ($ThrowOnUnauthenticated) { throw }
        Write-Host ("WARNING: production manifest could not be authenticated: " + $_.Exception.Message) -ForegroundColor Yellow
        return $null
    }
    finally {
        $ErrorActionPreference = $prev
        $WhatIfPreference = $prevWhatIf
    }
}

function Write-ReleaseLog {
    <#
        Appends one structured line to the tool log under the deployment workspace
        (outside the Git repository). Never logs secrets - callers must not pass any.
        Simple size-based rotation: when a log exceeds 1 MB it is rolled to .1 (max .3).
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Tool,
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$Level = 'INFO'
    )
    try {
        $logDir = $ReleaseConfig.LogDir
        if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        $logFile = Join-Path $logDir ($Tool + '.log')
        if ((Test-Path -LiteralPath $logFile) -and ((Get-Item -LiteralPath $logFile).Length -gt 1MB)) {
            for ($i = 3; $i -ge 1; $i--) {
                $src = if ($i -eq 1) { $logFile } else { ($logFile + '.' + ($i - 1)) }
                $dst = $logFile + '.' + $i
                if (Test-Path -LiteralPath $src) { Move-Item -LiteralPath $src -Destination $dst -Force }
            }
        }
        $utc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z'
        $line = "{0}  {1,-7}  {2}" -f $utc, $Level, $Message
        Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    }
    catch {
        # Logging must never break the operation it records.
        Write-Warning ("release logging failed: " + $_.Exception.Message)
    }
}

function Get-FreeSpaceBytes {
    <# Free bytes on the drive containing the given path (0 when undeterminable). #>
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $drive = (New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($Path)))
        return [long]$drive.AvailableFreeSpace
    }
    catch { return 0 }
}

function Get-Sha256Hex {
    <# SHA-256 hex digest of a file's bytes. Read-only and WhatIf-safe: it must
       not honour -WhatIf, because callers (e.g. Stage-Release manifest validation)
       read file hashes for verification even during a dry run. #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $saved = $WhatIfPreference
    $WhatIfPreference = $false
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
    }
    finally {
        $WhatIfPreference = $saved
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash($bytes)
    }
    finally {
        $sha.Dispose()
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $hashBytes) { [void]$sb.Append($b.ToString('x2')) }
    return $sb.ToString()
}

function Read-PendingReleaseState {
    <#
        Reads the pending-release metadata (tools\pending-release.json). Returns a
        default state (no pending release) when the file does not exist or is
        malformed, reporting the problem - never silently invents a pending version.
    #>
    param([string]$StatePath = $ReleaseConfig.PendingStatePath)
    $default = [pscustomobject]@{
        schemaVersion          = 1
        pendingVersion         = ''
        classification         = 'none'   # none|patch|minor|major
        baselineProductionVersion = ''
        lastUpdatedUtc         = ''
        notes                  = ''
    }
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) { return $default }
    try {
        $text = [System.IO.File]::ReadAllText($StatePath)
        $obj = $text | ConvertFrom-Json
        $state = $default | Select-Object *
        foreach ($p in $obj.PSObject.Properties) { $state.$($p.Name) = $p.Value }
        return $state
    }
    catch {
        Write-Warning ("pending-release state file is malformed and was ignored: " + $_.Exception.Message)
        return $default
    }
}

function Write-PendingReleaseState {
    param(
        [Parameter(Mandatory = $true)][pscustomobject]$State,
        [string]$StatePath = $ReleaseConfig.PendingStatePath
    )
    $dir = Split-Path -Parent $StatePath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = $State | ConvertTo-Json -Depth 5
    Write-TextNoBom -Path $StatePath -Text $json
}

function Write-TextNoBom {
    # Mirrors UpdateSigningCommon.ps1 (kept local so this file stays independently usable).
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
}

function Get-CspROVersionFromProject {
    <#
        Reads the authoritative application version (<Version>) from the csproj and
        validates that <FileVersion>/<AssemblyVersion> are consistent (X.Y.Z.0).
        Throws on inconsistency (fail closed - never guess).
    #>
    param([string]$ProjectPath = $ReleaseConfig.VersionSourcePath)
    if (-not (Test-Path -LiteralPath $ProjectPath -PathType Leaf)) {
        throw "Version source project file not found: $ProjectPath"
    }
    $text = [System.IO.File]::ReadAllText($ProjectPath)
    $version = $null; $fileVersion = $null; $assemblyVersion = $null
    foreach ($m in [regex]::Matches($text, '<(Version|FileVersion|AssemblyVersion)>([^<]+)</\1>')) {
        switch ($m.Groups[1].Value) {
            'Version'         { $version = $m.Groups[2].Value.Trim() }
            'FileVersion'     { $fileVersion = $m.Groups[2].Value.Trim() }
            'AssemblyVersion' { $assemblyVersion = $m.Groups[2].Value.Trim() }
        }
    }
    if (-not $version) { throw "No <Version> element found in $ProjectPath." }
    if (-not (Test-ReleaseVersionFormat -Version $version)) {
        throw "csproj <Version> '$version' is not a three-component MAJOR.MINOR.PATCH version."
    }
    $four = ($version -split '\.')[0..2] -join '.'
    if ($fileVersion -and $fileVersion -ne ($four + '.0')) {
        throw "csproj <FileVersion> '$fileVersion' is inconsistent with <Version> '$version' (expected '$four.0')."
    }
    if ($assemblyVersion -and $assemblyVersion -ne ($four + '.0')) {
        throw "csproj <AssemblyVersion> '$assemblyVersion' is inconsistent with <Version> '$version' (expected '$four.0')."
    }
    return [pscustomobject]@{ Version = $version; FileVersion = $fileVersion; AssemblyVersion = $assemblyVersion }
}

function Get-AppManifestAssemblyVersion {
    <# Reads the assemblyIdentity version from app.manifest (four-component). #>
    param([string]$ManifestPath = $ReleaseConfig.AppManifestPath)
    if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        throw "Application manifest not found: $ManifestPath"
    }
    $text = [System.IO.File]::ReadAllText($ManifestPath)
    $m = [regex]::Match($text, '<assemblyIdentity\s+version="([^"]+)"')
    if (-not $m.Success) { throw "No assemblyIdentity version attribute found in $ManifestPath." }
    return $m.Groups[1].Value
}

function Get-TrustKeyInfo {
    <#
        Parses an UpdateTrustKey XML document and returns its keyOrigin and the
        whitespace-stripped base64 SPKI. Throws on any structural problem (fail closed).
        Shared by every tool so there is exactly one parser for the trust-key contract.
    #>
    param([Parameter(Mandatory = $true)][string]$TrustKeyXmlPath)
    if (-not (Test-Path -LiteralPath $TrustKeyXmlPath -PathType Leaf)) {
        throw "trust key file not found: $TrustKeyXmlPath"
    }
    [xml]$xml = [System.IO.File]::ReadAllText($TrustKeyXmlPath)
    $root = $xml.DocumentElement
    if ($null -eq $root -or $root.LocalName -ne 'UpdateTrustKey') { throw "not an UpdateTrustKey document: $TrustKeyXmlPath" }
    $origin = $root.GetAttribute('keyOrigin')
    $pkNodes = @($root.GetElementsByTagName('PublicKey'))
    if ($pkNodes.Count -ne 1) { throw "expected exactly one PublicKey element in $TrustKeyXmlPath" }
    return [pscustomobject]@{ Origin = $origin; Spki = ($pkNodes[0].InnerText -replace '\s', '') }
}

function Get-SpkiFingerprintHex {
    <# SHA-256 hex fingerprint of a base64-encoded SPKI (DER) public key. #>
    param([Parameter(Mandatory = $true)][string]$SpkiBase64)
    $der = [Convert]::FromBase64String(($SpkiBase64 -replace '\s', ''))
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hashBytes = $sha.ComputeHash($der) } finally { $sha.Dispose() }
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $hashBytes) { [void]$sb.Append($b.ToString('x2')) }
    return $sb.ToString()
}

# ---------- protected server status contract helpers (STEP 69B.1) -----------------------------

function New-ServerRequestId {
    <#
        Creates a unique, unpredictable request ID: 128 bits -> 32 lowercase hex
        characters (mirrors server\linux\ab_server_contract.py new_request_id()).
        The legacy 12-character truncated IDs used by the old validation-request
        records are NOT used for new correlated requests.
    #>
    return [System.Guid]::NewGuid().ToString('N')
}

function Test-ServerRequestId {
    param([AllowNull()][string]$RequestId)
    if (-not $RequestId) { return $false }
    return ($RequestId -cmatch '^[0-9a-f]{32}$')
}

function Test-ServerSha256Hex {
    param([AllowNull()][string]$Hex)
    if (-not $Hex) { return $false }
    return ($Hex -cmatch '^[0-9a-f]{64}$')
}

function Test-ServerUtcStamp {
    <# Validates a yyyy-MM-ddTHH:mm:ssZ stamp (format + real calendar date). #>
    param([AllowNull()][string]$Stamp)
    if (-not $Stamp) { return $false }
    if ($Stamp -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$') { return $false }
    $parsed = [datetime]::MinValue
    $ok = [datetime]::TryParseExact($Stamp, 'yyyy-MM-ddTHH:mm:ssZ',
              [System.Globalization.CultureInfo]::InvariantCulture,
              [System.Globalization.DateTimeStyles]::AssumeUniversal -bor
              [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsed)
    return $ok
}

function Get-ServerIntegrationGatePath {
    <#
        Path of the human-controlled integration enable-gate file in the deployment
        workspace. Default state when the file is absent, malformed or anything
        other than an explicit enablement: DISABLED (fail closed). An optional
        workspace override honors caller isolation seams (tests / -Workspace).
    #>
    param([string]$WorkspaceOverride = '')
    $ws = if ($WorkspaceOverride) { $WorkspaceOverride } else { $ReleaseConfig.DeploymentWorkspace }
    return (Join-Path $ws 'server-integration.json')
}

function Get-ServerIntegrationState {
    <#
        Returns [pscustomobject]@{ Enabled = <bool>; State = 'disabled'|'enabled'|'malformed'; Reason = <string> }.
        Read-only: this function NEVER enables the integration. Enablement is an
        explicit human action performed by Manage-Release.ps1 (menu 17-20 gate),
        which writes the gate file after interactive confirmation.
    #>
    param([string]$WorkspaceOverride = '')
    $gatePath = Get-ServerIntegrationGatePath -WorkspaceOverride $WorkspaceOverride
    if (-not (Test-Path -LiteralPath $gatePath -PathType Leaf)) {
        return [pscustomobject]@{ Enabled = $false; State = 'disabled'; Reason = 'gate file absent (default: integration DISABLED)' }
    }
    try {
        $text = [System.IO.File]::ReadAllText($gatePath)
        $obj = $text | ConvertFrom-Json
        if ($null -ne $obj.enabled -and $obj.enabled -eq $true) {
            return [pscustomobject]@{ Enabled = $true; State = 'enabled'; Reason = "explicitly enabled at $($obj.enabledUtc)" }
        }
        return [pscustomobject]@{ Enabled = $false; State = 'disabled'; Reason = 'gate file present but not enabled' }
    }
    catch {
        return [pscustomobject]@{ Enabled = $false; State = 'malformed'; Reason = ('gate file is malformed and was treated as DISABLED: ' + $_.Exception.Message) }
    }
}

function Test-ApprovedProductionTrustKey {
    <#
        Verifies that a trust-key XML file is the APPROVED production trust anchor:
        keyOrigin="prod" AND SPKI fingerprint equal to the approved value. Throws on
        any mismatch (fail closed). Never accepts a test-origin key as production.
    #>
    param([Parameter(Mandatory = $true)][string]$TrustKeyXmlPath)
    $info = Get-TrustKeyInfo -TrustKeyXmlPath $TrustKeyXmlPath
    if ($info.Origin -ne 'prod') {
        throw "trust key '$TrustKeyXmlPath' is keyOrigin='$($info.Origin)', not 'prod'; production releases must never be signed against non-production trust material."
    }
    $fingerprint = Get-SpkiFingerprintHex -SpkiBase64 $info.Spki
    if ($fingerprint -ne $ReleaseConfig.ApprovedProductionSpkiFingerprint) {
        throw "trust key '$TrustKeyXmlPath' SPKI fingerprint $fingerprint does not match the approved production fingerprint $($ReleaseConfig.ApprovedProductionSpkiFingerprint)."
    }
    return $info
}

# ---------- shared fail-closed remote listing parser (STEP 69B.1) ---------------------------------
#
# ONE parser for every `ls -l` consumer in the toolchain. These functions were
# originally defined in Stage-Release.ps1; they live here (the shared library)
# so Stage-Release.ps1 (staging) and Manage-Release.ps1 (read-only server
# status retrieval) use EXACTLY the same structural normalization. Both tools
# dot-source this file, so no tool needs its own copy.

function Resolve-RemoteListingName {
    <#
        SHARED structural parser for one `ls -l` output line, used by BOTH the initial
        remote-directory inspection and every recovery inspection. It accepts the two
        real-world OpenSSH sftp formats without guessing:
          * conventional Unix:  -rw-r--r-- 1 user group <size> Mon DD HH:MM <name>
          * Windows OpenSSH:   -rw-******    ? 1001 1001 <size> Mon DD HH:MM <path>
            (masked permissions, '?' link count, numeric uid/gid, absolute remote paths)
        and both 'Mon DD HH:MM' and 'Mon DD YYYY' date fields. Recognized command
        echoes of the commands this tool actually issues ('sftp>' prompt lines for
        ls and session termination) are ignored; ANY other line is untrusted.

        Returns:
          'echo'                          - a recognized command echo (ignored by callers)
          [pscustomobject]@{Name; Size; IsDirectory}
                                         - a trusted entry; Name is the EXACT immediate-child
                                             filename, normalized against $ExpectedDir.
                                             IsDirectory=$true for 'd'-type subdirectory
                                             entries (STEP 69B.1.1: once the correlated
                                             request area /staging/disk-analyzer/requests/
                                             exists, a real OpenSSH `ls -l` of the staging
                                             directory legitimately contains a directory
                                             line; rejecting it would fail closed on every
                                             later run). File-type semantics for callers are
                                             unchanged: Convert-RemoteListingToChildNames
                                             returns FILES only.
          $null                             - untrusted line (malformed, ambiguous,
                                             unsupported file type, unexpected path or
                                             traversal). Callers MUST fail closed on $null.
    #>
    param([string]$Line, [string]$ExpectedDir)

    # Command echoes: only echoes of commands this tool issues are recognized. An echo
    # of anything else makes the whole listing untrusted (fail closed).
    if ($Line -match '^\s*sftp>') {
        if (($Line -match '^\s*sftp>\s*ls(\s+-l)?(\s+.*)?$') -or ($Line -match '^\s*sftp>\s*(bye|quit|exit)\s*$')) { return 'echo' }
        return $null
    }

    # OpenSSH ls -l layout: perms links owner group size month day time-or-year name...
    $tokens = @($Line -split '\s+' | Where-Object { $_ -ne '' })
    if ($tokens.Count -lt 9) { return $null }
    # Only regular files ('-') and subdirectory entries ('d') are accepted as trusted
    # lines. Directory lines legitimately appear once a subdirectory exists under the
    # listed directory (STEP 69B.1.1: the correlated request area is a subdirectory of
    # the staging directory). Any other type char (l/c/b/s/p) fails closed.
    if ($tokens[0] -notmatch '^[-d]') { return $null }
    $isDirectory = ($tokens[0].StartsWith('d'))
    if ($tokens[4] -notmatch '^\d+$') { return $null }               # size must be numeric
    if ($tokens[5] -notmatch '^[A-Za-z]{3}$') { return $null }        # month abbreviation
    if ($tokens[6] -notmatch '^\d{1,2}$') { return $null }             # day of month
    if ($tokens[7] -notmatch '^(\d{1,2}:\d{2}|\d{2,4})$') { return $null }  # time or year

    # Name field: tokens 8..N joined with single spaces (filenames may contain spaces).
    $raw = ($tokens[8..($tokens.Count - 1)] -join ' ')
    if ($raw.Trim() -eq '') { return $null }

    # Normalize to the exact immediate-child filename. Absolute remote paths are accepted
    # ONLY when they are direct children of the configured staging directory; anything
    # else (foreign paths, traversal, embedded separators) is rejected - fail closed.
    $dir = $ExpectedDir.TrimEnd('/')
    if (($raw.IndexOf('/') -ge 0) -or ($raw.IndexOf('\') -ge 0)) {
        if (-not $raw.StartsWith($dir + '/', [System.StringComparison]::Ordinal)) { return $null }
        $child = $raw.Substring($dir.Length + 1)
    }
    else {
        $child = $raw
    }
    if (($child -eq '') -or ($child -eq '.') -or ($child -eq '..')) { return $null }
    if (($child.IndexOf('/') -ge 0) -or ($child.IndexOf('\') -ge 0)) { return $null }
    return [pscustomobject]@{ Name = $child; Size = [long]$tokens[4]; IsDirectory = $isDirectory }
}

function Convert-RemoteListingToChildNames {
    <#
        Shared fail-closed wrapper around Resolve-RemoteListingName for DIRECTORY
        listings: returns the array of exact immediate-child filenames, or $null when
        ANY line is untrusted or entries are ambiguous (duplicate normalized names).
        A fully trusted listing with zero entries is a genuinely empty directory and
        returns an EMPTY ARRAY - never $null. (The comma-output idiom keeps the
        0-element case non-null; a plain 'return ,$names' collapses a 1-element array
        to $null on Windows PowerShell 5.1.)
    #>
    param([AllowNull()][object[]]$Lines, [string]$ExpectedDir)
    $names = @()
    $seen = @{}
    foreach ($line in @($Lines)) {
        if ($null -eq $line) { continue }
        $text = $line.ToString()
        if ($text.Trim() -eq '') { continue }
        $r = Resolve-RemoteListingName -Line $text -ExpectedDir $ExpectedDir
        if ($null -eq $r) { return $null }        # untrusted line: fail closed
        if ($r -is [string]) { continue }         # recognized command echo
        if ($r.IsDirectory) { continue }           # subdirectory: trusted but not a child FILE
        if ($seen.ContainsKey($r.Name)) { return $null }   # ambiguous duplicate entry
        $seen[$r.Name] = $true
        $names += $r.Name
    }
    , $names
}

# ---------- protected server status contract: Windows PowerShell mirror ---------------------------------
#
# Mirrors server\linux\ab_server_contract.py (the server-side authority for the
# request/result contract, schemaVersion 2 - STEP 69B.2.1 bumped the contract so
# that historical request-only PASS records created under the incomplete
# Step 69B.2 processor contract can never authorize progression). The Windows side applies the SAME
# checks to anything it reads back from the server and to the request files it
# constructs. Everything here FAILS CLOSED: unknown fields, credential-like
# content, malformed shapes and identity anomalies reject the content. Filesystem
# mtimes are never consulted; every duplicate/staleness decision is content-based.

function Get-ServerContractPropertyValue {
    <#
        Case-SENSITIVE exact property lookup on a ConvertFrom-Json PSCustomObject.
        Returns the PSNoteProperty or $null when the property is absent. JSON keys
        are compared exactly (PowerShell's default member access is case-INsensitive;
        the contract requires case-sensitive field identity).
    #>
    param($Obj, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $Obj) { return $null }
    foreach ($p in @($Obj.PSObject.Properties)) { if ($p.Name -ceq $Name) { return $p } }
    return $null
}

function Get-ServerContractCredentialErrors {
    <#
        Credential-like content scan over every string property of a JSON object
        (mirrors ab_server_contract._check_strings / _CREDENTIAL_PATTERNS).
        Patterns are deliberately conservative: they can only cause a REJECTION,
        never a bypass. Returns [string[]] (empty = clean).
    #>
    param($Obj)
    $errors = @()
    if ($null -eq $Obj) { return $errors }
    $patterns = @(
        '-----BEGIN [A-Z ]*PRIVATE KEY-----',
        '(?i)\bpassword\s*[:=]\s*\S',
        '(?i)\bapi[_-]?key\s*[:=]\s*\S',
        '(?i)\btoken\s*[:=]\s*[0-9a-zA-Z]{16,}',
        '(?i)\bbearer\s+[0-9a-zA-Z._\-]{16,}'
    )
    foreach ($p in @($Obj.PSObject.Properties)) {
        if ($p.Value -is [string]) {
            foreach ($pattern in $patterns) {
                if ($p.Value -cmatch $pattern) {
                    $errors += ("credential-like content in field '{0}'" -f $p.Name)
                    break
                }
            }
        }
    }
    return $errors
}

function Get-ServerRequestFieldNames {
    <# Request whitelist (strict: unknown top-level fields are violations). #>
    return @('schemaVersion', 'requestId', 'operation', 'application', 'version',
             'requestedUtc', 'manifestSha256', 'signatureSha256', 'exeSha256',
             'zipSha256', 'includeZip')
}

function Get-ServerResultFieldNames {
    <# Result whitelist (server-written; the Windows reader applies the same checks). #>
    return @('schemaVersion', 'requestId', 'operation', 'application', 'version',
             'result', 'startedUtc', 'completedUtc', 'manifestSha256', 'signatureSha256',
             'exeSha256', 'zipSha256', 'includeZip', 'baselineVersion', 'checks',
             'errorCode', 'message')
}

function Get-ServerCheckFieldNames {
    <# check-entry whitelist. #>
    return @('name', 'status', 'detail')
}

function Get-ServerRequestContractErrors {
    <#
        Mirrors ab_server_contract.validate_request: validates a correlated request
        document. The request area is staging-owned => UNTRUSTED INPUT. Returns
        [string[]] violations (EMPTY = valid). The credential scan runs FIRST on
        the raw object, so credential-bearing content is always reported even when
        other violations exist.
    #>
    param([Parameter(Mandatory = $true)][string]$JsonText)
    $errors = @()
    if ([System.Text.Encoding]::UTF8.GetByteCount($JsonText) -gt $ReleaseConfig.MaxRequestBytes) {
        return @('request document exceeds the configured size bound')
    }
    $obj = $null
    try { $obj = $JsonText | ConvertFrom-Json } catch { return @('request is not valid JSON: ' + $_.Exception.Message) }
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return @('request is not a JSON object') }
    $errors += @(Get-ServerContractCredentialErrors -Obj $obj)
    $allowed = @(Get-ServerRequestFieldNames)
    foreach ($p in @($obj.PSObject.Properties)) { if ($allowed -cnotcontains $p.Name) { $errors += ("unknown field: '{0}'" -f $p.Name) } }
    foreach ($req in @('schemaVersion', 'requestId', 'operation', 'application', 'version', 'requestedUtc', 'manifestSha256', 'signatureSha256', 'exeSha256', 'includeZip')) {
        if ($null -eq (Get-ServerContractPropertyValue -Obj $obj -Name $req)) { $errors += ("missing field: {0}" -f $req) }
    }
    if ($errors.Count -gt 0) { return $errors }

    $sv = (Get-ServerContractPropertyValue -Obj $obj -Name 'schemaVersion').Value
    if (-not ((($sv -is [int]) -or ($sv -is [long])) -and $sv -eq $ReleaseConfig.ServerContractSchemaVersion)) {
        $errors += ("unsupported schemaVersion: {0}" -f $sv)
    }
    $rid = (Get-ServerContractPropertyValue -Obj $obj -Name 'requestId').Value
    if (-not (($rid -is [string]) -and ($rid -cmatch '^[0-9a-f]{32}$'))) { $errors += 'requestId is not 32 lowercase hex characters' }
    $op = (Get-ServerContractPropertyValue -Obj $obj -Name 'operation').Value
    if (-not (($op -is [string]) -and (@('validate', 'rehearsal') -ccontains $op))) { $errors += 'operation must be one of validate, rehearsal' }
    $app = (Get-ServerContractPropertyValue -Obj $obj -Name 'application').Value
    if (-not (($app -is [string]) -and ($app -ceq $ReleaseConfig.AppName))) { $errors += 'application identity mismatch' }
    $ver = (Get-ServerContractPropertyValue -Obj $obj -Name 'version').Value
    if (-not (($ver -is [string]) -and ($ver -cmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$'))) { $errors += 'version is not a numeric x.y.z triple' }
    if (-not (Test-ServerUtcStamp -Stamp ([string](Get-ServerContractPropertyValue -Obj $obj -Name 'requestedUtc').Value))) {
        $errors += 'requestedUtc is not a valid yyyy-MM-ddTHH:mm:ssZ stamp'
    }
    foreach ($hashField in @('manifestSha256', 'signatureSha256', 'exeSha256')) {
        if (-not (Test-ServerSha256Hex -Hex ([string](Get-ServerContractPropertyValue -Obj $obj -Name $hashField).Value))) {
            $errors += ('{0} is not 64 lowercase hex characters' -f $hashField)
        }
    }
    $izProp = Get-ServerContractPropertyValue -Obj $obj -Name 'includeZip'
    $iz = if ($null -ne $izProp) { $izProp.Value } else { $null }
    if (-not ($iz -is [bool])) {
        $errors += 'includeZip must be a JSON boolean'
    } else {
        if ($iz) {
            if (-not (Test-ServerSha256Hex -Hex ([string](Get-ServerContractPropertyValue -Obj $obj -Name 'zipSha256').Value))) {
                $errors += 'zipSha256 is required (64 lowercase hex) when includeZip is true'
            }
        } else {
            $zp = Get-ServerContractPropertyValue -Obj $obj -Name 'zipSha256'
            if ($null -ne $zp -and $null -ne $zp.Value) {
                $errors += 'zipSha256 must be absent or null when includeZip is false'
            }
        }
    }
    $errors += @(Get-ServerContractCredentialErrors -Obj $obj)
    return $errors
}

function Get-ServerResultContractErrors {
    <#
        Mirrors ab_server_contract.validate_result: validates a server-result
        document retrieved from the server. Returns [string[]] violations (EMPTY =
        valid). A result is AUTHORITATIVE only after this passes AND full identity
        correlation (Get-ServerResultCorrelationFailures) succeeds - never on shape
        alone. The credential scan runs FIRST on the raw object.
    #>
    param([Parameter(Mandatory = $true)][string]$JsonText)
    $errors = @()
    if ([System.Text.Encoding]::UTF8.GetByteCount($JsonText) -gt $ReleaseConfig.MaxResultBytes) {
        return @('result document exceeds the configured size bound')
    }
    $obj = $null
    try { $obj = $JsonText | ConvertFrom-Json } catch { return @('result is not valid JSON: ' + $_.Exception.Message) }
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) { return @('result is not a JSON object') }
    $errors += @(Get-ServerContractCredentialErrors -Obj $obj)
    $allowed = @(Get-ServerResultFieldNames)
    foreach ($p in @($obj.PSObject.Properties)) { if ($allowed -cnotcontains $p.Name) { $errors += ("unknown field: '{0}'" -f $p.Name) } }
    foreach ($req in @('schemaVersion', 'requestId', 'operation', 'application', 'version', 'result', 'startedUtc')) {
        if ($null -eq (Get-ServerContractPropertyValue -Obj $obj -Name $req)) { $errors += ("missing field: {0}" -f $req) }
    }
    if ($errors.Count -gt 0) { return $errors }

    $sv = (Get-ServerContractPropertyValue -Obj $obj -Name 'schemaVersion').Value
    if (-not ((($sv -is [int]) -or ($sv -is [long])) -and $sv -eq $ReleaseConfig.ServerContractSchemaVersion)) {
        $errors += ("unsupported schemaVersion: {0}" -f $sv)
    }
    $rid = (Get-ServerContractPropertyValue -Obj $obj -Name 'requestId').Value
    if (-not (($rid -is [string]) -and ($rid -cmatch '^[0-9a-f]{32}$'))) { $errors += 'requestId is not 32 lowercase hex characters' }
    $op = (Get-ServerContractPropertyValue -Obj $obj -Name 'operation').Value
    if (-not (($op -is [string]) -and (@('validate', 'rehearsal') -ccontains $op))) { $errors += 'operation must be one of validate, rehearsal' }
    $app = (Get-ServerContractPropertyValue -Obj $obj -Name 'application').Value
    if (-not (($app -is [string]) -and ($app -ceq $ReleaseConfig.AppName))) { $errors += 'application identity mismatch' }
    $ver = (Get-ServerContractPropertyValue -Obj $obj -Name 'version').Value
    if (-not (($ver -is [string]) -and ($ver -cmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$'))) { $errors += 'version is not a numeric x.y.z triple' }
    $state = (Get-ServerContractPropertyValue -Obj $obj -Name 'result').Value
    if (-not (($state -is [string]) -and (@('PENDING', 'RUNNING', 'PASS', 'FAIL', 'UNKNOWN') -ccontains $state))) {
        $errors += 'result state must be one of PENDING, RUNNING, PASS, FAIL, UNKNOWN'
    }
    if (-not (Test-ServerUtcStamp -Stamp ([string](Get-ServerContractPropertyValue -Obj $obj -Name 'startedUtc').Value))) {
        $errors += 'startedUtc is not a valid yyyy-MM-ddTHH:mm:ssZ stamp'
    }
    $cp = Get-ServerContractPropertyValue -Obj $obj -Name 'completedUtc'
    $completedIsNull = ($null -eq $cp) -or ($null -eq $cp.Value)
    $isTerminalState = ($state -is [string]) -and (@('PASS', 'FAIL', 'UNKNOWN') -ccontains $state)
    if ($isTerminalState) {
        if (-not (Test-ServerUtcStamp -Stamp ([string]$cp.Value))) { $errors += 'completedUtc is required (valid stamp) for terminal states' }
    } else {
        if (-not $completedIsNull) { $errors += 'completedUtc must be null for non-terminal states' }
    }
    foreach ($hashField in @('manifestSha256', 'signatureSha256', 'exeSha256')) {
        if (-not (Test-ServerSha256Hex -Hex ([string](Get-ServerContractPropertyValue -Obj $obj -Name $hashField).Value))) {
            $errors += ('{0} is not 64 lowercase hex characters' -f $hashField)
        }
    }
    $izProp = Get-ServerContractPropertyValue -Obj $obj -Name 'includeZip'
    $iz = if ($null -ne $izProp) { $izProp.Value } else { $null }
    if (-not ($iz -is [bool])) {
        $errors += 'includeZip must be a JSON boolean'
    } else {
        if ($iz) {
            if (-not (Test-ServerSha256Hex -Hex ([string](Get-ServerContractPropertyValue -Obj $obj -Name 'zipSha256').Value))) {
                $errors += 'zipSha256 is required when includeZip is true'
            }
        } else {
            $zp = Get-ServerContractPropertyValue -Obj $obj -Name 'zipSha256'
            if ($null -ne $zp -and $null -ne $zp.Value) { $errors += 'zipSha256 must be null when includeZip is false' }
        }
    }
    $bv = Get-ServerContractPropertyValue -Obj $obj -Name 'baselineVersion'
    if ($null -eq $bv -or -not ($bv.Value -is [string])) { $errors += 'baselineVersion must be a string' }
    $checksProp = Get-ServerContractPropertyValue -Obj $obj -Name 'checks'
    # Direct statement assignment (NOT an if-expression assignment): an empty JSON array
    # value would otherwise enumerate into nothing through the statement output pipeline
    # and arrive as $null, producing a false 'checks must be a list' rejection.
    $checksValue = $null
    if ($null -ne $checksProp) { $checksValue = $checksProp.Value }
    if (-not ($checksValue -is [Array])) {
        $errors += 'checks must be a list'
    } else {
        if ($checksValue.Count -gt $ReleaseConfig.MaxResultChecks) { $errors += ("checks list exceeds {0} entries" -f $ReleaseConfig.MaxResultChecks) }
        $i = 0
        foreach ($check in @($checksValue)) {
            if ($check -isnot [System.Management.Automation.PSCustomObject]) { $errors += ("checks[{0}] is not an object" -f $i); $i++; continue }
            $checkAllowed = @(Get-ServerCheckFieldNames)
            foreach ($p in @($check.PSObject.Properties)) { if ($checkAllowed -cnotcontains $p.Name) { $errors += ("checks[{0}]: unknown field: '{1}'" -f $i, $p.Name) } }
            foreach ($key in @('name', 'status')) {
                $kp = Get-ServerContractPropertyValue -Obj $check -Name $key
                if ($null -eq $kp -or -not ($kp.Value -is [string]) -or ($kp.Value -eq '')) { $errors += ("checks[{0}].{1} must be a non-empty string" -f $i, $key) }
            }
            $sp = Get-ServerContractPropertyValue -Obj $check -Name 'status'
            if ($null -ne $sp -and ($sp.Value -is [string]) -and (@('PASS', 'FAIL') -cnotcontains $sp.Value)) {
                $errors += ("checks[{0}].status must be PASS or FAIL" -f $i)
            }
            $dp = Get-ServerContractPropertyValue -Obj $check -Name 'detail'
            if ($null -ne $dp -and $null -ne $dp.Value) {
                if (-not ($dp.Value -is [string]) -or ($dp.Value.Length -gt $ReleaseConfig.MaxFieldLen)) {
                    $errors += ("checks[{0}].detail must be a string <= {1} chars" -f $i, $ReleaseConfig.MaxFieldLen)
                }
            }
            $i++
        }
    }
    $msgProp = Get-ServerContractPropertyValue -Obj $obj -Name 'message'
    if ($null -ne $msgProp -and $null -ne $msgProp.Value) {
        if (-not ($msgProp.Value -is [string]) -or ($msgProp.Value.Length -gt $ReleaseConfig.MaxMessageLen)) {
            $errors += ("message must be a string <= {0} chars or null" -f $ReleaseConfig.MaxMessageLen)
        }
    }
    $ecProp = Get-ServerContractPropertyValue -Obj $obj -Name 'errorCode'
    if ($null -ne $ecProp -and $null -ne $ecProp.Value) {
        if (-not ($ecProp.Value -is [string]) -or ($ecProp.Value.Length -gt $ReleaseConfig.MaxFieldLen)) {
            $errors += ("errorCode must be a string <= {0} chars or null" -f $ReleaseConfig.MaxFieldLen)
        }
    }
    $errors += @(Get-ServerContractCredentialErrors -Obj $obj)
    return $errors
}

function Get-ServerRequestIdentity {
    <#
        Mirrors ab_server_contract.request_identity: extracts the exact
        release-candidate identity a request binds to, as an ordered dictionary of
        strings (includeZip normalized to 'true'/'false'; missing zipSha256 -> '').
        Used for correlation: a result authorizes ONLY the identity it echoes.
    #>
    param($RequestObj)
    $identity = [ordered]@{}
    foreach ($field in @('requestId', 'operation', 'application', 'version', 'manifestSha256', 'signatureSha256', 'exeSha256')) {
        $p = Get-ServerContractPropertyValue -Obj $RequestObj -Name $field
        $identity[$field] = if ($null -ne $p -and $null -ne $p.Value) { [string]$p.Value } else { '' }
    }
    $zp = Get-ServerContractPropertyValue -Obj $RequestObj -Name 'zipSha256'
    $identity['zipSha256'] = if ($null -ne $zp -and $null -ne $zp.Value) { [string]$zp.Value } else { '' }
    $iz = Get-ServerContractPropertyValue -Obj $RequestObj -Name 'includeZip'
    $identity['includeZip'] = if ($null -ne $iz -and $iz.Value -is [bool] -and $iz.Value) { 'true' } else { 'false' }
    return $identity
}

function Get-ServerResultCorrelationFailures {
    <#
        Mirrors ab_server_contract.correlate_result: returns [string[]] correlation
        failures between a validated result and the exact requested identity
        ($RequestedIdentity: an IDictionary with keys requestId, operation,
        application, version, manifestSha256, signatureSha256, exeSha256,
        zipSha256, includeZip ('true'/'false')).

        A result may establish success ONLY when this returns EMPTY and the result
        was read from the PROTECTED results area. Every identity field must match
        the exact requested identity - a result for a previous release, a different
        operation, or a different candidate never authorizes the current request.
        A rehearsal result can never satisfy a validation requirement and vice
        versa (operation is part of the identity).
    #>
    param($ResultObj, [Parameter(Mandatory = $true)][System.Collections.IDictionary]$RequestedIdentity)
    $failures = @()
    foreach ($field in @('requestId', 'operation', 'application', 'version', 'manifestSha256', 'signatureSha256', 'exeSha256', 'zipSha256', 'includeZip')) {
        $prop = Get-ServerContractPropertyValue -Obj $ResultObj -Name $field
        $want = [string]$RequestedIdentity[$field]
        $got = ''
        if ($field -eq 'includeZip') {
            $got = if ($null -ne $prop -and $prop.Value -is [bool] -and $prop.Value) { 'true' } else { 'false' }
        } elseif ($null -ne $prop -and $null -ne $prop.Value) {
            $got = [string]$prop.Value
        }
        if ($got -cne $want) { $failures += ("result.{0} ({1}) does not match request ({2})" -f $field, $got, $want) }
    }
    $stateProp = Get-ServerContractPropertyValue -Obj $ResultObj -Name 'result'
    $state = if ($null -ne $stateProp) { [string]$stateProp.Value } else { '' }
    if (@('PASS', 'FAIL', 'UNKNOWN') -cnotcontains $state) { $failures += ("result state '{0}' is not terminal" -f $state) }
    return $failures
}

function Get-ServerMandatoryCheckNames {
    <#
        Mirrors ab_server_contract.mandatory_checks EXACTLY (STEP 69B.2.1):
        the exact set of check names a terminal PASS result for this operation
        must carry, every name present AND status PASS. A structurally valid
        request alone can never satisfy these names - they are recorded only
        after the actual operation was performed and its authoritative evidence
        verified. Unknown operations have no mandatory set and can never
        authorize anything (fail closed, mirroring the Python authority).
    #>
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Operation,
        [Parameter(Mandatory = $true)][bool]$IncludeZip)
    $structural = @('contract-valid', 'filename-bound', 'identity-coherent',
                    'zip-metadata-consistent', 'operation-bound')
    $artifact = @('trust-anchor-valid', 'signature-verified',
                  'manifest-authenticated', 'exe-identity-verified')
    $rehearsalEngine = @('baseline-captured', 'backup-created',
                         'deployment-simulated', 'deployment-verified',
                         'publication-simulated', 'post-publication-verified',
                         'rollback-exercised', 'restoration-verified')
    if ($Operation -ceq 'validate') {
        $names = @($structural) + @($artifact)
        if ($IncludeZip) { $names += @('zip-verified') }
        return $names  # flat string list; callers wrap in @()
    }
    if ($Operation -ceq 'rehearsal') {
        $names = @($structural) + @($artifact)
        if ($IncludeZip) { $names += @('zip-verified') }
        $names += $rehearsalEngine
        return $names  # flat string list; callers wrap in @()
    }
    return @()  # unknown operation: no check set can ever authorize a PASS
}

function Get-ServerResultMandatoryCheckFailures {
    <#
        STEP 69B.2.1: returns [string[]] of mandatory check names that a PASS
        result is MISSING or that are not recorded as PASS. The mandatory set is
        derived from the EXPECTED operation/ZIP policy of the current guided
        workflow (never from the result's own claims), so a request-only PASS
        record - or any record carrying an incomplete earned set - is rejected.
        An unknown expected operation yields the FULL possible union (fail
        closed): no result can ever satisfy it.
    #>
    param($ResultObj,
          [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Operation,
          [Parameter(Mandatory = $true)][bool]$IncludeZip)
    $expected = @(Get-ServerMandatoryCheckNames -Operation $Operation -IncludeZip $IncludeZip)
    if ($expected.Count -eq 0) {
        # Unknown operation: fail closed with every possible mandatory name.
        $expected = @((@(Get-ServerMandatoryCheckNames -Operation 'validate' -IncludeZip $true)) +
                      @(Get-ServerMandatoryCheckNames -Operation 'rehearsal' -IncludeZip $false))
        $expected = @($expected | Sort-Object -Unique)
    }
    $checksValue = $null
    $checksProp = Get-ServerContractPropertyValue -Obj $ResultObj -Name 'checks'
    if ($null -ne $checksProp) { $checksValue = $checksProp.Value }
    $passNames = @{}
    if ($checksValue -is [Array]) {
        foreach ($check in @($checksValue)) {
            if ($check -isnot [System.Management.Automation.PSCustomObject]) { continue }
            $np = Get-ServerContractPropertyValue -Obj $check -Name 'name'
            $sp = Get-ServerContractPropertyValue -Obj $check -Name 'status'
            if ($null -ne $np -and $null -ne $sp -and ($np.Value -is [string]) -and ($sp.Value -ceq 'PASS')) {
                $passNames[$np.Value] = $true
            }
        }
    }
    $failures = @()
    foreach ($name in $expected) {
        if (-not $passNames.ContainsKey($name)) { $failures += ("mandatory check '{0}' missing or not PASS" -f $name) }
    }
    return $failures
}