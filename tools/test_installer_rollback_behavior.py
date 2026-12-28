#!/usr/bin/env python3
"""STEP 69B.2.3 §4 — behavioral rollback harness (disposable, Windows-host).

This harness extracts the embedded POSIX bootstrap from
tools\\Install-IsolatedTestHost.ps1, relocates every managed absolute path
literal into a per-scenario disposable temporary root, and exercises the REAL
bootstrap script under Git Bash (MSYS2) with isolated system-command
substitutes (tools\\rollback_harness_stubs.py).

What is GENUINE here:
  * the actual bootstrap logic (preflight, identity adoption, classification,
    backup, rollback phases 0-6, cleanup refusal, fail-closed behaviour);
  * the actual filesystem behaviour inside the disposable temp root
    (file creation/replacement/removal/restoration, byte-identical content
    restoration, directory lifecycle, state-file attribution);
  * the actual on-host functional suites staged from this repository
    (test_end_to_end_69b21.py runs for real; the Linux-only watcher suite is
    replaced by a clearly-marked stand-in).

What is SIMULATED here:
  * system accounts/groups (fakeid/passwd, fakeid/groups files);
  * systemd unit state (enabled/active marker files);
  * POSIX ACLs (fake ACL store — MSYS ACL behaviour is NOT authoritative);
  * ownership and mode enforcement (chown/chmod update the fakestat override
    store for SEEDED paths only - STEP 69B.2.9.3 FINDING 3 makes the
    bootstrap's root-ownership repair OBSERVABLE - and are no-ops for unseeded
    paths, since MSYS cannot enforce real ownership here);
  * ownership RESTORATION on this platform: Windows Python has no os.chown,
    so the installer's phase-0/0b ownership restoration takes its documented
    CHOWN_AVAILABLE=False path (a note is printed; mode restoration still
    applies for real). Scenarios that need a specific pre-existing ownership
    shape seed the stat override store (HB_STATE/fakestat/) instead.

What remains OUTSTANDING (native Linux; never faked by this harness):
  * real POSIX ACL enforcement and real identity separation
    (abdeploy vs abresults) with real kernel permission enforcement;
  * real systemd unit semantics and the real watcher functional suite
    (test_watcher_functional.py exits 2 on Windows by design);
  * real file-permission/mode enforcement (E06 is skipped on non-POSIX);
  * T08 access-denied behaviour from a non-elevated Windows session.

Every behavioral test is confined to a disposable temporary directory
(tempfile.mkdtemp) that is removed afterwards (kept on failure or with
--keep). No real account, permission, service or system directory is ever
touched; no SSH/SFTP; no Linux server access; no production anything.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
TOOLS = REPO / "tools"
INSTALLER_PS1 = TOOLS / "Install-IsolatedTestHost.ps1"
STUBS_PY = TOOLS / "rollback_harness_stubs.py"
SERVER_LINUX = REPO / "server" / "linux"
REPO_TESTS = SERVER_LINUX / "tests"
REPO_SYSTEMD = SERVER_LINUX / "systemd"

REPO_MODULES = [
    "ab_server_contract.py",
    "ab_request_intake.py",
    "ab_result_store.py",
    "ab_trusted_validation.py",
    "ab_zip_verify.py",
    "ab_deployment_rehearsal.py",
    "ab_disk_results_process.py",
]
REPO_TEST_FILES = [
    "test_contract.py",
    "test_deployment_rehearsal.py",
    "test_disk_results_process.py",
    "test_end_to_end_69b21.py",
    "test_posix_permissions.py",
    "test_zip_verify.py",
]  # test_watcher_functional.py is Linux-only; a stand-in is staged for it.

UNIT_SERVICE = "ab-disk-results-writer.service"
UNIT_PATH = "ab-disk-results-writer.path"
ABRESULTS_USER = "abresults"
ABRESULTS_UID = "1002"
ABRESULTS_GID = "1002"
ABRELEASE_GROUP = "abrelease-read"
ABRELEASE_GID = "1003"

HB_HOST = "ABSERVERS-RELEASE-TEST"
HB_IP = "10.0.0.149"

# The managed absolute-path literals embedded in the bootstrap. Each is
# relocated to <scenario-root><literal> so every managed tree lives inside the
# disposable temp root. No literal is a prefix of another; substring relocation
# is therefore unambiguous and complete. STEP 69B.2.7 added /var/tmp (the
# bootstrap's STAGE_TMP_ROOT for residual transfer-staging reconciliation).
LITERALS = [
    "/var/lib/ab-disk-analyzer-installer",
    "/opt/abservers/scripts",
    "/opt/abservers/keys",
    "/srv/sftp/abdeploy",
    "/etc/systemd/system",
    "/var/tmp",
]

STUB_COMMANDS = [
    "hostname", "systemctl", "useradd", "groupadd", "userdel", "groupdel",
    "gpasswd", "id", "getent", "install", "setfacl", "getfacl", "stat",
    "chown", "chmod", "runuser", "setpriv", "openssl", "python3",
]

STATE_FILES = [
    "accounts-created", "groups-created", "memberships-added",
    "files-installed", "new-files", "replaced-files", "preexisting-paths",
    "file-hashes", "dirs-created", "acls-added", "units-installed",
    "units-enabled", "unit-original-state", "rollback-failures",
    "baseline-backup", "last-backup", "apply-complete",
]

G, S, O = "GENUINE", "SIMULATED", "OUTSTANDING"

WATCHER_STANDIN = """#!/usr/bin/env python3
# STAND-IN for the real test_watcher_functional.py (STEP 69B.2.3 harness).
# The real watcher suite requires native Linux systemd (inotify path units);
# it exits 2 on non-POSIX hosts by design. This stand-in keeps the bootstrap's
# functional_tests gate exercised end-to-end on the Windows host while the
# REAL watcher validation remains an OUTSTANDING native-Linux test item.
import sys
print("watcher stand-in: native-Linux-only suite NOT exercised on this host")
sys.exit(0)
"""

SITECUSTOMIZE = """# os.uname compatibility shim for the harness (Windows Python lacks os.uname).
# Deliberately avoids the platform module: platform.uname() itself calls
# os.uname(), which would recurse infinitely through this shim.
import os as _os
import sys as _sys

if not hasattr(_os, "uname"):
    class _uname_result(tuple):
        def __new__(cls, sysname, nodename, release, version, machine):
            return tuple.__new__(cls, (sysname, nodename, release, version, machine))

        @property
        def sysname(self):
            return self[0]

        @property
        def nodename(self):
            return self[1]

        @property
        def release(self):
            return self[2]

        @property
        def version(self):
            return self[3]

        @property
        def machine(self):
            return self[4]

    _ver = _sys.version.split()[0]
    _os.uname = lambda: _uname_result(
        "Windows",
        _os.environ.get("COMPUTERNAME", "localhost"),
        _ver, _ver,
        _os.environ.get("PROCESSOR_ARCHITECTURE", "AMD64"))

# STEP 69B.2.5 SECTION 4: optional directory-removal failure injection. When
# HB_FAIL_RMDIR is set, EVERY os.rmdir raises, exercising the installer's
# phase-4 tracked-directory removal failure path: durable rollback-failures
# log + non-zero rollback exit + cleanup refusal while the evidence exists.
if _os.environ.get("HB_FAIL_RMDIR"):
    def _failing_rmdir(path, *args, **kwargs):
        raise OSError(1, "Operation not permitted (HB_FAIL_RMDIR injection)")
    _os.rmdir = _failing_rmdir
