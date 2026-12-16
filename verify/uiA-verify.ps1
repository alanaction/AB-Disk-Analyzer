# uiA-verify.ps1 -- UI Automation verification of AB Disk Analyzer 1.1.0 deletion features.
#
# INPUT CHANNELS (empirically established via probe7/8/9/10 in this environment):
#   - mouse_event / keybd_event injection: BLOCKED (never reaches the app; suspect AV anti-injection).
#   - PostMessage of mouse messages (WM_LBUTTONDOWN etc.): BLOCKED/ignored by the app.
#   - PostMessage of KEY messages (WM_KEYDOWN/WM_KEYUP): WORKS reliably (4/4 trials, any foreground state).
#   - UIA control patterns (Invoke / SelectionItem / Toggle / SetFocus): WORK cross-process.
# So: buttons are driven with InvokePattern, tabs/rows with SelectionItemPattern, the Read-Only
# checkbox with TogglePattern, and Del / Shift+Del / Escape with posted key messages.
# The right-click context menu cannot be opened without real mouse input; the Del/Shift+Del key
# paths exercise the same RequestDeletion chain, and menu construction is covered by code review.
#
# All fixture files live under verify\fixture (dedicated, disposable). Only the process this
# script starts is stopped. ASCII-only on purpose (PS 5.1 + ANSI script reading).
$ErrorActionPreference = "Stop"

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName WindowsBase

Add-Type -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
'@ -Name PM -Namespace Verify

