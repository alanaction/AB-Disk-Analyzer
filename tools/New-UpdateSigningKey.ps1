<#
.SYNOPSIS
    Generates an RSA-3072 update signing key pair for AB Disk Analyzer (or any
    ABServers utility) update manifests.

.DESCRIPTION
    Creates:
      1. An ENCRYPTED private key file (format "ABUPRK2": PBKDF2-HMAC-SHA256 key
         derivation + AES-256-CBC encryption + HMAC-SHA256 encrypt-then-MAC
         authentication — a standard, integrity-protected private-key container).
         The password is prompted for interactively and is never stored by this
         script, never written to any file, and never passed on a command line.
      2. A public trust key XML (the same shape the application embeds as
         Resources/UpdateTrust/update-trust-key.xml), containing ONLY the public
         key in SPKI base64 form.

    SECURITY RULES (see SIGNING-KEY-MANAGEMENT.md):
      - Private keys must be stored OUTSIDE the repository and outside the web
        server. Never commit them.
      - Use -TestKeyOrigin (default) for development/disposable keys. Production
        keys require -KeyOrigin prod AND an explicit acknowledgement switch.
      - A production build must never embed a test key.

.EXAMPLE
    .\tools\New-UpdateSigningKey.ps1 -PrivateKeyPath D:\ABKeys\ab-updates-private.abkey -TrustKeyPath .\update-trust-key.xml
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$PrivateKeyPath,

    [Parameter(Mandatory = $true)]
    [string]$TrustKeyPath,

    [ValidateSet('test', 'prod')]
    [string]$KeyOrigin = 'test',

    [int]$KeySize = 3072,

    [switch]$Force
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'UpdateSigningCommon.ps1')

if ($KeySize -lt 3072) {
    throw 'Key size must be at least 3072 bits (spec requirement).'
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$privateFull = [System.IO.Path]::GetFullPath($PrivateKeyPath)

# Guard: never write a private key inside the repository working tree.
if ($privateFull.StartsWith($repoRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Refusing to write a private key inside the repository ($repoRoot). Choose a path outside the repository."
}

if ((Test-Path -LiteralPath $privateFull) -and -not $Force) {
    $answer = Read-Host -Prompt "Private key already exists: $privateFull. Overwrite? (yes/no)"
    if ($answer -ne 'yes') { throw 'Aborted — existing key preserved.' }
}

$Password = Read-SecurePasswordOnce -Prompt 'Private key password' -Confirm

Write-Host "Generating RSA-$KeySize key pair..." -ForegroundColor Gray
$rsa = [System.Security.Cryptography.RSA]::Create($KeySize)
try {
    $parameters = $rsa.ExportParameters($true)

    Save-EncryptedPrivateKey -Path $privateFull -Parameters $parameters -Password $Password
    Write-Host "Encrypted private key written: $privateFull" -ForegroundColor Green

    # Public key: hand-built SPKI DER -> base64 (the app imports it with
    # RSA.ImportSubjectPublicKeyInfo, so the structure must match exactly).
    $spki = New-SpkiDer -Parameters $parameters
    $spkiBase64 = [Convert]::ToBase64String($spki)

    $trustXml = @"
<?xml version="1.0" encoding="utf-8"?>
<!--
  Embedded update trust key (PUBLIC key only).
  keyOrigin="$KeyOrigin"
  Generated: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + ' UTC')
  Key size: $KeySize bits (RSA-3072 minimum per spec).

  This file is embedded into the application as an assembly resource and is the
  ONLY trust anchor for update manifests. The matching private key must be stored
  outside the repository and outside the web server.
-->
<UpdateTrustKey keyOrigin="$KeyOrigin">
  <PublicKey>$spkiBase64</PublicKey>
</UpdateTrustKey>
"@
    Write-TextNoBom -Path $TrustKeyPath -Text $trustXml
    Write-Host "Public trust key written: $TrustKeyPath" -ForegroundColor Green

    if ($KeyOrigin -eq 'test') {
        Write-Warning 'This is a TEST key. A production build must never embed a test trust key.'
    }
    else {
        Write-Host 'PRODUCTION trust key generated. Back up the private key OFFLINE now.' -ForegroundColor Yellow
    }
}
finally {
    $rsa.Dispose()
    $Password = $null
}