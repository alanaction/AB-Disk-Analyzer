"""POSIX-ONLY tests for the protected results permission model (Step 69B.1.1,
reworked for realistic production portability in Step 69B.1.2 section 2).

These tests CANNOT run on Windows: they enforce live file-mode behaviour
(owner/group/mode based access control, EACCES on writes by the staging
account) and observe systemd unit shape. On this development host they are
recorded as NOT RUN in TEST-RESULTS.md with the exact commands below.

PRODUCTION HIERARCHY REPRODUCED (inside an isolated test root, no real
accounts are created - numeric identities via setpriv only):

    chroot/                          root:root 0755      (test root == chroot)
        staging/                      abdeploy:abdeploy 0750  + ACL traverse
            disk-analyzer/             abdeploy:abdeploy 0750  + ACL traverse
                requests/              abdeploy:abrelease-read 2750 (setgid)
                                       + default ACL d:g::r--
            other-app/                 abdeploy:abdeploy 0750  (unrelated app
                                       staging, proves access is NOT broadened)
        results/                      root:root 0755
            disk-analyzer/             abresults:abrelease-read 2750 (setgid)
                rejected/              abresults:abrelease-read 2750

Production identity mapping (numeric ids in this test, real names in production):
    uid 1001 gid 1001 + supplementary 1003  -> the restricted staging uploader
                                                (production: abdeploy, member of
                                                the read-only results group)
    uid 1002 gid 1002 + supplementary 1003  -> the restricted results writer
                                                (production: abresults)
    gid  1003                                 -> the dedicated read-only
                                                results group (production:
                                                abrelease-read)
    uid 1004 gid 1004 (no supplementary)    -> an unrelated unprivileged account

DOCUMENTED ACCESS DESIGN (Step 69B.1.2 section 2) - the exact configuration
that lets the results writer (abresults) traverse the two staging parents and
read uploaded requests WITHOUT broadening access to unrelated staged content:

  1. TRAVERSE-ONLY NAMED-GROUP ACL ENTRIES on the two staging parents:
         setfacl -m g:abrelease-read:--x staging/
         setfacl -m g:abrelease-read:--x staging/disk-analyzer/
     The staging parents keep their production owner/group modes (0750
     abdeploy:abdeploy). The ACL grants the dedicated read-only group EXECUTE
     (traverse) ONLY - no read bit - so members can walk the path to a known
     child but can NEVER LIST either staging directory, never enumerate and
     never read unrelated staged content (other applications' staging areas,
     staged artifacts 0640 abdeploy:abdeploy). World/other bits stay ---.
  2. requests/ IS SETGUID (mode 2750, abdeploy:abrelease-read): the kernel
     assigns EVERY file created inside it the directory's group (abrelease-
     read), regardless of the creating process's primary group. This is the
     ONLY reliable inheritance mechanism - a non-setgid directory does NOT
     assign its group to uploaded files (they would get the uploader's primary
     group, which the results writer cannot use), so the design never relies
     on that.
  3. requests/ ALSO CARRIES A DEFAULT ACL (d:g::r--): every file created
     inside inherits a group ACL entry granting read to the file-owning group
     class, so uploaded requests are group-readable for abrelease-read members
     as defence in depth, independent of the uploader's umask. The documented
     production uploader umask is 027 (files 0640), which alone already
     grants group read; the default ACL makes the guarantee umask-proof.
  4. NO world bits are granted anywhere. Unrelated identities have no access
     to protected results, requests or staging (other --- and no membership).

REQUIRED DEBIAN PACKAGES FOR ACL SUPPORT:
    apt-get install acl        (provides setfacl/getfacl; the POSIX ACL
                                kernel support is built into Debian kernels)
The battery reports NOT RUN (exit 2) when setpriv or the ACL tools are
unavailable - a missing tool can NEVER be counted as a passing permission
test. Root-dependent tests stay isolated: everything runs inside one
temporally-scoped test root that is removed in the finally block, and the
battery refuses to run at all unless euid == 0.

Harness integrity rules (Step 69B.1.1 section 3, unchanged):
  * the identity switch itself is VERIFIED (uid/gid/groups observed from inside
    the switched process) before ANY negative permission test is accepted;
  * a setpriv launch failure can NEVER count as a successful
    permission-denied test - if setpriv is missing the battery reports NOT RUN
    (exit 2); if setpriv is present but an invocation fails to launch or the
    identity verification fails, the battery FAILS (exit 1);
  * result files are created AS THE SIMULATED RESULTS WRITER (uid 1002 via
    setpriv), never as root, and every transition is exercised against the
    real generated files.

Harness corrections applied in Step 69B.1.3 (sections 1-3):
  * TRUSTED MODULE FIXTURE (section 1): the helper previously read
    os.environ["ABDA_LIB_DIR"], which the harness never initialized, so every
    switched-identity helper invocation died with KeyError on Linux. The harness
    now copies the two trusted repository modules (ab_server_contract.py,
    ab_result_store.py) into a root-owned, world-readable, read-only fixture
    directory (trusted-modules/, 0755 root:root, files 0644) INSIDE the test
    root, and injects ABDA_LIB_DIR=<that absolute directory> into the
    environment of EVERY helper invocation. The fixture requires NO access to
    private checkout parent directories, the module path is absolute, only the
    trusted repository modules are importable from the fixture, and the test
    identities can traverse it (the chroot root is chmod 0755 root:root, the
    fixture 0755 root:root, the module files 0644). PP0g verifies the module
    provenance from inside a switched identity.
  * SETPRIV GROUP POLICY (section 2): setpriv rejects --[re]gid without an
    explicit supplementary-group policy ("setpriv: --[re]gid requires
    --keep-groups, --clear-groups, --init-groups, or --groups"). run_as now
    passes an explicit --groups list when supplementary groups are required and
    --clear-groups when none are, so EVERY simulated identity (including the
    unrelated account with no supplementary groups) launches deterministically.
    The identity verification (PP0a-PP0c) still gates every negative test.
  * NUMERIC ACL COMPARISON (section 3): getfacl output is normalized to NUMERIC
    ids before comparison (a group field that getfacl resolved to a NAME is
    mapped back to its numeric gid via the group database), so the traverse-only
    ACL checks compare numeric GIDs regardless of whether the test environment
    happens to map the numeric ids to names.
  * NEW CHECKS: PP0g (trusted module provenance after an identity switch),
    PP7f/PP7g (default-ACL inheritance of uploaded request files: the results
    writer can read a request uploaded under the most hostile umask 077, and the
    file carries a group-readable ACL entry), PP14 (restrictive production
    directory permissions preserved after the whole battery).

Harness corrections applied in Step 69B.1.4 (owner-executed Debian 13 run,
2026-12-19: contract suite 76 PASS / 0 FAIL; POSIX battery 44 PASS / 1 FAIL
on a TEMPORARILY corrected local copy - the corrected COMMITTED harness has
not yet been run on Linux; a fresh owner-executed run is required):
  * DUPLICATE DIRECTORY CREATION (section 1): os.makedirs(requests_dir) already
    creates the staging parents recursively; the subsequent redundant
    os.makedirs(staging_root)/os.makedirs(staging) calls raised FileExistsError
    on Linux BEFORE any permission assertion ran. The redundant calls are
    removed; the complete production-mirroring hierarchy is still created.
  * GETFACL INITIALIZATION (section 2): getfacl_numeric referenced an
    uninitialized getfacl name. The harness now initializes it with
    shutil.which("getfacl") and reports NOT RUN (exit 2) when it is unavailable,
    alongside the existing setfacl/setpriv gates. Where the environment maps no
    name for a numeric id, getfacl's own numeric output is used directly; named
    output is normalized back to numeric ids via the system databases.
  * STAGING ROOT OWNERSHIP (section 3): the fixture previously applied
    root:root 0755 to staging_root, which does not mirror production (and made
    the unrelated-account traversal test pass for the wrong reason). The
    fixture now reproduces the owner-confirmed environment exactly: chroot root
    and results parent root:root 0755; BOTH staging parents
    UID_UPLOADER:GID_UPLOADER 0750; requests/ UID_UPLOADER:GID_READ 2750;
    results area UID_WRITER:GID_READ 2750; published result files
    UID_WRITER:GID_READ 0640. The documented ACLs are applied after the base
    ownership/permissions.
  * UNRELATED APPLICATION ARTIFACT (section 4): other_artifact was referenced
    by negative tests but never created - a missing file made every "denied"
    result meaningless (it would pass for the wrong reason). The fixture now
    creates the real artifact AS the uploader with the production shape
    0640 UID_UPLOADER:GID_UPLOADER (PP8h/PP8i verify existence, shape and the
    uploader's own read access as a positive control), and EVERY negative
    permission assertion now requires a specific PERMISSION denial
    (EACCES/EPERM) via access_denied() - a missing file, a command error or an
    unrelated execution failure can never count as a passing denial.
  * SYSTEMD VERIFICATION PP13 (section 5): split into PP13a (static unit
    validation with systemd-analyze, when available) and PP13b (installed-
    service readiness: every ExecStart executable exists and is executable).
    The processor dependency
    (/opt/abservers/scripts/ab-disk-results-process.py) now EXISTS IN THIS
    REPOSITORY (server/linux/ab_disk_results_process.py, implemented and
    tested in Step 69B.2) but is NOT INSTALLED on any server; its absence at
    the production path is reported accurately as BLOCKED pre-installation:
    BLOCKED is never counted as a passing check, unrelated systemd verification
    errors remain hard failures, and readiness becomes a hard requirement at
    installation approval. No dummy processor is created and no executable is
    fabricated to force a result.

Step 69B.2 wording update (2026-12-19): the PP13a/PP13b BLOCKED rationales
previously described the processor as a "documented missing future processor
- deliberately NOT implemented". That is no longer accurate: the processor is
now implemented and covered by its own suite (tests/test_disk_results_process.py,
66 checks) inside this repository. What remains true pre-installation is that
the unit is not installed and the production path /opt/abservers/scripts/
ab-disk-results-process.py does not exist yet. BLOCKED semantics are unchanged.

Exit codes: 0 = all executed tests passed; 1 = failure; 2 = environment
insufficient (recorded as NOT RUN, never as a pass). BLOCKED lines are a
reported status for documented future dependencies / unavailable tools; they
are never counted as passes and never affect the exit code on their own.
"""