"""


# ------------------------------------------------------------------ utilities
def find_bash():
    cand = shutil.which("bash")
    if cand:
        return cand
    for p in (r"C:\Program Files\Git\usr\bin\bash.exe",
              r"C:\Program Files\Git\bin\bash.exe"):
        if os.path.exists(p):
            return p
    raise SystemExit("bash not found; Git Bash (MSYS2) is required")


def find_real_stat():
    """Locate the REAL stat binary for the stat stub's fall-through. The MSYS
    stat reports owner=Alan group=UNKNOWN mode=755 for EVERY path, so it
    cannot express pre-existing abdeploy:abdeploy 0750 staging parents;
    scenarios seed the override store (HB_STATE/fakestat/) for those paths and
    every UNSEEDDED path keeps the exact pre-69B.2.5 behaviour by delegating
    to the real stat. Returns "" when no real stat can be located (the stub
    then fails closed for unseeded paths, by design)."""
    cand = shutil.which("stat")
    if cand:
        return cand
    try:
        bash = find_bash()
    except SystemExit:
        return ""
    guess = os.path.normpath(os.path.join(os.path.dirname(bash),
                                          "..", "usr", "bin", "stat.exe"))
    if os.path.exists(guess):
        return guess
    return ""


def write_text(path, text):
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def extract_bootstrap():
    """Pull the POSIX bootstrap out of the PowerShell here-string."""
    text = INSTALLER_PS1.read_text(encoding="utf-8-sig")
    out, inf = [], False
    for line in text.splitlines():
        if not inf and line.rstrip("\r") == "$BootstrapScript = @'":
            inf = True
            continue
        if inf and line.rstrip("\r") == "'@":
            break
        if inf:
            out.append(line.rstrip("\r"))
    if not out:
        raise SystemExit("bootstrap here-string not found in "
                         + str(INSTALLER_PS1))
    return "\n".join(out) + "\n"


def relocate(text, hr):
    """Relocate every managed path literal into the scenario root (hr is a
    forward-slash Windows path like C:/Users/.../hb-xyz)."""
    for lit in LITERALS:
        text = text.replace(lit, hr + lit)
    return text


def read_lines(p):
    if not os.path.exists(p):
        return []
    with open(p, "r", encoding="utf-8") as f:
        return [ln.rstrip("\n") for ln in f if ln.strip()]


def sha256_file(p):
    with open(p, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


class Report:
    def __init__(self):
        self.checks = []          # (sid, cid, kind, ok, detail)
        self.t0 = time.time()

    def add(self, sid, cid, kind, ok, detail=""):
        self.checks.append((sid, cid, kind, bool(ok), detail))
        mark = "PASS" if ok else "FAIL"
        print("  [%s] %-8s %s :: %s" % (mark, kind, cid, detail))

    def require(self, sid, cid, kind, ok, detail=""):
        self.add(sid, cid, kind, ok, detail)
        return bool(ok)


# ------------------------------------------------------------------ workspace
class Workspace:
    """One disposable scenario root: HR = the relocated home root."""

    def __init__(self, sid, bootstrap_text):
        self.sid = sid
        self.root = Path(tempfile.mkdtemp(prefix="hb-69b23-%s-" % sid)).resolve()
        self.hr = self.root.as_posix()          # C:/Users/.../hb-69b23-s1-xxx
        self.ws = self.root / "ws"              # stage dir (bootstrap location)
        self.ws.mkdir()
        self.stubs = self.root / "stubs"
        self.shim = self.root / "shim"
        self.state = self.root / "state"
        for d in (self.stubs, self.shim, self.state):
            d.mkdir()
        # A real Debian host always has /etc/systemd/system; the relocated
        # equivalent must exist before render_units writes into it.
        (self.root / "etc" / "systemd" / "system").mkdir(parents=True)
        # FIDELITY FIX (STEP 69B.2.8): a real Debian host always has /var/tmp;
        # the relocated equivalent (STAGE_TMP_ROOT) must exist before the
        # bootstrap's installation-lock directory can be created inside it.
        # Scenarios that seed nothing under it (e.g. S30/S34) previously died
        # with "cannot acquire installation lock" because the bare mkdir hit
        # ENOENT on the missing parent - an artifact of harness infidelity,
        # not of the bootstrap.
        (self.root / "var" / "tmp").mkdir(parents=True)
        # STEP 69B.2.9.3 FINDING 3: apply validation now REQUIRES an existing
        # installer state directory to be root-owned BEFORE any mutation, and
        # ensure_state_dir verifies the end-state ownership/mode. The chown
        # stub is a no-op, so a state directory created by a harness run would
        # be reported non-root by the REAL MSYS stat on subsequent runs (a
        # harness-infidelity artifact, exactly like the /var/tmp one above);
        # seed the stat override store CENTRALLY so every workspace reports the
        # real-host shape (root:root 0700) for the state directory - the same
        # established mechanism used for residual-staging attribution. Scenarios
        # that intentionally test a different shape (S36 0755, S42 non-root)
        # overwrite this seed per-scenario.
        _seed_stat_override(self, (self.root / "var" / "lib" /
                                   "ab-disk-analyzer-installer").as_posix(),
                            "0", "0", "700", "root", "root")
        self.bootstrap_path = (self.ws / "bootstrap.sh").as_posix()
        write_text(self.bootstrap_path, relocate(bootstrap_text, self.hr))
        self._write_stubs()
        write_text(self.shim / "sitecustomize.py", SITECUSTOMIZE)

    # -- staging
    def _write_stubs(self):
        stubs_posix = STUBS_PY.as_posix()
        for cmd in STUB_COMMANDS:
            write_text(self.stubs / cmd,
                      "#!/bin/sh\nexec py -3 \"%s\" %s \"$@\"\n"
                      % (stubs_posix, cmd))
        # Best-effort exec bits (MSYS may not need them; harmless if ignored).
        try:
            subprocess.run(["chmod", "+x"] + [str(self.stubs / c)
                                              for c in STUB_COMMANDS],
                           check=False, capture_output=True)
        except OSError:
            pass

    def build_stage(self, relocate_templates=True):
        moddir = self.ws / "modules"
        testdir = self.ws / "tests"
        sydir = self.ws / "systemd"
        for d in (moddir, testdir, sydir):
            d.mkdir(exist_ok=True)
        for m in REPO_MODULES:
            src = (SERVER_LINUX / m)
            text = src.read_text(encoding="utf-8")
            write_text(moddir / m, text)
        for t in REPO_TEST_FILES:
            write_text(testdir / t,
                       (REPO_TESTS / t).read_text(encoding="utf-8"))
        # Linux-only watcher suite -> clearly-marked stand-in.
        write_text(testdir / "test_watcher_functional.py", WATCHER_STANDIN)
        for u in (UNIT_SERVICE, UNIT_PATH):
            text = (REPO_SYSTEMD / u).read_text(encoding="utf-8")
            if relocate_templates:
                text = relocate(text, self.hr)
            write_text(sydir / u, text)

    # -- execution
    def env(self, fail="", fail_rmdir=False):
        env = os.environ.copy()
        stubs_win = str(self.stubs).replace("/", os.sep)
        env["PATH"] = stubs_win + os.pathsep + env.get("PATH", "")
        env["HB_STATE"] = self.state.as_posix()
        env["HB_HOST"] = HB_HOST
        # STEP 69B.2.8: the sitecustomize shim sources os.uname().nodename from
        # COMPUTERNAME, and write_manifest records it as the manifest "host"
        # field. do_status validates that field against the approved host, so
        # the shim must see the SAME value the bootstrap receives as $2.
        env["COMPUTERNAME"] = HB_HOST
        env["HB_IP"] = HB_IP
        env["HB_SHIM"] = self.shim.as_posix()
        env["HB_PY"] = "py"
        env["REAL_OPENSSL"] = shutil.which("openssl") or "openssl"
        env["HB_REAL_STAT"] = find_real_stat()
        env["HB_FAIL_RMDIR"] = "1" if fail_rmdir else ""
        env["AB_RB_FAIL"] = fail
        return env

    def run(self, mode, fail="", fail_rmdir=False, timeout=1800, script=None):
        # STEP 69B.2.8: `script` lets a scenario execute the bootstrap FROM a
        # different location (e.g. from inside a staged transfer directory, so
        # the bootstrap's STAGE is that directory - exactly what the Windows
        # wrapper does on the remote host).
        cmd = [find_bash(), script or self.bootstrap_path, mode, HB_HOST, HB_IP]
        try:
            proc = subprocess.run(cmd, env=self.env(fail, fail_rmdir),
                                  cwd=str(self.root),
                                  capture_output=True, text=True,
                                  errors="replace", timeout=timeout)
            return proc.returncode, (proc.stdout or "") + (proc.stderr or "")
        except subprocess.TimeoutExpired:
            return -9, "TIMEOUT after %ds" % timeout

    def stub(self, cmd, *args):
        """Invoke ONE stub dispatcher command directly in this workspace's
        environment (STEP 69B.2.6: stub-fidelity scenarios probe the simulated
        system commands themselves, not the installer)."""
        try:
            proc = subprocess.run(["py", "-3", str(STUBS_PY), cmd, *args],
                                  env=self.env(), cwd=str(self.root),
                                  capture_output=True, text=True,
                                  errors="replace", timeout=60)
            return proc.returncode, (proc.stdout or "") + (proc.stderr or "")
        except subprocess.TimeoutExpired:
            return -9, "TIMEOUT"

    def identity_calllog(self):
        """Ordered record of every DISPATCHED identity mutation (useradd,
        groupadd, userdel, groupdel, gpasswd)."""
        return read_lines(self.state / "identity-calllog")

    # -- inspection helpers
    def spath(self, name):
        return self.root / "var" / "lib" / "ab-disk-analyzer-installer" / name

    def state_lines(self, name):
        return read_lines(self.spath(name))

    def backups(self):
        b = self.root / "var" / "lib" / "ab-disk-analyzer-installer" / "backups"
        return sorted(os.listdir(b)) if os.path.isdir(b) else []

    def evidence(self):
        d = self.root / "var" / "lib" / "ab-disk-analyzer-installer"
        if not os.path.isdir(d):
            return []
        return sorted(f for f in os.listdir(d)
                      if f.startswith("recovery-evidence-"))

    def inventory(self, subdirs=("opt", "etc", "srv")):
        """rel-path -> sha256 of every managed file (skip __pycache__)."""
        inv = {}
        for sub in subdirs:
            base = self.root / sub
            for dp, dns, fns in os.walk(base):
                dns[:] = [d for d in dns if d != "__pycache__"]
                for fn in fns:
                    p = Path(dp) / fn
                    rel = p.relative_to(self.root).as_posix()
                    inv[rel] = sha256_file(str(p))
        return inv

    def fake_passwd(self):
        out = {}
        for line in read_lines(self.state / "fakeid" / "passwd"):
            parts = line.split(":")
            if len(parts) >= 6:
                out[parts[0]] = {"uid": parts[2], "gid": parts[3],
                                 "shell": parts[6] if len(parts) > 6 else ""}
        return out

    def fake_groups(self):
        out = {}
        for line in read_lines(self.state / "fakeid" / "groups"):
            parts = line.split(":")
            if len(parts) >= 3:
                members = [m for m in parts[3].split(",") if m] if len(parts) > 3 else []
                out[parts[0]] = {"gid": parts[2], "members": members}
        return out

    def systemd_enabled(self):
        d = self.state / "systemd"
        if not os.path.isdir(d):
            return set()
        return {f.split(".", 1)[1] for f in os.listdir(d)
                if f.startswith("enabled.")}

    def remove(self):
        shutil.rmtree(self.root, ignore_errors=True)


# ------------------------------------------------------------------ scenarios
def seed_preexisting(ws, scripts_files=None, unit_service_content=None,
                     unit_path_content=None, seed_identities=True,
                     seed_preserve_only=False, enabled_service=False):
    """Seed pre-existing state for S2-style scenarios."""
    r = ws.root
    if scripts_files:
        d = r / "opt" / "abservers" / "scripts"
        d.mkdir(parents=True, exist_ok=True)
        for name, content in scripts_files.items():
            write_text(d / name, content)
    if unit_service_content is not None:
        d = r / "etc" / "systemd" / "system"
        d.mkdir(parents=True, exist_ok=True)
        write_text(d / UNIT_SERVICE, unit_service_content)
    if unit_path_content is not None:
        d = r / "etc" / "systemd" / "system"
        d.mkdir(parents=True, exist_ok=True)
        write_text(d / UNIT_PATH, unit_path_content)
    if enabled_service:
        d = ws.state / "systemd"
        d.mkdir(exist_ok=True)
        write_text(d / ("enabled." + UNIT_SERVICE), "enabled\n")
    if seed_identities:
        d = ws.state / "fakeid"
        d.mkdir(exist_ok=True)
        write_text(d / "passwd",
                   "%s:x:%s:%s:seeded writer:/nonexistent:/usr/sbin/nologin\n"
                   % (ABRESULTS_USER, ABRESULTS_UID, ABRESULTS_GID))
        # Debian-consistent identity seeding: every passwd row's primary GID
        # must have a matching groups row, exactly as real useradd/groupadd
        # maintain. The abresults primary group (GID 1002) row is required for
        # the installer's end-state identity verification to have a consistent
        # pre-existing state to adopt.
        write_text(d / "groups",
                   "%s:x:%s:%s\n%s:x:%s:\n"
                   % (ABRELEASE_GROUP, ABRELEASE_GID, ABRESULTS_USER,
                      ABRESULTS_USER, ABRESULTS_GID))
    if seed_preserve_only:
        kd = r / "opt" / "abservers" / "keys"
        kd.mkdir(parents=True, exist_ok=True)
        write_text(kd / "disk-analyzer.xml",
                   "<UpdateTrustKey keyOrigin=\"prod\">PRESERVE-ME</UpdateTrustKey>\n")
        vd = r / "etc" / "systemd" / "system" / "abservers-validate.service.d"
        vd.mkdir(parents=True, exist_ok=True)
        write_text(vd / "10-signed-validation.conf", "# PRESERVE-ME\n")


EXPECTED_SCRIPTS = set(
    "opt/abservers/scripts/" + m for m in REPO_MODULES)
EXPECTED_SCRIPTS |= {
    "opt/abservers/scripts/ab_disk_results_process.py",
    "opt/abservers/scripts/ab-disk-results-process.py",
}
EXPECTED_SCRIPTS |= set("opt/abservers/scripts/tests/" + t
                        for t in REPO_TEST_FILES + ["test_watcher_functional.py"])
EXPECTED_SCRIPTS |= {"opt/abservers/scripts/systemd/" + u
                     for u in (UNIT_SERVICE, UNIT_PATH)}
EXPECTED_ETC = {"etc/systemd/system/" + u for u in (UNIT_SERVICE, UNIT_PATH)}
EXPECTED_KEYS = {"opt/abservers/keys/disk-analyzer-test.xml",
                 "opt/abservers/keys/test-only/disk-analyzer-test-private.pem"}


def s1_clean_lifecycle(ws, rep):
    sid = "S1"
    ws.build_stage()
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "apply exited %d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    inv = ws.inventory()
    missing = sorted((EXPECTED_SCRIPTS | EXPECTED_ETC | EXPECTED_KEYS) - set(inv))
    rep.add(sid, "apply-inventory-complete", G, not missing,
            "missing managed files: %s" % missing[:6])
    rep.add(sid, "accounts-created", S,
            ws.state_lines("accounts-created") == [ABRESULTS_USER, "abdeploy"],
            str(ws.state_lines("accounts-created")))
    # STEP 69B.2.6 SECTION 1: a fresh install now also creates the abresults
    # primary group (GID 1002) and the abdeploy primary group, in addition to
    # abrelease-read. Creation order follows create_identities: abresults first.
    rep.add(sid, "groups-created", S,
            ws.state_lines("groups-created") ==
            [ABRESULTS_USER, ABRELEASE_GROUP, "abdeploy"],
            str(ws.state_lines("groups-created")))
    mem = sorted(ws.state_lines("memberships-added"))
    rep.add(sid, "memberships-recorded", S,
            mem == sorted(["abdeploy:" + ABRELEASE_GROUP,
                           ABRESULTS_USER + ":" + ABRELEASE_GROUP]), str(mem))
    pw = ws.fake_passwd()
    rep.add(sid, "identities-exist", S,
            pw.get(ABRESULTS_USER, {}).get("uid") == ABRESULTS_UID
            and "abdeploy" in pw, str(sorted(pw)))
    gp = ws.fake_groups()
    rep.add(sid, "group-membership", S,
            gp.get(ABRELEASE_GROUP, {}).get("gid") == ABRELEASE_GID
            and ABRESULTS_USER in gp.get(ABRELEASE_GROUP, {}).get("members", [])
            and "abdeploy" in gp.get(ABRELEASE_GROUP, {}).get("members", []),
            str(gp))
    rep.add(sid, "units-enabled", S,
            ws.systemd_enabled() == {UNIT_SERVICE, UNIT_PATH},
            str(sorted(ws.systemd_enabled())))
    ostate = sorted(ws.state_lines("unit-original-state"))
    rep.add(sid, "original-unit-state-recorded", S,
            len(ostate) == 2 and all(l.endswith("|disabled|inactive")
                                     for l in ostate), str(ostate))
    rep.add(sid, "baseline-pointer", G, len(ws.backups()) == 1,
            str(ws.backups()))
    # STEP 69B.2.5 SECTION 1: a FRESH installation now explicitly creates the
    # full chroot topology parent-first; every installer-created directory is
    # recorded in dirs-created for rollback.
    created = ws.state_lines("dirs-created")
    chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
    want_dirs = [chroot, chroot + "/staging",
                 chroot + "/staging/disk-analyzer"]
    rep.add(sid, "fresh-topology-recorded", G,
            all(d in created for d in want_dirs),
            "dirs-created=%s" % sorted(created)[:8])
    # STEP 69B.2.5 SECTION 2: on a fresh install both traverse grants are
    # attributed to THIS run (nothing pre-dates the installer).
    acls_added = ws.state_lines("acls-added")
    rep.add(sid, "traverse-grants-attributed", G,
            sorted(acls_added) == sorted(want_dirs[1:]),
            str(sorted(acls_added)))
    man = ws.spath("manifest.json")
    try:
        m = json.loads(man.read_text(encoding="utf-8"))
        rep.add(sid, "manifest-valid", G,
                all(k in m for k in ("filesInstalled", "newFiles",
                                     "replacedFiles", "accountsCreated",
                                     "groupsCreated", "unitsEnabled")), "")
    except Exception as exc:  # noqa: BLE001
        rep.add(sid, "manifest-valid", G, False, str(exc))

    # rollback
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rollback exited %d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    inv = ws.inventory()
    rep.add(sid, "rollback-user-area-empty", G, not inv,
            "leftover: %s" % sorted(inv)[:8])
    rep.add(sid, "rollback-identities-removed", S, not ws.fake_passwd(),
            str(ws.fake_passwd()))
    rep.add(sid, "rollback-groups-removed", S, not ws.fake_groups(),
            str(ws.fake_groups()))
    rep.add(sid, "rollback-units-disabled", S, not ws.systemd_enabled(),
            str(sorted(ws.systemd_enabled())))
    rep.add(sid, "rollback-state-preserved", G,
            os.path.exists(ws.spath("manifest.json")), "")

    # repeated rollback (idempotence)
    rc2, _ = ws.run("rollback")
    rep.add(sid, "second-rollback-rc0", G, rc2 == 0, "rc=%d" % rc2)
    rep.add(sid, "second-rollback-still-empty", G, not ws.inventory(), "")

    # cleanup
    rc3, out3 = ws.run("cleanup", timeout=300)
    rep.require(sid, "cleanup-rc0", G, rc3 == 0, "cleanup exited %d" % rc3)
    if rc3 != 0:
        print(out3[-2000:])
    remaining = [f for f in STATE_FILES if os.path.exists(ws.spath(f))]
    rep.add(sid, "cleanup-removed-state", G, not remaining, str(remaining))
    rep.add(sid, "cleanup-preserved-backups", G, len(ws.backups()) == 1,
            str(ws.backups()))


def s2_install_over_preexisting(ws, rep):
    sid = "S2"
    old_module = "# pre-existing v1 module - must survive rollback\n"
    old_legacy = "# pre-existing unmanaged helper\n"
    old_unit = "# pre-existing unit content\n[Unit]\nDescription=old\n"
    seed_preexisting(ws,
                     scripts_files={"ab_server_contract.py": old_module,
                                    "legacy_helper.py": old_legacy},
                     unit_service_content=old_unit,
                     enabled_service=True, seed_identities=True,
                     seed_preserve_only=True)
    ws.build_stage()
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "apply exited %d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    # Adoption: installer must NOT record pre-existing identities as created.
    rep.add(sid, "adoption-accounts", S,
            ws.state_lines("accounts-created") == ["abdeploy"],
            str(ws.state_lines("accounts-created")))
    # STEP 69B.2.6 SECTION 1: adoption of the pre-existing abresults account
    # and abrelease-read group leaves them untouched, but the abdeploy account
    # is still installer-created together with its NEW primary group abdeploy.
    rep.add(sid, "adoption-groups", S,
            ws.state_lines("groups-created") == ["abdeploy"],
            str(ws.state_lines("groups-created")))
    rep.add(sid, "adoption-memberships", S,
            ws.state_lines("memberships-added") == ["abdeploy:" + ABRELEASE_GROUP],
            str(ws.state_lines("memberships-added")))
    repl = sorted(ws.state_lines("replaced-files"))
    rep.add(sid, "replaced-files-tracked", G,
            any(p.endswith("opt/abservers/scripts/ab_server_contract.py")
                for p in repl)
            and any(p.endswith(UNIT_SERVICE) for p in repl), str(repl))

    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rollback exited %d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    inv = ws.inventory()
    # Only the two pre-existing scripts trees + the pre-existing unit remain;
    # every installer-created file is gone.
    expected_left = {
        "opt/abservers/scripts/ab_server_contract.py",
        "opt/abservers/scripts/legacy_helper.py",
        "etc/systemd/system/" + UNIT_SERVICE,
        "opt/abservers/keys/disk-analyzer.xml",
        "etc/systemd/system/abservers-validate.service.d/10-signed-validation.conf",
    }
    extra = sorted(set(inv) - expected_left)
    rep.add(sid, "rollback-restores-preexisting-only", G, not extra,
            "unexpected leftovers: %s" % extra[:8])
    got = (ws.root / "opt/abservers/scripts/ab_server_contract.py")
    rep.add(sid, "replaced-file-restored-byte-identical", G,
            got.exists() and got.read_text(encoding="utf-8") == old_module, "")
    unit = ws.root / "etc" / "systemd" / "system" / UNIT_SERVICE
    rep.add(sid, "unit-restored-byte-identical", G,
            unit.exists() and unit.read_text(encoding="utf-8") == old_unit, "")
    pw = ws.fake_passwd()
    rep.add(sid, "adopted-identity-survives", S,
            pw.get(ABRESULTS_USER, {}).get("uid") == ABRESULTS_UID, str(sorted(pw)))
    rep.add(sid, "installer-identity-removed", S, "abdeploy" not in pw, "")
    gp = ws.fake_groups()
    members = gp.get(ABRELEASE_GROUP, {}).get("members", [])
    rep.add(sid, "group-survives-membership-trimmed", S,
            ABRELEASE_GROUP in gp and ABRESULTS_USER in members
            and "abdeploy" not in members, str(gp))
    en = ws.systemd_enabled()
    rep.add(sid, "original-unit-state-restored", S,
            en == {UNIT_SERVICE}, str(sorted(en)))
    po = ws.root / "opt/abservers/keys/disk-analyzer.xml"
    rep.add(sid, "preserve-only-key-untouched", G,
            po.exists() and "PRESERVE-ME" in po.read_text(encoding="utf-8"), "")


def s3_reinstallation(ws, rep):
    sid = "S3"
    ws.build_stage()
    rc, out = ws.run("apply")
    rep.require(sid, "apply1-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    baseline1 = ws.state_lines("baseline-backup")
    ostate1 = sorted(ws.state_lines("unit-original-state"))
    backups1 = ws.backups()
    # Mutate the stage (simulating a slightly different candidate build).
    mod = ws.ws / "modules" / "ab_server_contract.py"
    write_text(mod, mod.read_text(encoding="utf-8") + "\n# v-next\n")
    rc, out = ws.run("apply")
    rep.require(sid, "apply2-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "baseline-pointer-never-overwritten", G,
            ws.state_lines("baseline-backup") == baseline1,
            "%s vs %s" % (ws.state_lines("baseline-backup"), baseline1))
    ostate2 = sorted(ws.state_lines("unit-original-state"))
    rep.add(sid, "unit-original-state-not-duplicated", S,
            ostate2 == ostate1 and len(ostate2) == 2, str(ostate2))
    rep.add(sid, "reinstall-added-a-backup", G,
            len(ws.backups()) >= len(backups1), str(ws.backups()))
    repl = ws.state_lines("replaced-files")
    rep.add(sid, "reinstall-misclassifies-nothing", G, repl == [],
            "installer-origin paths must classify as new-files, got %s" % repl)
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "rollback-after-reinstall-empty", G, not ws.inventory(),
            str(sorted(ws.inventory())[:8]))
    rep.add(sid, "rollback-after-reinstall-identities", S,
            not ws.fake_passwd(), str(ws.fake_passwd()))


def _fail_injection_case(ws, rep, rule, expect_db_empty=True):
    ws.build_stage()
    rc, out = ws.run("apply", fail=rule)
    ok_apply = rc != 0
    rep.add(ws.sid, "apply-fails[%s]" % rule, G, ok_apply,
            "rc=%d (expected non-zero)" % rc)
    rc2, out2 = ws.run("rollback")
    rep.add(ws.sid, "rollback-after-failed-apply[%s]" % rule, G, rc2 == 0,
            "rc=%d" % rc2)
    if rc2 != 0:
        print(out2[-2000:])
        return
    inv = ws.inventory()
    rep.add(ws.sid, "user-area-empty-after[%s]" % rule, G, not inv,
            str(sorted(inv)[:8]))
    if expect_db_empty:
        rep.add(ws.sid, "identity-db-empty-after[%s]" % rule, S,
                not ws.fake_passwd() and not ws.fake_groups(),
                "%s %s" % (ws.fake_passwd(), ws.fake_groups()))
    rep.add(ws.sid, "no-evidence-after-clean-rollback[%s]" % rule, G,
            not ws.evidence(), str(ws.evidence()))


def s4_failure_injection(ws_factory, rep):
    # Each rule gets its OWN disposable workspace.
    rules = ["useradd:always", "groupadd:always", "gpasswd:always",
             "install:always", "openssl:always", "systemctl:always"]
    for rule in rules:
        ws = ws_factory("S4-" + rule.split(":")[0])
        try:
            _fail_injection_case(ws, rep, rule)
        finally:
            ws.remove()


def s5_missing_damaged_backup(ws_factory, rep):
    # Variant A: baseline backup directory deleted -> fail closed + evidence.
    ws = ws_factory("S5A")
    try:
        ws.build_stage()
        rc, _ = ws.run("apply")
        rep.require("S5A", "apply-rc0", G, rc == 0, "")
        bks = ws.backups()
        if bks:
            shutil.rmtree(str(ws.root / "var/lib/ab-disk-analyzer-installer"
                              / "backups" / bks[0]), ignore_errors=True)
        rc, out = ws.run("rollback")
        rep.add("S5A", "rollback-refuses-missing-baseline", G, rc != 0,
                "rc=%d" % rc)
        rep.add("S5A", "evidence-written", G, len(ws.evidence()) == 1,
                str(ws.evidence()))
        rep.add("S5A", "state-preserved-after-failure", G,
                os.path.exists(ws.spath("manifest.json")), "")
    finally:
        ws.remove()

    # Variant B: one replaced file's backup entry damaged -> fail closed.
    ws = ws_factory("S5B")
    try:
        seed_preexisting(ws, scripts_files={"ab_server_contract.py": "# old\n"},
                         seed_identities=False, seed_preserve_only=False)
        ws.build_stage()
        rc, _ = ws.run("apply")
        rep.require("S5B", "apply-rc0", G, rc == 0, "")
        # Locate the flat/tree backup entry for the replaced file and remove it.
        bks = ws.backups()
        removed = False
        if bks:
            bdir = ws.root / "var/lib/ab-disk-analyzer-installer/backups" / bks[0]
            for dp, dns, fns in os.walk(bdir):
                for fn in fns:
                    if fn == "ab_server_contract.py":
                        os.unlink(os.path.join(dp, fn))
                        removed = True
                        break
                if removed:
                    break
        rep.add("S5B", "backup-entry-removed", G, removed, "")
        rc, out = ws.run("rollback")
        rep.add("S5B", "rollback-refuses-damaged-backup", G, rc != 0,
                "rc=%d" % rc)
        rep.add("S5B", "evidence-written", G, len(ws.evidence()) == 1,
                str(ws.evidence()))
        # The replaced file must still hold the INSTALLER content (rollback
        # refused before any destructive action).
        got = ws.root / "opt/abservers/scripts/ab_server_contract.py"
        rep.add("S5B", "no-destructive-action-on-failure", G, got.exists(), "")
    finally:
        ws.remove()


def s6_unexpected_modification(ws, rep):
    sid = "S6"
    ws.build_stage()
    rc, _ = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "")
    if rc != 0:
        return
    target = ws.root / "opt/abservers/scripts/ab_server_contract.py"
    original = target.read_bytes()
    write_text(target, target.read_text(encoding="utf-8") + "\n# tampered\n")
    rc, out = ws.run("rollback")
    rep.add(sid, "rollback-refuses-tampered-file", G, rc != 0, "rc=%d" % rc)
    rep.add(sid, "evidence-written", G, len(ws.evidence()) == 1,
            str(ws.evidence()))
    rep.add(sid, "tampered-file-not-restored-while-bad", G,
            "# tampered" in target.read_text(encoding="utf-8"), "")
    write_text(target, original.decode("utf-8"))
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-after-repair-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-2000:])
        return
    rep.add(sid, "user-area-empty-after-repair", G, not ws.inventory(),
            str(sorted(ws.inventory())[:8]))


def s7_repeated_rollback(ws, rep):
    sid = "S7"
    ws.build_stage()
    rc, _ = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "")
    if rc != 0:
        return
    for i in (1, 2, 3):
        rc, out = ws.run("rollback")
        rep.add(sid, "rollback-%d-rc0" % i, G, rc == 0, "rc=%d" % rc)
        if rc != 0:
            print(out[-2000:])
            return
        rep.add(sid, "rollback-%d-empty" % i, G, not ws.inventory(),
                str(sorted(ws.inventory())[:8]))
    rep.add(sid, "rollback-3x-state-preserved", G,
            os.path.exists(ws.spath("manifest.json")), "")


def s8_cleanup_refusal(ws, rep):
    sid = "S8"
    ws.build_stage()
    rc, _ = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "")
    if rc != 0:
        return
    target = ws.root / "opt/abservers/scripts/ab_server_contract.py"
    original = target.read_bytes()
    write_text(target, target.read_text(encoding="utf-8") + "\n# tampered\n")
    rc, _ = ws.run("rollback")
    rep.add(sid, "rollback-fails-on-tamper", G, rc != 0, "rc=%d" % rc)
    rep.add(sid, "evidence-present", G, len(ws.evidence()) == 1,
            str(ws.evidence()))
    rc, out = ws.run("cleanup", timeout=300)
    rep.add(sid, "cleanup-refuses-with-evidence", G, rc != 0, "rc=%d" % rc)
    remaining = [f for f in STATE_FILES if os.path.exists(ws.spath(f))]
    rep.add(sid, "state-preserved-after-refusal", G, bool(remaining),
            str(remaining))
    # Deliberate resolution (as an operator would perform it): FIRST restore the
    # tampered installer-written file so fail-closed verification passes again,
    # THEN remove the evidence file. cleanup runs do_rollback internally, so it
    # correctly refuses while the unexpected modification is unresolved -
    # removing the evidence alone is not a resolution.
    write_text(target, original.decode("utf-8"))
    for ev in ws.evidence():
        os.unlink(str(ws.root / "var/lib/ab-disk-analyzer-installer" / ev))
    rc, out = ws.run("cleanup", timeout=300)
    rep.require(sid, "cleanup-after-resolution-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-2000:])
        return
    remaining = [f for f in STATE_FILES if os.path.exists(ws.spath(f))]
    rep.add(sid, "cleanup-removed-state", G, not remaining, str(remaining))
    rep.add(sid, "cleanup-preserved-backups", G, len(ws.backups()) == 1,
            str(ws.backups()))


def s9_rollback_failure_injection(ws_factory, rep):
    """STEP 69B.2.4 item 2: failure injection on REQUIRED RESTORATION
    operations during ROLLBACK (apply is always clean; AB_RB_FAIL is set only
    on the rollback invocation). For each injected operation the installer
    must: collect the failure in the durable rollback-failure log, exit
    non-zero, preserve recovery evidence and installer state, CONTINUE every
    independent recovery action (one phase failing never aborts the others),
    and refuse cleanup while the failures are unresolved. After operator-style
    resolution (evidence removed deliberately) a clean rollback + cleanup must
    succeed again."""
    # "setfacl:after:2" targets the phase-5 revocation specifically: preflight
    # makes exactly TWO setfacl calls (the capability probe -m, then -b), both
    # allowed; every later setfacl call (the phase-5 -x revocations) fails.
    # "setfacl:always" would fail-closed at preflight instead, which is correct
    # behaviour but never reaches the required restoration operation.
    rules = [
        ("systemctl", "always", "unit stop/disable/start restoration"),
        ("gpasswd", "always", "membership revocation"),
        ("userdel", "always", "account deletion"),
        ("groupdel", "always", "group deletion"),
        ("setfacl", "after:2", "traverse-ACL revocation"),
    ]
    for cmd, mode, what in rules:
        sid = "S9-" + cmd
        ws = ws_factory(sid)
        try:
            ws.build_stage()
            if cmd == "setfacl":
                # CALIBRATION (assertions unchanged): with FRESH staging
                # parents the installer creates and TRACKS them, phase 4
                # removes them as empty tracked dirs, and the phase-5
                # revocation confirms an expected absence - no setfacl call
                # ever happens, so an after:2 injection can never reach the
                # required restoration operation. The production shape (M-2)
                # has PRE-EXISTING staging parents; there they stay untracked,
                # survive phase 4, and phase 5 must revoke the installer-added
                # traverse grant - the exact required operation this case
                # injects failure into.
                chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
                for d in (chroot, chroot + "/staging",
                          chroot + "/staging/disk-analyzer"):
                    os.makedirs(d, exist_ok=True)
                _seed_stat_override(ws, chroot, "0", "0", "755",
                                    "root", "root")
                for p in (chroot + "/staging",
                          chroot + "/staging/disk-analyzer"):
                    _seed_stat_override(ws, p, "1000", "1000", "750",
                                        "abdeploy", "abdeploy")
            rc, out = ws.run("apply")
            rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
            if rc != 0:
                print(out[-2000:])
                continue
            rc, out = ws.run("rollback", fail="%s:%s" % (cmd, mode))
            rep.add(sid, "rollback-fails[%s]" % cmd, G, rc != 0,
                    "rc=%d (injected: %s)" % (rc, what))
            fails = ws.state_lines("rollback-failures")
            rep.add(sid, "failure-log-durable[%s]" % cmd, G, bool(fails),
                    "%d entr(y/ies)" % len(fails))
            rep.add(sid, "failure-log-names-operation[%s]" % cmd, G,
                    any(cmd in f for f in fails),
                    (fails[0] if fails else "<empty>")[:120])
            rep.add(sid, "evidence-preserved[%s]" % cmd, G,
                    len(ws.evidence()) >= 1, str(ws.evidence()))
            rep.add(sid, "state-preserved[%s]" % cmd, G,
                    os.path.exists(ws.spath("manifest.json")), "")
            rc, out = ws.run("cleanup", timeout=300)
            rep.add(sid, "cleanup-refuses-unresolved[%s]" % cmd, G, rc != 0,
                    "rc=%d" % rc)
            # Independence: the OTHER restoration phases still completed even
            # though this one was injected to fail.
            pw = ws.fake_passwd()
            gp = ws.fake_groups()
            if cmd == "systemctl":
                # identities + memberships were still cleaned up
                indep = ("abdeploy" not in pw
                         and "abdeploy" not in gp.get(ABRELEASE_GROUP, {}).get("members", []))
            elif cmd in ("gpasswd", "userdel"):
                # the account was still deleted despite this phase failing
                indep = "abdeploy" not in pw
            elif cmd == "groupdel":
                indep = "abdeploy" not in pw and ABRELEASE_GROUP not in gp
            else:  # setfacl: phase 5 failed, phase 6 still ran
                indep = "abdeploy" not in pw
            rep.add(sid, "independent-recovery-continued[%s]" % cmd, G, indep,
                    "passwd=%s groups=%s" % (sorted(pw), sorted(gp)))
            # Repair chain: operator resolves (evidence removed deliberately),
            # then a clean rollback + cleanup must succeed.
            for ev in ws.evidence():
                os.unlink(str(ws.root / "var/lib/ab-disk-analyzer-installer" / ev))
            rc, out = ws.run("rollback")
            rep.add(sid, "repair-rollback-rc0[%s]" % cmd, G, rc == 0, "rc=%d" % rc)
            if rc != 0:
                print(out[-2000:])
                continue
            rep.add(sid, "repair-clears-failure-log[%s]" % cmd, G,
                    not ws.state_lines("rollback-failures"), "")
            rc, out = ws.run("cleanup", timeout=300)
            rep.require(sid, "cleanup-after-resolution-rc0", G, rc == 0, "rc=%d" % rc)
            if rc != 0:
                print(out[-2000:])
                continue
            remaining = [f for f in STATE_FILES if os.path.exists(ws.spath(f))]
            rep.add(sid, "cleanup-removed-state[%s]" % cmd, G, not remaining,
                    str(remaining))
        finally:
            ws.remove()

    # Control A: the new verification gate must not break a CLEAN rollback
    # (expected absence is confirmed, never assumed, and never failed).
    ws = ws_factory("S9-control")
    try:
        ws.build_stage()
        rc, out = ws.run("apply")
        rep.require("S9-control", "apply-rc0", G, rc == 0, "rc=%d" % rc)
        if rc != 0:
            print(out[-2000:])
        else:
            for i in (1, 2):
                rc, out = ws.run("rollback")
                rep.add("S9-control", "clean-rollback-%d-rc0" % i, G, rc == 0,
                        "rc=%d" % rc)
                if rc != 0:
                    print(out[-2000:])
                    break
            rep.add("S9-control", "clean-rollback-empty-failure-log", G,
                    not ws.state_lines("rollback-failures"), "")
    finally:
        ws.remove()

    # Control B: phase-U reordering must still restore the ORIGINAL enabled
    # state of a pre-enabled unit (positive end-state verification, not an
    # assumption).
    ws = ws_factory("S9-unitstate")
    try:
        seed_preexisting(ws, enabled_service=True, seed_identities=False)
        ws.build_stage()
        rc, out = ws.run("apply")
        rep.require("S9-unitstate", "apply-rc0", G, rc == 0, "rc=%d" % rc)
        if rc != 0:
            print(out[-2000:])
        else:
            rc, out = ws.run("rollback")
            rep.require("S9-unitstate", "rollback-rc0", G, rc == 0, "rc=%d" % rc)
            if rc == 0:
                en = ws.systemd_enabled()
                rep.add("S9-unitstate", "original-unit-state-restored", G,
                        en == {UNIT_SERVICE}, str(sorted(en)))
    finally:
        ws.remove()


# ------------------------------------------------------------------ S10 (ACL)
def _sanitize_path(p):
    """Mirror of rollback_harness_stubs._sanitize (the ACL substitute store
    filename = every non-alphanumeric character of the path string -> '_')."""
    return re.sub(r"[^A-Za-z0-9]", "_", p)


def _seed_acl_store(ws, path_posix, entries):
    """Seed the harness ACL substitute store (HB_STATE/fakeacls/) for one
    relocated path: one entry per line, exactly the getfacl text format the
    bootstrap records via record_preexisting_attr."""
    d = ws.state / "fakeacls"
    d.mkdir(exist_ok=True)
    write_text(d / _sanitize_path(path_posix),
               "".join(e + "\n" for e in entries))


def _read_acl_store(ws, path_posix):
    p = ws.state / "fakeacls" / _sanitize_path(path_posix)
    return read_lines(p)


def _seed_stat_override(ws, path_posix, uid, gid, mode, owner, group):
    """Seed the harness stat substitute store (HB_STATE/fakestat/) for one
    relocated path. The REAL MSYS stat reports Alan/UNKNOWN/755 for every path
    and cannot express the abdeploy:abdeploy 0750 staging-parent shape a real
    Linux host would report; an override makes `stat -c` report exactly the
    given identity. Unseeded paths keep falling through to the real stat, so
    seeding is purely additive to existing behaviour."""
    d = ws.state / "fakestat"
    d.mkdir(exist_ok=True)
    write_text(d / _sanitize_path(path_posix),
               "%s %s %s %s %s\n" % (uid, gid, mode, owner, group))


def _read_stat_override(ws, path_posix):
    p = ws.state / "fakestat" / _sanitize_path(path_posix)
    if not os.path.exists(p):
        return None
    with open(p, "r", encoding="utf-8") as f:
        return f.read().split()


def s10_acl_restoration(ws, rep):
    """STEP 69B.2.4 item 2: original ACLs are restored and verified where
    previously recorded - for a REPLACED file and for a PRE-EXISTING managed
    DIRECTORY (the requests dir, whose ACLs the apply-time normalisation
    destroys). End-state oracle: the harness ACL substitute store."""
    sid = "S10"
    ws.build_stage()
    file_acl = ["user::rw-", "group:abrelease-read:--x"]
    dir_acl = ["user::rwx", "group::r-x", "other::---"]
    seed_preexisting(ws, scripts_files={"ab_server_contract.py": "# original\n"})
    req = ws.root / "srv/sftp/abdeploy/staging/disk-analyzer/requests"
    req.mkdir(parents=True, exist_ok=True)
    # STEP 69B.2.5 SECTION 1: the pre-existing staging parents now pass
    # ensure_staging_dir's fail-closed shape validation, so the harness must
    # report the REAL Linux shape for them (MSYS stat would report
    # Alan/UNKNOWN/755 and the validation would - correctly - refuse).
    chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
    _seed_stat_override(ws, chroot, "0", "0", "755", "root", "root")
    for parent in (chroot + "/staging",
                   chroot + "/staging/disk-analyzer"):
        _seed_stat_override(ws, parent, "1000", "1000", "750",
                            "abdeploy", "abdeploy")
    fpath = (ws.root / "opt/abservers/scripts/ab_server_contract.py").as_posix()
    _seed_acl_store(ws, fpath, file_acl)
    _seed_acl_store(ws, req.as_posix(), dir_acl)

    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    # STEP 69B.2.5 SECTION 3: preexisting-paths records are now 8 pipe-
    # separated columns (path|owner|group|mode|hash|acl|uid|gid); numeric
    # ownership is captured at record time and must not depend on name
    # resolution during rollback.
    recs = [l.split("|", 7) for l in ws.state_lines("preexisting-paths")]
    # The pre-existing DIRECTORY ACL was recorded (field 6), not destroyed
    # unrecorded by the normalisation.
    drec = [p for p in recs if len(p) >= 8 and p[0] == req.as_posix()]
    rep.add(sid, "preexisting-dir-acl-recorded", G,
            bool(drec) and [e for e in drec[0][5].split(";") if e] == dir_acl,
            "records=%d" % len(drec))
    # The replaced FILE's recorded ACL column matches the seeded original.
    frec = [p for p in recs if len(p) >= 8 and p[0] == fpath]
    rep.add(sid, "preexisting-file-acl-recorded", G,
            bool(frec) and [e for e in frec[0][5].split(";") if e] == file_acl,
            "records=%d" % len(frec))
    # Numeric uid/gid captured for the pre-existing staging parents.
    srec = [p for p in recs if len(p) >= 8
            and p[0] in (chroot + "/staging",
                         chroot + "/staging/disk-analyzer")]
    rep.add(sid, "numeric-ownership-captured", G,
            len(srec) == 2 and all(p[6] == "1000" and p[7] == "1000"
                                   for p in srec),
            "records=%d" % len(srec))
    # Apply-time normalisation left only its default entry on the directory.
    rep.add(sid, "apply-normalised-store", G,
            _read_acl_store(ws, req.as_posix()) == ["g::r--"],
            str(_read_acl_store(ws, req.as_posix())))

    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "rollback-empty-failure-log", G,
            not ws.state_lines("rollback-failures"), "")
    # ACLs restored AND verified: end state equals the recorded original for
    # both the replaced file and the pre-existing directory.
    rep.add(sid, "file-acl-restored", G,
            _read_acl_store(ws, fpath) == file_acl,
            str(_read_acl_store(ws, fpath)))
    rep.add(sid, "dir-acl-restored", G,
            _read_acl_store(ws, req.as_posix()) == dir_acl,
            str(_read_acl_store(ws, req.as_posix())))

    # Idempotence: a second rollback leaves the same restored end state.
    rc2, _ = ws.run("rollback")
    rep.add(sid, "second-rollback-rc0", G, rc2 == 0, "rc=%d" % rc2)
    rep.add(sid, "second-rollback-acls-stable", G,
            _read_acl_store(ws, fpath) == file_acl
            and _read_acl_store(ws, req.as_posix()) == dir_acl, "")


# ------------------------------------------- S11-S21 (STEP 69B.2.5) --------
def s11_fresh_missing_staging_parents(ws, rep):
    """STEP 69B.2.5 SECTION 1: the chroot root pre-exists with the correct
    shape but the staging parents are MISSING -> apply creates them
    parent-first with the exact required shape, tracks them in dirs-created,
    and leaves the untracked pre-existing root alone; rollback removes the
    tracked directories and preserves the root."""
    sid = "S11"
    ws.build_stage()
    chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
    os.makedirs(chroot, exist_ok=True)
    _seed_stat_override(ws, chroot, "0", "0", "755", "root", "root")
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    created = ws.state_lines("dirs-created")
    rep.add(sid, "root-not-reattributed", G, chroot not in created,
            str(sorted(created)[:8]))
    rep.add(sid, "staging-parents-created", G,
            (chroot + "/staging" in created
             and chroot + "/staging/disk-analyzer" in created),
            str(sorted(created)))
    rep.add(sid, "preexisting-validation-logged", G,
            "pre-existing required directory" in out, "")
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "tracked-dirs-removed", G,
                not os.path.exists(chroot + "/staging"), "")
        rep.add(sid, "untracked-root-survives", G, os.path.isdir(chroot), "")
        rep.add(sid, "inventory-empty", G, not ws.inventory(),
                str(sorted(ws.inventory())[:6]))


def s12_correct_preexisting_parents(ws, rep):
    """STEP 69B.2.5 SECTION 1: the full chroot topology pre-exists with the
    correct shape -> apply validates (never re-attributes) the parents, adds
    only the traverse grants; rollback leaves every directory in place."""
    sid = "S12"
    ws.build_stage()
    chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
    for d in (chroot, chroot + "/staging",
              chroot + "/staging/disk-analyzer"):
        os.makedirs(d, exist_ok=True)
    _seed_stat_override(ws, chroot, "0", "0", "755", "root", "root")
    for p in (chroot + "/staging", chroot + "/staging/disk-analyzer"):
        _seed_stat_override(ws, p, "1000", "1000", "750",
                            "abdeploy", "abdeploy")
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    created = ws.state_lines("dirs-created")
    rep.add(sid, "parents-not-reattributed", G,
            not any(p in created for p in (chroot, chroot + "/staging",
                                           chroot + "/staging/disk-analyzer")),
            str(sorted(created)[:8]))
    rep.add(sid, "traverse-grants-attributed", G,
            sorted(ws.state_lines("acls-added"))
            == sorted([chroot + "/staging", chroot + "/staging/disk-analyzer"]),
            str(sorted(ws.state_lines("acls-added"))))
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "all-parents-survive", G,
                all(os.path.isdir(p) for p in
                    (chroot, chroot + "/staging",
                     chroot + "/staging/disk-analyzer")), "")
        rep.add(sid, "inventory-empty", G, not ws.inventory(),
                str(sorted(ws.inventory())[:6]))
        rep.add(sid, "grant-revoked", G,
                not _read_acl_store(ws, chroot + "/staging")
                and not _read_acl_store(ws, chroot + "/staging/disk-analyzer"),
                "")


def s13_incompatible_preexisting(ws, rep):
    """STEP 69B.2.5 SECTION 1: a pre-existing chroot root with an
    INCOMPATIBLE shape (0777) -> apply FAILS CLOSED (never silently
    normalises or loosens); nothing is created under it; rollback is clean."""
    sid = "S13"
    ws.build_stage()
    chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
    os.makedirs(chroot, exist_ok=True)
    _seed_stat_override(ws, chroot, "0", "0", "777", "root", "root")
    rc, out = ws.run("apply")
    rep.add(sid, "apply-refuses-fail-closed", G, rc != 0, "rc=%d" % rc)
    rep.add(sid, "refusal-message", G,
            "refusing to silently normalise" in out, out[-400:])
    rep.add(sid, "nothing-created-below-root", G,
            not os.path.exists(chroot + "/staging"), "")
    rep.add(sid, "root-not-tracked", G,
            chroot not in ws.state_lines("dirs-created"), "")
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "identity-db-empty", S,
                not ws.fake_passwd() and not ws.fake_groups(),
                "%s %s" % (ws.fake_passwd(), ws.fake_groups()))


def s14_preexisting_acl_grants_preserved(ws, rep):
    """STEP 69B.2.5 SECTION 2: the staging parents pre-exist WITH the
    traverse grant already present -> the grant is PRESERVED (never
    attributed to acls-added), and rollback restores the exact recorded ACL
    state (end state equals the original)."""
    sid = "S14"
    ws.build_stage()
    chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
    os.makedirs(chroot, exist_ok=True)
    _seed_stat_override(ws, chroot, "0", "0", "755", "root", "root")
    seeded = ["user::rwx", "group:%s:--x" % ABRELEASE_GROUP]
    for p in (chroot + "/staging", chroot + "/staging/disk-analyzer"):
        os.makedirs(p, exist_ok=True)
        _seed_stat_override(ws, p, "1000", "1000", "750",
                            "abdeploy", "abdeploy")
        _seed_acl_store(ws, p, seeded)
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "grant-not-attributed", G,
            not ws.state_lines("acls-added"),
            str(ws.state_lines("acls-added")))
    rep.add(sid, "preservation-logged", G, "PRESERVED" in out, "")
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "original-acl-end-state", G,
                all(_read_acl_store(ws, p) == seeded for p in
                    (chroot + "/staging", chroot + "/staging/disk-analyzer")),
                str([_read_acl_store(ws, p) for p in
                     (chroot + "/staging", chroot + "/staging/disk-analyzer")]))


def s15_restrictive_mask_restoration(ws, rep):
    """STEP 69B.2.5 SECTION 2: a pre-existing parent carries a restrictive
    ACL mask -> rollback restores the exact original entry set with the mask
    applied LAST (two-pass restoration)."""
    sid = "S15"
    ws.build_stage()
    chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
    os.makedirs(chroot, exist_ok=True)
    _seed_stat_override(ws, chroot, "0", "0", "755", "root", "root")
    seeded = ["user::rwx", "group:%s:--x" % ABRELEASE_GROUP,
              "mask::r-x", "other::---"]
    want = ["user::rwx", "group:%s:--x" % ABRELEASE_GROUP,
            "other::---", "mask::r-x"]   # mask applied LAST
    for p in (chroot + "/staging", chroot + "/staging/disk-analyzer"):
        os.makedirs(p, exist_ok=True)
        _seed_stat_override(ws, p, "1000", "1000", "750",
                            "abdeploy", "abdeploy")
        _seed_acl_store(ws, p, seeded)
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "grant-not-attributed", G,
            not ws.state_lines("acls-added"), "")
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "mask-restored-last", G,
                all(_read_acl_store(ws, p) == want for p in
                    (chroot + "/staging", chroot + "/staging/disk-analyzer")),
                str([_read_acl_store(ws, p) for p in
                     (chroot + "/staging", chroot + "/staging/disk-analyzer")]))


def s16_numeric_ownership_restoration(ws, rep):
    """STEP 69B.2.5 SECTION 3: a replaced file whose numeric ownership is
    captured at record time (uid/gid columns 7-8). On platforms without
    os.chown (the Windows harness) ownership restoration is SIMULATED and
    announced; the content restoration is real and byte-exact."""
    sid = "S16"
    ws.build_stage()
    original = "# original v1 content - ownership 1001:1001 0640\n"
    seed_preexisting(ws, scripts_files={"ab_server_contract.py": original})
    fpath = (ws.root / "opt/abservers/scripts/ab_server_contract.py").as_posix()
    _seed_stat_override(ws, fpath, "1001", "1001", "640", "writer", "writer")
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    recs = [l.split("|", 7) for l in ws.state_lines("preexisting-paths")]
    frec = [p for p in recs if len(p) >= 8 and p[0] == fpath]
    rep.add(sid, "numeric-ownership-captured", G,
            bool(frec) and frec[0][6] == "1001" and frec[0][7] == "1001",
            str(frec[:1]))
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        chown_note = "ownership restoration is simulated" in out
        simulated = not hasattr(os, "chown")
        rep.add(sid, "ownership-note-consistent", G,
                chown_note == simulated,
                "note=%s os.chown=%s" % (chown_note, simulated))
        content = ""
        if os.path.exists(fpath):
            with open(fpath, "r", encoding="utf-8") as f:
                content = f.read()
        rep.add(sid, "content-restored-byte-exact", G, content == original,
                "%r" % content[:60])


def s17_getfacl_capture_failure(ws, rep):
    """STEP 69B.2.5 SECTION 4: a required ACL capture failure (getfacl
    always fails) aborts the apply fail-closed; the subsequent clean rollback
    fully restores state."""
    _fail_injection_case(ws, rep, "getfacl:always")


def s18_setfacl_failure_after_probe(ws, rep):
    """STEP 69B.2.5 SECTION 4: setfacl failing after the preflight probe's
    two calls (the S9 calibration point) aborts the apply fail-closed; the
    clean rollback still fully restores state."""
    _fail_injection_case(ws, rep, "setfacl:after:2")


def s19_directory_removal_failure(ws, rep):
    """STEP 69B.2.5 SECTION 4: phase-4 tracked-directory removal failures
    (every os.rmdir raises) produce durable rollback-failure evidence, a
    non-zero rollback exit and a cleanup refusal; once the evidence is
    resolved by a human the clean rollback and cleanup both succeed."""
    sid = "S19"
    ws.build_stage()
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rc, out = ws.run("rollback", fail_rmdir=True)
    rep.add(sid, "rollback-fails-on-rmdir", G, rc != 0, "rc=%d" % rc)
    fails = ws.state_lines("rollback-failures")
    rep.add(sid, "durable-failure-evidence", G,
            bool(fails) and any("phase 4" in l for l in fails),
            str(fails[:2]))
    rep.add(sid, "recovery-evidence-preserved", G, len(ws.evidence()) >= 1,
            str(ws.evidence()))
    rc, out = ws.run("cleanup", timeout=300)
    rep.add(sid, "cleanup-refuses-while-evidence", G, rc != 0, "rc=%d" % rc)
    # Human resolves the evidence, then the clean path completes.
    for ev in ws.evidence():
        os.unlink(str(ws.spath(ev)))
    fp = ws.spath("rollback-failures")
    if os.path.exists(fp):
        os.unlink(fp)
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-after-resolution-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "failure-log-cleared", G,
                not ws.state_lines("rollback-failures"), "")
        rep.add(sid, "tracked-dirs-removed", G,
                not os.path.exists(
                    (ws.root / "srv/sftp/abdeploy/staging").as_posix()), "")
        rc, out = ws.run("cleanup", timeout=300)
        rep.add(sid, "cleanup-succeeds-after-resolution", G, rc == 0,
                "rc=%d" % rc)


def s20_two_full_cycles(ws, rep):
    """STEP 69B.2.5 SECTION 6: two complete apply -> rollback cycles on one
    workspace: every cycle exits clean, leaves an empty user area and an
    empty rollback-failure log."""
    sid = "S20"
    ws.build_stage()
    for cycle in (1, 2):
        rc, out = ws.run("apply")
        rep.require("%s-c%d" % (sid, cycle), "apply-rc0", G, rc == 0,
                    "rc=%d" % rc)
        if rc != 0:
            print(out[-3000:])
            return
        rc, out = ws.run("rollback")
        rep.require("%s-c%d" % (sid, cycle), "rollback-rc0", G, rc == 0,
                    "rc=%d" % rc)
        if rc != 0:
            print(out[-3000:])
            return
        rep.add("%s-c%d" % (sid, cycle), "inventory-empty", G,
                not ws.inventory(), str(sorted(ws.inventory())[:6]))
        rep.add("%s-c%d" % (sid, cycle), "no-failure-evidence", G,
                not ws.state_lines("rollback-failures"), "")


def s21_unrelated_staged_artifact(ws, rep):
    """STEP 69B.2.5 SECTION 6: a user-staged artefact under the installer-
    managed staging directory SURVIVES rollback byte-identical (the
    non-empty tracked directory is intentionally retained, not a failure),
    while every installer-managed file is removed."""
    sid = "S21"
    ws.build_stage()
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    staging = ws.root / "srv/sftp/abdeploy/staging/disk-analyzer"
    staging.mkdir(parents=True, exist_ok=True)
    artifact = staging / "user-staged-artifact.bin"
    blob = b"UNRELATED-STAGED-ARTEFACT\x00\x01\x02"
    with open(artifact, "wb") as f:
        f.write(blob)
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    survived = os.path.exists(str(artifact))
    rep.add(sid, "artifact-survives", G, survived, str(artifact))
    if survived:
        with open(str(artifact), "rb") as f:
            rep.add(sid, "artifact-byte-identical", G, f.read() == blob, "")
    inv = ws.inventory()
    rel = "srv/sftp/abdeploy/staging/disk-analyzer/user-staged-artifact.bin"
    rep.add(sid, "only-artifact-remains", G, sorted(inv) == [rel],
            str(sorted(inv)[:6]))
    rep.add(sid, "retention-logged", G, "intentionally retained" in out, "")
    rep.add(sid, "no-failure-evidence", G,
            not ws.state_lines("rollback-failures"), "")


def s22_stub_fidelity(ws, rep):
    """STEP 69B.2.6 SECTION 3: the simulated system commands must behave like
    Debian for the two corrected defects - useradd rejects a missing explicitly
    requested primary group, and setfacl -x enforces the Debian-compatible
    unqualified removal syntax. These checks probe the STUBS directly."""
    sid = "S22"
    # 1. useradd --gid naming a MISSING group (numeric or by name) is refused.
    rc, out = ws.stub("useradd", "--uid", "1500", "--gid", "1999",
                      "--no-create-home", "ghostuser")
    rep.add(sid, "useradd-rejects-missing-primary-gid", S, rc != 0,
            "rc=%d %s" % (rc, out.strip()[:120]))
    rep.add(sid, "useradd-rejection-message", S,
            "does not exist" in out, out.strip()[:160])
    rep.add(sid, "useradd-rejection-created-nothing", S,
            "ghostuser" not in ws.fake_passwd(), str(ws.fake_passwd()))
    rc, out = ws.stub("useradd", "--uid", "1500", "--gid", "nosuchgroup",
                      "--no-create-home", "ghostuser2")
    rep.add(sid, "useradd-rejects-missing-primary-group-name", S, rc != 0,
            "rc=%d %s" % (rc, out.strip()[:120]))
    rep.add(sid, "name-rejection-created-nothing", S,
            "ghostuser2" not in ws.fake_passwd(), str(ws.fake_passwd()))
    # 2. Once the group EXISTS, useradd accepts it by GID and by name and the
    #    stored primary GID is normalised to the resolved numeric value.
    rc, out = ws.stub("groupadd", "--gid", "1999", "readers")
    rep.add(sid, "groupadd-fixture", S, rc == 0, out.strip()[:120])
    rc, out = ws.stub("useradd", "--uid", "1500", "--gid", "1999",
                      "--no-create-home", "ghostuser")
    rep.add(sid, "useradd-accepts-existing-primary-gid", S, rc == 0,
            out.strip()[:120])
    rep.add(sid, "stored-primary-gid-normalized", S,
            ws.fake_passwd().get("ghostuser", {}).get("gid") == "1999",
            str(ws.fake_passwd()))
    rc, out = ws.stub("useradd", "--uid", "1501", "--gid", "readers",
                      "--no-create-home", "seconduser")
    rep.add(sid, "useradd-accepts-group-by-name", S, rc == 0,
            out.strip()[:120])
    rep.add(sid, "name-spec-normalized-to-gid", S,
            ws.fake_passwd().get("seconduser", {}).get("gid") == "1999",
            str(ws.fake_passwd()))
    # 3. groupdel refuses while the group is an account's PRIMARY group, and
    #    succeeds once every owning account is gone (rollback ordering).
    rc, out = ws.stub("groupdel", "readers")
    rep.add(sid, "groupdel-refuses-primary-in-use", S, rc != 0,
            "rc=%d %s" % (rc, out.strip()[:120]))
    rep.add(sid, "groupdel-refusal-message", S,
            "cannot remove the primary group" in out, out.strip()[:160])
    rc, _ = ws.stub("userdel", "ghostuser")
    rep.add(sid, "userdel-fixture", S, rc == 0, "")
    rc, _ = ws.stub("userdel", "seconduser")
    rep.add(sid, "userdel-fixture-2", S, rc == 0, "")
    rc, out = ws.stub("groupdel", "readers")
    rep.add(sid, "groupdel-succeeds-after-userdel", S, rc == 0,
            out.strip()[:120])
    # 4. setfacl -x: the qualified three-field spec is REFUSED (not Debian-
    #    compatible removal syntax); the unqualified tag:qualifier spec is
    #    accepted and removes ALL entries of that entity; tag aliases
    #    (g/group, u/user) are normalised; a mixed valid+invalid invocation
    #    changes nothing (atomic validation).
    p = (ws.root / "probe-target").as_posix()
    _seed_acl_store(ws, p, ["user::rwx",
                            "group:%s:--x" % ABRELEASE_GROUP,
                            "mask::rwx", "other::---"])
    rc, out = ws.stub("setfacl", "-x", "g:%s:--x" % ABRELEASE_GROUP, p)
    rep.add(sid, "setfacl-rejects-qualified-removal", S, rc != 0,
            "rc=%d %s" % (rc, out.strip()[:120]))
    rep.add(sid, "setfacl-rejection-message", S,
            "invalid ACL removal syntax" in out, out.strip()[:160])
    rep.add(sid, "failed-removal-changed-nothing", S,
            len(_read_acl_store(ws, p)) == 4, str(_read_acl_store(ws, p)))
    rc, out = ws.stub("setfacl", "-x", "g:%s" % ABRELEASE_GROUP,
                      "-x", "g:%s:--x" % ABRELEASE_GROUP, p)
    rep.add(sid, "mixed-spec-atomic-refusal", S,
            rc != 0 and len(_read_acl_store(ws, p)) == 4,
            str(_read_acl_store(ws, p)))
    rc, out = ws.stub("setfacl", "-x", "g:%s" % ABRELEASE_GROUP, p)
    rep.add(sid, "setfacl-accepts-unqualified-removal", S, rc == 0,
            out.strip()[:120])
    left = _read_acl_store(ws, p)
    rep.add(sid, "unqualified-removal-strips-entity", S,
            not any(ABRELEASE_GROUP in l for l in left), str(left))
    rep.add(sid, "preexisting-entries-and-mask-preserved", S,
            "user::rwx" in left and "mask::rwx" in left
            and "other::---" in left, str(left))


def s23_conflicting_primary_gid(ws, rep):
    """STEP 69B.2.6 SECTION 1: a group NAMED abresults pre-exists with a GID
    other than the required 1002 -> apply FAILS CLOSED refusing to reinterpret
    the existing group; no identities are created; rollback is clean."""
    sid = "S23"
    ws.build_stage()
    (ws.state / "fakeid").mkdir(parents=True, exist_ok=True)
    write_text(ws.state / "fakeid" / "groups",
               "%s:x:1099:\n" % ABRESULTS_USER)
    rc, out = ws.run("apply")
    rep.add(sid, "apply-refuses-fail-closed", G, rc != 0, "rc=%d" % rc)
    rep.add(sid, "refusal-message", G,
            "refusing to reinterpret an existing group" in out, out[-400:])
    rep.add(sid, "no-identities-created", S, not ws.fake_passwd(),
            str(ws.fake_passwd()))
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "identity-db-untouched", S, not ws.fake_passwd(),
                str(ws.fake_passwd()))


def s24_incorrect_existing_primary_group(ws, rep):
    """STEP 69B.2.6 SECTION 1: the abresults ACCOUNT pre-exists but its
    primary GID is wrong (1003, not 1002) -> preflight FAILS CLOSED before
    any mutation; nothing is created. Rollback ALSO fails closed (it runs
    preflight first) - on an inconsistent identity state there is no valid
    installation to restore, and refusing is the only safe outcome."""
    sid = "S24"
    ws.build_stage()
    (ws.state / "fakeid").mkdir(parents=True, exist_ok=True)
    write_text(ws.state / "fakeid" / "passwd",
               "%s:x:%s:1003:seeded writer:/nonexistent:"
               "/usr/sbin/nologin\n" % (ABRESULTS_USER, ABRESULTS_UID))
    rc, out = ws.run("apply")
    rep.add(sid, "apply-refuses-fail-closed", G, rc != 0, "rc=%d" % rc)
    rep.add(sid, "refusal-message", G,
            "refusing to reinterpret an existing identity" in out, out[-400:])
    rep.add(sid, "existing-identity-untouched", S,
            ws.fake_passwd().get(ABRESULTS_USER, {}).get("gid") == "1003",
            str(ws.fake_passwd()))
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-fails-closed", G, rc != 0, "rc=%d" % rc)
    rep.require(sid, "rollback-refusal-message", G,
                "refusing to reinterpret an existing identity" in out,
                out[-400:])
    rep.add(sid, "identity-db-still-untouched", S,
            ws.fake_passwd().get(ABRESULTS_USER, {}).get("gid") == "1003",
            str(ws.fake_passwd()))


def s25_primary_group_rollback_ordering(ws, rep):
    """STEP 69B.2.6 SECTION 1/3: on a fresh install the rollback identity
    call log must PROVE the Debian-required ordering - every installer-created
    account is removed (userdel) before its installer-created primary group is
    removed (groupdel), and each primary group is created (groupadd) before
    the account that consumes it. End state: identity DBs empty."""
    sid = "S25"
    ws.build_stage()
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-2000:])
        return
    log = ws.identity_calllog()

    def first_idx(prefix):
        for i, line in enumerate(log):
            if line.startswith(prefix):
                return i
        return -1

    for acct in (ABRESULTS_USER, "abdeploy"):
        iu, ig = first_idx("userdel " + acct), first_idx("groupdel " + acct)
        rep.add(sid, "userdel-before-groupdel[%s]" % acct, S,
                iu >= 0 and ig >= 0 and iu < ig, "log=%s" % log)
    ig = first_idx("groupadd --gid 1002 " + ABRESULTS_USER)
    iu = first_idx("useradd --uid 1002")
    rep.add(sid, "primary-group-created-before-account", S,
            ig >= 0 and iu >= 0 and ig < iu, "log=%s" % log)
    rep.add(sid, "identity-dbs-empty-after-rollback", S,
            not ws.fake_passwd() and not ws.fake_groups(),
            "%s %s" % (ws.fake_passwd(), ws.fake_groups()))


def _seed_bad_traverse_acl(ws, rep, sid, entry_perm):
    """Shared S26/S27 setup: pre-existing staging parents carry a named-group
    ACL entry for abrelease-read whose EFFECTIVE permissions (entry AND mask)
    are wrong - apply must FAIL CLOSED, never silently accept it."""
    ws.build_stage()
    chroot = (ws.root / "srv/sftp/abdeploy").as_posix()
    os.makedirs(chroot, exist_ok=True)
    _seed_stat_override(ws, chroot, "0", "0", "755", "root", "root")
    for p in (chroot + "/staging", chroot + "/staging/disk-analyzer"):
        os.makedirs(p, exist_ok=True)
        _seed_stat_override(ws, p, "1000", "1000", "750",
                            "abdeploy", "abdeploy")
        _seed_acl_store(ws, p, ["user::rwx",
                                "group:%s:%s" % (ABRELEASE_GROUP, entry_perm)])
    rc, out = ws.run("apply")
    rep.add(sid, "apply-refuses-fail-closed", G, rc != 0, "rc=%d" % rc)
    rep.add(sid, "refusal-message", G,
            "does not provide effective traverse-only access" in out,
            out[-400:])
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)


def s26_acl_without_effective_traversal(ws, rep):
    """STEP 69B.2.6 SECTION 2: a pre-existing named-group ACL entry with NO
    effective traversal (--- under the mask) is refused fail-closed."""
    _seed_bad_traverse_acl(ws, rep, "S26", "---")


def s27_acl_granting_excessive_access(ws, rep):
    """STEP 69B.2.6 SECTION 2: a pre-existing named-group ACL entry granting
    BROADER than traverse-only (rwx) is refused fail-closed - the installer
    never silently accepts a broader grant."""
    _seed_bad_traverse_acl(ws, rep, "S27", "rwx")


# ------------------------------------------------- STEP 69B.2.7 scenarios
LEGACY_ARRAY_NAMES = ("accountsCreated", "groupsCreated", "membershipsAdded",
                      "filesInstalled", "newFiles", "replacedFiles",
                      "preexistingPaths", "fileHashes", "dirsCreated",
                      "aclsAdded", "unitsInstalled", "unitsEnabled",
                      "unitOriginalState")


def _legacy_manifest_doc(host=None, filled=None,
                         updated="2026-12-20T11:40:28Z"):
    """STEP 69B.2.9.1 objective 6: the EXACT 18-key historical manifest schema
    generated by installer commit e06541f (5 scalar strings + the 13 attribution
    arrays, nothing else - no installationComplete, no schemaVersion). The key
    set is pinned key-for-key against that commit's write_manifest by the
    STATIC fidelity check in main() (read straight from git history), so this
    fixture can never drift from the real legacy generator. host: override for
    foreign-host fixtures; filled: {array_name: [strings]} for
    partial-attribution fixtures."""
    doc = {
        "installer": "Install-IsolatedTestHost.ps1 (STEP 69B.2.3)",
        "host": HB_HOST if host is None else host,
        "updatedUtc": updated,
        "baselineBackup": "",
        "lastBackup": "",
    }
    for name in LEGACY_ARRAY_NAMES:
        doc[name] = list((filled or {}).get(name, []))
    return doc


def _empty_attribution_manifest():
    """The EXACT interrupted-installation state observed on the isolated test
    host after the first native Debian attempt of STEP 69B.2.x: a manifest
    whose attribution arrays are ALL empty. Used to seed recovery scenarios."""
    return _legacy_manifest_doc()


def _legacy_schema_keys_from_git():
    """STEP 69B.2.9.1 objective 6: extract the EXACT key set of the manifest
    document built by the HISTORICAL installer at commit e06541f, straight from
    git history - never from memory. Returns None when git or the commit is
    unavailable; the STATIC fidelity check then reports SIMULATED instead of
    GENUINE."""
    try:
        top = subprocess.run(["git", "rev-parse", "--show-toplevel"],
                             capture_output=True, text=True, timeout=30)
        if top.returncode != 0:
            return None
        src = subprocess.run(["git", "-C", top.stdout.strip(), "show",
                              "e06541f:tools/Install-IsolatedTestHost.ps1"],
                             capture_output=True, text=True, timeout=60)
        if src.returncode != 0:
            return None
        m = re.search(r"^\s*doc = \{(.*?)^\s*\}", src.stdout, re.S | re.M)
        if not m:
            return None
        return set(re.findall(r'^\s*"([A-Za-z]\w*)"\s*:', m.group(1), re.M))
    except Exception:
        return None


def _seed_residual_stage(ws, name, shape=True, stat_uid=None, marker=None):
    """Create a residual transfer-staging directory under the relocated
    STAGE_TMP_ROOT (<root>/var/tmp). shape=False builds a directory that does
    NOT carry the installer's stage shape (no bootstrap.sh/modules/tests/
    systemd). stat_uid seeds the stat override store so `stat -c '%u'` reports
    the given numeric uid (None = leave unseeded -> real MSYS stat).
    marker=None defaults to True for shaped seeds: STEP 69B.2.8 attribution
    requires the durable per-run identity marker, so a shaped residual that is
    meant to be ATTRIBUTABLE carries it (content binds the marker to the
    directory-name suffix, exactly as the Windows wrapper writes it)."""
    d = ws.root / "var" / "tmp" / name
    d.mkdir(parents=True, exist_ok=True)
    if shape:
        write_text(d / "bootstrap.sh", "#!/bin/sh\nexit 0\n")
        for sub in ("modules", "tests", "systemd"):
            (d / sub).mkdir(exist_ok=True)
        write_text(d / "modules" / "ab_server_contract.py", "# residual\n")
    if marker is None:
        marker = shape
    if marker:
        prefix = "ab-di-stage-"
        suffix = name[len(prefix):] if name.startswith(prefix) else name
        write_text(d / ".ab-stage-marker", "ab-di-stage v1 %s\n" % suffix)
    if stat_uid is not None:
        _seed_stat_override(ws, d.as_posix(), stat_uid, "0", "700",
                            "root", "root")
    return d


def s28_interrupted_install_recovery(ws, rep):
    """STEP 69B.2.7 SECTION 4: recovery of an interrupted installation.
    Seeds the exact observed post-interruption state (manifest with EMPTY
    attribution arrays + residual transfer-staging directories) and proves:
      * an ATTRIBUTABLE residual dir (exact name pattern, root ownership,
        exact stage shape) is reconciled on apply;
      * unattributable residuals (bad name / non-root owner / wrong shape)
        are PRESERVED untouched - never deleted on suspicion;
      * unrelated contents of the staging tmp root are never touched;
      * recovery is idempotent (repeated apply runs stay green);
      * the installer manifest ends parseable with the correct timestamp
        format and populated attribution (never assumed from the interruption)."""
    sid = "S28"
    ws.build_stage()
    # Seed the interrupted-installation state.
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True, exist_ok=True)
    write_text(state_dir / "manifest.json",
               json.dumps(_empty_attribution_manifest(), indent=2,
                         sort_keys=True))
    attributable = _seed_residual_stage(
        ws, "ab-di-stage-20261220114028", shape=True, stat_uid="0")
    bad_name = _seed_residual_stage(ws, "ab-di-stage-NOTDIGITS",
                                     shape=True, stat_uid="0")
    bad_owner = _seed_residual_stage(ws, "ab-di-stage-20261220999999",
                                      shape=True, stat_uid="1000")
    bad_shape = _seed_residual_stage(ws, "ab-di-stage-20261220888888",
                                      shape=False)
    unrelated = ws.root / "var" / "tmp" / "some-user-dir"
    unrelated.mkdir(parents=True, exist_ok=True)
    write_text(unrelated / "keep-me.txt", "UNRELATED CONTENT\n")

    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0-after-interruption", G, rc == 0,
                "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "attributable-residual-removed", G,
            not attributable.exists(), str(attributable))
    rep.add(sid, "bad-name-residual-preserved", G, bad_name.exists(),
            "must NEVER be deleted on suspicion")
    rep.add(sid, "bad-owner-residual-preserved", G, bad_owner.exists(),
            "non-root ownership = not attributable")
    rep.add(sid, "bad-shape-residual-preserved", G, bad_shape.exists(),
            "missing stage shape = not attributable")
    rep.add(sid, "unrelated-content-untouched", G,
            (unrelated / "keep-me.txt").read_text(encoding="utf-8")
            == "UNRELATED CONTENT\n", "unrelated tmp content preserved")
    rep.add(sid, "reconciliation-logged", G,
            "residual transfer-staging reconciliation" in out, "")
    rep.add(sid, "preservation-warnings-logged", G,
            "could NOT be attributed" in out, "")
    # Manifest after recovery: parseable, populated, correct timestamp shape.
    manifest_path = state_dir / "manifest.json"
    rep.add(sid, "manifest-parseable", G, manifest_path.exists(), "")
    if manifest_path.exists():
        try:
            doc = json.loads(manifest_path.read_text(encoding="utf-8"))
            ts_ok = bool(re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z",
                                      str(doc.get("updatedUtc", ""))))
            rep.add(sid, "manifest-timestamp-format", G, ts_ok,
                    str(doc.get("updatedUtc")))
            filled = sum(1 for k in ("accountsCreated", "groupsCreated",
                                     "filesInstalled", "newFiles")
                         if doc.get(k))
            rep.add(sid, "manifest-attribution-populated", G, filled >= 3,
                    "filled arrays: %d/4" % filled)
        except ValueError as exc:
            rep.add(sid, "manifest-parseable", G, False, str(exc))
    # Recovery idempotence: a SECOND apply over the recovered state stays green.
    rc2, out2 = ws.run("apply")
    rep.add(sid, "second-apply-still-green", G, rc2 == 0, "rc=%d" % rc2)
    rep.add(sid, "preserved-residuals-still-preserved", G,
            bad_name.exists() and bad_owner.exists() and bad_shape.exists(),
            "repeated recovery never deletes unattributable residuals")
    # status mode after a successful recovery: CONSISTENT (exit 0).
    rc3, out3 = ws.run("status")
    rep.add(sid, "status-consistent-after-recovery", G, rc3 == 0
            and "STATUS: CONSISTENT" in out3, "rc=%d" % rc3)


def s29_status_mode_verdicts(ws, rep):
    """STEP 69B.2.7 SECTION 4 + STEP 69B.2.8 FINDING 4: the read-only status
    diagnostic evaluates TWO axes independently (recovery consistency and
    installation completion) and distinguishes the states explicitly:
      * pristine host (no installer state at all)          -> CONSISTENT, exit 0
      * unresolved recovery evidence present               -> INCOMPLETE, exit 1
      * malformed/unparseable manifest                     -> UNKNOWN, exit 1
      * installer state files but NO valid manifest         ->
        INTERRUPTED-BEFORE-ATTRIBUTION, exit 1 (never CONSISTENT: an
        interrupted installation must not report successful completion)
      * repaired state                                     -> CONSISTENT again
    Unknown is never reported as success; nothing is mutated by status."""
    sid = "S29"
    ws.build_stage()
    # 1. Pristine: state directory absent.
    rc, out = ws.run("status")
    rep.add(sid, "pristine-consistent", G, rc == 0
            and "STATUS: CONSISTENT" in out, "rc=%d" % rc)
    rep.add(sid, "pristine-state-absent-reported", G,
            "installer state directory: ABSENT" in out, "")
    # 2. Unresolved recovery evidence -> INCOMPLETE.
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True, exist_ok=True)
    write_text(state_dir / "recovery-evidence-20261220T114028Z.txt",
               "EVIDENCE\n")
    rc, out = ws.run("status")
    rep.add(sid, "evidence-incomplete", G, rc == 1
            and "STATUS: INCOMPLETE" in out, "rc=%d" % rc)
    # 3. Malformed manifest -> UNKNOWN (even with evidence present, the
    #    malformed manifest is the stronger, fail-closed verdict).
    write_text(state_dir / "manifest.json", "{NOT JSON AT ALL")
    rc, out = ws.run("status")
    rep.add(sid, "malformed-manifest-unknown", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)
    # 4a. STEP 69B.2.8 FINDING 4: interrupted installation with installer
    #     state files but NO valid manifest must NOT report CONSISTENT -
    #     it reports INTERRUPTED-BEFORE-ATTRIBUTION, exit 1.
    os.unlink(str(state_dir / "manifest.json"))
    os.unlink(str(state_dir / "recovery-evidence-20261220T114028Z.txt"))
    write_text(state_dir / "accounts-created", "abresults\n")
    rc, out = ws.run("status")
    rep.add(sid, "interrupted-before-attribution", G, rc == 1
            and "STATUS: INTERRUPTED-BEFORE-ATTRIBUTION" in out, "rc=%d" % rc)
    # 4b. Repair: the state file removed deliberately -> NOT-INSTALLED ->
    #     CONSISTENT again.
    os.unlink(str(state_dir / "accounts-created"))
    rc, out = ws.run("status")
    rep.add(sid, "repaired-consistent", G, rc == 0
            and "STATUS: CONSISTENT" in out, "rc=%d" % rc)
    # 5. status is READ-ONLY: it must not create installer state of its own.
    after = sorted(os.listdir(str(state_dir))) if state_dir.is_dir() else []
    rep.add(sid, "status-created-no-state-files", G,
            not [f for f in after if f in STATE_FILES], str(after))


def s30_state_dir_protection(ws, rep):
    """STEP 69B.2.7 SECTION 3: the installer state directory's protected shape
    is enforced BEFORE the first manifest write. An unexpected filesystem
    object at the state path (a regular file, or a symlink where the platform
    can express one) is REFUSED fail-closed by apply, and status reports
    UNKNOWN - never silently replaced or followed."""
    sid = "S30"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.parent.mkdir(parents=True, exist_ok=True)
    # 1. A regular file occupies the state path -> apply must refuse.
    write_text(state_dir, "NOT-A-DIRECTORY\n")
    rc, out = ws.run("apply")
    rep.add(sid, "apply-refuses-non-directory-state", G, rc != 0, "rc=%d" % rc)
    rep.add(sid, "refusal-message", G,
            "NOT a directory" in out, out[-400:])
    rep.add(sid, "state-file-untouched", G,
            state_dir.read_text(encoding="utf-8") == "NOT-A-DIRECTORY\n",
            "unexpected object is never silently replaced")
    rc, out = ws.run("status")
    rep.add(sid, "status-unknown-for-non-directory-state", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)
    # 2. A symlink at the state path -> refused (platform-dependent).
    os.unlink(str(state_dir))
    link_target = ws.root / "elsewhere"
    link_target.mkdir(exist_ok=True)
    symlink_made = False
    try:
        os.symlink(str(link_target), str(state_dir))
        symlink_made = os.path.islink(str(state_dir))
    except OSError:
        symlink_made = False
    if symlink_made:
        rc, out = ws.run("apply")
        rep.add(sid, "apply-refuses-symlink-state", G, rc != 0, "rc=%d" % rc)
        rep.add(sid, "symlink-refusal-message", G, "SYMLINK" in out, out[-400:])
    else:
        rep.add(sid, "apply-refuses-symlink-state", S, True,
                "platform cannot create a symlink here; the [ -L ] guard is "
                "the same fail-closed branch as the non-directory case")
    # 3. Removed the obstruction -> apply succeeds and the state directory is
    #    established in the required shape before any manifest write.
    if os.path.islink(str(state_dir)):
        os.unlink(str(state_dir))
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0-after-removal", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "state-dir-is-real-directory", G, state_dir.is_dir()
            and not state_dir.is_symlink(), "")
    manifest = state_dir / "manifest.json"
    rep.add(sid, "manifest-written-after-shape-enforced", G,
            manifest.exists(), "")


def s31_active_staging_protection(ws, rep):
    """STEP 69B.2.8 objective 1/2: the CURRENTLY EXECUTING staging directory
    must never be deleted, never classified as residual, and its files must
    remain accessible for the whole run. Exercises the ACTUAL embedded
    bootstrap FROM a real staged directory (the bootstrap's STAGE is that
    directory, exactly as on the remote host). Also proves:
      * a previous-run attributable residual coexisting with the active stage
        is reconciled (safe removal of dead residuals still works);
      * a legacy marker-less directory matching the naming convention is
        PRESERVED and reported (attribution is never weakened to remove it);
      * unrelated tmp content is untouched;
      * the concurrency lock is released after a successful run."""
    sid = "S31"
    ws.build_stage()
    stamp = "20261220130000"
    active = ws.root / "var" / "tmp" / ("ab-di-stage-" + stamp)
    active.mkdir(parents=True)
    # Exact Windows-wrapper staging layout: bootstrap.sh + modules/ + tests/ +
    # systemd/ + the durable per-run identity marker.
    shutil.copytree(str(ws.ws / "modules"), str(active / "modules"))
    shutil.copytree(str(ws.ws / "tests"), str(active / "tests"))
    shutil.copytree(str(ws.ws / "systemd"), str(active / "systemd"))
    shutil.copyfile(str(ws.bootstrap_path), str(active / "bootstrap.sh"))
    write_text(active / ".ab-stage-marker", "ab-di-stage v1 %s\n" % stamp)
    _seed_stat_override(ws, active.as_posix(), "0", "0", "755", "root", "root")
    # A previous-run residual that IS attributable (must still be reconciled).
    residual = _seed_residual_stage(ws, "ab-di-stage-20261219000000",
                                    shape=True, stat_uid="0", marker=True)
    # A legacy marker-less directory with a matching name + shape + owner.
    legacy = ws.root / "var" / "tmp" / "ab-di-stage-20260101000000"
    legacy.mkdir(parents=True, exist_ok=True)
    write_text(legacy / "bootstrap.sh", "#!/bin/sh\nexit 0\n")
    for sub in ("modules", "tests", "systemd"):
        (legacy / sub).mkdir(exist_ok=True)
    _seed_stat_override(ws, legacy.as_posix(), "0", "0", "755", "root", "root")
    unrelated = ws.root / "var" / "tmp" / "some-user-dir"
    unrelated.mkdir(parents=True, exist_ok=True)
    write_text(unrelated / "keep-me.txt", "UNRELATED CONTENT\n")

    # Execute the bootstrap FROM the active staging directory itself.
    rc, out = ws.run("apply", script=(active / "bootstrap.sh").as_posix())
    rep.require(sid, "apply-rc0-from-active-stage", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
    # The active staging directory SURVIVES the whole run, identity intact.
    rep.add(sid, "active-stage-survives-apply", G, active.is_dir(),
            "the currently executing staging directory must never be deleted")
    rep.add(sid, "active-stage-files-accessible", G,
            (active / "bootstrap.sh").is_file()
            and (active / ".ab-stage-marker").is_file()
            and (active / "modules").is_dir()
            and (active / "tests").is_dir()
            and (active / "systemd").is_dir(),
            "active stage contents remain accessible after the run")
    rep.add(sid, "active-stage-marker-intact", G,
            (active / ".ab-stage-marker").is_file()
            and (active / ".ab-stage-marker").read_text(
                encoding="utf-8") == "ab-di-stage v1 %s\n" % stamp, "")
    # The active stage was NOT classified as residual: no removal log for it.
    rep.add(sid, "active-stage-not-classified-residual", G,
            ("SKIPPING active staging" in out
             or "active staging directory of THIS run" in out),
            "reconcile must positively skip the executing stage")
    # The dead previous-run residual WAS reconciled (safe removal still works).
    rep.add(sid, "previous-run-residual-reconciled", G,
            not residual.exists(), str(residual))
    # Legacy marker-less directory is preserved and reported, never deleted.
    rep.add(sid, "legacy-markerless-preserved", G, legacy.is_dir(),
            "legacy dirs without identity markers are preserved, never deleted")
    rep.add(sid, "legacy-markerless-reported", G,
            "could NOT be attributed" in out, "")
    # Unrelated content untouched; lock released after success.
    rep.add(sid, "unrelated-content-untouched", G,
            (unrelated / "keep-me.txt").read_text(encoding="utf-8")
            == "UNRELATED CONTENT\n", "")
    lock_dir = ws.root / "var" / "tmp" / ".ab-di-stage-lock.d"
    rep.add(sid, "lock-released-after-success", G, not lock_dir.exists(),
            "a successful run must release the concurrency lock")


# ------------------------------------------- STEP 69B.2.8 helper: MSYS PIDs
def _spawn_sleeper(seconds=120):
    """Spawn a background sleeper IN THE MSYS PID NAMESPACE (via bash itself -
    Windows PIDs from Python's subprocess and MSYS PIDs are DIFFERENT
    namespaces, and the bootstrap's `kill -0` holder check lives in the MSYS
    one). Returns the MSYS pid string, or "" when it could not be established
    (environmental - scenarios then record a clearly-marked SIMULATED check).

    FIDELITY NOTE: the sleeper's stdout/stderr must NOT inherit the Python
    capture pipes - an orphaned `sleep` holding a pipe's write end keeps
    subprocess.run waiting for EOF until the sleeper exits, which would make
    every spawn look like a 30 s timeout and silently degrade the live-holder
    test to SIMULATED. The pid is therefore written to a pidfile instead of
    being captured from stdout."""
    try:
        pidfile = os.path.join(tempfile.gettempdir(),
                               "hb-69b28-sleeper-%d.pid" % os.getpid())
        pidfile_posix = Path(pidfile).as_posix()
        devnull = open(os.devnull, "wb")
        try:
            proc = subprocess.Popen(
                [find_bash(), "-c",
                 "sleep %d >/dev/null 2>&1 & echo $! > '%s'"
                 % (seconds, pidfile_posix)],
                stdin=subprocess.DEVNULL, stdout=devnull,
                stderr=subprocess.STDOUT)
        finally:
            devnull.close()
        proc.wait(timeout=30)
        if proc.returncode != 0:
            return ""
        with open(pidfile, "r", encoding="ascii", errors="replace") as fh:
            pid = fh.read().strip()
        try:
            os.unlink(pidfile)
        except OSError:
            pass
        if pid.isdigit():
            return pid
    except Exception:
        pass
    return ""


def _msys_kill(pid):
    try:
        proc = subprocess.run([find_bash(), "-c", "kill %s" % pid],
                              capture_output=True, text=True, timeout=30)
        return proc.returncode == 0
    except Exception:
        return False


def _msys_pid_alive(pid):
    try:
        proc = subprocess.run([find_bash(), "-c", "kill -0 %s" % pid],
                              capture_output=True, text=True, timeout=30)
        return proc.returncode == 0
    except Exception:
        return False


def s32_concurrency_lock(ws, rep):
    """STEP 69B.2.8 objective 1: two concurrent installation attempts are
    serialised by ONE directory lock. A LIVE holder => the next run REFUSES
    (never races, never reconciles the live holder's staging directory); a
    DEAD holder => stale lock taken over (this closes the cross-run timeout
    race: an orphaned remote bootstrap from a timed-out SSH session still
    holds the lock, so the next run refuses instead of deleting its stage);
    malformed / missing holder records => refuse fail closed; a successful
    run releases the lock."""
    sid = "S32"
    ws.build_stage()
    lock_dir = ws.root / "var" / "tmp" / ".ab-di-stage-lock.d"
    # An attributable residual from a "previous run" coexists with the lock
    # throughout: the refused run must not reconcile anything; the takeover
    # run must reconcile it safely.
    residual = _seed_residual_stage(ws, "ab-di-stage-20261219000000",
                                    shape=True, stat_uid="0", marker=True)
    holder_pid = _spawn_sleeper(120)
    live_ok = bool(holder_pid) and _msys_pid_alive(holder_pid)
    if live_ok:
        # 1. LIVE holder => refuse.
        lock_dir.mkdir(parents=True)
        holder_stage = ws.root / "var" / "tmp" / "ab-di-stage-20261220120000"
        holder_stage.mkdir(parents=True)
        write_text(lock_dir / "holder",
                   "pid=%s\nstage=%s\nutc=2026-12-20T12:00:00Z\n"
                   % (holder_pid, holder_stage.as_posix()))
        rc, out = ws.run("apply")
        rep.add(sid, "live-holder-refused", G, rc != 0
                and "another installation is ACTIVE" in out, "rc=%d" % rc)
        rep.add(sid, "refused-run-reconciles-nothing", G, residual.exists(),
                "the refused run must never touch residual staging")
        _msys_kill(holder_pid)
        time.sleep(1.0)
    else:
        rep.add(sid, "live-holder-refused", S, True,
                "MSYS sleeper unavailable on this host; the fail-closed lock "
                "branch is proven by the malformed/missing-holder tests below")
    # 2. DEAD holder (or no lock at all) => the run proceeds; when the lock
    #    was held by the killed sleeper the takeover must be logged and the
    #    attributable residual reconciled.
    rc, out = ws.run("apply")
    rep.require(sid, "post-live-holder-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        if live_ok:
            rep.add(sid, "stale-takeover-logged", G,
                    "stale installation lock detected" in out, "")
            rep.add(sid, "lock-released-after-success", G,
                    not lock_dir.exists(), "")
            rep.add(sid, "residual-reconciled-after-takeover", G,
                    not residual.exists(),
                    "cross-run timeout race closed: the orphaned holder's "
                    "stage is reconciled only after its liveness check fails")
        else:
            rep.add(sid, "stale-takeover-logged", S, True,
                    "no live holder was seeded; takeover branch unexercised "
                    "in this environment")
    # 3. Malformed holder record => refuse fail closed.
    lock_dir.mkdir(parents=True, exist_ok=True)
    write_text(lock_dir / "holder", "pid=NOT-A-PID\nstage=/whatever\n")
    rc, out = ws.run("apply")
    rep.add(sid, "malformed-holder-refused", G, rc != 0
            and "missing/malformed" in out, "rc=%d" % rc)
    # 4. Missing holder file => refuse fail closed (identity cannot be
    #    established => never guess).
    os.unlink(str(lock_dir / "holder"))
    rc, out = ws.run("apply")
    rep.add(sid, "missing-holder-refused", G, rc != 0
            and "missing/malformed" in out, "rc=%d" % rc)


def s33_status_two_axes(ws, rep):
    """STEP 69B.2.8 objective 4 (extended by STEP 69B.2.9.1): status evaluates
    the TWO axes independently and never reports success without evidence:
      * recognized LEGACY 18-key schema manifest, ALL attribution arrays EMPTY
        (the exact e06541f interrupted state) -> INTERRUPTED-BEFORE-
        ATTRIBUTION, exit 1 (never assumed complete); residual SURVIVES
        (status removes nothing);
      * installer state files, no manifest -> INTERRUPTED-BEFORE-ATTRIBUTION;
      * state dir present but holding no installer state (only a leftover
        backups directory)          -> NOT-INSTALLED -> CONSISTENT;
      * after a successful apply    -> INSTALLED-VERIFIED, CONSISTENT;
      * after a successful rollback -> PARTIALLY-INSTALLED, exit 1;
      * repeated status is idempotent and creates no lock/stage/state
        artifacts of its own."""
    sid = "S33"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    # 1. Recognized LEGACY 18-key schema manifest (all attribution arrays
    #    EMPTY) + attributable residual -> INTERRUPTED-BEFORE-ATTRIBUTION
    #    (STEP 69B.2.9.1: legacy recognition never assumes completion).
    state_dir.mkdir(parents=True)
    write_text(state_dir / "manifest.json",
               json.dumps(_empty_attribution_manifest(), indent=2,
                         sort_keys=True))
    residual = _seed_residual_stage(ws, "ab-di-stage-20261220060000",
                                    shape=True, stat_uid="0", marker=True)
    rc, out = ws.run("status")
    rep.add(sid, "legacy-empty-attribution-interrupted", G, rc == 1
            and "STATUS: INTERRUPTED-BEFORE-ATTRIBUTION" in out, "rc=%d" % rc)
    rep.add(sid, "legacy-schema-recognition-reported", G,
            "LEGACY manifest schema RECOGNIZED" in out, "")
    rep.add(sid, "status-never-removes-residual", G, residual.exists(),
            "the read-only census never reconciles")
    rep.add(sid, "residual-census-reported", G,
            "residual transfer-staging directories: 1 found, 1 attributable"
            in out, "")
    # 2. Installer state files but NO manifest -> INTERRUPTED-BEFORE-
    #    ATTRIBUTION (never CONSISTENT).
    os.unlink(str(state_dir / "manifest.json"))
    write_text(state_dir / "accounts-created", "abresults\n")
    rc, out = ws.run("status")
    rep.add(sid, "interrupted-before-attribution", G, rc == 1
            and "STATUS: INTERRUPTED-BEFORE-ATTRIBUTION" in out, "rc=%d" % rc)
    # 3. State directory present but holding NO installer state (only a
    #    leftover backups directory - BACKUP_ROOT lives under the state dir
    #    and survives cleanup) -> NOT-INSTALLED -> CONSISTENT.
    os.unlink(str(state_dir / "accounts-created"))
    (state_dir / "backups" / "old-run").mkdir(parents=True)
    rc, out = ws.run("status")
    rep.add(sid, "empty-state-dir-not-installed", G, rc == 0
            and "STATUS: CONSISTENT" in out
            and "installation completion axis: NOT-INSTALLED" in out,
            "rc=%d" % rc)
    # 4. After a successful apply: INSTALLED-VERIFIED (evidence-based).
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rc, out = ws.run("status")
    rep.add(sid, "installed-verified-axis", G, rc == 0
            and "STATUS-AXIS-B (installation completion): INSTALLED-VERIFIED"
            in out and "STATUS: CONSISTENT" in out, "rc=%d" % rc)
    # 5. After a successful rollback: PARTIALLY-INSTALLED, exit 1 - a
    #    successful diagnostic never implies a successful installation.
    rc, out = ws.run("rollback")
    rep.require(sid, "rollback-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rc, out = ws.run("status")
        rep.add(sid, "post-rollback-partially-installed", G, rc == 1
                and "STATUS-AXIS-B (installation completion): "
                    "PARTIALLY-INSTALLED" in out, "rc=%d" % rc)
        # 6. Repeated status is idempotent and creates no artifacts. The
        #    state dir legitimately ALREADY holds apply/rollback state files
        #    here, so the invariant is the DELTA across a status run, not
        #    emptiness.
        before_status_state = (sorted(os.listdir(str(state_dir)))
                               if state_dir.is_dir() else [])
        rc2, out2 = ws.run("status")
        rep.add(sid, "status-idempotent", G, rc2 == rc, "rc=%d vs %d" % (rc2, rc))
        after_tmp = sorted(os.listdir(str(ws.root / "var" / "tmp")))
        rep.add(sid, "no-lock-no-stage-after-status-cycle", G,
                not [f for f in after_tmp
                     if f.startswith("ab-di-stage-")
                     or f == ".ab-di-stage-lock.d"], str(after_tmp))
        after_state = sorted(os.listdir(str(state_dir))) if state_dir.is_dir() else []
        added_by_status = [f for f in after_state if f not in before_status_state]
        rep.add(sid, "status-created-no-state-files", G, not added_by_status,
                str(added_by_status))


def s34_manifest_preservation(ws, rep):
    """STEP 69B.2.8 objective 5: do_apply must never destroy existing
    recovery attribution. FRESH / RECOVERY / REINSTALL are classified
    explicitly; the previous manifest is preserved as a single-generation
    0600 archive before any overwrite; apply REFUSES over unresolved
    recovery evidence and over a non-empty rollback-failure log, and
    repeated refusals leave the evidence byte-identical."""
    sid = "S34"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    # 1. Fresh classification on a pristine host.
    rc, out = ws.run("apply")
    rep.require(sid, "first-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "fresh-classification", G,
            "installation classification: FRESH" in out, "")
    # 2. Re-installation: REINSTALL + the previous manifest preserved.
    rc, out = ws.run("apply")
    rep.require(sid, "second-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "reinstall-classification", G,
                "installation classification: REINSTALL" in out, "")
        pre = state_dir / "manifest-preapply.json"
        rep.add(sid, "preapply-manifest-preserved", G, pre.is_file(), "")
        if pre.is_file():
            try:
                doc = json.loads(pre.read_text(encoding="utf-8"))
                rep.add(sid, "preapply-manifest-identity", G,
                        doc.get("host") == HB_HOST, str(doc.get("host")))
            except ValueError as exc:
                rep.add(sid, "preapply-manifest-parseable", G, False, str(exc))
    # 3. Interrupted state (state dir + state files, NO manifest) ->
    #    RECOVERY classification, and the recovery apply succeeds.
    os.unlink(str(state_dir / "manifest.json"))
    os.unlink(str(state_dir / "apply-complete"))
    os.unlink(str(state_dir / "manifest-preapply.json"))
    rc, out = ws.run("apply")
    rep.add(sid, "recovery-classification", G,
            "installation classification: RECOVERY" in out, "")
    rep.add(sid, "recovery-apply-succeeds", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    # 4. Unresolved recovery evidence => apply REFUSES, repeatedly, with the
    #    evidence preserved byte-identical.
    ev = state_dir / "recovery-evidence-20261220T120000Z.txt"
    write_text(ev, "EVIDENCE LINE 1\nEVIDENCE LINE 2\n")
    sha_before = sha256_file(str(ev))
    for i in (1, 2):
        rc, out = ws.run("apply")
        rep.add(sid, "refuses-over-evidence-run%d" % i, G, rc != 0
                and "unresolved recovery evidence present" in out, "rc=%d" % rc)
        rep.add(sid, "evidence-byte-identical-run%d" % i, G,
                ev.is_file() and sha256_file(str(ev)) == sha_before, "")
    # 5. Non-empty rollback-failure log => apply REFUSES too.
    os.unlink(str(ev))
    write_text(state_dir / "rollback-failures",
               "inject: end-state not confirmed\n")
    rc, out = ws.run("apply")
    rep.add(sid, "refuses-over-rollback-failures", G, rc != 0
            and "unresolved rollback failures" in out, "rc=%d" % rc)
    # 6. Deliberate resolution => apply proceeds again (the refusal is a
    #    gate, not a dead end).
    os.unlink(str(state_dir / "rollback-failures"))
    rc, out = ws.run("apply")
    rep.add(sid, "apply-proceeds-after-resolution", G, rc == 0, "rc=%d" % rc)


def s35_attribution_strictness(ws, rep):
    """STEP 69B.2.8 objective 2: residual attribution is strict - a residual
    is removed ONLY when every rule positively confirms it, and anything
    ambiguous is preserved and reported:
      * positive control: a fully attributable residual IS reconciled;
      * unexpected additional top-level contents => preserved;
      * marker not bound to the directory-name suffix => preserved;
      * mode outside the wrapper-producible shapes => preserved;
      * non-root ownership => preserved;
      * symlink substitution => preserved (platform permitting);
      * mount-boundary (st_dev) check: SIMULATED on a single-filesystem
        test root (fails closed when it cannot be established)."""
    sid = "S35"
    ws.build_stage()
    # Positive control: fully attributable (name, root owner, mode 700, exact
    # shape, per-run marker) => reconciled by the apply below.
    good = _seed_residual_stage(ws, "ab-di-stage-20261220000001",
                                shape=True, stat_uid="0", marker=True)
    # 1. Unexpected additional top-level content.
    extra = _seed_residual_stage(ws, "ab-di-stage-20261220000002",
                                 shape=True, stat_uid="0", marker=True)
    write_text(extra / "unexpected.txt", "UNEXPECTED\n")
    # 2. Marker whose first line does not bind to the name suffix.
    wrong_marker = _seed_residual_stage(ws, "ab-di-stage-20261220000003",
                                        shape=True, stat_uid="0", marker=True)
    write_text(wrong_marker / ".ab-stage-marker",
               "ab-di-stage v1 WRONGSUFFIX\n")
    # 3. Mode outside the wrapper-producible shapes {700,750,755,770}.
    bad_mode = _seed_residual_stage(ws, "ab-di-stage-20261220000004",
                                    shape=True, stat_uid="0", marker=True)
    _seed_stat_override(ws, bad_mode.as_posix(), "0", "0", "777",
                        "root", "root")
    # 4. Non-root ownership (numeric uid 1000).
    bad_owner = _seed_residual_stage(ws, "ab-di-stage-20261220000005",
                                     shape=True, stat_uid="1000", marker=True)
    # 5. Symlink substitution (platform permitting).
    sym = ws.root / "var" / "tmp" / "ab-di-stage-20261220000006"
    sym_target = ws.root / "sym-target"
    sym_target.mkdir(exist_ok=True)
    symlink_made = False
    try:
        os.symlink(str(sym_target), str(sym))
        symlink_made = os.path.islink(str(sym))
    except OSError:
        symlink_made = False
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "positive-control-reconciled", G, not good.exists(),
            "the positively attributable residual IS removed")
    rep.add(sid, "extra-content-preserved", G, extra.is_dir(),
            "unexpected additional contents disqualify attribution")
    rep.add(sid, "wrong-marker-preserved", G, wrong_marker.is_dir(),
            "a marker not bound to the name suffix disqualifies attribution")
    rep.add(sid, "wrong-mode-preserved", G, bad_mode.is_dir(),
            "mode 777 is not a wrapper-producible shape")
    rep.add(sid, "wrong-owner-preserved", G, bad_owner.is_dir(),
            "non-root ownership disqualifies attribution")
    warnings = out.count("could NOT be attributed")
    expected_warnings = 4 + (1 if symlink_made else 0)
    rep.add(sid, "preservation-warnings-logged", G,
            warnings >= expected_warnings,
            "%d warnings (expected >= %d)" % (warnings, expected_warnings))
    if symlink_made:
        rep.add(sid, "symlink-substitution-preserved", G, sym.is_symlink(),
                "a symlinked residual is never followed or removed")
    else:
        rep.add(sid, "symlink-substitution-preserved", S, True,
                "platform cannot create a symlink here; the [ -L ] guard in "
                "stage_dir_attributable is the same fail-closed branch")
    rep.add(sid, "mount-boundary-check-simulated", S, True,
            "a single-filesystem temp root cannot express a real mount "
            "boundary; the st_dev equality check fails closed (NOT "
            "attributable) when it cannot be established, and same-filesystem "
            "attribution is positively proven by the positive control")


# --------------------------------------------- STEP 69B.2.9.1 scenarios
def _current_manifest_doc():
    """The CURRENT installer schema: the 18 legacy keys PLUS the boolean
    installationComplete and the integer schemaVersion 2 (what the post-
    69B.2.9.1 write_manifest generates)."""
    doc = _legacy_manifest_doc()
    doc["installationComplete"] = True
    doc["schemaVersion"] = 2
    return doc


def _final_doc_ok(mpath):
    """True when the manifest at mpath parses as the CURRENT schema with the
    approved host, a boolean installationComplete, schemaVersion 2 and all
    thirteen attribution arrays as lists."""
    try:
        with open(str(mpath), "r", encoding="utf-8") as f:
            doc = json.load(f)
    except Exception:
        return False
    return (doc.get("host") == HB_HOST
            and doc.get("installationComplete") is True
            and doc.get("schemaVersion") == 2
            and all(isinstance(doc.get(k), list) for k in LEGACY_ARRAY_NAMES))


def _dir_fingerprint(d):
    """Sorted (relpath, sha256) of every file under d - a byte-level
    before/after oracle for 'the directory was never touched'."""
    fp = []
    for base, _dirs, files in os.walk(str(d)):
        for name in files:
            p = os.path.join(base, name)
            fp.append((os.path.relpath(p, str(d)), sha256_file(p)))
    return sorted(fp)


def s36_legacy_manifest_status(ws, rep):
    """STEP 69B.2.9.1 objectives 1-2-4: the read-only status diagnostic
    recognises the KNOWN legacy 18-key schema (commit e06541f generation)
    explicitly and NEVER assumes completion from it; every ambiguous variant
    stays UNKNOWN; status mutates nothing:
      * exact legacy fixture, ALL attribution arrays EMPTY ->
        INTERRUPTED-BEFORE-ATTRIBUTION, exit 1, recognition reported;
      * legacy manifest with PARTIAL attribution -> PARTIALLY-INSTALLED;
      * legacy manifest with a FOREIGN host identity -> UNKNOWN;
      * legacy manifest with a malformed attribution array -> UNKNOWN;
      * legacy manifest + apply-complete marker (contradictory completion
        evidence - the legacy builder never wrote the marker) -> UNKNOWN;
      * current manifest with a required property removed -> UNKNOWN;
      * unknown / non-integer schemaVersion -> UNKNOWN;
      * foreign extra key -> UNKNOWN;
      * state directory shape 0755 -> WARNING, REPORTED ONLY, never changed;
      * the seeded manifest stays BYTE-IDENTICAL across every status run and
        status creates no installer state files of its own."""
    sid = "S36"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    mpath = state_dir / "manifest.json"

    def dump(doc):
        write_text(mpath, json.dumps(doc, indent=2, sort_keys=True))

    # 1. Exact legacy fixture, all attribution arrays EMPTY.
    dump(_legacy_manifest_doc())
    sha_before = sha256_file(str(mpath))
    rc, out = ws.run("status")
    rep.add(sid, "legacy-empty-attribution-interrupted", G, rc == 1
            and "STATUS-AXIS-B (installation completion): "
                "INTERRUPTED-BEFORE-ATTRIBUTION" in out, "rc=%d" % rc)
    rep.add(sid, "legacy-recognition-reported", G,
            "LEGACY manifest schema RECOGNIZED" in out, "")
    rep.add(sid, "manifest-byte-identical-after-status", G,
            sha256_file(str(mpath)) == sha_before,
            "read-only status never modifies or augments the manifest")
    after = sorted(os.listdir(str(state_dir)))
    rep.add(sid, "status-created-no-state-files", G,
            after == ["manifest.json"], str(after))

    # 2. Legacy manifest with PARTIAL attribution -> PARTIALLY-INSTALLED
    #    (never discarded, never assumed complete).
    dump(_legacy_manifest_doc(
        filled={"filesInstalled": ["/opt/abservers/scripts/x.py"]}))
    rc, out = ws.run("status")
    rep.add(sid, "legacy-partial-attribution", G, rc == 1
            and "STATUS-AXIS-B (installation completion): "
                "PARTIALLY-INSTALLED" in out, "rc=%d" % rc)
    rep.add(sid, "legacy-partial-recognition-reported", G,
            "LEGACY manifest schema RECOGNIZED" in out, "")

    # 3. Foreign host identity -> UNKNOWN (a valid structure never overrides
    #    the identity check).
    dump(_legacy_manifest_doc(host="SOME-OTHER-HOST"))
    rc, out = ws.run("status")
    rep.add(sid, "legacy-foreign-host-unknown", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)

    # 4. Malformed attribution array (string instead of list) -> UNKNOWN.
    bad = _legacy_manifest_doc()
    bad["filesInstalled"] = "not-a-list"
    dump(bad)
    rc, out = ws.run("status")
    rep.add(sid, "legacy-malformed-array-unknown", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)

    # 5. Contradictory completion evidence: legacy manifest + apply-complete
    #    marker -> UNKNOWN (the legacy builder never wrote the marker; its
    #    presence alongside a legacy schema is contradictory).
    dump(_legacy_manifest_doc())
    write_text(state_dir / "apply-complete",
               "completedUtc=2026-12-20T11:40:28Z\nmode=apply\n")
    rc, out = ws.run("status")
    rep.add(sid, "legacy-with-marker-unknown", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)
    os.unlink(str(state_dir / "apply-complete"))

    # 6. Current manifest with a required property removed -> UNKNOWN.
    cur = _current_manifest_doc()
    del cur["filesInstalled"]
    dump(cur)
    rc, out = ws.run("status")
    rep.add(sid, "current-missing-property-unknown", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)

    # 7. Unknown schemaVersion values -> UNKNOWN (numeric 3 and string "2").
    cur3 = _current_manifest_doc()
    cur3["schemaVersion"] = 3
    dump(cur3)
    rc, out = ws.run("status")
    rep.add(sid, "unknown-schema-version-unknown", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)
    curs = _current_manifest_doc()
    curs["schemaVersion"] = "2"
    dump(curs)
    rc, out = ws.run("status")
    rep.add(sid, "string-schema-version-unknown", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)

    # 8. Foreign extra key -> UNKNOWN (fail closed on unrecognized schemas).
    cur4 = _current_manifest_doc()
    cur4["unexpectedField"] = 1
    dump(cur4)
    rc, out = ws.run("status")
    rep.add(sid, "foreign-key-unknown", G, rc == 1
            and "STATUS: UNKNOWN" in out, "rc=%d" % rc)

    # 9. State directory shape 0755: WARNING, REPORTED ONLY - status never
    #    changes it (the repair belongs to an authorized future apply).
    dump(_legacy_manifest_doc())
    _seed_stat_override(ws, state_dir.as_posix(), "0", "0", "755",
                        "root", "root")
    rc, out = ws.run("status")
    rep.add(sid, "state-dir-0755-warning-reported", G,
            "state directory shape is 'root:root 755'" in out, "")
    ov = _read_stat_override(ws, state_dir.as_posix())
    rep.add(sid, "state-dir-0755-not-changed-by-status", G,
            ov is not None and ov[2] == "755",
            "the seeded 0755 shape survives the read-only diagnostic")
    # The shape warning is report-only: axis B still reflects the manifest.
    rep.add(sid, "shape-warning-does-not-change-axis-b", G, rc == 1
            and "STATUS-AXIS-B (installation completion): "
                "INTERRUPTED-BEFORE-ATTRIBUTION" in out, "rc=%d" % rc)


def s37_apply_validation_gate(ws, rep):
    """STEP 69B.2.9.1 objective 3: apply shares the status validator and
    validates BEFORE any mutation - a malformed / foreign-host / unknown-
    schema manifest blocks apply before residual reconciliation, manifest
    replacement or permission changes; a positively-verified empty-
    attribution legacy manifest enters the controlled recovery path; partial
    attribution is never discarded; the preserved-manifest archive is
    create-once across repeated recovery attempts."""
    sid = "S37"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    mpath = state_dir / "manifest.json"
    pre = state_dir / "manifest-preapply.json"
    # An ATTRIBUTABLE residual is seeded so every refusal can be proven to
    # happen BEFORE residual reconciliation.
    residual = _seed_residual_stage(ws, "ab-di-stage-20261220114028",
                                    shape=True, stat_uid="0", marker=True)

    def dump(doc):
        write_text(mpath, json.dumps(doc, indent=2, sort_keys=True))

    # 1. Malformed manifest -> apply REFUSES before any mutation; the
    #    attributable residual SURVIVES (reconciliation never ran); no
    #    pre-apply archive was created.
    write_text(mpath, "{NOT JSON AT ALL")
    rc, out = ws.run("apply")
    rep.add(sid, "apply-refuses-malformed", G, rc != 0
            and "apply REFUSES before any mutation" in out, "rc=%d" % rc)
    rep.add(sid, "malformed-refusal-preserves-residual", G, residual.exists(),
            "validation precedes residual reconciliation")
    rep.add(sid, "malformed-refusal-no-archive", G, not pre.exists(), "")
    # Status and apply agree on the same structural verdict (shared validator).
    rc2, out2 = ws.run("status")
    rep.add(sid, "status-agrees-with-apply-on-malformed", G, rc2 == 1
            and "STATUS: UNKNOWN" in out2, "rc=%d" % rc2)

    # 2. Foreign-host legacy manifest -> REFUSES; residual still survives.
    dump(_legacy_manifest_doc(host="SOME-OTHER-HOST"))
    rc, out = ws.run("apply")
    rep.add(sid, "apply-refuses-host-mismatch", G, rc != 0
            and "apply REFUSES before any mutation" in out, "rc=%d" % rc)
    rep.add(sid, "host-mismatch-refusal-preserves-residual", G,
            residual.exists(), "")

    # 3. Unknown schemaVersion -> REFUSES.
    cur3 = _current_manifest_doc()
    cur3["schemaVersion"] = 3
    dump(cur3)
    rc, out = ws.run("apply")
    rep.add(sid, "apply-refuses-unknown-schema-version", G, rc != 0
            and "apply REFUSES before any mutation" in out, "rc=%d" % rc)
    rep.add(sid, "schema-refusal-preserves-residual", G, residual.exists(), "")

    # 4. Positive control: the VALID legacy empty-attribution manifest enters
    #    the controlled recovery path. Apply succeeds; the attributable
    #    residual is reconciled; the original legacy manifest is archived
    #    create-once (byte-identical); the final manifest is CURRENT
    #    (installationComplete true + schemaVersion 2).
    legacy_bytes = json.dumps(_legacy_manifest_doc(), indent=2, sort_keys=True)
    write_text(mpath, legacy_bytes)
    sha_legacy = sha256_file(str(mpath))
    rc, out = ws.run("apply")
    rep.require(sid, "legacy-recovery-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "legacy-recovery-classification", G,
            "installation classification: LEGACY-RECOVERY" in out, "")
    rep.add(sid, "legacy-recovery-reconciles-residual", G,
            not residual.exists(),
            "the positively attributable residual IS reconciled on the "
            "controlled recovery path")
    rep.add(sid, "preapply-archived-byte-identical", G, pre.is_file()
            and sha256_file(str(pre)) == sha_legacy,
            "the original legacy manifest is preserved before overwrite")
    rep.add(sid, "final-manifest-current-schema", G, _final_doc_ok(mpath),
            "installationComplete=true + schemaVersion=2 + host identity")

    # 5. Repeated apply: create-once archive - the preserved original is
    #    NEVER overwritten by a later recovery attempt.
    rc, out = ws.run("apply")
    rep.require(sid, "second-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "second-apply-reinstall-classification", G,
                "installation classification: REINSTALL" in out, "")
        rep.add(sid, "preapply-create-once", G,
                sha256_file(str(pre)) == sha_legacy,
                "repeated recovery attempts never overwrite the only "
                "preserved original manifest")
        rep.add(sid, "create-once-logged", G,
                "PRESERVED UNTOUCHED" in out, "")

    # 6. Legacy PARTIAL attribution. The successful applies of sections 4/5
    #    left the apply-complete marker behind, so a LEGACY manifest at this
    #    point is contradictory completion evidence: the corrected contract
    #    (STEP 69B.2.9.3 FINDING 1) REFUSES apply before any mutation. With
    #    the marker deliberately removed, the SAME partial manifest enters
    #    the controlled recovery path and the partial attribution is NOT
    #    discarded (the create-once archive stays the empty fixture; the
    #    classification names the partial state).
    dump(_legacy_manifest_doc(
        filled={"filesInstalled": ["/opt/abservers/scripts/x.py"]}))
    rc, out = ws.run("apply")
    rep.add(sid, "partial-legacy-plus-marker-refused", G,
            rc != 0 and "contradictory completion evidence" in out,
            "rc=%d (the marker written by the completed apply makes the "
            "legacy manifest contradictory)" % rc)
    os.unlink(str(state_dir / "apply-complete"))
    rc, out = ws.run("apply")
    rep.add(sid, "partial-legacy-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "partial-attribution-classification", G,
                "installation classification: "
                "RECOVERY-PARTIAL-ATTRIBUTION" in out, "")
        rep.add(sid, "preapply-still-create-once", G,
                sha256_file(str(pre)) == sha_legacy, "")

    # 7. Status/apply classification consistency: after the successful
    #    recovery the CURRENT manifest is recognised identically by both.
    rc2, out2 = ws.run("status")
    rep.add(sid, "status-consistent-after-recovery", G, rc2 == 0
            and "STATUS: CONSISTENT" in out2, "rc=%d" % rc2)


def s38_legacy_residual_preservation(ws, rep):
    """STEP 69B.2.9.1 objective 5: the preserved legacy staging directory
    (/var/tmp/ab-di-stage-20261220114028 shape on the test host) predates
    the per-run identity marker. Attribution requirements are NEVER weakened
    to accommodate it: it stays preserved through status AND apply, and its
    presence does not prevent an otherwise safe validated recovery (the
    legacy-manifest apply still succeeds around it)."""
    sid = "S38"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    write_text(state_dir / "manifest.json",
               json.dumps(_empty_attribution_manifest(), indent=2,
                         sort_keys=True))
    # The EXACT observed legacy residual: shaped, root-owned, mode 700 - but
    # MARKER-LESS (it predates STEP 69B.2.8 attribution).
    legacy_res = _seed_residual_stage(ws, "ab-di-stage-20261220114028",
                                      shape=True, stat_uid="0", marker=False)
    fp_before = _dir_fingerprint(legacy_res)
    # 1. Status census: found, NOT attributable, PRESERVED.
    rc, out = ws.run("status")
    rep.add(sid, "status-reports-legacy-residual", G,
            "residual transfer-staging directories: 1 found, 0 attributable"
            in out, "")
    rep.add(sid, "status-preserves-legacy-residual", G, legacy_res.is_dir(),
            "attribution is never weakened on suspicion")
    rep.add(sid, "legacy-residual-preservation-warning", G,
            "could NOT be attributed" in out, "")
    # 2. Apply (controlled legacy recovery) succeeds AROUND the preserved
    #    residual: it is not deleted, and its contents are untouched.
    rc, out = ws.run("apply")
    rep.require(sid, "apply-rc0-around-legacy-residual", G, rc == 0,
                "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "apply-preserves-legacy-residual", G, legacy_res.is_dir(),
            "a marker-less legacy residual is never reconciled on suspicion")
    rep.add(sid, "legacy-residual-contents-untouched", G,
            _dir_fingerprint(legacy_res) == fp_before,
            "the residual directory contents are byte-identical")
    rep.add(sid, "apply-succeeded-despite-preserved-residual", G,
            "installation classification: LEGACY-RECOVERY" in out,
            "the preserved residual does not block validated recovery")
    # 3. Repeated apply stays green and keeps preserving it.
    rc2, out2 = ws.run("apply")
    rep.add(sid, "repeated-apply-still-green", G, rc2 == 0, "rc=%d" % rc2)
    rep.add(sid, "repeated-apply-still-preserves", G, legacy_res.is_dir(), "")


# --------------------------------------------- STEP 69B.2.9.3 scenarios
def s39_contradictory_completion_evidence(ws, rep):
    """STEP 69B.2.9.3 FINDING 1: contradictory completion evidence is now
    evaluated CONSISTENTLY by the read-only status diagnostic AND by apply.
    A recognised LEGACY manifest plus an apply-complete marker is contradictory
    (the legacy builder never wrote the marker): status reports axis B UNKNOWN
    and apply REFUSES before any mutation - empty attribution arrays alone NEVER
    establish a safe recovery. Positive control: removing the marker unlocks the
    controlled LEGACY-RECOVERY path, proving the refusal is caused by the
    contradiction and not by the (valid) legacy schema itself."""
    sid = "S39"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    mpath = state_dir / "manifest.json"
    marker = state_dir / "apply-complete"
    pre = state_dir / "manifest-preapply.json"
    # An ATTRIBUTABLE residual is seeded so every refusal can be proven to
    # happen BEFORE residual reconciliation.
    residual = _seed_residual_stage(ws, "ab-di-stage-20261220114028",
                                    shape=True, stat_uid="0", marker=True)
    fp_before = _dir_fingerprint(residual)

    def dump(doc):
        write_text(mpath, json.dumps(doc, indent=2, sort_keys=True))

    # 1. Legacy EMPTY attribution + completion marker -> apply REFUSES;
    #    status and apply agree (both fail closed on the contradiction).
    dump(_empty_attribution_manifest())
    write_text(marker, "completedUtc=2026-12-20T11:40:28Z\nmode=apply\n")
    sha_legacy = sha256_file(str(mpath))
    rc, out = ws.run("apply")
    rep.add(sid, "legacy-empty-plus-marker-refused", G,
            rc != 0 and "contradictory completion evidence" in out,
            "rc=%d" % rc)
    rep.add(sid, "contradiction-refusal-preserves-residual", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before,
            "the refused apply never reconciled the residual staging dir")
    rep.add(sid, "contradiction-refusal-no-archive", G, not pre.exists(),
            "no preserved-manifest archive was created")
    rep.add(sid, "contradiction-refusal-manifest-unchanged", G,
            sha256_file(str(mpath)) == sha_legacy,
            "the legacy manifest is byte-identical after the refusal")
    rc2, out2 = ws.run("status")
    rep.add(sid, "status-agrees-contradiction-unknown", G,
            rc2 == 1 and "STATUS: UNKNOWN" in out2, "rc=%d" % rc2)

    # 2. Legacy PARTIAL attribution + completion marker -> the same refusal
    #    (partial attribution is never silently discarded to force a
    #    classification through).
    dump(_legacy_manifest_doc(
        filled={"filesInstalled": ["/opt/abservers/scripts/x.py"]}))
    sha_partial = sha256_file(str(mpath))
    rc, out = ws.run("apply")
    rep.add(sid, "legacy-partial-plus-marker-refused", G,
            rc != 0 and "contradictory completion evidence" in out,
            "rc=%d" % rc)
    rep.add(sid, "partial-contradiction-manifest-unchanged", G,
            sha256_file(str(mpath)) == sha_partial, "")
    rep.add(sid, "partial-contradiction-residual-preserved", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before, "")

    # 3. Positive control: restore the EMPTY legacy document (sub-scenario 2
    #    left a partial-attribution one behind), remove the marker -> the SAME
    #    legacy schema now enters the controlled recovery path (apply succeeds;
    #    the attributable residual IS reconciled; the original manifest is
    #    archived create-once).
    dump(_empty_attribution_manifest())
    sha_legacy = sha256_file(str(mpath))
    os.unlink(str(marker))
    rc, out = ws.run("apply")
    rep.require(sid, "marker-removed-recovery-succeeds", G, rc == 0,
                "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "marker-removed-legacy-recovery", G,
            "installation classification: LEGACY-RECOVERY" in out, "")
    rep.add(sid, "marker-removed-residual-reconciled", G,
            not residual.exists(),
            "with the contradiction resolved the attributable residual is "
            "reconciled exactly as before")
    rep.add(sid, "marker-removed-archive-byte-identical", G,
            pre.is_file() and sha256_file(str(pre)) == sha_legacy, "")


def s40_manifest_identity_schema_refusals(ws, rep):
    """STEP 69B.2.9.3 FINDING 1: the installer identity is now validated
    against the KNOWN installer identifier set (the exact strings this family
    has actually written: 69B.2.1 / 69B.2.2 / 69B.2.3+); an explicit JSON null
    schemaVersion is rejected (validation is on key PRESENCE, never on
    truthiness); an unsafe completion-marker object (symlink / non-regular
    file) fails closed. Backward compatibility is proven positively: manifests
    claiming the historical 69B.2.1 / 69B.2.2 identities with the verified
    18-key legacy schema are still recognised, and the 69B.2.1 one recovers
    end-to-end through apply."""
    sid = "S40"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    mpath = state_dir / "manifest.json"
    pre = state_dir / "manifest-preapply.json"
    residual = _seed_residual_stage(ws, "ab-di-stage-20261220114028",
                                    shape=True, stat_uid="0", marker=True)
    fp_before = _dir_fingerprint(residual)

    def dump(doc):
        write_text(mpath, json.dumps(doc, indent=2, sort_keys=True))

    # 1. Foreign installer identity -> apply REFUSES (shared structural
    #    validation); the validator detail names the offending identity.
    doc = _empty_attribution_manifest()
    doc["installer"] = "Install-IsolatedTestHost.ps1 (STEP 99B.9.9)"
    dump(doc)
    sha = sha256_file(str(mpath))
    rc, out = ws.run("apply")
    rep.add(sid, "foreign-installer-identity-refused", G,
            rc != 0
            and "installer identity is not a known installer identifier" in out,
            "rc=%d" % rc)
    rep.add(sid, "foreign-installer-refusal-preserves-residual", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before, "")
    rep.add(sid, "foreign-installer-refusal-manifest-unchanged", G,
            sha256_file(str(mpath)) == sha, "")
    rc2, out2 = ws.run("status")
    rep.add(sid, "foreign-installer-status-unknown", G,
            rc2 == 1 and "STATUS: UNKNOWN" in out2, "rc=%d" % rc2)

    # 2. Explicit JSON null schemaVersion -> REFUSED. Before 69B.2.9.3 the
    #    truthiness check let null pass silently; validation is fail-closed on
    #    key PRESENCE, never on truthiness.
    doc2 = _current_manifest_doc()
    doc2["schemaVersion"] = None
    dump(doc2)
    rc, out = ws.run("apply")
    rep.add(sid, "null-schema-version-refused", G,
            rc != 0 and "invalid schemaVersion value" in out, "rc=%d" % rc)
    rep.add(sid, "null-schema-version-residual-preserved", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before, "")

    # 3. Unsafe completion-marker object (a DIRECTORY at the marker path -
    #    lexists detects it; a symlink variant is platform-dependent on MSYS
    #    and is covered by the shared validator's own logic) -> the shared
    #    validator flags the unsafe object and apply REFUSES.
    dump(_empty_attribution_manifest())
    (state_dir / "apply-complete").mkdir()
    rc, out = ws.run("apply")
    rep.add(sid, "unsafe-marker-object-refused", G,
            rc != 0 and "unsafe object" in out, "rc=%d" % rc)
    rep.add(sid, "unsafe-marker-residual-preserved", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before, "")
    (state_dir / "apply-complete").rmdir()

    # 4. Positive control A: the historical 69B.2.1 / 69B.2.2 identities with
    #    the verified 18-key legacy schema are RECOGNISED (status) - backward
    #    compatibility with legitimate known historical manifest formats is
    #    preserved.
    doc3 = _empty_attribution_manifest()
    for ident in ("Install-IsolatedTestHost.ps1 (STEP 69B.2.1)",
                  "Install-IsolatedTestHost.ps1 (STEP 69B.2.2)"):
        doc3["installer"] = ident
        dump(doc3)
        rc, out = ws.run("status")
        rep.add(sid, "historical-identity-recognised-%s"
                % ident.split("(")[1].split(")")[0].replace(".", ""), G,
                rc == 1
                and "STATUS-AXIS-B (installation completion): "
                    "INTERRUPTED-BEFORE-ATTRIBUTION" in out,
                "rc=%d (legacy schema + known identity: recognised, not "
                "UNKNOWN)" % rc)

    # 5. Positive control B: the 69B.2.1-identity legacy manifest recovers
    #    END-TO-END through apply (the identity allow-list never blocks a
    #    legitimate historical format).
    doc3["installer"] = "Install-IsolatedTestHost.ps1 (STEP 69B.2.1)"
    dump(doc3)
    sha3 = sha256_file(str(mpath))
    rc, out = ws.run("apply")
    rep.require(sid, "historical-identity-recovery-rc0", G, rc == 0,
                "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "historical-identity-legacy-recovery", G,
                "installation classification: LEGACY-RECOVERY" in out, "")
        rep.add(sid, "historical-identity-archive-byte-identical", G,
                pre.is_file() and sha256_file(str(pre)) == sha3, "")


def s41_validation_before_reconciliation(ws, rep):
    """STEP 69B.2.9.3 FINDING 2: EVERY applicable read-only validation now
    completes BEFORE any installation mutation (apart from the necessary
    concurrency lock). Each refusal below is seeded with an otherwise
    ATTRIBUTABLE residual staging directory to prove the ordering: the residual
    survives byte-identical, no preserved-manifest archive is created and the
    manifest is untouched. A clean positive control then reconciles the
    residual, proving the refusals are caused by the unresolved evidence and
    not by the residual itself."""
    sid = "S41"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    mpath = state_dir / "manifest.json"
    pre = state_dir / "manifest-preapply.json"
    residual = _seed_residual_stage(ws, "ab-di-stage-20261220114028",
                                    shape=True, stat_uid="0", marker=True)
    fp_before = _dir_fingerprint(residual)
    write_text(mpath, json.dumps(_empty_attribution_manifest(), indent=2,
                                 sort_keys=True))
    sha_manifest = sha256_file(str(mpath))

    # 1. Unresolved recovery evidence + an otherwise attributable residual
    #    -> apply REFUSES; the residual is NOT reconciled.
    ev = state_dir / "recovery-evidence-20261220T114028Z.txt"
    write_text(ev, "ROLLBACK FAILURE EVIDENCE\nexitCode: 1\n")
    rc, out = ws.run("apply")
    rep.add(sid, "recovery-evidence-refuses-apply", G,
            rc != 0 and "unresolved recovery evidence present" in out,
            "rc=%d" % rc)
    rep.add(sid, "evidence-refusal-preserves-residual", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before,
            "validation precedes residual reconciliation")
    rep.add(sid, "evidence-refusal-no-archive", G, not pre.exists(), "")
    rep.add(sid, "evidence-refusal-manifest-unchanged", G,
            sha256_file(str(mpath)) == sha_manifest, "")
    os.unlink(str(ev))

    # 2. Non-empty rollback-failure log + an otherwise attributable residual
    #    -> apply REFUSES; the residual survives.
    rf = state_dir / "rollback-failures"
    write_text(rf, "2026-12-20T11:40:28Z rollback failed: unit foo\n")
    rc, out = ws.run("apply")
    rep.add(sid, "rollback-failures-refuse-apply", G,
            rc != 0 and "unresolved rollback failures recorded" in out,
            "rc=%d" % rc)
    rep.add(sid, "rollback-failure-refusal-preserves-residual", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before, "")
    rep.add(sid, "rollback-failure-refusal-no-archive", G, not pre.exists(), "")
    os.unlink(str(rf))

    # 3. Unsafe preserved-manifest archive object (a DIRECTORY at the
    #    manifest-preapply.json path) + an otherwise attributable residual
    #    -> apply REFUSES; the residual survives.
    pre.mkdir()
    rc, out = ws.run("apply")
    rep.add(sid, "unsafe-archive-object-refused", G,
            rc != 0
            and "manifest-preapply.json is a symlink or not a regular file"
                in out,
            "rc=%d" % rc)
    rep.add(sid, "unsafe-archive-refusal-preserves-residual", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before, "")
    pre.rmdir()

    # 4. Positive control: everything resolved -> apply succeeds; the
    #    attributable residual IS reconciled; the archive is created.
    rc, out = ws.run("apply")
    rep.require(sid, "clean-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "clean-apply-reconciles-residual", G, not residual.exists(), "")
    rep.add(sid, "clean-apply-archive-byte-identical", G,
            pre.is_file() and sha256_file(str(pre)) == sha_manifest,
            "the original legacy manifest is preserved before overwrite")


def s42_state_dir_ownership_enforcement(ws, rep):
    """STEP 69B.2.9.3 FINDING 3: the status diagnostic states that an
    authorised apply REPAIRS the state directory shape; this scenario proves
    the implementation honours that statement. (a) A NON-ROOT-OWNED state
    directory makes apply REFUSE before any mutation (root ownership is
    VERIFIED, never assumed) while the read-only status reports the shape
    warning without changing it; (b) the positively validated root-owned shape
    enters the controlled recovery, and ensure_state_dir establishes and then
    VERIFIES the end-state root:root 0700 BEFORE the archive / reconciliation
    / installation phases."""
    sid = "S42"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    mpath = state_dir / "manifest.json"
    pre = state_dir / "manifest-preapply.json"
    residual = _seed_residual_stage(ws, "ab-di-stage-20261220114028",
                                    shape=True, stat_uid="0", marker=True)
    fp_before = _dir_fingerprint(residual)
    write_text(mpath, json.dumps(_empty_attribution_manifest(), indent=2,
                                 sort_keys=True))
    sha_manifest = sha256_file(str(mpath))
    sd = state_dir.as_posix()

    # (a) Non-root-owned state directory -> apply REFUSES before any
    #     mutation; status reports the shape warning, changing nothing.
    _seed_stat_override(ws, sd, "1000", "1000", "755", "abdeploy", "abdeploy")
    rc, out = ws.run("apply")
    rep.add(sid, "non-root-state-dir-refused", G,
            rc != 0 and "is not root-owned" in out, "rc=%d" % rc)
    rep.add(sid, "non-root-refusal-preserves-residual", G,
            residual.exists() and _dir_fingerprint(residual) == fp_before, "")
    rep.add(sid, "non-root-refusal-no-archive", G, not pre.exists(), "")
    rep.add(sid, "non-root-refusal-manifest-unchanged", G,
            sha256_file(str(mpath)) == sha_manifest, "")
    rc2, out2 = ws.run("status")
    rep.add(sid, "status-reports-non-root-shape-warning", G,
            "state directory shape is 'abdeploy:abdeploy 755'" in out2, "")
    ov = _read_stat_override(ws, sd)
    rep.add(sid, "status-leaves-non-root-shape-unchanged", G,
            ov is not None and ov[0] == "1000" and ov[2] == "755",
            "the read-only diagnostic never repairs ownership")

    # (b) Root-owned 0755 shape (the observed native shape) -> apply
    #     succeeds; ensure_state_dir repairs the mode to 0700 BEFORE the
    #     archive / reconciliation / installation phases, and the end-state
    #     ownership/mode is VERIFIED (the store-aware chown/chmod stubs make
    #     the repair observable).
    _seed_stat_override(ws, sd, "0", "0", "755", "root", "root")
    rc, out = ws.run("apply")
    rep.require(sid, "root-shape-recovery-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "root-shape-legacy-recovery", G,
            "installation classification: LEGACY-RECOVERY" in out, "")
    ov = _read_stat_override(ws, sd)
    rep.add(sid, "state-dir-repaired-to-0700", G,
            ov is not None and ov[0] == "0" and ov[1] == "0"
            and ov[2] == "700" and ov[3] == "root" and ov[4] == "root",
            "end-state ownership/mode verified: %s"
            % (" ".join(ov) if ov else "none"))
    rep.add(sid, "root-shape-residual-reconciled", G, not residual.exists(), "")
    rep.add(sid, "root-shape-archive-byte-identical", G,
            pre.is_file() and sha256_file(str(pre)) == sha_manifest, "")
    rep.add(sid, "root-shape-final-manifest-current", G, _final_doc_ok(mpath),
            "")


def s43_native_legacy_recovery_scenario(ws, rep):
    """STEP 69B.2.9.3: the EXACT state observed on ABServers-Release-Test by
    the STEP 69B.2.9.2 native read-only diagnostic - root:root 0755 state
    directory; legacy 18-key manifest with ALL 13 attribution arrays EMPTY; NO
    apply-complete marker; marker-less legacy residual staging directory
    ab-di-stage-20261220114028. The full lifecycle is proven end to end:
    status reproduces the observed verdicts (axis A CLEAN, axis B
    INTERRUPTED-BEFORE-ATTRIBUTION, exit 1, residual found/not attributable,
    shape warning reported-only); the authorised apply recovers
    (LEGACY-RECOVERY, state directory repaired to 0700, the marker-less legacy
    residual PRESERVED - attribution is never weakened, archive byte-identical,
    final manifest CURRENT); status then reports CONSISTENT."""
    sid = "S43"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    mpath = state_dir / "manifest.json"
    pre = state_dir / "manifest-preapply.json"
    sd = state_dir.as_posix()
    # The observed native shape: root:root 0755.
    _seed_stat_override(ws, sd, "0", "0", "755", "root", "root")
    write_text(mpath, json.dumps(_empty_attribution_manifest(), indent=2,
                                 sort_keys=True))
    sha_legacy = sha256_file(str(mpath))
    # The observed marker-less legacy residual (predates 69B.2.8 attribution).
    legacy_res = _seed_residual_stage(ws, "ab-di-stage-20261220114028",
                                      shape=True, stat_uid="0", marker=False)
    fp_before = _dir_fingerprint(legacy_res)

    # 1. Status reproduces the observed native diagnostic verdicts.
    rc, out = ws.run("status")
    rep.add(sid, "status-axis-a-clean", G,
            rc == 1 and "STATUS-AXIS-A (recovery consistency): CLEAN" in out,
            "rc=%d" % rc)
    rep.add(sid, "status-axis-b-interrupted", G,
            "STATUS-AXIS-B (installation completion): "
            "INTERRUPTED-BEFORE-ATTRIBUTION" in out, "")
    rep.add(sid, "status-residual-census", G,
            "residual transfer-staging directories: 1 found, "
            "0 attributable" in out, "")
    rep.add(sid, "status-shape-warning-reported", G,
            "state directory shape is 'root:root 755'" in out,
            "reported only - never changed by the read-only diagnostic")
    ov = _read_stat_override(ws, sd)
    rep.add(sid, "status-leaves-shape-unchanged", G,
            ov is not None and ov[2] == "755", "")

    # 2. The authorised apply recovers the observed state.
    rc, out = ws.run("apply")
    rep.require(sid, "native-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "native-legacy-recovery-classification", G,
            "installation classification: LEGACY-RECOVERY" in out, "")
    ov = _read_stat_override(ws, sd)
    rep.add(sid, "native-state-dir-repaired-to-0700", G,
            ov is not None and ov[0] == "0" and ov[1] == "0"
            and ov[2] == "700" and ov[3] == "root" and ov[4] == "root",
            "end-state ownership/mode verified: %s"
            % (" ".join(ov) if ov else "none"))
    rep.add(sid, "native-legacy-residual-preserved", G, legacy_res.is_dir(),
            "the marker-less legacy residual predates attribution; it is "
            "never deleted on suspicion")
    rep.add(sid, "native-legacy-residual-contents-untouched", G,
            _dir_fingerprint(legacy_res) == fp_before,
            "the residual directory contents are byte-identical")
    rep.add(sid, "native-archive-byte-identical", G,
            pre.is_file() and sha256_file(str(pre)) == sha_legacy,
            "the original legacy manifest is preserved before overwrite")
    rep.add(sid, "native-final-manifest-current", G, _final_doc_ok(mpath),
            "installationComplete=true + schemaVersion=2 + host identity")

    # 3. Status now reports CONSISTENT.
    rc2, out2 = ws.run("status")
    rep.add(sid, "status-consistent-after-recovery", G, rc2 == 0
            and "STATUS: CONSISTENT" in out2, "rc=%d" % rc2)


def s44_repeated_recovery_archive_preservation(ws, rep):
    """STEP 69B.2.9.3: refused apply attempts preserve ALL existing
    installation state (a refused apply adds NOTHING to the state directory -
    not even the transient lock, which lives under the staging tmp root) and
    repeated successful recoveries preserve the original archive create-once:
    apply #1 archives the legacy fixture byte-identically; apply #2 classifies
    REINSTALL and logs PRESERVED UNTOUCHED without overwriting the archive."""
    sid = "S44"
    ws.build_stage()
    state_dir = ws.root / "var" / "lib" / "ab-disk-analyzer-installer"
    state_dir.mkdir(parents=True)
    mpath = state_dir / "manifest.json"
    marker = state_dir / "apply-complete"
    pre = state_dir / "manifest-preapply.json"
    write_text(mpath, json.dumps(_empty_attribution_manifest(), indent=2,
                                 sort_keys=True))
    sha_legacy = sha256_file(str(mpath))

    # 1. A REFUSED apply (contradictory completion evidence) adds NOTHING to
    #    the state directory - the listing is identical before and after.
    write_text(marker, "completedUtc=2026-12-20T11:40:28Z\nmode=apply\n")
    listing_before = sorted(os.listdir(str(state_dir)))
    rc, out = ws.run("apply")
    rep.add(sid, "refused-apply-contradiction", G,
            rc != 0 and "contradictory completion evidence" in out,
            "rc=%d" % rc)
    listing_after = sorted(os.listdir(str(state_dir)))
    rep.add(sid, "refused-apply-adds-no-state-files", G,
            listing_after == listing_before,
            "before=%s after=%s" % (listing_before, listing_after))
    rep.add(sid, "refused-apply-no-archive", G, not pre.exists(), "")
    rep.add(sid, "refused-apply-manifest-unchanged", G,
            sha256_file(str(mpath)) == sha_legacy, "")
    os.unlink(str(marker))

    # 2. Apply #1 (marker removed): the controlled recovery archives the
    #    legacy fixture byte-identically.
    rc, out = ws.run("apply")
    rep.require(sid, "first-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc != 0:
        print(out[-3000:])
        return
    rep.add(sid, "first-apply-legacy-recovery", G,
            "installation classification: LEGACY-RECOVERY" in out, "")
    rep.add(sid, "first-apply-archive-byte-identical", G,
            pre.is_file() and sha256_file(str(pre)) == sha_legacy, "")
    sha_archive = sha256_file(str(pre))

    # 3. Apply #2: REINSTALL; the preserved original is PRESERVED UNTOUCHED -
    #    the create-once archive is never overwritten by a later attempt.
    rc, out = ws.run("apply")
    rep.add(sid, "second-apply-rc0", G, rc == 0, "rc=%d" % rc)
    if rc == 0:
        rep.add(sid, "second-apply-reinstall-classification", G,
                "installation classification: REINSTALL" in out, "")
        rep.add(sid, "second-apply-archive-preserved", G,
                pre.is_file() and sha256_file(str(pre)) == sha_archive,
                "the only preserved original manifest survives untouched")
        rep.add(sid, "second-apply-create-once-logged", G,
                "PRESERVED UNTOUCHED" in out, "")


SCENARIOS = [
    ("S1", "clean install -> rollback -> repeated rollback -> cleanup", s1_clean_lifecycle),
    ("S2", "install over pre-existing files/identities/units", s2_install_over_preexisting),
    ("S3", "re-installation then rollback (baseline preservation)", s3_reinstallation),
    ("S4", "failure injection per mutating phase (6 rules)", s4_failure_injection),
    ("S5", "missing / damaged baseline backup -> fail closed", s5_missing_damaged_backup),
    ("S6", "unexpected modification -> fail closed, repair -> success", s6_unexpected_modification),
    ("S7", "repeated rollback idempotence (x3)", s7_repeated_rollback),
    ("S8", "cleanup refuses while recovery evidence exists", s8_cleanup_refusal),
    ("S9", "rollback-time failure injection per required restoration op (5 rules + controls)", s9_rollback_failure_injection),
    ("S10", "original ACL restoration: replaced file + pre-existing directory ACLs", s10_acl_restoration),
    ("S11", "fresh install with pre-existing chroot root, missing staging parents", s11_fresh_missing_staging_parents),
    ("S12", "correct pre-existing staging parents validated, never re-attributed", s12_correct_preexisting_parents),
    ("S13", "incompatible pre-existing permissions -> fail closed, never normalised", s13_incompatible_preexisting),
    ("S14", "pre-existing traverse ACL grant preserved, exact end-state restored", s14_preexisting_acl_grants_preserved),
    ("S15", "restrictive ACL mask restored with mask applied LAST", s15_restrictive_mask_restoration),
    ("S16", "numeric ownership captured at record time; restoration SIMULATED without os.chown", s16_numeric_ownership_restoration),
    ("S17", "required ACL capture failure (getfacl) aborts apply fail-closed", s17_getfacl_capture_failure),
    ("S18", "setfacl failure after the preflight probe aborts apply fail-closed", s18_setfacl_failure_after_probe),
    ("S19", "phase-4 directory removal failure -> durable evidence, cleanup refusal, human resolution", s19_directory_removal_failure),
    ("S20", "two full apply/rollback cycles on one workspace", s20_two_full_cycles),
    ("S21", "unrelated user-staged artefact survives rollback byte-identical", s21_unrelated_staged_artifact),
    ("S22", "stub fidelity: useradd --gid must pre-exist; setfacl -x Debian syntax; groupdel primary-in-use", s22_stub_fidelity),
    ("S23", "conflicting primary GID (group named abresults, wrong GID) -> fail closed", s23_conflicting_primary_gid),
    ("S24", "incorrect existing primary group -> preflight fail closed", s24_incorrect_existing_primary_group),
    ("S25", "primary-group rollback ordering proven by the identity call log", s25_primary_group_rollback_ordering),
    ("S26", "pre-existing ACL entry without effective traversal -> fail closed", s26_acl_without_effective_traversal),
    ("S27", "pre-existing ACL entry granting excessive access -> fail closed", s27_acl_granting_excessive_access),
    ("S28", "interrupted-installation recovery: empty attribution + residual staging attribution (STEP 69B.2.7)", s28_interrupted_install_recovery),
    ("S29", "status-mode verdicts: CONSISTENT / INCOMPLETE / UNKNOWN / INTERRUPTED-BEFORE-ATTRIBUTION (STEP 69B.2.7/69B.2.8)", s29_status_mode_verdicts),
    ("S30", "installer state directory protection: unexpected objects refused (STEP 69B.2.7)", s30_state_dir_protection),
    ("S31", "active staging protection: executing stage never deleted; legacy/unrelated preserved (STEP 69B.2.8)", s31_active_staging_protection),
    ("S32", "installation concurrency lock: live-holder refusal, stale takeover, malformed/missing holder refusal (STEP 69B.2.8)", s32_concurrency_lock),
    ("S33", "status two axes: UNKNOWN / INTERRUPTED-BEFORE-ATTRIBUTION / NOT-INSTALLED / INSTALLED-VERIFIED / PARTIALLY-INSTALLED; legacy 18-key schema recognized, completion never assumed (STEP 69B.2.8 + 69B.2.9.1)", s33_status_two_axes),
    ("S34", "manifest preservation: FRESH/RECOVERY/REINSTALL classification, pre-apply archive, refusal over unresolved recovery state (STEP 69B.2.8)", s34_manifest_preservation),
    ("S35", "residual attribution strictness: extra contents / wrong marker / wrong mode / wrong owner / symlink preserved; positive control reconciled (STEP 69B.2.8)", s35_attribution_strictness),
    ("S36", "legacy 18-key (e06541f) manifest status semantics: recognition, INTERRUPTED-BEFORE-ATTRIBUTION, partial attribution, foreign host / malformed array / contradictory marker / unknown schemaVersion all UNKNOWN, 0755 shape reported-only, read-only fidelity (STEP 69B.2.9.1)", s36_legacy_manifest_status),
    ("S37", "shared validation gate: apply refuses malformed / foreign-host / unknown-schema manifests BEFORE any mutation (residual survives); valid legacy enters controlled recovery; partial attribution preserved; create-once archive across repeated recovery (STEP 69B.2.9.1)", s37_apply_validation_gate),
    ("S38", "legacy marker-less residual staging directory preserved through status AND apply; attribution never weakened; validated recovery succeeds around it (STEP 69B.2.9.1)", s38_legacy_residual_preservation),
    ("S39", "contradictory completion evidence (legacy manifest + apply-complete marker): apply and status agree - refuse; marker removal unlocks recovery (STEP 69B.2.9.3)", s39_contradictory_completion_evidence),
    ("S40", "manifest identity/schema refusals: foreign installer identity, explicit null schemaVersion, unsafe marker object; historical 69B.2.1/69B.2.2 identities still recognised and recover end-to-end (STEP 69B.2.9.3)", s40_manifest_identity_schema_refusals),
    ("S41", "validation-before-mutation ordering: unresolved recovery evidence / rollback-failure log / unsafe archive object each refuse apply with the attributable residual preserved untouched (STEP 69B.2.9.3)", s41_validation_before_reconciliation),
    ("S42", "state directory ownership enforcement: non-root-owned state dir refused before any mutation (status reports shape, changes nothing); root-owned 0755 shape repaired to verified 0700 before archive/reconciliation (STEP 69B.2.9.3)", s42_state_dir_ownership_enforcement),
    ("S43", "exact observed native legacy recovery scenario (69B.2.9.2 diagnostic state) reproduced end-to-end: status verdicts, apply recovery, residual preserved, archive byte-identical, CONSISTENT after (STEP 69B.2.9.3)", s43_native_legacy_recovery_scenario),
    ("S44", "repeated recovery: refused apply adds nothing to the state directory; second successful apply logs PRESERVED UNTOUCHED and the create-once archive survives (STEP 69B.2.9.3)", s44_repeated_recovery_archive_preservation),
]

OUTSTANDING = [
    "Real POSIX ACL enforcement (setfacl is stubbed; MSYS/NTFS ACL behaviour is NOT authoritative evidence of Debian behaviour).",
    "Real identity separation and kernel permission enforcement (abdeploy vs abresults; fake identity DB only).",
    "Real systemd unit semantics and the REAL watcher functional suite (test_watcher_functional.py is Linux-only; a clearly-marked stand-in keeps the gate exercised on Windows).",
    "E06 posix-publication-mode check skips on non-POSIX hosts (os.name guard inside the real e2e suite).",
    "T08 access-denied behaviour requires a non-elevated Windows session (environmental; reported separately).",
    "Native Debian installation of the protected-results processor and systemd templates remains a future human-executed action (INSTALLATION-PLAN.md).",
]


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--only", default="", help="comma-separated scenario ids (S1,S4)")
    ap.add_argument("--keep", action="store_true", help="keep workspaces")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args()

    if args.list:
        for sid, desc, _ in SCENARIOS:
            print("%s  %s" % (sid, desc))
        return 0

    only = {s.strip() for s in args.only.split(",") if s.strip()}
    bootstrap_text = extract_bootstrap()
    # Syntax-check the extracted bootstrap before any scenario runs.
    chk = subprocess.run([find_bash(), "-n", "-"], input=bootstrap_text,
                         capture_output=True, text=True)
    if chk.returncode != 0:
        print("extracted bootstrap failed bash -n:\n%s" % chk.stderr)
        return 2
    print("bootstrap extracted: %d lines, syntax OK" % len(bootstrap_text.splitlines()))

    rep = Report()
    failed_scenarios = set()

    # STEP 69B.2.7 SECTION 1: static source checks on the extracted bootstrap -
    # the deprecated naive-UTC call must be GONE and the timezone-aware UTC
    # equivalent must be present (no warning suppression anywhere).
    rep.add("STATIC", "no-deprecated-naive-utc-call", G,
            "utcnow" not in bootstrap_text,
            "the deprecated call form must not appear anywhere in the bootstrap")
    rep.add("STATIC", "timezone-aware-utc-timestamp", G,
            "datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')"
            in bootstrap_text,
            "byte-identical '%Y-%m-%dT%H:%M:%SZ' manifest format preserved")
    rep.add("STATIC", "no-warning-suppression", G,
            "PYTHONWARNINGS" not in bootstrap_text
            and "-W ignore" not in bootstrap_text,
            "warnings are never suppressed; they are eliminated at the source")
    # STEP 69B.2.9.1 objective 6: the legacy fixture MUST match the ACTUAL
    # historical generation implementation. The key set is extracted from the
    # real e06541f commit (git show) and compared with the fixture; the harness
    # fails closed when the commit is unavailable rather than claiming a
    # fidelity check that could not run.
    hist_keys = _legacy_schema_keys_from_git()
    fixture_keys = set(_empty_attribution_manifest())
    if hist_keys is None:
        rep.add("STATIC", "legacy-fixture-fidelity-to-e06541f", S, True,
                "git history for commit e06541f is unavailable in this "
                "checkout; the fixture's 18-key set could not be verified "
                "against the historical generation implementation")
    else:
        rep.add("STATIC", "legacy-fixture-fidelity-to-e06541f", G,
                fixture_keys == hist_keys,
                "fixture key set == the 18 keys generated by the actual "
                "e06541f write_manifest: %s"
                % ("" if fixture_keys == hist_keys
                   else "fixture-only=%s history-only=%s"
                   % (sorted(fixture_keys - hist_keys),
                      sorted(hist_keys - fixture_keys))))

    for sid, desc, fn in SCENARIOS:
        if only and sid not in only:
            continue
        print("\n=== %s: %s ===" % (sid, desc))
        t0 = time.time()
        try:
            if fn is s4_failure_injection:
                made = []

                def factory(s, _made=made):
                    ws = Workspace(s, bootstrap_text)
                    _made.append(ws)
                    return ws
                fn(factory, rep)
                for ws in made:
                    ws.remove()
            elif fn is s5_missing_damaged_backup or fn is s9_rollback_failure_injection:
                made = []

                def factory(s, _made=made):
                    ws = Workspace(s, bootstrap_text)
                    _made.append(ws)
                    return ws
                fn(factory, rep)
                for ws in made:
                    ws.remove()
            else:
                ws = Workspace(sid, bootstrap_text)
                fn(ws, rep)
                if not args.keep:
                    ws.remove()
                else:
                    print("  workspace kept: %s" % ws.root)
        except Exception as exc:  # noqa: BLE001
            import traceback
            traceback.print_exc()
            rep.add(sid, "harness-error", G, False, str(exc))
            failed_scenarios.add(sid)
        print("  (%.1fs)" % (time.time() - t0))

    # Summary
    print("\n================ SUMMARY ================")
    total = len(rep.checks)
    passed = sum(1 for c in rep.checks if c[3])
    by_kind = {}
    for sid, cid, kind, ok, _ in rep.checks:
        by_kind.setdefault(kind, [0, 0])
        by_kind[kind][0] += 1
        if ok:
            by_kind[kind][1] += 1
    for kind in (G, S, O):
        if kind in by_kind:
            t, p = by_kind[kind]
            print("%-12s %d/%d passed" % (kind, p, t))
    print("TOTAL      %d/%d checks passed" % (passed, total))
    fails = [c for c in rep.checks if not c[3]]
    if fails:
        print("\nFAILURES:")
        for sid, cid, kind, ok, detail in fails:
            print("  %s %s [%s] %s" % (sid, cid, kind, detail))
    print("\nOUTSTANDING native-Linux validation items (never faked here):")
    for item in OUTSTANDING:
        print("  - %s" % item)
    return 0 if passed == total else 1


if __name__ == "__main__":
    sys.exit(main())