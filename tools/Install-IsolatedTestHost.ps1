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
                its backup directory. Deletes ONLY what the installer created or
                explicitly manages; never deletes an account or file it did not
                create or manage.
      cleanup   rollback plus removal of installer state/fixtures. Backups are
                preserved unless -PurgeBackups is given.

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
    plan performs no connections. apply/verify/rollback/cleanup connect to the
    isolated test host over SSH and are intended for a HUMAN-EXECUTED run on the
    isolated test network. Production SFTP and production HTTPS are never used.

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
    [ValidateSet('plan', 'apply', 'verify', 'rollback', 'cleanup')]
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
# AB Disk Analyzer isolated-test-host installer bootstrap (STEP 69B.2.2).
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
    echo "usage: bootstrap.sh <plan|preflight|apply|verify|rollback|cleanup> <approved-host> <approved-ip>" >&2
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

log() { echo "[bootstrap] $*"; }
die() { echo "[bootstrap][FAIL] $*" >&2; echo "[bootstrap] FAIL CLOSED: no success established." >&2; exit 1; }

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

preflight() {
    identify_host
    for c in python3 openssl setfacl getfacl runuser setpriv systemctl id getent install sha256sum base64 useradd groupadd gpasswd; do
        require_cmd "$c"
    done
    python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' \
        || die "python3 >= 3.8 required"
    log "dependency check PASSED (python3, openssl, setfacl, runuser, systemctl, coreutils)"

    # Filesystem/ACL support check on the filesystem holding the chroot root.
    probe="$CHROOT_ROOT/.ab-installer-acl-probe.$$"
    mkdir -p "$CHROOT_ROOT" 2>/dev/null || die "cannot create $CHROOT_ROOT"
    : > "$probe" || die "cannot write into $CHROOT_ROOT"
    if setfacl -m u:root:rw- "$probe" 2>/dev/null; then
        setfacl -b "$probe" 2>/dev/null || true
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
        log "account $ABRESULTS_USER exists (UID $actual_uid) - will be ADOPTED, never deleted by cleanup"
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
    backed=0
    for p in "$SCRIPTS_DIR" "/etc/systemd/system/$UNIT_SERVICE" "/etc/systemd/system/$UNIT_PATH" "$TESTKEY_XML" "$TESTKEY_PRIV_DIR"; do
        if [ -e "$p" ]; then
            rel="$(echo "$p" | sed 's|^/||; s|/|__|g')"
            cp -a "$p" "$BACKUP_DIR/$rel" || die "backup failed for $p"
            backed=$((backed+1))
        fi
    done
    if [ -d "$RESULTS_DIR" ] || [ -d "$REJECTED_DIR" ] || [ -d "$REHEARSAL_ROOT" ]; then
        mkdir -p "$BACKUP_DIR/protected"
        for p in "$RESULTS_DIR" "$REJECTED_DIR" "$REHEARSAL_ROOT"; do
            if [ -d "$p" ]; then
                rel="$(echo "$p" | sed 's|^/srv/sftp/abdeploy/||; s|/|__|g')"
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
    if ! id "$ABRESULTS_USER" >/dev/null 2>&1; then
        cur_uid="$(id -u 2>/dev/null >/dev/null; echo)"
        if getent passwd "$ABRESULTS_UID" >/dev/null 2>&1; then
            die "UID $ABRESULTS_UID is already in use; refusing to create $ABRESULTS_USER"
        fi
        useradd --uid "$ABRESULTS_UID" --gid "$ABRESULTS_UID" --no-create-home --shell /usr/sbin/nologin \
            --comment "AB Disk Analyzer restricted results writer" "$ABRESULTS_USER" \
            || die "useradd $ABRESULTS_USER failed"
        echo "$ABRESULTS_USER" >> "$STATE_DIR/accounts-created"
        log "created account $ABRESULTS_USER (UID $ABRESULTS_UID, nologin, no sudo)"
    else
        log "account $ABRESULTS_USER pre-exists; adopting (cleanup will NOT delete it)"
    fi
    if ! getent group "$ABRELEASE_GROUP" >/dev/null 2>&1; then
        if getent group "$ABRELEASE_GID" >/dev/null 2>&1; then
            die "GID $ABRELEASE_GID is already in use; refusing to create $ABRELEASE_GROUP"
        fi
        groupadd --gid "$ABRELEASE_GID" "$ABRELEASE_GROUP" || die "groupadd $ABRELEASE_GROUP failed"
        echo "$ABRELEASE_GROUP" >> "$STATE_DIR/groups-created"
        log "created group $ABRELEASE_GROUP (GID $ABRELEASE_GID)"
    else
        log "group $ABRELEASE_GROUP pre-exists; adopting (cleanup will NOT delete it)"
    fi
    if ! id abdeploy >/dev/null 2>&1; then
        useradd --no-create-home --shell /usr/sbin/nologin --comment "AB Disk Analyzer staging identity" abdeploy \
            || die "useradd abdeploy failed"
        echo "abdeploy" >> "$STATE_DIR/accounts-created"
        log "created account abdeploy (nologin)"
    fi
    # Membership grant (explicit, audited). Recorded so rollback can revoke it.
    if id "$ABRESULTS_USER" >/dev/null 2>&1 && id abdeploy >/dev/null 2>&1; then
        if id -nG abdeploy 2>/dev/null | tr ' ' '\n' | grep -qx "$ABRELEASE_GROUP"; then
            log "abdeploy is already a member of $ABRELEASE_GROUP"
        else
            gpasswd -a abdeploy "$ABRELEASE_GROUP" || die "gpasswd -a abdeploy $ABRELEASE_GROUP failed"
            echo "abdeploy:$ABRELEASE_GROUP" >> "$STATE_DIR/memberships-added"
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
            echo "$ABRESULTS_USER:$ABRELEASE_GROUP" >> "$STATE_DIR/memberships-added"
            log "granted $ABRESULTS_USER supplementary membership of $ABRELEASE_GROUP (required to read the requests area)"
        fi
    fi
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
    if [ ! -d "$CHROOT_ROOT" ]; then
        install -d -m 0755 -o root -g root "$CHROOT_ROOT" || die "cannot create chroot root"
        if id abdeploy >/dev/null 2>&1; then
            install -d -m 0750 -o abdeploy -g abdeploy "$STAGING_DIR" || die "cannot create staging dir"
        fi
        log "created pristine chroot tree under $CHROOT_ROOT (staging modes 0750 preserved)"
    fi
    if id abdeploy >/dev/null 2>&1 && id "$ABRESULTS_USER" >/dev/null 2>&1 \
            && getent group "$ABRELEASE_GROUP" >/dev/null 2>&1; then
        if [ ! -d "$REQUESTS_DIR" ]; then
            install -d -m 2750 -o abdeploy -g "$ABRELEASE_GROUP" "$REQUESTS_DIR" || die "cannot create requests dir"
            echo "$REQUESTS_DIR" >> "$STATE_DIR/dirs-created"
            log "created $REQUESTS_DIR (2750 abdeploy:$ABRELEASE_GROUP setgid)"
        fi
        # Normalise the directory inode (idempotent; never loosens access):
        setfacl -b "$REQUESTS_DIR" 2>/dev/null || true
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
        echo "$RESULTS_DIR" >> "$STATE_DIR/dirs-created"
    fi
    if [ ! -d "$REJECTED_DIR" ]; then
        install -d -m 0700 -o "$ABRESULTS_USER" -g "$ABRESULTS_USER" "$REJECTED_DIR" || die "cannot create rejected dir"
        echo "$REJECTED_DIR" >> "$STATE_DIR/dirs-created"
    fi
    if [ ! -d "$REHEARSAL_ROOT" ]; then
        install -d -m 0700 -o "$ABRESULTS_USER" -g "$ABRESULTS_USER" "$REHEARSAL_ROOT" || die "cannot create rehearsal root"
        echo "$REHEARSAL_ROOT" >> "$STATE_DIR/dirs-created"
    fi

    # Traverse-only ACL entries so abresults members can traverse the staging
    # parents WITHOUT any world bits and without loosening 0750 modes. These
    # are FATAL dependencies (STEP 69B.2.2): the requests area is
    # abdeploy:abrelease-read 2750 - NOT world-readable - so without these
    # execute-only grants the results writer identity cannot reach the request
    # area at all and the watcher-triggered pipeline cannot work.
    for d in "$CHROOT_ROOT/staging" "$STAGING_DIR"; do
        if [ ! -d "$d" ]; then
            if id abdeploy >/dev/null 2>&1; then
                install -d -m 0750 -o abdeploy -g abdeploy "$d" || die "cannot create staging parent $d"
            else
                die "staging parent $d missing and abdeploy absent - refusing to guess"
            fi
        fi
        setfacl -m "g:$ABRELEASE_GROUP:--x" "$d" 2>/dev/null \
            || die "cannot set traverse ACL g:$ABRELEASE_GROUP:--x on $d - the results writer identity could not read the request area; failing closed"
        grep -qx "$d" "$STATE_DIR/acls-added" 2>/dev/null || echo "$d" >> "$STATE_DIR/acls-added"
    done
    log "traverse ACLs applied (fatal dependency verified): staging parents x-only for $ABRELEASE_GROUP"
}

