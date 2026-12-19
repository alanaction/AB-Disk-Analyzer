<#
.SYNOPSIS
    Verifies an update manifest signature and validates its fields before publishing.

.DESCRIPTION
    Checks, in order (fail-fast, no insecure fallbacks):
      1. The detached signature verifies (RSA-PSS / SHA-256) over the EXACT raw
         bytes of the manifest, using the PUBLIC trust key.
      2. The manifest parses as JSON with the expected server contract fields.
      3. Field-level rules: version format, application identity, 64-hex sha256,
         positive fileSize, HTTPS download/release-notes URLs on trusted hosts,
         changelog as plain text (<= 200 entries).

    Exit code 0 = all checks passed; non-zero = failure.

.EXAMPLE
    .\tools\Test-UpdateManifest.ps1 -ManifestPath .\latest.json -SignaturePath .\latest.json.sig `
        -TrustKeyPath .\update-trust-key.xml
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ManifestPath,

    [Parameter(Mandatory = $true)]
    [string]$SignaturePath,

    [Parameter(Mandatory = $true)]
    [string]$TrustKeyPath,

    [string]$ExpectedApplication = 'AB Disk Analyzer',

    [string[]]$TrustedHosts = @('abservers.com'),

    # SEAM-ONLY switch (Step 69A.1): allows file:/// URLs for downloadUrl /
    # releaseNotesUrl so the automated test harness can exercise the full contract
    # offline. Defaults to OFF; production callers must never pass it.
    [switch]$AllowFileScheme,

    # STEP 69B.2: when supplied, the manifest's OPTIONAL authenticated ZIP fields
    # (zipSha256/zipSize) are cross-checked against the ACTUAL final archive bytes.
    # A manifest carrying the ZIP pair without this cross-check still passes the
    # field rules (legacy signed releases remain valid); with -ZipPath the bytes
    # must match exactly, and a PARTIAL pair is always refused.
    [string]$ZipPath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'UpdateSigningCommon.ps1')

$failures = New-Object System.Collections.Generic.List[string]

# ---------- 1. Signature verification ----------

if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { throw "Manifest not found: $ManifestPath" }
if (-not (Test-Path -LiteralPath $SignaturePath -PathType Leaf)) { throw "Signature not found: $SignaturePath" }
if (-not (Test-Path -LiteralPath $TrustKeyPath -PathType Leaf)) { throw "Trust key not found: $TrustKeyPath" }

try {
    [xml]$trust = [System.IO.File]::ReadAllText($TrustKeyPath)
    $spkiBase64 = $trust.UpdateTrustKey.PublicKey
    if ([string]::IsNullOrWhiteSpace($spkiBase64)) { throw 'Trust key file contains no public key.' }
    $spki = [Convert]::FromBase64String(($spkiBase64 -replace '\s', ''))

    $manifestBytes = [System.IO.File]::ReadAllBytes($ManifestPath)
    $sigText = [System.IO.File]::ReadAllText($SignaturePath)
    $sigBytes = [Convert]::FromBase64String(($sigText -replace '\s', ''))

    # Windows PowerShell 5.1 / .NET Framework: [RSA]::Create() returns the CAPI-based
    # RSACryptoServiceProvider (rejects PSS padding) and RSA.ImportSubjectPublicKeyInfo
    # does not exist. Parse the SPKI DER by hand and verify with an explicit RSACng.
    $publicParameters = ConvertFrom-SpkiDer -Spki $spki
    $rsa = New-Object System.Security.Cryptography.RSACng
    try {
        $rsa.ImportParameters($publicParameters)
        $ok = $rsa.VerifyData($manifestBytes, $sigBytes,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pss)
        if (-not $ok) { $failures.Add('Signature verification FAILED.') }
        else { Write-Host '[OK] Signature verifies over the exact manifest bytes.' -ForegroundColor Green }
    }
    finally {
        $rsa.Dispose()
    }
}
catch {
    $failures.Add("Signature verification error: $($_.Exception.Message)")
}

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "[FAIL] $f" -ForegroundColor Red }
    exit 1
}

# ---------- 2. JSON contract ----------

try {
    $json = [System.IO.File]::ReadAllText($ManifestPath)
    $manifest = $json | ConvertFrom-Json
}
catch {
    Write-Host "[FAIL] Manifest is not valid JSON: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

foreach ($field in 'application', 'version', 'releaseDate', 'downloadUrl', 'releaseNotesUrl', 'sha256', 'fileSize', 'mandatory', 'changelog') {
    if ($null -eq $manifest.PSObject.Properties[$field]) {
        $failures.Add("Missing field: $field")
    }
}

# ---------- 3. Field-level rules ----------

if ($manifest.application -ne $ExpectedApplication) {
    $failures.Add("Application identity mismatch: expected '$ExpectedApplication', got '$($manifest.application)'.")
}

if ($manifest.version -notmatch '^\d+(\.\d+){0,7}$') {
    $failures.Add("Invalid version format: '$($manifest.version)'.")
}

if ($manifest.sha256 -notmatch '^[0-9a-fA-F]{64}$') {
    $failures.Add('sha256 is not 64 hexadecimal characters.')
}

if ([long]$manifest.fileSize -le 0) {
    $failures.Add('fileSize must be positive.')
}

foreach ($urlField in 'downloadUrl', 'releaseNotesUrl') {
    $url = $manifest.$urlField
    if ([string]::IsNullOrWhiteSpace($url)) {
        $failures.Add("$urlField is empty.")
        continue
    }
    $parsed = $null
    if (-not [System.Uri]::TryCreate($url, [System.UriKind]::Absolute, [ref]$parsed)) {
        $failures.Add("$urlField is not an absolute URL.")
        continue
    }
    if ($parsed.Scheme -eq 'file') {
        if (-not $AllowFileScheme) {
            $failures.Add("$urlField must be HTTPS.")
        }
        # file:/// URLs are seam-only fixtures; the trusted-host rule does not apply.
    }
    elseif ($parsed.Scheme -ne 'https') {
        $failures.Add("$urlField must be HTTPS.")
    }
    else {
        $hostTrusted = $false
        foreach ($trusted in $TrustedHosts) {
            if ($parsed.Host.Equals($trusted, [System.StringComparison]::OrdinalIgnoreCase) -or
                $parsed.Host.EndsWith('.' + $trusted, [System.StringComparison]::OrdinalIgnoreCase)) {
                $hostTrusted = $true
                break
            }
        }
        if (-not $hostTrusted) {
            $failures.Add("$urlField host '$($parsed.Host)' is not a trusted host.")
        }
    }
}

$changelogCount = @($manifest.changelog).Count
if ($changelogCount -gt 200) {
    $failures.Add('changelog contains more than 200 entries.')
}

# ---------- 4. STEP 69B.2: authenticated portable ZIP metadata (OPTIONAL pair) ----------
#
# Rules (all fail closed):
#   * zipSha256 and zipSize are an ALL-OR-NOTHING pair — a partial pair is refused.
#   * zipSha256 must be 64 hexadecimal characters; zipSize must be a positive integer.
#   * When -ZipPath is supplied the pair must match the ACTUAL archive bytes exactly.
#   * A manifest WITHOUT the pair stays valid under the historical contract; ZIP
#     authentication is then simply unavailable (reported, never claimed).

$hasZipSha = $null -ne $manifest.PSObject.Properties['zipSha256'] -and $null -ne $manifest.zipSha256
$hasZipSize = $null -ne $manifest.PSObject.Properties['zipSize'] -and $null -ne $manifest.zipSize

if ($hasZipSha -xor $hasZipSize) {
    $failures.Add('partial portable-ZIP metadata: zipSha256 and zipSize must be present together (all-or-nothing pair).')
}
elseif ($hasZipSha -and $hasZipSize) {
    $zipFieldFailuresBefore = $failures.Count
    $zipShaField = [string]$manifest.zipSha256
    if ($zipShaField -notmatch '^[0-9a-fA-F]{64}$') {
        $failures.Add('zipSha256 is not a 64-character hexadecimal digest.')
    }
    $zipSizeField = -1
    if (-not [long]::TryParse([string]$manifest.zipSize, [ref]$zipSizeField) -or $zipSizeField -le 0) {
        $failures.Add('zipSize must be a positive integer (the exact ZIP byte length).')
    }
    if ($failures.Count -eq $zipFieldFailuresBefore) {
        # Field rules passed; optionally cross-check against the actual archive bytes.
        if ($ZipPath) {
            if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
                $failures.Add("-ZipPath was supplied but the archive does not exist: $ZipPath")
            }
            else {
                $actualZipSha = (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash.ToUpperInvariant()
                $actualZipSize = (Get-Item -LiteralPath $ZipPath).Length
                if (($zipShaField.ToUpperInvariant()) -cne $actualZipSha) {
                    $failures.Add(("zipSha256 does not match the actual ZIP bytes (manifest '{0}' vs archive '{1}')." -f $zipShaField, $actualZipSha))
                }
                if ($zipSizeField -ne $actualZipSize) {
                    $failures.Add(("zipSize ({0}) does not match the actual ZIP byte length ({1})." -f $zipSizeField, $actualZipSize))
                }
                if ($failures.Count -eq $zipFieldFailuresBefore) {
                    Write-Host ('[OK] Authenticated ZIP metadata matches the actual archive ({0} bytes).' -f $actualZipSize) -ForegroundColor Green
                }
            }
        }
        else {
            Write-Host '[OK] Authenticated ZIP metadata present (pair complete; not cross-checked against archive bytes — pass -ZipPath to verify).' -ForegroundColor Green
        }
    }
}
else {
    Write-Host '[NOTE] Legacy manifest: no authenticated ZIP metadata (zipSha256/zipSize absent). ZIP authentication is UNAVAILABLE for this release — reported, never claimed.' -ForegroundColor Yellow
}

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { Write-Host "[FAIL] $f" -ForegroundColor Red }
    exit 1
}

Write-Host '[OK] All manifest checks passed.' -ForegroundColor Green
exit 0