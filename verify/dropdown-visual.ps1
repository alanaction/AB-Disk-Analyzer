# dropdown-visual.ps1 -- visual/functional evidence for the nested location-picker drop-down.
#
# User request (2026-12-16): nest the "Select Drive", "Select Folder" and "UNC Path"
# toolbar buttons into one drop-down to keep the interface cleaner. This probe launches the
# published exe, invokes the new "Select" drop-down button via UIA InvokePattern, verifies the
# three menu items appear, captures the open menu, then invokes "Select Drive" to prove the
# menu item fires the same command as the former button (drive picker window opens).
# Stops ONLY the process this script starts. ASCII-only (PS 5.1).
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Drawing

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

$run = "E:\Claude\AB-Disk-Analyzer\verify\dropdown-run"
New-Item -ItemType Directory -Force -Path $run | Out-Null
$exeSrc = "E:\Claude\AB-Disk-Analyzer\src\ABDiskAnalyzer\bin\Release\net8.0-windows\win-x64\publish\ABDiskAnalyzer.exe"
if (-not (Test-Path $exeSrc)) { throw "published exe not found: $exeSrc" }
$exe = Join-Path $run "ABDiskAnalyzer.exe"
Copy-Item $exeSrc $exe -Force
$logPath = Join-Path $run "ABDiskAnalyzer.log"
if (Test-Path $logPath) { Remove-Item $logPath -Force }
# Fresh profile, default theme (no Theme key -- STJ enum strings break settings load).
[System.IO.File]::WriteAllText((Join-Path $run "ABDiskAnalyzer.settings.json"), '{"DiagnosticLogging":true}')

$proc = Start-Process -FilePath $exe -PassThru
try {
    $main = Wait-For {
        $w = @(Find-Controls $root $CT::Window "AB Disk Analyzer*")
        foreach ($x in $w) { try { if ($x.Current.ProcessId -eq $proc.Id) { return $x } } catch { } }
        return $null
    } 60000
    if (-not $main) { throw "main window not found" }
    Write-Host "1. main window realised"
    # Keep the app in the foreground: an unfocused WPF ContextMenu closes immediately
    # (StaysOpen=false), which made menu enumeration race the popup's lifetime.
    $wsh = New-Object -ComObject WScript.Shell
    for ($k = 0; $k -lt 4; $k++) { $wsh.AppActivate($proc.Id) | Out-Null; Start-Sleep -Milliseconds 300 }

    # Toolbar strip (shows the new single drop-down button) as visual evidence.
    $r = $main.Current.BoundingRectangle
    if ($r.Width -gt 4 -and $r.Height -gt 64) {
        $bmp = New-Object System.Drawing.Bitmap ([int]$r.Width), 64
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen([int]$r.X, [int]$r.Y, 0, 0, $bmp.Size)
        $g.Dispose()
        $bmp.Save((Join-Path $run "toolbar.png"), [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        Write-Host "2. toolbar screenshot: verify\dropdown-run\toolbar.png"
    }

    # Invoke the new drop-down button and collect its menu.
    $sel = @(Find-Controls $main $CT::Button "Select*") | Select-Object -First 1
    if (-not $sel) { throw "Select drop-down button not found" }
    Write-Host ("3. drop-down button name: '{0}'" -f $sel.Current.Name)
    Invoke-El $sel | Out-Null
    $drive = Wait-For { @(Find-Controls $root $CT::MenuItem "Select Drive*") | Select-Object -First 1 } 8000
    if (-not $drive) { throw "menu did not open (no 'Select Drive' item)" }
    Start-Sleep -Milliseconds 500
    $items = @(Find-Controls $root $CT::MenuItem "*")
    $names = @(); foreach ($i in $items) { try { $names += $i.Current.Name } catch { } }
    Write-Host ("4. menu items ({0}): [{1}]" -f $names.Count, ($names -join " | "))

    # Capture the window with the menu open (the popup overlays the window, so the
    # full-window capture shows it; the union-of-rectangles approach tripped a PS 5.1
    # array-coercion quirk on BoundingRectangle properties).
    $r = $main.Current.BoundingRectangle
    if ($r.Width -gt 4 -and $r.Height -gt 4) {
        $bmp = New-Object System.Drawing.Bitmap ([int]$r.Width), ([int]$r.Height)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.CopyFromScreen([int]$r.X, [int]$r.Y, 0, 0, $bmp.Size)
        $g.Dispose()
        $bmp.Save((Join-Path $run "menu.png"), [System.Drawing.Imaging.ImageFormat]::Png)
        $bmp.Dispose()
        Write-Host "5. menu screenshot: verify\dropdown-run\menu.png"
    } else {
        Write-Host "5. menu screenshot skipped (window rectangle too small)"
    }

    # Prove the menu item fires the former button's command: drive picker window must open.
    # Re-fetch the item fresh in case the popup was recreated.
    $driveFresh = @(Find-Controls $root $CT::MenuItem "Select Drive*") | Select-Object -First 1
    Invoke-El $driveFresh | Out-Null
    $picker = Wait-For {
        $w = @(Find-Controls $root $CT::Window "Select Drive*")
        foreach ($x in $w) { try { if ($x.Current.ProcessId -eq $proc.Id) { return $x } } catch { } }
        return $null
    } 8000
    if ($picker) { Write-Host "6. 'Select Drive' menu item opened the drive picker window: PASS" }
    else { Write-Host "6. drive picker window NOT found after invoking 'Select Drive': FAIL" }

    $errLines = 0
    if (Test-Path $logPath) { $errLines = @(@(Get-Content $logPath) | Where-Object { $_ -match "\[ERROR\]" }).Count }
    Write-Host ("7. diagnostic log error lines: {0}" -f $errLines)
}
finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }   # stop ONLY the process this script started
    try { $proc.WaitForExit(); Write-Host "App exited (code $($proc.ExitCode))" } catch { }
}