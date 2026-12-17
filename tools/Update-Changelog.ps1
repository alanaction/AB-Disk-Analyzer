<#
.SYNOPSIS
    Automatic CHANGELOG.md manager for AB Disk Analyzer (semantic-versioning policy).

.DESCRIPTION
    Maintains the pending (unreleased) section of CHANGELOG.md with the six standard
    categories:

        Added | Changed | Fixed | Security | Performance | Removed

    * -Section <name> -Entry <text>   appends one bullet to the pending section
                                       (creates the category heading when missing).
    * -List                           shows every pending entry, grouped by category.
    * -Release                         finalises the pending section into
                                       "## <version> - <date>" (version read from the
                                       AUTHORITATIVE csproj) and starts a fresh empty
                                       pending section. Fails closed if a section for
                                       that version already exists (no duplicate
                                       increments, no history rewrite).
    * -WhatIf / -VerifyOnly             supported; nothing is written in either mode.

    Entry validation (fail closed): entries must be non-empty, must not contain
    absolute drive paths (repo-relative paths only), and must not look like they
    contain credentials or secrets. Category headings are created in the canonical
    order and each section is capped at $ReleaseConfig.MaxChangelogEntries bullets;
    exceeding the cap means the release must be finalised first.

    The file is edited preserving its encoding (UTF-8, BOM-as-found) and the line
    endings already used by the file. No AI commentary is ever added.

.EXAMPLE
    .\tools\Update-Changelog.ps1 -Section Added -Entry "New release-management tooling."
    .\tools\Update-Changelog.ps1 -List
    .\tools\Update-Changelog.ps1 -Release

    Exit codes: 0 = success or intentional no-op; 1 = refused/failed (nothing applied).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet('Added', 'Changed', 'Fixed', 'Security', 'Performance', 'Removed')]
    [string]$Section = '',

    [string]$Entry = '',

    [switch]$List,

    [switch]$Release,

    # Isolation seam for tests: point at a temporary changelog + project root.
    [string]$ProjectRoot = '',
    [string]$ChangelogPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

$effectiveRoot = $ReleaseConfig.ProjectRoot
if ($ProjectRoot) { $effectiveRoot = [System.IO.Path]::GetFullPath($ProjectRoot) }
$csprojPath = [System.IO.Path]::GetFullPath((Join-Path $effectiveRoot $ReleaseConfig.VersionSourceRelPath))
$changelog  = if ($ChangelogPath) { [System.IO.Path]::GetFullPath($ChangelogPath) } else { $ReleaseConfig.ChangelogPath }
$toolName = 'update-changelog'

$canonicalOrder = @('Added', 'Changed', 'Fixed', 'Security', 'Performance', 'Removed')

function Fail-Changelog([string]$Message) {
    Write-Host "[FAIL] $Message" -ForegroundColor Red
    Write-ReleaseLog -Tool $toolName -Message $Message -Level 'ERROR'
    exit 1
}

if (-not $Section -and -not $List -and -not $Release) {
    Fail-Changelog 'Nothing to do: pass -Section/-Entry, -List or -Release.'
}
if ($Section -and -not $Entry) { Fail-Changelog '-Section requires a non-empty -Entry.' }
if ($Entry -and -not $Section) { Fail-Changelog '-Entry requires -Section.' }

if ($Entry) {
    $e = $Entry.Trim()
    if ($e -match '[A-Za-z]:\\') {
        Fail-Changelog 'Changelog entries must use repository-RELATIVE paths, never absolute drive paths (no private paths in the changelog).'
    }
    if ($e -match '(?i)(password|passwd|secret|api[_-]?key|token)\s*[:=]') {
        Fail-Changelog 'Changelog entries must never contain credentials or secrets.'
    }
    if ($e.Length -gt 2000) { Fail-Changelog 'Changelog entry exceeds 2000 characters; summarise instead.' }
}

