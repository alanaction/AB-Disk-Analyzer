# UpdateSigningCommon.ps1 — shared helpers for the AB Disk Analyzer update signing tools.
#
# Windows PowerShell 5.1 compatible (no pwsh on this machine). .NET Framework's
# RSACng has no ExportSubjectPublicKeyInfo, so the SPKI (SubjectPublicKeyInfo) DER
# blob is hand-built from RSAParameters below. The application imports it with
# RSA.ImportSubjectPublicKeyInfo, so the two must agree byte-for-byte on structure.
#
# Encrypted private-key file format ("ABUPRK1"):
#   magic "ABUPRK1" (7 bytes)
#   salt            (16 bytes, random)
#   iterations      (4 bytes, little-endian uint32, PBKDF2 count)
#   iv              (16 bytes, random)
#   ciphertext      (AES-256-CBC / PKCS7 of UTF-8 JSON with base64 RSA parameters)
# The password is derived with PBKDF2-HMAC-SHA256 and is NEVER stored by these
# tools — it is prompted for interactively on every use.

$ErrorActionPreference = 'Stop'

$script:UpdateSigningMagic = [System.Text.Encoding]::ASCII.GetBytes('ABUPRK1')

function Read-SecurePasswordOnce {
    param(
        [Parameter(Mandatory = $true)][string]$Prompt,
        [switch]$Confirm
    )
    $sec = Read-Host -Prompt $Prompt -AsSecureString
    if ($Confirm) {
        $sec2 = Read-Host -Prompt 'Confirm password' -AsSecureString
        if ((ConvertFrom-SecureString -SecureString $sec) -ne (ConvertFrom-SecureString -SecureString $sec2)) {
            throw 'Passwords do not match.'
        }
    }
    return ConvertTo-PlainText -SecureString $sec
}

function ConvertTo-PlainText {
    param([Parameter(Mandatory = $true)][SecureString]$SecureString)
    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($SecureString)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringUni($ptr)
    }
    finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptr)
    }
}

# ---------- DER encoding (hand-built; .NET Framework lacks ExportSubjectPublicKeyInfo) ----------

function Get-DerLength {
    param([Parameter(Mandatory = $true)][int]$Length)
    if ($Length -lt 0x80) { return [byte[]]@($Length) }
    $bytes = New-Object System.Collections.Generic.List[byte]
    $value = $Length
    while ($value -gt 0) {
        $bytes.Insert(0, [byte]($value -band 0xFF))
        $value = $value -shr 8
    }
    $result = New-Object System.Collections.Generic.List[byte]
    $result.Add([byte](0x80 -bor $bytes.Count))
    foreach ($b in $bytes) { $result.Add($b) }
    return $result.ToArray()
}

function New-DerSequence {
    param([Parameter(Mandatory = $true)][byte[]]$Content)
    $result = New-Object System.Collections.Generic.List[byte]
    $result.Add(0x30)
    foreach ($b in (Get-DerLength -Length $Content.Length)) { $result.Add($b) }
    foreach ($b in $Content) { $result.Add($b) }
    return $result.ToArray()
}

function New-DerInteger {
    param([Parameter(Mandatory = $true)][byte[]]$Value)
    # DER INTEGER: big-endian, two's complement. Strip redundant leading zeros,
    # then add a 0x00 pad byte when the high bit is set (keeps it positive).
    $start = 0
    while ($start -lt ($Value.Length - 1) -and $Value[$start] -eq 0) { $start++ }
    $trimmed = $Value[$start..($Value.Length - 1)]
    $result = New-Object System.Collections.Generic.List[byte]
    $result.Add(0x02)
    if ($trimmed[0] -band 0x80) {
        foreach ($b in (Get-DerLength -Length ($trimmed.Length + 1))) { $result.Add($b) }
        $result.Add(0x00)
    }
    else {
        foreach ($b in (Get-DerLength -Length $trimmed.Length)) { $result.Add($b) }
    }
    foreach ($b in $trimmed) { $result.Add($b) }
    return $result.ToArray()
}

function New-SpkiDer {
    <#
    Builds the SubjectPublicKeyInfo structure for an RSA public key:
      SEQUENCE {
        SEQUENCE { OID 1.2.840.113549.1.1.1 (rsaEncryption), NULL },
        BIT STRING { SEQUENCE { INTEGER modulus, INTEGER publicExponent } }
      }
    The input parameters must be big-endian as produced by RSA.ExportParameters($false).
    #>
    param([Parameter(Mandatory = $true)][System.Security.Cryptography.RSAParameters]$Parameters)

    $modulus = $Parameters.Modulus
    $exponent = $Parameters.Exponent
    if ($null -eq $modulus -or $modulus.Length -eq 0) { throw 'RSA parameters contain no modulus.' }
    if ($null -eq $exponent -or $exponent.Length -eq 0) { throw 'RSA parameters contain no exponent.' }

    # AlgorithmIdentifier for rsaEncryption: OID + NULL parameters.
    $algOid = [byte[]](0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01)
    $algNull = [byte[]](0x05, 0x00)
    $algContent = New-Object System.Collections.Generic.List[byte]
    foreach ($b in $algOid) { $algContent.Add($b) }
    foreach ($b in $algNull) { $algContent.Add($b) }
    $algorithmIdentifier = New-DerSequence -Content $algContent.ToArray()

    # RSAPublicKey ::= SEQUENCE { modulus INTEGER, publicExponent INTEGER }
    $rsaPublicKeyContent = New-Object System.Collections.Generic.List[byte]
    foreach ($b in (New-DerInteger -Value $modulus)) { $rsaPublicKeyContent.Add($b) }
    foreach ($b in (New-DerInteger -Value $exponent)) { $rsaPublicKeyContent.Add($b) }
    $rsaPublicKey = New-DerSequence -Content $rsaPublicKeyContent.ToArray()

    # BIT STRING wrapping the RSAPublicKey, with 0 unused-bits prefix byte.
    $bitString = New-Object System.Collections.Generic.List[byte]
    $bitString.Add(0x03)
    foreach ($b in (Get-DerLength -Length ($rsaPublicKey.Length + 1))) { $bitString.Add($b) }
    $bitString.Add(0x00)
    foreach ($b in $rsaPublicKey) { $bitString.Add($b) }

    $spkiContent = New-Object System.Collections.Generic.List[byte]
    foreach ($b in $algorithmIdentifier) { $spkiContent.Add($b) }
    foreach ($b in $bitString) { $spkiContent.Add($b) }
    return (New-DerSequence -Content $spkiContent.ToArray())
}

