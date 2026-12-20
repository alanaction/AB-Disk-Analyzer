# Test-NativeProcessHandling.ps1 — STEP 69B.2.7 regression battery for
# tools\NativeCommandCapture.ps1 (Invoke-NativeCapture + argument quoting).
#
# Proves, on THIS machine only (no network, no remote host, no production):
#   N1  benign native stderr output does NOT become a terminating exception,
#       even under $ErrorActionPreference = 'Stop' (the exact failure mode of
#       the interrupted first native Debian installation attempt), while the
#       real exit code 0 is preserved;
#   N2  a genuine non-zero native exit code is preserved (never lost);
#   N3  heavy SIMULTANEOUS stdout+stderr output is captured completely without
#       pipe deadlock;
#   N4  the timeout is enforced: the process is killed and TimedOut is reported;
#   N5  argument quoting (ConvertTo-NativeArgument) satisfies the Windows CRT
#       parsing rules for spaces, embedded quotes and trailing backslashes;
#   N6  the OLD pattern (`& exe ... 2>&1` under EAP=Stop) demonstrably fails
#       on native stderr — documenting WHY the capture helper exists — while
#       the NEW pattern succeeds on the identical command;
#   N7  stdin is closed immediately: a native command that would otherwise
#       block reading stdin completes instead of hanging.
#
# Exit code: 0 = all checks passed, 1 = at least one check failed.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Passed = 0
$script:Failed = 0

function Check {
    param([string]$Id, [string]$Name, [bool]$Ok, [string]$Detail = '')
    if ($Ok) {
        $script:Passed++
        Write-Host ("  [PASS] {0} {1}" -f $Id, $Name)
    } else {
        $script:Failed++
        Write-Host ("  [FAIL] {0} {1} :: {2}" -f $Id, $Name, $Detail)
    }
}

. (Join-Path $PSScriptRoot 'NativeCommandCapture.ps1')

Write-Host '=== Test-NativeProcessHandling (STEP 69B.2.7) ==='
Write-Host ("ErrorActionPreference under test: {0}" -f $ErrorActionPreference)

$cmd = "$env:ComSpec"   # cmd.exe - the portable native command source here

# ---------------------------------------------------------------- N1/N2/N6
# A command that writes to stderr AND exits 0 (the interrupted-installation
# shape: a Python DeprecationWarning on stderr, successful exit).
$stderrOnlyCmd = '/c echo OUT-LINE & echo ERR-LINE 1>&2 & exit /b 0'
$r = Invoke-NativeCapture -FilePath $cmd -Arguments @('/c', 'echo OUT-LINE & echo ERR-LINE 1>&2 & exit /b 0') -TimeoutSec 60
Check 'N1' 'benign stderr + exit 0 survives EAP=Stop without exception' ($r.ExitCode -eq 0 -and -not $r.TimedOut) "exit=$($r.ExitCode)"
Check 'N1' 'stdout captured independently' ($r.StdOut -match 'OUT-LINE') $r.StdOut
Check 'N1' 'stderr captured independently (never threw)' ($r.StdErr -match 'ERR-LINE') $r.StdErr

$nonzeroCmd = '/c echo OUT & echo ERR 1>&2 & exit /b 42'
$r = Invoke-NativeCapture -FilePath $cmd -Arguments @('/c', 'echo OUT & echo ERR 1>&2 & exit /b 42') -TimeoutSec 60
Check 'N2' 'genuine non-zero exit code preserved' ($r.ExitCode -eq 42) "exit=$($r.ExitCode)"
Check 'N2' 'both streams present on failure exit' (($r.StdOut -match 'OUT') -and ($r.StdErr -match 'ERR')) ''

# N6: the OLD pattern under EAP=Stop demonstrably terminates on native stderr.
$oldThrew = $false
try {
    $old = & $cmd /c 'echo OUT & echo ERR 1>&2 & exit /b 0' 2>&1
    $null = $old
} catch {
    $oldThrew = $true
}
Check 'N6' 'legacy 2>&1 pattern throws NativeCommandError on stderr (documents the defect)' $oldThrew ''
$r = Invoke-NativeCapture -FilePath $cmd -Arguments @('/c', 'echo OUT & echo ERR 1>&2 & exit /b 0') -TimeoutSec 60
Check 'N6' 'new capture pattern survives the identical command' ($r.ExitCode -eq 0 -and $r.StdErr -match 'ERR') "exit=$($r.ExitCode)"

