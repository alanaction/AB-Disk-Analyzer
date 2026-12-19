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
      5. The portable ZIP URL is taken from the authenticated manifest's zipDownloadUrl
         field, or (production runs only) from the canonical ZIP URL template - never
         guessed. The URL faces the fail-closed shape contract (HTTPS + approved host,
         no port/userinfo/query/fragment, exact filename pin). The ZIP entry is streamed
         with an enforced UNCOMPRESSED byte cap (decompression-bomb defence) and the
         embedded executable's size + SHA-256 must match the authenticated standalone exe.
         LIMITATION (legacy releases): the v1.2.0 production manifest authenticates the
         EXE, NOT the ZIP; ZIP provenance then rests on the embedded-exe identity check,
         never the manifest (reported PENDING, never claimed). ZIP-ENABLED releases
         (STEP 69B.2) carry the optional authenticated pair zipSha256/zipSize in the
         SIGNED manifest: when present the pair must be complete and well-formed, and the
         downloaded production ZIP must match BOTH values exactly (fail closed). A partial
         pair (exactly one field) is a hard failure.
      6. When a local prepared candidate exists, downloaded hashes are compared against it
         (a production OLDER than the local candidate is reported as PENDING, never FAIL -
         a prepared candidate must not be compared as "wrong" against the old baseline).
      7. The product page is fetched (when reachable) and its <a href> anchors are
         RESOLVED as destinations: a filename merely mentioned in the HTML does not
         count. Both the EXE and ZIP download links are validated.

    This tool NEVER executes anything it downloads, never disables TLS verification, and
    never modifies the production web server. Exit 0 = every executed check passed;
    checks that could not run are reported as NOT RUN / UNKNOWN and never as success.

    -Strict (post-publication verification, Step 69A.1 section 5): every mandatory row
    must report PASS - PENDING / WARNING / NOT RUN / UNKNOWN on a mandatory row escalates
    to FAIL, and the expected version must EQUAL the published version (older AND newer
    are both failures). Managed by the release manager for -Action verify-published.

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

    # Upper bound for the UNCOMPRESSED size of the single ZIP entry (decompression
    # bomb defence). 0 = use -MaxArtifactBytes. Enforced while streaming the entry,
    # never by trusting the archive's declared size alone.
    [long]$MaxEntryBytes = 0,

    # STRICT post-publication verification (Step 69A.1 section 5): production must
    # EQUAL the intended release version; an older OR newer published version is a
    # failure, and every mandatory check must actually run (NOT RUN escalates to
    # FAIL). Managed by the release manager for -Action verify-published.
    [switch]$Strict,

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

# SEAM MODE (Step 69A.1): the automated harness supplies transport seams explicitly.
# Only then are file:/// URLs accepted by the URL guards; production runs leave every
# seam empty and the https/trusted-host contract applies in full.
$script:SeamMode = $PSBoundParameters.ContainsKey('ManifestUrl') -or
                    $PSBoundParameters.ContainsKey('SignatureUrl') -or
                    $PSBoundParameters.ContainsKey('TrustedHosts')

# Mandatory-gate row names: under -Strict these may never report success-adjacent
# statuses (PENDING / WARNING / NOT RUN / UNKNOWN); anything but PASS escalates to
# FAIL so a failed mandatory gate propagates a non-zero exit code (section 3/5).
$script:StrictRows = @(
    'Application identity', 'Version format', 'Expected version match',
    'Download URL (HTTPS + trusted host)', 'Canonical EXE URL match',
    'Manifest sha256 format', 'Manifest fileSize',
    'Executable SHA-256 vs manifest', 'Executable size vs manifest',
    'Executable download verification',
    'ZIP URL contract', 'Portable ZIP verification', 'ZIP structure (single unversioned entry)',
    'ZIP decompression limit', 'ZIP embedded exe size', 'ZIP embedded exe identity',
    'Product page availability', 'Product page download link', 'Product page ZIP download link',
    'Local candidate vs production', 'Local candidate ZIP vs production',
    'Local candidate manifest vs production', 'Local candidate signature vs production'
)

$script:Failures = 0
$script:Checks = 0

