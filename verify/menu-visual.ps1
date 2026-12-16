# menu-visual.ps1 -- visual probe for the dark-theme menu legibility report.
#
# Launches the freshly built app with a SEEDED settings file forcing Theme=0 (Dark),
# opens the Recent context menu via UIA Invoke (the proven channel), and captures the
# full virtual screen so the popup menu is visible wherever it lands. The screenshot
# is the ground truth for how ContextMenu / MenuItem actually render under the dark theme.
#
# Only the process this script starts is stopped. ASCII-only (PS 5.1). Disposable fixture.
param([int]$ThemeMode = 0, [string]$Tag = "dark")

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
Add-Type -MemberDefinition @'
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
'@ -Name PMMenu -Namespace VerifyMenu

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
function Invoke-El($el) {
    if (-not $el) { return $false }
    try { $p = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern); $p.Invoke(); return $true }
    catch { return $false }
}
function Ensure-Foreground([IntPtr]$hwnd, [int]$procId) {
    $wsh = New-Object -ComObject WScript.Shell
    for ($i = 0; $i -lt 4; $i++) {
        $wsh.AppActivate($procId) | Out-Null
        Start-Sleep -Milliseconds 300
        if ([VerifyMenu.PMMenu]::GetForegroundWindow().ToInt64() -eq $hwnd.ToInt64()) { return $true }
    }
    return $false
}

$base = "E:\Claude\AB-Disk-Analyzer\verify"
$run  = Join-Path $base "menu-run"
if (Test-Path $run) { Remove-Item $run -Recurse -Force }
New-Item -ItemType Directory -Force -Path $run | Out-Null

$exeDir = "E:\Claude\AB-Disk-Analyzer\src\ABDiskAnalyzer\bin\Release\net8.0-windows"
$exeSrc = Join-Path $exeDir "ABDiskAnalyzer.exe"
if (-not (Test-Path $exeSrc)) { throw "built exe not found: $exeSrc" }
# The framework-dependent apphost needs its managed payload (dll + deps + runtimeconfig +
# framework assemblies) beside it, so copy every top-level file from the build output.
Get-ChildItem $exeDir -File | Copy-Item -Destination $run -Force
$exe = Join-Path $run "ABDiskAnalyzer.exe"

# Theme: 0 = Dark, 1 = Light, 2 = System. Seed only what matters; no window-position keys.
$seed = '{"Theme":' + $ThemeMode + ',"ReadOnlyMode":false,"DiagnosticLogging":false,"RecentLocations":["E:\\","C:\\"]}'
[System.IO.File]::WriteAllText((Join-Path $run "ABDiskAnalyzer.settings.json"), $seed)
Write-Host ("=== Launching app (Theme={0}, tag={1}) ===" -f $ThemeMode, $Tag)

$proc = Start-Process -FilePath $exe -PassThru
try {
    $main = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt 90000 -and -not $main) {
        Start-Sleep -Milliseconds 500
        foreach ($w in (WindowsOfProcess $proc.Id)) {
            try { if ($w.Current.Name -like "AB Disk Analyzer*") { $main = $w; break } } catch { }
        }
    }
    if (-not $main) { throw "main window not found" }
    Write-Host ("   main window: '{0}'" -f $main.Current.Name)
    Ensure-Foreground ([IntPtr]$main.Current.NativeWindowHandle) $proc.Id | Out-Null
    Start-Sleep -Milliseconds 800

    # Open the Recent context menu. Do NOT re-activate the main window after this:
    # a focus change would close the popup before the screenshot.
    $recent = @(Find-Controls $main $CT::Button "Recent*") | Select-Object -First 1
    if (-not $recent) { throw "Recent button not found" }
    $mids = @()
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        Invoke-El $recent | Out-Null
        Start-Sleep -Milliseconds 900
        $mids = @(Find-Controls $root $CT::MenuItem "*")
        if ($mids.Count -gt 0) { break }
        Start-Sleep -Milliseconds 400
    }
    Write-Host ("   open MenuItems: {0} [{1}]" -f $mids.Count, (@($mids | ForEach-Object { try { "'" + $_.Current.Name + "'" } catch { "'?'" } }) -join " | "))

    # Full virtual-screen capture (physical pixels).
    Start-Sleep -Milliseconds 400
    $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
    Write-Host ("   virtual screen: {0}x{1} at ({2},{3})" -f $vs.Width, $vs.Height, $vs.Left, $vs.Top)
    $bmp = New-Object System.Drawing.Bitmap ([int]$vs.Width), ([int]$vs.Height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen([int]$vs.Left, [int]$vs.Top, 0, 0, $bmp.Size)
    $g.Dispose()
    $shot = Join-Path $run ("menu-{0}-full.png" -f $Tag)
    $bmp.Save($shot, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Write-Host "   screenshot: $shot"

    # Log the first MenuItem's bounding rect so we can crop tightly next time.
    if ($mids.Count -gt 0) {
        try { Write-Host ("   first MenuItem rect: {0}" -f $mids[0].Current.BoundingRectangle) } catch { }
    }
}
finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }   # stop ONLY the process this script started
    try { $proc.WaitForExit(); Write-Host "App exited (code $($proc.ExitCode))" } catch { }
}
Write-Host "=== done ==="