# ---------- Encrypted private key file ("ABUPRK1") ----------

function Save-EncryptedPrivateKey {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][System.Security.Cryptography.RSAParameters]$Parameters,
        [Parameter(Mandatory = $true)][string]$Password,
        [int]$Iterations = 200000
    )
    $json = @{
        Modulus  = [Convert]::ToBase64String($Parameters.Modulus)
        Exponent = [Convert]::ToBase64String($Parameters.Exponent)
        D        = [Convert]::ToBase64String($Parameters.D)
        P        = [Convert]::ToBase64String($Parameters.P)
        Q        = [Convert]::ToBase64String($Parameters.Q)
        DP       = [Convert]::ToBase64String($Parameters.DP)
        DQ       = [Convert]::ToBase64String($Parameters.DQ)
        InverseQ = [Convert]::ToBase64String($Parameters.InverseQ)
    } | ConvertTo-Json -Compress
    $plainBytes = [System.Text.Encoding]::UTF8.GetBytes($json)

    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $salt = New-Object byte[] 16
        $iv = New-Object byte[] 16
        $rng.GetBytes($salt)
        $rng.GetBytes($iv)

        $derive = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, $Iterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        $aes = $null
        try {
            $key = $derive.GetBytes(32)
            $aes = [System.Security.Cryptography.Aes]::Create()
            $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
            $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
            $aes.KeySize = 256
            $aes.Key = $key
            $aes.IV = $iv
            $encryptor = $aes.CreateEncryptor()
            $cipher = $encryptor.TransformFinalBlock($plainBytes, 0, $plainBytes.Length)
            $encryptor.Dispose()

            $result = New-Object System.Collections.Generic.List[byte]
            foreach ($b in $script:UpdateSigningMagic) { $result.Add($b) }
            foreach ($b in $salt) { $result.Add($b) }
            foreach ($b in [System.BitConverter]::GetBytes([uint32]$Iterations)) { $result.Add($b) }
            foreach ($b in $iv) { $result.Add($b) }
            foreach ($b in $cipher) { $result.Add($b) }

            $dir = Split-Path -Parent $Path
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            [System.IO.File]::WriteAllBytes($Path, $result.ToArray())
        }
        finally {
            if ($null -ne $aes) { $aes.Dispose() }
            $derive.Dispose()
        }
    }
    finally {
        $rng.Dispose()
    }
}

function Read-EncryptedPrivateKey {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Password
    )
    $all = [System.IO.File]::ReadAllBytes($Path)
    $magicLen = $script:UpdateSigningMagic.Length
    if ($all.Length -lt ($magicLen + 36)) { throw 'Private key file is truncated.' }
    for ($i = 0; $i -lt $magicLen; $i++) {
        if ($all[$i] -ne $script:UpdateSigningMagic[$i]) { throw 'Private key file has an unknown format (bad magic).' }
    }
    # Header layout: magic(7) | salt(16) | iterations(4 LE) | iv(16) | ciphertext.
    $salt = [byte[]]($all[$magicLen..($magicLen + 15)])
    $iterations = [System.BitConverter]::ToUInt32($all, $magicLen + 16)
    $iv = [byte[]]($all[($magicLen + 20)..($magicLen + 35)])
    $cipher = [byte[]]($all[($magicLen + 36)..($all.Length - 1)])

    $derive = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, [int]$iterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    $aes = $null
    try {
        $key = $derive.GetBytes(32)
        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $aes.KeySize = 256
        $aes.Key = $key
        $aes.IV = $iv
        $decryptor = $aes.CreateDecryptor()
        try {
            $plain = $decryptor.TransformFinalBlock($cipher, 0, $cipher.Length)
        }
        finally {
            $decryptor.Dispose()
        }
    }
    finally {
        if ($null -ne $aes) { $aes.Dispose() }
        $derive.Dispose()
    }

    $json = [System.Text.Encoding]::UTF8.GetString($plain)
    $obj = $json | ConvertFrom-Json
    $parameters = New-Object System.Security.Cryptography.RSAParameters
    $parameters.Modulus = [Convert]::FromBase64String($obj.Modulus)
    $parameters.Exponent = [Convert]::FromBase64String($obj.Exponent)
    $parameters.D = [Convert]::FromBase64String($obj.D)
    $parameters.P = [Convert]::FromBase64String($obj.P)
    $parameters.Q = [Convert]::FromBase64String($obj.Q)
    $parameters.DP = [Convert]::FromBase64String($obj.DP)
    $parameters.DQ = [Convert]::FromBase64String($obj.DQ)
    $parameters.InverseQ = [Convert]::FromBase64String($obj.InverseQ)
    return $parameters
}

function Write-TextNoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
}