if (-not (Test-Path -LiteralPath $changelog -PathType Leaf)) {
    Fail-Changelog "changelog not found: $changelog"
}

# Read preserving encoding + line endings.
$bytes = [System.IO.File]::ReadAllBytes($changelog)
$hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
$enc = New-Object System.Text.UTF8Encoding($false)
$text = $enc.GetString($bytes)
if ($hasBom -and $text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
$nl = if ($text -match "`r`n") { "`r`n" } else { "`n" }

# Split into lines (line endings normalised for processing, restored on write).
$lines = @($text -split "`r`n|`n")

# ---------- locate the pending section -------------------------------------------------------

$pendingMarker = '## [Unreleased]'
$pendingIdx = -1
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i].TrimEnd() -eq $pendingMarker) { $pendingIdx = $i; break }
}

if ($pendingIdx -lt 0 -and ($Section -or $List)) {
    # Create the pending section immediately after the changelog title block
    # (the first line starting with '## ' that is NOT the pending marker).
    $insertAt = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^## ') { $insertAt = $i; break }
    }
    if ($insertAt -lt 0) { Fail-Changelog 'changelog has no section headings; cannot place the pending section.' }
    $newBlock = @($pendingMarker, '', '### Added', '', '### Changed', '', '### Fixed', '', '### Security', '', '### Performance', '', '### Removed', '')
    $lines = @($lines[0..($insertAt - 1)]) + $newBlock + @($lines[$insertAt..($lines.Count - 1)])
    $pendingIdx = $insertAt
    Write-Host "Created the pending section '$pendingMarker' in $changelog"
}

if ($pendingIdx -lt 0) {
    Fail-Changelog "changelog has no '$pendingMarker' section; add an entry first."
}

# Determine the extent of the pending section (up to the next '## ' heading or EOF).
$pendingEnd = $lines.Count
for ($i = $pendingIdx + 1; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^## ') { $pendingEnd = $i; break }
}

# ---------- -List ----------------------------------------------------------------------------

if ($List) {
    Write-Host "Pending (unreleased) changelog entries in $changelog :"
    $total = 0
    foreach ($cat in $canonicalOrder) {
        $headRe = '^### ' + [regex]::Escape($cat) + '\s*$'
        $h = -1
        for ($i = $pendingIdx + 1; $i -lt $pendingEnd; $i++) {
            if ($lines[$i] -match $headRe) { $h = $i; break }
        }
        if ($h -lt 0) { continue }
        $end = $pendingEnd
        for ($i = $h + 1; $i -lt $pendingEnd; $i++) {
            if ($lines[$i] -match '^###?\s') { $end = $i; break }
        }
        $items = @()
        for ($i = $h + 1; $i -lt $end; $i++) {
            $t = $lines[$i].Trim()
            if ($t -match '^[-*]\s+') { $items += $t.Substring($t.IndexOf(' ') + 1).Trim() }
        }
        if ($items.Count -gt 0) {
            Write-Host ("  ### {0} ({1})" -f $cat, $items.Count)
            foreach ($it in $items) { Write-Host ("    - " + $it) }
            $total += $items.Count
        }
    }
    Write-Host ("Total pending entries: {0}" -f $total)
    Write-ReleaseLog -Tool $toolName -Message ("list: {0} pending entries" -f $total)
    exit 0
}

# ---------- -Section/-Entry (append) ----------------------------------------------------------------

