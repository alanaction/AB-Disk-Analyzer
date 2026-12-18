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