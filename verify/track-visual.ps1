# track-visual.ps1 -- visual evidence for the dark-theme PercentBar track fix.
#
# User report (2026-12-16): in the DARK theme, the unused (track) area of the visual bars in
# the "% of parent" / "% of total" columns of the Directory Explorer tab matched the alternating
# row background (Brush.Track #26334A vs Brush.SurfaceElevated #263449 -- indistinguishable).
# Fix: Brush.Track darkened to #131C2C (a recessed groove, darker than every row background).
# This script launches the shipped exe with Theme=Dark, scans a disposable fixture, selects the
# Directory Explorer tab and captures a screenshot as evidence. Only the process this script
# starts is stopped. ASCII-only (PS 5.1).
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing
Add-Type -MemberDefinition @'
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
'@ -Name PM3 -Namespace Verify3

$AE = [System.Windows.Automation.AutomationElement]
$root = $AE::RootElement
$ctProp = $AE::ControlTypeProperty
$CT = [System.Windows.Automation.ControlType]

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
        if ([Verify3.PM3]::GetForegroundWindow().ToInt64() -eq $hwnd.ToInt64()) { return $true }
    }
    return $false
}

# ---------------- fixture: 6 subdirs with very different sizes ----------------
$base = "E:\Claude\AB-Disk-Analyzer\verify"
$fix  = Join-Path $base "track-fixture"
# TVA_EXE / TVA_RUNDIR let the probe A/B an older exe (e.g. the previous release)
# against the freshly published one without touching the default run directory.
$run  = if ($env:TVA_RUNDIR) { $env:TVA_RUNDIR } else { Join-Path $base "track-run" }
if (Test-Path $fix) { Remove-Item $fix -Recurse -Force }
New-Item -ItemType Directory -Force -Path $fix | Out-Null
New-Item -ItemType Directory -Force -Path $run | Out-Null

$rng = New-Object System.Random(20261216)
$sizesMb = @(64, 32, 16, 8, 4, 1)
for ($i = 0; $i -lt $sizesMb.Count; $i++) {
    $d = Join-Path $fix ("dir{0:D2}" -f $i)
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    $bytes = New-Object byte[] ($sizesMb[$i] * 1MB)
    $rng.NextBytes($bytes)
    [System.IO.File]::WriteAllBytes((Join-Path $d "payload.bin"), $bytes)
}
Write-Host ("fixture: {0} subdirs, {1} files" -f $sizesMb.Count, (Get-ChildItem $fix -Recurse -File).Count)

# ---------------- seed portable settings: forced DARK theme ----------------
$exeSrc = if ($env:TVA_EXE) { $env:TVA_EXE } else { "E:\Claude\AB-Disk-Analyzer\src\ABDiskAnalyzer\bin\Release\net8.0-windows\win-x64\publish\ABDiskAnalyzer.exe" }
if (-not (Test-Path $exeSrc)) { throw "published exe not found: $exeSrc" }
Copy-Item $exeSrc (Join-Path $run "ABDiskAnalyzer.exe") -Force
$exe = Join-Path $run "ABDiskAnalyzer.exe"
$logPath = Join-Path $run "ABDiskAnalyzer.log"
if (Test-Path $logPath) { Remove-Item $logPath -Force }
$seed = '{"Theme":"Dark","RecentLocations":["' + ($fix -replace '\\', '\\') + '"],"DiagnosticLogging":true}'
if ($env:TVA_NO_THEME -eq "1") { $seed = '{"RecentLocations":["' + ($fix -replace '\\', '\\') + '"],"DiagnosticLogging":true}' }
[System.IO.File]::WriteAllText((Join-Path $run "ABDiskAnalyzer.settings.json"), $seed)