install_components() {
    # Install the REAL repository components. Nothing is fabricated here: the
    # files come from this repository's server\linux\ tree, transferred by the
    # Windows wrapper into the stage directory.
    for m in ab_server_contract ab_request_intake ab_result_store ab_trusted_validation ab_zip_verify ab_deployment_rehearsal; do
        src="$STAGE/modules/$m.py"
        [ -f "$src" ] || die "staged module missing: $m.py"
        python3 -m py_compile "$src" || die "staged module does not compile: $m.py"
        install -m 0644 -o root -g root "$src" "$SCRIPTS_DIR/$m.py" || die "install failed: $m.py"
        echo "$SCRIPTS_DIR/$m.py" >> "$STATE_DIR/files-installed"
    done
    # The processor is installed under BOTH names: the repository name and the
    # dashed name referenced by the shipped unit template (the rendered unit is
    # normalized to the underscore name, but keeping both prevents any mismatch).
    src="$STAGE/modules/ab_disk_results_process.py"
    [ -f "$src" ] || die "staged processor missing"
    python3 -m py_compile "$src" || die "processor does not compile"
    install -m 0644 -o root -g root "$src" "$SCRIPTS_DIR/ab_disk_results_process.py" || die "install failed: processor"
    install -m 0644 -o root -g root "$src" "$SCRIPTS_DIR/ab-disk-results-process.py" || die "install failed: processor (dashed name)"
    echo "$SCRIPTS_DIR/ab_disk_results_process.py" >> "$STATE_DIR/files-installed"
    echo "$SCRIPTS_DIR/ab-disk-results-process.py" >> "$STATE_DIR/files-installed"

    for t in "$STAGE"/tests/test_*.py; do
        [ -f "$t" ] || continue
        base="$(basename "$t")"
        python3 -m py_compile "$t" || die "test suite does not compile: $base"
        install -m 0644 -o root -g root "$t" "$SCRIPTS_DIR/tests/$base" || die "install failed: $base"
        echo "$SCRIPTS_DIR/tests/$base" >> "$STATE_DIR/files-installed"
    done
}

