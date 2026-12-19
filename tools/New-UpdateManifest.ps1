<#
.SYNOPSIS
    Builds the update manifest (latest.json) for an AB Disk Analyzer release.

.DESCRIPTION
    Produces the JSON document the update server must serve at
    https://abservers.com/updates/disk-analyzer/latest.json:

        {
          "application": "AB Disk Analyzer",
          "version": "1.2.0",
          "releaseDate": "2026-12-16",
          "downloadUrl": "https://abservers.com/downloads/disk-analyzer/ABDiskAnalyzer-win-x64-1.2.0.zip",
          "releaseNotesUrl": "https://abservers.com/releases/disk-analyzer/1.2.0",
          "sha256": "<64 hex chars, UPPERCASE>",
          "fileSize": <bytes>,
          "mandatory": false,
          "changelog": [ "...", "..." ]
        }

    sha256 and fileSize are computed from the actual release package when
    -PackagePath is supplied (recommended — never hardcode a checksum). The
    manifest is written as UTF-8 WITHOUT BOM; the signature (Sign-UpdateManifest.ps1)
    covers the EXACT raw bytes of this file.

    STEP 69B.2 (authenticated portable ZIP metadata): when -ZipPath is supplied, the
    manifest ALSO carries the two OPTIONAL fields "zipSha256" (64 hex, UPPERCASE,
    computed from the ACTUAL final archive bytes) and "zipSize" (exact byte length).
    The two fields are ALWAYS emitted together or not at all — a partial ZIP metadata
    pair is refused. Releases without -ZipPath keep the exact historical field set
    (legacy ZIP authentication stays unavailable and is never claimed). The detached
    production signature covers the COMPLETE manifest bytes including these fields;
    no additional key, no key rotation and no manifest rewriting are involved.
    Backward compatibility of the v1.2.0 released client with these additional fields
    is proven by tools\Test-HistoricalUpdaterCompat.ps1 (historical-source fixture),
    never assumed.

    The changelog may be supplied as -Changelog entries (repeatable) or a text file
    (-ChangelogFile, one entry per line). Entries are plain text.

.EXAMPLE
    .\tools\New-UpdateManifest.ps1 -Version 1.2.0 -PackagePath .\publish\ABDiskAnalyzer-win-x64-1.2.0.zip `
        -ChangelogFile .\changelog-1.2.0.txt -OutputPath .\latest.json

.EXAMPLE
    # ZIP-enabled release (Step 69B.2): authenticate the portable ZIP as well
    .\tools\New-UpdateManifest.ps1 -Version 1.2.1 -PackagePath .\candidate\ABDiskAnalyzer.exe `
        -ZipPath .\candidate\ABDiskAnalyzer-1.2.1-win-x64.zip -OutputPath .\latest.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^\d+(\.\d+){0,7}$')]
    [string]$Version,

    [Parameter(Mandatory = $true)]
    [string]$OutputPath,

    [string]$DownloadUrl = '',

    [string]$ReleaseNotesUrl = '',

    [string[]]$Changelog = @(),

    [string]$ChangelogFile = '',

    [switch]$Mandatory,

    [string]$PackagePath = '',

    # STEP 69B.2: the FINAL portable ZIP whose bytes must be authenticated. When
    # supplied, zipSha256 + zipSize are computed from the actual archive and emitted
    # together. The pair is all-or-nothing; a partial ZIP metadata pair is refused.
    [string]$ZipPath = '',

    [string]$ApplicationName = 'AB Disk Analyzer'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'UpdateSigningCommon.ps1')

$sha256 = ''
$fileSize = 0

if ($PackagePath) {
    if (-not (Test-Path -LiteralPath $PackagePath -PathType Leaf)) {
        throw "Release package not found: $PackagePath"
    }
    $item = Get-Item -LiteralPath $PackagePath
    $fileSize = $item.Length
    $hash = (Get-FileHash -LiteralPath $PackagePath -Algorithm SHA256).Hash
    $sha256 = $hash.ToUpperInvariant()
    Write-Host "Package: $($item.FullName) ($fileSize bytes, SHA-256 $sha256)" -ForegroundColor Gray
}
else {
    Write-Warning 'No -PackagePath supplied: sha256/fileSize will be empty placeholders. Fill them in before publishing, or re-run with the package.'
}

# STEP 69B.2: authenticated portable ZIP metadata — computed from the ACTUAL final
# archive bytes; never hardcoded, never partial.
$zipSha256 = ''
$zipSize = -1
if ($ZipPath) {
    if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
        throw "Portable ZIP not found: $ZipPath"
    }
    $zipItem = Get-Item -LiteralPath $ZipPath
    $zipSize = $zipItem.Length
    if ($zipSize -le 0) { throw "Portable ZIP is empty (0 bytes): $ZipPath" }
    $zipSha256 = (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash.ToUpperInvariant()
    Write-Host ("Portable ZIP: {0} ({1} bytes, SHA-256 {2})" -f $zipItem.FullName, $zipSize, $zipSha256) -ForegroundColor Gray
}

$entries = New-Object System.Collections.Generic.List[string]
foreach ($entry in $Changelog) {
    if (-not [string]::IsNullOrWhiteSpace($entry)) { $entries.Add($entry.Trim()) }
}
if ($ChangelogFile) {
    if (-not (Test-Path -LiteralPath $ChangelogFile -PathType Leaf)) {
        throw "Changelog file not found: $ChangelogFile"
    }
    foreach ($line in [System.IO.File]::ReadAllLines($ChangelogFile)) {
        if (-not [string]::IsNullOrWhiteSpace($line)) { $entries.Add($line.Trim()) }
    }
}
if ($entries.Count -eq 0) {
    $entries.Add('See the release notes for details.')
}
if ($entries.Count -gt 200) {
    throw 'Changelog contains more than 200 entries (application limit).'
}

if (-not $ReleaseNotesUrl) {
    $ReleaseNotesUrl = "https://abservers.com/releases/disk-analyzer/$Version"
}

$manifest = [ordered]@{
    application     = $ApplicationName
    version         = $Version
    releaseDate     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
    downloadUrl     = $DownloadUrl
    releaseNotesUrl = $ReleaseNotesUrl
    sha256          = $sha256
    fileSize        = $fileSize
    mandatory       = [bool]$Mandatory
    changelog       = @($entries.ToArray())
}

# The ZIP pair is emitted together or not at all (all-or-nothing rule).
if ($ZipPath) {
    $manifest['zipSha256'] = $zipSha256
    $manifest['zipSize'] = $zipSize
}

$json = $manifest | ConvertTo-Json -Depth 5
Write-TextNoBom -Path $OutputPath -Text $json
Write-Host "Manifest written: $OutputPath ($((Get-Item -LiteralPath $OutputPath).Length) bytes)" -ForegroundColor Green
Write-Host 'Next: run Sign-UpdateManifest.ps1 to produce the .sig file.' -ForegroundColor Gray