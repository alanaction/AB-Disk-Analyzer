<#
.SYNOPSIS
    Production-publish gate for the embedded update trust key.

.DESCRIPTION
    Invoked by ABDiskAnalyzer.csproj (target AssertProductionUpdateTrust,
    BeforeTargets="Publish") for every NON-test publish. Fails the build (exit 1) when
    the trust key that would be embedded is:
      - missing or empty;
      - malformed (not parseable XML, wrong root, missing/empty PublicKey);
      - marked as a disposable test key (keyOrigin="test" or any test/disposable marker);
      - not a well-formed RSA public key of at least 3072 bits.

    Isolated end-to-end UPDATE TESTS bypass this gate with -p:AllowTestUpdateTrust=true
    and use disposable keys in a temporary workspace that is deleted afterwards; the
    gate exists precisely so a production build can never ship a test key or no key.

    This script NEVER generates, stores or prints key material; it only validates the
    PUBLIC key file.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tools\Assert-UpdateTrustKey.ps1
#>
[CmdletBinding()]
param(
    [string]$TrustKeyPath = ''
)

$ErrorActionPreference = 'Stop'

if (-not $TrustKeyPath) {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    $TrustKeyPath = Join-Path $repoRoot 'src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml'
}
$TrustKeyPath = [System.IO.Path]::GetFullPath($TrustKeyPath)

function Fail([string]$Message) {
    Write-Host "PRODUCTION PUBLISH BLOCKED: $Message" -ForegroundColor Red
    Write-Host 'Generate a production signing key ONLY with explicit user approval (SIGNING-KEY-MANAGEMENT.md).' -ForegroundColor Yellow
    exit 1
}

# 1. Existence and content.
if (-not (Test-Path -LiteralPath $TrustKeyPath -PathType Leaf)) {
    Fail "the embedded update trust key file is missing: $TrustKeyPath"
}
$raw = [System.IO.File]::ReadAllBytes($TrustKeyPath)
if ($raw.Length -eq 0) {
    Fail "the embedded update trust key file is empty: $TrustKeyPath"
}

# 2. XML shape.
$doc = New-Object System.Xml.XmlDocument
try {
    $doc.Load($TrustKeyPath)
}
catch {
    Fail "the embedded update trust key is malformed XML: $($_.Exception.Message)"
}
if ($doc.DocumentElement -eq $null -or $doc.DocumentElement.Name -ne 'UpdateTrustKey') {
    Fail 'the trust key XML root element must be <UpdateTrustKey>.'
}

# 3. keyOrigin must be a PRODUCTION origin -- never a test/disposable marker.
$origin = $doc.DocumentElement.GetAttribute('keyOrigin')
if ([string]::IsNullOrWhiteSpace($origin)) {
    Fail 'the trust key XML has no keyOrigin attribute.'
}
$originNorm = $origin.Trim().ToLowerInvariant()
if ($originNorm -ne 'prod' -and $originNorm -ne 'production') {
    Fail "the trust key is marked keyOrigin=""$origin"" -- production builds must never embed a test or disposable key."
}

# 4. PublicKey: non-empty, valid base64, parses as an RSA SPKI of >= 3072 bits.
$node = $doc.SelectSingleNode('/UpdateTrustKey/PublicKey')
if ($node -eq $null -or [string]::IsNullOrWhiteSpace($node.InnerText)) {
    Fail 'the trust key XML contains no public key material.'
}
$clean = -join ($node.InnerText.Trim().ToCharArray() | Where-Object { -not [char]::IsWhiteSpace($_) })
try {
    $spki = [Convert]::FromBase64String($clean)
}
catch {
    Fail 'the embedded public key is not valid base64.'
}
if ($spki.Length -lt 300) {
    Fail 'the embedded public key is implausibly small for RSA-3072 (spec minimum).'
}