$AE = [System.Windows.Automation.AutomationElement]
$root = $AE::RootElement
$pidProp = $AE::ProcessIdProperty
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
# In this environment, windows opened with ShowDialog (Settings, confirmation, results)
# are nested in the UIA tree UNDER the owner window's element -- they are not children of
# the desktop root. Searching root Children therefore only ever sees the main window;
# search the whole desktop tree for Window elements belonging to the process instead.
function WindowsOfProcess([int]$procId) {
    $cWin = New-Object System.Windows.Automation.PropertyCondition($ctProp, $CT::Window)
    $found = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cWin)
    $list = New-Object System.Collections.ArrayList
    foreach ($w in @($found)) {
        try { if ($w.Current.ProcessId -eq $procId) { [void]$list.Add($w) } } catch { }
    }
    return ,$list.ToArray()
}
function WindowNamed([int]$procId, [string]$nameLike) {
    foreach ($w in (WindowsOfProcess $procId)) {
        try { if ($w.Current.ControlType -eq $CT::Window -and $w.Current.Name -like $nameLike) { return $w } } catch { }
    }
    return $null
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

# ---- input channels ----
function Invoke-El($el) {
    if (-not $el) { Write-Host "   [diag] Invoke-El: null element"; return $false }
    try {
        $p = $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $p.Invoke()
        return $true
    } catch {
        $n = ''; try { $n = $el.Current.Name } catch { }
        Write-Host "   [diag] Invoke-El FAILED on '$n': $($_.Exception.GetType().Name): $($_.Exception.Message)"
        return $false
    }
}
function Toggle-El($el) {
    if (-not $el) { return $false }
    try {
        $p = $el.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
        $p.Toggle()
        return $true
    } catch {
        Write-Host "   [diag] Toggle-El FAILED: $($_.Exception.GetType().Name): $($_.Exception.Message)"
        return $false
    }
}
function Get-ToggleState($el) {
    try { return $el.GetCurrentPropertyValue([System.Windows.Automation.TogglePatternIdentifiers]::ToggleStateProperty) }
    catch { return $null }
}
function Get-IsSelected($el) {
    try { return [bool]$el.GetCurrentPropertyValue([System.Windows.Automation.SelectionItemPatternIdentifiers]::IsSelectedProperty) }
    catch { return $false }
}
function Select-El($el) {
    if (-not $el) { return $false }
    try {
        $p = $el.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        $p.Select()
        return $true
    } catch {
        Write-Host "   [diag] Select-El FAILED: $($_.Exception.GetType().Name): $($_.Exception.Message)"
        return $false
    }
}
function Post-Key([IntPtr]$h, [int]$vk, [int]$scan, [bool]$up) {
    $lParam = ($scan -shl 16)
    if ($up) { $lParam = $lParam -bor (1 -shl 31) -bor (1 -shl 30) }
    $msg = 0x100; if ($up) { $msg = 0x101 }
    $null = [Verify.PM]::PostMessage($h, $msg, [IntPtr]$vk, [IntPtr]$lParam)
}
function Press-VK-To([IntPtr]$h, [int]$vk, [int]$scan) {
    Post-Key $h $vk $scan $false
    Start-Sleep -Milliseconds 40
    Post-Key $h $vk $scan $true
}
# Shift+Del channel: posted plain VK_SHIFT modifier messages do NOT register (the keyboard
# state table is fed by the real input pipeline, not by posted messages). The proven channel
# is WM_SYSKEYDOWN/WM_SYSKEYUP (0x104/0x105) for VK_DELETE itself: WPF surfaces those as
# e.Key == Key.System with e.SystemKey == Key.Delete, which is exactly the permanent-delete path.
function Post-SysKey([IntPtr]$h, [int]$vk, [int]$scan, [bool]$up) {
    $lParam = ($scan -shl 16)
    if ($up) { $lParam = $lParam -bor (1 -shl 31) -bor (1 -shl 30) }
    $msg = 0x104; if ($up) { $msg = 0x105 }
    $null = [Verify.PM]::PostMessage($h, $msg, [IntPtr]$vk, [IntPtr]$lParam)
}
function Press-SysKey-To([IntPtr]$h, [int]$vk, [int]$scan) {
    Post-SysKey $h $vk $scan $false
    Start-Sleep -Milliseconds 40
    Post-SysKey $h $vk $scan $true
}
function Get-GridRows($g) {
    if (-not $g) { return @() }
    $rows = @($g.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        (New-Object System.Windows.Automation.PropertyCondition($ctProp, $CT::DataItem))))
    if ($rows.Count -eq 0) {
        $rows = @($g.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            (New-Object System.Windows.Automation.PropertyCondition($ctProp, $CT::Custom))))
        if ($rows.Count -eq 0) {
            $rows = @($g.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                (New-Object System.Windows.Automation.PropertyCondition($ctProp, $CT::Text))))
        }
    }
    return $rows
}
function Ensure-Foreground([IntPtr]$hwnd, [int]$procId) {
    $wsh = New-Object -ComObject WScript.Shell
    for ($i = 0; $i -lt 3; $i++) {
        $wsh.AppActivate($procId) | Out-Null
        Start-Sleep -Milliseconds 300
        if ([Verify.PM]::GetForegroundWindow().ToInt64() -eq $hwnd.ToInt64()) { return $true }
    }
    return $false
}
$script:procRef = $null
function Beat([string]$phase) {
    $p = $script:procRef
    if (-not $p) { return }
    $wins = @(WindowsOfProcess $p.Id)
    $names = @(); foreach ($w in $wins) { try { $names += $w.Current.Name } catch { } }
    Write-Host ("   [{0}] alive={1} windows=[{2}]" -f $phase, (-not $p.HasExited), ($names -join " | "))
}

# ---------------- setup ----------------
$base   = "E:\Claude\AB-Disk-Analyzer\verify"
$runDir = Join-Path $base "run"
$fixDir = Join-Path $base "fixture"
New-Item -ItemType Directory -Force -Path $runDir | Out-Null
New-Item -ItemType Directory -Force -Path $fixDir | Out-Null

$exeSrc = "E:\Claude\AB-Disk-Analyzer\src\ABDiskAnalyzer\bin\Release\net8.0-windows\win-x64\publish\ABDiskAnalyzer.exe"
if (-not (Test-Path $exeSrc)) { throw "published exe not found: $exeSrc" }
Copy-Item $exeSrc (Join-Path $runDir "ABDiskAnalyzer.exe") -Force

# Fixture: six files of distinct sizes (disposable, dedicated directory only).
$sizes = @(4000000, 3000000, 2000000, 1000000, 500000, 10000)
$rng = New-Object System.Random(1234)
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $bytes = New-Object byte[] $sizes[$i]
    $rng.NextBytes($bytes)
    [System.IO.File]::WriteAllBytes((Join-Path $fixDir ("file{0}.bin" -f $i)), $bytes)
}