function Report([string]$Status, [string]$Check, [string]$Detail) {
    $script:Checks++
    if ($Strict -and ($script:StrictRows -contains $Check) -and ($Status -ne 'PASS')) {
        if ($Status -ne 'FAIL') { $Detail = ("[strict: {0}] {1}" -f $Status, $Detail) }
        $Status = 'FAIL'
    }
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

function Get-ZipEntryStreamingDigest {
    <#
        Streams ONE ZIP entry through SHA-256 while counting the UNCOMPRESSED bytes
        actually read (Step 69A.1 section 4 - decompression-bomb defence). The archive's
        declared sizes are NEVER trusted: the counter enforces the limit DURING the read
        and the digest is finalised only when the entry is fully consumed within it.
        Returns @{ Sha256; Size; OverLimit }.
    #>
    param(
        [Parameter(Mandatory = $true)]$Entry,
        [long]$MaxBytes = 0
    )
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $src = $Entry.Open()
        try {
            $buffer = New-Object byte[] 65536
            $total = [long]0
            while ($true) {
                $read = $src.Read($buffer, 0, $buffer.Length)
                if ($read -le 0) { break }
                $total += $read
                if ($MaxBytes -gt 0 -and $total -gt $MaxBytes) {
                    return @{ Sha256 = ''; Size = $total; OverLimit = $true }
                }
                $null = $sha.TransformBlock($buffer, 0, $read, $null, 0)
            }
        } finally { $src.Dispose() }
        $finalInput = New-Object byte[] 0
        $null = $sha.TransformFinalBlock($finalInput, 0, 0)
        $hex = ($sha.Hash | ForEach-Object { $_.ToString('x2') }) -join ''
        return @{ Sha256 = $hex; Size = $total; OverLimit = $false }
    }
    finally { $sha.Dispose() }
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
            # In SEAM MODE the fixture manifests carry file:/// download URLs; the crypto
            # contract tool only accepts those when explicitly told to (-AllowFileScheme).
            # Production mode never passes the switch, so the https-only rule stays strict.
            $tumArgs = @{
                ManifestPath         = $manifestPath
                SignaturePath        = $sigPath
                TrustKeyPath         = $trustKeyPath
                ExpectedApplication  = $ReleaseConfig.AppName
                TrustedHosts         = $trustedHosts
            }
            if ($script:SeamMode) { $tumArgs['AllowFileScheme'] = $true }
            & (Join-Path $PSScriptRoot 'Test-UpdateManifest.ps1') @tumArgs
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
            # SEAM MODE only: fixture manifests pin file:/// download URLs so the download
            # verification paths execute fully offline. Production mode keeps the strict
            # https + trusted-host rule untouched.
            if (-not $uriOk -and $script:SeamMode -and $u.Scheme -eq 'file') { $uriOk = $true }
        } catch { }
        if ($uriOk) { Report 'PASS' 'Download URL (HTTPS + trusted host)' $dlUrl }
        else { Report 'FAIL' 'Download URL (HTTPS + trusted host)' $dlUrl }

        # Canonical EXE URL contract (Step 69A.1 section 4): the authenticated manifest's
        # EXE download URL must BE the canonical production URL (exact host/path/filename;
        # no port, userinfo, query or fragment). In SEAM MODE the network shape cannot
        # apply to file:/// fixtures, so the exact-filename pin is enforced instead.
        $expectedExeName = '{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, $ver
        $canonicalOk = $false
        $canonicalDetail = ''
        try {
            if ($script:SeamMode) {
                $canonicalOk = Test-ApprovedDownloadUrl -Url $dlUrl -TrustedHosts $trustedHosts -ExpectedFileName $expectedExeName -AllowFileScheme
                $canonicalDetail = 'seam-mode shape contract (exact filename pin)'
            } else {
                $canonicalExeUrl = Get-ReleaseDownloadUrl -Version $ver -Kind Exe
                $canonicalOk = ($dlUrl -ceq $canonicalExeUrl)
                $canonicalDetail = $canonicalExeUrl
            }
        } catch { $canonicalOk = $false; $canonicalDetail = $_.Exception.Message }
        if ($canonicalOk) { Report 'PASS' 'Canonical EXE URL match' $canonicalDetail }
        else { Report 'FAIL' 'Canonical EXE URL match' ("manifest downloadUrl '{0}' does not satisfy the canonical EXE URL contract ({1})" -f $dlUrl, $canonicalDetail) }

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

        # --- 4. Portable ZIP ------------------------------------------------------------------
        # Step 69A.1 section 4. The ZIP URL comes from ONE of two sources, never guessed:
        #   a) the authenticated manifest's zipDownloadUrl field, when present, or
        #   b) PRODUCTION runs only: the canonical portable ZIP URL template
        #      (ReleaseConfiguration.ZipDownloadUrlFormat via the shared URL builder).
        # Both sources face the SAME fail-closed shape contract (Test-ApprovedDownloadUrl:
        # HTTPS + approved host, no port/userinfo/query/fragment, exact filename pin).
        # LIMITATION (do not overstate): the v1.2.0 production update manifest
        # authenticates the EXE only - it does NOT authenticate the ZIP archive itself.
        # ZIP provenance is therefore established by the embedded-executable identity
        # check below (the embedded exe must be byte-identical to the authenticated
        # standalone executable), never claimed from the manifest alone.
        $zipUrl = ''
        $zipUrlOrigin = ''
        try { $zipUrl = [string]$manifest.PSObject.Properties['zipDownloadUrl'].Value } catch { }
        if ($zipUrl) { $zipUrlOrigin = 'manifest zipDownloadUrl field' }
        elseif (-not $script:SeamMode) {
            $zipUrl = Get-ReleaseDownloadUrl -Version $ver -Kind Zip
            $zipUrlOrigin = 'canonical ZIP URL template'
        }
        $expectedZipName = '{0}-{1}-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName, $ver
        $zipShapeOk = Test-ApprovedDownloadUrl -Url $zipUrl -TrustedHosts $trustedHosts -ExpectedFileName $expectedZipName -AllowFileScheme:$script:SeamMode
        # Step 69A.2 section 3: in PRODUCTION mode a ZIP URL supplied through the
        # manifest must BE the canonical production ZIP URL (exact string match),
        # never merely a well-shaped URL on an approved host or path.
        $zipCanonicalOk = $true
        $zipCanonicalDetail = ''
        if ($zipUrl -and -not $script:SeamMode) {
            $canonicalZipUrl = Get-ReleaseDownloadUrl -Version $ver -Kind Zip
            if ($zipUrl -cne $canonicalZipUrl) {
                $zipCanonicalOk = $false
                $zipCanonicalDetail = ("manifest zipDownloadUrl '{0}' is not the canonical ZIP URL '{1}'" -f $zipUrl, $canonicalZipUrl)
            }
        }
        $zipPath = Join-Path $tmp 'downloaded-win-x64.zip'
        $entryCap = if ($MaxEntryBytes -gt 0) { $MaxEntryBytes } else { $MaxArtifactBytes }
        $downloadedZipSha = ''
        if ($zipUrl) {
            if (-not $zipShapeOk -or -not $zipCanonicalOk) {
                $zipFailDetail = ("'{0}' does not satisfy the ZIP URL contract (expected filename '{1}'; origin: {2})" -f $zipUrl, $expectedZipName, $zipUrlOrigin)
                if (-not $zipCanonicalOk) { $zipFailDetail += '; ' + $zipCanonicalDetail }
                Report 'FAIL' 'ZIP URL contract' $zipFailDetail
                Report 'NOT RUN' 'Portable ZIP verification' 'ZIP URL failed the shape/canonical contract - nothing fetched'
            } elseif (-not $exeHashOk) {
                Report 'NOT RUN' 'Portable ZIP verification' 'executable download verification failed'
            } else {
                try {
                    $null = Invoke-Fetch $zipUrl $zipPath $MaxArtifactBytes 'ZIP'
                    $downloadedZipSha = Get-Sha256Hex $zipPath
                    Report 'PASS' 'Portable ZIP availability' ("{0} (origin: {1})" -f $zipUrl, $zipUrlOrigin)
                    Add-Type -AssemblyName System.IO.Compression.FileSystem
                    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
                    try {
                        $entries = @($zip.Entries | Where-Object { -not $_.FullName.EndsWith('/') })
                        if ($entries.Count -eq 1 -and $entries[0].FullName -eq 'ABDiskAnalyzer.exe') {
                            Report 'PASS' 'ZIP structure (single unversioned entry)' 'ABDiskAnalyzer.exe'
                            $digest = Get-ZipEntryStreamingDigest -Entry $entries[0] -MaxBytes $entryCap
                            if ($digest.OverLimit) {
                                Report 'FAIL' 'ZIP decompression limit' ("entry '{0}' exceeded the {1}-byte uncompressed limit" -f $entries[0].FullName, $entryCap)
                                Report 'FAIL' 'Portable ZIP verification' 'decompression limit exceeded - archive not trusted further'
                            } else {
                                Report 'PASS' 'ZIP decompression limit' ("{0} uncompressed bytes read within the {1}-byte limit" -f $digest.Size, $entryCap)
                                $standaloneSha = Get-Sha256Hex $exePath
                                $standaloneSize = (Get-Item -LiteralPath $exePath).Length
                                if ($digest.Size -eq $standaloneSize) { Report 'PASS' 'ZIP embedded exe size' ("{0}" -f $digest.Size) }
                                else { Report 'FAIL' 'ZIP embedded exe size' ("embedded={0} standalone={1}" -f $digest.Size, $standaloneSize) }
                                if ($digest.Sha256 -eq $standaloneSha) { Report 'PASS' 'ZIP embedded exe identity' 'byte-identical to the authenticated standalone executable' }
                                else { Report 'FAIL' 'ZIP embedded exe identity' ("embedded={0} standalone={1}" -f $digest.Sha256, $standaloneSha) }
                            }
                        } else {
                            Report 'FAIL' 'ZIP structure (single unversioned entry)' (("{0} entr(ies): {1}" -f $entries.Count, (@($entries | ForEach-Object { $_.FullName }) -join ',')))
                        }
                    } finally { $zip.Dispose() }
                } catch {
                    Report 'FAIL' 'Portable ZIP verification' $_.Exception.Message
                }
            }
        } else {
            Report 'NOT RUN' 'Portable ZIP verification' 'ZIP URL not published in manifest (the v1.2.0 production manifest authenticates the EXE, not the ZIP)'
        }

        # --- 4b. Authenticated portable ZIP metadata (STEP 69B.2 section 4) ------------------
        # ZIP-enabled signed manifests carry the OPTIONAL authenticated pair
        # zipSha256/zipSize (the detached signature covers the complete manifest
        # bytes, so both fields are authenticated before ANY of this runs). Rules:
        #   - the pair is all-or-nothing: exactly one field present is a FAIL;
        #   - both present: zipSha256 must be 64 hex, zipSize a positive integer,
        #     and the DOWNLOADED production ZIP must match BOTH exactly (fail closed);
        #   - absent: legacy release authenticating the EXE only - reported as such,
        #     ZIP provenance then rests on the embedded-exe identity check above.
        $zipShaField = $null
        $zipSizeField = $null
        if ($manifest.PSObject.Properties['zipSha256']) { $zipShaField = [string]$manifest.zipSha256 }
        if ($manifest.PSObject.Properties['zipSize']) { $zipSizeField = [string]$manifest.zipSize }
        if (($null -eq $zipShaField) -xor ($null -eq $zipSizeField)) {
            Report 'FAIL' 'Authenticated ZIP metadata pair' 'manifest carries only ONE of zipSha256/zipSize - partial authenticated metadata is refused'
        } elseif ($null -ne $zipShaField) {
            $pairOk = $true
            if ($zipShaField -notmatch '^[0-9a-fA-F]{64}$') {
                Report 'FAIL' 'Authenticated ZIP metadata format' ("manifest zipSha256 '{0}' is not 64 hex characters" -f $zipShaField)
                $pairOk = $false
            } else {
                Report 'PASS' 'Authenticated ZIP metadata format' ("zipSha256 present (64 hex); zipSize={0}" -f $zipSizeField)
            }
            $zipSizeVal = [long]0
            if (-not [long]::TryParse($zipSizeField, [ref]$zipSizeVal) -or $zipSizeVal -le 0) {
                Report 'FAIL' 'Authenticated ZIP metadata format' ("manifest zipSize '{0}' is not a positive integer" -f $zipSizeField)
                $pairOk = $false
            }
            if ($pairOk) {
                if (-not $downloadedZipSha) {
                    Report 'NOT RUN' 'Authenticated ZIP hash vs manifest' 'manifest authenticates the ZIP but no production ZIP was fetched (ZIP URL contract failed or absent)'
                } elseif ($downloadedZipSha -eq $zipShaField) {
                    Report 'PASS' 'Authenticated ZIP hash vs manifest' $zipShaField
                } else {
                    Report 'FAIL' 'Authenticated ZIP hash vs manifest' ("manifest={0} downloaded={1}" -f $zipShaField, $downloadedZipSha)
                }
                $zipFileSize = if (Test-Path -LiteralPath $zipPath) { (Get-Item -LiteralPath $zipPath).Length } else { -1 }
                if ($zipFileSize -lt 0) {
                    Report 'NOT RUN' 'Authenticated ZIP size vs manifest' 'production ZIP was not downloaded'
                } elseif ($zipFileSize -eq $zipSizeVal) {
                    Report 'PASS' 'Authenticated ZIP size vs manifest' ("{0}" -f $zipFileSize)
                } else {
                    Report 'FAIL' 'Authenticated ZIP size vs manifest' ("manifest={0} downloaded={1}" -f $zipSizeVal, $zipFileSize)
                }
            }
        } else {
            Report 'PENDING' 'Authenticated ZIP metadata' 'manifest carries no zipSha256/zipSize pair (legacy release - ZIP provenance rests on the embedded-exe identity check, never claimed from the manifest)'
        }

        # --- 5. Local candidate comparison (when a candidate exists) --------------------------
        # Step 69A.2 section 3: under -Strict ALL FOUR candidate evidence pieces
        # (executable, portable ZIP, manifest, detached signature) are MANDATORY -
        # missing evidence escalates to FAIL (StrictRows) and must never silently
        # result in successful verification. Outside -Strict the rows stay diagnostic.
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
            # ZIP transport integrity vs the approved local candidate (Step 69A.1 section 4).
            # NOTE: this compares the DOWNLOADED production ZIP with the local candidate;
            # it does NOT authenticate the ZIP archive itself (the v1.2.0 manifest does not).
            $localZip = Join-Path $candDir ('{0}-{1}-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName, $ver)
            if (Test-Path -LiteralPath $localZip) {
                $localZipSha = Get-Sha256Hex $localZip
                if ($downloadedZipSha) {
                    if ($localZipSha -eq $downloadedZipSha) { Report 'PASS' 'Local candidate ZIP vs production' 'downloaded production ZIP matches the local candidate' }
                    else { Report 'WARNING' 'Local candidate ZIP vs production' ("local candidate ZIP differs from the downloaded production ZIP ({0} vs {1})" -f $localZipSha, $downloadedZipSha) }
                } else { Report 'NOT RUN' 'Local candidate ZIP vs production' 'production ZIP was not downloaded' }
            } else { Report 'NOT RUN' 'Local candidate ZIP vs production' 'candidate ZIP not present' }
            # Step 69A.2 section 3: byte-for-byte SHA-256 comparison of the
            # candidate's update manifest and detached signature against the
            # DOWNLOADED production bytes. A different-but-validly-signed manifest
            # for the same version is therefore caught, not just accepted.
            $localManifestFile = Join-Path $candDir 'latest.json'
            if (Test-Path -LiteralPath $localManifestFile) {
                $localManifestSha = Get-Sha256Hex $localManifestFile
                $prodManifestSha = Get-Sha256Hex $manifestPath
                if ($localManifestSha -eq $prodManifestSha) { Report 'PASS' 'Local candidate manifest vs production' 'candidate latest.json is byte-identical to the authenticated production manifest' }
                else { Report 'WARNING' 'Local candidate manifest vs production' ("candidate latest.json differs from the production manifest ({0} vs {1})" -f $localManifestSha, $prodManifestSha) }
            } else { Report 'NOT RUN' 'Local candidate manifest vs production' 'candidate latest.json not present' }
            $localSigFile = Join-Path $candDir 'latest.json.sig'
            if (Test-Path -LiteralPath $localSigFile) {
                $localSigSha = Get-Sha256Hex $localSigFile
                $prodSigSha = Get-Sha256Hex $sigPath
                if ($localSigSha -eq $prodSigSha) { Report 'PASS' 'Local candidate signature vs production' 'candidate latest.json.sig is byte-identical to the production detached signature' }
                else { Report 'WARNING' 'Local candidate signature vs production' ("candidate latest.json.sig differs from the production signature ({0} vs {1})" -f $localSigSha, $prodSigSha) }
            } else { Report 'NOT RUN' 'Local candidate signature vs production' 'candidate latest.json.sig not present' }
        } else {
            # No prepared candidate: under -Strict every mandatory candidate row
            # escalates to FAIL (StrictRows) - missing evidence is never success.
            Report 'NOT RUN' 'Local candidate vs production' 'no prepared candidate found'
            Report 'NOT RUN' 'Local candidate ZIP vs production' 'no prepared candidate found'
            Report 'NOT RUN' 'Local candidate manifest vs production' 'no prepared candidate found'
            Report 'NOT RUN' 'Local candidate signature vs production' 'no prepared candidate found'
        }
    } else {
        Report 'NOT RUN' 'Manifest contract checks' 'manifest not authenticated'
    }

    # --- 6. Product page ---------------------------------------------------------------------
    # Destination-based link validation (Step 69A.1 section 5): a filename merely
    # MENTIONED anywhere in the HTML does not count. An <a href> anchor must RESOLVE
    # (relative to the page URL) to the expected download destination on an accepted
    # scheme/host. Both the EXE and the portable ZIP links are validated; under -Strict
    # a missing link escalates to FAIL (mandatory gate) instead of WARNING.
    if ($productPageUrl) {
        try {
            $pagePath = Join-Path $tmp 'page.html'
            $null = Invoke-Fetch $productPageUrl $pagePath ([long]4194304) 'product page'
            $html = [System.IO.File]::ReadAllText($pagePath)
            $pageVer = [string]($manifest.version)
            $exeName = '{0}-{1}.exe' -f $ReleaseConfig.ExecutableBaseName, $pageVer
            $zipName = '{0}-{1}-win-x64.zip' -f $ReleaseConfig.ExecutableBaseName, $pageVer
            $baseUri = New-Object System.Uri($productPageUrl)
            $exeLinkOk = $false
            $zipLinkOk = $false
            # Step 69A.2 section 3: destination-exact validation. A filename occurrence
            # alone never counts. Production mode requires EXACT equality with the
            # canonical EXE/ZIP download URLs (wrong directory, wrong host, port,
            # userinfo, query or fragment all fail closed). Seam mode (offline harness)
            # requires the approved 'disk-analyzer' directory plus the exact filename.
            # Relative hrefs are resolved against the approved product-page URL first.
            $canonicalExeUrl = ''
            $canonicalZipUrl = ''
            if (-not $script:SeamMode) {
                $canonicalExeUrl = Get-ReleaseDownloadUrl -Version $pageVer -Kind Exe
                $canonicalZipUrl = Get-ReleaseDownloadUrl -Version $pageVer -Kind Zip
            }
            foreach ($m in [regex]::Matches($html, '(?i)<a\b[^>]*?\bhref\s*=\s*"([^"]*)"')) {
                $href = $m.Groups[1].Value
                if (-not $href) { continue }
                $dest = $null
                try { $dest = New-Object System.Uri($baseUri, $href) } catch { continue }
                # Reject credentials, query strings, fragments and non-default ports outright.
                if ($dest.UserInfo -or $dest.Query -or $dest.Fragment -or (-not $dest.IsDefaultPort)) { continue }
                $schemeOk = ($dest.Scheme -eq 'file' -and $script:SeamMode) -or
                            ($dest.Scheme -eq 'https' -and ($trustedHosts -contains $dest.Host))
                if (-not $schemeOk) { continue }
                if ($script:SeamMode) {
                    $segs = @($dest.AbsolutePath.Split('/') | Where-Object { $_ })
                    if ($segs.Count -lt 2 -or $segs[$segs.Count - 2] -ne 'disk-analyzer') { continue }
                    if ($segs[$segs.Count - 1] -ceq $exeName) { $exeLinkOk = $true }
                    elseif ($segs[$segs.Count - 1] -ceq $zipName) { $zipLinkOk = $true }
                } else {
                    if ($canonicalExeUrl -and ($dest.AbsoluteUri -ceq $canonicalExeUrl)) { $exeLinkOk = $true }
                    elseif ($canonicalZipUrl -and ($dest.AbsoluteUri -ceq $canonicalZipUrl)) { $zipLinkOk = $true }
                }
            }
            if ($exeLinkOk) { Report 'PASS' 'Product page download link' ("an <a href> resolves to {0}" -f $exeName) }
            else { Report 'WARNING' 'Product page download link' ("page fetched but no link resolves to {0}" -f $exeName) }
            if ($zipLinkOk) { Report 'PASS' 'Product page ZIP download link' ("an <a href> resolves to {0}" -f $zipName) }
            else { Report 'WARNING' 'Product page ZIP download link' ("page fetched but no link resolves to {0}" -f $zipName) }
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