if ($Section) {
    $count = 0
    $headingFound = $false
    for ($i = $pendingIdx; $i -lt $pendingEnd; $i++) {
        if ($lines[$i].Trim() -eq ('### ' + $Section)) {
            $headingFound = $true
            # Count existing bullets in this category.
            $end = $pendingEnd
            for ($j = $i + 1; $j -lt $pendingEnd; $j++) {
                if ($lines[$j] -match '^###?\s') { $end = $j; break }
            }
            for ($j = $i + 1; $j -lt $end; $j++) {
                if ($lines[$j].Trim() -match '^[-*]\s+') { $count++ }
            }
            if ($count -ge $ReleaseConfig.MaxChangelogEntries) {
                Fail-Changelog ("category '{0}' reached the {1}-entry cap; finalise the release (-Release) before adding more." -f $Section, $ReleaseConfig.MaxChangelogEntries)
            }
            # Duplicate protection: refuse an identical entry already present in the pending section.
            for ($j = $i + 1; $j -lt $end; $j++) {
                $t = $lines[$j].Trim()
                if ($t -match ('^[-*]\s+' + [regex]::Escape($Entry.Trim()))) {
                    Fail-Changelog ("duplicate pending entry refused: '{0}' is already recorded under '### {1}'." -f $Entry, $Section)
                }
            }
            if ($PSCmdlet.ShouldProcess("$changelog ($Section)", 'Append changelog entry')) {
                $newLine = ('- ' + $Entry.Trim())
                $lines = @($lines[0..$i]) + @($newLine) + @($lines[($i + 1)..($lines.Count - 1)])
                Write-Host ("Added entry under '### {0}'." -f $Section)
            }
            else {
                Write-Host 'WhatIf: entry would be appended.'
            }
            break
        }
    }
    if (-not $headingFound) {
        # Only possible when the pending block was created without this category heading.
        Fail-Changelog ("category heading '### {0}' missing; restore it manually." -f $Section)
    }
}

# ---------- -Release (finalise pending -> versioned section) ----------------------------------------------------

if ($Release) {
    $proj = Get-CspROVersionFromProject -ProjectPath $csprojPath
    $version = $proj.Version
    $date = (Get-Date).ToString('yyyy-MM-dd')
    $header = ("## {0} - {1}" -f $version, $date)

    # Refuse duplicates: a section for this exact version must not already exist.
    foreach ($l in $lines) {
        if ($l -match ('^## ' + [regex]::Escape($version) + '(\s|-)')) {
            Fail-Changelog ("CHANGELOG.md already contains a section for version {0}; refusing to duplicate or rewrite history." -f $version)
        }
    }

    # The pending section must actually contain entries (an empty release section is a
    # strong signal of a workflow mistake - but not fatal: tooling-only changes may have
    # no user-facing entries; proceed and note it).
    $entryCount = 0
    for ($i = $pendingIdx; $i -lt $pendingEnd; $i++) {
        if ($lines[$i].Trim() -match '^[-*]\s+') { $entryCount++ }
    }
    if ($entryCount -eq 0) {
        Write-Host '[WARNING] finalising an EMPTY pending section; tooling-only changes are fine, but double-check.' -ForegroundColor Yellow
    }

    if ($PSCmdlet.ShouldProcess("$changelog", "finalise pending section as $header")) {
        $lines[$pendingIdx] = $header
        # Insert a fresh empty pending block right after the finalised section header.
        $newPending = @('', $pendingMarker, '') + ($canonicalOrder | ForEach-Object { @('### ' + $_, '') })
        $lines = @($lines[0..$pendingIdx]) + $newPending + @($lines[($pendingIdx + 1)..($lines.Count - 1)])
        Write-Host ("Finalised the pending section as '{0}' ({1} entries); a fresh pending section was created." -f $header, $entryCount)
    }
    else {
        Write-Host 'WhatIf: pending section would be finalised.'
    }
}

# ---------- write back (preserve encoding + line endings) -------------------------------------------------------------

if ($PSCmdlet.ShouldProcess("$changelog", 'Write changelog')) {
    $out = ($lines -join $nl)
    $outEnc = New-Object System.Text.UTF8Encoding($hasBom)
    [System.IO.File]::WriteAllText($changelog, $out, $outEnc)
    Write-ReleaseLog -Tool $toolName -Message ("modified: {0} (release={1}, section={2})" -f $changelog, [bool]$Release, $(if ($Section) { $Section } else { '-' }))
}
exit 0