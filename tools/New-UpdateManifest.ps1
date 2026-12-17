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

    The changelog may be supplied as -Changelog entries (repeatable) or a text file
    (-ChangelogFile, one entry per line). Entries are plain text.

.EXAMPLE
    .\tools\New-UpdateManifest.ps1 -Version 1.2.0 -PackagePath .\publish\ABDiskAnalyzer-win-x64-1.2.0.zip `
        -ChangelogFile .\changelog-1.2.0.txt -OutputPath .\latest.json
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

$json = $manifest | ConvertTo-Json -Depth 5
Write-TextNoBom -Path $OutputPath -Text $json
Write-Host "Manifest written: $OutputPath ($((Get-Item -LiteralPath $OutputPath).Length) bytes)" -ForegroundColor Green
Write-Host 'Next: run Sign-UpdateManifest.ps1 to produce the .sig file.' -ForegroundColor Gray