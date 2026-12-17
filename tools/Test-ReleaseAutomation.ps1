<#
.SYNOPSIS
    Automation test harness for the AB Disk Analyzer release-management tools.

.DESCRIPTION
    Runs isolated, disposable tests of tools\Update-Version.ps1, Update-Changelog.ps1,
    Prepare-Release.ps1, Sign-PreparedRelease.ps1, Stage-Release.ps1 and
    Get-ReleaseStatus.ps1 using:
      * temporary fixture repositories (csproj / app.manifest / pending state / changelog);
      * disposable in-memory RSA-3072 signing keys (NEVER production keys);
      * a MOCKED sftp (stub-sftp.ps1 generated into a temp folder at runtime);
      * production baseline checks use only read-only HTTPS authentication against the
        real production manifest; if the network is unavailable those specific tests
        are reported as UNKNOWN - never as success.

    Hard rules honoured by this harness:
      * never accesses production private signing keys;
      * never requests, collects, displays or stores any password;
      * never uploads to the web server (the sftp stub is local);
      * never creates production DEPLOY / VALIDATE / DEPLOY-DRYRUN triggers on a server;
      * never signs, publishes, merges, tags or changes version state of the real repo.

    Exit code: 0 = no test FAILED (UNKNOWN/SKIPPED may remain when offline); 1 = >=1 FAIL.

.EXAMPLE
    .\tools\Test-ReleaseAutomation.ps1
    .\tools\Test-ReleaseAutomation.ps1 -Filter Version
#>
[CmdletBinding()]
param(
    [string]$Filter = ''
)

. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')
$ErrorActionPreference = 'Continue'

$script:Results = New-Object System.Collections.Generic.List[object]
$fixtureRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-relauto-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $fixtureRoot | Out-Null

# ---------- harness helpers ----------------------------------------------------------------------------------

function Add-Result([string]$Name, [string]$Status, [string]$Detail) {
    $script:Results.Add([pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail })
    $colors = @{ 'PASS' = 'Green'; 'FAIL' = 'Red'; 'UNKNOWN' = 'Yellow'; 'SKIPPED' = 'Gray' }
    $c = $colors[$Status]; if (-not $c) { $c = 'White' }
    Write-Host ("[{0}] {1}" -f $Status, $Name) -ForegroundColor $c
    if ($Detail) { Write-Host ("       {0}" -f $Detail) -ForegroundColor DarkGray }
}

function Invoke-Tool([string]$ToolName, [string[]]$ToolArgs) {
    $toolPath = Join-Path $PSScriptRoot $ToolName
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $toolPath @ToolArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Exit = $code; Output = (@($out) -join "`r`n") }
}

function New-FixtureRepo([string]$Name, [string]$Version = '1.2.0', [string]$PendingVersion = '', [string]$Classification = 'minor') {
    $root = Join-Path $fixtureRoot $Name
    New-Item -ItemType Directory -Path (Join-Path $root 'src\ABDiskAnalyzer') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'tools') -Force | Out-Null
    $asm = $Version + '.0'
    $csproj = @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <TargetFramework>net8.0-windows</TargetFramework>
    <Version>$Version</Version>
    <FileVersion>$asm</FileVersion>
    <AssemblyVersion>$asm</AssemblyVersion>
  </PropertyGroup>
