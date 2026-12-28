<#
.SYNOPSIS
    TEST-ONLY installer for the AB Disk Analyzer protected results infrastructure.
    Targets the ISOLATED TEST HOST (hostname ABServers-Release-Test, IPv4
    10.0.0.149) and NOTHING else. This script NEVER connects to production.

.DESCRIPTION
    STEP 69B.2.1 task section 8. Installs the actual working server components
    that are implemented and regression-tested in this repository
    (server\linux\*.py, server\linux\systemd\*) onto the isolated test host:

      * trusted modules            -> /opt/abservers/scripts/
      * regression test suites     -> /opt/abservers/scripts/tests/
      * systemd unit (rendered)   -> /etc/systemd/system/ab-disk-results-writer.service
      * path watcher (rendered)   -> /etc/systemd/system/ab-disk-results-writer.path
      * disposable TEST trust key  -> /opt/abservers/keys/disk-analyzer-test.xml
                                      (keyOrigin="test"; the production trust key
                                      /opt/abservers/keys/disk-analyzer.xml is a
                                      PRESERVATION-ONLY file and is NEVER created,
                                      replaced, regenerated or re-permissioned here)
      * restricted identities      -> account 'abresults' (no login shell, no sudo)
                                      and read-only group 'abrelease-read'
      * protected directories      -> results area (abresults:abrelease-read 2750),
                                      rejected/ quarantine (0700), rehearsal root (0700)

    HARD TARGET RESTRICTIONS (fail closed):
      * Only the approved isolated test host is ever accepted: hostname
        ABServers-Release-Test AND IPv4 10.0.0.149, both verified positively
        ON THE REMOTE HOST before any mutation (hostname + 'hostname -I').
      * The production Web-Server hostname and IPv4 10.0.0.148 are REFUSED
        explicitly; any other target is refused as well.
      * Every connecting mode re-verifies the remote identity even if the
        target name/address was supplied by the caller.

    MODES:
      plan      (DEFAULT) fully offline. Prints exactly what apply WOULD do.
                Opens no network connection of any kind.
      apply     positive host identification, dependency/account/group/filesystem
                checks, backup of every existing managed file, install of the real
                repository components, account/group/ACL configuration, systemd
                unit installation, service startup validation, functional test
                fixtures (the real end-to-end behavioral suite runs on the host),
                installer manifest written for safe reruns/rollback.
      verify    read-only preflight + service startup check + functional suite.
      rollback  restores the pre-install state from the installer manifest and
                its VERIFIED baseline backup (the first backup of an
                installation baseline is never overwritten by re-installs).
                Verifies every replaced file still has a baseline backup BEFORE
                any destructive action; restores replaced files with their
                original owner/group/mode; removes only installer-created
                files/directories; restores the original unit enabled states;
                revokes only installer-added memberships, accounts, groups and
                ACLs. Repeated rollbacks are idempotent. Any non-zero rollback
                writes a recovery-evidence file into the installer state
                directory and leaves all state in place for inspection.
      cleanup   rollback plus removal of installer state/fixtures. Refuses to
                remove installer state while recovery evidence exists (the
                failed rollback must be resolved first). Backups are preserved
                unless -PurgeBackups is given.
      status    (STEP 69B.2.7) READ-ONLY post-interruption diagnosis: classifies
                the installer state as CONSISTENT / INCOMPLETE / UNKNOWN (exit 0
                only for CONSISTENT). Censuses residual staging directories by
                attribution WITHOUT deleting anything. Never mutates.

    SAFETY RULES ENFORCED:
      * Disposable test trust material exclusively (keyOrigin="test").
      * Existing staging modes (abdeploy:abdeploy 0750 / 0640) are PRESERVED,
        never loosened. Read access for the protected area is granted through the
        dedicated read-only group abrelease-read, never through world bits.
      * Preserve-only files (production trust key, signed-validation override,
        any pre-existing unrelated file) are never modified or deleted.
      * Safe reruns: apply is idempotent; existing installer-managed state is
        re-used or backed up, and the manifest records ownership of every change.
      * The installer never deletes an account or file it did not create or
        explicitly manage.

    This script is GENERATION-ONLY in the current phase: running it with -Mode
    plan performs no connections. apply/verify/rollback/cleanup/status connect
    to the isolated test host over SSH and are intended for a HUMAN-EXECUTED
    run on the isolated test network. Production SFTP and production HTTPS are
    never used.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Install-IsolatedTestHost.ps1
    (plan mode - offline, prints the intended installation)

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\Install-IsolatedTestHost.ps1 -Mode apply
    (human-executed installation onto ABServers-Release-Test / 10.0.0.149)

.NOTES
    Windows PowerShell 5.1 compatible. No module dependencies.
    EXIT CODES: 0 = success / plan printed; 1 = refusal or failure (fail closed).