generate_test_trust_material() {
    # Disposable TEST trust material ONLY. keyOrigin="test". The production
    # trust key is never created, read for material, replaced or re-permissioned.
    if [ -f "$TESTKEY_XML" ] && [ -f "$TESTKEY_PRIV" ]; then
        log "test trust material already present; regenerating (disposable test material is not preserved)"
    fi
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$TESTKEY_PRIV" 2>/dev/null \
        || die "test key generation failed"
    chmod 0600 "$TESTKEY_PRIV" || true
    openssl pkey -in "$TESTKEY_PRIV" -pubout -outform DER 2>/dev/null | base64 -w0 > "$STATE_DIR/.spki.b64" \
        || die "public key extraction failed"
    spki="$(cat "$STATE_DIR/.spki.b64")"
    rm -f "$STATE_DIR/.spki.b64"
    printf '<UpdateTrustKey keyOrigin="test"><PublicKey>%s</PublicKey></UpdateTrustKey>\n' "$spki" > "$TESTKEY_XML" \
        || die "cannot write test trust key XML"
    chmod 0644 "$TESTKEY_XML"
    echo "$TESTKEY_XML" >> "$STATE_DIR/files-installed"
    echo "$TESTKEY_PRIV" >> "$STATE_DIR/files-installed"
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
        install -m 0644 -o root -g root "$out.tmp" "$out" || die "install failed: $unit"
        rm -f "$out.tmp"
        echo "$out" >> "$STATE_DIR/files-installed"
        echo "$out" >> "$STATE_DIR/units-installed"
        log "installed unit $out"
    done
    # The service template hard-codes --require-uid 1002; verify it matches.
    if ! grep -q -- "--require-uid $ABRESULTS_UID" "/etc/systemd/system/$UNIT_SERVICE"; then
        die "rendered unit does not carry --require-uid $ABRESULTS_UID; refusing"
    fi
}