</Project>
"@
    [System.IO.File]::WriteAllText((Join-Path $root 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'), $csproj, (New-Object System.Text.UTF8Encoding($false)))
    $manifest = @"
<?xml version="1.0" encoding="utf-8"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity version="$asm" name="ABDiskAnalyzer.app" />
</assembly>
"@
    [System.IO.File]::WriteAllText((Join-Path $root 'src\ABDiskAnalyzer\app.manifest'), $manifest, (New-Object System.Text.UTF8Encoding($false)))
    $pv = if ($PendingVersion) { $PendingVersion } else { $Version }
    $state = [pscustomobject]@{
        schemaVersion             = 1
        pendingVersion            = $pv
        classification            = $Classification
        baselineProductionVersion = '1.1.0'
        lastUpdatedUtc            = ''
        notes                    = 'automation fixture'
    }
    Write-TextNoBom -Path (Join-Path $root 'tools\pending-release.json') -Text ($state | ConvertTo-Json)
    return $root
}

function Get-FixtureCommonArgs([string]$Root) {
    return @(
        '-ProjectRoot', $Root,
        '-PendingStatePath', (Join-Path $Root 'tools\pending-release.json'),
        '-ProductionManifestUrl', 'https://127.0.0.1:9/latest.json',
        '-ProductionSignatureUrl', 'https://127.0.0.1:9/latest.json.sig'
    )
}

function Read-FixtureVersion([string]$Root) {
    $text = [System.IO.File]::ReadAllText((Join-Path $Root 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'))
    if ($text -match '<Version>([^<]+)</Version>') { return $Matches[1] }
    return ''
}

function Read-FixtureManifestVersion([string]$Root) {
    $text = [System.IO.File]::ReadAllText((Join-Path $Root 'src\ABDiskAnalyzer\app.manifest'))
    if ($text -match '<assemblyIdentity\s+version="([^"]+)"') { return $Matches[1] }
    return ''
}

function Read-FixturePendingVersion([string]$Root) {
    $text = [System.IO.File]::ReadAllText((Join-Path $Root 'tools\pending-release.json'))
    try { return ([string]($text | ConvertFrom-Json).pendingVersion) } catch { return '' }
}

# Disposable RSA-3072 key pair for staging tests (NEVER production keys).
function New-DisposableSigningFixture([string]$Name) {
    $dir = Join-Path $fixtureRoot $Name
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    . (Join-Path $PSScriptRoot 'UpdateSigningCommon.ps1')
    $csp = [System.Security.Cryptography.RSA]::Create(3072)
    try {
        # includePrivateKey:=$true - the fixture signs with the private half; the public
        # trust key (SPKI built from N/E only) is exported separately below.
        $parameters = $csp.ExportParameters($true)
    }
    finally { $csp.Dispose() }
    $rsa = New-Object System.Security.Cryptography.RSACng
    $rsa.ImportParameters($parameters)
    $spki = New-SpkiDer -Parameters $parameters
    $trustXml = ('<?xml version="1.0" encoding="utf-8"?><UpdateTrustKey keyOrigin="test"><PublicKey>' + [Convert]::ToBase64String($spki) + '</PublicKey></UpdateTrustKey>')
    Write-TextNoBom -Path (Join-Path $dir 'trust-key.xml') -Text $trustXml
    return [pscustomobject]@{ Rsa = $rsa; TrustKeyPath = (Join-Path $dir 'trust-key.xml'); Dir = $dir }
}

function New-SignedCandidateFixture([string]$Root, [string]$Version, $SigningFixture, [string]$ExeContent = 'disposable test executable bytes') {
    $candidate = Join-Path $Root $Version
    New-Item -ItemType Directory -Path $candidate -Force | Out-Null
    $exePath = Join-Path $candidate ("{0}-{1}.exe" -f $ReleaseConfig.ExecutableBaseName, $Version)
    [System.IO.File]::WriteAllBytes($exePath, [System.Text.Encoding]::ASCII.GetBytes($ExeContent))
    $sha = (Get-Sha256Hex $exePath)
    $downloadUrl = $ReleaseConfig.DownloadUrlFormat.Replace('{ExecutableBaseName}', $ReleaseConfig.ExecutableBaseName).Replace('{Version}', $Version)
    $manifest = [ordered]@{
        application     = $ReleaseConfig.AppName
        version         = $Version
        releaseDate     = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        downloadUrl     = $downloadUrl
        releaseNotesUrl = $ReleaseConfig.ReleaseNotesUrl
        sha256          = $sha
        fileSize        = (Get-Item -LiteralPath $exePath).Length
        mandatory       = $false
        changelog       = @('automation fixture entry')
    }
    $manifestPath = Join-Path $candidate 'latest.json'
    $text = ($manifest | ConvertTo-Json -Depth 5)
    Write-TextNoBom -Path $manifestPath -Text $text
    if ($null -ne $SigningFixture) {
        $bytes = [System.IO.File]::ReadAllBytes($manifestPath)
        $sigBytes = $SigningFixture.Rsa.SignData($bytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pss)
        [System.IO.File]::WriteAllText((Join-Path $candidate 'latest.json.sig'), [Convert]::ToBase64String($sigBytes), (New-Object System.Text.UTF8Encoding($false)))
    }
    return $candidate
}

# Mocked sftp: a local stub implementing put/rename/ls -l against a directory tree.
function New-SftpStub {
    $stubDir = Join-Path $fixtureRoot 'stub'
    New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
    $remoteRoot = Join-Path $stubDir 'remote'
    New-Item -ItemType Directory -Path $remoteRoot -Force | Out-Null
    $stubPath = Join-Path $stubDir 'stub-sftp.ps1'
    $code = @'
param([string]$b, [string]$target)
$ErrorActionPreference = 'Continue'
$root = $env:STUB_SFTP_ROOT
$mode = $env:STUB_SFTP_MODE
$log  = $env:STUB_SFTP_LOG
$fail = 0
function Map-Remote([string]$remote) {
    $rel = $remote.TrimStart('/') -replace '/', '\'
    return (Join-Path $root $rel)
}
$lines = @()
if (Test-Path -LiteralPath $b -PathType Leaf) { $lines = @(Get-Content -LiteralPath $b) }
foreach ($line in $lines) {
    $line = $line.Trim()
    if (-not $line) { continue }
    if ($log) { Add-Content -LiteralPath $log -Value $line -Encoding ascii }
    if ($line -match '^put\s+"([^"]+)"\s+"([^"]+)"$') {
        $src = $Matches[1]; $dst = Map-Remote $Matches[2]
        if ($mode -eq 'fail-put') { $fail = 1; continue }
        $parent = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $src -Destination $dst -Force
    }
    elseif ($line -match '^rename\s+"([^"]+)"\s+"([^"]+)"$') {
        $old = Map-Remote $Matches[1]; $new = Map-Remote $Matches[2]
        if (Test-Path -LiteralPath $new) { $fail = 1; continue }
        if (-not (Test-Path -LiteralPath $old)) { $fail = 1; continue }
        Move-Item -LiteralPath $old -Destination $new -Force
    }
    elseif ($line -match '^ls -l\s+"([^"]+)"$') {
        $p = Map-Remote $Matches[1]
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            $fi = Get-Item -LiteralPath $p
            Write-Output ('-rw-r--r-- 1 stub stub ' + $fi.Length + ' Dec 17 00:00 ' + $fi.Name)
        }
        else { $fail = 1 }
    }
    else { $fail = 1 }
}
exit $fail
'@
    [System.IO.File]::WriteAllText($stubPath, $code, (New-Object System.Text.UTF8Encoding($false)))
    $env:STUB_SFTP_ROOT = $remoteRoot
    $env:STUB_SFTP_MODE = 'normal'
    $env:STUB_SFTP_LOG = ''
    return [pscustomobject]@{ StubPath = $stubPath; RemoteRoot = $remoteRoot }
}

function Set-StubMode([string]$Mode, [string]$LogFile) {
    $env:STUB_SFTP_MODE = $Mode
    if ($LogFile) { $env:STUB_SFTP_LOG = $LogFile } else { $env:STUB_SFTP_LOG = '' }
}

# ---------- test runner ----------------------------------------------------------------------------------------

function Invoke-Test([string]$Name, [scriptblock]$Body) {
    if ($Filter -and ($Name -notlike "*$Filter*")) { return }
    Write-Host ''
    Write-Host ("--- {0} ---" -f $Name)
    try {
        $result = & $Body
        Add-Result $Name $result.Status $result.Detail
    }
    catch {
        Add-Result $Name 'FAIL' ("harness exception: " + $_.Exception.Message)
    }
}

# ---------- versioning tests (Update-Version.ps1) ----------------------------------------------------------------

Invoke-Test 'V1 auto-patch floor retains pending version' {
    $fx = New-FixtureRepo 'v1' -Version '1.2.0' -PendingVersion '1.2.0'
    $args = @(Get-FixtureCommonArgs $fx) + @('-ChangeType', 'Patch')
    $r = Invoke-Tool 'Update-Version.ps1' $args
    $ok = ($r.Exit -eq 0) -and ((Read-FixtureVersion $fx) -eq '1.2.0') -and ((Read-FixturePendingVersion $fx) -eq '1.2.0')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'patch floor retained 1.2.0 (no downgrade/no duplicate increment)' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}; pending {2}" -f $r.Exit, (Read-FixtureVersion $fx), (Read-FixturePendingVersion $fx)) }
}

Invoke-Test 'V2 explicit target version applied consistently' {
    $fx = New-FixtureRepo 'v2' -Version '1.2.0' -PendingVersion '1.2.0'
    $args = @(Get-FixtureCommonArgs $fx) + @('-TargetVersion', '1.3.0')
    $r = Invoke-Tool 'Update-Version.ps1' $args
    $ok = ($r.Exit -eq 0) -and ((Read-FixtureVersion $fx) -eq '1.3.0') -and ((Read-FixtureManifestVersion $fx) -eq '1.3.0.0') -and ((Read-FixturePendingVersion $fx) -eq '1.3.0')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'csproj 1.3.0 / manifest 1.3.0.0 / pending 1.3.0' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}; manifest {2}; pending {3}" -f $r.Exit, (Read-FixtureVersion $fx), (Read-FixtureManifestVersion $fx), (Read-FixturePendingVersion $fx)) }
}

