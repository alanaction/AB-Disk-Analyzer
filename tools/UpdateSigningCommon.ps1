# UpdateSigningCommon.ps1 — shared helpers for the AB Disk Analyzer update signing tools.
#
# Windows PowerShell 5.1 compatible (no pwsh on this machine). .NET Framework's
# RSACng has no ExportSubjectPublicKeyInfo, so the SPKI (SubjectPublicKeyInfo) DER
# blob is hand-built from RSAParameters below. The application imports it with
# RSA.ImportSubjectPublicKeyInfo, so the two must agree byte-for-byte on structure.
#
# Encrypted private-key file format ("ABUPRK2" — authenticated, encrypt-then-MAC):
#   magic "ABUPRK2" (7 bytes)
#   salt            (16 bytes, random)
#   iterations      (4 bytes, little-endian uint32, PBKDF2 count)
#   iv              (16 bytes, random)
#   ciphertext      (AES-256-CBC / PKCS7 of UTF-8 JSON with base64 RSA parameters)
#   mac             (32 bytes, HMAC-SHA256 over magic||salt||iterations||iv||ciphertext)
# Two independent keys are derived from the password with PBKDF2-HMAC-SHA256
# (200,000 iterations by default): the first 32 bytes encrypt (AES-256-CBC), the
# last 32 bytes authenticate (HMAC-SHA256, encrypt-then-MAC). The MAC is compared
# in constant time BEFORE any decryption attempt, so a tampered or wrong-password
# file is rejected without leaking padding-oracle information.
# The password is NEVER stored by these tools — it is prompted for interactively
# on every use (or supplied only in memory by automated test scripts).
#
# Legacy format "ABUPRK1" (AES-256-CBC, NO integrity protection) is still READ
# (with a warning recommending re-save as ABUPRK2) but is never written again.

$ErrorActionPreference = 'Stop'

$script:UpdateSigningMagic = [System.Text.Encoding]::ASCII.GetBytes('ABUPRK1')
$script:UpdateSigningMagicV2 = [System.Text.Encoding]::ASCII.GetBytes('ABUPRK2')

function Test-ConstantTimeEquals {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Left,
        [Parameter(Mandatory = $true)][byte[]]$Right
    )
    if ($Left.Length -ne $Right.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $Left.Length; $i++) { $diff = $diff -bor ($Left[$i] -bxor $Right[$i]) }
    return $diff -eq 0
}

function Get-DerivedKeyMaterial {
    <#
        Derives 64 bytes from the password: the first 32 bytes are the AES-256
        encryption key, the last 32 bytes the HMAC-SHA256 authentication key.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Password,
        [Parameter(Mandatory = $true)][byte[]]$Salt,
        [Parameter(Mandatory = $true)][int]$Iterations
    )
    $derive = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $Salt, $Iterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        $material = $derive.GetBytes(64)
    }
    finally {
        $derive.Dispose()
    }
    $encKey = New-Object byte[] 32
    $macKey = New-Object byte[] 32
    [Array]::Copy($material, 0, $encKey, 0, 32)
    [Array]::Copy($material, 32, $macKey, 0, 32)
    return @{ EncryptionKey = $encKey; MacKey = $macKey }
}

function Test-SecureStringEqual {
    <#
        Compares the secret CONTENT of two SecureStrings without converting either
        to a managed plaintext string. The comparison happens in unmanaged memory
        (SecureStringToGlobalAllocUnicode) char-by-char with an XOR accumulator, and
        both buffers are zeroed and freed in the finally block.

        NOTE: do NOT compare ConvertFrom-SecureString results for equality. That
        cmdlet wraps each SecureString in its own DPAPI envelope (random session
        key per call), so two identical passwords produce DIFFERENT ciphertexts.
        Comparing envelopes therefore always reports a mismatch and wrongly rejects
        correct confirmations.
    #>
    param(
        [Parameter(Mandatory = $true)][SecureString]$Left,
        [Parameter(Mandatory = $true)][SecureString]$Right
    )
    $ptr1 = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Left)
    $ptr2 = [System.Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Right)
    try {
        $diff = 0
        $i = 0
        while ($true) {
            $c1 = [System.Runtime.InteropServices.Marshal]::ReadInt16([IntPtr]::Add($ptr1, $i * 2))
            $c2 = [System.Runtime.InteropServices.Marshal]::ReadInt16([IntPtr]::Add($ptr2, $i * 2))
            $diff = $diff -bor ($c1 -bxor $c2)
            if (($c1 -eq 0) -or ($c2 -eq 0)) { break }
            $i++
        }
        return $diff -eq 0
    }
    finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptr1)
        [System.Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptr2)
    }
}