# Pre-seed portable settings: recent location = fixture; ReadOnlyMode absent -> defaults to ON.
# DiagnosticLogging on so the app writes ABDiskAnalyzer.log next to the exe (captures unhandled exceptions).
$seed = '{"RecentLocations":["' + ($fixDir -replace '\\', '\\') + '"],"DiagnosticLogging":true}'
$logPath = Join-Path $runDir "ABDiskAnalyzer.log"
if (Test-Path $logPath) { Remove-Item $logPath -Force }
[System.IO.File]::WriteAllText((Join-Path $runDir "ABDiskAnalyzer.settings.json"), $seed)

# ---------------- run ----------------
Write-Host "=== Launching published exe ==="
$proc = Start-Process -FilePath (Join-Path $runDir "ABDiskAnalyzer.exe") -PassThru
$script:procRef = $proc

try {
    $main = Wait-For {
        foreach ($w in (WindowsOfProcess $proc.Id)) {
            try { if ($w.Current.ControlType -eq $CT::Window -and $w.Current.Name -like "AB Disk Analyzer*") { return $w } } catch { }
        }
        return $null
    } 60000
    Check ($null -ne $main) "1. main window realised"
    if (-not $main) { throw "main window not found" }
    $hwnd = [IntPtr]$main.Current.NativeWindowHandle
    Ensure-Foreground $hwnd $proc.Id | Out-Null

    # A. Title carries the new version.
    Check ($main.Current.Name -like "AB Disk Analyzer 1.1.0*") "2. title is '$($main.Current.Name)'"

    # B. Read-Only badge visible (ReadOnlyMode defaults to ON).
    $badge = Wait-For {
        $b = @(Find-Controls $main $CT::Text "*Read-Only Mode*")
        if ($b.Count -gt 0) {
            foreach ($x in $b) { try { if (-not $x.Current.IsOffscreen) { return $x } } catch { } }
        }
        return $null
    } 8000
    Check ($null -ne $badge) "3. Read-Only badge visible while Read-Only Mode is ON"

    # C. Recent menu -> fixture path sets the scan root (InvokePattern on button + menu item).
    $recent = @(Find-Controls $main $CT::Button "Recent*") | Select-Object -First 1
    Check ($null -ne $recent) "4. Recent button present"
    $invoked = Invoke-El $recent
    Start-Sleep -Milliseconds 700
    $recentItem = Wait-For { @(Find-Controls $root $CT::MenuItem "$fixDir*") | Select-Object -First 1 } 6000
    Check ($null -ne $recentItem) "5. recent-location menu item for the fixture folder opened via Invoke"
    if ($recentItem) { Invoke-El $recentItem | Out-Null }
    Start-Sleep -Milliseconds 600

    # D. Start scan; wait for completion status.
    $start = @(Find-Controls $main $CT::Button "Start") | Where-Object { $_.Current.Name -eq "Start" } | Select-Object -First 1
    Check ($null -ne $start) "6. Start button present"
    Invoke-El $start | Out-Null
    $done = Wait-For { @(Find-Controls $main $CT::Text "Scan completed*") | Select-Object -First 1 } 90000
    Check ($null -ne $done) "7. fixture scan completed"
    Beat "D-scan"
    if (-not $done) {
        $texts = @(Find-Controls $main $CT::Text "*")
        $names = @(); foreach ($t in ($texts | Select-Object -First 40)) { try { $names += $t.Current.Name } catch { } }
        Write-Host "   [diag] visible Text names: $(($names | Where-Object { $_ }) -join ' ; ')"
    }

    # E. Largest Files tab -> grid has rows (SelectionItemPattern on the tab).
    $tab = @(Find-Controls $main $CT::TabItem "Largest Files") | Select-Object -First 1
    Check ($null -ne $tab) "8. Largest Files tab present"
    Select-El $tab | Out-Null
    Start-Sleep -Milliseconds 800
    $grid = Wait-For {
        $gs = @(Find-Controls $main $CT::DataGrid "*")
        foreach ($g in $gs) {
            $rows = @(Get-GridRows $g)
            if ($rows.Count -ge 1) { return $g }
        }
        return $null
    } 10000
    Check ($null -ne $grid) "9. Largest Files grid realised"

    $rows = @(Get-GridRows $grid)
    $rowCountBefore = $rows.Count
    Check ($rowCountBefore -ge 6) "10. grid shows the fixture files (rows: $rowCountBefore)"

    # Row-0 selection helper: SelectionItem, verified; fallback SetFocus + VK_DOWN.
    function Select-Row0() {
        # Posted WM_KEYDOWN messages are routed to the keyboard-focused element; the
        # Del / Shift+Del PreviewKeyDown handler lives on the DataGrid, so keyboard
        # focus must be inside it before any posted key can reach the handler.
        if ($grid) { try { $grid.SetFocus() } catch { }; Start-Sleep -Milliseconds 250 }
        $r0 = @(Get-GridRows $grid)[0]
        if (-not $r0) { return $false }
        Select-El $r0 | Out-Null
        Start-Sleep -Milliseconds 250
        if (Get-IsSelected $r0) { return $true }
        # fallback: keyboard navigation
        try { $r0.SetFocus() } catch { }
        Start-Sleep -Milliseconds 250
        Press-VK-To $hwnd 0x28 0x50   # VK_DOWN
        Start-Sleep -Milliseconds 350
        return (Get-IsSelected $r0)
    }

    # F. READ-ONLY ENFORCEMENT: with Read-Only ON, the Del shortcut must do nothing.
    $selOk = Select-Row0
    Check $selOk "11. grid row selectable (SelectionItemPattern)"
    Ensure-Foreground $hwnd $proc.Id | Out-Null
    Press-VK-To $hwnd 0x2E 0x53   # VK_DELETE
    Start-Sleep -Milliseconds 1200
    $confirmRO = WindowNamed $proc.Id "Move files to Recycle Bin"
    Check ($null -eq $confirmRO) "12. Del key BLOCKED while Read-Only Mode is ON (no confirmation window)"
    Check (@(Get-ChildItem $fixDir -File).Count -eq 6) "13. Read-Only blocked deletion removed nothing (6 files remain)"
    Beat "F-readonly"

    # G. Settings -> turn Read-Only Mode OFF -> Save.
    $settingsBtn = @(Find-Controls $main $CT::Button "Settings") | Where-Object { $_.Current.Name -eq "Settings" } | Select-Object -First 1
    Check ($null -ne $settingsBtn) "14. Settings button present"
    Invoke-El $settingsBtn | Out-Null
    $settingsWin = Wait-For { WindowNamed $proc.Id "*Settings*" } 8000
    Check ($null -ne $settingsWin) "15. Settings window opened"
    if ($settingsWin) {
        $roCheck = @(Find-Controls $settingsWin $CT::CheckBox "Read-Only Mode*") | Select-Object -First 1
        Check ($null -ne $roCheck) "16. Read-Only Mode checkbox present in Settings"
        if ($roCheck) {
            $st0 = Get-ToggleState $roCheck
            Check ($st0 -eq [System.Windows.Automation.ToggleState]::On) "17. Read-Only Mode checkbox is ON by default (state: $st0)"
            Toggle-El $roCheck | Out-Null
            Start-Sleep -Milliseconds 350
            $st1 = Get-ToggleState $roCheck
            Check ($st1 -eq [System.Windows.Automation.ToggleState]::Off) "18. Read-Only Mode checkbox toggled OFF (state: $st1)"
        }
        $save = @(Find-Controls $settingsWin $CT::Button "Save") | Select-Object -First 1
        Check ($null -ne $save) "19. Save button present"
        Invoke-El $save | Out-Null
        $settingsGone = Wait-For { $null -eq (WindowNamed $proc.Id "*Settings*") } 8000
        Check ($settingsGone) "20. Settings window closed after Save"
    }
    Beat "G-settings"

    # H. Badge gone now that Read-Only Mode is off. Poll instead of one-shot; on the first
    # visible match, dump full diagnostics (name / offscreen / rect / ancestor chain) so any
    # lingering element is identified precisely.
    $badgeGone = $null
    $dumped = $false
    $swB = [System.Diagnostics.Stopwatch]::StartNew()
    while ($swB.ElapsedMilliseconds -lt 8000) {
        $b = @(Find-Controls $main $CT::Text "*Read-Only Mode*")
        $vis = @()
        $walker0 = [System.Windows.Automation.TreeWalker]::RawViewWalker
        foreach ($x in $b) {
            try {
                if ($x.Current.IsOffscreen) { continue }
                # Ignore elements that live inside the (now closed) Settings window: UIA can
                # briefly keep its subtree in the tree and its description text also contains
                # the phrase "Read-Only Mode". Only the main-window badge counts.
                $inSettings = $false; $cur = $x
                for ($i = 0; $i -lt 10; $i++) {
                    $cur = $walker0.GetParentElement($cur)
                    if (-not $cur) { break }
                    try { if ($cur.Current.Name -like "*Settings*") { $inSettings = $true; break } } catch { }
                }
                if (-not $inSettings) { $vis += $x }
            } catch { }
        }
        if ($vis.Count -eq 0) { $badgeGone = $true; break }
        if (-not $dumped) {
            $dumped = $true
            Write-Host ("   [diag] check21: {0} visible match(es) at t={1}ms" -f $vis.Count, [int]$swB.ElapsedMilliseconds)
            $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
            foreach ($x in $vis) {
                try {
                    $n = $x.Current.Name; $o = $x.Current.IsOffscreen; $r = $x.Current.BoundingRectangle
                    $anc = @(); $cur = $x
                    for ($i = 0; $i -lt 10; $i++) {
                        $cur = $walker.GetParentElement($cur)
                        if (-not $cur) { break }
                        try { $anc += $cur.Current.Name } catch { $anc += '?' }
                    }
                    Write-Host ("   [diag]   name='{0}' offscreen={1} rect={2} ancestors=[{3}]" -f $n, $o, $r, ($anc -join ' < '))
                } catch { Write-Host "   [diag]   (element threw: $_)" }
            }
        }
        Start-Sleep -Milliseconds 250
    }
    Check ($null -ne $badgeGone) "21. Read-Only badge hidden after turning Read-Only Mode off"

    # I. Del key opens the Recycle Bin confirmation; Escape cancels; nothing removed.
    Check (@(Get-ChildItem $fixDir -File).Count -eq 6) "22. six fixture files on disk before UI deletion"
    Select-Row0 | Out-Null
    Ensure-Foreground $hwnd $proc.Id | Out-Null
    Press-VK-To $hwnd 0x2E 0x53
    $confirm = Wait-For { WindowNamed $proc.Id "Move files to Recycle Bin" } 8000
    Check ($null -ne $confirm) "23. Del key opens 'Move files to Recycle Bin' confirmation"
    if ($confirm) {
        $warning = @(Find-Controls $confirm $CT::Text "Are you sure you want to move these files to the Recycle Bin?")
        Check ($warning.Count -ge 1) "24. standard Recycle Bin question shown"
        $summary = @(Find-Controls $confirm $CT::Text "*file(s) selected*")
        Check ($summary.Count -ge 1) "25. confirmation shows file count / logical total summary"
        $cancel = @(Find-Controls $confirm $CT::Button "Cancel") | Select-Object -First 1
        $cancelFocus = $false
        if ($cancel) { try { $cancelFocus = $cancel.Current.HasKeyboardFocus } catch { } }
        Check $cancelFocus "26. Cancel holds initial focus (safe default)"
        Press-VK-To ([IntPtr]$confirm.Current.NativeWindowHandle) 0x1B 0x01   # Escape cancels
        Start-Sleep -Milliseconds 700
    }
    Check ($null -eq (WindowNamed $proc.Id "Move files to Recycle Bin")) "27. Escape closed the confirmation window"
    Check (@(Get-ChildItem $fixDir -File).Count -eq 6) "28. cancelled deletion removed nothing (6 files remain)"
    $statusCancelled = Wait-For { @(Find-Controls $main $CT::Text "Deletion cancelled*") | Select-Object -First 1 } 5000
    Check ($null -ne $statusCancelled) "29. status bar reports cancellation"
    Beat "I-cancel"

    # J. Real deletion through the Recycle Bin; UI refreshes in place.
    Select-Row0 | Out-Null
    Ensure-Foreground $hwnd $proc.Id | Out-Null
    Press-VK-To $hwnd 0x2E 0x53
    $confirm = Wait-For { WindowNamed $proc.Id "Move files to Recycle Bin" } 8000
    Check ($null -ne $confirm) "30. confirmation opened for real deletion"
    if ($confirm) {
        $action = @(Find-Controls $confirm $CT::Button "Move to Recycle Bin") | Select-Object -First 1
        Check ($null -ne $action) "31. action button 'Move to Recycle Bin' present"
        Invoke-El $action | Out-Null
    }
    $results = Wait-For { WindowNamed $proc.Id "Deletion results*" } 30000
    Check ($null -ne $results) "32. Deletion results window appeared"
    if ($results) {
        $statusLine = @(Find-Controls $results $CT::Text "*Recycled:*")
        Check ($statusLine.Count -ge 1) "33. results summary reports recycled count"
        Press-VK-To ([IntPtr]$results.Current.NativeWindowHandle) 0x1B 0x01   # IsCancel close button
        Start-Sleep -Milliseconds 600
    }
    Check ($null -eq (WindowNamed $proc.Id "Deletion results*")) "34. Escape closed the results window"
    $afterFiles = @(Get-ChildItem $fixDir -File)
    Check ($afterFiles.Count -eq 5) "35. exactly one fixture file removed from disk (now: $($afterFiles.Count))"
    $statusDone = Wait-For { @(Find-Controls $main $CT::Text "Deletion complete:*") | Select-Object -First 1 } 5000
    Check ($null -ne $statusDone) "36. status bar reports deletion outcome"

    # K. UI refresh: grid row count dropped by one (no rescan).
    Start-Sleep -Milliseconds 800
    $grid2 = Wait-For {
        $gs = @(Find-Controls $main $CT::DataGrid "*")
        foreach ($g in $gs) { if (@(Get-GridRows $g).Count -ge 1) { return $g } }
        return $null
    } 5000
    $rows2 = @(Get-GridRows $grid2)
    Check ($rows2.Count -eq ($rowCountBefore - 1)) "37. Largest Files grid refreshed in place (rows: $($rows2.Count), was $rowCountBefore)"
    Beat "K-refresh"

    # L. Shift+Del opens the PERMANENT confirmation; Escape cancels; nothing removed.
    $selOk = Select-Row0
    Check $selOk "38. row re-selectable after deletion"
    Ensure-Foreground $hwnd $proc.Id | Out-Null
    Press-SysKey-To $hwnd 0x2E 0x53      # WM_SYSKEYDOWN/UP VK_DELETE = Shift+Del in WPF
    $confirmPerm = Wait-For { WindowNamed $proc.Id "Permanently delete files" } 8000
    $wrongConfirm = WindowNamed $proc.Id "Move files to Recycle Bin"
    Check ($null -ne $confirmPerm) "39. Shift+Del opens the permanent-deletion confirmation (saw recycle window instead: $($null -ne $wrongConfirm))"
    if ($confirmPerm) {
        $permWarning = @(Find-Controls $confirmPerm $CT::Text "These files will be permanently deleted and cannot be recovered from the Recycle Bin.")
        Check ($permWarning.Count -ge 1) "40. permanent confirmation shows the irrecoverable warning"
        Press-VK-To ([IntPtr]$confirmPerm.Current.NativeWindowHandle) 0x1B 0x01
        Start-Sleep -Milliseconds 600
    }
    Check ($null -eq (WindowNamed $proc.Id "Permanently delete files")) "41. Escape closed the permanent confirmation"
    Check (@(Get-ChildItem $fixDir -File).Count -eq 5) "42. Shift+Del confirmation cancelled; nothing removed (5 files remain)"

    Write-Host ""
    Write-Host "Note: right-click context-menu items could not be opened (mouse input injection is"
    Write-Host "blocked in this environment). The Del / Shift+Del paths above exercise the same"
    Write-Host "RequestDeletion chain; menu construction is verified by code review + unit tests."
}
finally {
    if (-not $proc.HasExited) {
        Stop-Process -Id $proc.Id -Force   # stop ONLY the process this script started
    }
    try { $proc.WaitForExit(); Write-Host "App exited (code $($proc.ExitCode))" } catch { }
}

Write-Host ""
Write-Host "=== RESULT: Passed $($script:pass)  Failed $($script:fail) ==="
if ($script:fail -gt 0) { exit 1 } else { exit 0 }