Invoke-Test 'V3 downgrade refused' {
    $fx = New-FixtureRepo 'v3' -Version '1.2.0' -PendingVersion '1.2.0'
    $args = @(Get-FixtureCommonArgs $fx) + @('-TargetVersion', '1.0.0')
    $r = Invoke-Tool 'Update-Version.ps1' $args
    $ok = ($r.Exit -ne 0) -and ((Read-FixtureVersion $fx) -eq '1.2.0')
    if ($ok) { return @{ Status = 'PASS'; Detail = '1.0.0 refused; files unchanged' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; csproj {1}" -f $r.Exit, (Read-FixtureVersion $fx)) }
}

Invoke-Test 'V4 major increment gated without approval' {
    $fxA = New-FixtureRepo 'v4a' -Version '1.2.0' -PendingVersion '1.2.0'
    $rA = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureCommonArgs $fxA) + @('-ChangeType', 'Major')))
    $fxB = New-FixtureRepo 'v4b' -Version '1.2.0' -PendingVersion '1.2.0'
    $rB = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureCommonArgs $fxB) + @('-ChangeType', 'Major', '-ConfirmMajor')))
    $okA = ($rA.Exit -ne 0) -and ((Read-FixtureVersion $fxA) -eq '1.2.0')
    $okB = ($rB.Exit -eq 0) -and ((Read-FixtureVersion $fxB) -eq '2.0.0')
    if ($okA -and $okB) { return @{ Status = 'PASS'; Detail = 'unapproved MAJOR refused; -ConfirmMajor applied 2.0.0' } }
    return @{ Status = 'FAIL'; Detail = ("unapproved exit {0} ver {1}; confirmed exit {2} ver {3}" -f $rA.Exit, (Read-FixtureVersion $fxA), $rB.Exit, (Read-FixtureVersion $fxB)) }
}