import os
import shutil
import subprocess
import sys
import tempfile

EXIT_NOT_RUN = 2

# Numeric identities (never created as real accounts).
UID_UPLOADER, GID_UPLOADER = 1001, 1001     # restricted staging uploader
UID_WRITER, GID_WRITER = 1002, 1002         # restricted results writer
GID_READ = 1003                              # dedicated read-only results group
UID_UNRELATED, GID_UNRELATED = 1004, 1004   # unrelated unprivileged account
PUB_MODE = 0o640                              # approved published-file mode

_HELPER = r'''
import json, os, sys
sys.path.insert(0, os.environ["ABDA_LIB_DIR"])
import ab_server_contract as contract
import ab_result_store as store

def main():
    action = sys.argv[1]
    if action == "id":
        print("%d %d %s" % (os.getuid(), os.getgid(), sorted(os.getgroups())))
    elif action == "init-result":
        store_dir, req_path, gid = sys.argv[2], sys.argv[3], sys.argv[4]
        with open(req_path) as fh:
            req = json.load(fh)
        store.configure_publication_permissions(0o640, int(gid))
        res = store.write_initial_result(store_dir, req)
        print(res["result"])
    elif action == "transition":
        store_dir, rid, state, gid = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
        store.configure_publication_permissions(0o640, int(gid))
        kwargs = {}
        if state == contract.STATE_PASS:
            kwargs["checks"] = [{"name": "signature", "status": "PASS"}]
        if state == contract.STATE_FAIL:
            kwargs["error_code"] = "simulated-failure"
        res = store.transition_result(store_dir, rid, state, **kwargs)
        print(res["result"])
    elif action == "read-file":
        with open(sys.argv[2], "rb") as fh:
            fh.read()
        print("READ-OK")
    elif action == "create-file":
        with open(sys.argv[2], "wb") as fh:
            fh.write(b"x")
        print("CREATED")
    elif action == "module-path":
        # Step 69B.1.3 section 1 provenance probe: print the absolute paths of
        # the trusted modules THIS process actually imported (they must resolve
        # inside the root-owned fixture directory, never a private checkout).
        print(contract.__file__)
        print(store.__file__)
    else:
        raise SystemExit("unknown helper action: %s" % action)

main()
'''


