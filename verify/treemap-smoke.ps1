# treemap-smoke.ps1 -- end-to-end smoke test of the FIXED treemap layout in the shipped exe.
#
# Reproduces the user's scenario: scan a directory tree, then realise the Treemap tab so that
# TreemapControl.ArrangeOverride -> Layout -> SquarifiedTreemap.Layout -> new Rect(...) runs on a
# realistic, data-dependent value distribution. The old inline arithmetic threw
# "Width and Height must be non-negative." on ~50% of such datasets; the fix clamps each shrunk
# dimension to >= 0. This script confirms the shipped exe survives it (app stays alive, no
# exception in the diagnostic log) and captures a screenshot as evidence.
#
# Only the process this script starts is stopped. ASCII-only (PS 5.1). Disposable fixture only.
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing
Add-Type -MemberDefinition @'
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
'@ -Name PM2 -Namespace Verify2

$AE = [System.Windows.Automation.AutomationElement]
$root = $AE::RootElement
$ctProp = $AE::ControlTypeProperty
$CT = [System.Windows.Automation.ControlType]

$script:pass = 0; $script:fail = 0
function Check([bool]$cond, [string]$label) {
    if ($cond) { $script:pass++; Write-Host "PASS  $label" }
    else { $script:fail++; Write-Host "FAIL  $label" }
}
function Find-Controls($scope, $controlType, [string]$nameLike) {
    $c = New-Object System.Windows.Automation.PropertyCondition($ctProp, $controlType)
    $found = $scope.FindAll([System.Windows.Automation.TreeScope]::Descendants, $c)
    $list = New-Object System.Collections.ArrayList
    foreach ($el in @($found)) {
        try { if ($el.Current.Name -like $nameLike) { [void]$list.Add($el) } } catch { }
    }
    return ,$list.ToArray()
}
function WindowsOfProcess([int]$procId) {
    $cWin = New-Object System.Windows.Automation.PropertyCondition($ctProp, $CT::Window)
    $found = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cWin)
    $list = New-Object System.Collections.ArrayList
    foreach ($w in @($found)) {
        try { if ($w.Current.ProcessId -eq $procId) { [void]$list.Add($w) } } catch { }
    }
    return ,$list.ToArray()
}
function Wait-For([scriptblock]$finder, [int]$timeoutMs = 15000) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        $r = & $finder
        if ($r) { return $r }
        Start-Sleep -Milliseconds 200
    }
    return $null
}
function Invoke-El($el) {
    if (-not $el) { return $false }
    try { $p = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern); $p.Invoke(); return $true }
    catch { return $false }
}
function Select-El($el) {
    if (-not $el) { return $false }
    try { $p = $el.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern); $p.Select(); return $true }
    catch { return $false }
}
function Ensure-Foreground([IntPtr]$hwnd, [int]$procId) {
    $wsh = New-Object -ComObject WScript.Shell
    for ($i = 0; $i -lt 4; $i++) {
        $wsh.AppActivate($procId) | Out-Null
        Start-Sleep -Milliseconds 300
        if ([Verify2.PM2]::GetForegroundWindow().ToInt64() -eq $hwnd.ToInt64()) { return $true }
    }
    return $false
}

# ---------------- fixture: 40 subdirectories, log-normal-ish total sizes ----------------
$base = "E:\Claude\AB-Disk-Analyzer\verify"
$fix  = Join-Path $base "treemap-fixture"
$run  = Join-Path $base "treemap-run"
if (Test-Path $fix) { Remove-Item $fix -Recurse -Force }
New-Item -ItemType Directory -Force -Path $fix | Out-Null
New-Item -ItemType Directory -Force -Path $run | Out-Null

$rng = New-Object System.Random(20261216)
$dirs = 40
for ($i = 0; $i -lt $dirs; $i++) {
    $d = Join-Path $fix ("dir{0:D2}" -f $i)
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    $nf = $rng.Next(6, 46)
    for ($j = 0; $j -lt $nf; $j++) {
        $size = $rng.Next(256, 120 * 1024)
        if ($rng.Next(100) -lt 6) { $size = $rng.Next(500 * 1024, 4 * 1024 * 1024) }
        $bytes = New-Object byte[] $size
        $rng.NextBytes($bytes)
        [System.IO.File]::WriteAllBytes((Join-Path $d ("f{0:D3}.bin" -f $j)), $bytes)
    }
}
$fixBytes = (Get-ChildItem $fix -Recurse -File | Measure-Object -Property Length -Sum).Sum
Write-Host ("fixture: {0} subdirs, {1} files, {2:N0} bytes" -f $dirs, (Get-ChildItem $fix -Recurse -File).Count, $fixBytes)

# ---------------- seed portable settings ----------------
$exeSrc = "E:\Claude\AB-Disk-Analyzer\src\ABDiskAnalyzer\bin\Release\net8.0-windows\win-x64\publish\ABDiskAnalyzer.exe"
if (-not (Test-Path $exeSrc)) { throw "published exe not found: $exeSrc" }
Copy-Item $exeSrc (Join-Path $run "ABDiskAnalyzer.exe") -Force
$exe = Join-Path $run "ABDiskAnalyzer.exe"
$logPath = Join-Path $run "ABDiskAnalyzer.log"
if (Test-Path $logPath) { Remove-Item $logPath -Force }
$seed = '{"RecentLocations":["' + ($fix -replace '\\', '\\') + '"],"DiagnosticLogging":true}'
[System.IO.File]::WriteAllText((Join-Path $run "ABDiskAnalyzer.settings.json"), $seed)