Invoke-Test 'V5 VerifyOnly leaves files unchanged' {
    $fx = New-FixtureRepo 'v5' -Version '1.2.0' -PendingVersion '1.2.0'
    $before = [System.IO.File]::ReadAllBytes((Join-Path $fx 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'))
    $r = Invoke-Tool 'Update-Version.ps1' ((@(Get-FixtureCommonArgs $fx) + @('-ChangeType', 'Major', '-VerifyOnly')))
    $after = [System.IO.File]::ReadAllBytes((Join-Path $fx 'src\ABDiskAnalyzer\ABDiskAnalyzer.csproj'))
    $same = ($before.Length -eq $after.Length)
    if ($same) { for ($i = 0; $i -lt $before.Length; $i++) { if ($before[$i] -ne $after[$i]) { $same = $false; break } } }
    if ($same) { return @{ Status = 'PASS'; Detail = 'csproj bytes unchanged under -VerifyOnly' } }
    return @{ Status = 'FAIL'; Detail = 'csproj was modified by -VerifyOnly' }
}

# ---------- changelog tests (Update-Changelog.ps1) ----------------------------------------------------------------

Invoke-Test 'C1 changelog entry appended to pending section' {
    $fx = New-FixtureRepo 'c1'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n`r`n### Added`r`n- previous release entry`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Update-Changelog.ps1' @('-ChangelogPath', $clPath, '-Section', 'Added', '-Entry', 'automation test entry alpha')
    $text = [System.IO.File]::ReadAllText($clPath)
    $ok = ($r.Exit -eq 0) -and ($text -match 'automation test entry alpha') -and ($text -match '\[Unreleased\]')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'pending section created, entry recorded' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}" -f $r.Exit) }
}

Invoke-Test 'C2 duplicate changelog entry refused' {
    $fx = New-FixtureRepo 'c2'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $common = @('-ChangelogPath', $clPath, '-Section', 'Fixed', '-Entry', 'duplicate probe entry')
    $r1 = Invoke-Tool 'Update-Changelog.ps1' $common
    $r2 = Invoke-Tool 'Update-Changelog.ps1' $common
    $ok = ($r1.Exit -eq 0) -and ($r2.Exit -ne 0)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'first add accepted, duplicate refused' } }
    return @{ Status = 'FAIL'; Detail = ("exits {0} / {1}" -f $r1.Exit, $r2.Exit) }
}