# Structural DER validation (runtime-independent: Windows PowerShell 5.1's
# .NET Framework has no RSA.ImportSubjectPublicKeyInfo, and the shape this checks is
# exactly what the application imports natively on .NET 8):
#   SEQUENCE { SEQUENCE { OID rsaEncryption, NULL }, BIT STRING { SEQUENCE { INTEGER n, INTEGER e } } }
# The RSA modulus must be at least 3072 bits (spec minimum) => at least 384 content bytes.
function Get-DerTlv {
    param([Parameter(Mandatory = $true)][byte[]]$Data, [Parameter(Mandatory = $true)][int]$Offset)
    if ($Offset + 2 -gt $Data.Length) { return $null }
    $tag = $Data[$Offset]
    $lengthByte = $Data[$Offset + 1]
    $headerLen = 2
    $length = 0
    if ($lengthByte -lt 0x80) {
        $length = $lengthByte
    }
    else {
        $count = $lengthByte -band 0x7F
        if ($count -eq 0 -or $count -gt 4 -or ($Offset + 2 + $count) -gt $Data.Length) { return $null }
        for ($i = 0; $i -lt $count; $i++) { $length = ($length -shl 8) -bor $Data[$Offset + 2 + $i] }
        $headerLen = 2 + $count
    }
    if ($length -lt 0 -or ($Offset + $headerLen + $length) -gt $Data.Length) { return $null }
    return @{ Tag = $tag; Offset = $Offset; HeaderLen = $headerLen; Length = $length; ContentOffset = ($Offset + $headerLen) }
}

$structured = $false
try {
    $outer = Get-DerTlv -Data $spki -Offset 0
    if ($null -ne $outer -and $outer.Tag -eq 0x30) {
        # First inner element: AlgorithmIdentifier SEQUENCE containing the rsaEncryption OID.
        $alg = Get-DerTlv -Data $spki -Offset $outer.ContentOffset
        if ($null -ne $alg -and $alg.Tag -eq 0x30) {
            # The AlgorithmIdentifier content begins with the rsaEncryption OID:
            # 06 09 2A 86 48 86 F7 0D 01 01 01 followed by NULL (05 00).
            $oid = [byte[]](0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01)
            $foundOid = ($alg.Length -ge ($oid.Length + 2))
            for ($j = 0; $j -lt $oid.Length -and $foundOid; $j++) {
                if ($spki[$alg.ContentOffset + $j] -ne $oid[$j]) { $foundOid = $false }
            }
            if ($foundOid) {
                # Second inner element: BIT STRING { SEQUENCE { INTEGER modulus, INTEGER exponent } }
                $bitString = Get-DerTlv -Data $spki -Offset ($alg.Offset + $alg.HeaderLen + $alg.Length)
                if ($null -ne $bitString -and $bitString.Tag -eq 0x03 -and $bitString.Length -gt 1 -and $spki[$bitString.ContentOffset] -eq 0x00) {
                    $inner = Get-DerTlv -Data $spki -Offset ($bitString.ContentOffset + 1)
                    if ($null -ne $inner -and $inner.Tag -eq 0x30) {
                        $modulus = Get-DerTlv -Data $spki -Offset $inner.ContentOffset
                        if ($null -ne $modulus -and $modulus.Tag -eq 0x02) {
                            # Strip DER sign padding; a real RSA modulus always has its
                            # top bit set, so content bytes * 8 is its bit length.
                            $start = 0
                            while ($start -lt ($modulus.Length - 1) -and $spki[$modulus.ContentOffset + $start] -eq 0) { $start++ }
                            $modulusBytes = $modulus.Length - $start
                            $highBitSet = ($spki[$modulus.ContentOffset + $start] -band 0x80) -ne 0
                            if ($highBitSet -and $modulusBytes -ge 384) { $structured = $true }
                        }
                    }
                }
            }
        }
    }
}
catch {
    $structured = $false
}

if (-not $structured) {
    Fail 'the embedded public key is not a well-formed RSA-3072 SubjectPublicKeyInfo structure.'
}

Write-Host "Update trust key OK: $TrustKeyPath (keyOrigin=$origin)" -ForegroundColor Green
exit 0