# NativeCommandCapture.ps1 — STEP 69B.2.7 SECTION 2.
# Robust capture of native (external) command output on Windows PowerShell 5.1.
#
# WHY THIS EXISTS
# ---------------
# Under $ErrorActionPreference = 'Stop', redirecting a native command's stderr
# into the PowerShell pipeline with `2>&1` converts EVERY stderr line into an
# ErrorRecord, and the FIRST line becomes a TERMINATING NativeCommandError.
# That destroyed the real native exit code ($LASTEXITCODE was never observed)
# and lost all subsequent diagnostics — the exact failure mode that interrupted
# the first native Debian installation attempt of STEP 69B.2.x (a benign Python
# DeprecationWarning on remote stderr became a terminating PowerShell error).
#
# This helper bypasses the PowerShell pipeline entirely for native commands:
#   * stdout and stderr are captured INDEPENDENTLY (separate streams);
#   * the ACTUAL native process exit code is preserved;
#   * benign stderr output (warnings, deprecations, progress) is returned as
#     data — it can never become a terminating exception here;
#   * a caller-supplied timeout is ENFORCED (the process is killed on timeout);
#   * both streams are drained asynchronously, so large simultaneous output
#     cannot deadlock the process;
#   * $ErrorActionPreference and all existing error-handling protections are
#     left exactly as they were — nothing is globally weakened.
#
# Usage:
#   . (Join-Path $PSScriptRoot 'NativeCommandCapture.ps1')
#   $r = Invoke-NativeCapture -FilePath $ssh -Arguments @('-o','BatchMode=yes', ...) `
#          -TimeoutSec 120
#   # $r.ExitCode  - the real native exit code (-1 if the process was killed
#   #                 on timeout, in which case $r.TimedOut is $true)
#   # $r.StdOut    - captured standard output (string, newlines preserved)
#   # $r.StdErr    - captured standard error (string, newlines preserved)
#   # $r.TimedOut  - $true when the timeout fired and the process was killed

Set-StrictMode -Version Latest

function ConvertTo-NativeArgument {
    # Quote ONE argument for a native Windows command line using the standard
    # CRT parsing rules: arguments containing whitespace or double quotes are
    # wrapped in double quotes; embedded double quotes are backslash-escaped;
    # trailing backslashes before a closing quote are doubled so they cannot
    # escape the quote itself. Arguments without special characters pass
    # through unchanged.
    param([AllowNull()][string]$Value)
    # An empty or null argument MUST be quoted: an unquoted empty argument is
    # swallowed by the CRT parser and disappears from the child's argv.
    if ([string]::IsNullOrEmpty($Value)) { return '""' }
    if ($Value -notmatch '["\s]') { return $Value }
    # Escape embedded quotes (each backslash run before a quote is doubled),
    # then double any trailing backslash run, then wrap in quotes.
    $escaped = [regex]::Replace($Value, '(\\*)"', {
        param($m) ($m.Groups[1].Value * 2) + '\"'
    })
    $escaped = [regex]::Replace($escaped, '(\\+)$', { param($m) $m.Groups[1].Value * 2 })
    return '"' + $escaped + '"'
}