# ---------------- run ----------------
Write-Host "=== Launching shipped exe (Theme=Dark) ==="
$proc = Start-Process -FilePath $exe -PassThru
try {
    $main = Wait-For {
        foreach ($w in (WindowsOfProcess $proc.Id)) {
            try { if ($w.Current.ControlType -eq $CT::Window -and $w.Current.Name -like "AB Disk Analyzer*") { return $w } } catch { }
        }
        return $null
    } 60000
    if (-not $main) { throw "main window not found" }
    Write-Host "1. main window realised"
    Ensure-Foreground ([IntPtr]$main.Current.NativeWindowHandle) $proc.Id | Out-Null
    Start-Sleep -Milliseconds 500

    # Recent menu -> fixture root (same flow as uiA-verify.ps1 check 5).
    $recent = @(Find-Controls $main $CT::Button "Recent*") | Select-Object -First 1
    if (-not $recent) { throw "Recent button not found" }
    $recentItem = $null
    for ($attempt = 1; $attempt -le 6 -and -not $recentItem; $attempt++) {
        Invoke-El $recent | Out-Null
        Start-Sleep -Milliseconds 900
        $all = @(Find-Controls $root $CT::MenuItem "*")
        Write-Host ("   [diag] attempt {0}: MenuItems({1}): [{2}]" -f $attempt, $all.Count, (@($all | ForEach-Object { try { "'" + $_.Current.Name + "'" } catch { "'?'" } }) -join " | "))
        $recentItem = @(Find-Controls $root $CT::MenuItem "*track-fixture*") | Select-Object -First 1
        if (-not $recentItem) { Start-Sleep -Milliseconds 400 }
    }
    if (-not $recentItem) { throw "recent-location menu item not found" }
    Invoke-El $recentItem | Out-Null
    Write-Host "2. fixture root selected via Recent menu"
    Start-Sleep -Milliseconds 600

    # Start scan; wait for completion.
    $start = @(Find-Controls $main $CT::Button "Start") | Where-Object { $_.Current.Name -eq "Start" } | Select-Object -First 1
    if (-not $start) { throw "Start button not found" }
    Invoke-El $start | Out-Null
    $done = Wait-For { @(Find-Controls $main $CT::Text "Scan completed*") | Select-Object -First 1 } 120000
    if (-not $done) { throw "scan did not complete" }
    Write-Host "3. fixture scan completed"
    Start-Sleep -Milliseconds 800

    # Select the tab under test (TVA_TAB overrides; default = Directory Explorer, the tab
    # of the 2026-12-16 track/padding reports).
    $tabName = if ($env:TVA_TAB) { $env:TVA_TAB } else { "Directory Explorer*" }
    $tab = @(Find-Controls $main $CT::TabItem $tabName) | Select-Object -First 1
    if (-not $tab) { throw "tab not found: $tabName" }
    Select-El $tab | Out-Null
    Write-Host "4. Directory Explorer tab selected"
    Start-Sleep -Milliseconds 1200

    # Screenshot of the whole window as visual evidence.
    Ensure-Foreground ([IntPtr]$main.Current.NativeWindowHandle) $proc.Id | Out-Null
    Start-Sleep -Milliseconds 600
    $r = $main.Current.BoundingRectangle
    if ($r.Width -gt 4 -and $r.Height -gt 4) {
        $bmp = New-Object System.Drawing.Bitmap ([int]$r.Width), ([int]$r.Height)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen([int]$r.X, [int]$r.Y, 0, 0, $bmp.Size)
        $g.Dispose()
        $shot = Join-Path $run "explorer-dark.png"
        $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        Write-Host "5. screenshot: $shot"
    } else {
        Write-Host "5. screenshot skipped (window rectangle too small)"
    }

    # Diagnostic log must have no exceptions.
    $errLines = 0
    if (Test-Path $logPath) { $errLines = @(@(Get-Content $logPath) | Where-Object { $_ -match "\[ERROR\]" }).Count }
    Write-Host ("6. diagnostic log error lines: {0}" -f $errLines)
}
finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }   # stop ONLY the process this script started
    try { $proc.WaitForExit(); Write-Host "App exited (code $($proc.ExitCode))" } catch { }
}