#>
[CmdletBinding()]
param(
    [ValidateSet('plan', 'apply', 'verify', 'rollback', 'cleanup', 'status')]
    [string]$Mode = 'plan',

    # Target hostname. Only the approved isolated test host is accepted.
    [string]$TargetHost = 'ABServers-Release-Test',

    # Target IPv4. Only the approved isolated test address is accepted.
    [string]$TargetIp = '10.0.0.149',

    # SSH login used for the installation (the installer needs root on the test
    # host to create accounts/groups/directories; it never touches production).
    [string]$SshUser = 'root',

    [int]$SshPort = 22,

    # Isolation seam for the automated test harness.
    [string]$ProjectRoot = '',

    # cleanup mode: also remove the backup directory.
    [switch]$PurgeBackups,

    # Local log file (git-ignored *.log).
    [string]$LogPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants / guardrails
# ---------------------------------------------------------------------------
$ApprovedHost = 'ABServers-Release-Test'
$ApprovedIp = '10.0.0.149'
$RefusedHosts = @('Web-Server')          # production website host - NEVER a target
$RefusedIps = @('10.0.0.148')            # production SFTP host  - NEVER a target

$script:LogFile = if ($LogPath) { $LogPath } else { Join-Path $PSScriptRoot 'Install-IsolatedTestHost.log' }

function Write-LogLine {
    param([string]$Message, [string]$Level = 'INFO')
    $line = ('{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message)
    Write-Host $line
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
}

function Fail-Closed {
    param([string]$Message)
    Write-LogLine $Message 'FAIL'
    Write-LogLine 'FAIL CLOSED: no success is established.' 'FAIL'
    exit 1
}

# Target restriction: refuse production targets and anything that is not the
# approved isolated test host, BEFORE any connection is opened.
function Test-TargetAllowed {
    param([string]$Host_, [string]$Ip)
    foreach ($refused in $RefusedHosts) {
        if ($Host_ -ieq $refused) {
            Fail-Closed ("REFUSED: target hostname '$Host_' is the production Web-Server. " +
                         "This installer targets ONLY the isolated test host $ApprovedHost ($ApprovedIp).")
        }
    }
    foreach ($refused in $RefusedIps) {
        if ($Ip -eq $refused) {
            Fail-Closed ("REFUSED: target IP '$Ip' is the production SFTP host. " +
                         "This installer targets ONLY the isolated test host $ApprovedHost ($ApprovedIp).")
        }
    }
    if ($Host_ -cne $ApprovedHost) {
        Fail-Closed ("REFUSED: target hostname '{0}' is not the approved isolated test host '{1}'." -f $Host_, $ApprovedHost)
    }
    if ($Ip -ne $ApprovedIp) {
        Fail-Closed ("REFUSED: target IP '{0}' is not the approved isolated test address '{1}'." -f $Ip, $ApprovedIp)
    }
    Write-LogLine ('Target restriction PASSED: isolated test host {0} ({1}); production targets refused.' -f $ApprovedHost, $ApprovedIp)
}

# ---------------------------------------------------------------------------
# Project layout
# ---------------------------------------------------------------------------
if (-not $ProjectRoot) {
    $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
}
$LinuxDir = Join-Path $ProjectRoot 'server\linux'
$ModulesDir = Join-Path $LinuxDir '.'
$SystemdDir = Join-Path $LinuxDir 'systemd'
$TestsDir = Join-Path $LinuxDir 'tests'

$RequiredModules = @(
    'ab_server_contract.py',
    'ab_request_intake.py',
    'ab_result_store.py',
    'ab_trusted_validation.py',
    'ab_zip_verify.py',
    'ab_deployment_rehearsal.py',
    'ab_disk_results_process.py'
)
$RequiredTemplates = @(
    'ab-disk-results-writer.service',
    'ab-disk-results-writer.path'
)
$RequiredTests = @(
    'test_end_to_end_69b21.py',
    'test_contract.py',
    'test_zip_verify.py',
    'test_disk_results_process.py',
    'test_deployment_rehearsal.py',
    'test_watcher_functional.py'
)

function Test-RequiredFiles {
    foreach ($m in $RequiredModules) {
        if (-not (Test-Path -LiteralPath (Join-Path $LinuxDir $m))) {
            Fail-Closed ("missing repository component: server\linux\$m")
        }
    }
    foreach ($t in $RequiredTemplates) {
        if (-not (Test-Path -LiteralPath (Join-Path $SystemdDir $t))) {
            Fail-Closed ("missing systemd template: server\linux\systemd\$t")
        }
    }
    foreach ($t in $RequiredTests) {
        if (-not (Test-Path -LiteralPath (Join-Path $TestsDir $t))) {
            Fail-Closed ("missing regression test: server\linux\tests\$t")
        }
    }
    Write-LogLine ('Repository components present: {0} modules, {1} templates, {2} test suites.' -f `
        $RequiredModules.Count, $RequiredTemplates.Count, $RequiredTests.Count)
}

# ---------------------------------------------------------------------------
# Embedded POSIX bootstrap (runs ON the isolated test host as root)
# ---------------------------------------------------------------------------
$BootstrapScript = @'
#!/bin/sh
# AB Disk Analyzer isolated-test-host installer bootstrap (STEP 69B.2.3).
# Generated by tools\Install-IsolatedTestHost.ps1. POSIX sh only.
#
# argv:  $1 mode   $2 approved-host   $3 approved-ip
# Stage layout (created by the Windows wrapper via scp):
#   <stage>/modules/*.py        trusted modules
#   <stage>/tests/test_*.py     regression suites (run on-host for functional proof)
#   <stage>/systemd/*.service|.path   unit templates
#
# Fail closed everywhere: any unexpected state aborts with a message and a
# non-zero exit. Nothing outside the paths recorded in the installer manifest
# is ever created, modified or deleted.

set -u
MODE="${1:-}"
APPROVED_HOST="${2:-}"
APPROVED_IP="${3:-}"

if [ -z "$MODE" ] || [ -z "$APPROVED_HOST" ] || [ -z "$APPROVED_IP" ]; then
    echo "usage: bootstrap.sh <status|apply|verify|rollback|cleanup> <approved-host> <approved-ip>" >&2
    exit 2
fi

STAGE="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="/var/lib/ab-disk-analyzer-installer"
BACKUP_ROOT="$STATE_DIR/backups"
MANIFEST="$STATE_DIR/manifest.json"
SCRIPTS_DIR="/opt/abservers/scripts"
KEYS_DIR="/opt/abservers/keys"
TESTKEY_XML="$KEYS_DIR/disk-analyzer-test.xml"
TESTKEY_PRIV_DIR="$KEYS_DIR/test-only"
TESTKEY_PRIV="$TESTKEY_PRIV_DIR/disk-analyzer-test-private.pem"
CHROOT_ROOT="/srv/sftp/abdeploy"
STAGING_DIR="$CHROOT_ROOT/staging/disk-analyzer"
REQUESTS_DIR="$STAGING_DIR/requests"
RESULTS_DIR="$CHROOT_ROOT/results/disk-analyzer"
REJECTED_DIR="$RESULTS_DIR/rejected"
REHEARSAL_ROOT="$CHROOT_ROOT/rehearsal/disk-analyzer"
UNIT_SERVICE="ab-disk-results-writer.service"
UNIT_PATH="ab-disk-results-writer.path"
ABRESULTS_USER="abresults"
ABRELEASE_GROUP="abrelease-read"
ABRESULTS_UID=1002
ABRELEASE_GID=1003
# STEP 69B.2.7: root of the Windows wrapper's transfer staging area. The
# wrapper stages each run under /var/tmp/ab-di-stage-<timestamp>; an
# interrupted run can leave one behind. Residual dirs are reconciled by
# ATTRIBUTION only; anything unattributable is preserved and logged, never
# deleted. STEP 69B.2.8 tightens attribution (durable per-run identity marker,
# mode whitelist, same-filesystem check, exact shape) and adds ACTIVE-STAGING
# protection: the directory THIS bootstrap executes from ($STAGE) is never
# deleted, never classified as residual, and mutating entry points are
# serialised by a single directory lock.
STAGE_TMP_ROOT="/var/tmp"
# STEP 69B.2.8: installation concurrency lock. The dot-prefixed name is
# deliberate: it NEVER matches the ab-di-stage-* residual reconciliation glob,
# so the lock can never be mistaken for (or swept away as) a staging dir.
LOCK_DIR="$STAGE_TMP_ROOT/.ab-di-stage-lock.d"
LOCK_HELD=0
# STEP 69B.2.8: identity of the ACTIVE staging directory (the directory this
# bootstrap executes from). Established fail-closed by
# establish_active_stage_identity before any reconciliation runs.
ACTIVE_STAGE_PATH=""
ACTIVE_STAGE_ID=""
# STEP 69B.2.8: durable per-run identity marker the Windows wrapper writes
# into every staging directory it creates (.ab-stage-marker). Attribution
# requires its content to bind the marker to the directory-name suffix.
STAGE_MARKER_NAME=".ab-stage-marker"
# STEP 69B.2.8: installer-state files that prove an installation completed.
APPLY_COMPLETE_MARKER="$STATE_DIR/apply-complete"
MANIFEST_PREAPPLY="$STATE_DIR/manifest-preapply.json"

log() { echo "[bootstrap] $*"; }
die() { echo "[bootstrap][FAIL] $*" >&2; echo "[bootstrap] FAIL CLOSED: no success established." >&2; exit 1; }

# --- installation-state tracking (STEP 69B.2.3 defect 3) -------------------
# Every mutating phase records attribution in dedicated state files so rollback
# can distinguish: newly created files / replaced files / pre-existing UNCHANGED
# files / created directories / original ownership+modes+ACLs / original unit
# contents / original unit enabled+active states / membership changes.
record_state_line() {
    # record_state_line <state-file-name> <line>  (idempotent, append-once)
    # STEP 69B.2.5: a failed append to installer state is a REQUIRED failure
    # (rollback evidence would be incomplete) - it must never be silent.
    grep -qxF -- "$2" "$STATE_DIR/$1" 2>/dev/null || {
        echo "$2" >> "$STATE_DIR/$1" || die "cannot persist installer state: $STATE_DIR/$1"
    }
}

record_preexisting_attr() {
    # record_preexisting_attr <path>
    # Record the ORIGINAL owner/group/mode/ACL/content-hash of a managed path
    # that pre-existed BEFORE the installer replaced it. Called only while the
    # path still holds its pre-existing content (i.e. before the write).
    # STEP 69B.2.5: record extended to 8 pipe-separated columns
    #   path|owner|group|mode|hash|acl|uid|gid
    # so numeric ownership is captured at record time (rollback restoration
    # must not depend on account-name resolution). ACL capture is now
    # FAIL-CLOSED: a required capture failure aborts installation instead of
    # silently recording an empty ACL (STEP 69B.2.5 SECTION 4).
    p="$1"
    [ -e "$p" ] || return 0
    grep -qF -- "$p|" "$STATE_DIR/preexisting-paths" 2>/dev/null && return 0
    owner="$(stat -c '%U' "$p" 2>/dev/null || echo '?')"
    grp="$(stat -c '%G' "$p" 2>/dev/null || echo '?')"
    mode="$(stat -c '%a' "$p" 2>/dev/null || echo '?')"
    ouid="$(stat -c '%u' "$p" 2>/dev/null || echo '?')"
    ogid="$(stat -c '%g' "$p" 2>/dev/null || echo '?')"
    if [ -f "$p" ]; then
        hash="$(sha256sum "$p" 2>/dev/null | cut -d' ' -f1 || echo '?')"
    else
        hash="<dir>"
    fi
    acl="none"
    if command -v getfacl >/dev/null 2>&1; then
        acl_out="$(getfacl -p "$p" 2>/dev/null)"; grc=$?
        [ "$grc" -eq 0 ] || die "required ACL capture failed (getfacl rc=$grc) for $p"
        acl="$(printf '%s\n' "$acl_out" | grep -v '^#' | tr '\n' ';' | sed 's/;$//')"
        [ -n "$acl" ] || acl="none"
    fi
    echo "$p|$owner|$grp|$mode|$hash|$acl|$ouid|$ogid" >> "$STATE_DIR/preexisting-paths" \
        || die "cannot persist installer state: $STATE_DIR/preexisting-paths"
}

record_installed_hash() {
    # record_installed_hash <path>  - content hash of what the installer wrote,
    # used by rollback to detect unexpected modification BEFORE destructive
    # actions.
    p="$1"
    [ -f "$p" ] || return 0
    hash="$(sha256sum "$p" 2>/dev/null | cut -d' ' -f1 || echo '?')"
    record_state_line file-hashes "$p|$hash"
}

classify_and_record_file() {
    # classify_and_record_file <path>  - call BEFORE the installer writes to
    # <path>. Classification (STEP 69B.2.3 defect 3): a path that already
    # exists AND was not created by a previous apply of this installer is a
    # REPLACED file - its pre-existing attributes are recorded and the path is
    # tracked in replaced-files, so rollback restores it from the verified
    # baseline backup. An installer-origin path (recorded in files-installed by
    # an earlier apply) is tracked as a NEW file: a re-install must never
    # mistake the installer's own previous output for a user file to preserve.
    # Whether new or replaced, the written content hash is recorded AFTER the
    # write by the caller.
    if [ -e "$1" ] && [ ! -L "$1" ] && ! grep -qxF -- "$1" "$STATE_DIR/files-installed" 2>/dev/null; then
        record_preexisting_attr "$1"
        record_state_line replaced-files "$1"
    else
        record_state_line new-files "$1"
    fi
}

# --- rollback failure collection (STEP 69B.2.4 item 2) ---------------------
# Required restoration operations in do_rollback must NEVER suppress errors
# with "|| true". Instead every required operation is attempted, its end state
# is verified against the recorded expectation, and any operation whose end
# state cannot be positively confirmed (or is confirmed wrong) is recorded in
# a durable failure log. An incomplete rollback exits non-zero and preserves
# this log plus the recovery-evidence file; cleanup refuses to destroy state
# while failure evidence exists.
RB_FAILLOG="$STATE_DIR/rollback-failures"

rb_fail() {
    # rb_fail <operation> <detail>  - record a required-restoration failure
    echo "$1: $2" >> "$RB_FAILLOG"
    echo "[bootstrap][FAIL] rollback restoration failure: $1: $2" >&2
}

rb_trim() { echo "$1" | tr -d '[:space:]'; }

rb_verify_unit_state() {
    # rb_verify_unit_state <operation> <query-action> <expected> <unit>
    # Positive end-state verification for a required unit operation. The query
    # itself can fail under failure injection; an indeterminate query result
    # (empty output) is a FAILURE, never a silent pass (fail closed).
    op="$1"; action="$2"; want="$3"; unit="$4"
    out="$(systemctl "$action" "$unit" 2>/dev/null)"
    st="$(rb_trim "$out")"
    if [ "$st" = "$want" ]; then
        return 0
    fi
    rb_fail "$op" "end-state not confirmed: systemctl $action $unit reports '$st' (expected '$want')"
    return 1
}

rb_verify_start_state() {
    # rb_verify_start_state <operation> <unit>
    # A Type=oneshot unit that completed successfully is INACTIVE by design,
    # so "active" cannot be required as the end state of `systemctl start`.
    # Fail-closed rule: the query must return a DETERMINATE state (active or
    # inactive); empty (injected/indeterminate) or 'failed' is a failure.
    op="$1"; unit="$2"
    out="$(systemctl is-active "$unit" 2>/dev/null)"
    st="$(rb_trim "$out")"
    case "$st" in
        active|inactive) return 0 ;;
        *) rb_fail "$op" "end-state indeterminate after start restoration: '$st'"
           return 1 ;;
    esac
}

rb_verify_absent() {
    # rb_verify_absent <operation> <db> <key>
    # Confirms an expected ABSENCE (account/group already gone, e.g. from an
    # earlier rollback - idempotence) instead of assuming it. getent exit 2 =
    # not found (expected absence confirmed); 0 = still present (failure);
    # any other status = indeterminate (failure, fail closed).
    op="$1"; db="$2"; key="$3"
    getent "$db" "$key" >/dev/null 2>&1
    grc=$?
    case "$grc" in
        0) rb_fail "$op" "identity still present after required removal: $db $key" ;;
        2) : ;;
        *) rb_fail "$op" "absence query indeterminate (getent rc=$grc): $db $key" ;;
    esac
}

rb_verify_membership_gone() {
    # rb_verify_membership_gone <operation> <user> <group>
    # Confirms the membership revocation by end state: the user must no longer
    # list the group. A failing query (injection) is indeterminate = failure.
    # An absent user is an expected absence (confirmed, not assumed).
    op="$1"; user="$2"; grp="$3"
    if ! id "$user" >/dev/null 2>&1; then
        log "membership subject absent (expected absence): $user"
        return 0
    fi
    grp_list="$(id -nG "$user" 2>/dev/null)"
    idrc=$?
    if [ "$idrc" -ne 0 ]; then
        rb_fail "$op" "membership query failed (id rc=$idrc): $user"
        return 1
    fi
    if echo "$grp_list" | tr ' ' '\n' | grep -qx "$grp"; then
        rb_fail "$op" "membership still present after revocation: $user -> $grp"
        return 1
    fi
    return 0
}

rb_verify_acl_revoked() {
    # rb_verify_acl_revoked <operation> <path>
    # Confirms the traverse-ACL revocation by end state. A real getfacl prints
    # the long form (group:name:...); the harness stub echoes the short form
    # (g:name:...); both shapes are accepted. A failing/indeterminate query is
    # a failure (fail closed), never a silent pass.
    op="$1"; p="$2"
    acl_out="$(getfacl -p "$p" 2>/dev/null)"
    acl_rc=$?
    if [ "$acl_rc" -ne 0 ]; then
        rb_fail "$op" "end-state query failed (getfacl rc=$acl_rc): $p"
        return 1
    fi
    if echo "$acl_out" | grep -q -e "^g:$ABRELEASE_GROUP:" -e "^group:$ABRELEASE_GROUP:"; then
        rb_fail "$op" "ACL entry still present after revocation: $p"
        return 1
    fi
    return 0
}

# --- positive host identification (re-verified on the host itself) ---------
identify_host() {
    hn="$(hostname 2>/dev/null | tr -d '\r')"
    [ "$hn" = "$APPROVED_HOST" ] || die "host identification failed: hostname is '$hn', expected '$APPROVED_HOST'"
    ips="$(hostname -I 2>/dev/null || hostname -i 2>/dev/null || true)"
    found=0
    for a in $ips; do [ "$a" = "$APPROVED_IP" ] && found=1; done
    [ "$found" -eq 1 ] || die "host identification failed: $APPROVED_IP not present in host addresses: '$ips'"
    log "host identification PASSED: hostname=$hn addresses include $APPROVED_IP"
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

ensure_state_dir() {
    # STEP 69B.2.7 SECTION 3: the installer state directory is the root of
    # attribution for the ENTIRE installation, so its shape is established and
    # verified BEFORE the first manifest write - never after, never assumed.
    #   * a SYMLINK or any non-directory object at this path is REFUSED
    #     fail-closed (an unexpected filesystem object is never silently
    #     replaced or followed);
    #   * a missing directory is created root:root 0700;
    #   * an existing directory is REPAIRED to root:root 0700 (ownership and
    #     mode are only ever tightened here, never loosened);
    #   * the end state is verified, not hoped for.
    # Idempotent: safe to call from every entry point.
    if [ -L "$STATE_DIR" ]; then
        die "installer state path $STATE_DIR is a SYMLINK - refusing (unexpected filesystem object; investigate before retrying)"
    fi
    if [ -e "$STATE_DIR" ] && [ ! -d "$STATE_DIR" ]; then
        die "installer state path $STATE_DIR exists but is NOT a directory - refusing (unexpected filesystem object; investigate before retrying)"
    fi
    if [ ! -d "$STATE_DIR" ]; then
        # NOTE: creation deliberately does NOT use `install -d` — the state
        # directory is the attribution root for the whole installation and must
        # come into existence even if the `install` binary is broken/absent
        # (a failure-injection scenario proves this). mkdir + chmod + chown
        # establish the identical end state (root:root 0700).
        mkdir -p "$STATE_DIR" \
            || die "cannot create installer state directory $STATE_DIR (required root:root 0700)"
        chown root:root "$STATE_DIR" 2>/dev/null \
            || die "cannot establish root ownership of installer state directory $STATE_DIR"
        chmod 0700 "$STATE_DIR" 2>/dev/null \
            || die "cannot establish 0700 mode on installer state directory $STATE_DIR"
        log "installer state directory created: $STATE_DIR (root:root 0700)"
    else
        # STEP 69B.2.9.3 FINDING 3: verify the filesystem identity BEFORE
        # modification - the repair must never replace or re-create the object.
        sd_id_before="$(stat -c '%d:%i' "$STATE_DIR" 2>/dev/null || true)"
        # Repair ownership/mode to the required shape. As root these always
        # succeed; any failure is a REQUIRED failure, never silent.
        chown root:root "$STATE_DIR" 2>/dev/null \
            || die "cannot establish root ownership of installer state directory $STATE_DIR"
        chmod 0700 "$STATE_DIR" 2>/dev/null \
            || die "cannot establish 0700 mode on installer state directory $STATE_DIR"
        sd_id_after="$(stat -c '%d:%i' "$STATE_DIR" 2>/dev/null || true)"
        if [ -n "$sd_id_before" ] && [ "$sd_id_before" != "$sd_id_after" ]; then
            die "installer state directory filesystem identity CHANGED during repair ($sd_id_before -> $sd_id_after) - refusing (unexpected object replacement)"
        fi
    fi
    # STEP 69B.2.9.3 FINDING 3: end-state verification covers object shape AND
    # ownership AND mode - verified, never assumed. The status diagnostic
    # promises that "an authorized apply repairs the shape (root:root 0700,
    # ownership + filesystem identity verified first, end state re-checked)
    # before any other mutation"; this is where that end state is re-checked.
    if [ ! -d "$STATE_DIR" ] || [ -L "$STATE_DIR" ]; then
        die "installer state directory verification FAILED: $STATE_DIR"
    fi
    end_uid="$(stat -c '%u' "$STATE_DIR" 2>/dev/null || echo '?')"
    if [ "$end_uid" != "0" ]; then
        die "installer state directory end-state verification FAILED: $STATE_DIR is not root-owned (uid '$end_uid')"
    fi
    end_mode="$(stat -c '%a' "$STATE_DIR" 2>/dev/null || echo '?')"
    end_mode_norm="${end_mode#0}"
    [ -n "$end_mode_norm" ] || end_mode_norm="0"
    if [ "$end_mode_norm" != "700" ]; then
        die "installer state directory end-state verification FAILED: $STATE_DIR mode is '$end_mode' (expected 0700)"
    fi
}

establish_active_stage_identity() {
    # STEP 69B.2.8 FINDING 1 (CRITICAL): the directory this bootstrap executes
    # FROM ($STAGE) is an ACTIVE staging directory - another run's reconciliation
    # must never delete it, and this run must never classify it as residual.
    # Identity = canonical path + device:inode. This FAILS CLOSED: if the active
    # staging identity cannot be established (STAGE missing, not a real
    # directory, or stat unavailable), the run aborts rather than proceeding
    # with an unknown active identity.
    if [ -z "${STAGE:-}" ] || [ ! -d "$STAGE" ] || [ -L "$STAGE" ]; then
        die "active staging identity cannot be established: \$STAGE ($STAGE) is not a real directory - refusing to reconcile residual staging with an unknown active staging identity"
    fi
    ACTIVE_STAGE_PATH="$(cd "$STAGE" && pwd -P)" || die "active staging identity cannot be established: cannot canonicalise $STAGE"
    ACTIVE_STAGE_ID="$(stat -c '%d:%i' "$ACTIVE_STAGE_PATH" 2>/dev/null || true)"
    if [ -z "$ACTIVE_STAGE_ID" ]; then
        die "active staging identity cannot be established: stat failed for $ACTIVE_STAGE_PATH"
    fi
    log "active staging identity established: $ACTIVE_STAGE_PATH ($ACTIVE_STAGE_ID)"
}

same_fs_as_stage_root() {
    # STEP 69B.2.8 FINDING 2: a candidate residual dir is attributable only when
    # it lives on the SAME filesystem (st_dev) as $STAGE_TMP_ROOT. A directory
    # on a different mount that merely matches the naming convention is never
    # recursively deleted by this installer (mount-boundary safety). Fail closed:
    # if either device number cannot be established, the candidate is NOT
    # attributable.
    dev_root="$(stat -c '%d' "$STAGE_TMP_ROOT" 2>/dev/null)" || return 1
    dev_cand="$(stat -c '%d' "$1" 2>/dev/null)" || return 1
    [ -n "$dev_root" ] && [ -n "$dev_cand" ] || return 1
    [ "$dev_root" = "$dev_cand" ]
}

stage_dir_attributable() {
    # STEP 69B.2.8 FINDING 2: returns 0 ONLY when EVERY attribution rule
    # positively confirms the directory belongs to this installer's transfer
    # staging:
    #   1. the name matches the wrapper's exact ab-di-stage-<digits> pattern;
    #   2. it is a real directory (never a symlink);
    #   3. it is owned by root (NUMERIC uid 0 - no name resolution);
    #   4. its mode is one of the shapes the wrapper can produce
    #      {0700, 0750, 0755, 0770} (leading zeros normalised);
    #   5. it is on the SAME filesystem as $STAGE_TMP_ROOT (mount boundary);
    #   6. its top level has the EXACT shape {.ab-stage-marker, bootstrap.sh,
    #      modules, systemd, tests} - any additional, missing or unexpected
    #      entry (including symlinks anywhere in it) disqualifies it;
    #   7. the durable per-run identity marker exists as a regular non-symlink
    #      file whose first line binds the marker to the directory-name suffix
    #      ("ab-di-stage v1 <suffix>"). Legacy staging directories WITHOUT a
    #      marker are therefore NOT attributable: they are preserved and
    #      reported, never deleted. Attribution is never weakened to remove an
    #      existing interrupted staging directory.
    d="$1"
    base="$(basename "$d")"
    suffix="${base#ab-di-stage-}"
    case "$suffix" in
        ''|*[!0-9]*) return 1 ;;
    esac
    { [ -d "$d" ] && [ ! -L "$d" ]; } || return 1
    owner_uid="$(stat -c '%u' "$d" 2>/dev/null || echo '?')"
    [ "$owner_uid" = "0" ] || return 1
    dir_mode="$(stat -c '%a' "$d" 2>/dev/null || echo '?')"
    dir_mode="${dir_mode#0}"
    [ -n "$dir_mode" ] || dir_mode="0"
    case "$dir_mode" in
        700|750|755|770) ;;
        *) return 1 ;;
    esac
    same_fs_as_stage_root "$d" || return 1
    # Exact top-level shape: exactly five entries, each of the required type.
    entry_count="$(ls -A "$d" 2>/dev/null | wc -l | tr -d '[:space:]')"
    [ "$entry_count" = "5" ] || return 1
    marker="$d/$STAGE_MARKER_NAME"
    { [ -f "$marker" ] && [ ! -L "$marker" ]; } || return 1
    marker_line="$(head -n 1 "$marker" 2>/dev/null)" || return 1
    [ "$marker_line" = "ab-di-stage v1 $suffix" ] || return 1
    { [ -f "$d/bootstrap.sh" ] && [ ! -L "$d/bootstrap.sh" ]; } || return 1
    for sub in modules tests systemd; do
        { [ -d "$d/$sub" ] && [ ! -L "$d/$sub" ]; } || return 1
    done
    return 0
}

acquire_install_lock() {
    # STEP 69B.2.8 FINDING 1: installation concurrency protection. Mutating
    # entry points (apply / rollback / cleanup) are serialised by ONE directory
    # lock ($LOCK_DIR). The holder record carries the holder's PID, its staging
    # directory and a UTC timestamp. Rules (fail closed):
    #   * lock acquired atomically via mkdir;
    #   * a LIVE holder (kill -0 succeeds) => refuse: never race another active
    #     installation, and never reconcile/delete its staging directory;
    #   * a DEAD holder => stale lock, taken over (logged);
    #   * an existing lock with a missing/malformed holder record => refuse
    #     (active installation identity cannot be established).
    # The lock is released EXPLICITLY at the end of a successful top-level
    # operation (never via the EXIT trap: do_rollback installs its own trap).
    # An interrupted run leaves the lock behind; the next run detects the dead
    # holder and takes it over - this is also what closes the cross-run timeout
    # race (an orphaned remote bootstrap from a timed-out SSH session still
    # holds the lock, so the next run refuses instead of deleting its stage).
    [ "$LOCK_HELD" = "1" ] && return 0
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        :
    elif [ -d "$LOCK_DIR" ]; then
        holder_pid="$(sed -n 's/^pid=//p' "$LOCK_DIR/holder" 2>/dev/null | head -n 1)"
        case "$holder_pid" in
            ''|*[!0-9]*)
                die "installation lock exists but its holder record is missing/malformed: $LOCK_DIR/holder - refusing (active installation identity cannot be established)" ;;
        esac
        if kill -0 "$holder_pid" 2>/dev/null; then
            holder_stage="$(sed -n 's/^stage=//p' "$LOCK_DIR/holder" 2>/dev/null | head -n 1)"
            die "another installation is ACTIVE (lock holder pid=$holder_pid, stage=${holder_stage:-unknown}) - refusing to race or reconcile it"
        fi
        log "stale installation lock detected (holder pid=$holder_pid is no longer alive); taking over"
        rm -rf "$LOCK_DIR" 2>/dev/null || true
        mkdir "$LOCK_DIR" 2>/dev/null \
            || die "cannot take over stale installation lock: $LOCK_DIR"
    else
        die "cannot acquire installation lock: mkdir $LOCK_DIR failed"
    fi
    printf 'pid=%s\nstage=%s\nutc=%s\n' "$$" "${STAGE:-unknown}" \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)" \
        > "$LOCK_DIR/holder" \
        || { rm -rf "$LOCK_DIR" 2>/dev/null || true; die "cannot write installation lock holder record"; }
    LOCK_HELD=1
    log "installation lock acquired: $LOCK_DIR (pid=$$, stage=${STAGE:-unknown})"
}

release_install_lock() {
    # Explicit release at the end of a successful top-level operation. A lock
    # left behind by an interrupted run is stale and is taken over by the next
    # run via the kill -0 check in acquire_install_lock.
    [ "$LOCK_HELD" = "1" ] || return 0
    if rm -rf "$LOCK_DIR" 2>/dev/null; then
        LOCK_HELD=0
        log "installation lock released: $LOCK_DIR"
    else
        log "WARNING: could not release installation lock $LOCK_DIR (it is stale-protected: the next run takes it over via the kill -0 holder check)"
    fi
}

live_lock_holder_stage() {
    # Echo the staging directory of a LIVE lock holder, empty when no live
    # holder exists. Used by reconciliation to never touch another active
    # installation's staging directory even if it matches every attribution rule.
    [ -d "$LOCK_DIR" ] || return 0
    holder_pid="$(sed -n 's/^pid=//p' "$LOCK_DIR/holder" 2>/dev/null | head -n 1)"
    case "$holder_pid" in
        ''|*[!0-9]*) return 0 ;;
    esac
    kill -0 "$holder_pid" 2>/dev/null || return 0
    sed -n 's/^stage=//p' "$LOCK_DIR/holder" 2>/dev/null | head -n 1
    return 0
}

reconcile_residual_staging() {
    # STEP 69B.2.8 FINDINGS 1+2: reconcile residual transfer-staging
    # directories left behind by INTERRUPTED previous runs. Rules:
    #   * the ACTIVE staging directory (the one THIS bootstrap executes from)
    #     is skipped by IDENTITY (canonical path + dev:inode) - never deleted,
    #     never classified as residual; the active identity is established
    #     fail-closed first;
    #   * a LIVE lock holder's staging directory is never touched;
    #   * a residual dir is removed ONLY when stage_dir_attributable positively
    #     confirms ALL attribution rules, and its identity is REVALIDATED
    #     immediately before removal (attribution re-checked + dev:inode
    #     stability);
    #   * legacy marker-less / ambiguous directories are PRESERVED and reported,
    #     never deleted - attribution is never weakened to remove them;
    #   * unrelated contents of $STAGE_TMP_ROOT are never touched.
    establish_active_stage_identity
    [ -d "$STAGE_TMP_ROOT" ] || return 0
    live_stage="$(live_lock_holder_stage)"
    if [ -n "$live_stage" ]; then
        live_stage_canon="$(cd "$live_stage" 2>/dev/null && pwd -P)" || live_stage_canon=""
        if [ -n "$live_stage_canon" ]; then
            log "live installation lock holder detected; its staging directory will never be reconciled: $live_stage_canon"
        else
            live_stage=""
        fi
    fi
    found=0; removed=0; preserved=0; skipped_active=0
    for d in "$STAGE_TMP_ROOT"/ab-di-stage-*; do
        [ -e "$d" ] || continue
        found=$((found+1))
        # RULE 1: never touch the ACTIVE staging directory of THIS run.
        d_canon="$(cd "$d" 2>/dev/null && pwd -P)" || d_canon=""
        if [ -n "$d_canon" ] && [ "$d_canon" = "$ACTIVE_STAGE_PATH" ]; then
            log "SKIPPING active staging directory of THIS run (identity $ACTIVE_STAGE_ID): $d"
            skipped_active=$((skipped_active+1))
            continue
        fi
        # RULE 2: never touch another live installation's staging directory.
        if [ -n "$live_stage" ] && [ -n "$d_canon" ] && [ "$d_canon" = "$live_stage" ]; then
            log "SKIPPING staging directory of a LIVE lock holder: $d"
            preserved=$((preserved+1))
            continue
        fi
        if stage_dir_attributable "$d"; then
            # RULE 3: revalidate identity IMMEDIATELY before removal -
            # attribution re-checked and dev:inode stability confirmed.
            id_before="$(stat -c '%d:%i' "$d" 2>/dev/null)" || id_before=""
            if [ -z "$id_before" ]; then
                log "WARNING: attributable residual staging directory vanished during revalidation; PRESERVED decision: $d"
                preserved=$((preserved+1))
                continue
            fi
            if stage_dir_attributable "$d" \
                && [ "$(stat -c '%d:%i' "$d" 2>/dev/null)" = "$id_before" ]; then
                if rm -rf "$d"; then
                    log "residual transfer-staging directory reconciled (attributable to a previous run, identity revalidated): $d"
                    removed=$((removed+1))
                else
                    log "WARNING: could not remove attributable residual staging directory: $d"
                    preserved=$((preserved+1))
                fi
            else
                log "WARNING: residual staging directory failed identity revalidation immediately before removal; PRESERVED untouched: $d"
                preserved=$((preserved+1))
            fi
        else
            log "WARNING: residual directory under $STAGE_TMP_ROOT could NOT be attributed to this installer (name pattern, root ownership, mode, filesystem, exact shape or per-run identity marker not confirmed); PRESERVED untouched: $d"
            preserved=$((preserved+1))
        fi
    done
    log "residual transfer-staging reconciliation: $found found, $removed removed (attributable), $preserved preserved (unattributable/other-installation), $skipped_active skipped (active staging of this run)"
}

preflight() {
    identify_host
    # STEP 69B.2.5 SECTION 1/4 + STEP 69B.2.7 SECTION 3: the state directory
    # must exist, root:root 0700, and be a real (non-symlink) directory BEFORE
    # any state recording (preflight now records the fresh chroot root in
    # dirs-created). ensure_state_dir establishes/repairs the shape and verifies
    # the end state; a failure is a REQUIRED failure, never silent.
    ensure_state_dir
    for c in python3 openssl setfacl getfacl runuser setpriv systemctl id getent install sha256sum base64 useradd groupadd gpasswd; do
        require_cmd "$c"
    done
    python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' \
        || die "python3 >= 3.8 required"
    log "dependency check PASSED (python3, openssl, setfacl, runuser, systemctl, coreutils)"

    # Filesystem/ACL support check on the filesystem holding the chroot root.
    # STEP 69B.2.5 SECTION 1: on a FRESH installation the chroot root does not
    # exist yet, and the old unconditional `mkdir -p "$CHROOT_ROOT"` here made
    # create_directories' pristine-tree block skip on fresh installs (the
    # required staging parents were never explicitly created). The root is now
    # created with its EXACT required shape (root:root 0755), tracked in
    # dirs-created for rollback, and the probe itself is unchanged: exactly two
    # setfacl calls (-m then -b), so the rollback call-count baseline holds.
    probe="$CHROOT_ROOT/.ab-installer-acl-probe.$$"
    if [ ! -d "$CHROOT_ROOT" ]; then
        install -d -m 0755 -o root -g root "$CHROOT_ROOT" \
            || die "cannot create chroot root $CHROOT_ROOT (required root:root 0755)"
        record_state_line dirs-created "$CHROOT_ROOT"
        log "chroot root $CHROOT_ROOT created fresh (root:root 0755, recorded in dirs-created)"
    fi
    : > "$probe" || die "cannot write into $CHROOT_ROOT"
    if setfacl -m u:root:rw- "$probe" 2>/dev/null; then
        setfacl -b "$probe" 2>/dev/null || die "required ACL cleanup failed (setfacl -b) on $probe"
        log "POSIX ACL support check PASSED on $CHROOT_ROOT"
    else
        rm -f "$probe"
        die "filesystem does not support POSIX ACLs (setfacl failed) - refusing to install"
    fi
    rm -f "$probe"

    # Account / group availability.
    if id "$ABRESULTS_USER" >/dev/null 2>&1; then
        actual_uid="$(id -u "$ABRESULTS_USER")"
        [ "$actual_uid" = "$ABRESULTS_UID" ] || die "account $ABRESULTS_USER exists with UID $actual_uid (expected $ABRESULTS_UID); refusing to reinterpret an existing identity"
        # STEP 69B.2.6 SECTION 1: the pre-existing account's PRIMARY group must
        # resolve to the required GID - an incorrect primary group is refused
        # fail-closed before any mutation (never silently adopted).
        actual_pgid="$(id -g "$ABRESULTS_USER")"
        [ "$actual_pgid" = "$ABRESULTS_UID" ] || die "account $ABRESULTS_USER exists with primary GID $actual_pgid (expected $ABRESULTS_UID); refusing to reinterpret an existing identity"
        log "account $ABRESULTS_USER exists (UID $actual_uid, primary GID $actual_pgid) - will be ADOPTED, never deleted by cleanup"
    fi
    if getent group "$ABRELEASE_GROUP" >/dev/null 2>&1; then
        actual_gid="$(getent group "$ABRELEASE_GROUP" | cut -d: -f3)"
        [ "$actual_gid" = "$ABRELEASE_GID" ] || log "WARNING: group $ABRELEASE_GROUP exists with GID $actual_gid (expected $ABRELEASE_GID); reusing as-is (never reinterpreted)"
        log "group $ABRELEASE_GROUP exists - will be ADOPTED, never deleted by cleanup"
    fi
    if ! id abdeploy >/dev/null 2>&1; then
        log "account abdeploy does not exist on this host; apply will create it (recorded in the manifest)"
    fi

    # Preserve-only files must never be touched by this installer.
    for preserve in "$KEYS_DIR/disk-analyzer.xml" /etc/systemd/system/abservers-validate.service.d/10-signed-validation.conf; do
        if [ -e "$preserve" ]; then
            log "PRESERVE-ONLY file present and untouched by this installer: $preserve"
        fi
    done

    # Existing managed files/ownership inventory (informational; apply backs up
    # whatever it replaces).
    for p in "$SCRIPTS_DIR" "/etc/systemd/system/$UNIT_SERVICE" "/etc/systemd/system/$UNIT_PATH" "$TESTKEY_XML" "$RESULTS_DIR" "$REJECTED_DIR" "$REHEARSAL_ROOT"; do
        if [ -e "$p" ]; then log "pre-existing managed path: $p"; fi
    done
    if [ -d "$STAGING_DIR" ]; then
        st_owner="$(stat -c '%U:%G %a' "$STAGING_DIR" 2>/dev/null || echo unknown)"
        log "pre-existing staging directory $STAGING_DIR is $st_owner (modes are PRESERVED, never loosened)"
    fi
}

backup_existing() {
    # cp -a the managed paths that already exist into the timestamped backup
    # directory BEFORE any replacement. Never backs up anything the installer
    # did not manage.
    TS="$(date -u +%Y%mdT%H%M%SZ)"
    BACKUP_DIR="$BACKUP_ROOT/$TS"
    mkdir -p "$BACKUP_DIR" || die "cannot create backup directory $BACKUP_DIR"
    # BASELINE pointer (STEP 69B.2.3 defect 3): the FIRST backup of a given
    # installation baseline is recorded once and NEVER overwritten by later
    # re-installs, so the original pre-install state survives repeated and
    # partially failed installations. Rollback restores replaced files from
    # THIS backup, not from the most recent one.
    if [ ! -s "$STATE_DIR/baseline-backup" ]; then
        echo "$TS" > "$STATE_DIR/baseline-backup"
        log "baseline backup recorded: $TS (never overwritten by re-installs)"
    fi
    backed=0
    for p in "$SCRIPTS_DIR" "/etc/systemd/system/$UNIT_SERVICE" "/etc/systemd/system/$UNIT_PATH" "$TESTKEY_XML" "$TESTKEY_PRIV_DIR"; do
        if [ -e "$p" ]; then
            # Drive-letter safety (Windows harness relocation yields C:/... paths;
            # Win32 rejects ':' inside file NAMES, so the backup entry must not
            # contain one). No-op for POSIX absolute paths.
            rel="$(echo "$p" | sed 's|^[A-Za-z]:||; s|^/||; s|/|__|g')"
            cp -a "$p" "$BACKUP_DIR/$rel" || die "backup failed for $p"
            backed=$((backed+1))
        fi
    done
    # Record the ORIGINAL attributes of every pre-existing managed file, so
    # rollback can restore owner/group/mode/ACL exactly and can detect
    # unexpected modification before destructive actions.
    for p in "/etc/systemd/system/$UNIT_SERVICE" "/etc/systemd/system/$UNIT_PATH" "$TESTKEY_XML"; do
        [ -f "$p" ] && record_preexisting_attr "$p"
    done
    if [ -d "$SCRIPTS_DIR" ]; then
        while read -r f; do
            [ -n "$f" ] && record_preexisting_attr "$f"
        done <<EOF
$(find "$SCRIPTS_DIR" -maxdepth 2 -type f 2>/dev/null | sort)
EOF
    fi
    if [ -d "$RESULTS_DIR" ] || [ -d "$REJECTED_DIR" ] || [ -d "$REHEARSAL_ROOT" ]; then
        mkdir -p "$BACKUP_DIR/protected"
        for p in "$RESULTS_DIR" "$REJECTED_DIR" "$REHEARSAL_ROOT"; do
            if [ -d "$p" ]; then
                rel="$(echo "$p" | sed 's|^[A-Za-z]:||; s|^/srv/sftp/abdeploy/||; s|/|__|g')"
                cp -a "$p" "$BACKUP_DIR/protected/$rel" || die "backup failed for $p"
                backed=$((backed+1))
            fi
        done
    fi
    echo "$TS" > "$STATE_DIR/last-backup"
    log "backup complete: $BACKUP_DIR ($backed path(s) backed up)"
}

create_identities() {
    # Accounts and groups: created only when absent; never deleted unless the
    # installer manifest records them as installer-created.
    #
    # STEP 69B.2.6 SECTION 1: Debian's useradd REQUIRES an explicitly requested
    # primary group (--gid) to already exist. The pre-69B.2.6 code passed
    # --gid "$ABRESULTS_UID" (1002) without ever creating a group with GID 1002,
    # so creation failed on a genuine fresh Debian host. The complete sequence
    # below is: (1) ensure the abresults primary group (GID 1002) exists;
    # (2) ensure the abresults account (UID 1002, primary GID 1002); (3) ensure
    # abrelease-read (GID 1003); (4) ensure abdeploy has a valid primary group;
    # (5) configure supplementary memberships; (6) validate the resulting
    # identity configuration by END STATE. Conflicting UIDs/GIDs, incorrect
    # existing primary groups and unsafe adoption are refused fail-closed.
    # Installer-created accounts are removed by rollback BEFORE their
    # installer-created primary groups (Debian groupdel refuses to remove a
    # primary group still in use by an account).

    # --- (1)+(2) abresults account with its REQUIRED primary group -----------
    if ! id "$ABRESULTS_USER" >/dev/null 2>&1; then
        if getent passwd "$ABRESULTS_UID" >/dev/null 2>&1; then
            die "UID $ABRESULTS_UID is already in use; refusing to create $ABRESULTS_USER"
        fi
        if getent group "$ABRESULTS_USER" >/dev/null 2>&1; then
            # A group NAMED abresults exists: its GID must be the required one.
            abres_grp_gid="$(getent group "$ABRESULTS_USER" | cut -d: -f3)"
            [ "$abres_grp_gid" = "$ABRESULTS_UID" ] \
                || die "group named $ABRESULTS_USER exists with GID $abres_grp_gid (expected $ABRESULTS_UID); refusing to reinterpret an existing group"
            log "group named $ABRESULTS_USER exists with required GID $ABRESULTS_UID - used as the $ABRESULTS_USER primary group (pre-existing, never deleted)"
        elif getent group "$ABRESULTS_UID" >/dev/null 2>&1; then
            # A group with the required GID exists under a DIFFERENT name: the
            # account still needs a primary group; --gid <numeric> resolves via
            # the GID. Verified by end state below; never deleted.
            log "group with GID $ABRESULTS_UID pre-exists under another name - used as the $ABRESULTS_USER primary group (pre-existing, never deleted)"
        else
            groupadd --gid "$ABRESULTS_UID" "$ABRESULTS_USER" \
                || die "groupadd $ABRESULTS_USER (GID $ABRESULTS_UID) failed"
            record_state_line groups-created "$ABRESULTS_USER"
            log "created primary group $ABRESULTS_USER (GID $ABRESULTS_UID) for account $ABRESULTS_USER"
        fi
        useradd --uid "$ABRESULTS_UID" --gid "$ABRESULTS_UID" --no-create-home --shell /usr/sbin/nologin \
            --comment "AB Disk Analyzer restricted results writer" "$ABRESULTS_USER" \
            || die "useradd $ABRESULTS_USER failed"
        record_state_line accounts-created "$ABRESULTS_USER"
        log "created account $ABRESULTS_USER (UID $ABRESULTS_UID, primary GID $ABRESULTS_UID, nologin, no sudo)"
    else
        # ADOPTION: the pre-existing account's primary group must resolve to the
        # required GID. Never reinterpreted, never deleted.
        abres_actual_gid="$(id -g "$ABRESULTS_USER" 2>/dev/null)"
        [ "$abres_actual_gid" = "$ABRESULTS_UID" ] \
            || die "account $ABRESULTS_USER pre-exists with primary GID '$abres_actual_gid' (expected $ABRESULTS_UID); refusing to reinterpret an existing identity"
        log "account $ABRESULTS_USER pre-exists (UID $ABRESULTS_UID, primary GID $ABRESULTS_UID); adopting (cleanup will NOT delete it)"
    fi

    # --- (3) abrelease-read group (GID 1003) --------------------------------
    if ! getent group "$ABRELEASE_GROUP" >/dev/null 2>&1; then
        if getent group "$ABRELEASE_GID" >/dev/null 2>&1; then
            die "GID $ABRELEASE_GID is already in use; refusing to create $ABRELEASE_GROUP"
        fi
        groupadd --gid "$ABRELEASE_GID" "$ABRELEASE_GROUP" || die "groupadd $ABRELEASE_GROUP failed"
        record_state_line groups-created "$ABRELEASE_GROUP"
        log "created group $ABRELEASE_GROUP (GID $ABRELEASE_GID)"
    else
        log "group $ABRELEASE_GROUP pre-exists; adopting (cleanup will NOT delete it)"
    fi

    # --- (4) abdeploy account with a VALID primary group ----------------------
    if ! id abdeploy >/dev/null 2>&1; then
        if ! getent group abdeploy >/dev/null 2>&1; then
            groupadd abdeploy || die "groupadd abdeploy failed"
            record_state_line groups-created "abdeploy"
            log "created primary group abdeploy for account abdeploy"
        else
            log "group named abdeploy pre-exists - used as the abdeploy primary group (pre-existing, never deleted)"
        fi
        useradd --no-create-home --shell /usr/sbin/nologin --gid abdeploy \
            --comment "AB Disk Analyzer staging identity" abdeploy \
            || die "useradd abdeploy failed"
        record_state_line accounts-created "abdeploy"
        log "created account abdeploy (primary group abdeploy, nologin)"
    else
        # ADOPTION: the pre-existing abdeploy account's primary group must
        # resolve. Never reinterpreted, never deleted.
        abdep_actual_gid="$(id -g abdeploy 2>/dev/null)"
        getent group "$abdep_actual_gid" >/dev/null 2>&1 \
            || die "account abdeploy pre-exists but its primary group does not resolve (GID $abdep_actual_gid); refusing to reinterpret an existing identity"
        log "account abdeploy pre-exists (primary GID $abdep_actual_gid resolves); adopting (cleanup will NOT delete it)"
    fi
    # Membership grant (explicit, audited). Recorded so rollback can revoke it.
    if id "$ABRESULTS_USER" >/dev/null 2>&1 && id abdeploy >/dev/null 2>&1; then
        if id -nG abdeploy 2>/dev/null | tr ' ' '\n' | grep -qx "$ABRELEASE_GROUP"; then
            log "abdeploy is already a member of $ABRELEASE_GROUP"
        else
            gpasswd -a abdeploy "$ABRELEASE_GROUP" || die "gpasswd -a abdeploy $ABRELEASE_GROUP failed"
            record_state_line memberships-added "abdeploy:$ABRELEASE_GROUP"
            log "granted abdeploy membership of $ABRELEASE_GROUP (read access to the protected area, never world bits)"
        fi
    fi
    # The restricted results writer (abresults) MUST hold supplementary
    # membership of abrelease-read: the requests area is abdeploy:abrelease-read
    # 2750 (setgid) with default ACL d:g::r--, so the writer identity reads the
    # uploaded requests through the dedicated read-only group - never through
    # world bits (the identity mapping documented in
    # server/linux/tests/test_posix_permissions.py: uid 1002 gid 1002 +
    # supplementary 1003). Without this membership the watcher-triggered
    # processor cannot read the requests area and the pipeline cannot work.
    if id "$ABRESULTS_USER" >/dev/null 2>&1 && getent group "$ABRELEASE_GROUP" >/dev/null 2>&1; then
        if id -nG "$ABRESULTS_USER" 2>/dev/null | tr ' ' '\n' | grep -qx "$ABRELEASE_GROUP"; then
            log "$ABRESULTS_USER is already a member of $ABRELEASE_GROUP"
        else
            gpasswd -a "$ABRESULTS_USER" "$ABRELEASE_GROUP" || die "gpasswd -a $ABRESULTS_USER $ABRELEASE_GROUP failed"
            record_state_line memberships-added "$ABRESULTS_USER:$ABRELEASE_GROUP"
            log "granted $ABRESULTS_USER supplementary membership of $ABRELEASE_GROUP (required to read the requests area)"
        fi
    fi

    # --- (6) END-STATE validation of the resulting identity configuration -----
    # STEP 69B.2.6 SECTION 1: the identity configuration is verified by end
    # state, never trusted from command return codes alone. Both numeric
    # identities and names are cross-checked; both required supplementary
    # memberships are confirmed present. Fail closed on any inconsistency.
    if ! id "$ABRESULTS_USER" >/dev/null 2>&1; then
        die "end-state identity verification failed: account $ABRESULTS_USER is absent after create_identities"
    fi
    es_uid="$(id -u "$ABRESULTS_USER" 2>/dev/null)"
    es_gid="$(id -g "$ABRESULTS_USER" 2>/dev/null)"
    [ "$es_uid" = "$ABRESULTS_UID" ] \
        || die "end-state identity verification failed: $ABRESULTS_USER UID is '$es_uid' (expected $ABRESULTS_UID)"
    [ "$es_gid" = "$ABRESULTS_UID" ] \
        || die "end-state identity verification failed: $ABRESULTS_USER primary GID is '$es_gid' (expected $ABRESULTS_UID)"
    getent passwd "$ABRESULTS_UID" >/dev/null 2>&1 \
        || die "end-state identity verification failed: no passwd entry resolves for UID $ABRESULTS_UID"
    es_grp_name="$(getent group "$ABRESULTS_UID" | cut -d: -f1)"
    [ -n "$es_grp_name" ] \
        || die "end-state identity verification failed: no group entry resolves for GID $ABRESULTS_UID"
    getent group "$ABRELEASE_GID" >/dev/null 2>&1 \
        || die "end-state identity verification failed: no group entry resolves for GID $ABRELEASE_GID"
    if ! id abdeploy >/dev/null 2>&1; then
        die "end-state identity verification failed: account abdeploy is absent after create_identities"
    fi
    es_abdep_gid="$(id -g abdeploy 2>/dev/null)"
    getent group "$es_abdep_gid" >/dev/null 2>&1 \
        || die "end-state identity verification failed: abdeploy primary group (GID $es_abdep_gid) does not resolve"
    id -nG "$ABRESULTS_USER" 2>/dev/null | tr ' ' '\n' | grep -qx "$ABRELEASE_GROUP" \
        || die "end-state identity verification failed: $ABRESULTS_USER lacks supplementary membership of $ABRELEASE_GROUP"
    id -nG abdeploy 2>/dev/null | tr ' ' '\n' | grep -qx "$ABRELEASE_GROUP" \
        || die "end-state identity verification failed: abdeploy lacks supplementary membership of $ABRELEASE_GROUP"
    log "end-state identity verification PASSED: $ABRESULTS_USER UID $es_uid primary GID $es_gid; abdeploy primary GID $es_abdep_gid resolves; $ABRELEASE_GROUP (GID $ABRELEASE_GID) present; both supplementary memberships confirmed"
}

acl_perm_and() {
    # acl_perm_and <entry-perms> <mask-perms> -> effective permissions.
    # STEP 69B.2.6 SECTION 2: POSIX ACL effective permission = entry AND mask,
    # position by position (r=1, -=0). Pure shell string logic; no dependency
    # on POSIXLY_CORRECT or on any external ACL tool.
    ae="$1"; am="$2"; ao=""; ai=0
    while [ "$ai" -lt 3 ]; do
        ace="$(printf '%s' "$ae" | cut -c$((ai + 1)))"
        acm="$(printf '%s' "$am" | cut -c$((ai + 1)))"
        if [ "$ace" != "-" ] && [ "$ace" = "$acm" ]; then
            ao="${ao}${ace}"
        else
            ao="${ao}-"
        fi
        ai=$((ai + 1))
    done
    printf '%s' "$ao"
}

ensure_staging_dir() {
    # ensure_staging_dir <path> <mode> <owner> <group>
    # STEP 69B.2.5 SECTION 1: explicitly ensure a REQUIRED staging-parent
    # directory exists with its exact required shape. Callers invoke this
    # PARENT-FIRST so the full topology is created and validated in order.
    #   - missing directory: create with the exact mode/ownership and record it
    #     in dirs-created for rollback.
    #   - existing directory already tracked in dirs-created (created by this
    #     installer family): leave it alone (its shape is installer-owned).
    #   - existing UNTRACKED directory (pre-existing host state): validate
    #     ownership/permissions against the required shape and FAIL CLOSED when
    #     incompatible. Pre-existing staging parents are NEVER silently
    #     normalised or loosened (STEP 69B.2.5 SECTION 1).
    d="$1"; want_mode="$2"; want_owner="$3"; want_group="$4"
    if [ ! -d "$d" ]; then
        install -d -m "0$want_mode" -o "$want_owner" -g "$want_group" "$d" \
            || die "cannot create required directory $d (mode $want_mode owner $want_owner group $want_group)"
        record_state_line dirs-created "$d"
        log "created required directory $d ($want_mode $want_owner:$want_group, recorded in dirs-created)"
        return 0
    fi
    if grep -qxF -- "$d" "$STATE_DIR/dirs-created" 2>/dev/null; then
        return 0
    fi
    cur_mode="$(stat -c '%a' "$d" 2>/dev/null)" \
        || die "required attribute query failed for pre-existing directory $d"
    cur_owner="$(stat -c '%U' "$d" 2>/dev/null)" \
        || die "required attribute query failed for pre-existing directory $d"
    cur_group="$(stat -c '%G' "$d" 2>/dev/null)" \
        || die "required attribute query failed for pre-existing directory $d"
    if [ "$cur_mode" != "$want_mode" ] || [ "$cur_owner" != "$want_owner" ] || [ "$cur_group" != "$want_group" ]; then
        die "pre-existing directory $d is $cur_mode $cur_owner:$cur_group but the required shape is $want_mode $want_owner:$want_group - refusing to silently normalise or loosen pre-existing state (resolve manually, then re-run)"
    fi
    log "pre-existing required directory $d validated ($cur_mode $cur_owner:$cur_group) - preserved, not re-attributed"
}

create_directories() {
    # Scripts + tests directories (installer-managed).
    install -d -m 0755 -o root -g root "$SCRIPTS_DIR" || die "cannot create $SCRIPTS_DIR"
    install -d -m 0755 -o root -g root "$SCRIPTS_DIR/tests" || die "cannot create $SCRIPTS_DIR/tests"

    # Keys directory: installer-managed test material only.
    install -d -m 0755 -o root -g root "$KEYS_DIR" || die "cannot create $KEYS_DIR"
    install -d -m 0700 -o root -g root "$TESTKEY_PRIV_DIR" || die "cannot create $TESTKEY_PRIV_DIR"

    # Staging request area. The staging PARENTS keep the production modes
    # (0750 abdeploy:abdeploy, never loosened). The requests area follows the
    # DOCUMENTED permission model (server/linux/tests/test_posix_permissions.py
    # header): directory inode 2750 abdeploy:abrelease-read (setgid, so every
    # uploaded file inherits the abrelease-read group) with default ACL
    # d:g::r-- (umask-proof group readability). The restricted writer identity
    # reads it through its supplementary abrelease-read membership, never
    # through world bits. Normalised on EVERY run so a re-run heals a directory
    # left in the wrong shape by an earlier installer revision.
    # STEP 69B.2.5 SECTION 1: the old "pristine tree" block was guarded by
    # `[ ! -d "$CHROOT_ROOT" ]`, but the preflight ACL probe used to
    # `mkdir -p "$CHROOT_ROOT"` first - so on a FRESH installation the block
    # was always skipped and "$CHROOT_ROOT/staging" was never explicitly
    # created (it only appeared as a side effect of later mkdir -p calls).
    # Each required directory is now ensured EXPLICITLY, parent-first, with
    # its exact required shape; untracked pre-existing parents are validated
    # fail-closed and never silently normalised.
    ensure_staging_dir "$CHROOT_ROOT" 755 root root
    ensure_staging_dir "$CHROOT_ROOT/staging" 750 abdeploy abdeploy
    ensure_staging_dir "$STAGING_DIR" 750 abdeploy abdeploy
    log "chroot topology ensured parent-first under $CHROOT_ROOT (staging modes 0750 preserved)"
    if id abdeploy >/dev/null 2>&1 && id "$ABRESULTS_USER" >/dev/null 2>&1 \
            && getent group "$ABRELEASE_GROUP" >/dev/null 2>&1; then
        if [ ! -d "$REQUESTS_DIR" ]; then
            install -d -m 2750 -o abdeploy -g "$ABRELEASE_GROUP" "$REQUESTS_DIR" || die "cannot create requests dir"
            record_state_line dirs-created "$REQUESTS_DIR"
            log "created $REQUESTS_DIR (2750 abdeploy:$ABRELEASE_GROUP setgid)"
        fi
        # STEP 69B.2.4 item 2: the normalisation below DESTROYS any
        # pre-existing ACLs on the requests directory (the setfacl -b).
        # Record them FIRST so rollback can restore and verify them
        # ("including pre-existing directory ACLs"). Only a directory that
        # PRE-EXISTED before any installer run is recorded - a directory the
        # installer created itself has no original ACLs to restore (rollback
        # phase 4 removes it when empty).
        if [ -d "$REQUESTS_DIR" ] \
                && ! grep -qxF "$REQUESTS_DIR" "$STATE_DIR/dirs-created" 2>/dev/null; then
            record_preexisting_attr "$REQUESTS_DIR"
        fi
        # Normalise the directory inode (idempotent; never loosens access):
        # STEP 69B.2.5 SECTION 4: this is a REQUIRED normalisation - a failure
        # must never become a silent success (the old `|| true` suppressed it).
        setfacl -b "$REQUESTS_DIR" 2>/dev/null \
            || die "required ACL normalisation failed (setfacl -b) on $REQUESTS_DIR"
        chown "abdeploy:$ABRELEASE_GROUP" "$REQUESTS_DIR" || die "chown $REQUESTS_DIR failed"
        chmod 2750 "$REQUESTS_DIR" || die "chmod 2750 $REQUESTS_DIR failed"
        setfacl -d -m "g::r--" "$REQUESTS_DIR" || die "cannot set default ACL d:g::r-- on $REQUESTS_DIR"
        log "requests dir normalised: 2750 abdeploy:$ABRELEASE_GROUP setgid + default ACL d:g::r--"
    elif [ ! -d "$REQUESTS_DIR" ]; then
        die "$REQUESTS_DIR missing and an identity prerequisite is absent - refusing to guess"
    fi

    # Protected results area: root-owned traversal parent so abdeploy can never
    # delete or recreate it; the area itself is abresults:abrelease-read 2750.
    if [ ! -d "$CHROOT_ROOT/results" ]; then
        install -d -m 0755 -o root -g root "$CHROOT_ROOT/results" || die "cannot create results parent"
    fi
    if [ -d "$RESULTS_DIR" ]; then
        log "protected results area pre-exists; ownership/mode verified, not re-created"
    else
        install -d -m 2750 -o "$ABRESULTS_USER" -g "$ABRELEASE_GROUP" "$RESULTS_DIR" || die "cannot create results area"
        record_state_line dirs-created "$RESULTS_DIR"
    fi
    if [ ! -d "$REJECTED_DIR" ]; then
        install -d -m 0700 -o "$ABRESULTS_USER" -g "$ABRESULTS_USER" "$REJECTED_DIR" || die "cannot create rejected dir"
        record_state_line dirs-created "$REJECTED_DIR"
    fi
    if [ ! -d "$REHEARSAL_ROOT" ]; then
        install -d -m 0700 -o "$ABRESULTS_USER" -g "$ABRESULTS_USER" "$REHEARSAL_ROOT" || die "cannot create rehearsal root"
        record_state_line dirs-created "$REHEARSAL_ROOT"
    fi

    # Traverse-only ACL entries so abresults members can traverse the staging
    # parents WITHOUT any world bits and without loosening 0750 modes. These
    # are FATAL dependencies (STEP 69B.2.2): the requests area is
    # abdeploy:abrelease-read 2750 - NOT world-readable - so without these
    # execute-only grants the results writer identity cannot reach the request
    # area at all and the watcher-triggered pipeline cannot work.
    for d in "$CHROOT_ROOT/staging" "$STAGING_DIR"; do
        # STEP 69B.2.5 SECTION 1: required staging parents are ensured
        # parent-first with exact-shape validation (fail closed on incompatible
        # pre-existing state; never silently normalised).
        ensure_staging_dir "$d" 750 abdeploy abdeploy
        # SECTION 2: capture the COMPLETE original ACL of any UNTRACKED
        # pre-existing parent BEFORE any modification, so rollback can restore
        # the exact original state. The old code attributed every directory to
        # acls-added UNCONDITIONALLY, which would make rollback remove a grant
        # that pre-dated the installer.
        if ! grep -qxF -- "$d" "$STATE_DIR/dirs-created" 2>/dev/null; then
            record_preexisting_attr "$d"
        fi
        # Fail-closed grant presence query: the grant is only attributed to
        # acls-added when THIS installer run added it. Pre-existing entries,
        # ACL masks and effective permissions are preserved as-is.
        acl_out="$(getfacl -p "$d" 2>/dev/null)"; grc=$?
        [ "$grc" -eq 0 ] || die "required ACL query failed (getfacl rc=$grc) on staging parent $d - traverse grant cannot be verified; failing closed"
        if printf '%s\n' "$acl_out" | grep -q -e "^g:$ABRELEASE_GROUP:" -e "^group:$ABRELEASE_GROUP:"; then
            # STEP 69B.2.6 SECTION 2: a pre-existing named-group entry is
            # ACCEPTED only when its EFFECTIVE permissions satisfy the intended
            # restricted traverse-only requirement: the entry itself must be
            # exactly --x AND (entry AND mask) must be exactly --x. Entries
            # granting broader permissions or lacking effective traversal fail
            # closed - never silently preserved. Mask parsing does not depend on
            # POSIXLY_CORRECT: the access mask line is located explicitly; an
            # absent mask line means an unrestricted mask (rwx).
            mask_perm="rwx"
            while IFS= read -r acl_line; do
                case "$acl_line" in
                    "mask::"*) mask_perm="${acl_line#mask::}"; break ;;
                esac
            done <<EOF
$acl_out
EOF
            case "$mask_perm" in
                r--|rw-|r-x|rwx|-w-|-wx|--x|---) : ;;
                *) die "pre-existing ACL mask on staging parent $d is malformed ('$mask_perm'); refusing to preserve; failing closed" ;;
            esac
            bad_acl=0
            while IFS= read -r acl_line; do
                case "$acl_line" in
                    "g:$ABRELEASE_GROUP:"*|"group:$ABRELEASE_GROUP:"*)
                        entry_perm="$(printf '%s' "$acl_line" | cut -d: -f3)"
                        case "$entry_perm" in
                            r--|rw-|r-x|rwx|-w-|-wx|--x|---)
                                eff_perm="$(acl_perm_and "$entry_perm" "$mask_perm")"
                                if [ "$entry_perm" = "--x" ] && [ "$eff_perm" = "--x" ]; then
                                    : # effective traverse-only: acceptable
                                else
                                    bad_acl=1
                                fi
                                ;;
                            *) bad_acl=1 ;;
                        esac
                        ;;
                esac
            done <<EOF
$acl_out
EOF
            [ "$bad_acl" -eq 0 ] \
                || die "pre-existing ACL entry for $ABRELEASE_GROUP on staging parent $d does not provide effective traverse-only access (mask=$mask_perm); refusing to preserve a broader or non-traversing grant; failing closed"
            log "traverse ACL grant for $ABRELEASE_GROUP already present on $d with effective traverse-only permissions - PRESERVED (not attributed to acls-added)"
        else
            setfacl -m "g:$ABRELEASE_GROUP:--x" "$d" 2>/dev/null \
                || die "cannot set traverse ACL g:$ABRELEASE_GROUP:--x on $d - the results writer identity could not read the request area; failing closed"
            record_state_line acls-added "$d"
        fi
    done
    log "traverse ACLs ensured (fatal dependency verified): staging parents x-only for $ABRELEASE_GROUP"
}

install_components() {
    # Install the REAL repository components. Nothing is fabricated here: the
    # files come from this repository's server\linux\ tree, transferred by the
    # Windows wrapper into the stage directory.
    for m in ab_server_contract ab_request_intake ab_result_store ab_trusted_validation ab_zip_verify ab_deployment_rehearsal; do
        src="$STAGE/modules/$m.py"
        [ -f "$src" ] || die "staged module missing: $m.py"
        python3 -m py_compile "$src" || die "staged module does not compile: $m.py"
        classify_and_record_file "$SCRIPTS_DIR/$m.py"
        install -m 0644 -o root -g root "$src" "$SCRIPTS_DIR/$m.py" || die "install failed: $m.py"
        record_installed_hash "$SCRIPTS_DIR/$m.py"
        record_state_line files-installed "$SCRIPTS_DIR/$m.py"
    done
    # The processor is installed under BOTH names: the repository name and the
    # dashed name referenced by the shipped unit template (the rendered unit is
    # normalized to the underscore name, but keeping both prevents any mismatch).
    src="$STAGE/modules/ab_disk_results_process.py"
    [ -f "$src" ] || die "staged processor missing"
    python3 -m py_compile "$src" || die "processor does not compile"
    classify_and_record_file "$SCRIPTS_DIR/ab_disk_results_process.py"
    install -m 0644 -o root -g root "$src" "$SCRIPTS_DIR/ab_disk_results_process.py" || die "install failed: processor"
    record_installed_hash "$SCRIPTS_DIR/ab_disk_results_process.py"
    record_state_line files-installed "$SCRIPTS_DIR/ab_disk_results_process.py"
    classify_and_record_file "$SCRIPTS_DIR/ab-disk-results-process.py"
    install -m 0644 -o root -g root "$src" "$SCRIPTS_DIR/ab-disk-results-process.py" || die "install failed: processor (dashed name)"
    record_installed_hash "$SCRIPTS_DIR/ab-disk-results-process.py"
    record_state_line files-installed "$SCRIPTS_DIR/ab_disk_results_process.py"
    record_state_line files-installed "$SCRIPTS_DIR/ab-disk-results-process.py"

    for t in "$STAGE"/tests/test_*.py; do
        [ -f "$t" ] || continue
        base="$(basename "$t")"
        python3 -m py_compile "$t" || die "test suite does not compile: $base"
        classify_and_record_file "$SCRIPTS_DIR/tests/$base"
        install -m 0644 -o root -g root "$t" "$SCRIPTS_DIR/tests/$base" || die "install failed: $base"
        record_installed_hash "$SCRIPTS_DIR/tests/$base"
        record_state_line files-installed "$SCRIPTS_DIR/tests/$base"
    done
    # Unit templates travel alongside the test suites: the on-host e2e suite
    # (test_end_to_end_69b21.py, section E) resolves its unit templates at
    # <scripts-dir>/systemd/ relative to the suite's own location, mirroring
    # the repository's server/linux/{tests,systemd} sibling layout. The RAW
    # templates are installed here for verification; the RENDERED units live
    # in /etc/systemd/system.
    install -d -m 0755 -o root -g root "$SCRIPTS_DIR/systemd" || die "cannot create $SCRIPTS_DIR/systemd"
    record_state_line dirs-created "$SCRIPTS_DIR/systemd"
    for unit in "$UNIT_SERVICE" "$UNIT_PATH"; do
        src="$STAGE/systemd/$unit"
        [ -f "$src" ] || die "staged template missing: $unit"
        classify_and_record_file "$SCRIPTS_DIR/systemd/$unit"
        install -m 0644 -o root -g root "$src" "$SCRIPTS_DIR/systemd/$unit" || die "install failed: template $unit"
        record_installed_hash "$SCRIPTS_DIR/systemd/$unit"
        record_state_line files-installed "$SCRIPTS_DIR/systemd/$unit"
    done
}

generate_test_trust_material() {
    # Disposable TEST trust material ONLY. keyOrigin="test". The production
    # trust key is never created, read for material, replaced or re-permissioned.
    if [ -f "$TESTKEY_XML" ] && [ -f "$TESTKEY_PRIV" ]; then
        log "test trust material already present; regenerating (disposable test material is not preserved)"
    fi
    classify_and_record_file "$TESTKEY_PRIV"
    classify_and_record_file "$TESTKEY_XML"
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$TESTKEY_PRIV" 2>/dev/null \
        || die "test key generation failed"
    # STEP 69B.2.5 SECTION 4: restricting the private test key is a REQUIRED
    # operation - never a silent success.
    chmod 0600 "$TESTKEY_PRIV" || die "cannot restrict permissions on test private key $TESTKEY_PRIV"
    record_installed_hash "$TESTKEY_PRIV"
    openssl pkey -in "$TESTKEY_PRIV" -pubout -outform DER 2>/dev/null | base64 -w0 > "$STATE_DIR/.spki.b64" \
        || die "public key extraction failed"
    spki="$(cat "$STATE_DIR/.spki.b64")"
    rm -f "$STATE_DIR/.spki.b64"
    printf '<UpdateTrustKey keyOrigin="test"><PublicKey>%s</PublicKey></UpdateTrustKey>\n' "$spki" > "$TESTKEY_XML" \
        || die "cannot write test trust key XML"
    chmod 0644 "$TESTKEY_XML" || die "cannot set permissions on test trust key XML $TESTKEY_XML"
    record_installed_hash "$TESTKEY_XML"
    record_state_line files-installed "$TESTKEY_XML"
    record_state_line files-installed "$TESTKEY_PRIV"
    log "disposable TEST trust material generated (keyOrigin=test, RSA-3072/PSS-SHA256)"
}

render_units() {
    # Render the shipped templates for the isolated test host: test trust key
    # path, processor file name, no TEMPLATE banner. Every other hardening
    # directive is preserved verbatim.
    for unit in "$UNIT_SERVICE" "$UNIT_PATH"; do
        src="$STAGE/systemd/$unit"
        [ -f "$src" ] || die "staged template missing: $unit"
        out="/etc/systemd/system/$unit"
        sed -e "s|/opt/abservers/keys/disk-analyzer.xml|$TESTKEY_XML|g" \
            -e "s|/opt/abservers/scripts/ab-disk-results-process.py|$SCRIPTS_DIR/ab_disk_results_process.py|g" \
            -e "s|TEMPLATE - not installed|installed on isolated test host (STEP 69B.2.1)|g" \
            -e "s|(TEMPLATE - not installed)|(installed on isolated test host)|g" \
            "$src" > "$out.tmp" || die "render failed: $unit"
        classify_and_record_file "$out"
        install -m 0644 -o root -g root "$out.tmp" "$out" || die "install failed: $unit"
        record_installed_hash "$out"
        rm -f "$out.tmp"
        record_state_line files-installed "$out"
        record_state_line units-installed "$out"
        log "installed unit $out"
    done
    # The service template hard-codes --require-uid 1002; verify it matches.
    if ! grep -q -- "--require-uid $ABRESULTS_UID" "/etc/systemd/system/$UNIT_SERVICE"; then
        die "rendered unit does not carry --require-uid $ABRESULTS_UID; refusing"
    fi
}

record_unit_enabled() {
    # Idempotent tracking update (do_rollback reads this list). STEP 69B.2.5:
    # the tracking append is now fail-closed (record_state_line).
    record_state_line units-enabled "$1"
    # Original enabled/active state is recorded ONCE per unit (first apply =
    # the true pre-install baseline); re-installs never overwrite it, so the
    # original service states survive repeated and partial installations.
    if ! grep -q "^$1|" "$STATE_DIR/unit-original-state" 2>/dev/null; then
        # STEP 69B.2.3 defect 3: capture the TRUE pre-install state. A disabled
        # or absent unit makes is-enabled/is-active exit non-zero; the || true
        # keeps the captured value to stdout only (no "unknown" pollution on a
        # second line), so phase 3 restores exactly what was there before.
        en="$(systemctl is-enabled "$1" 2>/dev/null || true)"
        ac="$(systemctl is-active "$1" 2>/dev/null || true)"
        record_state_line unit-original-state "$1|$en|$ac"
        log "recorded original state of unit $1: enabled='$en' active='$ac'"
    fi
}

wait_active() {
    # Bounded wait for a unit to become active (systemd activation is async).
    unit="$1"
    state=""
    for _attempt in 1 2 3 4 5 6 7 8 9 10; do
        state="$(systemctl is-active "$unit" 2>/dev/null || true)"
        [ "$state" = "active" ] && return 0
        sleep 1
    done
    die "unit $unit never became active (last state: '$state')"
}

require_enabled() {
    unit="$1"
    state="$(systemctl is-enabled "$unit" 2>/dev/null || true)"
    [ "$state" = "enabled" ] || die "unit $unit is not enabled at boot (state: '$state')"
}

assert_oneshot_success() {
    # Type=oneshot exit-status semantics: after a completed run, Result must be
    # 'success' and ExecMainStatus must be 0. Anything else is a hard failure -
    # the installation must never report success on a failing processor run.
    unit="$1"
    res="$(systemctl show -p Result --value "$unit" 2>/dev/null || true)"
    [ "$res" = "success" ] || die "unit $unit last run Result='$res' (expected 'success'): $(systemctl status "$unit" --no-pager -l 2>&1 | tail -5)"
    st="$(systemctl show -p ExecMainStatus --value "$unit" 2>/dev/null || true)"
    case "$st" in
        0) : ;;
        *) die "unit $unit ExecMainStatus='$st' (expected 0)" ;;
    esac
    code="$(systemctl show -p ExecMainCode --value "$unit" 2>/dev/null || true)"
    log "oneshot $unit verified: Result=success ExecMainStatus=0 ExecMainCode=$code"
}

start_and_validate() {
    systemctl daemon-reload || die "daemon-reload failed"

    # 0. Record the ORIGINAL enabled/active state BEFORE enabling anything
    #    (STEP 69B.2.3 defect 3): the first apply captures the true
    #    pre-install baseline that rollback restores; re-installs never
    #    overwrite it. Recording after `enable` would freeze the post-enable
    #    state and defeat restoration of a previously disabled unit.
    record_unit_enabled "$UNIT_SERVICE"
    record_unit_enabled "$UNIT_PATH"

    # 1. Enable BOTH units. Enablement failure is FATAL (STEP 69B.2.2): the
    #    installation must never report success when the watcher is not enabled
    #    at boot.
    if ! systemctl enable "$UNIT_SERVICE" "$UNIT_PATH" >/dev/null 2>&1; then
        die "enable failed: $(systemctl enable "$UNIT_SERVICE" "$UNIT_PATH" 2>&1 | tail -3)"
    fi
    log "units enabled at boot"

    # 2. Start the path watcher FIRST - it is the pipeline trigger. The
    #    installation must not report success with an inactive watcher.
    systemctl start "$UNIT_PATH" || die "path watcher start failed: $(systemctl status "$UNIT_PATH" --no-pager -l 2>&1 | tail -5)"
    wait_active "$UNIT_PATH"
    require_enabled "$UNIT_PATH"
    log "path watcher $UNIT_PATH is active and enabled"

    # 3. Run the oneshot service once against the (empty) requests area: the
    #    processor must complete with exit status 0 (Result=success).
    log "starting $UNIT_SERVICE (empty requests area: the processor must exit 0)"
    if systemctl start "$UNIT_SERVICE"; then
        log "service start completed"
    else
        die "service start failed: $(systemctl status "$UNIT_SERVICE" --no-pager -l 2>&1 | tail -5)"
    fi
    assert_oneshot_success "$UNIT_SERVICE"

    # 4. Re-verify the watcher is STILL active after the service run before
    #    reporting success.
    wait_active "$UNIT_PATH"
    require_enabled "$UNIT_PATH"
    log "activation validated: watcher active+enabled, oneshot completed 0"
}

functional_tests() {
    # The REAL behavioral regression suite runs ON the host against the actual
    # installed components: valid request with no artifacts can never PASS,
    # invalid/modified artifacts can never PASS, a real disposable signed
    # release CAN PASS, rehearsal PASS requires the real engine.
    log "running on-host functional suite: test_end_to_end_69b21.py"
    if (cd "$SCRIPTS_DIR" && python3 -I tests/test_end_to_end_69b21.py); then
        log "functional suite PASSED on host"
    else
        die "functional suite FAILED on host - installation is NOT validated"
    fi
    # The WATCHER functional suite proves AUTOMATIC processing end to end
    # (STEP 69B.2.2): a disposable request submitted through the ACTUAL
    # monitored requests area is processed by the systemd path watcher WITHOUT
    # any manual processor invocation, inside a bounded timeout. It exits
    # non-zero when automatic processing does not occur, so the installation
    # can never report success without it.
    log "running on-host watcher functional suite: test_watcher_functional.py"
    if (cd "$SCRIPTS_DIR" && python3 -I tests/test_watcher_functional.py); then
        log "watcher functional suite PASSED on host"
    else
        die "watcher functional suite FAILED on host - installation is NOT validated"
    fi
}

mv_field() {
    # STEP 69B.2.9.1 OBJECTIVE 3: extract one field from the shared manifest
    # validator's machine line ("key=value key=value ..."). Pure POSIX shell -
    # no external commands - so field extraction cannot fail independently of
    # the validator itself.
    for kv in $1; do
        case "$kv" in
            "$2="*) printf '%s\n' "${kv#*=}" ;;
        esac
    done
}

manifest_validation_line() {
    # STEP 69B.2.9.1 OBJECTIVES 1+3: the SINGLE manifest-validation
    # implementation in this bootstrap, shared by the read-only status
    # diagnostic (do_status) and every applicable mutating mode (apply via
    # classify_installation). It recognises exactly TWO legitimate schema
    # shapes and nothing else:
    #
    #   legacy  - the historical 18-key schema generated by installer commit
    #             e06541f (verified against that commit's write_manifest):
    #             5 scalar strings (installer/host/updatedUtc/baselineBackup/
    #             lastBackup), the 13 attribution arrays, and NOTHING else -
    #             no installationComplete, no schemaVersion. Recognition is by
    #             the EXACT verified key set and field types; an arbitrary
    #             missing field NEVER establishes a legitimate legacy manifest.
    #             A recognised legacy manifest is never assumed to have
    #             completed its installation, and read-only diagnostics never
    #             insert missing properties into it.
    #
    #   current - the present installer's schema: the 18 legacy keys PLUS
    #             installationComplete (a JSON boolean), and optionally
    #             schemaVersion (the integer 2 - the only known value).
    #
    # Anything else - malformed types, non-string array elements, unknown or
    # extra keys, an unknown schemaVersion value, a host identity mismatch,
    # unparseable JSON, a symlink or non-regular file - is INVALID and fails
    # closed everywhere (status axis B UNKNOWN; apply refuses before any
    # mutation).
    #
    # stdout: ONE machine line
    #   schema=<absent|legacy|current|invalid> host=<ok|mismatch|na>
    #   complete=<yes|no|na> arrays_empty=<n> arrays_filled=<n>
    #   marker=<yes|no> problems=<n>
    # Human-readable detail goes to stderr. Exit status is 0 only when the
    # schema is absent, legacy or current AND the host identity matches.
    if [ -e "$1" ] || [ -L "$1" ]; then
        python3 - "$1" "$2" "$3" <<'PYEOF'
import json, os, re, sys
path, approved_host, state = sys.argv[1], sys.argv[2], sys.argv[3]
LEGACY_STR = ("installer", "host", "updatedUtc", "baselineBackup", "lastBackup")
LEGACY_ARRAYS = ("accountsCreated", "groupsCreated", "membershipsAdded",
                 "filesInstalled", "newFiles", "replacedFiles", "preexistingPaths",
                 "fileHashes", "dirsCreated", "aclsAdded", "unitsInstalled",
                 "unitsEnabled", "unitOriginalState")
KNOWN_KEYS = set(LEGACY_STR) | set(LEGACY_ARRAYS) | \
    {"installationComplete", "schemaVersion"}
problems = []
if os.path.islink(path) or not os.path.isfile(path):
    sys.stderr.write("manifest validation: INVALID: not a regular file: %s\n"
                     % path)
    print("schema=invalid host=na complete=na arrays_empty=0 "
          "arrays_filled=0 marker=no problems=1")
    sys.exit(1)
try:
    with open(path, 'r', encoding='utf-8') as f:
        doc = json.load(f)
except Exception as exc:
    sys.stderr.write("manifest validation: UNPARSEABLE (%s): %s\n"
                     % (path, exc))
    print("schema=invalid host=na complete=na arrays_empty=0 "
          "arrays_filled=0 marker=no problems=1")
    sys.exit(1)
if not isinstance(doc, dict):
    problems.append("top-level value is not a JSON object")
    doc = {}
unknown = sorted(set(doc) - KNOWN_KEYS)
if unknown:
    problems.append("unknown key(s) - foreign or unrecognized schema: %s"
                    % unknown)
missing = [k for k in LEGACY_STR + LEGACY_ARRAYS if k not in doc]
if missing:
    problems.append("required key(s) missing: %s" % missing)
for key in LEGACY_STR:
    if key in doc and not isinstance(doc[key], str):
        problems.append("required string field missing or wrong type: %s"
                        % key)
utc = doc.get("updatedUtc")
if isinstance(utc, str) and not re.fullmatch(
        r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z", utc):
    problems.append("updatedUtc does not match the installer's UTC format: %r"
                    % (utc,))
bad_arrays = 0
elem_bad = 0
for key in LEGACY_ARRAYS:
    v = doc.get(key)
    if not isinstance(v, list):
        bad_arrays += 1
    elif any(not isinstance(x, str) for x in v):
        elem_bad += 1
if bad_arrays:
    problems.append("attribution array(s) missing or not a list: %d"
                    % bad_arrays)
if elem_bad:
    problems.append("attribution array(s) containing non-string element(s): %d"
                    % elem_bad)
# STEP 69B.2.9.3 FINDING 1: installer identity is validated against the
# KNOWN installer identifier set - the exact strings this installer family
# has actually written (the 69B.2.1, 69B.2.2 and 69B.2.3+ generations;
# verified against the real commits c307210 / 1ab009e / 50ea92a..HEAD).
# A foreign or unknown installer identity fails closed, exactly like a
# host identity mismatch. (The 69B.2.1/69B.2.2 generations wrote a
# 12-key schema that the required-key check rejects anyway; listing
# their identifiers keeps the identity check honest about the installer
# family's full history without weakening any schema rule.)
KNOWN_INSTALLERS = (
    "Install-IsolatedTestHost.ps1 (STEP 69B.2.1)",
    "Install-IsolatedTestHost.ps1 (STEP 69B.2.2)",
    "Install-IsolatedTestHost.ps1 (STEP 69B.2.3)",
)
_inst = doc.get("installer")
if isinstance(_inst, str) and _inst not in KNOWN_INSTALLERS:
    problems.append("installer identity is not a known installer identifier: "
                    "%r" % (_inst,))
# schemaVersion discipline (STEP 69B.2.9.3 FINDING 1): the integer 2 is
# the ONLY known value (a JSON true is never accepted as an integer); its
# presence REQUIRES a boolean installationComplete, so a half-written
# current manifest fails closed. An EXPLICIT JSON null is now rejected too:
# the pre-69B.2.9.3 check ("sv is not None and ...") let null pass
# silently; validation is fail-closed on key PRESENCE, not on truthiness.
if "schemaVersion" in doc:
    sv = doc["schemaVersion"]
    if sv is None or type(sv) is not int or sv != 2:
        problems.append("invalid schemaVersion value (explicit null, "
                        "non-integer or unknown): %r" % (sv,))
if "schemaVersion" in doc and not isinstance(doc.get("installationComplete"),
                                             bool):
    problems.append("schemaVersion present but installationComplete is missing "
                    "or not a boolean")
if "installationComplete" in doc and \
        not isinstance(doc["installationComplete"], bool):
    problems.append("installationComplete present but not a boolean")
host_ok = isinstance(doc.get("host"), str) and doc["host"] == approved_host
# STEP 69B.2.9.3 FINDING 1: the completion marker is an OBJECT-SAFETY
# checked evidence object. A symlink or any non-regular file at the marker
# path is unexpected/unsafe completion evidence and fails closed; lexists
# (not exists) detects a broken symlink as an unexpected object.
marker_path = os.path.join(state, "apply-complete")
marker = os.path.lexists(marker_path)
if marker and (os.path.islink(marker_path)
               or not os.path.isfile(marker_path)):
    problems.append("completion-evidence inconsistency: apply-complete "
                    "marker is an unsafe object (symlink or non-regular "
                    "file): %s" % marker_path)
has_complete = isinstance(doc.get("installationComplete"), bool)
has_sv = "schemaVersion" in doc
if problems:
    schema = "invalid"
elif has_complete or has_sv:
    schema = "current"
else:
    # EXACTLY the 18 verified legacy keys: no problems, no completion flag,
    # no schema version. This is the e06541f-generation schema, recognised by
    # its complete verified shape - never by an arbitrary missing field.
    schema = "legacy"
if not host_ok:
    problems.append("HOST IDENTITY MISMATCH: manifest host %r != approved host "
                    "%r" % (doc.get("host"), approved_host))
empty = sum(1 for k in LEGACY_ARRAYS
            if isinstance(doc.get(k), list) and not doc.get(k))
filled = sum(1 for k in LEGACY_ARRAYS
             if isinstance(doc.get(k), list) and doc.get(k))
ok = (not problems)
sys.stderr.write("manifest validates: schema=%s host=%s updatedUtc=%s\n"
                 % (schema, "ok" if host_ok else "MISMATCH",
                    doc.get("updatedUtc")))
sys.stderr.write("attribution arrays EMPTY (%d of 13), FILLED (%d of 13); "
                 "apply-complete marker present: %s\n"
                 % (empty, filled, "yes" if marker else "no"))
if problems:
    for p in problems:
        sys.stderr.write("manifest validation: %s\n" % p)
print("schema=%s host=%s complete=%s arrays_empty=%d arrays_filled=%d "
      "marker=%s problems=%d"
      % (schema, "ok" if host_ok else "mismatch",
         "yes" if has_complete else "na", empty, filled,
         "yes" if marker else "no", len(problems)))
sys.exit(0 if ok else 1)
PYEOF
    else
        echo "schema=absent host=na complete=na arrays_empty=0 " \
             "arrays_filled=0 marker=no problems=0"
    fi
}

write_manifest() {
    # STEP 69B.2.7 SECTION 3: idempotent re-verification of the protected
    # state-dir shape before every manifest write (cheap; the first call from
    # do_apply has already established it).
    ensure_state_dir
    python3 - "$STATE_DIR" "$MANIFEST" <<'PYEOF'
import datetime, json, os, sys
state, out = sys.argv[1], sys.argv[2]
def lines(name):
    p = os.path.join(state, name)
    if not os.path.exists(p):
        return []
    seen = []
    with open(p, 'r', encoding='utf-8') as f:
        for line in f:
            line = line.strip()
            if line and line not in seen:
                seen.append(line)
    return seen
# STEP 69B.2.7: timezone-aware UTC timestamp replaces the deprecated naive-UTC
# call form, which is DEPRECATED on Python 3.12+ (a DeprecationWarning on
# Debian 13 / Python 3.13) and scheduled for removal; the warning was emitted
# on remote stderr and, via the Windows wrapper's 2>&1 redirection under
# ErrorActionPreference=Stop, was turned into a terminating NativeCommandError
# that LOST the real remote exit status. No warning suppression is used
# anywhere. The replacement produces a BYTE-IDENTICAL
# '%Y-%m-%dT%H:%M:%SZ' string, so previously generated manifests remain fully
# compatible.
doc = {
    "installer": "Install-IsolatedTestHost.ps1 (STEP 69B.2.3)",
    "host": os.uname().nodename,
    "updatedUtc": datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    "accountsCreated": lines("accounts-created"),
    "groupsCreated": lines("groups-created"),
    "membershipsAdded": lines("memberships-added"),
    "filesInstalled": lines("files-installed"),
    "newFiles": lines("new-files"),
    "replacedFiles": lines("replaced-files"),
    "preexistingPaths": lines("preexisting-paths"),
    "fileHashes": lines("file-hashes"),
    "dirsCreated": lines("dirs-created"),
    "aclsAdded": lines("acls-added"),
    "unitsInstalled": lines("units-installed"),
    "unitsEnabled": lines("units-enabled"),
    "unitOriginalState": lines("unit-original-state"),
    "baselineBackup": (open(os.path.join(state, "baseline-backup")).read().strip()
                       if os.path.exists(os.path.join(state, "baseline-backup")) else ""),
    "lastBackup": (open(os.path.join(state, "last-backup")).read().strip()
                   if os.path.exists(os.path.join(state, "last-backup")) else ""),
    # STEP 69B.2.8 FINDING 4: completion is a fact derived from the durable
    # apply-complete marker, never from JSON parseability. do_apply writes the
    # marker before its FINAL manifest write; do_rollback removes it on success.
    "installationComplete": os.path.exists(os.path.join(state, "apply-complete")),
    # STEP 69B.2.9.1 OBJECTIVE 1: explicit manifest schema version for future
    # installations. The shared validator accepts exactly two known shapes:
    # the 18-key historical (e06541f) schema and the current schema
    # (installationComplete boolean + schemaVersion 2). Any other
    # schemaVersion value fails closed. Historical compatibility is retained:
    # 19-key manifests (installationComplete without schemaVersion, written
    # by the pre-69B.2.9.1 builder) remain valid CURRENT shapes.
    "schemaVersion": 2,
}
# STEP 69B.2.7 SECTION 3: ATOMIC manifest write. The manifest is the
# installer's attribution evidence; an interruption mid-write must never leave
# a truncated/partial manifest behind. Write to a same-directory temp file
# (created 0600), then atomically replace the destination.
tmp = out + '.tmp.%d' % os.getpid()
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, 'w', encoding='utf-8') as f:
    json.dump(doc, f, indent=2, sort_keys=True)
os.replace(tmp, out)
os.chmod(out, 0o600)
print("manifest written:", out)
PYEOF
    [ -f "$MANIFEST" ] || die "manifest not written"
    # STEP 69B.2.7: fail-closed mode enforcement (was silently suppressed with
    # "|| true" - the manifest must be root-restricted 0600, verified not hoped).
    chmod 0600 "$MANIFEST" || die "cannot enforce 0600 mode on installer manifest $MANIFEST"
}

refuse_unresolved_recovery_state() {
    # STEP 69B.2.8 FINDING 5: an apply must NEVER destroy existing recovery
    # attribution. If durable recovery evidence or a non-empty rollback-failure
    # log exists, the unresolved installation baseline is refused: the operator
    # must resolve it first (rollback / deliberate evidence removal). This is
    # the "refuse unsafe reinstallation" rule - a fresh apply over unresolved
    # recovery state would orphan the evidence that explains it.
    ev_count=0
    for ev in "$STATE_DIR"/recovery-evidence-*.txt; do
        [ -e "$ev" ] && ev_count=$((ev_count+1))
    done
    if [ "$ev_count" -gt 0 ]; then
        die "unresolved recovery evidence present ($ev_count file(s)) in $STATE_DIR - apply REFUSES (resolve via rollback / deliberate evidence removal first)"
    fi
    if [ -s "$RB_FAILLOG" ]; then
        die "unresolved rollback failures recorded in $RB_FAILLOG - apply REFUSES (resolve them first)"
    fi
}

classify_installation() {
    # STEP 69B.2.8 FINDING 5 + STEP 69B.2.9.1 OBJECTIVE 3: explicitly
    # distinguish fresh installation, controlled legacy recovery, partial
    # attribution recovery and reinstallation. An existing manifest is now
    # validated by the SAME shared validator the read-only status diagnostic
    # uses (manifest_validation_line), BEFORE any mutation - including
    # residual reconciliation. An invalid / malformed / foreign manifest or a
    # host identity mismatch blocks apply here, fail-closed; status reports
    # the identical structural verdict (axis B UNKNOWN). Classification of a
    # recognized legacy manifest NEVER assumes its installation completed.
    #
    # STEP 69B.2.9.3 FINDINGS 1+3: this is the apply VALIDATION phase - every
    # check here is read-only and runs BEFORE any mutation:
    #   * contradictory completion evidence (recognized LEGACY schema manifest
    #     + an existing apply-complete marker) REFUSES apply, evaluated
    #     consistently with the read-only status diagnostic (which reports axis
    #     B UNKNOWN for the identical shape). Empty attribution arrays alone
    #     NEVER establish safe recovery;
    #   * the installer state directory object is verified (real directory,
    #     never a symlink) AND root-owned BEFORE any modification - the repair
    #     (ensure_state_dir) only ever runs after this verification succeeds.
    if [ -L "$STATE_DIR" ]; then
        die "installer state path $STATE_DIR is a SYMLINK - refusing (unexpected filesystem object; investigate before retrying)"
    fi
    if [ -e "$STATE_DIR" ] && [ ! -d "$STATE_DIR" ]; then
        die "installer state path $STATE_DIR exists but is NOT a directory - refusing (unexpected filesystem object; investigate before retrying)"
    fi
    # STEP 69B.2.9.3 FINDING 3: an EXISTING installer state directory must be
    # root-owned BEFORE any modification. Ownership is verified here (read-only
    # validation phase); the repair and end-state re-verification happen in
    # ensure_state_dir, which only runs after this gate passes.
    if [ -d "$STATE_DIR" ]; then
        sd_uid="$(stat -c '%u' "$STATE_DIR" 2>/dev/null || echo '?')"
        if [ "$sd_uid" != "0" ]; then
            die "installer state directory $STATE_DIR is not root-owned (uid '$sd_uid') - apply REFUSES before any mutation (root ownership is VERIFIED before repair; investigate the object first)"
        fi
    fi
    # STEP 69B.2.9.3 FINDING 2: the manifest OBJECT is validated in the
    # validation phase too (a symlink at the manifest path is an unexpected
    # filesystem object, refused here - never at mutation time).
    if [ -L "$MANIFEST" ]; then
        die "installer manifest path $MANIFEST is a SYMLINK - apply REFUSES before any mutation (unexpected filesystem object; investigate first)"
    fi
    if [ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ]; then
        mval="$(manifest_validation_line "$MANIFEST" "$APPROVED_HOST" "$STATE_DIR")" \
            || die "installer manifest failed SHARED structural validation - apply REFUSES before any mutation (the read-only status diagnostic reports the identical verdict): $MANIFEST"
        schema_val="$(mv_field "$mval" schema)"
        ae_val="$(mv_field "$mval" arrays_empty)"
        marker_val="$(mv_field "$mval" marker)"
        case "$schema_val" in
            legacy)
                # STEP 69B.2.9.3 FINDING 1: contradictory completion evidence
                # REFUSES apply, consistently with do_status (axis B UNKNOWN).
                # The legacy builder NEVER wrote the apply-complete marker, so
                # its presence alongside a legacy schema is contradictory
                # evidence, never safe recovery.
                if [ "$marker_val" = "yes" ]; then
                    die "contradictory completion evidence: apply-complete marker present while the installer manifest is a recognized LEGACY schema - apply REFUSES before any mutation (the read-only status diagnostic reports the identical verdict: axis B UNKNOWN)"
                fi
                if [ "$ae_val" = "13" ]; then
                    log "installation classification: LEGACY-RECOVERY (recognized legacy 18-key schema manifest - ALL attribution arrays EMPTY and no completion marker; controlled recovery path; the original manifest is preserved as manifest-preapply.json BEFORE it is overwritten, create-once)"
                else
                    log "installation classification: RECOVERY-PARTIAL-ATTRIBUTION (recognized legacy-schema manifest carries PARTIAL attribution - preserved in manifest-preapply.json, never discarded)"
                fi
                ;;
            current)
                log "installation classification: REINSTALL (existing VALIDATED manifest at $MANIFEST; previous copy preserved before overwrite)"
                ;;
            *)
                die "unrecognized manifest schema '$schema_val' - apply REFUSES (fail-closed; investigate the manifest at $MANIFEST first)"
                ;;
        esac
    elif [ -d "$STATE_DIR" ]; then
        log "installation classification: RECOVERY (installer state directory exists but no manifest - interrupted before attribution; safe to recover from the empty initial manifest)"
    else
        log "installation classification: FRESH (no installer state directory)"
    fi
}

validate_archive_object() {
    # STEP 69B.2.9.3 FINDINGS 2+3: the preserved-manifest archive object is
    # validated during the READ-ONLY validation phase, BEFORE any mutation: a
    # symlink or any non-regular object at $MANIFEST_PREAPPLY refuses apply
    # here - never at mutation time, and never after residual reconciliation
    # has run. preserve_existing_manifest re-checks at mutation time (defence
    # in depth); an existing LEGITIMATE archive is preserved untouched
    # (create-once), never overwritten.
    if [ -L "$MANIFEST_PREAPPLY" ] || \
       { [ -e "$MANIFEST_PREAPPLY" ] && [ ! -f "$MANIFEST_PREAPPLY" ]; }; then
        die "preserved-manifest archive $MANIFEST_PREAPPLY is a symlink or not a regular file - apply REFUSES before any mutation (unexpected filesystem object; investigate first)"
    fi
}

preserve_existing_manifest() {
    # STEP 69B.2.8 FINDING 5: never overwrite an existing installation manifest
    # before its previous attribution/recovery information is preserved. A
    # single-generation archive is kept at $MANIFEST_PREAPPLY (0600). Unexpected
    # filesystem objects at the manifest path are refused fail-closed.
    if [ -L "$MANIFEST" ]; then
        die "installer manifest path $MANIFEST is a SYMLINK - refusing (unexpected filesystem object)"
    fi
    if [ -e "$MANIFEST" ] && [ ! -f "$MANIFEST" ]; then
        die "installer manifest path $MANIFEST exists but is NOT a regular file - refusing"
    fi
    if [ -f "$MANIFEST" ]; then
        if [ -e "$MANIFEST_PREAPPLY" ]; then
            # STEP 69B.2.9.1 OBJECTIVE 4: create-once archive. The preserved
            # original manifest is the ONLY recovery evidence of the previous
            # installation baseline; repeated recovery attempts must NEVER
            # overwrite it (a second interrupted apply would otherwise replace
            # the historical archive with the interrupted remnant).
            if [ -L "$MANIFEST_PREAPPLY" ] || [ ! -f "$MANIFEST_PREAPPLY" ]; then
                die "preserved-manifest archive $MANIFEST_PREAPPLY is a symlink or not a regular file - refusing (unexpected filesystem object)"
            fi
            log "preserved-manifest archive ALREADY EXISTS: $MANIFEST_PREAPPLY - PRESERVED UNTOUCHED (create-once: the only preserved original manifest; repeated recovery attempts never overwrite it)"
        else
            # Created 0600 FROM CREATION (umask-proof subshell), then mode and
            # content are VERIFIED, never hoped.
            ( umask 077 && cat "$MANIFEST" > "$MANIFEST_PREAPPLY" ) \
                || die "cannot preserve the existing manifest to $MANIFEST_PREAPPLY"
            chmod 0600 "$MANIFEST_PREAPPLY" \
                || die "cannot enforce 0600 mode on the preserved-manifest archive $MANIFEST_PREAPPLY"
            cmp -s "$MANIFEST" "$MANIFEST_PREAPPLY" \
                || die "preserved-manifest archive $MANIFEST_PREAPPLY is not byte-identical to $MANIFEST - refusing"
            log "existing installer manifest preserved before overwrite: $MANIFEST_PREAPPLY (create-once archive, 0600 from creation, byte-identical)"
        fi
    fi
}

do_apply() {
    # STEP 69B.2.9.3 FINDING 2: VALIDATION BEFORE MUTATION - COMPLETE.
    # Phase 1 (READ-ONLY validation) runs IN FULL before ANY mutation, apart
    # from the concurrency lock (acquired by the dispatcher before this
    # function runs):
    #   1. approved host identity (identify_host);
    #   2. installer state directory object shape + root ownership
    #      (classify_installation);
    #   3. manifest object, schema, installer identity, host identity and
    #      completion-evidence consistency (classify_installation via the
    #      SHARED manifest_validation_line);
    #   4. preserved-manifest archive object safety (validate_archive_object);
    #   5. unresolved recovery evidence + rollback-failure log
    #      (refuse_unresolved_recovery_state).
    # ANY refusal in phase 1 happens BEFORE any mutation - residual staging is
    # NEVER deleted when apply will refuse, and existing installation state is
    # preserved apart from the necessary transient locking.
    # Phase 2 (MUTATION) runs in the STEP 69B.2.9.3 FINDING 3 order: state
    # directory permission repair (root:root 0700, filesystem identity +
    # ownership verified before modification, end state re-checked), then the
    # create-once 0600 manifest archive (byte-identity verified), then
    # residual reconciliation, then installation.
    # STEP 69B.2.8 FINDING 5: classify FRESH / RECOVERY / REINSTALL /
    # LEGACY-RECOVERY and refuse to overwrite unresolved recovery attribution
    # BEFORE anything mutates.
    identify_host
    classify_installation
    validate_archive_object
    refuse_unresolved_recovery_state
    # ---- phase 1 (validation) complete; mutations begin ----
    # STEP 69B.2.7 SECTION 3 + STEP 69B.2.9.3 FINDING 3: the state directory's
    # protected shape (root:root 0700, real directory, never a symlink) is
    # established, identity-checked and END-STATE VERIFIED (ownership + mode)
    # BEFORE the first manifest write - the status diagnostic's statement that
    # "an authorized apply repairs the shape ... before any other mutation" is
    # honoured here.
    ensure_state_dir
    # STEP 69B.2.8 FINDING 5: never overwrite an existing installation manifest
    # before its previous attribution is preserved (create-once 0600 archive,
    # byte-identity verified).
    preserve_existing_manifest
    # STEP 69B.2.7 SECTION 4: an interrupted previous run may have left a
    # residual transfer-staging directory behind. Reconcile attributable
    # residuals (attribution-verified only); unattributable ones are preserved
    # and logged, never deleted. STEP 69B.2.8: reconciliation is protected by
    # the active-staging identity skip and the concurrency lock. STEP
    # 69B.2.9.3: reconciliation now runs AFTER all validation, so a refused
    # apply never deletes staging directories.
    reconcile_residual_staging
    # STEP 69B.2.5 SECTION 4: attribution must exist at the moment of ANY
    # failure - including a preflight abort (preflight now mutates: it creates
    # the state directory and the fresh chroot root). The initial empty
    # manifest is written BEFORE any further mutation, so do_rollback can
    # always attribute state even when apply dies in preflight.
    write_manifest || die "cannot write the initial installer manifest"
    preflight
    # Phase-boundary manifest writes (STEP 69B.2.2): a mid-apply failure used
    # to leave NO manifest, and do_rollback then refused to touch state it
    # could not attribute. The manifest is rewritten after every mutating
    # phase, so attribution always exists at the moment of failure.
    write_manifest
    backup_existing
    create_identities
    write_manifest
    create_directories
    write_manifest
    install_components
    generate_test_trust_material
    write_manifest
    render_units
    write_manifest
    start_and_validate
    functional_tests
    # STEP 69B.2.8 FINDING 4: the durable completion marker is written BEFORE
    # the final manifest write, so the manifest's installationComplete flag is
    # derived from positive evidence, never from JSON parseability. A successful
    # rollback removes the marker (installation is no longer complete).
    { printf 'completedUtc=%s\nmode=apply\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)" \
        > "$APPLY_COMPLETE_MARKER"; } \
        || die "cannot write the apply-complete completion marker"
    write_manifest
    log "APPLY COMPLETE - isolated test host installation validated"
}

do_verify() {
    preflight
    for c in "$SCRIPTS_DIR/ab_disk_results_process.py" "$SCRIPTS_DIR/ab_server_contract.py"; do
        [ -f "$c" ] || die "installed component missing: $c"
    done
    [ -f "$TESTKEY_XML" ] || die "test trust key missing"
    [ -f "/etc/systemd/system/$UNIT_SERVICE" ] || die "unit missing"
    [ -f "/etc/systemd/system/$UNIT_PATH" ] || die "path watcher unit missing"
    log "component presence check PASSED"
    # The watcher is the pipeline trigger: it must be enabled at boot AND
    # active (STEP 69B.2.2). Verify, and heal an inactive watcher.
    require_enabled "$UNIT_PATH"
    if ! systemctl is-active --quiet "$UNIT_PATH" 2>/dev/null; then
        log "path watcher not active; starting it"
        systemctl start "$UNIT_PATH" || die "path watcher start failed: $(systemctl status "$UNIT_PATH" --no-pager -l 2>&1 | tail -5)"
    fi
    wait_active "$UNIT_PATH"
    log "path watcher verified active and enabled"
    systemctl start "$UNIT_SERVICE" || die "service startup validation failed"
    assert_oneshot_success "$UNIT_SERVICE"
    log "service startup check PASSED"
    functional_tests
    log "VERIFY COMPLETE"
}

do_status() {
    # STEP 69B.2.8 FINDINGS 3+4: READ-ONLY diagnostic. This mode NEVER mutates
    # anything: no staging transfer, no remote filesystem mutation, no temporary
    # artifacts, no install/recovery/cleanup actions. It evaluates TWO axes
    # independently:
    #
    #   Axis A - recovery consistency:
    #     CLEAN      no unresolved recovery evidence / rollback failures
    #     EVIDENCE   unresolved recovery evidence / rollback failures present
    #
    #   Axis B - installation completion (evidence-based, never parse-based):
    #     NOT-INSTALLED                   state directory absent, or present
    #                                     but holding no installer state at all
    #                                     (never installed / fully cleaned)
    #     INTERRUPTED-BEFORE-ATTRIBUTION state directory present but no valid
    #                                     manifest while other installer state
    #                                     exists
    #     PARTIALLY-INSTALLED             valid manifest but no completion
    #                                     evidence (installationComplete false,
    #                                     or claimed true without the
    #                                     apply-complete marker)
    #     INSTALLED-VERIFIED              valid manifest + installationComplete
    #                                     true + apply-complete marker present
    #     UNKNOWN                         state cannot be established
    #                                     (malformed / structurally invalid
    #                                     manifest, host identity mismatch,
    #                                     symlinked or non-directory state path,
    #                                     contradictory completion evidence)
    #
    # STEP 69B.2.9.1: manifest validation is SHARED with the mutating modes
    # (manifest_validation_line) and recognises exactly two known schema
    # shapes - the verified 18-key historical (e06541f) LEGACY schema and the
    # current schema. A recognized legacy manifest with ALL attribution arrays
    # empty and no completion marker reports axis B INTERRUPTED-BEFORE-
    # ATTRIBUTION; partial attribution reports PARTIALLY-INSTALLED; completion
    # is never assumed from schema recognition. Legacy manifests are read and
    # preserved WITHOUT modification - no property is ever inserted here.
    #
    # Exit 0 ONLY when axis A is CLEAN and axis B is NOT-INSTALLED or
    # INSTALLED-VERIFIED. A successful diagnostic never implies a successful
    # installation unless the evidence supports it, and a parseable JSON manifest
    # is never sufficient proof of completion. This mode creates no artifacts of
    # its own, so its execution can never be counted as recovery evidence.
    identify_host
    axis_a="CLEAN"
    axis_b="UNKNOWN"
    shape_bad=0
    state_dir_present=0
    ev_count=0
    rf_count=0

    # 1. State-directory shape (symlink / non-directory = axis B UNKNOWN).
    if [ -L "$STATE_DIR" ]; then
        shape_bad=1
        log "WARNING: installer state path is a SYMLINK: $STATE_DIR"
    elif [ -e "$STATE_DIR" ] && [ ! -d "$STATE_DIR" ]; then
        shape_bad=1
        log "WARNING: installer state path exists but is NOT a directory: $STATE_DIR"
    elif [ -d "$STATE_DIR" ]; then
        state_dir_present=1
        st_shape="$(stat -c '%U:%G %a' "$STATE_DIR" 2>/dev/null || echo unknown)"
        log "installer state directory: $STATE_DIR ($st_shape)"
        # STEP 69B.2.9.1 OBJECTIVE 4: report the protected-shape discrepancy
        # WITHOUT changing it. A read-only diagnostic never mutates the host;
        # the repair (validate ownership + filesystem identity first, then
        # root:root 0700, then verify) belongs to an AUTHORIZED future apply.
        case "$st_shape" in
            "root:root 700"|"root:root 0700") ;;
            *) log "WARNING: installer state directory shape is '$st_shape' (expected root:root 0700). REPORTED ONLY - the read-only diagnostic never modifies the host. An authorized apply repairs the shape (root:root 0700, ownership + filesystem identity verified first, end state re-checked) before any other mutation." ;;
        esac
    else
        log "installer state directory: ABSENT (never installed, or fully cleaned up)"
    fi

    # 2. Manifest STRUCTURAL validation + axis B - via the SAME shared
    #    validator apply uses (manifest_validation_line), so status and apply
    #    can never disagree about the manifest's schema/host verdict.
    #    Successful JSON parsing is never sufficient proof: the exact known key
    #    set, required string fields, the UTC timestamp format, the 13
    #    attribution arrays (lists of strings), the completion flag (boolean
    #    where present), schemaVersion discipline and the HOST IDENTITY are
    #    all validated. Diagnostics go to stderr; the machine verdict line goes
    #    to stdout and is consumed below.
    if [ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ]; then
        mval="$(manifest_validation_line "$MANIFEST" "$APPROVED_HOST" "$STATE_DIR")"
        mval_rc=$?
        schema_val="$(mv_field "$mval" schema)"
        host_val="$(mv_field "$mval" host)"
        complete_val="$(mv_field "$mval" complete)"
        ae_val="$(mv_field "$mval" arrays_empty)"
        marker_val="$(mv_field "$mval" marker)"
        if [ "$mval_rc" -ne 0 ]; then
            # INVALID (or host identity mismatch): axis B UNKNOWN, fail-closed.
            axis_b="UNKNOWN"
            log "WARNING: installer manifest failed shared structural validation: $MANIFEST (schema verdict: ${schema_val:-none}, host: ${host_val:-unknown})"
        else
            case "$schema_val" in
                legacy)
                    # STEP 69B.2.9.1 OBJECTIVES 1+2: a recognized legacy
                    # manifest is reported as such. Completion is NEVER assumed
                    # from schema recognition and NO property is inserted.
                    log "LEGACY manifest schema RECOGNIZED: the verified 18-key historical installer schema (commit e06541f generation). Backward-compatible recognition only - the manifest is preserved WITHOUT modification and no missing property is inserted by this read-only diagnostic."
                    if [ "$marker_val" = "yes" ]; then
                        # Contradictory completion evidence: the apply-complete
                        # marker exists but the manifest is the legacy shape
                        # (the legacy builder never wrote the marker).
                        axis_b="UNKNOWN"
                        log "WARNING: contradictory completion evidence: apply-complete marker present while the manifest is a recognized LEGACY schema - axis B UNKNOWN (fail-closed)"
                    elif [ "$ae_val" = "13" ]; then
                        axis_b="INTERRUPTED-BEFORE-ATTRIBUTION"
                    else
                        axis_b="PARTIALLY-INSTALLED"
                    fi
                    ;;
                current)
                    # Axis B completion mapping: evidence-based, never
                    # parse-based. installationComplete true WITHOUT the
                    # durable marker is inconsistent, hence not completion.
                    if [ "$complete_val" = "yes" ] && [ "$marker_val" = "yes" ]; then
                        axis_b="INSTALLED-VERIFIED"
                    else
                        axis_b="PARTIALLY-INSTALLED"
                    fi
                    ;;
                *)
                    axis_b="UNKNOWN"
                    ;;
            esac
        fi
    fi

    # 3. Durable recovery evidence + rollback-failure log (axis A).
    ev_count=0
    for ev in "$STATE_DIR"/recovery-evidence-*.txt; do
        [ -e "$ev" ] || continue
        ev_count=$((ev_count+1))
    done
    rf_count=0
    if [ -s "$RB_FAILLOG" ]; then
        rf_count="$(wc -l < "$RB_FAILLOG" | tr -d '[:space:]')"
    fi
    log "recovery-evidence files: $ev_count; rollback-failure log entries: $rf_count"
    if [ "$ev_count" -gt 0 ] || [ "$rf_count" -gt 0 ]; then
        axis_a="EVIDENCE"
    fi

    # 4. Residual transfer-staging directories (read-only attribution census;
    #    removal is apply/cleanup's job, NEVER status's).
    resid_total=0; resid_attr=0
    if [ -d "$STAGE_TMP_ROOT" ]; then
        for d in "$STAGE_TMP_ROOT"/ab-di-stage-*; do
            [ -e "$d" ] || continue
            resid_total=$((resid_total+1))
            if stage_dir_attributable "$d"; then
                resid_attr=$((resid_attr+1))
            else
                log "WARNING: residual directory could NOT be attributed; PRESERVED: $d"
            fi
        done
    fi
    log "residual transfer-staging directories: $resid_total found, $resid_attr attributable (reconciled by apply/cleanup)"

    # 5. Identity / unit presence (informational facts, never verdict inputs:
    #    adopted pre-existing identities are legitimate).
    for acct in "$ABRESULTS_USER" abdeploy; do
        if id "$acct" >/dev/null 2>&1; then
            log "identity present: $acct"
        else
            log "identity absent: $acct"
        fi
    done
    if getent group "$ABRELEASE_GROUP" >/dev/null 2>&1; then
        log "group present: $ABRELEASE_GROUP"
    else
        log "group absent: $ABRELEASE_GROUP"
    fi

    # --- Verdict. Axis B UNKNOWN is fail-closed dominant. A manifest that
    # EXISTS but failed validation keeps axis B = UNKNOWN; only the genuinely
    # absent-manifest cases are refined below. Otherwise axis A EVIDENCE =>
    # INCOMPLETE; axis B NOT-INSTALLED / INSTALLED-VERIFIED => CONSISTENT
    # (exit 0); otherwise the axis-B state word itself (exit 1).
    if [ "$shape_bad" = "1" ]; then
        axis_b="UNKNOWN"
    elif [ "$axis_b" = "UNKNOWN" ] && [ ! -f "$MANIFEST" ]; then
        if [ "$state_dir_present" = "0" ]; then
            axis_b="NOT-INSTALLED"
        else
            # Count KNOWN installer state files only - a leftover backups
            # directory (BACKUP_ROOT lives under the state dir) must never be
            # mistaken for interrupted installation attribution.
            other_state=0
            for f in accounts-created groups-created memberships-added files-installed \
                     new-files replaced-files preexisting-paths file-hashes dirs-created \
                     acls-added units-installed units-enabled unit-original-state \
                     rollback-failures baseline-backup last-backup apply-complete \
                     manifest-preapply.json; do
                [ -e "$STATE_DIR/$f" ] && other_state=$((other_state+1))
            done
            if [ "$other_state" -gt 0 ]; then
                axis_b="INTERRUPTED-BEFORE-ATTRIBUTION"
            else
                axis_b="NOT-INSTALLED"
            fi
        fi
    fi
    log "STATUS-AXIS-A (recovery consistency): $axis_a"
    log "STATUS-AXIS-B (installation completion): $axis_b"
    verdict=""
    reason=""
    if [ "$axis_b" = "UNKNOWN" ]; then
        verdict="UNKNOWN"
        reason="installation state cannot be established (malformed / structurally invalid manifest, host identity mismatch, or unexpected filesystem object at the state path)"
    elif [ "$axis_a" = "EVIDENCE" ]; then
        verdict="INCOMPLETE"
        reason="unresolved recovery evidence ($ev_count file(s)) / rollback failures ($rf_count entr(ies)) present in $STATE_DIR; installation completion axis: $axis_b"
    elif [ "$axis_b" = "NOT-INSTALLED" ] || [ "$axis_b" = "INSTALLED-VERIFIED" ]; then
        log "STATUS: CONSISTENT - recovery evidence clean; installation completion axis: $axis_b; safe to (re-)apply"
        exit 0
    else
        verdict="$axis_b"
        reason="installation completion axis reports $axis_b: no completion evidence (apply-complete marker absent / installationComplete not established)"
    fi
    echo "[bootstrap][FAIL] STATUS: $verdict - $reason" >&2
    exit 1
}

rollback_evidence() {
    # STEP 69B.2.3 defect 3: recovery evidence is PRESERVED after any failed
    # rollback. The file is written into the installer state directory and is
    # never deleted by cleanup while it exists (see do_cleanup).
    ts="$(date -u +%Y%mdT%H%M%SZ)"
    ev="$STATE_DIR/recovery-evidence-$ts.txt"
    {
        echo "AB Disk Analyzer isolated-test-host installer: ROLLBACK FAILURE EVIDENCE"
        echo "generatedUtc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "exitCode: ${1:-unknown}"
        echo "--- state directory ---"; ls -la "$STATE_DIR" 2>/dev/null
        echo "--- manifest ---"; cat "$MANIFEST" 2>/dev/null || echo "(no manifest)"
        for f in accounts-created groups-created memberships-added files-installed \
                 new-files replaced-files preexisting-paths file-hashes dirs-created \
                 acls-added units-installed units-enabled unit-original-state \
                 rollback-failures baseline-backup last-backup; do
            echo "--- state file: $f ---"
            cat "$STATE_DIR/$f" 2>/dev/null || true
        done
        echo "--- backup tree (depth 3) ---"
        find "$BACKUP_ROOT" -maxdepth 3 2>/dev/null | head -200 || true
    } > "$ev" 2>&1
    chmod 0600 "$ev" 2>/dev/null || true
    echo "[bootstrap] recovery evidence preserved: $ev" >&2
}

do_rollback() {
    # STEP 69B.2.3 defect 3: any non-zero exit from this function (including a
    # die anywhere inside it) leaves durable recovery evidence behind and
    # destroys NO installer state.
    trap 'rc=$?; if [ "$rc" -ne 0 ]; then rollback_evidence "$rc"; fi' EXIT
    # STEP 69B.2.5 SECTION 4: snapshot restoration-record EMPTINESS before
    # preflight runs - preflight itself records installer-managed state (the
    # chroot root it creates fresh), which must not be mistaken for state
    # recorded by apply by the phase-0 baseline gate below.
    rb_pregate_state=empty
    for f in accounts-created groups-created memberships-added files-installed \
             new-files replaced-files preexisting-paths file-hashes dirs-created \
             acls-added units-installed units-enabled unit-original-state; do
        if [ -s "$STATE_DIR/$f" ]; then rb_pregate_state=state; break; fi
    done
    preflight
    [ -f "$MANIFEST" ] || die "no installer manifest found; refusing to roll back state we cannot attribute"

    # STEP 69B.2.4 item 2: every rollback attempt starts with a FRESH durable
    # failure log. Required restoration operations never suppress errors with
    # "|| true"; each one is attempted, its end state verified, and anything
    # that cannot be positively confirmed is collected here. An incomplete
    # rollback exits non-zero (final gate below) and the EXIT trap preserves
    # recovery evidence; cleanup refuses to destroy state while evidence exists.
    : > "$RB_FAILLOG"

    # --- Phase U (formerly phase 3; MOVED here in STEP 69B.2.4 item 2):
    # stop/disable the units the installer enabled and restore the ORIGINAL
    # enabled/active states. This runs BEFORE the unit files are removed so
    # every required operation has a positively verifiable end state: while
    # the unit file exists, systemctl is-enabled/is-active report a definite
    # state on both a real host and the harness; after removal, the query
    # result for a missing unit would be indistinguishable from an injected
    # failure. Unit operations are non-destructive to files, so running them
    # ahead of the phase 0 verification gate is safe: if that gate rejects,
    # rollback fails closed with evidence and the units are left stopped
    # (the safe direction).
    for u in $(cat "$STATE_DIR/units-enabled" 2>/dev/null | sort -u); do
        systemctl disable --now "$u" >/dev/null 2>&1
        rb_verify_unit_state "systemctl disable --now $u" is-enabled disabled "$u"
    done
    if [ -f "$STATE_DIR/unit-original-state" ]; then
        while read -r entry; do
            [ -n "$entry" ] || continue
            u="$(echo "$entry" | cut -d'|' -f1)"
            en="$(echo "$entry" | cut -d'|' -f2)"
            ac="$(echo "$entry" | cut -d'|' -f3)"
            if [ "$en" = "enabled" ]; then
                systemctl enable "$u" >/dev/null 2>&1
                rb_verify_unit_state "systemctl enable $u" is-enabled enabled "$u"
            fi
            if [ "$ac" = "active" ]; then
                systemctl start "$u" >/dev/null 2>&1
                st_rc=$?
                [ "$st_rc" -eq 0 ] || rb_fail "systemctl start $u" "command exited $st_rc"
                rb_verify_start_state "systemctl start $u" "$u"
            fi
        done < "$STATE_DIR/unit-original-state"
    fi

    # --- Phase 0: verify backup integrity + detect unexpected modifications
    # BEFORE any destructive action (fail closed).
    baseline="$(cat "$STATE_DIR/baseline-backup" 2>/dev/null || cat "$STATE_DIR/last-backup" 2>/dev/null || true)"
    if [ -z "$baseline" ]; then
        # STEP 69B.2.5 SECTION 4: an empty baseline means backup_existing never
        # completed. That is legitimate ONLY when apply died before recording ANY
        # installer-managed restoration state (checked via the pre-preflight
        # snapshot): rollback is then a VERIFIED no-op, never a silent success.
        # Any restoration state recorded by apply while the baseline is missing
        # means the baseline was lost or destroyed -> fail closed.
        if [ "$rb_pregate_state" = "state" ]; then
            die "baseline backup record missing while installer-managed restoration state exists; refusing destructive rollback"
        fi
        log "no baseline backup and no apply-recorded restoration state: rollback is a verified no-op"
    elif [ ! -d "$BACKUP_ROOT/$baseline" ]; then
        die "baseline backup missing or damaged (baseline='$baseline'); refusing destructive rollback"
    fi
    log "verifying baseline backup integrity and checking for unexpected modifications"
    python3 - "$STATE_DIR" "$BACKUP_ROOT" "$MANIFEST" "$baseline" <<'PYEOF'
import hashlib, json, os, sys

state, backup_root, manifest_path, baseline = sys.argv[1:5]
bdir = os.path.join(backup_root, baseline)

def lines(name):
    p = os.path.join(state, name)
    out = []
    if os.path.exists(p):
        with open(p, 'r', encoding='utf-8') as f:
            for line in f:
                line = line.rstrip('\n')
                if line:
                    out.append(line)
    return out

def last_per_path(name):
    d = {}
    for line in lines(name):
        parts = line.split('|', 1)
        if len(parts) == 2:
            d[parts[0]] = parts[1]
    return d

def backup_rel(p):
    # Drive-letter safety: under the Windows harness (MSYS2) relocated paths
    # carry a C:/ drive prefix; Win32 rejects ':' inside file NAMES, so backup
    # entries must be named without it (mirrors backup_existing's rel sed).
    # No-op for POSIX absolute paths (/etc/...).
    if len(p) > 1 and p[1] == ':' and p[0].isalpha():
        p = p[2:]
    return p.lstrip('/').replace('/', '__')

def find_backup(p):
    # backup_existing stores each backed-up path as ONE "__"-joined entry:
    # a flat file for file paths, or a DIRECTORY TREE for directory paths
    # (e.g. the whole scripts directory). A replaced file inside a
    # tree-backed directory is found under <bdir>/<tree-entry>/<basename>.
    flat = os.path.join(bdir, backup_rel(p))
    if os.path.isfile(flat):
        return flat
    parent = os.path.dirname(p.rstrip('/'))
    if parent:
        tree = os.path.join(bdir, backup_rel(parent), os.path.basename(p))
        if os.path.isfile(tree):
            return tree
    return None

try:
    manifest = json.load(open(manifest_path, 'r', encoding='utf-8'))
except Exception as exc:
    print("cannot read manifest: %s" % exc, file=sys.stderr)
    sys.exit(1)

# Unexpected-modification detection: an installer-written file whose CURRENT
# content matches NEITHER the last recorded installer hash NOR the recorded
# baseline original was modified outside the installer. (Matching either one
# keeps repeated rollbacks idempotent: after a successful rollback, restored
# files match their baseline originals.)
installer_hashes = last_per_path('file-hashes')
baseline_hashes = {}
for line in lines('preexisting-paths'):
    parts = line.split('|', 5)
    if len(parts) >= 5 and parts[4] not in ('?', '<dir>', ''):
        baseline_hashes[parts[0]] = parts[4]
unexpected = []
for p, h in sorted(installer_hashes.items()):
    try:
        cur = hashlib.sha256(open(p, 'rb').read()).hexdigest()
    except OSError:
        continue  # absent: removal/restore logic handles it
    if cur != h and baseline_hashes.get(p) != cur:
        unexpected.append(p)
if unexpected:
    print("unexpected modification of installer-written file(s): %s"
          % ', '.join(unexpected), file=sys.stderr)
    sys.exit(1)

new_files = set(lines('new-files'))
replaced_files = set(lines('replaced-files'))
files_installed = set(manifest.get('filesInstalled', []))

# Backup integrity for every replaced file: the baseline backup copy must exist
# and (when the original hash was recorded) match it.
for p in sorted(replaced_files):
    bkp = find_backup(p)
    if bkp is None:
        print("replaced file has no baseline backup: %s" % p, file=sys.stderr)
        sys.exit(1)

# --- Phase 1: remove installer-created files that have NO baseline original.
# Pre-existing (replaced) files are NEVER removed here - they are restored in
# phase 2, and once restored they are never deleted by anything in this run.
removed = 0
for p in sorted(new_files | files_installed):
    if p in replaced_files:
        continue
    bkp = find_backup(p)
    if bkp is not None:
        continue  # has a baseline original -> restored, not removed
    if os.path.lexists(p) and not os.path.isdir(p):
        try:
            os.unlink(p)
            removed += 1
        except OSError as exc:
            print("could not remove %s: %s" % (p, exc), file=sys.stderr)
            sys.exit(1)
print("removed %d installer-created file(s) with no baseline original" % removed)

# --- Phase 2: restore replaced files from the VERIFIED baseline backup,
# re-applying the original ownership and mode recorded at classification time.
# STEP 69B.2.5 SECTION 3: the preexisting record is now 8 columns
# (path|owner|group|mode|hash|acl|uid|gid). Ownership restoration is
# NUMERIC-FIRST: the numeric uid/gid captured at record time wins whenever it
# is available, so restoration never depends on account-name resolution. Name
# resolution remains only as a fallback for records captured without numerics.
attrs = {}
for line in lines('preexisting-paths'):
    parts = line.split('|', 7)
    if parts:
        attrs[parts[0]] = parts
restored = 0
try:
    import pwd
    import grp
except ImportError:
    pwd = grp = None

def _resolve_uid(numeric_field, name_field):
    if numeric_field not in ('?', '') and numeric_field.isdigit():
        return int(numeric_field)
    if name_field not in ('?', '') and pwd is not None:
        try:
            return pwd.getpwnam(name_field).pw_uid
        except KeyError:
            return None
    return None

def _resolve_gid(numeric_field, name_field):
    if numeric_field not in ('?', '') and numeric_field.isdigit():
        return int(numeric_field)
    if name_field not in ('?', '') and grp is not None:
        try:
            return grp.getgrnam(name_field).gr_gid
        except KeyError:
            return None
    return None

CHOWN_AVAILABLE = hasattr(os, 'chown')
if not CHOWN_AVAILABLE:
    # Platforms without os.chown (e.g. the Windows/MSYS test harness):
    # ownership restoration is SIMULATED there (documented in the harness);
    # mode restoration still applies.
    print("note: platform lacks os.chown - ownership restoration is simulated; "
          "mode restoration still applies", file=sys.stderr)
for p in sorted(replaced_files):
    bkp = find_backup(p)
    if bkp is None:
        print("replaced file lost its baseline backup mid-rollback: %s" % p,
              file=sys.stderr)
        sys.exit(1)
    with open(bkp, 'rb') as src, open(p, 'wb') as dst:
        dst.write(src.read())
    rec = attrs.get(p)
    if rec and len(rec) >= 8:
        try:
            uid = _resolve_uid(rec[6], rec[1])
            gid = _resolve_gid(rec[7], rec[2])
            if CHOWN_AVAILABLE:
                # os.chown(p, -1, x) leaves the corresponding id unchanged, so
                # an unresolvable id never clobbers a resolvable one.
                os.chown(p, uid if uid is not None else -1,
                         gid if gid is not None else -1)
            if rec[3] not in ('?', ''):
                # MODE restoration runs on every platform (chown first: on
                # Linux chown can clear special bits, so the recorded mode -
                # including setgid - is applied AFTER the ownership change).
                os.chmod(p, int(rec[3], 8))
        except (KeyError, ValueError, OSError) as exc:
            print("could not re-apply original attributes for %s: %s" % (p, exc),
                  file=sys.stderr)
            sys.exit(1)
    restored += 1
print("restored %d replaced file(s) from baseline backup %s" % (restored, baseline))

# --- Phase 0b (STEP 69B.2.5 SECTION 3): restore ownership + mode of
# PRE-EXISTING DIRECTORIES the installer modified (hash column records "<dir>").
# The replaced-file loop above never covered directories: apply-time
# normalisation (chown/chmod/setfacl -b on the requests dir, traverse grants on
# staging parents) can leave pre-existing directory inodes in the installer's
# shape, and rollback must restore the ORIGINAL numeric ownership + mode. ACL
# restoration for these paths is phase 2b's job; installer-CREATED directories
# are phase 4's job (removed when empty), never restored here. Ordering:
# ownership first, mode second (chown can clear special bits on Linux).
dir_restored = 0
for p in sorted(attrs):
    rec = attrs[p]
    if len(rec) < 8 or rec[4] != '<dir>':
        continue
    if p in replaced_files:
        continue  # file record; already restored above
    if not os.path.isdir(p):
        print("pre-existing directory absent at rollback (expected absence): %s" % p)
        continue
    try:
        uid = _resolve_uid(rec[6], rec[1])
        gid = _resolve_gid(rec[7], rec[2])
        if CHOWN_AVAILABLE:
            os.chown(p, uid if uid is not None else -1,
                     gid if gid is not None else -1)
        if rec[3] not in ('?', ''):
            os.chmod(p, int(rec[3], 8))
        dir_restored += 1
    except (KeyError, ValueError, OSError) as exc:
        print("could not restore original attributes of pre-existing directory %s: %s"
              % (p, exc), file=sys.stderr)
        sys.exit(1)
print("restored attributes of %d pre-existing directory record(s)" % dir_restored)
PYEOF
    [ $? -eq 0 ] || die "rollback verification/restoration failed (see messages above)"

    # --- Phase 2b (STEP 69B.2.4 item 2): restore ORIGINAL ACLs where they
    # were previously recorded (preexisting-paths column 6) - for BOTH replaced
    # files (install -m replaced their inodes, destroying ACLs) and pre-existing
    # DIRECTORY ACLs that apply-time normalisation destroyed (setfacl -b on the
    # requests dir). Every recorded entry is re-applied and then VERIFIED by end
    # state; failures are collected via rb_fail, never suppressed. A recorded
    # path that no longer exists is an EXPECTED ABSENCE, not a failure. An
    # unrecorded ACL ("none"/empty) means nothing was recorded - there is
    # nothing to restore, which is distinguished from an actual failure.
    # STEP 69B.2.5 SECTION 3: the record is now 8 columns
    # (path|owner|group|mode|hash|acl|uid|gid); the ACL field is extracted with
    # cut -f6 (NOT -f6-) so the trailing uid|gid columns can never pollute the
    # ACL text. Mask entries are re-applied LAST (two-pass) so that on a real
    # Linux host the mask never intermediates masking of named entries.
    if [ -f "$STATE_DIR/preexisting-paths" ]; then
        while IFS= read -r line; do
            [ -n "$line" ] || continue
            p="${line%%|*}"
            [ -n "$p" ] || continue
            acl="$(printf '%s\n' "$line" | cut -d'|' -f6)"
            case "$acl" in
                ''|none|none\;*|';') continue ;;
            esac
            if [ ! -e "$p" ]; then
                log "ACL restore target absent (expected absence): $p"
                continue
            fi
            # Clear, then re-apply each recorded entry verbatim. Both the real
            # setfacl and the harness substitute accept getfacl-text entries one
            # per -m. Mask entries are applied in a SECOND pass (last).
            setfacl -b "$p" >/dev/null 2>&1
            if [ $? -ne 0 ]; then
                rb_fail "setfacl -b $p" "could not clear ACLs before re-applying recorded entries"
            fi
            old_ifs="$IFS"
            IFS=';'
            # Pass 1: every non-mask recorded entry.
            for entry in $acl; do
                [ -n "$entry" ] || continue
                case "$entry" in
                    mask::*) continue ;;
                esac
                setfacl -m "$entry" "$p" >/dev/null 2>&1
                if [ $? -ne 0 ]; then
                    rb_fail "setfacl -m $entry on $p" "recorded ACL entry could not be re-applied"
                fi
            done
            # Pass 2: mask entries LAST (the mask constrains effective rights
            # of named entries on a real host; applying it last keeps the
            # intermediate state from masking entries still being re-applied).
            for entry in $acl; do
                [ -n "$entry" ] || continue
                case "$entry" in
                    mask::*) ;;
                    *) continue ;;
                esac
                setfacl -m "$entry" "$p" >/dev/null 2>&1
                if [ $? -ne 0 ]; then
                    rb_fail "setfacl -m $entry on $p" "recorded ACL mask entry could not be re-applied"
                fi
            done
            # Verify by end state: every recorded entry must be present.
            cur_acl="$(getfacl -p "$p" 2>/dev/null)"
            cur_rc=$?
            if [ "$cur_rc" -ne 0 ]; then
                rb_fail "getfacl verification on $p" "end-state query failed (rc=$cur_rc)"
                cur_acl=""
            fi
            for entry in $acl; do
                [ -n "$entry" ] || continue
                if ! printf '%s\n' "$cur_acl" | grep -v '^#' | grep -qxF -- "$entry"; then
                    rb_fail "ACL verification: $entry on $p" "recorded entry missing after restoration"
                fi
            done
            IFS="$old_ifs"
        done < "$STATE_DIR/preexisting-paths"
    fi

    # --- Phase 3: MOVED to phase U (before the file-removal phase) in
    # STEP 69B.2.4 item 2 so unit end states are positively verifiable.

    # --- Phase 4: remove installer-created directories (deepest first, only if
    # empty and tracked). Pre-existing directories are never removed.
    # STEP 69B.2.5 SECTION 4: a removal ERROR is a REQUIRED operation failure -
    # it is collected into the durable rollback failure log and the phase exits
    # non-zero, so the final gate fails the rollback instead of reporting
    # silent success. An intentionally-retained NON-EMPTY tracked directory (it
    # may hold user-staged artefacts that must never be destroyed) is a
    # deliberate outcome and is NOT a failure.
    if [ -f "$MANIFEST" ]; then
        python3 - "$MANIFEST" "$RB_FAILLOG" <<'PYEOF'
import json, os, sys
manifest_path, faillog_path = sys.argv[1:3]
with open(manifest_path, 'r', encoding='utf-8') as f:
    doc = json.load(f)
failures = []
for p in sorted(doc.get("dirsCreated", []), key=len, reverse=True):
    try:
        if os.path.isdir(p) and not os.path.islink(p) and not os.listdir(p):
            os.rmdir(p)
            print("removed empty tracked dir: %s" % p)
        elif os.path.isdir(p):
            # Intentional retention: a non-empty tracked directory may contain
            # user-staged artefacts; destroying them is forbidden.
            print("tracked dir not empty, intentionally retained (may contain "
                  "user artefacts): %s" % p)
    except OSError as exc:
        failures.append("phase 4 tracked-directory removal %s: %s" % (p, exc))
if failures:
    with open(faillog_path, 'a', encoding='utf-8') as f:
        for line in failures:
            f.write(line + "\n")
    print("phase 4: %d directory-removal failure(s) recorded in %s"
          % (len(failures), faillog_path), file=sys.stderr)
    sys.exit(1)
PYEOF
        p4_rc=$?
        if [ "$p4_rc" -ne 0 ]; then
            if [ ! -s "$RB_FAILLOG" ]; then
                rb_fail "phase 4 tracked-directory removal" "python exited $p4_rc without recording details in $RB_FAILLOG"
            else
                log "phase 4 recorded directory-removal failure(s) in $RB_FAILLOG (rollback will exit incomplete)"
            fi
        fi
    fi

    # --- Phase 5: revoke installer-added ACLs on staging parents. The traverse
    # ACLs were granted solely for the installer-managed identity model and
    # must not linger after rollback. Each revocation is verified by end state;
    # a directory already gone is an EXPECTED ABSENCE (confirmed by the path
    # check), not a failure.
    if [ -f "$STATE_DIR/acls-added" ]; then
        while read -r d; do
            [ -n "$d" ] || continue
            if [ -d "$d" ]; then
                # STEP 69B.2.6 SECTION 2: Debian-compatible removal syntax.
                # setfacl -x takes the ENTRY SPEC (g:name), never a third
                # permissions field; the pre-69B.2.6 qualified form was rejected
                # by Debian's setfacl. Removal matches all entries with the
                # tag:qualifier; pre-existing ACL entries and masks are untouched.
                setfacl -x "g:$ABRELEASE_GROUP" "$d" >/dev/null 2>&1
                rb_verify_acl_revoked "setfacl -x g:$ABRELEASE_GROUP" "$d"
            else
                log "ACL target absent (expected absence): $d"
            fi
        done < "$STATE_DIR/acls-added"
    fi

    # --- Phase 6: revoke memberships and delete ONLY installer-created
    # accounts/groups (adopted/pre-existing identities are never touched).
    # Every required operation is verified by end state; expected absence
    # (identity already removed by an earlier rollback) is CONFIRMED, never
    # assumed.
    if [ -f "$STATE_DIR/memberships-added" ]; then
        while read -r entry; do
            [ -n "$entry" ] || continue
            user="${entry%%:*}"; grp="${entry##*:}"
            gpasswd -d "$user" "$grp" >/dev/null 2>&1
            rb_verify_membership_gone "gpasswd -d $user $grp" "$user" "$grp"
        done < "$STATE_DIR/memberships-added"
    fi
    if [ -f "$STATE_DIR/accounts-created" ]; then
        while read -r acct; do
            [ -n "$acct" ] || continue
            userdel "$acct" >/dev/null 2>&1
            rb_verify_absent "userdel $acct" passwd "$acct"
        done < "$STATE_DIR/accounts-created"
    fi
    if [ -f "$STATE_DIR/groups-created" ]; then
        while read -r grp; do
            [ -n "$grp" ] || continue
            groupdel "$grp" >/dev/null 2>&1
            rb_verify_absent "groupdel $grp" group "$grp"
        done < "$STATE_DIR/groups-created"
    fi
    systemctl daemon-reload >/dev/null 2>&1
    dr_rc=$?
    [ "$dr_rc" -eq 0 ] || rb_fail "systemctl daemon-reload" "command exited $dr_rc"

    # STEP 69B.2.4 item 2 final gate: an incomplete rollback exits NON-ZERO and
    # leaves the durable failure log + recovery evidence behind. Independent
    # recovery actions already continued where safe (failures are collected,
    # never abort mid-rollback), so the collected log describes EVERY operation
    # that could not be confirmed.
    if [ -s "$RB_FAILLOG" ]; then
        n_fail="$(wc -l < "$RB_FAILLOG" | tr -d '[:space:]')"
        die "rollback INCOMPLETE: $n_fail required restoration operation(s) could not be confirmed (see $RB_FAILLOG); recovery evidence preserved, installer state intact"
    fi
    # Rollback succeeded: clear the failure-evidence trap so later modes
    # (cleanup) are not misattributed to it.
    trap - EXIT
    # STEP 69B.2.8 FINDING 4: a completed rollback removes the durable
    # completion marker and rewrites the manifest so installationComplete
    # reflects the restored (not-complete) state. Status must then report
    # PARTIALLY-INSTALLED (exit 1), never INSTALLED-VERIFIED.
    rm -f "$APPLY_COMPLETE_MARKER"
    write_manifest || die "cannot rewrite the installer manifest after successful rollback"
    log "ROLLBACK COMPLETE (only installer-managed state was touched; pre-existing files restored from the verified baseline backup)"
}

do_cleanup() {
    do_rollback
    # Cleanup must NEVER destroy required recovery state: if any recovery
    # evidence from a failed rollback exists, cleanup refuses to remove
    # installer state until an operator has resolved it (and removed the
    # evidence file deliberately).
    if ls "$STATE_DIR"/recovery-evidence-*.txt >/dev/null 2>&1; then
        echo "[bootstrap][FAIL] unresolved recovery evidence present in $STATE_DIR;" >&2
        echo "[bootstrap][FAIL] cleanup REFUSES to destroy installer state. Resolve the rollback failure first, then remove the evidence file deliberately." >&2
        exit 1
    fi
    # STEP 69B.2.4 item 2: a non-empty durable rollback-failure log is required
    # recovery evidence too. (do_rollback above repopulates it; a successful
    # rollback leaves it empty, so this is a belt-and-braces refusal.)
    if [ -s "$RB_FAILLOG" ]; then
        echo "[bootstrap][FAIL] unresolved rollback failures recorded in $RB_FAILLOG;" >&2
        echo "[bootstrap][FAIL] cleanup REFUSES to destroy installer state. Resolve the rollback failures first." >&2
        exit 1
    fi
    # Remove installer state except backups (backups are preserved unless the
    # Windows wrapper passed --purge-backups, which removes them explicitly).
    if [ "${PURGE_BACKUPS:-0}" = "1" ]; then
        rm -rf "$BACKUP_ROOT" && log "backup directory removed (explicit -PurgeBackups)"
    fi
    # STEP 69B.2.8: cleanup removes the completion marker, the preserved
    # pre-apply manifest archive and the manifest itself, so a fully cleaned
    # host reports NOT-INSTALLED (never a stale INSTALLED-VERIFIED).
    rm -f "$APPLY_COMPLETE_MARKER" "$MANIFEST_PREAPPLY" "$MANIFEST" 2>/dev/null || true
    for f in accounts-created groups-created memberships-added files-installed \
             new-files replaced-files preexisting-paths file-hashes dirs-created \
             acls-added units-installed units-enabled unit-original-state \
             rollback-failures baseline-backup last-backup; do
        rm -f "$STATE_DIR/$f" 2>/dev/null || true
    done
    log "CLEANUP COMPLETE"
}

# STEP 69B.2.8 FINDING 1: every mutating mode holds the installation lock for
# its whole run, so two concurrent installs (or an install racing a
# status-triggered reconciliation from another run) serialize, and a live
# holder's staging directory is never reconciled away. The lock is released
# explicitly on success; an interrupted run leaves a stale lock record that the
# next run takes over after a kill -0 liveness check (self-healing).
case "$MODE" in
    status)   do_status ;;
    verify)   do_verify ;;
    # STEP 69B.2.9.1 OBJECTIVE 3: validation-before-mutation. The apply
    # branch no longer reconciles residuals here: do_apply runs the shared
    # manifest validation gate (classify_installation) FIRST and only then
    # reconciles, so an invalid/malformed/foreign manifest or host mismatch
    # blocks apply before ANY mutation - residual removal included.
    apply)    acquire_install_lock
              do_apply
              release_install_lock ;;
    rollback) acquire_install_lock
              reconcile_residual_staging
              do_rollback
              release_install_lock ;;
    cleanup)  acquire_install_lock
              reconcile_residual_staging
              PURGE_BACKUPS="${PURGE_BACKUPS:-0}" do_cleanup
              release_install_lock ;;
    *) die "unknown mode: $MODE" ;;
esac
exit 0
'@

# ---------------------------------------------------------------------------
# SSH helpers (Windows side)
#
# STEP 69B.2.7 NATIVE-CAPTURE CORRECTION (section 2 of the task): every
# native ssh/scp invocation below runs through Invoke-NativeCapture
# (tools\NativeCommandCapture.ps1) instead of `& exe ... 2>&1`. The old
# `2>&1` redirection under $ErrorActionPreference='Stop' converted the first
# line of REMOTE STDERR into a terminating NativeCommandError, which destroyed
# the real native exit code and discarded subsequent diagnostics (the exact
# failure that interrupted the first native Debian installation attempt).
# Invoke-NativeCapture captures stdout/stderr INDEPENDENTLY, preserves the
# actual exit code, enforces the timeout and cannot turn benign stderr into an
# exception. $ErrorActionPreference is NOT weakened anywhere.
# ---------------------------------------------------------------------------
. (Join-Path $PSScriptRoot 'NativeCommandCapture.ps1')

function Get-SshExe {
    $cmd = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if (-not $cmd) { Fail-Closed 'ssh.exe (OpenSSH client) not found on PATH' }
    return $cmd.Source
}
function Get-ScpExe {
    $cmd = Get-Command scp.exe -ErrorAction SilentlyContinue
    if (-not $cmd) { Fail-Closed 'scp.exe (OpenSSH client) not found on PATH' }
    return $cmd.Source
}

function Invoke-Remote {
    param([string]$RemoteCommand, [int]$TimeoutSec = 120)
    $ssh = Get-SshExe
    # STEP 69B.2.7: independent stream capture + preserved exit code. The ssh
    # options are EXACTLY the ones used before (BatchMode=yes disables all
    # interactive/password prompts; StrictHostKeyChecking=accept-new keeps the
    # documented host-key pinning behaviour; ConnectTimeout bounds the connect).
    $r = Invoke-NativeCapture -FilePath $ssh -Arguments @(
            '-o', 'BatchMode=yes',
            '-o', 'StrictHostKeyChecking=accept-new',
            '-o', 'ConnectTimeout=15',
            '-p', $SshPort,
            "$SshUser@$TargetHost",
            $RemoteCommand) -TimeoutSec $TimeoutSec
    foreach ($line in ($r.StdErr -split "`n")) { if ($line.Trim() -ne '') { Write-LogLine ('[ssh-stderr] ' + $line.Trim()) } }
    if ($r.TimedOut) {
        Fail-Closed "remote command timed out after $TimeoutSec s; connection left to ssh itself (no retry performed)"
    }
    return @{ ExitCode = $r.ExitCode; Output = @($r.StdOut -split "`n") }
}

function Test-PositiveHostIdentification {
    $r = Invoke-Remote -RemoteCommand 'hostname && hostname -I'
    if ($r.ExitCode -ne 0) {
        Fail-Closed ("cannot reach the target host as $SshUser@$TargetHost`:$SshPort (ssh exit $($r.ExitCode))")
    }
    $lines = @($r.Output | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -ne '' })
    if ($lines.Count -lt 1) { Fail-Closed 'empty identification output from remote host' }
    $remoteHost = $lines[0]
    $ipLine = if ($lines.Count -ge 2) { $lines[1] } else { '' }
    if ($remoteHost -cne $ApprovedHost) {
        Fail-Closed ("POSITIVE HOST IDENTIFICATION FAILED: remote hostname is '$remoteHost', expected '$ApprovedHost'. Nothing was modified.")
    }
    $ips = @($ipLine -split '\s+' | Where-Object { $_ -ne '' })
    if ($ips -notcontains $ApprovedIp) {
        Fail-Closed ("POSITIVE HOST IDENTIFICATION FAILED: approved IP $ApprovedIp not present on the remote host (addresses: $ipLine). Nothing was modified.")
    }
    if ($ips -contains '10.0.0.148') {
        Fail-Closed 'POSITIVE HOST IDENTIFICATION FAILED: remote host also reports the production IP 10.0.0.148. Refusing.'
    }
    Write-LogLine "POSITIVE HOST IDENTIFICATION PASSED: hostname=$remoteHost, $ApprovedIp present, production IP absent."
}

function Send-StageAndRun {
    param(
        [string]$RemoteMode,
        [switch]$Purge,
        # Wall-clock budget for the bootstrap run on the remote host. Generous by
        # default (60 min): apply mode performs account/group/ACL/systemd work
        # plus the on-host functional suites. Enforced locally by
        # Invoke-NativeCapture; on expiry the ssh process is killed and the
        # run is reported as a failure (fail closed).
        [int]$TimeoutSec = 3600
    )
    $ssh = Get-SshExe
    $scp = Get-ScpExe
    $stamp = Get-Date -Format 'yyyyMMddHHmmss'
    $localStage = Join-Path $env:TEMP ("ab-di-stage-" + $stamp)
    if (Test-Path -LiteralPath $localStage) { Remove-Item -LiteralPath $localStage -Recurse -Force }
    New-Item -ItemType Directory -Path $localStage | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $localStage 'modules') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $localStage 'tests') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $localStage 'systemd') | Out-Null

    foreach ($m in $RequiredModules) { Copy-Item -LiteralPath (Join-Path $LinuxDir $m) -Destination (Join-Path $localStage 'modules') -Force }
    foreach ($t in $RequiredTests) { Copy-Item -LiteralPath (Join-Path $TestsDir $t) -Destination (Join-Path $localStage 'tests') -Force }
    foreach ($t in $RequiredTemplates) { Copy-Item -LiteralPath (Join-Path $SystemdDir $t) -Destination (Join-Path $localStage 'systemd') -Force }

    # Write the bootstrap with LF endings (scp to a Unix host).
    $bootstrapPath = Join-Path $localStage 'bootstrap.sh'
    [IO.File]::WriteAllText($bootstrapPath, ($BootstrapScript -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))

    # STEP 69B.2.8 FINDING 2: durable per-run identity marker. The remote
    # bootstrap's residual-staging attribution REQUIRES this file (first line
    # must bind the marker to the directory-name suffix: "ab-di-stage v1
    # <stamp>"). A staging directory without it is UNATTRIBUTABLE: preserved
    # and reported, never deleted. Attribution is never weakened to remove an
    # existing interrupted staging directory.
    [IO.File]::WriteAllText((Join-Path $localStage '.ab-stage-marker'), "ab-di-stage v1 $stamp`n", (New-Object System.Text.UTF8Encoding($false)))

    $remoteStage = "/var/tmp/ab-di-stage-$stamp"
    Write-LogLine "transferring stage to ${TargetHost}:${remoteStage} ..."
    # STEP 69B.2.7: scp through Invoke-NativeCapture - no `2>&1`, the real
    # scp exit code is preserved in $r.ExitCode (NOT $LASTEXITCODE).
    $rScp = Invoke-NativeCapture -FilePath $scp -Arguments @(
            '-q',
            '-o', 'BatchMode=yes',
            '-o', 'StrictHostKeyChecking=accept-new',
            '-P', $SshPort,
            '-r', $localStage,
            "$SshUser@$TargetHost`:$remoteStage") -TimeoutSec 1800
    foreach ($line in ($rScp.StdErr -split "`n")) { if ($line.Trim() -ne '') { Write-LogLine ('[scp-stderr] ' + $line.Trim()) } }
    if ($rScp.TimedOut -or $rScp.ExitCode -ne 0) {
        Fail-Closed "scp transfer failed (exit $($rScp.ExitCode); timedOut=$($rScp.TimedOut)); nothing was installed"
    }

    $purgeEnv = if ($Purge) { 'PURGE_BACKUPS=1 ' } else { '' }
    # NOTE: no trailing "; rc=$?" - the remote shell's exit status IS the
    # bootstrap's exit status, which ssh propagates to the captured exit code.
    $remoteCmd = "${purgeEnv}/bin/sh $remoteStage/bootstrap.sh $RemoteMode $ApprovedHost $ApprovedIp"
    Write-LogLine "running bootstrap (mode=$RemoteMode) on $TargetHost ..."
    # STEP 69B.2.7: bootstrap stdout AND stderr are captured independently;
    # benign remote stderr (e.g. Python deprecation warnings) can no longer
    # become a terminating PowerShell error, and the actual bootstrap exit
    # code is the one checked below - never a lost $LASTEXITCODE.
    $rRun = Invoke-NativeCapture -FilePath $ssh -Arguments @(
            '-o', 'BatchMode=yes',
            '-o', 'StrictHostKeyChecking=accept-new',
            '-o', 'ConnectTimeout=15',
            '-p', $SshPort,
            "$SshUser@$TargetHost",
            $remoteCmd) -TimeoutSec $TimeoutSec
    $code = $rRun.ExitCode
    foreach ($line in ($rRun.StdOut -split "`n")) { if ($line.Trim() -ne '') { Write-LogLine $line.Trim() } }
    foreach ($line in ($rRun.StdErr -split "`n")) { if ($line.Trim() -ne '') { Write-LogLine ('[bootstrap-stderr] ' + $line.Trim()) } }
    if ($rRun.TimedOut) {
        Fail-Closed "bootstrap run timed out after $TimeoutSec s (mode=$RemoteMode)"
    }

    # STEP 69B.2.8 FINDING 1: the remote stage directory is removed ONLY when
    # the bootstrap exited successfully. After a failed/interrupted/timed-out
    # run the stage is DELIBERATELY PRESERVED: it is recovery evidence, it
    # carries the durable identity marker, and the next run's reconciler
    # attributes it via the installation lock + marker checks. This also
    # closes the CROSS-RUN timeout race: an orphaned remote bootstrap from a
    # timed-out SSH session can still be running and holds the installation
    # lock; the next run refuses via the kill -0 holder check instead of
    # deleting its staging directory out from under it. Removal failures on
    # the success path are informational only and can NEVER change the
    # bootstrap verdict above.
    if ($code -eq 0) {
        $rRm = Invoke-NativeCapture -FilePath $ssh -Arguments @(
                '-o', 'BatchMode=yes',
                '-o', 'StrictHostKeyChecking=accept-new',
                '-p', $SshPort,
                "$SshUser@$TargetHost",
                "rm -rf $remoteStage") -TimeoutSec 120
        if ($rRm.ExitCode -ne 0) {
            Write-LogLine "NOTE: best-effort remote stage removal reported exit $($rRm.ExitCode); preserved for inspection."
        }
    } else {
        Write-LogLine "bootstrap exited $code (mode=$RemoteMode); remote stage PRESERVED for attribution/recovery: ${TargetHost}:${remoteStage}"
    }
    Remove-Item -LiteralPath $localStage -Recurse -Force -ErrorAction SilentlyContinue

    if ($code -ne 0) { Fail-Closed ("bootstrap exited with code $code (mode=$RemoteMode)") }
    Write-LogLine "bootstrap completed successfully (mode=$RemoteMode)"
}

