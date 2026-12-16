# Push-ClaudeChanges.ps1 -- project-local automatic GitHub synchronization for AB Disk Analyzer.
#
# Registered as a Claude Code Stop hook in .claude/settings.local.json: it runs every time
# Claude finishes responding and pushes the local development branch to origin, but ONLY when:
#   * the repository at this project root is the expected one (origin remote URL matches),
#   * the GitHub repository is verified PRIVATE via the GitHub CLI (fail closed),
#   * unpushed commits exist on development.
#
# Hard guarantees (by design -- do not weaken these):
#   * never stages or commits anything (git add / git commit are never invoked here),
#   * never force-pushes, never pushes main, never deletes branches,
#   * never rewrites history, never runs git config, never stores credentials
#     (authentication comes from Git Credential Manager / the gh keyring),
#   * preserves local commits when synchronization fails (nothing destructive is run),
#   * a single-instance named mutex prevents duplicate concurrent pushes.
#
# Exit codes: 0 = success or nothing to do; 2 = synchronization error (Claude Code surfaces
# the stderr message, which Claude then reports to the user). Every outcome is appended to
# tools\sync.log (git-ignored via the *.log pattern in .gitignore).
#
# ASCII only (Windows PowerShell 5.1). No external modules.

$ErrorActionPreference = "Continue"

# --- project identity / configuration -----------------------------------------------------
$ExpectedRemote = "https://github.com/alanaction/AB-Disk-Analyzer.git"
$ExpectedRepo   = "alanaction/AB-Disk-Analyzer"
$ExpectedBranch = "development"
$RepoRoot       = Split-Path -Parent $PSScriptRoot            # ...\tools\.. -> project root
$LogFile        = Join-Path $RepoRoot "tools\sync.log"
$GitCandidates  = @("C:\Program Files\Git\cmd\git.exe",
                    "C:\Program Files (x86)\Git\cmd\git.exe",
                    "$env:LOCALAPPDATA\Programs\Git\cmd\git.exe")
$GhCandidates   = @("C:\Program Files\GitHub CLI\gh.exe",
                    "$env:LOCALAPPDATA\Programs\GitHub CLI\gh.exe")

# Fail fast instead of hanging on an interactive credential prompt inside the hook.
$env:GIT_TERMINAL_PROMPT = "0"
$env:GCM_INTERACTIVE      = "never"

function Write-SyncLog([string]$Message) {
    $line = "{0}  {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    try { Add-Content -Path $LogFile -Value $line -Encoding UTF8 } catch { }
    Write-Host $line
}

function Fail-Sync([string]$Message) {
    Write-SyncLog "ERROR $Message"
    [Console]::Error.WriteLine("AB-Disk-Analyzer GitHub sync FAILED: $Message")
    exit 2
}

function Resolve-Tool([string]$CommandName, [string[]]$Candidates) {
    $cmd = Get-Command $CommandName -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($c in $Candidates) { if (Test-Path $c) { return $c } }
    return $null
}

# --- single-instance guard ------------------------------------------------------------------
$mutex   = $null
$acquired = $false
try {
    $mutex = New-Object System.Threading.Mutex($false, "Local\ABDiskAnalyzer-GitSync")
    try { $acquired = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $acquired = $true }
} catch { $acquired = $true }   # mutex unavailable: proceed without the guard

if (-not $acquired) {
    Write-SyncLog "SKIP  another synchronization is already running; exiting without pushing."
    exit 0
}

