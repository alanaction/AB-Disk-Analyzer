<#
.SYNOPSIS
    Signs an update manifest (latest.json) with the RSA-3072 private key, producing
    the detached base64 signature (latest.json.sig) served alongside it.

.DESCRIPTION
    The signature covers the EXACT raw bytes of the manifest file (RSA-PSS, SHA-256).
    The application verifies it with RSA.ImportSubjectPublicKeyInfo + VerifyData
    (SHA256, PSS) — see UpdateVerificationService.

    The private key password is prompted for interactively (Read-Host -AsSecureString);
    it is never stored, never logged and never accepted as a plaintext parameter.

.EXAMPLE
    .\tools\Sign-UpdateManifest.ps1 -ManifestPath .\latest.json -PrivateKeyPath D:\ABKeys\ab-updates-private.abkey
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ManifestPath,

    [Parameter(Mandatory = $true)]
    [string]$PrivateKeyPath,

    [string]$SignaturePath = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'UpdateSigningCommon.ps1')

if (-not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
    throw "Manifest not found: $ManifestPath"
}
if (-not (Test-Path -LiteralPath $PrivateKeyPath -PathType Leaf)) {
    throw "Private key not found: $PrivateKeyPath"
}
if (-not $SignaturePath) {
    $SignaturePath = "$ManifestPath.sig"
}

$Password = Read-SecurePasswordOnce -Prompt 'Private key password'

try {
    $parameters = Read-EncryptedPrivateKey -Path $PrivateKeyPath -Password $Password

    # Explicit RSACng: on Windows PowerShell 5.1 / .NET Framework, [RSA]::Create()
    # returns the CAPI-based RSACryptoServiceProvider, whose SignData rejects
    # RSASignaturePadding.Pss. RSACng supports PSS on this platform.
    $rsa = New-Object System.Security.Cryptography.RSACng
    try {
        $rsa.ImportParameters($parameters)

        # Sign the EXACT raw bytes of the manifest file — no re-serialization.
        $manifestBytes = [System.IO.File]::ReadAllBytes($ManifestPath)
        $signature = $rsa.SignData($manifestBytes,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pss)

        $sigBase64 = [Convert]::ToBase64String($signature)
        Write-TextNoBom -Path $SignaturePath -Text $sigBase64
        Write-Host "Signature written: $SignaturePath ($($signature.Length) bytes)" -ForegroundColor Green
    }
    finally {
        $rsa.Dispose()
    }
}
finally {
    $Password = $null
}