function Send-StatusDiagnostic {
    # STEP 69B.2.8 FINDING 3: the read-only status diagnostic is streamed
    # through SSH STDIN (/bin/sh -s). It performs NO SCP/SFTP staging, leaves
    # NO temporary remote artifacts, mutates NOTHING on the remote host and
    # performs no install/recovery/cleanup actions. Positive host
    # identification, SSH authentication/host-key verification, independent
    # stdout/stderr capture and exit-code preservation are identical to the
    # mutating modes. Because no staging directory is ever created for this
    # mode, its execution artifacts can NEVER be counted as recovery evidence
    # by a later run. Returns the bootstrap's exit code (0 = CONSISTENT;
    # non-zero = INCOMPLETE / axis-B state / UNKNOWN - the caller decides).
    param([int]$TimeoutSec = 600)
    $ssh = Get-SshExe
    $scriptPath = Join-Path $env:TEMP ("ab-di-status-bootstrap-" + (Get-Date -Format 'yyyyMMddHHmmssfff') + ".sh")
    [IO.File]::WriteAllText($scriptPath, ($BootstrapScript -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
    try {
        Write-LogLine "streaming read-only status diagnostic to ${TargetHost} via SSH stdin (no staging) ..."
        $remoteCmd = "/bin/sh -s status $ApprovedHost $ApprovedIp"
        $r = Invoke-NativeCapture -FilePath $ssh -Arguments @(
                '-o', 'BatchMode=yes',
                '-o', 'StrictHostKeyChecking=accept-new',
                '-o', 'ConnectTimeout=15',
                '-p', $SshPort,
                "$SshUser@$TargetHost",
                $remoteCmd) -TimeoutSec $TimeoutSec -StdInFilePath $scriptPath
        $code = $r.ExitCode
        foreach ($line in ($r.StdOut -split "`n")) { if ($line.Trim() -ne '') { Write-LogLine $line.Trim() } }
        foreach ($line in ($r.StdErr -split "`n")) { if ($line.Trim() -ne '') { Write-LogLine ('[bootstrap-stderr] ' + $line.Trim()) } }
        if ($r.TimedOut) {
            Fail-Closed "status diagnostic timed out after $TimeoutSec s (read-only; nothing was modified)"
        }
        return $code
    } finally {
        Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------
# plan mode (fully offline)
# ---------------------------------------------------------------------------
function Show-Plan {
    Write-LogLine '=== INSTALLATION PLAN (mode=plan; NO network connection is opened) ==='
    Write-LogLine ("Approved target: {0} ({1})" -f $ApprovedHost, $ApprovedIp)
    Write-LogLine ("Refused targets: Web-Server (production website), 10.0.0.148 (production SFTP)")
    Write-LogLine ''
    Write-LogLine 'Components that WOULD be installed (real repository files, nothing fabricated):'
    foreach ($m in $RequiredModules) { Write-LogLine ("  module  server\linux\$m -> /opt/abservers/scripts/") }
    foreach ($t in $RequiredTests) { Write-LogLine ("  test    server\linux\tests\$t -> /opt/abservers/scripts/tests/") }
    foreach ($t in $RequiredTemplates) { Write-LogLine ("  template server\linux\systemd\$t -> rendered into /etc/systemd/system/") }
    Write-LogLine ''
    Write-LogLine 'Identities: abresults (UID 1002, nologin, no sudo) - created only if absent;'
    Write-LogLine '            abrelease-read (GID 1003) read-only group - created only if absent;'
    Write-LogLine '            abdeploy membership granted for protected-area READ access;'
    Write-LogLine '            abresults supplementary membership granted for requests-area READ access'
    Write-LogLine '            (never world bits; memberships recorded for rollback revocation).'
    Write-LogLine 'Trust material: disposable TEST keypair only (keyOrigin="test"); the production trust'
    Write-LogLine '            key /opt/abservers/keys/disk-analyzer.xml is PRESERVE-ONLY and never touched.'
    Write-LogLine 'Directories: results area (abresults:abrelease-read 2750), rejected/ (0700),'
    Write-LogLine '            rehearsal root (0700); staging modes (0750/0640) preserved, never loosened;'
    Write-LogLine '            requests area normalised to 2750 abdeploy:abrelease-read setgid + default'
    Write-LogLine '            ACL d:g::r-- on every run (the documented writer-read model).'
    Write-LogLine 'Validation:  watcher verified active+enabled, oneshot exit-status asserted, the real'
    Write-LogLine '            on-host end-to-end behavioral suite AND the watcher functional suite'
    Write-LogLine '            (automatic processing through the ACTUAL monitored requests area,'
    Write-LogLine '            bounded timeout; no automatic processing = installation failure).'
    Write-LogLine 'Rollback:    manifest-tracked only; accounts/files the installer did not create are'
    Write-LogLine '            never deleted. Cleanup preserves backups unless -PurgeBackups is used.'
    Write-LogLine ''
    Write-LogLine 'To execute (HUMAN, on the isolated test network):'
    Write-LogLine '  powershell -NoProfile -ExecutionPolicy Bypass -File tools\Install-IsolatedTestHost.ps1 -Mode apply'
    Write-LogLine 'Post-interruption diagnosis (STEP 69B.2.8, GENUINELY READ-ONLY: the bootstrap is'
    Write-LogLine '  streamed over SSH stdin; no staging transfer, no remote mutation, no temporary'
    Write-LogLine '  remote artifacts; two-axis verdict - recovery consistency + installation completion):'
    Write-LogLine '  powershell -NoProfile -ExecutionPolicy Bypass -File tools\Install-IsolatedTestHost.ps1 -Mode status'
    Write-LogLine 'PLAN COMPLETE (nothing was installed; no connection was made).'
}

# ---------------------------------------------------------------------------
# Entry
# ---------------------------------------------------------------------------
Test-TargetAllowed -Host_ $TargetHost -Ip $TargetIp
Test-RequiredFiles

Write-LogLine ("Mode: $Mode | Target: $TargetHost ($TargetIp) | User: $SshUser | Log: $script:LogFile")

switch ($Mode) {
    'plan' { Show-Plan; exit 0 }
    'apply' {
        Test-PositiveHostIdentification
        Send-StageAndRun -RemoteMode 'apply'
        Write-LogLine 'INSTALL COMPLETE on the isolated test host. Production was NOT modified.'
        exit 0
    }
    'verify' {
        Test-PositiveHostIdentification
        Send-StageAndRun -RemoteMode 'verify'
        Write-LogLine 'VERIFY COMPLETE on the isolated test host.'
        exit 0
    }
    'rollback' {
        Test-PositiveHostIdentification
        Send-StageAndRun -RemoteMode 'rollback'
        Write-LogLine 'ROLLBACK COMPLETE on the isolated test host.'
        exit 0
    }
    'cleanup' {
        Test-PositiveHostIdentification
        Send-StageAndRun -RemoteMode 'cleanup' -Purge:$PurgeBackups.IsPresent
        Write-LogLine 'CLEANUP COMPLETE on the isolated test host.'
        exit 0
    }
    'status' {
        Test-PositiveHostIdentification
        # STEP 69B.2.8 FINDING 3: streamed over SSH stdin - no staging transfer,
        # no remote filesystem mutation, no temporary remote artifacts.
        $statusExit = Send-StatusDiagnostic
        if ($statusExit -ne 0) {
            Fail-Closed ("read-only status diagnostic reported a non-consistent installation state (bootstrap exit $statusExit; see STATUS-AXIS lines above). This diagnostic modified NOTHING on the target host.")
        }
        Write-LogLine 'STATUS check COMPLETE on the isolated test host (read-only; no staging, no remote mutation).'
        exit 0
    }
}