# ---------------- run ----------------
Write-Host "=== Launching shipped exe ==="
$proc = Start-Process -FilePath $exe -PassThru
try {
    $main = Wait-For {
        foreach ($w in (WindowsOfProcess $proc.Id)) {
            try { if ($w.Current.ControlType -eq $CT::Window -and $w.Current.Name -like "AB Disk Analyzer*") { return $w } } catch { }
        }
        return $null
    } 60000
    Check ($null -ne $main) "1. main window realised"
    if (-not $main) { throw "main window not found" }
    $fg = Ensure-Foreground ([IntPtr]$main.Current.NativeWindowHandle) $proc.Id
    Write-Host ("   [diag] Ensure-Foreground -> {0}" -f $fg)
    Start-Sleep -Milliseconds 500

    # Recent menu -> fixture root. The ContextMenu is a separate popup window; retry the click
    # and dump what UIA actually sees (process windows + every MenuItem name) for diagnosis.
    $recent = @(Find-Controls $main $CT::Button "Recent*") | Select-Object -First 1
    Check ($null -ne $recent) "2. Recent button present"
    $recentItem = $null
    for ($attempt = 1; $attempt -le 4 -and -not $recentItem; $attempt++) {
        Invoke-El $recent | Out-Null
        Start-Sleep -Milliseconds 900
        $wins = @(WindowsOfProcess $proc.Id)
        Write-Host ("   [diag] attempt {0}: process windows=[{1}]" -f $attempt, (@($wins | ForEach-Object { try { $_.Current.Name } catch { '?' } }) -join " | "))
        $mids = @(Find-Controls $root $CT::MenuItem "*")
        Write-Host ("   [diag] attempt {0}: MenuItems({1}): [{2}]" -f $attempt, $mids.Count, (@($mids | ForEach-Object { try { "'" + $_.Current.Name + "'" } catch { "'?'" } }) -join " | "))
        $recentItem = @(Find-Controls $root $CT::MenuItem "*treemap-fixture*") | Select-Object -First 1
        if (-not $recentItem) { Start-Sleep -Milliseconds 400 }
    }
    Check ($null -ne $recentItem) "3. recent-location menu item for the fixture root"
    if ($recentItem) { Invoke-El $recentItem | Out-Null }
    Start-Sleep -Milliseconds 600

    # Start scan; wait for completion
    $start = @(Find-Controls $main $CT::Button "Start") | Where-Object { $_.Current.Name -eq "Start" } | Select-Object -First 1
    Check ($null -ne $start) "4. Start button present"
    Invoke-El $start | Out-Null
    $done = Wait-For { @(Find-Controls $main $CT::Text "Scan completed*") | Select-Object -First 1 } 120000
    Check ($null -ne $done) "5. fixture scan completed"
    if (-not $done) { throw "scan did not complete" }
    Start-Sleep -Milliseconds 800

    # Realise the Treemap tab -> ArrangeOverride -> Layout -> SquarifiedTreemap.Layout -> new Rect
    $tab = @(Find-Controls $main $CT::TabItem "Treemap*") | Where-Object { $_.Current.Name -like "Treemap*" } | Select-Object -First 1
    Check ($null -ne $tab) "6. Treemap tab present"
    Select-El $tab | Out-Null
    Start-Sleep -Milliseconds 2500   # allow arrange + render of the top-level cells

    # App must still be alive (the bug force-closed it after ~20 error dialogs).
    Check (-not $proc.HasExited) "7. app still alive after treemap layout (did not force-close)"
    $wins = @(WindowsOfProcess $proc.Id)
    Write-Host ("   [diag] windows=[{0}]" -f (($wins | ForEach-Object { try { $_.Current.Name } catch { '?' } }) -join " | "))

    # No unhandled-exception entries in the diagnostic log (App.xaml.cs:19 logs each one).
    $logLines = 0; $errLines = 0
    if (Test-Path $logPath) {
        $all = @(Get-Content $logPath)
        $logLines = $all.Count
        $errLines = @($all | Where-Object { $_ -match "\[ERROR\]|Width and Height|ArgumentException" }).Count
    }
    Check ($errLines -eq 0) "8. diagnostic log has no exception / 'Width and Height' entries (log lines: $logLines, error lines: $errLines)"

    # Best-effort screenshot of the treemap as visual evidence.
    $shot = $null
    try {
        Ensure-Foreground ([IntPtr]$main.Current.NativeWindowHandle) $proc.Id | Out-Null
        Start-Sleep -Milliseconds 600
        $r = $main.Current.BoundingRectangle
        if ($r.Width -gt 4 -and $r.Height -gt 4) {
            $bmp = New-Object System.Drawing.Bitmap ([int]$r.Width), ([int]$r.Height)
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            $g.CopyFromScreen([int]$r.X, [int]$r.Y, 0, 0, $bmp.Size)
            $g.Dispose()
            $shot = Join-Path $run "treemap.png"
            $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
        }
    } catch { Write-Host "   [diag] screenshot skipped: $_" }
    if ($shot) { Write-Host "   screenshot: $shot" }

    # Cycle the Back / Top-level buttons once (extra arrange passes; must not throw).
    $back = @(Find-Controls $main $CT::Button "*Back*") | Select-Object -First 1
    if ($back) { Invoke-El $back | Out-Null; Start-Sleep -Milliseconds 500 }
    Check (-not $proc.HasExited) "9. app still alive after Back/Top-level cycle"
}
finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }   # stop ONLY the process this script started
    try { $proc.WaitForExit(); Write-Host "App exited (code $($proc.ExitCode))" } catch { }
}

Write-Host ""
Write-Host "=== RESULT: Passed $($script:pass)  Failed $($script:fail) ==="
if ($script:fail -gt 0) { exit 1 } else { exit 0 }