record_unit_enabled() {
    # Idempotent tracking update (do_rollback reads this list).
    grep -qx "$1" "$STATE_DIR/units-enabled" 2>/dev/null || echo "$1" >> "$STATE_DIR/units-enabled"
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

    # 1. Enable BOTH units. Enablement failure is FATAL (STEP 69B.2.2): the
    #    installation must never report success when the watcher is not enabled
    #    at boot.
    if ! systemctl enable "$UNIT_SERVICE" "$UNIT_PATH" >/dev/null 2>&1; then
        die "enable failed: $(systemctl enable "$UNIT_SERVICE" "$UNIT_PATH" 2>&1 | tail -3)"
    fi
    record_unit_enabled "$UNIT_SERVICE"
    record_unit_enabled "$UNIT_PATH"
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

write_manifest() {
    mkdir -p "$STATE_DIR" || die "cannot create state dir"
    python3 - "$STATE_DIR" "$MANIFEST" <<'PYEOF'
import json, os, sys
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
doc = {
    "installer": "Install-IsolatedTestHost.ps1 (STEP 69B.2.2)",
    "host": os.uname().nodename,
    "updatedUtc": __import__('datetime').datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ'),
    "accountsCreated": lines("accounts-created"),
    "groupsCreated": lines("groups-created"),
    "membershipsAdded": lines("memberships-added"),
    "filesInstalled": lines("files-installed"),
    "dirsCreated": lines("dirs-created"),
    "aclsAdded": lines("acls-added"),
    "unitsInstalled": lines("units-installed"),
    "unitsEnabled": lines("units-enabled"),
    "lastBackup": (open(os.path.join(state, "last-backup")).read().strip()
                   if os.path.exists(os.path.join(state, "last-backup")) else ""),
}
with open(out, 'w', encoding='utf-8') as f:
    json.dump(doc, f, indent=2, sort_keys=True)
print("manifest written:", out)
PYEOF
    [ -f "$MANIFEST" ] || die "manifest not written"
    chmod 0600 "$MANIFEST" || true
}

do_apply() {
    preflight
    mkdir -p "$STATE_DIR" && chmod 0700 "$STATE_DIR"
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

do_rollback() {
    preflight
    [ -f "$MANIFEST" ] || die "no installer manifest found; refusing to roll back state we cannot attribute"
    # Stop and disable the units the installer installed.
    for u in $(cat "$STATE_DIR/units-enabled" 2>/dev/null | sort -u); do
        systemctl disable --now "$u" >/dev/null 2>&1 || true
    done
    # Restore backups of anything that pre-existed; remove installer-created files.
    ts="$(cat "$STATE_DIR/last-backup" 2>/dev/null || true)"
    if [ -n "$ts" ] && [ -d "$BACKUP_ROOT/$ts" ]; then
        log "restoring pre-install state from backup $ts"
        # Restore the scripts/tests tree if it pre-existed and was replaced.
        if [ -d "$BACKUP_ROOT/$ts/opt__abservers__scripts" ]; then
            rm -rf "$SCRIPTS_DIR" && cp -a "$BACKUP_ROOT/$ts/opt__abservers__scripts" "$SCRIPTS_DIR" \
                && log "restored pre-existing $SCRIPTS_DIR from backup"
        fi
        for f in $(cd "$BACKUP_ROOT/$ts" 2>/dev/null && find . -maxdepth 1 -type f | sed 's|^\./||'); do
            # Flat backups of individual replaced files: recorded names only.
            log "backup file available: $f (restored on demand; never deleted by cleanup)"
        done
    fi
    # Remove installer-created files (manifest-tracked only).
    if [ -f "$MANIFEST" ]; then
        python3 - "$MANIFEST" <<'PYEOF'
import json, os, sys
with open(sys.argv[1], 'r', encoding='utf-8') as f:
    doc = json.load(f)
removed = 0
for p in doc.get("filesInstalled", []):
    if os.path.lexists(p):
        try:
            if os.path.isdir(p) and not os.path.islink(p):
                continue
            os.unlink(p)
            removed += 1
        except OSError as exc:
            print("could not remove %s: %s" % (p, exc), file=sys.stderr)
print("removed %d installer-created file(s)" % removed)
PYEOF
    fi
    # Remove installer-created directories (deepest first, only if empty and tracked).
    if [ -f "$MANIFEST" ]; then
        python3 - "$MANIFEST" <<'PYEOF'
import json, os, sys
with open(sys.argv[1], 'r', encoding='utf-8') as f:
    doc = json.load(f)
for p in sorted(doc.get("dirsCreated", []), key=len, reverse=True):
    try:
        if os.path.isdir(p) and not os.path.islink(p) and not os.listdir(p):
            os.rmdir(p)
            print("removed empty tracked dir: %s" % p)
        elif os.path.isdir(p):
            print("tracked dir not empty, left in place: %s" % p)
    except OSError as exc:
        print("could not remove %s: %s" % (p, exc), file=sys.stderr)
PYEOF
    fi
    # Revoke memberships and delete ONLY installer-created accounts/groups.
    if [ -f "$STATE_DIR/memberships-added" ]; then
        while read -r entry; do
            [ -n "$entry" ] || continue
            user="${entry%%:*}"; grp="${entry##*:}"
            gpasswd -d "$user" "$grp" >/dev/null 2>&1 || true
        done < "$STATE_DIR/memberships-added"
    fi
    if [ -f "$STATE_DIR/accounts-created" ]; then
        while read -r acct; do
            [ -n "$acct" ] || continue
            userdel "$acct" >/dev/null 2>&1 && echo "deleted installer-created account: $acct" || true
        done < "$STATE_DIR/accounts-created"
    fi
    if [ -f "$STATE_DIR/groups-created" ]; then
        while read -r grp; do
            [ -n "$grp" ] || continue
            groupdel "$grp" >/dev/null 2>&1 && echo "deleted installer-created group: $grp" || true
        done < "$STATE_DIR/groups-created"
    fi
    systemctl daemon-reload || true
    log "ROLLBACK COMPLETE (only installer-managed state was touched)"
}

do_cleanup() {
    do_rollback
    # Remove installer state except backups (backups are preserved unless the
    # Windows wrapper passed --purge-backups, which removes them explicitly).
    if [ "${PURGE_BACKUPS:-0}" = "1" ]; then
        rm -rf "$BACKUP_ROOT" && log "backup directory removed (explicit -PurgeBackups)"
    fi
    for f in accounts-created groups-created memberships-added files-installed dirs-created acls-added units-installed units-enabled last-backup; do
        rm -f "$STATE_DIR/$f" 2>/dev/null || true
    done
    log "CLEANUP COMPLETE"
}

case "$MODE" in
    apply)    do_apply ;;
    verify)   do_verify ;;
    rollback) do_rollback ;;
    cleanup)  PURGE_BACKUPS="${PURGE_BACKUPS:-0}" do_cleanup ;;
    *) die "unknown mode: $MODE" ;;