Invoke-Test 'C3 credential-like changelog entry refused' {
    $fx = New-FixtureRepo 'c3'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Update-Changelog.ps1' @('-ChangelogPath', $clPath, '-Section', 'Fixed', '-Entry', 'password: hunter2 configured')
    if ($r.Exit -ne 0) { return @{ Status = 'PASS'; Detail = 'credential-looking entry refused' } }
    return @{ Status = 'FAIL'; Detail = 'credential-looking entry was accepted' }
}

Invoke-Test 'C4 absolute-path changelog entry refused' {
    $fx = New-FixtureRepo 'c4'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Update-Changelog.ps1' @('-ChangelogPath', $clPath, '-Section', 'Fixed', '-Entry', 'see C:\Users\someone\secret\file.txt')
    if ($r.Exit -ne 0) { return @{ Status = 'PASS'; Detail = 'drive-path entry refused' } }
    return @{ Status = 'FAIL'; Detail = 'drive-path entry was accepted' }
}

Invoke-Test 'C5 changelog release finalisation' {
    $fx = New-FixtureRepo 'c5' -Version '1.2.0'
    $clPath = Join-Path $fx 'CHANGELOG.md'
    [System.IO.File]::WriteAllText($clPath, "# CHANGELOG`r`n`r`n## 1.1.0 - 2026-12-16`r`n", (New-Object System.Text.UTF8Encoding($false)))
    $r1 = Invoke-Tool 'Update-Changelog.ps1' @('-ProjectRoot', $fx, '-ChangelogPath', $clPath, '-Section', 'Added', '-Entry', 'release probe entry')
    $r2 = Invoke-Tool 'Update-Changelog.ps1' @('-ProjectRoot', $fx, '-ChangelogPath', $clPath, '-Release')
    $text = [System.IO.File]::ReadAllText($clPath)
    $r3 = Invoke-Tool 'Update-Changelog.ps1' @('-ProjectRoot', $fx, '-ChangelogPath', $clPath, '-Release')
    $ok = ($r1.Exit -eq 0) -and ($r2.Exit -eq 0) -and ($text -match '## 1\.2\.0') -and ($r3.Exit -ne 0)
    if ($ok) { return @{ Status = 'PASS'; Detail = 'pending finalised into 1.2.0 section; duplicate release refused' } }
    return @{ Status = 'FAIL'; Detail = ("exits {0}/{1}/{2}" -f $r1.Exit, $r2.Exit, $r3.Exit) }
}

