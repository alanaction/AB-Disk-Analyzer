# treemap-visual.ps1 -- visual evidence for the Treemap tab block layout.
#
# User report (2026-12-16): treemap blocks render outside the application boundary and
# do not scale with the window size. This probe launches the shipped exe with a small
# seeded window, scans a fixture, selects the Treemap tab, captures the window, then
# resizes the window (MoveWindow) and captures again at each size, plus a full-screen
# capture to check for anything drawn outside the window. Stops only its own process.
# ASCII-only (PS 5.1).
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Drawing
Add-Type -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr hwnd, int x, int y, int w, int h, bool repaint);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
'@ -Name TM -Namespace Verify4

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
function Win-Rect($el) {
    $b = $el.Current.BoundingRectangle   # System.Windows.Rect
    return (New-Object System.Drawing.Rectangle ([int]$b.X), ([int]$b.Y), ([int]$b.Width), ([int]$b.Height))
}
function Capture([string]$path, [System.Drawing.Rectangle]$rect) {
    $bmp = New-Object System.Drawing.Bitmap ([int]$rect.Width), ([int]$rect.Height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen([int]$rect.X, [int]$rect.Y, 0, 0, $bmp.Size)
    $g.Dispose()
    $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
}

$base = "E:\Claude\AB-Disk-Analyzer\verify"
$fix  = Join-Path $base "treemap-fixture"
$run  = Join-Path $base "treemap-run"
if (Test-Path $fix) { Remove-Item $fix -Recurse -Force }
New-Item -ItemType Directory -Force -Path $fix | Out-Null
New-Item -ItemType Directory -Force -Path $run | Out-Null

# 10 subdirs with widely different sizes -> meaningful treemap
$rng = New-Object System.Random(20261216)
$sizesMb = @(256, 64, 32, 16, 8, 4, 2, 1, 1, 1)
for ($i = 0; $i -lt $sizesMb.Count; $i++) {
    $d = Join-Path $fix ("dir{0:D2}" -f $i)
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    $bytes = New-Object byte[] ($sizesMb[$i] * 1MB)
    $rng.NextBytes($bytes)
    [System.IO.File]::WriteAllBytes((Join-Path $d "payload.bin"), $bytes)
}
Write-Host ("fixture: {0} subdirs" -f $sizesMb.Count)

$exeSrc = "E:\Claude\AB-Disk-Analyzer\src\ABDiskAnalyzer\bin\Release\net8.0-windows\win-x64\publish\ABDiskAnalyzer.exe"
if (-not (Test-Path $exeSrc)) { throw "published exe not found: $exeSrc" }
$exe = Join-Path $run "ABDiskAnalyzer.exe"
Copy-Item $exeSrc $exe -Force
$logPath = Join-Path $run "ABDiskAnalyzer.log"
if (Test-Path $logPath) { Remove-Item $logPath -Force }
# Small window seed (no Theme key -- STJ enum strings break settings load).
$seed = '{"RecentLocations":["' + ($fix -replace '\\', '\\') + '"],"DiagnosticLogging":true,"RememberWindowPosition":true,"WindowLeft":50,"WindowTop":50,"WindowWidth":760,"WindowHeight":520}'
[System.IO.File]::WriteAllText((Join-Path $run "ABDiskAnalyzer.settings.json"), $seed)

$proc = Start-Process -FilePath $exe -PassThru
try {
    $main = Wait-For {
        $w = @(Find-Controls $root $CT::Window "AB Disk Analyzer*")
        foreach ($x in $w) { try { if ($x.Current.ProcessId -eq $proc.Id) { return $x } } catch { } }
        return $null
    } 60000
    if (-not $main) { throw "main window not found" }
    Write-Host "1. main window realised"
    $hwnd = [IntPtr]$main.Current.NativeWindowHandle
    $wsh = New-Object -ComObject WScript.Shell
    for ($k = 0; $k -lt 4; $k++) { $wsh.AppActivate($proc.Id) | Out-Null; Start-Sleep -Milliseconds 300 }

    # Recent menu -> fixture root
    $recent = @(Find-Controls $main $CT::Button "Recent*") | Select-Object -First 1
    if (-not $recent) { throw "Recent button not found" }
    $recentItem = Wait-For {
        Invoke-El $recent | Out-Null
        Start-Sleep -Milliseconds 700
        @(Find-Controls $root $CT::MenuItem "*treemap-fixture*") | Select-Object -First 1
    } 15000
    if (-not $recentItem) { throw "recent-location menu item not found" }
    Invoke-El $recentItem | Out-Null
    Write-Host "2. fixture root selected via Recent menu"
    Start-Sleep -Milliseconds 600

    $start = @(Find-Controls $main $CT::Button "Start") | Where-Object { $_.Current.Name -eq "Start" } | Select-Object -First 1
    if (-not $start) { throw "Start button not found" }
    Invoke-El $start | Out-Null
    $done = Wait-For { @(Find-Controls $main $CT::Text "Scan completed*") | Select-Object -First 1 } 120000
    if (-not $done) { throw "scan did not complete" }
    Write-Host "3. fixture scan completed"
    Start-Sleep -Milliseconds 800

    $tab = @(Find-Controls $main $CT::TabItem "Treemap*") | Select-Object -First 1
    if (-not $tab) { throw "Treemap tab not found" }
    Select-El $tab | Out-Null
    Write-Host "4. Treemap tab selected"
    Start-Sleep -Milliseconds 1200

    # Capture at the seeded small size, then after MoveWindow resizes.
    $r = Win-Rect $main
    Capture (Join-Path $run "treemap-760x520.png") $r
    Write-Host ("5. captured window rect at seed size: {0}x{1}" -f [int]$r.Width, [int]$r.Height)

    [void][Verify4.TM]::MoveWindow($hwnd, 50, 50, 1280, 800, $true)
    Start-Sleep -Milliseconds 1200
    $r2 = Win-Rect $main
    Capture (Join-Path $run "treemap-1280x800.png") $r2
    Write-Host ("6. captured window rect after enlarge: {0}x{1}" -f [int]$r2.Width, [int]$r2.Height)

    [void][Verify4.TM]::MoveWindow($hwnd, 50, 50, 520, 380, $true)
    Start-Sleep -Milliseconds 1200
    $r3 = Win-Rect $main
    Capture (Join-Path $run "treemap-520x380.png") $r3
    Write-Host ("7. captured window rect after shrink: {0}x{1}" -f [int]$r3.Width, [int]$r3.Height)

    # Full primary screen at the shrink size: anything drawn outside the window would show here.
    Add-Type -AssemblyName System.Windows.Forms
    $bs = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $vsRect = New-Object System.Drawing.Rectangle $bs.X, $bs.Y, $bs.Width, $bs.Height
    Capture (Join-Path $run "treemap-fullscreen.png") $vsRect
    $errLines = 0
    if (Test-Path $logPath) { $errLines = @(@(Get-Content $logPath) | Where-Object { $_ -match "\[ERROR\]" }).Count }
    Write-Host ("8. diagnostic log error lines: {0}" -f $errLines)
}
finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }   # stop ONLY the process this script started
    try { $proc.WaitForExit(); Write-Host "App exited (code $($proc.ExitCode))" } catch { }
}