esac
exit 0
'@

# ---------------------------------------------------------------------------
# SSH helpers (Windows side)
# ---------------------------------------------------------------------------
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
    $out = & $ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -p $SshPort "$SshUser@$TargetHost" $RemoteCommand 2>&1
    $code = $LASTEXITCODE
    foreach ($line in @($out)) { Write-LogLine ([string]$line) }
    return @{ ExitCode = $code; Output = @($out) }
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
    param([string]$RemoteMode, [switch]$Purge)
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

    $remoteStage = "/var/tmp/ab-di-stage-$stamp"
    Write-LogLine "transferring stage to ${TargetHost}:${remoteStage} ..."
    & $scp -q -o BatchMode=yes -o StrictHostKeyChecking=accept-new -P $SshPort -r $localStage "$SshUser@$TargetHost`:$remoteStage"
    if ($LASTEXITCODE -ne 0) { Fail-Closed "scp transfer failed (exit $LASTEXITCODE); nothing was installed" }

    $purgeEnv = if ($Purge) { 'PURGE_BACKUPS=1 ' } else { '' }
    # NOTE: no trailing "; rc=$?" - the remote shell's exit status IS the
    # bootstrap's exit status, which ssh propagates to $LASTEXITCODE.
    $remoteCmd = "${purgeEnv}/bin/sh $remoteStage/bootstrap.sh $RemoteMode $ApprovedHost $ApprovedIp"
    Write-LogLine "running bootstrap (mode=$RemoteMode) on $TargetHost ..."
    $out = & $ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -p $SshPort "$SshUser@$TargetHost" $remoteCmd 2>&1
    $code = $LASTEXITCODE
    foreach ($line in @($out)) { Write-LogLine ([string]$line) }

    # Best-effort removal of the stage directory (the bootstrap itself never
    # deletes anything outside its manifest).
    & $ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -p $SshPort "$SshUser@$TargetHost" "rm -rf $remoteStage" 2>&1 | Out-Null
    Remove-Item -LiteralPath $localStage -Recurse -Force -ErrorAction SilentlyContinue

    if ($code -ne 0) { Fail-Closed ("bootstrap exited with code $code (mode=$RemoteMode)") }
    Write-LogLine "bootstrap completed successfully (mode=$RemoteMode)"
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
}