function Read-SecurePasswordOnce {
    param(
        [Parameter(Mandatory = $true)][string]$Prompt,
        [switch]$Confirm
    )
    $sec = Read-Host -Prompt $Prompt -AsSecureString
    if ($Confirm) {
        $sec2 = Read-Host -Prompt 'Confirm password' -AsSecureString
        # Compare secret contents directly, NOT ConvertFrom-SecureString envelopes
        # (DPAPI wraps each SecureString with a fresh random key, so identical
        # passwords yield different ciphertexts - see Test-SecureStringEqual).
        if (-not (Test-SecureStringEqual -Left $sec -Right $sec2)) {
            $sec.Dispose()
            $sec2.Dispose()
            throw 'Passwords do not match.'
        }
        $sec2.Dispose()
    }
    $plain = ConvertTo-PlainText -SecureString $sec
    if ([string]::IsNullOrEmpty($plain)) {
        throw 'Empty passwords are not accepted.'
    }
    return $plain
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

# ---------- SPKI DER parsing (Windows PowerShell 5.1 / .NET Framework lacks
#            RSA.ImportSubjectPublicKeyInfo, so verification tools parse by hand) ----------

function Get-DerTlvAt {
    <#  Reads one DER tag-length-value at the given offset; throws on any
        truncation or malformed length (fail closed). #>
    param(
        [Parameter(Mandatory = $true)][byte[]]$Data,
        [Parameter(Mandatory = $true)][int]$Offset
    )
    if ($Offset -lt 0 -or ($Offset + 1) -ge $Data.Length) { throw 'DER: truncated header.' }
    $tag = $Data[$Offset]
    $lenByte = $Data[$Offset + 1]
    $length = 0
    $contentOffset = $Offset + 2
    if ($lenByte -lt 0x80) {
        $length = $lenByte
    }
    else {
        $count = $lenByte -band 0x7F
        if ($count -lt 1 -or ($Offset + 2 + $count) -gt $Data.Length) { throw 'DER: invalid length encoding.' }
        for ($i = 0; $i -lt $count; $i++) { $length = ($length -shl 8) -bor $Data[$Offset + 2 + $i] }
        $contentOffset = $Offset + 2 + $count
    }
    if ($length -lt 0 -or ($contentOffset + $length) -gt $Data.Length) { throw 'DER: truncated content.' }
    return @{ Tag = $tag; Length = $length; ContentOffset = $contentOffset; End = $contentOffset + $length }
}

function Get-DerIntegerMagnitude {
    <#  Extracts an INTEGER's content bytes as a bare big-endian magnitude
        (strips the DER sign-padding zero when present). #>
    param(
        [Parameter(Mandatory = $true)][byte[]]$Data,
        [Parameter(Mandatory = $true)][int]$ContentOffset,
        [Parameter(Mandatory = $true)][int]$End
    )
    $len = $End - $ContentOffset
    if ($len -lt 1) { throw 'DER: empty INTEGER.' }
    $content = New-Object byte[] $len
    [Array]::Copy($Data, $ContentOffset, $content, 0, $len)
    $start = 0
    while ($start -lt ($len - 1) -and $content[$start] -eq 0) { $start++ }
    $magnitude = New-Object byte[] ($len - $start)
    [Array]::Copy($content, $start, $magnitude, 0, $magnitude.Length)
    return $magnitude
}

function ConvertFrom-SpkiDer {
    <#
        Parses an X.509 SubjectPublicKeyInfo DER blob (RSA public key) into an
        RSAParameters with only Modulus/Exponent set, for import into an RSA
        instance used for signature verification. Structure is validated fail-closed:
          SEQUENCE { SEQUENCE { OID 1.2.840.113549.1.1.1, ... },
                     BIT STRING { SEQUENCE { INTEGER modulus, INTEGER exponent } } }
        On Windows PowerShell 5.1 / .NET Framework the RSAParameters byte arrays are
        big-endian (empirically verified: P*Q == N holds when read big-endian), the
        same convention as DER INTEGERs, so the parsed magnitudes can be passed to
        RSA.ImportParameters unchanged.
    #>
    param([Parameter(Mandatory = $true)][byte[]]$Spki)

    $outer = Get-DerTlvAt -Data $Spki -Offset 0
    if ($outer.Tag -ne 0x30) { throw 'SPKI: outer structure is not a SEQUENCE.' }
    $alg = Get-DerTlvAt -Data $Spki -Offset $outer.ContentOffset
    if ($alg.Tag -ne 0x30) { throw 'SPKI: AlgorithmIdentifier is not a SEQUENCE.' }

    # AlgorithmIdentifier must name rsaEncryption: OID 1.2.840.113549.1.1.1
    $oid = [byte[]](0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01)
    if ($alg.Length -lt $oid.Length) { throw 'SPKI: AlgorithmIdentifier too short.' }
    for ($i = 0; $i -lt $oid.Length; $i++) {
        if ($Spki[$alg.ContentOffset + $i] -ne $oid[$i]) { throw 'SPKI: algorithm is not rsaEncryption.' }
    }

    $bits = Get-DerTlvAt -Data $Spki -Offset $alg.End
    if ($bits.Tag -ne 0x03) { throw 'SPKI: expected a BIT STRING.' }
    if ($bits.Length -lt 1 -or $Spki[$bits.ContentOffset] -ne 0) { throw 'SPKI: unexpected BIT STRING unused-bits count.' }
    $inner = Get-DerTlvAt -Data $Spki -Offset ($bits.ContentOffset + 1)
    if ($inner.Tag -ne 0x30 -or $inner.End -ne $bits.End) { throw 'SPKI: inner RSAPublicKey SEQUENCE is malformed.' }
    $modTlv = Get-DerTlvAt -Data $Spki -Offset $inner.ContentOffset
    if ($modTlv.Tag -ne 0x02) { throw 'SPKI: modulus is not an INTEGER.' }
    $expTlv = Get-DerTlvAt -Data $Spki -Offset $modTlv.End
    if ($expTlv.Tag -ne 0x02 -or $expTlv.End -ne $inner.End) { throw 'SPKI: RSAPublicKey structure is malformed.' }

    $parameters = New-Object System.Security.Cryptography.RSAParameters
    $parameters.Modulus = Get-DerIntegerMagnitude -Data $Spki -ContentOffset $modTlv.ContentOffset -End $modTlv.End
    $parameters.Exponent = Get-DerIntegerMagnitude -Data $Spki -ContentOffset $expTlv.ContentOffset -End $expTlv.End
    return $parameters
}

# ---------- Encrypted private key file ("ABUPRK2"; legacy "ABUPRK1" read-only) ----------

function Save-EncryptedPrivateKey {
    <#
        Writes the authenticated ABUPRK2 format:
          magic(7) | salt(16) | iterations(4 LE) | iv(16) | ciphertext | mac(32)
        Encryption: AES-256-CBC/PKCS7. Authentication: HMAC-SHA256 (encrypt-then-MAC)
        over magic||salt||iterations||iv||ciphertext with an INDEPENDENT MAC key.
    #>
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
    $aes = $null
    $hmac = $null
    try {
        $salt = New-Object byte[] 16
        $iv = New-Object byte[] 16
        $rng.GetBytes($salt)
        $rng.GetBytes($iv)

        $derived = Get-DerivedKeyMaterial -Password $Password -Salt $salt -Iterations $Iterations
        try {
            $aes = [System.Security.Cryptography.Aes]::Create()
            $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
            $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
            $aes.KeySize = 256
            $aes.Key = $derived.EncryptionKey
            $aes.IV = $iv
            $encryptor = $aes.CreateEncryptor()
            $cipher = $encryptor.TransformFinalBlock($plainBytes, 0, $plainBytes.Length)
            $encryptor.Dispose()

            # Encrypt-then-MAC: authenticate the ENTIRE envelope (magic through ciphertext).
            $envelope = New-Object System.Collections.Generic.List[byte]
            foreach ($b in $script:UpdateSigningMagicV2) { $envelope.Add($b) }
            foreach ($b in $salt) { $envelope.Add($b) }
            foreach ($b in [System.BitConverter]::GetBytes([uint32]$Iterations)) { $envelope.Add($b) }
            foreach ($b in $iv) { $envelope.Add($b) }
            foreach ($b in $cipher) { $envelope.Add($b) }

            $hmac = New-Object System.Security.Cryptography.HMACSHA256
            $hmac.Key = $derived.MacKey
            $mac = $hmac.ComputeHash($envelope.ToArray())
            foreach ($b in $mac) { $envelope.Add($b) }

            $dir = Split-Path -Parent $Path
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            [System.IO.File]::WriteAllBytes($Path, $envelope.ToArray())
        }
        finally {
            if ($null -ne $aes) { $aes.Dispose() }
            if ($null -ne $hmac) { $hmac.Dispose() }
        }
    }
    finally {
        $rng.Dispose()
    }
}

function Read-EncryptedPrivateKey {
    <#
        Reads an ABUPRK2 file (verifies the HMAC-SHA256 envelope MAC in constant time
        BEFORE decrypting; rejects tampered/wrong-password files). Legacy ABUPRK1 files
        (no integrity protection) are still accepted, with a warning recommending a
        re-save; they are never written by these tools any more.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Password
    )
    $all = [System.IO.File]::ReadAllBytes($Path)
    $magicLen = $script:UpdateSigningMagicV2.Length # both magics are 7 bytes
    if ($all.Length -lt ($magicLen + 36)) { throw 'Private key file is truncated.' }

    $isV2 = $true
    for ($i = 0; $i -lt $magicLen; $i++) {
        $expected = $script:UpdateSigningMagicV2[$i]
        if ($all[$i] -ne $expected) { $isV2 = $false; break }
    }
    if (-not $isV2) {
        for ($i = 0; $i -lt $magicLen; $i++) {
            if ($all[$i] -ne $script:UpdateSigningMagic[$i]) {
                throw 'Private key file has an unknown format (bad magic).'
            }
        }
        Write-Warning 'Private key file uses the LEGACY unauthenticated format (ABUPRK1). Re-save it with tools/New-UpdateSigningKey.ps1 to upgrade to ABUPRK2 (AES-256-CBC + HMAC-SHA256).'
    }

    # Header layout: magic(7) | salt(16) | iterations(4 LE) | iv(16) | ciphertext [| mac(32)].
    $salt = [byte[]]($all[$magicLen..($magicLen + 15)])
    $iterations = [System.BitConverter]::ToUInt32($all, $magicLen + 16)
    $iv = [byte[]]($all[($magicLen + 20)..($magicLen + 35)])

    $derived = Get-DerivedKeyMaterial -Password $Password -Salt $salt -Iterations ([int]$iterations)
    $hmac = $null
    $aes = $null
    try {
        if ($isV2) {
            if ($all.Length -lt ($magicLen + 36 + 32)) { throw 'ABUPRK2 private key file is truncated (no MAC).' }
            $cipherLen = $all.Length - ($magicLen + 36) - 32
            $cipher = [byte[]]($all[($magicLen + 36)..($magicLen + 36 + $cipherLen - 1)])
            $storedMac = [byte[]]($all[($all.Length - 32)..($all.Length - 1)])

            # Authenticate the entire envelope BEFORE any decryption attempt.
            $envelope = New-Object System.Collections.Generic.List[byte]
            foreach ($b in $script:UpdateSigningMagicV2) { $envelope.Add($b) }
            foreach ($b in $salt) { $envelope.Add($b) }
            foreach ($b in [System.BitConverter]::GetBytes([uint32]$iterations)) { $envelope.Add($b) }
            foreach ($b in $iv) { $envelope.Add($b) }
            foreach ($b in $cipher) { $envelope.Add($b) }

            $hmac = New-Object System.Security.Cryptography.HMACSHA256
            $hmac.Key = $derived.MacKey
            $computedMac = $hmac.ComputeHash($envelope.ToArray())
            if (-not (Test-ConstantTimeEquals -Left $computedMac -Right $storedMac)) {
                throw 'Private key file failed authentication (wrong password or tampered file).'
            }
        }
        else {
            $cipher = [byte[]]($all[($magicLen + 36)..($all.Length - 1)])
        }

        $aes = [System.Security.Cryptography.Aes]::Create()
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $aes.KeySize = 256
        $aes.Key = $derived.EncryptionKey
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
        if ($null -ne $hmac) { $hmac.Dispose() }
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