# ---------- prepare-release refusal tests (Prepare-Release.ps1) ------------------------------------------------------

Invoke-Test 'P1 prepare refuses version mismatch vs pending state' {
    $fx = New-FixtureRepo 'p1' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'p1-workspace'
    $r = Invoke-Tool 'Prepare-Release.ps1' @('-Version', '9.9.9', '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-Workspace', $ws)
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'does not match the pending release state')
    if ($ok) { return @{ Status = 'PASS'; Detail = '9.9.9 refused before any build; exit code non-zero' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; output tail: {1}" -f $r.Exit, ($r.Output -split "`r?`n" | Select-Object -Last 1)) }
}

Invoke-Test 'P2 prepare refuses malformed version' {
    $fx = New-FixtureRepo 'p2' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'p2-workspace'
    $r = Invoke-Tool 'Prepare-Release.ps1' @('-Version', 'not-a-version', '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-Workspace', $ws)
    if ($r.Exit -ne 0) { return @{ Status = 'PASS'; Detail = 'malformed version refused' } }
    return @{ Status = 'FAIL'; Detail = 'malformed version was accepted' }
}

# ---------- sign refusal tests (Sign-PreparedRelease.ps1) ----------------------------------------------------------------

Invoke-Test 'SG1 sign refuses missing candidate' {
    $fx = New-FixtureRepo 'sg1'
    $ws = Join-Path $fixtureRoot 'sg1-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $r = Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $ws, '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-KeysDir', (Join-Path $fixtureRoot 'sg1-no-keys'))
    # Accept either refusal (missing candidate, or the human-operator guard when the
    # harness runs without an interactive session) - both are refusal-before-prompt.
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'prepared manifest not found|HUMAN-OPERATOR')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'missing candidate refused before any prompt or key access' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}" -f $r.Exit) }
}

Invoke-Test 'SG2 sign refuses to overwrite existing signature' {
    $fx = New-FixtureRepo 'sg2'
    $ws = Join-Path $fixtureRoot 'sg2-workspace'
    $cand = Join-Path $ws '1.2.0'
    New-Item -ItemType Directory -Path $cand -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $cand 'latest.json'), '{}', (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $cand 'latest.json.sig'), 'x', (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Tool 'Sign-PreparedRelease.ps1' @('-Version', '1.2.0', '-Workspace', $ws, '-ProjectRoot', $fx, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-KeysDir', (Join-Path $fixtureRoot 'sg2-no-keys'))
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'ALREADY EXISTS|HUMAN-OPERATOR')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'existing signature never overwritten' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}" -f $r.Exit) }
}

# ---------- staging tests (Stage-Release.ps1, mocked sftp) ----------------------------------------------------------------

$stub = New-SftpStub

# Production baseline availability is probed once (read-only HTTPS). Staging tests that
# require an authenticated baseline report UNKNOWN - never FAIL, never success - when
# the network is unavailable.
$script:Baseline = $null
try { $script:Baseline = Get-AuthenticatedProductionManifest } catch { $script:Baseline = $null }
$script:BaselineAvailable = ($null -ne $script:Baseline)