try {
    # --- locate tools ------------------------------------------------------------------------
    $git = Resolve-Tool "git" $GitCandidates
    if (-not $git) { Fail-Sync "git.exe not found (checked PATH and standard install locations); push skipped." }
    $toplevel = & $git -C $RepoRoot rev-parse --show-toplevel
    if ($LASTEXITCODE -ne 0 -or -not $toplevel) {
        Fail-Sync "$RepoRoot is not a Git working tree; push skipped."
    }

    # --- verify the remote URL is exactly the expected one --------------------------------------
    $url = & $git -C $RepoRoot remote get-url origin
    if ($LASTEXITCODE -ne 0) { Fail-Sync "origin remote not configured in $RepoRoot; push skipped." }
    $urlNorm   = $url.Trim()
    $expected  = $ExpectedRemote
    if ($urlNorm -ieq ($expected -replace '\.git$', '')) { $urlNorm = $expected }
    if ($urlNorm -ine $expected) {
        Fail-Sync ("origin remote URL is '{0}' but must be '{1}'; refusing to push." -f $url, $ExpectedRemote)
    }

    # --- verify the local development branch exists ------------------------------------------------
    & $git -C $RepoRoot rev-parse --verify --quiet "refs/heads/$ExpectedBranch" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Fail-Sync "local branch '$ExpectedBranch' not found; refusing to push (branch creation/deletion needs user approval)."
    }

    # --- count unpushed commits ------------------------------------------------------------------
    & $git -C $RepoRoot rev-parse --verify --quiet "refs/remotes/origin/$ExpectedBranch" | Out-Null
    $haveTracking = ($LASTEXITCODE -eq 0)
    $pending = -1
    if ($haveTracking) {
        $countText = & $git -C $RepoRoot rev-list --count "refs/remotes/origin/$ExpectedBranch..refs/heads/$ExpectedBranch"
        if ($LASTEXITCODE -ne 0) { Fail-Sync "could not count unpushed commits on $ExpectedBranch." }
        $pending = [int]$countText.Trim()
    }
    if ($haveTracking -and $pending -eq 0) {
        Write-SyncLog "OK    development is synchronized with origin/development; nothing to push."
        exit 0
    }

    # --- verify the repository is still PRIVATE (fail closed) -----------------------------------------
    $gh = Resolve-Tool "gh" $GhCandidates
    if (-not $gh) { Fail-Sync "gh.exe not found (checked PATH and standard install locations); cannot verify privacy; push skipped." }
    $visibility = & $gh repo view $ExpectedRepo --json visibility --jq .visibility
    if ($LASTEXITCODE -ne 0) {
        Fail-Sync "GitHub CLI could not verify repository visibility (auth/network?); refusing to push."
    }
    if ($visibility.Trim() -ne "PRIVATE") {
        Fail-Sync "repository '$ExpectedRepo' visibility is '$($visibility.Trim())' (expected PRIVATE); refusing to push."
    }

    # --- push ONLY development, explicit refspec, never force ------------------------------------------
    $headBefore = & $git -C $RepoRoot rev-parse "refs/heads/$ExpectedBranch"
    if ($LASTEXITCODE -ne 0) { Fail-Sync "could not resolve refs/heads/$ExpectedBranch." }
    Write-SyncLog "INFO  current branch: $(& $git -C $RepoRoot rev-parse --abbrev-ref HEAD); pending commits: $(if ($pending -ge 0) { $pending } else { 'unknown (no tracking ref yet)' })"
    & $git -C $RepoRoot push origin "refs/heads/${ExpectedBranch}:refs/heads/${ExpectedBranch}"
    $pushCode = $LASTEXITCODE
    if ($pushCode -ne 0) {
        Fail-Sync "git push origin $ExpectedBranch failed (exit $pushCode) -- see the git message above; local commits are preserved. If this is a non-fast-forward rejection, fetch and investigate; never force-push."
    }

    $headAfter = & $git -C $RepoRoot rev-parse "refs/heads/$ExpectedBranch"
    Write-SyncLog "SYNCED origin/$ExpectedBranch -> $headAfter (local commits preserved on any failure)."
    exit 0
}
finally {
    if ($null -ne $mutex -and $acquired) {
        try { $mutex.ReleaseMutex(); $mutex.Dispose() } catch { }
    }
}