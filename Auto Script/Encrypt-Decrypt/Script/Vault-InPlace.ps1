<#
.SYNOPSIS
  Streamed in-place encrypt/decrypt tool (no 2 GB file limit) with
  auto-elevation to Administrator, interactive startup prompts,
  hidden background execution, and scheduled startup task support.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet("Encrypt", "Decrypt")]
    [string]$Mode,

    [Parameter(Mandatory = $false)]
    [string]$TargetPath,

    [Parameter(Mandatory = $false)]
    [string]$PasswordEnvVar,

    [Parameter(Mandatory = $false)]
    [switch]$BackgroundWorker,

    [Parameter(Mandatory = $false)]
    [string]$StatusFile = "$env:TEMP\vault_inplace_status.json",

    [Parameter(Mandatory = $false)]
    [switch]$NoPause,

    [Parameter(Mandatory = $false)]
    [switch]$NoElevate
)

$ErrorActionPreference = "Stop"
$ChunkSize = 4194304

function Test-IsAdministrator {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Request-AdministratorElevation {
    param(
        [string]$ScriptPath,
        [string]$StatusPath
    )

    if (-not $BackgroundWorker -and -not $NoElevate -and -not (Test-IsAdministrator)) {
        $resolvedScript = if (-not [string]::IsNullOrWhiteSpace($ScriptPath)) {
            $ScriptPath
        }
        else {
            "C:\Encrypt-Decrypt\Script\Vault-InPlace.ps1"
        }

        $argList = "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$resolvedScript`" -StatusFile `"$StatusPath`" -NoElevate"
        Start-Process -FilePath "powershell.exe" -ArgumentList $argList -Verb RunAs | Out-Null
        exit 0
    }
}

function Clear-TempVaultPassword {
    param([string]$EnvVarName)

    if (-not [string]::IsNullOrWhiteSpace($EnvVarName)) {
        [System.Environment]::SetEnvironmentVariable($EnvVarName, $null, "User")
        [System.Environment]::SetEnvironmentVariable($EnvVarName, $null, "Machine")
        [System.Environment]::SetEnvironmentVariable($EnvVarName, $null, "Process")
    }
}

function Get-SecretPassword {
    param([string]$EnvVarName)

    if (-not [string]::IsNullOrWhiteSpace($EnvVarName)) {
        $val = [System.Environment]::GetEnvironmentVariable($EnvVarName, "User")
        if (-not [string]::IsNullOrEmpty($val)) {
            if ($EnvVarName -eq "VAULT_BG_TEMP_PASS") {
                [System.Environment]::SetEnvironmentVariable($EnvVarName, $null, "User")
            }
            return $val
        }

        $val = [System.Environment]::GetEnvironmentVariable($EnvVarName, "Machine")
        if (-not [string]::IsNullOrEmpty($val)) {
            return $val
        }

        $val = [System.Environment]::GetEnvironmentVariable($EnvVarName, "Process")
        if (-not [string]::IsNullOrEmpty($val)) {
            [System.Environment]::SetEnvironmentVariable($EnvVarName, $null, "Process")
            return $val
        }

        throw "Environment variable '$EnvVarName' is missing or empty."
    }

    $sec = Read-Host -Prompt "Enter password" -AsSecureString
    $bstr = [System.IntPtr]::Zero
    try {
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        return [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    }
    finally {
        if ($bstr -ne [System.IntPtr]::Zero) {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    }
}

function Derive-MasterKeys {
    param(
        [Parameter(Mandatory = $true)][string]$Password,
        [Parameter(Mandatory = $true)][byte[]]$Salt,
        [int]$Iterations = 100000
    )

    $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes(
        $Password, $Salt, $Iterations, [System.Security.Cryptography.HashAlgorithmName]::SHA256
    )
    try {
        $raw = $kdf.GetBytes(64)
        return @{
            EncKey  = $raw[0..31]
            HmacKey = $raw[32..63]
        }
    }
    finally {
        $kdf.Dispose()
    }
}

function Test-ByteArrayEqual {
    param([byte[]]$A, [byte[]]$B)
    if ($null -eq $A -or $null -eq $B -or $A.Length -ne $B.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $A.Length; $i++) {
        $diff = $diff -bor ($A[$i] -bxor $B[$i])
    }
    return ($diff -eq 0)
}

function Write-StatusSnapshot {
    param(
        [string]$Path,
        [string]$State,
        [string]$CurrentMode,
        [string]$Target,
        [int]$Processed,
        [int]$Total,
        [int]$Percent,
        [string]$CurrentFile,
        [string]$ErrorMessage = "",
        [bool]$HideFileDetails = $false
    )

    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $shownFile = if ($HideFileDetails) { "[Hidden]" } else { $CurrentFile }

    $obj = [ordered]@{
        State       = $State
        Mode        = $CurrentMode
        TargetPath  = $Target
        Processed   = $Processed
        Total       = $Total
        Percent     = $Percent
        CurrentFile = $shownFile
        Error       = $ErrorMessage
        UpdatedAt   = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    }

    $tempStatus = "$Path.tmp"
    $obj | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $tempStatus -Encoding UTF8
    Move-Item -LiteralPath $tempStatus -Destination $Path -Force
}

function Flush-StreamToSinkAndHmac {
    param(
        [System.IO.MemoryStream]$BufferStream,
        [System.IO.FileStream]$OutStream,
        [System.Security.Cryptography.HMACSHA256]$HmacObj,
        [int]$CopyBufSize = 4194304
    )

    if ($BufferStream.Length -le 0) { return }
    $BufferStream.Position = 0
    $copyBuf = New-Object byte[] $CopyBufSize
    while (($n = $BufferStream.Read($copyBuf, 0, $copyBuf.Length)) -gt 0) {
        $OutStream.Write($copyBuf, 0, $n)
        [void]$HmacObj.TransformBlock($copyBuf, 0, $n, $copyBuf, 0)
    }
    $BufferStream.SetLength(0)
    $BufferStream.Position = 0
}

function Encrypt-FileStreamed {
    param(
        [string]$FilePath,
        [byte[]]$EncKey,
        [byte[]]$HmacKey,
        [System.Security.Cryptography.RandomNumberGenerator]$Rng,
        [int]$BufferSize = 4194304
    )

    $tempPath = "$FilePath.tmp_enc"
    $magic = [System.Text.Encoding]::ASCII.GetBytes("VLTSTR2`0")
    $fileSalt = New-Object byte[] 16
    $Rng.GetBytes($fileSalt)

    $aes = [System.Security.Cryptography.Aes]::Create()
    $aes.KeySize = 256
    $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key     = $EncKey
    $aes.GenerateIV()
    [byte[]]$iv = $aes.IV

    $hmacObj = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList @(,$HmacKey)
    $emptyBuf = New-Object byte[] 0

    $inFs = $null
    $outFs = $null
    $encryptor = $null
    $cipherMs = $null
    $cs = $null

    try {
        $inFs  = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $outFs = [System.IO.File]::Open($tempPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)

        $outFs.Write($magic, 0, $magic.Length)
        $outFs.Write($fileSalt, 0, $fileSalt.Length)
        $outFs.Write($iv, 0, $iv.Length)

        [void]$hmacObj.TransformBlock($magic, 0, $magic.Length, $magic, 0)
        [void]$hmacObj.TransformBlock($fileSalt, 0, $fileSalt.Length, $fileSalt, 0)
        [void]$hmacObj.TransformBlock($iv, 0, $iv.Length, $iv, 0)

        $encryptor = $aes.CreateEncryptor()
        $cipherMs = New-Object System.IO.MemoryStream
        $cs = New-Object System.Security.Cryptography.CryptoStream($cipherMs, $encryptor, [System.Security.Cryptography.CryptoStreamMode]::Write)

        $plainChunk = New-Object byte[] $BufferSize
        while (($bytesRead = $inFs.Read($plainChunk, 0, $plainChunk.Length)) -gt 0) {
            $cs.Write($plainChunk, 0, $bytesRead)
            if ($cipherMs.Length -ge $BufferSize) {
                Flush-StreamToSinkAndHmac -BufferStream $cipherMs -OutStream $outFs -HmacObj $hmacObj -CopyBufSize $BufferSize
            }
        }

        $cs.FlushFinalBlock()
        Flush-StreamToSinkAndHmac -BufferStream $cipherMs -OutStream $outFs -HmacObj $hmacObj -CopyBufSize $BufferSize

        [void]$hmacObj.TransformFinalBlock($emptyBuf, 0, 0)
        [byte[]]$mac = $hmacObj.Hash
        $outFs.Write($mac, 0, $mac.Length)

        if ($null -ne $cs) { $cs.Dispose(); $cs = $null }
        if ($null -ne $cipherMs) { $cipherMs.Dispose(); $cipherMs = $null }
        if ($null -ne $encryptor) { $encryptor.Dispose(); $encryptor = $null }
        $hmacObj.Dispose(); $hmacObj = $null
        $inFs.Dispose(); $inFs = $null
        $outFs.Dispose(); $outFs = $null
        $aes.Dispose(); $aes = $null

        $finalEncryptedPath = "$FilePath.enc"
        if (Test-Path -LiteralPath $finalEncryptedPath) {
            Remove-Item -LiteralPath $finalEncryptedPath -Force
        }
        Move-Item -LiteralPath $tempPath -Destination $finalEncryptedPath -Force
        Remove-Item -LiteralPath $FilePath -Force
    }
    catch {
        if ($null -ne $cs) { $cs.Dispose() }
        if ($null -ne $cipherMs) { $cipherMs.Dispose() }
        if ($null -ne $encryptor) { $encryptor.Dispose() }
        if ($null -ne $hmacObj) { $hmacObj.Dispose() }
        if ($null -ne $inFs) { $inFs.Dispose() }
        if ($null -ne $outFs) { $outFs.Dispose() }
        if ($null -ne $aes) { $aes.Dispose() }
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Decrypt-FileStreamed {
    param(
        [string]$EncryptedFilePath,
        [string]$Password,
        [byte[]]$SessionEncKey,
        [byte[]]$SessionHmacKey,
        [hashtable]$LegacyCache,
        [int]$BufferSize = 4194304
    )

    if (-not $EncryptedFilePath.EndsWith(".enc", [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    $restoredPath = $EncryptedFilePath.Substring(0, $EncryptedFilePath.Length - 4)
    $tempPath     = "$restoredPath.tmp_dec"
    $magicBytes   = [System.Text.Encoding]::ASCII.GetBytes("VLTSTR2`0")
    $emptyBuf     = New-Object byte[] 0

    $inFs = $null
    try {
        $inFs = [System.IO.File]::Open($EncryptedFilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $fileLen = $inFs.Length

        $headerCheck = New-Object byte[] 8
        $isStreamed = $false
        if ($fileLen -ge 88) {
            $readHdr = $inFs.Read($headerCheck, 0, 8)
            if ($readHdr -eq 8 -and (Test-ByteArrayEqual -A $headerCheck -B $magicBytes)) {
                $isStreamed = $true
            }
        }

        if ($isStreamed) {
            $fileSalt = New-Object byte[] 16
            $iv       = New-Object byte[] 16
            [void]$inFs.Read($fileSalt, 0, 16)
            [void]$inFs.Read($iv, 0, 16)

            $cipherStart = 40
            $macSize     = 32
            $cipherLen   = $fileLen - $cipherStart - $macSize

            $storedMac = New-Object byte[] 32
            $inFs.Seek($fileLen - $macSize, [System.IO.SeekOrigin]::Begin) | Out-Null
            [void]$inFs.Read($storedMac, 0, 32)

            $hmacObj = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList @(,$SessionHmacKey)
            try {
                [void]$hmacObj.TransformBlock($magicBytes, 0, $magicBytes.Length, $magicBytes, 0)
                [void]$hmacObj.TransformBlock($fileSalt, 0, $fileSalt.Length, $fileSalt, 0)
                [void]$hmacObj.TransformBlock($iv, 0, $iv.Length, $iv, 0)

                $inFs.Seek($cipherStart, [System.IO.SeekOrigin]::Begin) | Out-Null
                $remaining = $cipherLen
                $buf = New-Object byte[] $BufferSize
                while ($remaining -gt 0) {
                    $toRead = [int][Math]::Min($remaining, $buf.Length)
                    $r = $inFs.Read($buf, 0, $toRead)
                    if ($r -le 0) { break }
                    [void]$hmacObj.TransformBlock($buf, 0, $r, $buf, 0)
                    $remaining -= $r
                }
                [void]$hmacObj.TransformFinalBlock($emptyBuf, 0, 0)
                $computedMac = $hmacObj.Hash
            }
            finally {
                $hmacObj.Dispose()
            }

            if (-not (Test-ByteArrayEqual -A $storedMac -B $computedMac)) {
                throw "Wrong password or corrupted file: '$EncryptedFilePath'"
            }

            $aes = [System.Security.Cryptography.Aes]::Create()
            $aes.KeySize = 256
            $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
            $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
            $aes.Key     = $SessionEncKey
            $aes.IV      = $iv

            $dec = $aes.CreateDecryptor()
            $outFs = [System.IO.File]::Open($tempPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $inFs.Seek($cipherStart, [System.IO.SeekOrigin]::Begin) | Out-Null
                $remaining = $cipherLen
                $cBuf = New-Object byte[] $BufferSize
                while ($remaining -gt 0) {
                    $toRead = [int][Math]::Min($remaining, $cBuf.Length)
                    $r = $inFs.Read($cBuf, 0, $toRead)
                    if ($r -le 0) { break }
                    $pBuf = New-Object byte[] ($r + 32)
                    $w = $dec.TransformBlock($cBuf, 0, $r, $pBuf, 0)
                    if ($w -gt 0) {
                        $outFs.Write($pBuf, 0, $w)
                    }
                    $remaining -= $r
                }
                $finalPlain = $dec.TransformFinalBlock($emptyBuf, 0, 0)
                if ($finalPlain.Length -gt 0) {
                    $outFs.Write($finalPlain, 0, $finalPlain.Length)
                }
            }
            finally {
                $dec.Dispose()
                $outFs.Dispose()
                $aes.Dispose()
            }
        }
        else {
            $inFs.Dispose(); $inFs = $null
            [byte[]]$all = [System.IO.File]::ReadAllBytes($EncryptedFilePath)
            if ($all.Length -lt 80) {
                throw "File '$EncryptedFilePath' is too small or not a valid .enc file."
            }

            [byte[]]$fileSalt = New-Object byte[] 16
            [System.Buffer]::BlockCopy($all, 0, $fileSalt, 0, 16)
            [byte[]]$iv = New-Object byte[] 16
            [System.Buffer]::BlockCopy($all, 16, $iv, 0, 16)

            $macStart  = $all.Length - 32
            $cipherLen = $macStart - 32
            [byte[]]$cipher = New-Object byte[] $cipherLen
            [System.Buffer]::BlockCopy($all, 32, $cipher, 0, $cipherLen)

            [byte[]]$storedMac = New-Object byte[] 32
            [System.Buffer]::BlockCopy($all, $macStart, $storedMac, 0, 32)

            [byte[]]$payload = New-Object byte[] $macStart
            [System.Buffer]::BlockCopy($all, 0, $payload, 0, $macStart)

            $hmacObj = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList @(,$SessionHmacKey)
            try { $computedMac = $hmacObj.ComputeHash($payload) } finally { $hmacObj.Dispose() }

            $useEncKey = $SessionEncKey
            if (-not (Test-ByteArrayEqual -A $storedMac -B $computedMac)) {
                $saltHex = [System.BitConverter]::ToString($fileSalt)
                if (-not $LegacyCache.ContainsKey($saltHex)) {
                    $LegacyCache[$saltHex] = Derive-MasterKeys -Password $Password -Salt $fileSalt -Iterations 200000
                }
                $legacyKeys = $LegacyCache[$saltHex]
                $hmacLeg = New-Object System.Security.Cryptography.HMACSHA256 -ArgumentList @(,$legacyKeys.HmacKey)
                try { $legacyMac = $hmacLeg.ComputeHash($payload) } finally { $hmacLeg.Dispose() }

                if (Test-ByteArrayEqual -A $storedMac -B $legacyMac) {
                    $useEncKey = $legacyKeys.EncKey
                }
                else {
                    throw "Wrong password or corrupted file: '$EncryptedFilePath'"
                }
            }

            $aes = [System.Security.Cryptography.Aes]::Create()
            $aes.KeySize = 256
            $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
            $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
            $aes.Key     = $useEncKey
            $aes.IV      = $iv

            $ms = New-Object System.IO.MemoryStream
            try {
                $cs = New-Object System.Security.Cryptography.CryptoStream(
                    $ms, $aes.CreateDecryptor(), [System.Security.Cryptography.CryptoStreamMode]::Write
                )
                $cs.Write($cipher, 0, $cipher.Length)
                $cs.FlushFinalBlock()
                [byte[]]$plain = $ms.ToArray()
                $cs.Dispose()
            }
            finally {
                $ms.Dispose()
                $aes.Dispose()
            }
            [System.IO.File]::WriteAllBytes($tempPath, $plain)
        }

        if ($null -ne $inFs) { $inFs.Dispose(); $inFs = $null }

        if (Test-Path -LiteralPath $restoredPath) {
            Remove-Item -LiteralPath $restoredPath -Force
        }
        Move-Item -LiteralPath $tempPath -Destination $restoredPath -Force
        Remove-Item -LiteralPath $EncryptedFilePath -Force
        return $true
    }
    catch {
        if ($null -ne $inFs) { $inFs.Dispose() }
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Start-HiddenWorker {
    param(
        [string]$WorkerMode,
        [string]$ResolvedTarget,
        [string]$PlainPassword,
        [string]$OutStatusFile
    )

    $scriptFile = if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
        $PSCommandPath
    }
    else {
        "C:\Encrypt-Decrypt\Script\Vault-InPlace.ps1"
    }

    $errLog = Join-Path -Path $env:TEMP -ChildPath "vault_worker_error.log"
    if (Test-Path -LiteralPath $errLog) {
        Remove-Item -LiteralPath $errLog -Force -ErrorAction SilentlyContinue
    }

    Write-StatusSnapshot -Path $OutStatusFile -State "Starting" -CurrentMode $WorkerMode -Target $ResolvedTarget -Processed 0 -Total 0 -Percent 0 -CurrentFile "" -HideFileDetails $true

    $escapedScript = $scriptFile.Replace("'", "''")
    $escapedTarget = $ResolvedTarget.Replace("'", "''")
    $escapedStatus = $OutStatusFile.Replace("'", "''")
    $escapedPass   = $PlainPassword.Replace("'", "''")
    $escapedErrLog = $errLog.Replace("'", "''")

    $innerCmd = @"
`$ErrorActionPreference = 'Stop'
try {
    `$env:VAULT_BG_TEMP_PASS = '$escapedPass'
    & '$escapedScript' -Mode '$WorkerMode' -TargetPath '$escapedTarget' -PasswordEnvVar 'VAULT_BG_TEMP_PASS' -StatusFile '$escapedStatus' -BackgroundWorker -NoPause -NoElevate
}
catch {
    "`$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') : `$(`$_.Exception.ToString())" | Out-File -FilePath '$escapedErrLog' -Encoding UTF8 -Append
}
finally {
    Remove-Item Env:\VAULT_BG_TEMP_PASS -ErrorAction SilentlyContinue
}
"@

    $bytes = [System.Text.Encoding]::Unicode.GetBytes($innerCmd)
    $encoded = [System.Convert]::ToBase64String($bytes)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "powershell.exe"
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -EncodedCommand $encoded"
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $psi.CreateNoWindow = $true
    $psi.UseShellExecute = $false

    [System.Diagnostics.Process]::Start($psi) | Out-Null
}

function Register-ScheduledVaultTask {
    param(
        [string]$TaskMode,
        [string]$ResolvedTarget,
        [string]$PasswordValue,
        [datetime]$RunOnOrAfterDate
    )

    $taskName = "VaultInPlaceJob_" + ([System.Guid]::NewGuid().ToString("N").Substring(0, 8))
    $secretFile = Join-Path -Path $env:APPDATA -ChildPath "VaultInPlace_$taskName.sec"

    $secStr = ConvertTo-SecureString -String $PasswordValue -AsPlainText -Force
    $encPassStr = ConvertFrom-SecureString -SecureString $secStr
    Set-Content -LiteralPath $secretFile -Value $encPassStr -Encoding UTF8

    $mainScript = if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
        $PSCommandPath
    }
    else {
        "C:\Encrypt-Decrypt\Script\Vault-InPlace.ps1"
    }

    $runnerScript = Join-Path -Path $env:APPDATA -ChildPath "VaultInPlace_$taskName.ps1"
    $runnerCode = @"
`$ErrorActionPreference = 'Stop'
`$secPath = '$($secretFile.Replace("'", "''"))'
`$mainScript = '$($mainScript.Replace("'", "''"))'
`$startDate = [datetime]'$($RunOnOrAfterDate.ToString("yyyy-MM-dd"))'

if ((Get-Date).Date -lt `$startDate.Date) {
    exit 0
}

`$encStr = Get-Content -LiteralPath `$secPath -Raw
`$sec = ConvertTo-SecureString `$encStr
`$bstr = [System.IntPtr]::Zero
try {
    `$bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR(`$sec)
    `$plain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto(`$bstr)
    [System.Environment]::SetEnvironmentVariable('VAULT_BG_TEMP_PASS', `$plain, 'Process')
}
finally {
    if (`$bstr -ne [System.IntPtr]::Zero) {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR(`$bstr)
    }
}

& `$mainScript -Mode '$TaskMode' -TargetPath '$($ResolvedTarget.Replace("'", "''"))' -PasswordEnvVar 'VAULT_BG_TEMP_PASS' -BackgroundWorker -NoPause -NoElevate
"@
    Set-Content -LiteralPath $runnerScript -Value $runnerCode -Encoding UTF8

    $action = New-ScheduledTaskAction `
        -Execute "powershell.exe" `
        -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$runnerScript`""

    $trigger = New-ScheduledTaskTrigger -AtStartup
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable

    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Description "VaultInPlace startup job (on or after $($RunOnOrAfterDate.ToString('yyyy-MM-dd')))" | Out-Null
    return $taskName
}

function Prompt-ScheduleDateWithin32Days {
    $today = (Get-Date).Date
    $maxDate = $today.AddDays(32)

    Write-Host ""
    Write-Host "Select a start date between $($today.ToString('yyyy-MM-dd')) and $($maxDate.ToString('yyyy-MM-dd')) (within next 32 days):" -ForegroundColor Cyan
    Write-Host "  0 = Today ($($today.ToString('yyyy-MM-dd')))"
    Write-Host "  1 = Tomorrow ($($today.AddDays(1).ToString('yyyy-MM-dd')))"
    Write-Host "  7 = In 7 days ($($today.AddDays(7).ToString('yyyy-MM-dd')))"
    Write-Host " 32 = In 32 days ($($maxDate.ToString('yyyy-MM-dd')))"

    while ($true) {
        $raw = Read-Host "Enter number of days from today (0-32) or date (YYYY-MM-DD)"
        $raw = $raw.Trim()

        if ($raw -match '^\d+$') {
            $days = [int]$raw
            if ($days -ge 0 -and $days -le 32) {
                return $today.AddDays($days)
            }
        }
        else {
            $parsed = [datetime]::MinValue
            if ([datetime]::TryParse($raw, [ref]$parsed)) {
                $d = $parsed.Date
                if ($d -ge $today -and $d -le $maxDate) {
                    return $d
                }
            }
        }

        Write-Host "Invalid date. Enter a number from 0 to 32 or a date from $($today.ToString('yyyy-MM-dd')) to $($maxDate.ToString('yyyy-MM-dd'))." -ForegroundColor Yellow
    }
}

Request-AdministratorElevation -ScriptPath $PSCommandPath -StatusPath $StatusFile

if (-not $BackgroundWorker) {
    if (-not $Mode) {
        $choice = Read-Host "Encrypt or Decrypt? [E = Encrypt, D = Decrypt]"
        if ($choice -match '^(d|decrypt)$') { $Mode = "Decrypt" } else { $Mode = "Encrypt" }
    }

    if (-not $TargetPath) {
        $TargetPath = Read-Host "Enter full folder path"
    }
    $TargetPath = $TargetPath.Trim('"').Trim("'")
    $resolvedStartPath = (Resolve-Path -LiteralPath $TargetPath -ErrorAction Stop).Path.TrimEnd('\', '/')

    $enteredPassword = Get-SecretPassword -EnvVarName $PasswordEnvVar

    $whenChoice = Read-Host "Do you want to run Now or Schedule for Later? [N = Now, L = Later (within 32 days)]"
    if ($whenChoice -match '^(l|later|s|schedule)$') {
        $chosenDate = Prompt-ScheduleDateWithin32Days
        $createdTask = Register-ScheduledVaultTask -TaskMode $Mode -ResolvedTarget $resolvedStartPath -PasswordValue $enteredPassword -RunOnOrAfterDate $chosenDate
        $enteredPassword = $null

        Write-Host ""
        Write-Host "Scheduled startup background task '$createdTask' for on or after $($chosenDate.ToString('yyyy-MM-dd'))." -ForegroundColor Green
        Write-Host "Saved password will be used automatically on startup without asking again." -ForegroundColor Cyan
        if (-not $NoPause) { Read-Host "Press Enter to exit" | Out-Null }
        return
    }

    Start-HiddenWorker -WorkerMode $Mode -ResolvedTarget $resolvedStartPath -PlainPassword $enteredPassword -OutStatusFile $StatusFile
    $enteredPassword = $null

    Write-Host ""
    Write-Host "Started $Mode in background." -ForegroundColor Green
    if (-not $NoPause) { Read-Host "Press Enter to exit" | Out-Null }
    return
}

$resolvedTarget = ""
$processed = 0
$total = 0
$keys = $null

try {
    $TargetPath = $TargetPath.Trim('"').Trim("'")
    $resolvedTarget = (Resolve-Path -LiteralPath $TargetPath).Path.TrimEnd('\', '/')
    $password = Get-SecretPassword -EnvVarName $PasswordEnvVar

    Write-StatusSnapshot -Path $StatusFile -State "Running" -CurrentMode $Mode -Target $resolvedTarget -Processed 0 -Total 0 -Percent 0 -CurrentFile "" -HideFileDetails $true

    $allFiles = @(Get-ChildItem -LiteralPath $resolvedTarget -Recurse -File -Force)
    foreach ($tmp in ($allFiles | Where-Object { $_.Name.EndsWith(".tmp_enc") -or $_.Name.EndsWith(".tmp_dec") })) {
        Remove-Item -LiteralPath $tmp.FullName -Force -ErrorAction SilentlyContinue
    }

    $allFiles = @(Get-ChildItem -LiteralPath $resolvedTarget -Recurse -File -Force)
    if ($Mode -eq "Encrypt") {
        $workFiles = @($allFiles | Where-Object { $_.Extension -ine ".enc" })
    }
    else {
        $workFiles = @($allFiles | Where-Object { $_.Extension -ieq ".enc" })
    }

    $total = $workFiles.Count
    $sessionSalt = [System.Text.Encoding]::UTF8.GetBytes("VaultInPlaceSessionSaltV1!")
    $keys = Derive-MasterKeys -Password $password -Salt $sessionSalt -Iterations 100000
    $legacyCache = @{}

    if ($total -eq 0) {
        $password = $null
        Write-StatusSnapshot -Path $StatusFile -State "Completed" -CurrentMode $Mode -Target $resolvedTarget -Processed 0 -Total 0 -Percent 100 -CurrentFile "" -HideFileDetails $true
    }
    else {
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try {
            for ($i = 0; $i -lt $total; $i++) {
                $f = $workFiles[$i]
                if ($Mode -eq "Encrypt") {
                    Encrypt-FileStreamed -FilePath $f.FullName -EncKey $keys.EncKey -HmacKey $keys.HmacKey -Rng $rng -BufferSize $ChunkSize
                }
                else {
                    [void](Decrypt-FileStreamed -EncryptedFilePath $f.FullName -Password $password -SessionEncKey $keys.EncKey -SessionHmacKey $keys.HmacKey -LegacyCache $legacyCache -BufferSize $ChunkSize)
                }

                $processed++
                $pct = [int][Math]::Floor(($processed / $total) * 100)

                if ($processed -eq $total -or $processed % 5 -eq 0 -or $total -le 50) {
                    Write-StatusSnapshot -Path $StatusFile -State "Running" -CurrentMode $Mode -Target $resolvedTarget -Processed $processed -Total $total -Percent $pct -CurrentFile "" -HideFileDetails $true
                }
            }
        }
        finally {
            $password = $null
            $rng.Dispose()
        }

        Write-StatusSnapshot -Path $StatusFile -State "Completed" -CurrentMode $Mode -Target $resolvedTarget -Processed $processed -Total $total -Percent 100 -CurrentFile "" -HideFileDetails $true
    }
}
catch {
    Write-StatusSnapshot -Path $StatusFile -State "Failed" -CurrentMode $Mode -Target $resolvedTarget -Processed $processed -Total $total -Percent 0 -CurrentFile "" -ErrorMessage $_.Exception.Message -HideFileDetails $true
}
finally {
    Clear-TempVaultPassword -EnvVarName $PasswordEnvVar
    if ($null -ne $keys) {
        if ($null -ne $keys.EncKey) { [System.Array]::Clear($keys.EncKey, 0, $keys.EncKey.Length) }
        if ($null -ne $keys.HmacKey) { [System.Array]::Clear($keys.HmacKey, 0, $keys.HmacKey.Length) }
    }
}