# ---------------------------------------------------------------- N3
# Heavy simultaneous dual-stream output: the classic pipe-deadlock stress.
# Single-quoted so the $_ pipeline variable reaches the CHILD shell verbatim.
$psiCmd = '1..3000 | ForEach-Object { [Console]::Out.WriteLine("out-$_"); [Console]::Error.WriteLine("err-$_") }'
$r = Invoke-NativeCapture -FilePath 'powershell.exe' -Arguments @('-NoProfile', '-NonInteractive', '-Command', $psiCmd) -TimeoutSec 300
$outLines = @($r.StdOut -split "`n" | Where-Object { $_.Trim() -match '^out-\d+$' })
$errLines = @($r.StdErr -split "`n" | Where-Object { $_.Trim() -match '^err-\d+$' })
Check 'N3' '3000 stdout lines captured without deadlock' ($outLines.Count -eq 3000) "captured=$($outLines.Count)"
Check 'N3' '3000 stderr lines captured without deadlock' ($errLines.Count -eq 3000) "captured=$($errLines.Count)"
Check 'N3' 'exit code of stress command is 0' ($r.ExitCode -eq 0) "exit=$($r.ExitCode)"

# ---------------------------------------------------------------- N4
# Timeout enforcement: a command that runs ~10 s is killed after ~2 s.
$t0 = Get-Date
$r = Invoke-NativeCapture -FilePath $cmd -Arguments @('/c', 'ping -n 12 127.0.0.1 >nul') -TimeoutSec 2
$elapsed = (Get-Date) - $t0
Check 'N4' 'timeout fires and is reported' ($r.TimedOut -eq $true) "timedOut=$($r.TimedOut)"
Check 'N4' 'timeout kills the process promptly (< 15 s)' ($elapsed.TotalSeconds -lt 15) ("{0:N1}s" -f $elapsed.TotalSeconds)
Check 'N4' 'timed-out run never claims success exit code' ($r.ExitCode -ne 0) "exit=$($r.ExitCode)"

# ---------------------------------------------------------------- N5
# CRT argument-quoting rules. Expected values are written as PS single-quoted
# literals, i.e. EXACTLY the characters the child command line must contain.
$cases = @(
    @{ In = 'plain';               Want = 'plain' },
    @{ In = 'two words';           Want = '"two words"' },
    @{ In = 'with "quotes" here';  Want = '"with \"quotes\" here"' },
    @{ In = 'a b\';                Want = '"a b\\"' },
    @{ In = 'a b\\';               Want = '"a b\\\\"' },
    @{ In = '';                    Want = '""' }
)
$allOk = $true
foreach ($c in $cases) {
    $got = ConvertTo-NativeArgument -Value $c.In
    if ($got -cne $c.Want) {
        $allOk = $false
        Write-Host ("    quoting mismatch: input=[{0}] got=[{1}] want=[{2}]" -f $c.In, $got, $c.Want)
    }
}
Check 'N5' 'argument quoting satisfies CRT parsing rules' $allOk ''

# Round-trip proof: a command-line containing a whitespace-bearing argument is
# parsed by a REAL CRT consumer (powershell.exe -Command) exactly as intended.
# cmd.exe is not used here because its echo does not apply CRT argv semantics.
$rtCmd = 'Write-Output "two words"'
$r = Invoke-NativeCapture -FilePath 'powershell.exe' -Arguments @('-NoProfile', '-NonInteractive', '-Command', $rtCmd) -TimeoutSec 60
Check 'N5' 'spaced argument round-trips as one argv element through a real native invocation' ($r.StdOut.Trim() -eq 'two words') $r.StdOut

# ---------------------------------------------------------------- N7
# stdin is closed: a command that reads stdin must not hang.
$r = Invoke-NativeCapture -FilePath 'powershell.exe' -Arguments @('-NoProfile', '-NonInteractive', '-Command', '$x = [Console]::In.ReadToEnd(); Write-Output ("stdin-closed:" + ($x.Length -eq 0))') -TimeoutSec 120
Check 'N7' 'stdin closed immediately (no interactive block)' ($r.StdOut -match 'stdin-closed:True') $r.StdOut

# ---------------------------------------------------------------- summary
Write-Host ''
Write-Host ("TOTAL: {0} passed, {1} failed" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) { exit 1 }
Write-Host 'ALL NATIVE-PROCESS HANDLING CHECKS PASSED'
exit 0