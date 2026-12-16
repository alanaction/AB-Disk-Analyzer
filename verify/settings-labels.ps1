# settings-labels.ps1 -- probe that the Settings window shows US-spelled labels.
#
# Launches the freshly published single-file exe from a scratch directory with a seeded
# settings file (no Theme key -- STJ enum strings break settings load), opens Settings via
# the UIA "Settings" button, and asserts the user-facing label text. Only the process this
# script starts is stopped. ASCII-only (PS 5.1). Disposable fixture.

$ErrorActionPreference = "Stop"

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase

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
function Ensure-Foreground([int]$procId) {
    $wsh = New-Object -ComObject WScript.Shell
    for ($i = 0; $i -lt 4; $i++) {
        $wsh.AppActivate($procId) | Out-Null
        Start-Sleep -Milliseconds 300
        $fg = [System.Windows.Automation.AutomationElement]::FocusedElement
        try { if ($fg.Current.ProcessId -eq $procId) { return $true } } catch { }
    }
    return $false
}

$base = "E:\Claude\AB-Disk-Analyzer\verify"
$run  = Join-Path $base "settings-label-run"
if (Test-Path $run) { Remove-Item $run -Recurse -Force }
New-Item -ItemType Directory -Force -Path $run | Out-Null

$exeSrc = "E:\Claude\AB-Disk-Analyzer\Release\ABDiskAnalyzer.exe"
if (-not (Test-Path $exeSrc)) { throw "published exe not found: $exeSrc" }
Copy-Item $exeSrc -Destination $run -Force
$exe = Join-Path $run "ABDiskAnalyzer.exe"

# Seed minimal settings WITHOUT a Theme key (STJ enum strings break settings load).
$seed = '{"ReadOnlyMode":false,"DiagnosticLogging":false,"RecentLocations":[]}'
[System.IO.File]::WriteAllText((Join-Path $run "ABDiskAnalyzer.settings.json"), $seed)
Write-Host "=== Launching published exe from scratch dir ==="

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
    Ensure-Foreground $proc.Id | Out-Null
    Start-Sleep -Milliseconds 600

    $settingsBtn = @(Find-Controls $main $CT::Button "Settings") | Where-Object { $_.Current.Name -eq "Settings" } | Select-Object -First 1
    if (-not $settingsBtn) { throw "Settings button not found" }
    Invoke-El $settingsBtn | Out-Null

    $settingsWin = $null
    $sw.Restart()
    while ($sw.ElapsedMilliseconds -lt 15000 -and -not $settingsWin) {
        Start-Sleep -Milliseconds 400
        foreach ($w in (WindowsOfProcess $proc.Id)) {
            try { if ($w.Current.Name -like "*Settings*") { $settingsWin = $w; break } } catch { }
        }
    }
    if (-not $settingsWin) { throw "Settings window not found" }
    Write-Host ("   settings window: '{0}'" -f $settingsWin.Current.Name)
    Start-Sleep -Milliseconds 600

    $texts = @(Find-Controls $settingsWin $CT::Text "*")
    $names = @($texts | ForEach-Object { try { $_.Current.Name } catch { "" } })
    $treemapLabel = @($names | Where-Object { $_ -like "*Treemap*mode*" })
    $colourLeft   = @($names | Where-Object { $_ -like "*colour*" })
    Write-Host ("   Treemap label(s): [{0}]" -f ($treemapLabel -join " | "))
    Write-Host ("   remaining 'colour' strings in Settings: [{0}]" -f ($colourLeft -join " | "))

    $ok = ($treemapLabel -contains "Treemap color mode")
    Write-Host ("   label check: {0}" -f $(if ($ok) { "PASS - 'Treemap color mode' present" } else { "FAIL - expected 'Treemap color mode'" }))
    if (-not $ok) { throw "label check failed" }
}
finally {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }   # stop ONLY the process this script started
    try { $proc.WaitForExit(); Write-Host "App exited (code $($proc.ExitCode))" } catch { }
    Start-Sleep -Milliseconds 500
    try { Remove-Item $run -Recurse -Force } catch { Write-Host "NOTE: scratch dir removal deferred: $run" }
}
Write-Host "=== done ==="