function Invoke-NativeCapture {
    <#
    .SYNOPSIS
        Run a native command with independent stdout/stderr capture, preserved
        exit code and enforced timeout (Windows PowerShell 5.1 compatible).
    .OUTPUTS
        Hashtable: ExitCode (int), StdOut (string), StdErr (string),
        TimedOut (bool), CommandLine (string, for diagnostics — never contains
        credentials because callers must never pass secrets as arguments).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [string[]]$Arguments = @(),

        # Hard wall-clock limit for the whole process. On expiry the process is
        # killed and TimedOut is reported; the caller decides the semantics.
        [int]$TimeoutSec = 300,

        # STEP 69B.2.8 FINDING 3: optional file whose EXACT bytes are streamed
        # into the child process's standard input (used to stream the read-only
        # status bootstrap through SSH stdin - no SCP/SFTP staging). The file
        # is validated to exist BEFORE the process starts (fail closed: never
        # spawn with a missing input). A broken pipe while writing (child
        # exited early or refused stdin) is tolerated: the child's real exit
        # code and the captured stdout/stderr remain the authoritative outcome.
        [string]$StdInFilePath = ''
    )

    if ($TimeoutSec -lt 1) { throw "Invoke-NativeCapture: TimeoutSec must be >= 1" }
    if ($StdInFilePath -ne '' -and -not (Test-Path -LiteralPath $StdInFilePath -PathType Leaf)) {
        throw "Invoke-NativeCapture: StdInFilePath does not exist or is not a regular file: $StdInFilePath"
    }

    # Build the Windows command line with CRT-safe quoting of every argument.
    $argLine = ($Arguments | ForEach-Object { ConvertTo-NativeArgument -Value $_ }) -join ' '

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    # Inherit the current environment (PATH etc.) — never modify it here.
    $psi.WorkingDirectory = (Get-Location).ProviderPath

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    $outSb = New-Object System.Text.StringBuilder
    $errSb = New-Object System.Text.StringBuilder
    # Each stream's data events are delivered serially per stream by the
    # framework; appending to one StringBuilder per stream is safe. Async
    # draining of BOTH streams is what prevents the classic pipe deadlock
    # when a command writes heavily to stdout AND stderr simultaneously.
    #
    # NOTE (Windows PowerShell 5.1): the framework cannot convert a scriptblock
    # to a DataReceivedEventHandler delegate directly, so the handlers are
    # registered through Register-ObjectEvent with RAW scriptblocks (a
    # pre-cast delegate value cannot be bound to -Action), and the
    # asynchronous readers are started with BeginOutputReadLine /
    # BeginErrorReadLine — without those calls the handlers NEVER fire.
    # The handler scriptblocks run in an event context where function-local
    # variables are NOT visible, so each StringBuilder is passed via
    # -MessageData and accessed through the automatic $Event variable.
    $outHandler = {
        param($sender, $e)
        if ($null -ne $e.Data) { [void]$Event.MessageData.AppendLine($e.Data) }
    }
    $errHandler = {
        param($sender, $e)
        if ($null -ne $e.Data) { [void]$Event.MessageData.AppendLine($e.Data) }
    }
    $regOut = Register-ObjectEvent -InputObject $proc -EventName OutputDataReceived -Action $outHandler -MessageData $outSb
    $regErr = Register-ObjectEvent -InputObject $proc -EventName ErrorDataReceived -Action $errHandler -MessageData $errSb

    # STEP 69B.2.8 FINDING 3 (stdin BOM defect, root-caused by probes 9/10):
    # Windows PowerShell 5.1 creates the Process.StandardInput StreamWriter with
    # the console's [Console]::InputEncoding as resolved AT PROCESS-START TIME.
    # When that encoding emits a byte-order mark (the default UTF-8 code page
    # does: EF BB BF), those three BOM bytes are injected into EVERY child's
    # stdin pipe - even when the caller streams nothing and merely closes stdin.
    # That is fatal for the read-only status diagnostic, whose bootstrap is
    # streamed over SSH stdin to a remote /bin/sh -s: the BOM would prepend a
    # garbage line to the remote shell's input. Fix: resolve the child's stdin
    # writer with a BOM-less UTF-8 encoding by setting [Console]::InputEncoding
    # BEFORE the process starts (the writer's encoding is fixed at Start(), not
    # at first property access - probe 9/10 established InputEncoding is the
    # controlling property; OutputEncoding does not govern the stdin writer),
    # and restore the previous encoding immediately afterwards.
    $prevInputEncoding = [Console]::InputEncoding
    try {
        [Console]::InputEncoding = (New-Object System.Text.UTF8Encoding($false))

        try {
            [void]$proc.Start()
            # Start the asynchronous stream pumps. These are what actually cause
            # the two handlers above to be invoked.
            $proc.BeginOutputReadLine()
            $proc.BeginErrorReadLine()
        } catch {
            # Process failed to start (exe missing, blocked, ...). Surface as a
            # typed failure WITHOUT touching $ErrorActionPreference semantics.
            try { $proc.Dispose() } catch { }
            Unregister-Event -SourceIdentifier $regOut.Name -ErrorAction SilentlyContinue
            Unregister-Event -SourceIdentifier $regErr.Name -ErrorAction SilentlyContinue
            throw
        }

        if ($StdInFilePath -ne '') {
            # Stream the file's exact bytes into the child's stdin, then close it.
            # The whole file is read into memory first (the status bootstrap is a
            # bounded script); a write failure (broken pipe: child exited early or
            # refused stdin) is tolerated - the exit code and captured streams
            # below remain the authoritative outcome.
            try {
                $stdinBytes = [IO.File]::ReadAllBytes($StdInFilePath)
                $stdinStream = $proc.StandardInput.BaseStream
                $stdinStream.Write($stdinBytes, 0, $stdinBytes.Length)
                $stdinStream.Flush()
            } catch {
                # Broken pipe - deliberately non-fatal (see parameter docs).
            }
            try { $proc.StandardInput.Close() } catch { }
        } else {
            # Close stdin immediately: native commands run in BatchMode/non-interactive
            # contexts must never block waiting for input.
            try { $proc.StandardInput.Close() } catch { }
        }
    } finally {
        try { [Console]::InputEncoding = $prevInputEncoding } catch { }
    }

    $timedOut = $false
    $exitCode = -1
    try {
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            $timedOut = $true
            try { $proc.Kill() } catch { }
            try { $proc.WaitForExit(10000) | Out-Null } catch { }
        }
    } finally {
        # Drain whatever remains in the stream buffers (after exit, ReadToEnd
        # returns promptly). This guarantees no captured line is lost even if
        # the process exited between event deliveries.
        try { $null = $proc.StandardOutput.ReadToEnd() } catch { }
        try { $null = $proc.StandardError.ReadToEnd() } catch { }
        try {
            if (-not $timedOut) { $exitCode = $proc.ExitCode }
        } catch {
            $exitCode = -1
        }
        $proc.Dispose()
    }

    # Remove this invocation's event registrations (the backing jobs).
    Unregister-Event -SourceIdentifier $regOut.Name -ErrorAction SilentlyContinue
    Unregister-Event -SourceIdentifier $regErr.Name -ErrorAction SilentlyContinue

    # Wait briefly for any event deliveries still queued at process exit so the
    # captured text is complete (the async reader threads may lag a few ms
    # behind the process exit observed by WaitForExit).
    $outLines = $outSb.Length
    $errLines = $errSb.Length
    $deadline = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 50
        if ($outSb.Length -eq $outLines -and $errSb.Length -eq $errLines) { break }
        $outLines = $outSb.Length
        $errLines = $errSb.Length
    }

    return [pscustomobject]@{
        ExitCode    = $exitCode
        StdOut      = $outSb.ToString()
        StdErr      = $errSb.ToString()
        TimedOut    = $timedOut
        CommandLine = $FilePath
    }
}