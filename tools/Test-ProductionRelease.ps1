<#
.SYNOPSIS
    Read-only HTTPS verification of the PUBLISHED production release for AB Disk Analyzer.

.DESCRIPTION
    Verifies the live production update channel without mutating anything:
      1. Production manifest + detached signature are fetched over the configured URLs
         (HTTPS in production; file:/// seams are used ONLY by the automated test harness).
      2. The RSA-PSS signature is verified with the APPROVED production public trust key
         BEFORE any manifest field is trusted (delegated to Test-UpdateManifest.ps1 - the
         single crypto contract).
      3. Manifest contract fields are validated (application identity, version format,
         download URL host/trust, sizes, hashes).
      4. The executable named by the manifest is downloaded (size-capped) and its
         SHA-256/size are compared against the manifest's declared values.
      5. If the manifest declares a portable ZIP download URL, the ZIP is fetched and its
         structure checked (exactly one entry: ABDiskAnalyzer.exe) and the embedded exe
         compared byte-for-byte with the standalone exe.
      6. When a local prepared candidate exists, downloaded hashes are compared against it
         (a production OLDER than the local candidate is reported as PENDING, never FAIL -
         a prepared candidate must not be compared as "wrong" against the old baseline).
      7. The product page is fetched (when reachable) and checked for the expected
         download link.

    This tool NEVER executes anything it downloads, never disables TLS verification, and
    never modifies the production web server. Exit 0 = every executed check passed;
    checks that could not run are reported as NOT RUN / UNKNOWN and never as success.

    Vocabulary: PASS / FAIL / WARNING / PENDING / NOT RUN / UNKNOWN / NOT APPLICABLE.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ProductionRelease.ps1

.EXAMPLE
    # Automated test harness mock (disposable fixture over file:///):
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Test-ProductionRelease.ps1 `
        -ManifestUrl 'file:///.../latest.json' -SignatureUrl 'file:///.../latest.json.sig' `
        -TrustKeyPath <fixture trust key> -ExpectedVersion 1.2.1
#>
[CmdletBinding()]
param(
    # Expected production version. Empty = report whatever is published (no version gate).
    [string]$ExpectedVersion = '',

    # Transport seams. PRODUCTION runs must leave these empty (approved URLs from
    # ReleaseConfiguration are used). The automated test harness points them at
    # file:/// fixtures served from disposable temp directories.
    [string]$ManifestUrl = '',
    [string]$SignatureUrl = '',
    [string]$ProductPageUrl = '',

    # Trust key seam (empty = the approved production trust key location).
    [string]$TrustKeyPath = '',

    # Trusted-hosts seam (empty = the approved production trusted hosts). Used ONLY by
    # the automated test harness to exercise the HTTPS/trust contract rows offline.
    [string[]]$TrustedHosts = @(),

    # Local prepared candidate directory to compare against (empty = derive from
    # the deployment workspace + pending version; pass '' explicitly to skip).
    [string]$CandidateDir = '',

    [int]$TimeoutSec = 30,
    [long]$MaxManifestBytes = 65536,
    [long]$MaxArtifactBytes = 536870912,

    [string]$ProjectRoot = ''
)

$ErrorActionPreference = 'Stop'

$script:ToolsDir = $PSScriptRoot
if ($ProjectRoot) { $script:RepoRoot = [System.IO.Path]::GetFullPath($ProjectRoot) }
else { $script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..')) }
. (Join-Path $PSScriptRoot 'ReleaseConfiguration.ps1')

$manifestUrl    = if ($ManifestUrl)    { $ManifestUrl }    else { $ReleaseConfig.ProductionManifestUrl }
$signatureUrl   = if ($SignatureUrl)   { $SignatureUrl }   else { $ReleaseConfig.ProductionSignatureUrl }
$trustKeyPath   = if ($TrustKeyPath)   { $TrustKeyPath }   else { $ReleaseConfig.TrustKeyPath }
$trustedHosts   = if ($TrustedHosts -and $TrustedHosts.Count -gt 0) { $TrustedHosts } else { $ReleaseConfig.TrustedHosts }
$productPageUrl = if ($ProductPageUrl) { $ProductPageUrl }  else { '' }

$script:Failures = 0
$script:Checks = 0

function Report([string]$Status, [string]$Check, [string]$Detail) {
    $script:Checks++
    $color = 'White'
    switch ($Status) {
        'PASS'    { $color = 'Green' }
        'FAIL'    { $color = 'Red'; $script:Failures++ }
        'WARNING' { $color = 'Yellow' }
        { $_ -in @('PENDING','NOT RUN') } { $color = 'Yellow' }
        'UNKNOWN' { $color = 'Gray' }
    }
    Write-Host ("  {0,-9} {1,-38} {2}" -f $Status, $Check, $Detail) -ForegroundColor $color
}

function Invoke-Fetch([string]$Url, [string]$OutPath, [long]$MaxBytes, [string]$What) {
    # TLS verification is NEVER disabled. Size-capped read: download to a temp file,
    # then enforce the contract limit before anything parses it.
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch { }
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $OutPath -TimeoutSec $TimeoutSec
    $len = (Get-Item -LiteralPath $OutPath).Length
    if ($len -gt $MaxBytes) { throw ("{0} exceeds the {1}-byte limit (actual {2} bytes)" -f $What, $MaxBytes, $len) }
    return $len
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('abda-prodverify-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$exitCode = 1

try {
    Write-Host 'Production release verification (READ-ONLY)' -ForegroundColor Cyan

    # --- 1. Transport + authentication -------------------------------------------------
    $manifestPath = Join-Path $tmp 'latest.json'
    $sigPath = Join-Path $tmp 'latest.json.sig'
    $transportOk = $false
    try {
        $null = Invoke-Fetch $manifestUrl $manifestPath $MaxManifestBytes 'manifest'
        $null = Invoke-Fetch $signatureUrl $sigPath ([long]65536) 'signature'
        $transportOk = $true
        Report 'PASS' 'Transport (manifest + signature)' ("fetched {0}" -f $manifestUrl)
    } catch {
        Report 'FAIL' 'Transport (manifest + signature)' $_.Exception.Message
    }

    $manifest = $null
    if ($transportOk) {
        # Signature verification BEFORE any field is trusted - one crypto contract tool.
        $code = 1
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            & (Join-Path $PSScriptRoot 'Test-UpdateManifest.ps1') -ManifestPath $manifestPath -SignaturePath $sigPath -TrustKeyPath $trustKeyPath -ExpectedApplication $ReleaseConfig.AppName -TrustedHosts $trustedHosts
            $code = $LASTEXITCODE
        } finally { $ErrorActionPreference = $prevEap }
        if ($code -eq 0) {
            Report 'PASS' 'Signature (RSA-PSS, approved key)' 'manifest authenticated before field trust'
            try { $manifest = ([System.IO.File]::ReadAllText($manifestPath)) | ConvertFrom-Json }
            catch { Report 'FAIL' 'Manifest JSON' $_.Exception.Message }
        } else {
            Report 'FAIL' 'Signature (RSA-PSS, approved key)' 'authentication failed - no manifest field is trusted'
        }
    } else {
        Report 'NOT RUN' 'Signature (RSA-PSS, approved key)' 'transport failed'
    }

    # --- 2. Manifest contract -----------------------------------------------------------
    if ($manifest) {
        $app = [string]$manifest.application
        $ver = [string]$manifest.version
        if ($app -eq $ReleaseConfig.AppName) { Report 'PASS' 'Application identity' $app }
        else { Report 'FAIL' 'Application identity' ("expected '{0}', got '{1}'" -f $ReleaseConfig.AppName, $app) }

        if (Test-ReleaseVersionFormat -Version $ver) { Report 'PASS' 'Version format' $ver }
        else { Report 'FAIL' 'Version format' $ver }

        if ($ExpectedVersion) {
            if ($ver -eq $ExpectedVersion) { Report 'PASS' 'Expected version match' $ver }
            else {
                $st = 'FAIL'
                # A production baseline OLDER than the local pending/candidate version is
                # expected during the preparation window - report PENDING, never FAIL.
                try {
                    if ((Compare-ReleaseVersion -Left $ver -Right $ExpectedVersion) -lt 0) { $st = 'PENDING' }
                } catch { }
                Report $st 'Expected version match' ("production={0} expected={1}" -f $ver, $ExpectedVersion)
            }
        } else { Report 'NOT RUN' 'Expected version match' 'no -ExpectedVersion supplied' }

        $dlUrl = [string]$manifest.downloadUrl
        $uriOk = $false
        try {
            $u = [Uri]$dlUrl
            if ($u.Scheme -eq 'https' -and $trustedHosts -contains $u.Host) { $uriOk = $true }
        } catch { }
        if ($uriOk) { Report 'PASS' 'Download URL (HTTPS + trusted host)' $dlUrl }
        else { Report 'FAIL' 'Download URL (HTTPS + trusted host)' $dlUrl }

        $declaredSha = [string]$manifest.sha256
        $declaredSize = [long]$manifest.fileSize
        if ($declaredSha -match '^[0-9a-f]{64}$') { Report 'PASS' 'Manifest sha256 format' $declaredSha }
        else { Report 'FAIL' 'Manifest sha256 format' $declaredSha }
        if ($declaredSize -gt 0) { Report 'PASS' 'Manifest fileSize' ("{0}" -f $declaredSize) }
        else { Report 'FAIL' 'Manifest fileSize' ("{0}" -f $declaredSize) }

        # --- 3. Executable download verification ------------------------------------------
        $exePath = Join-Path $tmp 'downloaded.exe'
        $exeHashOk = $false
        if ($uriOk -and $transportOk) {
            try {
                $dlBytes = Invoke-Fetch $dlUrl $exePath $MaxArtifactBytes 'executable'
                $actualSha = Get-Sha256Hex $exePath
                $actualSize = (Get-Item -LiteralPath $exePath).Length
                if ($actualSha -eq $declaredSha) { Report 'PASS' 'Executable SHA-256 vs manifest' $actualSha; $exeHashOk = $true }
                else { Report 'FAIL' 'Executable SHA-256 vs manifest' ("manifest={0} downloaded={1}" -f $declaredSha, $actualSha) }
                if ($actualSize -eq $declaredSize) { Report 'PASS' 'Executable size vs manifest' ("{0}" -f $actualSize) }
                else { Report 'FAIL' 'Executable size vs manifest' ("manifest={0} downloaded={1}" -f $declaredSize, $actualSize) }
            } catch {
                Report 'FAIL' 'Executable download verification' $_.Exception.Message
            }
        } else { Report 'NOT RUN' 'Executable download verification' 'prerequisites failed' }

        # --- 4. Portable ZIP (when the manifest declares one) -------------------------------
        $zipUrl = ''
        try { $zipUrl = [string]$manifest.PSObject.Properties['zipDownloadUrl'].Value } catch { }
        if (-not $zipUrl) {
            # Derive from the download URL pattern if it contains a {version}-style token.
            try { $zipUrl = ($ReleaseConfig.DownloadUrlFormat -replace '\{0\}', [regex]::Escape($ver)) } catch { }
        }
        $zipPath = Join-Path $tmp 'downloaded-win-x64.zip'
        if ($zipUrl -and $zipUrl -match '^https://' -and $exeHashOk) {
            try {
                $null = Invoke-Fetch $zipUrl $zipPath $MaxArtifactBytes 'ZIP'
                Report 'PASS' 'Portable ZIP availability' $zipUrl
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
                try {
                    $entries = @($zip.Entries)
                    if ($entries.Count -eq 1 -and $entries[0].FullName -eq 'ABDiskAnalyzer.exe') {
                        Report 'PASS' 'ZIP structure (single unversioned entry)' 'ABDiskAnalyzer.exe'
                        $entryStream = $entries[0].Open()
                        $ms = New-Object System.IO.MemoryStream
                        $entryStream.CopyTo($ms)
                        $entryStream.Dispose()
                        $sha = [System.Security.Cryptography.SHA256]::Create()
                        try { $embeddedSha = ($sha.ComputeHash($ms.ToArray()) | ForEach-Object { $_.ToString('x2') }) -join '' }
                        finally { $sha.Dispose() }
                        $ms.Dispose()
                        $standaloneSha = Get-Sha256Hex $exePath
                        if ($embeddedSha -eq $standaloneSha) { Report 'PASS' 'ZIP embedded exe identity' 'byte-identical to standalone executable' }
                        else { Report 'FAIL' 'ZIP embedded exe identity' ("embedded={0} standalone={1}" -f $embeddedSha, $standaloneSha) }
                    } else {
                        Report 'FAIL' 'ZIP structure' (("{0} entr(ies): {1}" -f $entries.Count, (@($entries | ForEach-Object { $_.FullName }) -join ',')))
                    }
                } finally { $zip.Dispose() }
            } catch {
                Report 'FAIL' 'Portable ZIP verification' $_.Exception.Message
            }
        } else {
            Report 'NOT RUN' 'Portable ZIP verification' 'ZIP URL not published in manifest (v1.2.0 contract authenticates the EXE only)'
        }

        # --- 5. Local candidate comparison (when a candidate exists) --------------------------
        $candDir = $CandidateDir
        if (-not $candDir) {
            try {
                $state = Read-PendingReleaseState -StatePath $ReleaseConfig.PendingStatePath
                if ($state.pendingVersion) {
                    $c = Join-Path $ReleaseConfig.DeploymentWorkspace $state.pendingVersion
                    if (Test-Path -LiteralPath $c) { $candDir = $c }
                }
            } catch { }
        }
        if ($candDir -and (Test-Path -LiteralPath $candDir)) {
            $localExe = Join-Path $candDir ('{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, $ver)
            if (Test-Path -LiteralPath $localExe) {
                $localSha = Get-Sha256Hex $localExe
                if ($exeHashOk -and ($localSha -eq $declaredSha)) { Report 'PASS' 'Local candidate vs production' 'downloaded executable matches the local candidate' }
                elseif (-not $exeHashOk) { Report 'UNKNOWN' 'Local candidate vs production' 'executable download verification failed' }
                else { Report 'WARNING' 'Local candidate vs production' ("local candidate hash differs from published production ({0} vs {1})" -f $localSha, $declaredSha) }
            } else { Report 'NOT RUN' 'Local candidate vs production' 'candidate exe not present' }
        } else { Report 'NOT RUN' 'Local candidate comparison' 'no prepared candidate found' }
    } else {
        Report 'NOT RUN' 'Manifest contract checks' 'manifest not authenticated'
    }

    # --- 6. Product page -----------------------------------------------------------------
    if ($productPageUrl) {
        try {
            $pagePath = Join-Path $tmp 'page.html'
            $null = Invoke-Fetch $productPageUrl $pagePath ([long]4194304) 'product page'
            $html = [System.IO.File]::ReadAllText($pagePath)
            $exeName = '{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, ([string]($manifest.version))
            if ($html.Contains($exeName)) { Report 'PASS' 'Product page download link' $exeName }
            else { Report 'WARNING' 'Product page download link' ("page fetched but does not reference {0}" -f $exeName) }
        } catch { Report 'FAIL' 'Product page availability' $_.Exception.Message }
    } else { Report 'NOT RUN' 'Product page availability' 'no -ProductPageUrl supplied' }

    Write-Host ''
    if ($script:Failures -eq 0) {
        Write-Host ("Production verification: {0} checks, 0 FAIL. Verified facts above are exactly what was observed." -f $script:Checks) -ForegroundColor Green
        $exitCode = 0
    } else {
        Write-Host ("Production verification: {0} checks, {1} FAIL." -f $script:Checks, $script:Failures) -ForegroundColor Red
        $exitCode = 1
    }
}
finally {
    try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

exit $exitCode