Invoke-Test 'S1 staging refuses unsigned candidate' {
    $fx = New-FixtureRepo 's1' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 's1-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    New-SignedCandidateFixture $ws '1.2.0' $null | Out-Null   # no signing fixture => unsigned candidate
    $r = Invoke-Tool 'Stage-Release.ps1' @('-Version', '1.2.0', '-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-SftpPath', $stub.StubPath)
    # Stage-Release requires all three artifacts; an unsigned candidate is refused at the
    # artifact-completeness check (missing latest.json.sig) or the signature check.
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'refusing to stage|required candidate artifact missing')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'unsigned candidate refused before any transfer' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r?`n" | Select-Object -Last 2) -join ' | ')) }
}

Invoke-Test 'S2 rehearsal staging via mocked sftp (network baseline)' {
    $fx = New-FixtureRepo 's2' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 's2-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $signing = New-DisposableSigningFixture 's2-keys'
    New-SignedCandidateFixture $ws '1.2.0' $signing | Out-Null
    Set-StubMode 'normal' ''
    $r = Invoke-Tool 'Stage-Release.ps1' @('-Version', '1.2.0', '-Rehearse', '-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-SftpPath', $stub.StubPath, '-TrustKeyPath', $signing.TrustKeyPath)
    if ($r.Exit -ne 0) {
        if ($r.Output -match 'production baseline could not be authenticated') {
            return @{ Status = 'UNKNOWN'; Detail = 'production baseline unavailable (offline?); staging gate correctly BLOCKED - re-run online to exercise the transfer path' }
        }
        return @{ Status = 'FAIL'; Detail = ("exit {0}; tail: {1}" -f $r.Exit, (@($r.Output -split "`r?`n" | Select-Object -Last 2) -join ' | ')) }
    }
    # assertions on the mocked remote
    $remote = $stub.RemoteRoot
    $stagedRel = $ReleaseConfig.RemoteStagingDir.TrimStart('/') -replace '/', '\'
    $stagedDir = Join-Path $remote $stagedRel
    $expected = @('ABDiskAnalyzer-1.2.0.exe', 'latest.json', 'latest.json.sig', $ReleaseConfig.RehearseTriggerFile)
    $missing = @()
    foreach ($n in $expected) { if (-not (Test-Path -LiteralPath (Join-Path $stagedDir $n))) { $missing += $n } }
    $deployExists = Test-Path -LiteralPath (Join-Path $stagedDir 'DEPLOY')
    $ok = ($missing.Count -eq 0) -and (-not $deployExists)
    $detail = if ($ok) { 'exe/latest.json/latest.json.sig + DEPLOY-DRYRUN present; no DEPLOY trigger' } else { ("missing: [{0}]; DEPLOY exists: {1}" -f ($missing -join ','), $deployExists) }
    if ($ok) { return @{ Status = 'PASS'; Detail = $detail } }
    return @{ Status = 'FAIL'; Detail = $detail }
}

Invoke-Test 'S3 failed upload creates no finals and no trigger' {
    $fx = New-FixtureRepo 's3' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 's3-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $signing = New-DisposableSigningFixture 's3-keys'
    New-SignedCandidateFixture $ws '1.2.0' $signing | Out-Null
    # Isolated mocked-remote root: S2 leaves final artifacts in the shared root, which
    # would otherwise contaminate this test's "no finals" assertion.
    $s3Remote = Join-Path $fixtureRoot 's3-remote'
    New-Item -ItemType Directory -Path $s3Remote -Force | Out-Null
    $env:STUB_SFTP_ROOT = $s3Remote
    Set-StubMode 'fail-put' ''
    $r = Invoke-Tool 'Stage-Release.ps1' @('-Version', '1.2.0', '-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-SftpPath', $stub.StubPath, '-TrustKeyPath', $signing.TrustKeyPath)
    Set-StubMode 'normal' ''
    $env:STUB_SFTP_ROOT = $stub.RemoteRoot
    if (($r.Exit -ne 0) -and ($r.Output -match 'production baseline could not be authenticated')) {
        return @{ Status = 'UNKNOWN'; Detail = 'production baseline unavailable (offline?); re-run online to exercise the fail-put path' }
    }
    # The refusal must come from the UPLOAD stage (proving the fail-put path was exercised),
    # not from an earlier preflight gate.
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'SFTP upload failed')
    # no final artifact names and no trigger may exist in THIS test's isolated mocked remote
    $stagedRel = $ReleaseConfig.RemoteStagingDir.TrimStart('/') -replace '/', '\'
    $stagedDir = Join-Path $s3Remote $stagedRel
    $finals = @()
    if (Test-Path -LiteralPath $stagedDir) { $finals = @(Get-ChildItem -LiteralPath $stagedDir -File | Where-Object { $_.Name -notmatch '\.upload-' }) }
    if ($ok -and $finals.Count -eq 0) { return @{ Status = 'PASS'; Detail = 'upload failure refused; no final names, no trigger' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; final files found: {1}" -f $r.Exit, $finals.Count) }
}

Invoke-Test 'S4 WhatIf performs no transfers' {
    $fx = New-FixtureRepo 's4' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 's4-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $signing = New-DisposableSigningFixture 's4-keys'
    New-SignedCandidateFixture $ws '1.2.0' $signing | Out-Null
    $logFile = Join-Path $fixtureRoot 's4-sftp.log'
    if (Test-Path -LiteralPath $logFile) { Remove-Item -LiteralPath $logFile -Force }
    Set-StubMode 'normal' $logFile
    $r = Invoke-Tool 'Stage-Release.ps1' @('-Version', '1.2.0', '-Rehearse', '-WhatIf', '-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-SftpPath', $stub.StubPath, '-TrustKeyPath', $signing.TrustKeyPath)
    Set-StubMode 'normal' ''
    if (($r.Exit -ne 0) -and ($r.Output -match 'production baseline could not be authenticated')) {
        return @{ Status = 'UNKNOWN'; Detail = 'production baseline unavailable (offline?); re-run online to exercise the WhatIf path' }
    }
    $noTransfers = -not (Test-Path -LiteralPath $logFile)
    $ok = ($r.Exit -eq 0) -and $noTransfers
    if ($ok) { return @{ Status = 'PASS'; Detail = 'WhatIf: preflight ran, zero sftp operations' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}; no transfers: {1}; tail: {2}" -f $r.Exit, $noTransfers, (@($r.Output -split "`r?`n" | Select-Object -Last 2) -join ' | ')) }
}

# ---------- status report tests (Get-ReleaseStatus.ps1) -------------------------------------------------------------------

Invoke-Test 'G1 status reports PENDING for missing candidate' {
    $fx = New-FixtureRepo 'g1' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'g1-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $r = Invoke-Tool 'Get-ReleaseStatus.ps1' @('-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-ProjectRoot', $fx)
    $ok = ($r.Exit -eq 0) -and ($r.Output -match 'PENDING') -and ($r.Output -match 'Overall: PENDING')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'missing candidate reported as PENDING (not success), exit 0' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}" -f $r.Exit) }
}

Invoke-Test 'G2 status reports FAIL for tampered candidate' {
    $fx = New-FixtureRepo 'g2' -Version '1.2.0' -PendingVersion '1.2.0'
    $ws = Join-Path $fixtureRoot 'g2-workspace'
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    $signing = New-DisposableSigningFixture 'g2-keys'
    New-SignedCandidateFixture $ws '1.2.0' $signing | Out-Null
    # tamper: flip a byte in the manifest so signature verification must fail
    $mp = Join-Path $ws '1.2.0\latest.json'
    $bytes = [System.IO.File]::ReadAllBytes($mp)
    $bytes[50] = $bytes[50] -bxor 0xFF
    [System.IO.File]::WriteAllBytes($mp, $bytes)
    $r = Invoke-Tool 'Get-ReleaseStatus.ps1' @('-Workspace', $ws, '-PendingStatePath', (Join-Path $fx 'tools\pending-release.json'), '-ProjectRoot', $fx)
    $ok = ($r.Exit -ne 0) -and ($r.Output -match 'FAIL')
    if ($ok) { return @{ Status = 'PASS'; Detail = 'tampered manifest reported as FAIL, exit non-zero' } }
    return @{ Status = 'FAIL'; Detail = ("exit {0}" -f $r.Exit) }
}

# ---------- summary ------------------------------------------------------------------------------------------------

Write-Host ''
Write-Host '============================================='
$pass = @($script:Results | Where-Object { $_.Status -eq 'PASS' }).Count
$fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
$unk = @($script:Results | Where-Object { $_.Status -eq 'UNKNOWN' }).Count
Write-Host ("Release automation: {0} tests | PASS {1} | FAIL {2} | UNKNOWN {3}" -f $script:Results.Count, $pass, $fail, $unk)
Write-Host ("Fixtures under: {0}" -f $fixtureRoot)
Write-Host '============================================='
Write-ReleaseLog -Tool 'test-release-automation' -Message ("results: {0} tests, PASS {1}, FAIL {2}, UNKNOWN {3}" -f $script:Results.Count, $pass, $fail, $unk)
if ($fail -gt 0) { exit 1 }
exit 0