def main():
    if os.name != "posix":
        print("NOT RUN: POSIX-only tests executed on a non-POSIX platform (%s)." % os.name)
        print("Run on the isolated Linux environment with the command in the docstring.")
        return EXIT_NOT_RUN
    if os.geteuid() != 0:
        print("NOT RUN: creating the multi-identity ownership layout requires root.")
        print("Run as root inside the isolated Linux test environment:")
        print("  python3 -I server/linux/tests/test_posix_permissions.py")
        return EXIT_NOT_RUN
    setpriv = shutil.which("setpriv")
    if not setpriv:
        print("NOT RUN: setpriv (util-linux) is required to switch identities; it is unavailable.")
        print("A setpriv launch failure must never count as a successful permission-denied test,")
        print("so this battery refuses to run without it instead of guessing.")
        return EXIT_NOT_RUN
    setfacl = shutil.which("setfacl")
    if not setfacl:
        print("NOT RUN: setfacl is required for the documented traverse-only ACL design")
        print("(the staging parents are 0750 abdeploy:abdeploy; the results writer reaches")
        print("requests/ ONLY through named-group ACL entries, never through broadened modes).")
        print("Install it with:  apt-get install acl")
        print("A missing ACL tool must never count as a passing permission test.")
        return EXIT_NOT_RUN
    # Step 69B.1.4 section 2: getfacl_numeric previously referenced an
    # UNINITIALIZED getfacl name (NameError on every ACL comparison). It is now
    # initialized here exactly like setfacl/setpriv, and its absence is a NOT
    # RUN gate - never a false pass.
    getfacl = shutil.which("getfacl")
    if not getfacl:
        print("NOT RUN: getfacl is required for the numeric ACL comparisons; it is unavailable.")
        print("Install it with:  apt-get install acl")
        print("A missing ACL tool must never count as a passing permission test.")
        return EXIT_NOT_RUN

    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    import ab_server_contract as contract
    import ab_result_store as store

    failures = []
    checks = 0
    blocked = []  # documented future dependencies / unavailable tools (never passes)

    def check(name, condition, detail=""):
        nonlocal checks
        if condition:
            checks += 1
        else:
            failures.append(name + ((" " + detail) if detail else ""))
            print("FAIL %s %s" % (name, detail))

    lib_dir = None  # trusted-module fixture dir; set during sandbox setup

    def run_as(uid, gid, groups, args, umask=None):
        """Run args under a switched identity via setpriv. NUMERIC ids only;
        no permanent accounts. A launch failure raises - it is NEVER interpreted
        as a permission denial.

        Step 69B.1.3 sections 1-2: EVERY invocation receives
        ABDA_LIB_DIR=<absolute trusted-module fixture dir> injected by the
        harness itself (never an externally configured variable), and setpriv
        always receives an explicit supplementary-group policy: --groups when
        supplementary groups are required, --clear-groups when none are (setpriv
        rejects --[re]gid without a group policy, so an omitted policy would be
        an invocation error, never a permission result)."""
        if not lib_dir:
            raise RuntimeError("trusted-module fixture directory not initialized")
        cmd = [setpriv, "--reuid", str(uid), "--regid", str(gid)]
        if groups:
            cmd += ["--groups", ",".join(str(g) for g in groups)]
        else:
            cmd += ["--clear-groups"]
        cmd += [str(a) for a in args]
        env = dict(os.environ)
        env["ABDA_LIB_DIR"] = lib_dir
        if umask is not None:
            # Deterministic umask inside the switched process (the final mode is
            # set EXACTLY by os.chmod in the publication policy, so even a 0077
            # umask must not weaken it).
            return subprocess.run(["sh", "-c", "umask %s; exec \"$@\"" % umask,
                                   "sh"] + cmd, capture_output=True, text=True,
                                  env=env)
        return subprocess.run(cmd, capture_output=True, text=True, env=env)

    def set_acl(path, entries, default=False):
        """Apply ACL entries via setfacl (check=True: a setup failure FAILS the
        battery, it is never silently ignored)."""
        cmd = [setfacl]
        if default:
            cmd.append("-d")
        cmd += ["-m"] + list(entries) + ["--", path]
        subprocess.run(cmd, check=True, capture_output=True, text=True)

    def getfacl_numeric(path):
        """Step 69B.1.3 section 3: run getfacl and return (returncode, entries)
        where every entry is a (qualifier, id_field, perms) triple with ALL id
        fields normalized to NUMERIC. If the environment maps a numeric uid/gid
        to a name, getfacl prints the name; it is mapped back to its numeric id
        via the system databases so the numeric-GID comparisons are exact
        regardless of name mapping. Comments are omitted (-c) and a getfacl
        failure is reported through the returncode - never silently treated as a
        passing result."""
        r = subprocess.run([getfacl, "-c", path], capture_output=True, text=True)
        entries = []
        for ln in r.stdout.splitlines():
            if not ln.strip() or ln.startswith("#"):
                continue
            parts = ln.split(":", 2)
            if len(parts) != 3:
                continue
            qual, ident, perms = parts
            if ident and not ident.isdigit():
                try:
                    if qual == "group":
                        import grp as _grp
                        ident = str(_grp.getgrnam(ident).gr_gid)
                    elif qual.startswith("user"):
                        # Step 69B.1.4: named user qualifiers are normalized to
                        # their numeric uid as well, so EVERY id field is numeric.
                        import pwd as _pwd
                        ident = str(_pwd.getpwnam(ident).pw_uid)
                except (KeyError, ImportError, OverflowError, OSError):
                    pass  # keep the name; numeric comparison degrades gracefully
            entries.append((qual.strip(), ident.strip(), perms.strip()))
        return r.returncode, entries

    def access_denied(r):
        """Step 69B.1.4 section 4: a NEGATIVE permission assertion is accepted
        only when the switched process failed with a genuine PERMISSION denial
        (EACCES 'Permission denied' / EPERM 'Operation not permitted'). A
        missing file, a command error, a non-zero exit for any other reason, or
        an unrelated execution failure is NEVER a passing denial - otherwise a
        broken fixture would masquerade as a proven permission boundary."""
        if r.returncode == 0:
            return False
        err = (r.stderr or "").lower()
        return ("permission denied" in err or "errno 13" in err
                or "operation not permitted" in err or "errno 1]" in err
                or "errno 1:" in err)

    # Sandbox layout mirroring the documented production model
    # (INSTALLATION-PLAN.md + the module docstring above): the chroot root,
    # the two staging parents, the setgid request area, an unrelated
    # application's staging area and the protected results area.
    tmp = tempfile.mkdtemp(prefix="abda-posix-")
    chroot = tmp                                       # root:root 0755
    staging_root = os.path.join(tmp, "staging")          # abdeploy:abdeploy 0750 + ACL
    staging = os.path.join(staging_root, "disk-analyzer")  # abdeploy:abdeploy 0750 + ACL
    requests_dir = os.path.join(staging, "requests")     # abdeploy:abrelease-read 2750 + dACL
    other_app = os.path.join(staging_root, "other-app")  # unrelated app staging (parity)
    other_artifact = os.path.join(other_app, "staged-artifact.bin")
    results = os.path.join(tmp, "results")               # root:root 0755
    results_da = os.path.join(results, "disk-analyzer")  # abresults:abrelease-read 2750
    rejected_dir = os.path.join(results_da, "rejected")
    helper_path = os.path.join(tmp, "helper.py")
    try:
        # Step 69B.1.4 section 1: os.makedirs(requests_dir) ALREADY creates the
        # staging parents recursively; the previously present redundant
        # os.makedirs(staging_root)/os.makedirs(staging) calls raised
        # FileExistsError on Linux before any permission assertion ran. The
        # complete production-mirroring hierarchy is still created below.
        os.makedirs(requests_dir)
        os.makedirs(other_app)
        os.makedirs(results_da)
        os.makedirs(rejected_dir)
        with open(helper_path, "w", encoding="utf-8") as fh:
            fh.write(_HELPER)
        os.chmod(helper_path, 0o644)

        # Step 69B.1.3 section 1: TRUSTED MODULE FIXTURE. The switched identities
        # must import ONLY the trusted repository modules, from a root-owned,
        # read-only location that requires NO access to private checkout parent
        # directories. The fixture is root:root 0755 (traversable/readable by
        # everyone, writable by nobody else), the module files are 0644, and the
        # path is absolute. run_as injects ABDA_LIB_DIR=<fixture> into EVERY
        # helper invocation; only the two trusted modules are copied (they form a
        # self-contained pair: ab_result_store imports ab_server_contract, and
        # both import stdlib only). The fixture is removed with the test root.
        lib_dir = os.path.join(tmp, "trusted-modules")
        os.makedirs(lib_dir)
        os.chmod(lib_dir, 0o755)  # deterministic regardless of the harness umask
        repo_linux = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        for mod_name in ("ab_server_contract.py", "ab_result_store.py"):
            dst = os.path.join(lib_dir, mod_name)
            shutil.copyfile(os.path.join(repo_linux, mod_name), dst)
            os.chmod(dst, 0o644)

        # Ownership/modes (Step 69B.1.4 section 3 - the fixture now reproduces
        # the owner-confirmed environment EXACTLY): the chroot root and results
        # parent are root:root 0755 (traversable, not writable by anyone else);
        # BOTH staging parents are UID_UPLOADER:GID_UPLOADER 0750 (production:
        # abdeploy:abdeploy - the previous fixture wrongly applied root:root
        # 0755 to staging_root, which also let the unrelated account traverse
        # it, so PP9d could only pass for the wrong reason); the request area is
        # setgid 2750 UID_UPLOADER:GID_READ (abdeploy:abrelease-read); the
        # results area is setgid 2750 UID_WRITER:GID_READ (abresults:abrelease-
        # read). The documented ACLs are applied AFTER base ownership/modes.
        subprocess.run(["chown", "root:root", chroot, results], check=True)
        subprocess.run(["chmod", "0755", chroot, results], check=True)
        subprocess.run(["chown", "%d:%d" % (UID_UPLOADER, GID_UPLOADER),
                        staging_root, staging], check=True)
        subprocess.run(["chmod", "0750", staging_root, staging], check=True)
        subprocess.run(["chown", "%d:%d" % (UID_UPLOADER, GID_UPLOADER), other_app],
                       check=True)
        subprocess.run(["chmod", "0750", other_app], check=True)
        subprocess.run(["chown", "%d:%d" % (UID_UPLOADER, GID_READ), requests_dir],
                       check=True)
        subprocess.run(["chmod", "2750", requests_dir], check=True)
        subprocess.run(["chown", "%d:%d" % (UID_WRITER, GID_READ), results_da,
                        rejected_dir], check=True)
        subprocess.run(["chmod", "2750", results_da, rejected_dir], check=True)

        # The documented access design: traverse-only named-group ACL entries
        # on BOTH staging parents (execute for abrelease-read, never read), and
        # a default group ACL on the setgid request area.
        set_acl(staging_root, ["g:%d:--x" % GID_READ])
        set_acl(staging, ["g:%d:--x" % GID_READ])
        set_acl(requests_dir, ["g::r--"], default=True)

        # Step 69B.1.4 section 4: the unrelated application's staged artifact is
        # a REAL file, created AS the uploader with the production shape
        # 0640 UID_UPLOADER:GID_UPLOADER. The previous fixture referenced
        # other_artifact in PP8e/PP9e without ever creating it - a missing file
        # makes every "denied" result meaningless (it passes for the wrong
        # reason). Existence, shape and the uploader's OWN read access are now
        # verified before any unauthorized-access test references the file, and
        # every negative assertion below uses access_denied() so only a genuine
        # EACCES/EPERM counts.
        r = run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                   [sys.executable, helper_path, "create-file",
                    other_artifact], umask="027")
        check("PP8h the unrelated application's staged artifact exists with the "
              "production 0640 uploader:uploader shape",
              r.returncode == 0 and os.path.isfile(other_artifact)
              and (os.stat(other_artifact).st_mode & 0o777) == 0o640
              and os.stat(other_artifact).st_uid == UID_UPLOADER
              and os.stat(other_artifact).st_gid == GID_UPLOADER, r.stderr)
        check("PP8i the uploader can read its own application's staged artifact "
              "(positive control: the negative tests below are denials of an "
              "EXISTING file, never of a missing one)",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     [sys.executable, helper_path, "read-file",
                      other_artifact]).returncode == 0)

        # ---- Harness integrity: verify the identity switch ITSELF succeeded
        # before ANY negative permission test is accepted.
        def observed_identity(uid, gid, groups):
            r = run_as(uid, gid, groups,
                       [sys.executable, helper_path, "id"])
            if r.returncode != 0:
                return None
            try:
                parts = r.stdout.split()
                return (int(parts[0]), int(parts[1]),
                        set(int(x) for x in parts[2].strip("[]").split(",") if x.strip()))
            except (ValueError, IndexError):
                return None

        up = observed_identity(UID_UPLOADER, GID_UPLOADER, [GID_READ])
        check("PP0a uploader identity switch verified (uid/gid/supplementary)",
              up == (UID_UPLOADER, GID_UPLOADER, {GID_READ}), repr(up))
        wr = observed_identity(UID_WRITER, GID_WRITER, [GID_READ])
        check("PP0b results-writer identity switch verified (uid/gid/supplementary)",
              wr == (UID_WRITER, GID_WRITER, {GID_READ}), repr(wr))
        un = observed_identity(UID_UNRELATED, GID_UNRELATED, None)
        check("PP0c unrelated identity switch verified (uid/gid, no supplementary)",
              un == (UID_UNRELATED, GID_UNRELATED, set()), repr(un))
        # PP0g: trusted module provenance - a switched identity (here the one with
        # NO supplementary groups, exercising the --clear-groups policy) imports
        # the trusted repository modules ONLY from the root-owned fixture
        # directory, at absolute paths, never from a private checkout location.
        r = run_as(UID_UNRELATED, GID_UNRELATED, None,
                   [sys.executable, helper_path, "module-path"])
        module_paths = r.stdout.split() if r.returncode == 0 else []
        check("PP0g switched identity imports only the trusted fixture modules "
              "(absolute paths inside the root-owned fixture)",
              r.returncode == 0 and len(module_paths) == 2
              and all(os.path.isabs(p) for p in module_paths)
              and all(os.path.dirname(p) == lib_dir for p in module_paths),
              repr(r.stdout) if r.returncode == 0 else repr(r.stderr))
        if failures:
            # A broken identity switch invalidates every negative test below;
            # fail the battery rather than risk counting a launch failure as a
            # successful permission-denied test.
            print()
            print("posix permission checks passed: %d" % checks)
            print("posix permission failures: %d" % len(failures))
            for f in failures:
                print("  FAIL: %s" % f)
            return 1

        # ---- PP0d: production-shape parity + the traverse ACL is really there.
        # The staging parents keep the production modes 0750 with owner/group
        # abdeploy (never loosened), and the named-group ACL entry grants the
        # read-only group EXECUTE ONLY (never read/list).
        shape_ok = True
        for d in (staging_root, staging):
            st = os.stat(d)
            if ((st.st_mode & 0o7777) != 0o750 or st.st_uid != UID_UPLOADER
                    or st.st_gid != GID_UPLOADER):
                shape_ok = False
        check("PP0d both staging parents keep the production shape 0750 abdeploy:abdeploy",
              shape_ok)
        # Step 69B.1.3 section 3: NUMERIC comparison - getfacl output is
        # normalized to numeric ids first (see getfacl_numeric), and a getfacl
        # failure fails the check (fail-closed), never counts as a pass.
        rc_e, entries_e = getfacl_numeric(staging_root)
        traverse_e = [e for e in entries_e
                      if e[0] == "group" and e[1] == str(GID_READ) and e[2] == "--x"]
        check("PP0e the traverse-only named-group ACL entry is present on staging/",
              rc_e == 0 and len(traverse_e) == 1,
              "rc=%d entries=%r" % (rc_e, entries_e))
        rc_f, entries_f = getfacl_numeric(staging)
        traverse_f = [e for e in entries_f
                      if e[0] == "group" and e[1] == str(GID_READ) and e[2] == "--x"]
        check("PP0f the traverse-only named-group ACL entry is present on staging/disk-analyzer/",
              rc_f == 0 and len(traverse_f) == 1,
              "rc=%d entries=%r" % (rc_f, entries_f))

        req = {
            "schemaVersion": 1, "requestId": "a" * 32, "operation": "validate",
            "application": "AB Disk Analyzer", "version": "1.2.1",
            "requestedUtc": "2026-12-18T00:00:00Z",
            "manifestSha256": "b" * 64, "signatureSha256": "c" * 64,
            "exeSha256": "d" * 64, "zipSha256": "e" * 64, "includeZip": True,
        }
        req_path = os.path.join(tmp, "request-a.json")
        with open(req_path, "w", encoding="utf-8") as fh:
            import json
            json.dump(req, fh)
        os.chmod(req_path, 0o644)
        result_path = os.path.join(results_da,
                                   contract.expected_result_filename("a" * 32))

        # ---- PP1: the result files are created AS THE SIMULATED WRITER, with a
        # deliberately restrictive umask; the publication policy must still set
        # the approved mode EXACTLY (0640 writer:read-group).
        r = run_as(UID_WRITER, GID_WRITER, [GID_READ],
                   [sys.executable, helper_path, "init-result",
                    results_da, req_path, GID_READ], umask="077")
        check("PP1 results writer created the initial result under a 077 umask",
              r.returncode == 0 and r.stdout.strip() == "PENDING", r.stderr)
        st = os.stat(result_path)
        check("PP1b published result carries the approved mode/ownership 0640 writer:read-group",
              (st.st_mode & 0o7777) == PUB_MODE and st.st_uid == UID_WRITER
              and st.st_gid == GID_READ,
              "mode=%o uid=%d gid=%d" % (st.st_mode & 0o7777, st.st_uid, st.st_gid))

        # PP2: the staging uploader (read-only group member) CAN read the result.
        check("PP2 uploader can read the protected result via the read-only group",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     [sys.executable, helper_path, "read-file",
                      result_path]).returncode == 0)

        # PP3-PP6: the uploader CANNOT create / replace / rename / delete in the
        # protected area (write access to the directory belongs to the writer).
        # Step 69B.1.4 section 4: each negative assertion is accepted ONLY via
        # access_denied() - a genuine EACCES/EPERM - never a bare non-zero exit.
        check("PP3 uploader cannot create in the protected results area",
              access_denied(run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                                   [sys.executable, helper_path, "create-file",
                                    os.path.join(results_da, "forged.json")])))
        check("PP4 uploader cannot modify/replace a protected result",
              access_denied(run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                                   ["sh", "-c", "echo forged > %s" % result_path])))
        check("PP5 uploader cannot rename within the protected results area",
              access_denied(run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                                   ["mv", result_path,
                                    os.path.join(results_da, "x.json")])))
        check("PP6 uploader cannot delete the protected results area or its files",
              access_denied(run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                                   ["rm", "-rf", results_da]))
              and os.path.isfile(result_path))
        check("PP6b uploader cannot remove the root-owned results parent",
              access_denied(run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                                   ["rmdir", results]))
              and os.path.isdir(results))

        # PP7: newly uploaded requests inherit USABLE permissions through the
        # COMPLETE production hierarchy (staging/ -> staging/disk-analyzer/ ->
        # requests/): the uploader writes a request file (umask 027 -> 0640),
        # the SETGUID directory guarantees the file's GROUP is the read-only
        # group (never relies on a non-setgid directory assigning its group),
        # and the results writer can read it by traversing the ACL entries.
        uploaded_request = os.path.join(
            requests_dir, contract.expected_request_filename("a" * 32))
        r = run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                   [sys.executable, helper_path, "create-file",
                    uploaded_request], umask="027")
        check("PP7a uploader can create a request file in the request area",
              r.returncode == 0, r.stderr)
        check("PP7b the setgid request area assigned the uploaded file the read-only group "
              "(group inheritance proven, not luck)",
              os.path.isfile(uploaded_request)
              and os.stat(uploaded_request).st_gid == GID_READ,
              "gid=%s" % (os.stat(uploaded_request).st_gid
                          if os.path.isfile(uploaded_request) else None))
        check("PP7c the results writer can read the uploaded request through the full "
              "staging hierarchy (traverse ACL entries + group membership)",
              run_as(UID_WRITER, GID_WRITER, [GID_READ],
                     [sys.executable, helper_path, "read-file",
                      uploaded_request]).returncode == 0)
        check("PP7d the results writer can LIST the request area (group r-x on requests/)",
              run_as(UID_WRITER, GID_WRITER, [GID_READ],
                     ["ls", requests_dir]).returncode == 0)
        check("PP7e the results writer CANNOT create files in the request area "
              "(group is r-x, never w)",
              access_denied(run_as(UID_WRITER, GID_WRITER, [GID_READ],
                                   [sys.executable, helper_path, "create-file",
                                    os.path.join(requests_dir, "forged.json")])))

        # PP7f/PP7g/PP7h: DEFAULT-ACL INHERITANCE (Step 69B.1.3 section 3).
        # The default group ACL on requests/ is the umask-proof defence in
        # depth: an uploaded request created under the MOST hostile umask 077
        # (mode bits alone would be 0600, unreadable by the writer through the
        # mode) must still be readable by the results writer through the
        # inherited default ACL, and the file must carry a group-readable ACL
        # entry. This verifies inheritance itself - never that a non-setgid
        # directory happens to assign its group.
        hostile_request = os.path.join(
            requests_dir, contract.expected_request_filename("f" * 32))
        r = run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                   [sys.executable, helper_path, "create-file",
                    hostile_request], umask="077")
        check("PP7f uploader can create a request under a 077 umask",
              r.returncode == 0, r.stderr)
        check("PP7g default-ACL inheritance: the results writer can read a request "
              "uploaded under umask 077 (inherited default ACL, not umask luck)",
              run_as(UID_WRITER, GID_WRITER, [GID_READ],
                     [sys.executable, helper_path, "read-file",
                      hostile_request]).returncode == 0)
        rc_h, entries_h = getfacl_numeric(hostile_request)
        group_read_h = [e for e in entries_h
                        if e[0] == "group" and len(e[2]) == 3 and e[2][0] == "r"]
        check("PP7h the uploaded request carries a group-readable ACL entry "
              "(structural confirmation of default-ACL inheritance)",
              rc_h == 0 and len(group_read_h) >= 1,
              "rc=%d entries=%r" % (rc_h, entries_h))

        # PP8: the results writer CANNOT modify EITHER staging parent (both are
        # 0750 abdeploy:abdeploy; the writer's only grant is the traverse-only
        # ACL entry), and cannot traverse into an unrelated application's
        # staging area at all.
        check("PP8 results writer cannot modify the staging/disk-analyzer area",
              access_denied(run_as(UID_WRITER, GID_WRITER, [GID_READ],
                                   [sys.executable, helper_path, "create-file",
                                    os.path.join(staging, "forged")])))
        check("PP8b results writer cannot modify the staging root",
              access_denied(run_as(UID_WRITER, GID_WRITER, [GID_READ],
                                   [sys.executable, helper_path, "create-file",
                                    os.path.join(staging_root, "forged")])))
        check("PP8c results writer cannot LIST staging/ (traverse-only ACL: no read bit)",
              access_denied(run_as(UID_WRITER, GID_WRITER, [GID_READ],
                                   ["ls", staging_root])))
        check("PP8d results writer cannot LIST staging/disk-analyzer/ (traverse-only ACL)",
              access_denied(run_as(UID_WRITER, GID_WRITER, [GID_READ],
                                   ["ls", staging])))
        check("PP8e results writer cannot read an unrelated application's staged artifact",
              access_denied(run_as(UID_WRITER, GID_WRITER, [GID_READ],
                                   [sys.executable, helper_path, "read-file",
                                    other_artifact])))
        check("PP8f results writer cannot list an unrelated application's staging area",
              access_denied(run_as(UID_WRITER, GID_WRITER, [GID_READ],
                                   ["ls", other_app])))

        # PP8g: staged artifacts inside the disk-analyzer staging area keep the
        # production 0640 abdeploy:abdeploy shape and stay UNREADABLE by the
        # results writer (traverse access never broadens to staged content).
        staged_artifact = os.path.join(staging, "staged-exe.bin")
        r = run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                   [sys.executable, helper_path, "create-file",
                    staged_artifact], umask="027")
        check("PP8g staged artifact created by the uploader keeps 0640 abdeploy:abdeploy "
              "and is unreadable by the results writer",
              r.returncode == 0 and os.path.isfile(staged_artifact)
              and (os.stat(staged_artifact).st_mode & 0o777) == 0o640
              and os.stat(staged_artifact).st_uid == UID_UPLOADER
              and os.stat(staged_artifact).st_gid == GID_UPLOADER
              and access_denied(run_as(UID_WRITER, GID_WRITER, [GID_READ],
                                       [sys.executable, helper_path, "read-file",
                                        staged_artifact])))

        # PP9: an unrelated unprivileged account has NO access to protected
        # results, the request area, either staging parent or the unrelated
        # application's staging area.
        check("PP9a unrelated account cannot read a protected result",
              access_denied(run_as(UID_UNRELATED, GID_UNRELATED, None,
                                   [sys.executable, helper_path, "read-file",
                                    result_path])))
        check("PP9b unrelated account cannot read the uploaded request",
              access_denied(run_as(UID_UNRELATED, GID_UNRELATED, None,
                                   [sys.executable, helper_path, "read-file",
                                    uploaded_request])))
        check("PP9c unrelated account cannot list the staging uploader area",
              access_denied(run_as(UID_UNRELATED, GID_UNRELATED, None,
                                   ["ls", staging])))
        check("PP9d unrelated account cannot traverse the staging root",
              access_denied(run_as(UID_UNRELATED, GID_UNRELATED, None,
                                   ["ls", staging_root])))
        check("PP9e unrelated account cannot read the unrelated application's artifact",
              access_denied(run_as(UID_UNRELATED, GID_UNRELATED, None,
                                   [sys.executable, helper_path, "read-file",
                                    other_artifact])))

        # PP10: lifecycle transitions performed by the writer preserve the
        # approved permissions on every generated file state, and the uploader
        # can still read the terminal result.
        for state in ("RUNNING", "PASS"):
            r = run_as(UID_WRITER, GID_WRITER, [GID_READ],
                       [sys.executable, helper_path, "transition",
                        results_da, "a" * 32, state, GID_READ])
            check("PP10 writer transition to %s succeeded" % state,
                  r.returncode == 0, r.stderr)
            st = os.stat(result_path)
            check("PP10b transition to %s preserved the approved mode/ownership" % state,
                  (st.st_mode & 0o7777) == PUB_MODE and st.st_uid == UID_WRITER
                  and st.st_gid == GID_READ,
                  "mode=%o uid=%d gid=%d" % (st.st_mode & 0o7777, st.st_uid, st.st_gid))
        check("PP10c uploader can still read the terminal result after transitions",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     [sys.executable, helper_path, "read-file",
                      result_path]).returncode == 0)
        v = store.verdict_for(results_da, "a" * 32, req)
        check("PP10d the terminal PASS result is contract-valid and correlated",
              v["verdict"] == contract.STATE_PASS, v.get("reason", ""))

        # PP11: the store lock file is internal bookkeeping, never an unexpected
        # entry, and scan_store still separates valid results from unexpected ones.
        valid, unexpected = store.scan_store(results_da)
        check("PP11 scan_store ignores the internal lock file and reports the valid result",
              any(x.get("requestId") == "a" * 32 for x in valid)
              and not any(u.get("entry") == ".ab-store.lock" for u in unexpected))

        # PP12: a symlink planted by the uploader inside the staging area is
        # never trusted by the reader.
        link_path = os.path.join(staging, "result-" + "b" * 32 + ".json")
        run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
               ["ln", "-s", "/etc/passwd", link_path])
        verdict = store.verdict_for(staging, "b" * 32, req)
        check("PP12 symlink in untrusted area is never trusted",
              verdict["verdict"] != contract.STATE_PASS)

        # ---- PP13 (Step 69B.1.4 section 5): SPLIT into distinct checks.
        # PP13a = static unit validation of the template itself; PP13b =
        # installed-service readiness. Permission testing (PP0-PP12/PP14) is
        # already a separate concern. The processor exists IN THIS REPOSITORY
        # (server/linux/ab_disk_results_process.py, Step 69B.2) but is NOT
        # INSTALLED: pre-installation the production path
        # /opt/abservers/scripts/ab-disk-results-process.py does not exist, and
        # that absence is reported accurately as BLOCKED - never suppressed,
        # never counted as a passing check, and never worked around with a dummy
        # processor or a fabricated executable.
        template = os.path.join(os.path.dirname(os.path.dirname(
            os.path.abspath(__file__))), "systemd",
            "ab-disk-results-writer.service")
        processor_path = "/opt/abservers/scripts/ab-disk-results-process.py"
        systemd_analyze = shutil.which("systemd-analyze")
        if systemd_analyze and os.path.isfile(template):
            # PP13a: STATIC UNIT VALIDATION. Findings that concern ONLY the
            # documented missing future processor are reported as BLOCKED (the
            # dependency is absent by design before installation); ANY other
            # finding is a hard failure - unrelated verification errors are
            # never suppressed.
            r = subprocess.run([systemd_analyze, "verify", template],
                               capture_output=True, text=True)
            findings = [ln.strip()
                        for ln in (r.stdout or "").splitlines()
                        if ln.strip()]
            findings += [ln.strip()
                         for ln in (r.stderr or "").splitlines()
                         if ln.strip() and ln.strip() not in findings]
            if r.returncode == 0:
                check("PP13a results-writer service template validates cleanly "
                      "(systemd-analyze verify)", True)
            else:
                foreign = [ln for ln in findings if processor_path not in ln]
                if not foreign:
                    blocked.append(
                        "PP13a static unit validation: systemd-analyze verify failed "
                        "with findings concerning ONLY the repository-implemented "
                        "processor that is NOT YET INSTALLED at %s - expected "
                        "pre-installation, reported accurately as BLOCKED, never as a "
                        "pass (%s)"
                        % (processor_path, "; ".join(findings) or "no findings"))
                    print("BLOCKED PP13a: only the not-yet-installed processor %s was "
                          "reported by systemd-analyze verify (expected before "
                          "installation)." % processor_path)
                else:
                    check("PP13a results-writer service template validates cleanly "
                          "(systemd-analyze verify)", False, "; ".join(findings))
        else:
            blocked.append(
                "PP13a static unit validation is NOT RUN: systemd-analyze is "
                "unavailable or the template is missing - a missing tool must never "
                "count as a passing validation.")
            print("BLOCKED PP13a: systemd-analyze unavailable or template not found; "
                  "static unit validation NOT RUN.")

        # PP13b: INSTALLED-SERVICE READINESS. Readiness means the service's
        # ExecStart executable EXISTS and is EXECUTABLE. The evaluator is proven
        # with probes first (missing path -> not ready, a real executable ->
        # ready, a non-executable file -> not ready), so the evaluator itself can
        # never pass a missing or non-executable processor. Pre-installation the
        # unit is not installed and the production path
        # /opt/abservers/scripts/ab-disk-results-process.py does not exist yet
        # (the processor is implemented IN THIS REPOSITORY but not deployed)
        # -> BLOCKED, never a pass. Once the unit IS installed, an absent or
        # non-executable ExecStart target is a hard failure. FULL systemd
        # verification remains a mandatory requirement before installation
        # approval.
        def readiness_ok(path):
            return os.path.isfile(path) and os.access(path, os.X_OK)

        probe_missing = os.path.join(tmp, "no-such-processor.py")
        probe_nonexec = os.path.join(tmp, "nonexec-processor.py")
        with open(probe_nonexec, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexit 0\n")
        os.chmod(probe_nonexec, 0o644)
        check("PP13b readiness evaluator distinguishes missing / executable / "
              "non-executable correctly (probe battery)",
              readiness_ok(probe_missing) is False
              and readiness_ok(sys.executable) is True
              and readiness_ok(probe_nonexec) is False)

        unit_installed = False
        systemctl = shutil.which("systemctl")
        if systemctl:
            r = subprocess.run([systemctl, "cat",
                                "ab-disk-results-writer.service"],
                               capture_output=True, text=True)
            unit_installed = r.returncode == 0
        if unit_installed:
            check("PP13b installed-service readiness: the required ExecStart "
                  "executable exists and is executable",
                  readiness_ok(processor_path), processor_path)
        else:
            blocked.append(
                "PP13b installed-service readiness is BLOCKED pre-installation: the "
                "ab-disk-results-writer.service unit is not installed and its "
                "ExecStart target %s does not exist yet (the processor is implemented "
                "in this repository - server/linux/ab_disk_results_process.py - but "
                "is not deployed to any server). It is never fabricated to force a "
                "result; full systemd verification is a mandatory requirement before "
                "installation approval." % processor_path)
            print("BLOCKED PP13b: ab-disk-results-writer.service is not installed and "
                  "the production processor path %s does not exist yet (repository "
                  "implementation not deployed; never fabricated)." % processor_path)

        # PP14: RESTRICTIVE PERMISSION PRESERVATION after the whole battery
        # (Step 69B.1.3 section 3): no check above loosened a production-shape
        # mode, ownership or the published-result policy. The terminal result
        # file still carries the approved 0640 writer:read-group shape.
        preserved = True
        for d, want_mode, want_uid, want_gid in (
                (chroot, 0o755, 0, 0),
                (staging_root, 0o750, UID_UPLOADER, GID_UPLOADER),
                (staging, 0o750, UID_UPLOADER, GID_UPLOADER),
                (requests_dir, 0o2750, UID_UPLOADER, GID_READ),
                (results, 0o755, 0, 0),
                (results_da, 0o2750, UID_WRITER, GID_READ),
                (rejected_dir, 0o2750, UID_WRITER, GID_READ),
                (other_app, 0o750, UID_UPLOADER, GID_UPLOADER)):
            st = os.stat(d)
            if ((st.st_mode & 0o7777) != want_mode or st.st_uid != want_uid
                    or st.st_gid != want_gid):
                preserved = False
                print("  PP14 drift: %s mode=%o uid=%d gid=%d (want %o/%d/%d)"
                      % (d, st.st_mode & 0o7777, st.st_uid, st.st_gid,
                         want_mode, want_uid, want_gid))
        st_res = os.stat(result_path)
        check("PP14 restrictive production directory permissions and the published "
              "result shape are preserved after the whole battery",
              preserved and (st_res.st_mode & 0o7777) == PUB_MODE
              and st_res.st_uid == UID_WRITER and st_res.st_gid == GID_READ,
              "result mode=%o uid=%d gid=%d"
              % (st_res.st_mode & 0o7777, st_res.st_uid, st_res.st_gid))

        print()
        print("posix permission checks passed: %d" % checks)
        print("posix permission failures: %d" % len(failures))
        for f in failures:
            print("  FAIL: %s" % f)
        if blocked:
            print("blocked (documented future dependencies / unavailable tools; "
                  "NEVER counted as passing): %d" % len(blocked))
            for b in blocked:
                print("  BLOCKED: %s" % b)
        return 1 if failures else 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())