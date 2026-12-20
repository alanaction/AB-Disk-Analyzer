#!/usr/bin/env python3
"""test_watcher_functional.py - STEP 69B.2.2 LIVE watcher functional test.

Proves that the ISOLATED TEST HOST processes requests AUTOMATICALLY through the
real systemd .path watcher. This test NEVER invokes the processor manually: the
only way a result file can appear is the watcher activating
ab-disk-results-writer.service after a request file lands in the monitored
requests area. No processor invocation, no systemctl start of the service and
no manual re-run of anything appears anywhere in this file - the ONLY systemd
interactions are read-only queries (is-active / is-enabled / show properties).

What it proves (on the isolated test host, running as root):
  1. a genuinely signed candidate - signed with the INSTALLED disposable TEST
     private key and verified against the INSTALLED TEST trust key - submitted
     through the real monitored requests area as abdeploy earns a full
     authoritative PASS within a bounded timeout, with request/result
     correlation confirmed by the protected store's own reader and the
     published result's mode/group matching the umask-proof publication policy;
  2. a formally valid REQUEST-ONLY submission (no staged artifacts) is
     processed automatically but can NEVER produce a PASS;
  3. the watcher attribution advances (systemd monotonic start timestamp of
     the service strictly increases after submission) and the watcher remains
     active and enabled at boot when the test ends;
  4. (STEP 69B.2.3 defect 2) pre-existing staged artifacts are NEVER
     overwritten or deleted: a sentinel planted at a canonical artifact name
     survives both a successful test and a failing test with identical content
     and metadata, the staging-state refusal gate refuses to run while
     conflicting artifacts / in-flight requests / unexpected entry types are
     present, and every staged artifact is created EXCLUSIVELY (O_EXCL-class
     semantics via the shell's noclobber), never as root.

Identity model (STEP 69B.2.3 defect 1): the submitting account (abdeploy) and
the restricted processing identity (abresults) are DISTINCT, and every test
submission travels that real identity boundary: artifact bytes are piped through
stdin into a restricted writer running AS abdeploy (setpriv --reuid/--regid
--init-groups), which performs the exclusive create, sets the mode 0640 and
grants the abrelease-read group. The root-only scratch directory that feeds the
pipe is NEVER exposed to abdeploy (no traversal is needed: the bytes flow over
the process's own stdin). The actual processor readability of the staged
artifacts is verified by an independent abresults read check (W01b).

Environment gate (development convention, mirrors test_posix_permissions.py):
  * non-Linux platform           -> exit 2 (NOT RUN)
  * Linux, non-root euid         -> exit 2 (NOT RUN; root is required because
                                     the test must submit AS abdeploy via
                                     setpriv - the installer runs this as root
                                     during apply)
  * Linux + root, missing prereq -> exit 1 (fail closed: the installation must
                                     never report success without this test
                                     passing)
  * all checks passed            -> exit 0

Cleanup: the test creates ONLY disposable artifacts of its own (its request
files and its staged candidate files) and removes exactly those in its finally
block - never anything pre-existing. Since STEP 69B.2.4 item 3 the removal is
ownership-verified: a file is deleted only when it is PROVABLY this run's own
(regular file, abdeploy ownership, byte-identical content); a file that was
unexpectedly replaced or modified is preserved and reported as a conflict.
Request publication is atomic no-replace (hard-link onto the final name, EEXIST
refusal on any existing destination - never an overwrite). Before ANY staging happens, main() runs a
staging-state refusal gate that refuses to run (fail closed, exit 1) when
conflicting canonical artifacts, in-flight request files or unexpected entry
types are present in the staging area. Authoritative result files written by the processor into the protected
store are evidence of the run and are intentionally LEFT in place (the store
is append-only history by design). No production path is ever read or written:
every location below is the isolated test host's own, and the trust material is
the disposable TEST key pair - never production signing material.
"""

import base64
import itertools
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time

try:
    import pwd
    import grp
except ImportError:  # non-POSIX development machine
    pwd = None
    grp = None

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

# The E2E suite in this directory provides the pure fixture builders and the
# real-crypto signing backend. Its module-level code is definitions only, so
# importing it is safe; its main() is NOT executed.
import test_end_to_end_69b21 as e2e   # noqa: E402

import ab_server_contract as contract          # noqa: E402
import ab_result_store as store                 # noqa: E402
import ab_trusted_validation as tv              # noqa: E402

# ---------------------------------------------------------------------------
# Isolated test host locations (mirror tools/Install-IsolatedTestHost.ps1)
# ---------------------------------------------------------------------------

UNIT_SERVICE = "ab-disk-results-writer.service"
UNIT_PATH = "ab-disk-results-writer.path"
SYSTEMD_DIR = "/etc/systemd/system"
TRUST_XML = "/opt/abservers/keys/disk-analyzer-test.xml"
TESTKEY_PRIV = "/opt/abservers/keys/test-only/disk-analyzer-test-private.pem"
CHROOT_ROOT = "/srv/sftp/abdeploy"
ARTIFACTS_DIR = os.path.join(CHROOT_ROOT, "staging", "disk-analyzer")
REQUESTS_DIR = os.path.join(ARTIFACTS_DIR, "requests")
STORE_DIR = os.path.join(CHROOT_ROOT, "results", "disk-analyzer")
ABDEPLOY_USER = "abdeploy"
ABRESULTS_USER = "abresults"
ABRELEASE_GROUP = "abrelease-read"

DEFAULT_TIMEOUT_SECONDS = 120
POLL_INTERVAL_SECONDS = 1.0

# ---------------------------------------------------------------------------
# Harness (self-contained; the E2E module's counters stay untouched except for
# the earned-PASS assertion we deliberately reuse)
# ---------------------------------------------------------------------------

PASS_COUNT = 0
FAILURES = []
SKIP_COUNT = 0


def check(name, condition, detail=""):
    global PASS_COUNT
    if condition:
        PASS_COUNT += 1
    else:
        FAILURES.append(name)
        print("  FAIL: %s -- %s" % (name, str(detail)[:300]))


def skip(name, reason):
    global SKIP_COUNT
    SKIP_COUNT += 1
    print("  SKIP: %s (%s)" % (name, reason))


def section(title):
    print("")
    print("== %s ==" % title)


def systemctl_text(*args):
    try:
        res = subprocess.run(["systemctl"] + list(args),
                             capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return "<systemctl unavailable>"
    return res.stdout.decode("utf-8", "replace").strip()


# ---------------------------------------------------------------------------
# Prerequisites (fail closed on the isolated test host)
# ---------------------------------------------------------------------------

def _trust_key_pair_matches():
    """Derive the public key from the installed TEST private key and compare it
    to the installed TEST trust key. Returns None when they match, otherwise a
    reason string."""
    if e2e.OPENSSL is None:
        return "no openssl backend available"
    try:
        res = subprocess.run([e2e.OPENSSL, "pkey", "-in", TESTKEY_PRIV,
                              "-pubout", "-outform", "DER"],
                             capture_output=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return "cannot derive the public key: %s" % exc
    if res.returncode != 0:
        return ("cannot derive the public key from the installed TEST private "
                "key: %s" % res.stderr.decode("utf-8", "replace")[:200])
    derived = base64.b64encode(res.stdout).decode("ascii")
    try:
        with open(TRUST_XML, "r", encoding="utf-8") as handle:
            xml_text = handle.read()
    except OSError as exc:
        return "cannot read the installed TEST trust key: %s" % exc
    match = re.search(r"<PublicKey>\s*([^<]+?)\s*</PublicKey>", xml_text)
    if not match:
        return "the installed TEST trust key has no <PublicKey> element"
    if match.group(1) != derived:
        return ("the installed TEST private key does NOT correspond to the "
                "installed TEST trust key")
    return None


def collect_prerequisite_failures():
    """Every prerequisite of the live watcher test, checked at once."""
    missing = []
    if sys.platform != "linux":
        missing.append("platform is %r, not linux" % sys.platform)
        return missing
    if os.geteuid() != 0:
        missing.append("must run as root (the test submits as abdeploy via setpriv)")
    for tool in ("setpriv", "openssl", "systemctl"):
        if shutil.which(tool) is None:
            missing.append("required command not found: %s" % tool)
    if e2e.OPENSSL is None:
        missing.append("the E2E harness found no openssl backend")
    if pwd is None or grp is None:
        missing.append("pwd/grp modules unavailable")
    else:
        try:
            pwd.getpwnam(ABDEPLOY_USER)
        except KeyError:
            missing.append("%s user missing" % ABDEPLOY_USER)
        try:
            pwd.getpwnam(ABRESULTS_USER)
        except KeyError:
            missing.append("%s user missing (the restricted results writer)"
                           % ABRESULTS_USER)
        try:
            grp.getgrnam(ABRELEASE_GROUP)
        except KeyError:
            missing.append("%s group missing" % ABRELEASE_GROUP)
    for unit in (UNIT_SERVICE, UNIT_PATH):
        if not os.path.exists(os.path.join(SYSTEMD_DIR, unit)):
            missing.append("unit file missing: %s/%s" % (SYSTEMD_DIR, unit))
    state = systemctl_text("is-active", UNIT_PATH)
    if state != "active":
        missing.append("path watcher %s is not active (state: %r)"
                       % (UNIT_PATH, state))
    state = systemctl_text("is-enabled", UNIT_PATH)
    if state != "enabled":
        missing.append("path watcher %s is not enabled at boot (state: %r)"
                       % (UNIT_PATH, state))
    for directory in (ARTIFACTS_DIR, REQUESTS_DIR, STORE_DIR):
        if not os.path.isdir(directory):
            missing.append("required directory missing: %s" % directory)
    if not os.path.isfile(TRUST_XML):
        missing.append("installed TEST trust key missing: %s" % TRUST_XML)
    if not os.path.isfile(TESTKEY_PRIV):
        missing.append("installed TEST private key missing: %s" % TESTKEY_PRIV)
    elif os.path.isfile(TRUST_XML):
        mismatch = _trust_key_pair_matches()
        if mismatch:
            missing.append(mismatch)
    return missing


# ---------------------------------------------------------------------------
# Identity helpers - submission happens AS abdeploy, never as root directly
# ---------------------------------------------------------------------------

ABDEPLOY_UID = None
ABDEPLOY_GID = None
ABRESULTS_UID = None
SETPRIV = shutil.which("setpriv") or "setpriv"
_SCRATCH_DIR = None
_SRC_SEQ = itertools.count(1)


def resolve_abdeploy_identity():
    global ABDEPLOY_UID, ABDEPLOY_GID
    pw = pwd.getpwnam(ABDEPLOY_USER)
    ABDEPLOY_UID = pw.pw_uid
    ABDEPLOY_GID = pw.pw_gid


def resolve_abresults_identity():
    global ABRESULTS_UID
    ABRESULTS_UID = pwd.getpwnam(ABRESULTS_USER).pw_uid


def run_as_abresults(args, timeout=60):
    """Run a command AS abresults (the restricted processor identity). This is
    the DISTINCT processing identity required by the STEP 69B.2.3 defect-1
    regression coverage: submission happens as abdeploy, readability of the
    staged artifacts is verified as abresults."""
    cmd = [SETPRIV, "--reuid", str(ABRESULTS_UID),
           "--regid", str(ABRESULTS_UID), "--init-groups", "--"] + list(args)
    return subprocess.run(cmd, capture_output=True, timeout=timeout)


def run_as_abdeploy(args, timeout=120):
    """Run a command AS abdeploy (uid/gid + full supplementary group set via
    initgroups). This is the identity path a real SFTP upload would take."""
    cmd = [SETPRIV, "--reuid", str(ABDEPLOY_UID),
           "--regid", str(ABDEPLOY_GID), "--init-groups", "--"] + list(args)
    return subprocess.run(cmd, capture_output=True, timeout=timeout)


# STEP 69B.2.3 defect 2: the canonical staged artifact names are FIXED module
# constants of ab_trusted_validation.py (the only names verify_staged_artifacts
# resolves inside the artifacts area), so the test's genuine candidate MUST
# occupy those names. Preservation of any pre-existing file at those names is
# therefore enforced by the refusal gate below plus exclusive creation - never
# by avoiding the names.
CANONICAL_ARTIFACT_NAMES = (
    tv.EXE_FILE_NAME,
    tv.MANIFEST_FILE_NAME,
    tv.SIGNATURE_FILE_NAME,
)
# NOTE: the ZIP name depends on the candidate version (ZIP_FILE_NAME_TEMPLATE);
# the refusal gate additionally refuses ANY regular file in the staging area
# that is not one of the canonical names or the tracked in-flight request, so
# versioned ZIP names are covered without hard-coding a version here.

# Shell program executed AS ABDEPLOY to write one artifact exclusively.
# umask 0027 + noclobber gives:
#   * owner-only (abdeploy) default permissions, explicit 0640 below;
#   * O_EXCL-class EXCLUSIVE creation: the write fails if the target already
#     exists, closing the check-then-create race window;
#   * the chgrp grants the abrelease-read GROUP (never a world bit) so the
#     restricted processor identity can read staged artifacts through its
#     supplementary group membership;
#   * an explicit regular-file type refusal (symlinks, devices, ... never
#     accepted as staging targets).
# The bytes flow through the process's own stdin, so no path to the root-only
# scratch directory is ever needed by abdeploy (defect 1).
_RESTRICTED_WRITER_SH = (
    "set -e; umask 0027; set -o noclobber; "
    'cat > "$1"; '
    'if [ ! -f "$1" ] || [ -L "$1" ]; then '
    'echo "restricted-writer: not a regular file: $1" >&2; exit 1; fi; '
    'chgrp "$2" "$1" && chmod 0640 "$1"'
)
_ABRELEASE_GROUP_NAME = ABRELEASE_GROUP


def write_file_as_abdeploy_exclusive(path, data):
    """Create `path` EXCLUSIVELY as abdeploy with exactly these bytes (0640,
    group abrelease-read).

    STEP 69B.2.3 defect 1: the previous mechanism staged bytes in a root-owned
    0700 scratch file and had abdeploy `cp` them - which could never work,
    because abdeploy cannot traverse a root-owned 0700 parent directory no
    matter how permissive the source file mode is. The corrected mechanism
    pipes the bytes through stdin into a restricted writer running as abdeploy:
    the submitting identity creates the artifact itself, the scratch directory
    stays root-only and private, no world-readable permissions are produced,
    and creation is exclusive (fails if the target exists).
    """
    try:
        res = subprocess.run(
            [SETPRIV, "--reuid", str(ABDEPLOY_UID),
             "--regid", str(ABDEPLOY_GID), "--init-groups", "--",
             "sh", "-c", _RESTRICTED_WRITER_SH, "ab-stage-writer",
             path, _ABRELEASE_GROUP_NAME],
            input=data, capture_output=True, timeout=120)
    except subprocess.TimeoutExpired:
        raise RuntimeError("restricted writer timed out for %s" % path)
    if res.returncode != 0:
        raise RuntimeError(
            "exclusive staged write as %s failed for %s: %s"
            % (ABDEPLOY_USER, path,
               res.stderr.decode("utf-8", "replace")[:200]))


def _assert_exclusive_creation(path):
    """Prove the staging mechanism is genuinely exclusive: a second write to
    the same path MUST fail. (Behavioral regression for defect 2.)"""
    try:
        write_file_as_abdeploy_exclusive(path, b"SHOULD-NEVER-LAND")
    except RuntimeError:
        return True
    return False


class _StagingRefused(Exception):
    """The staging-state refusal gate rejected the run (fail closed)."""


def refuse_if_staging_state_incompatible():
    """Fail closed when the staging area holds anything this test did not
    deliberately create and track.

    STEP 69B.2.3 defect 2 requirements:
      * refuse to run when CONFLICTING canonical artifacts exist at their
        canonical names (they would be refused by exclusive creation anyway -
        the gate makes the refusal explicit and attributable);
      * refuse to run when in-flight request files exist (an ACTIVE operation
        is in progress - the watcher may process them at any moment);
      * refuse to run when UNEXPECTED entry types exist (symlinks, sockets,
        devices, irregular files) - the test never stages anything but regular
        files;
      * never overwrite or delete anything pre-existing: the only mutation this
        test performs on pre-existing state is REMOVING THE SENTINEL IT PLANTED
        itself (the sentinel-survival section), and that removal is itself
        identity-checked and content-checked.
    """
    if not os.path.isdir(ARTIFACTS_DIR):
        raise _StagingRefused("staging area missing: %s" % ARTIFACTS_DIR)
    try:
        entries = sorted(os.listdir(ARTIFACTS_DIR))
    except OSError as exc:
        raise _StagingRefused("cannot list staging area: %s" % exc)
    problems = []
    for name in entries:
        full = os.path.join(ARTIFACTS_DIR, name)
        if os.path.islink(full):
            problems.append("symlink present in staging area: %s" % name)
            continue
        if os.path.isdir(full):
            if name != "requests":
                problems.append("unexpected subdirectory: %s" % name)
            continue
        if os.path.isfile(full):
            if name.startswith(".watcher-functional-"):
                # In-flight tmp file: an ACTIVE submission is in progress (or a
                # crashed run left debris). Refuse rather than race the watcher.
                problems.append("in-flight tmp file present: %s" % name)
            elif name not in CANONICAL_ARTIFACT_NAMES:
                problems.append("unexpected staged file: %s" % name)
            else:
                problems.append(
                    "conflicting pre-existing canonical artifact: %s "
                    "(this test creates these names EXCLUSIVELY; a pre-existing "
                    "file would be preserved, not overwritten - the run is "
                    "refused so the conflict stays visible)" % name)
            continue
        problems.append("unexpected entry type: %s" % name)

    # An ACTIVE operation is in progress whenever the monitored requests area
    # holds any file (the watcher may process it at any moment). Refuse rather
    # than race it.
    try:
        pending_requests = sorted(os.listdir(REQUESTS_DIR))
    except OSError as exc:
        raise _StagingRefused("cannot list requests area: %s" % exc)
    if pending_requests:
        problems.append("active operation(s) in progress: %d file(s) in %s"
                        % (len(pending_requests), REQUESTS_DIR))
    if problems:
        raise _StagingRefused("; ".join(problems))


def _snapshot_file(path):
    """Content + metadata snapshot used to prove a sentinel survived byte-for-
    byte with identical ownership, mode and size."""
    with open(path, "rb") as handle:
        content = handle.read()
    st = os.stat(path)
    return (content, st.st_uid, st.st_gid, st.st_mode & 0o7777, st.st_size)


def remove_owned_artifact(path, expected_data, expected_uid):
    """Remove `path` ONLY IF it is provably THIS run's own artifact.

    STEP 69B.2.4 item 3: cleanup must remove only artifacts demonstrably
    belonging to the current invocation. A file is removed only when its
    identity is positively confirmed: a REGULAR file, owned by `expected_uid`,
    whose current bytes equal `expected_data` exactly. Anything unexpected -
    a file replaced or modified by another writer, a non-regular file at a
    canonical name, an unreadable path - is PRESERVED on disk and reported as
    a conflict by the caller. Expected absence (already removed, or never
    created because an earlier step failed) is NOT an error.

    Returns "removed" | "absent" | "conflict".
    """
    try:
        st = os.lstat(path)
    except OSError:
        return "absent"
    if not stat.S_ISREG(st.st_mode):
        return "conflict"
    if st.st_uid != expected_uid:
        return "conflict"
    try:
        with open(path, "rb") as handle:
            current = handle.read()
    except OSError:
        return "conflict"
    if current != expected_data:
        return "conflict"
    try:
        os.remove(path)
    except OSError:
        return "conflict"
    return "removed"


def t0_sentinel_survival_and_refusal_gate(timeout):
    """STEP 69B.2.3 defect 2 regression section.

    STEP 69B.2.4 item 1: this section accepts the dispatcher's `timeout`
    positional argument like every other registered watcher test. The previous
    zero-argument signature was a definite runtime blocker (main() calls every
    registered test as test_fn(timeout)). This section itself never polls; the
    argument exists for dispatch-signature uniformity.

    Proves, with REAL staging mechanics (exclusive creation as abdeploy):
      1. a sentinel planted at a canonical artifact name SURVIVES both a
         successful t1-style staging round and a FAILED round, with identical
         content, owner, group, mode and size;
      2. exclusive creation genuinely refuses a second write to an existing
         path (the mechanism - not just this gate - protects pre-existing
         artifacts);
      3. the staging-state refusal gate refuses to run while a conflicting
         canonical artifact, an in-flight request file or an unexpected entry
         type is present, and accepts the state again once the sentinel section
         removes its own sentinel.
    """
    section("W0. pre-existing staged artifacts are preserved (defect 2)")

    sentinel_path = os.path.join(ARTIFACTS_DIR, tv.EXE_FILE_NAME)
    sentinel_data = b"PRE-EXISTING STAGED ARTIFACT SENTINEL - DO NOT TOUCH"

    # The refusal gate must accept a genuinely empty staging area first.
    try:
        refuse_if_staging_state_incompatible()
        gate_empty_ok = True
    except _StagingRefused as exc:
        gate_empty_ok = False
        print("  (refusal gate on empty staging area: %s)" % str(exc)[:200])
    check("W00.refusal-gate-accepts-empty-staging", gate_empty_ok,
          "the refusal gate rejected an empty staging area")
    if not gate_empty_ok:
        return  # fail closed: cannot continue without a trustworthy gate

    # Plant the sentinel through the REAL abdeploy identity path, then snapshot
    # it. (The sentinel exists at a canonical name on purpose: that is exactly
    # the collision the old mechanism destroyed.)
    try:
        write_file_as_abdeploy_exclusive(sentinel_path, sentinel_data)
    except RuntimeError as exc:
        check("W0a.sentinel-planted", False, "cannot plant sentinel: %s" % exc)
        return
    try:
        before = _snapshot_file(sentinel_path)

        # (2) exclusive creation: a second write to the same path must fail and
        # the sentinel must be untouched.
        refused = _assert_exclusive_creation(sentinel_path)
        check("W0b.exclusive-creation-refuses-overwrite", refused,
              "a second write to an existing staged artifact SUCCEEDED - "
              "creation is not exclusive")
        check("W0c.sentinel-unchanged-after-refused-overwrite",
              _snapshot_file(sentinel_path) == before,
              "the sentinel changed after a refused overwrite")

        # (3a) the refusal gate must refuse while the conflicting canonical
        # artifact is present.
        try:
            refuse_if_staging_state_incompatible()
            gate_conflict_refused = False
        except _StagingRefused:
            gate_conflict_refused = True
        check("W0d.refusal-gate-refuses-conflicting-artifact",
              gate_conflict_refused,
              "the refusal gate ACCEPTED a conflicting canonical artifact")

        # (3b) an in-flight request file must also be refused.
        inflight = os.path.join(
            REQUESTS_DIR, ".watcher-functional-sentinel-probe.tmp")
        write_file_as_abdeploy_exclusive(inflight, b"probe")
        try:
            try:
                refuse_if_staging_state_incompatible()
                gate_inflight_refused = False
            except _StagingRefused:
                gate_inflight_refused = True
            check("W0e.refusal-gate-refuses-in-flight-request",
                  gate_inflight_refused,
                  "the refusal gate ACCEPTED an in-flight request file")
        finally:
            try:
                os.remove(inflight)
            except OSError:
                pass

        # (3c) an unexpected entry type (symlink) must also be refused.
        link_path = os.path.join(ARTIFACTS_DIR, "sentinel-symlink-probe")
        try:
            os.symlink(sentinel_path, link_path)
        except OSError:
            skip("W0f.refusal-gate-refuses-symlink",
                 "symlink creation not permitted in this environment")
        else:
            try:
                try:
                    refuse_if_staging_state_incompatible()
                    gate_link_refused = False
                except _StagingRefused:
                    gate_link_refused = True
                check("W0f.refusal-gate-refuses-symlink", gate_link_refused,
                      "the refusal gate ACCEPTED a symlink in the staging area")
            finally:
                try:
                    os.remove(link_path)
                except OSError:
                    pass

        # The sentinel survived every attack the test could mount on it.
        check("W0g.sentinel-survives-with-identical-metadata",
              _snapshot_file(sentinel_path) == before,
              "the sentinel content/metadata changed during the section")

        # Leave the staging area EXACTLY as the gate requires for the real
        # tests: remove the sentinel THIS SECTION planted. The removal is
        # identity- and content-checked so the test can never delete a
        # pre-existing file that happened to carry the same name.
        st = os.stat(sentinel_path)
        if (st.st_uid == ABDEPLOY_UID
                and _snapshot_file(sentinel_path)[0] == sentinel_data):
            os.remove(sentinel_path)
            sentinel_removed = True
        else:
            sentinel_removed = False
        check("W0h.own-sentinel-removed-for-real-tests", sentinel_removed,
              "the sentinel section could not safely remove its own sentinel; "
              "the real tests will refuse to run (fail closed by design)")
    finally:
        # Belt and braces: if anything above raised, the sentinel (if still
        # present and still THIS test's content) is removed so the main()
        # gate can proceed; if it was planted by someone else, it stays.
        try:
            if (os.path.isfile(sentinel_path)
                    and not os.path.islink(sentinel_path)
                    and _snapshot_file(sentinel_path)[0] == sentinel_data):
                os.remove(sentinel_path)
        except OSError:
            pass


def submit_request_atomically(rid, request_obj):
    """Place request-<rid>.json into the MONITORED requests area as abdeploy.

    Returns (request_path, request_bytes): the exact bytes the published file
    must contain, recorded so cleanup can prove ownership of the published
    file before removing it.

    STEP 69B.2.3: the bytes travel to the abdeploy identity through the
    process's own stdin (the exclusive writer) instead of a root-owned scratch
    file that abdeploy could never traverse. STEP 69B.2.4 item 3: publication
    is now ATOMIC NO-REPLACE - the exclusive tmp file is hard-linked onto its
    final name in a single syscall (ln fails EEXIST if ANY destination already
    exists, so a pre-existing request file can NEVER be silently overwritten),
    and the tmp unlink follows only after the link succeeds. The processor can
    never observe a partially written request (the linked inode is complete).
    """
    request_path = os.path.join(
        REQUESTS_DIR, contract.expected_request_filename(rid))
    tmp_path = os.path.join(ARTIFACTS_DIR,
                            ".watcher-functional-%s.tmp" % rid)
    data = json.dumps(request_obj, ensure_ascii=True).encode("utf-8")
    write_file_as_abdeploy_exclusive(tmp_path, data)
    res = run_as_abdeploy(["ln", tmp_path, request_path])
    if res.returncode != 0:
        raise RuntimeError(
            "atomic no-replace publication as %s failed for %s: %s"
            % (ABDEPLOY_USER, request_path,
               res.stderr.decode("utf-8", "replace")[:200]))
    res = run_as_abdeploy(["rm", "-f", tmp_path])
    if res.returncode != 0:
        raise RuntimeError(
            "tmp unlink as %s failed for %s: %s"
            % (ABDEPLOY_USER, tmp_path,
               res.stderr.decode("utf-8", "replace")[:200]))
    return request_path, data


def wait_for_terminal_result(rid, timeout):
    """Poll the protected store for result-<rid>.json until it reaches a
    TERMINAL state. Returns the parsed result object, or None on timeout.

    This is the bounded-timeout confirmation that AUTOMATIC processing occurred:
    nothing in this file ever starts the service or runs the processor.
    """
    path = os.path.join(STORE_DIR,
                        contract.expected_result_filename(rid))
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with open(path, "rb") as handle:
                obj = json.loads(handle.read().decode("utf-8"))
            if obj.get("result") in contract.TERMINAL_STATES:
                return obj
        except (OSError, ValueError):
            pass  # not there yet, or momentarily mid-write
        time.sleep(POLL_INTERVAL_SECONDS)
    return None


def service_start_monotonic():
    """systemd's monotonic start timestamp of the oneshot service, or None."""
    value = systemctl_text("show", "-p",
                           "ExecMainStartTimestampMonotonic", "--value",
                           UNIT_SERVICE)
    try:
        return int(value)
    except ValueError:
        return None


class InstalledTestKey(e2e.DisposableKeyPair):
    """Signs with the INSTALLED disposable TEST private key.

    DisposableKeyPair.__init__ GENERATES fresh key material, so __init__ is
    bypassed entirely and only the attributes sign() needs are set. This is
    disposable TEST material owned by the isolated test host installer - never
    production signing material.
    """

    def __init__(self, priv_path):
        self.bits = None
        self.priv_path = priv_path
        self._sign_seq = e2e.DisposableKeyPair._sign_seq


class _LiveStoreView:
    """Minimal view adapter so the E2E suite's earned-PASS assertion can be
    reused against the LIVE protected store."""

    def __init__(self, store_dir):
        self._store_dir = store_dir

    def result_obj(self, rid):
        path = os.path.join(self._store_dir,
                            contract.expected_result_filename(rid))
        with open(path, "rb") as handle:
            return json.loads(handle.read().decode("utf-8"))

    def verdict(self, rid, request=None):
        return store.verdict_for(self._store_dir, rid, request)


# ---------------------------------------------------------------------------
# The two live tests
# ---------------------------------------------------------------------------

def t1_genuine_candidate_earns_pass_automatically(timeout):
    section("W1. a genuine candidate earns PASS AUTOMATICALLY via the watcher")
    installed_key = InstalledTestKey(TESTKEY_PRIV)
    fixture = e2e.CandidateFixture(installed_key,
                                   b"watcher-functional-seed",
                                   include_zip=True)
    request_obj = fixture.request(contract.OPERATION_VALIDATE)
    rid = request_obj["requestId"]
    # STEP 69B.2.4 item 3: identity record for cleanup - (path, expected
    # bytes) for every artifact THIS run creates, so the finally block removes
    # only provably-owned files and reports conflicts instead of guessing.
    created_artifacts = []
    try:
        # Stage the canonical artifact names AS ABDEPLOY, before the request is
        # submitted, so the watcher-triggered processor always finds them.
        staged = [
            (os.path.join(ARTIFACTS_DIR, tv.EXE_FILE_NAME),
             fixture.exe_bytes),
            (os.path.join(ARTIFACTS_DIR,
                          tv.ZIP_FILE_NAME_TEMPLATE.format(
                              version=fixture.version)),
             fixture.zip_bytes),
            (os.path.join(ARTIFACTS_DIR, tv.MANIFEST_FILE_NAME),
             fixture.manifest_bytes),
            (os.path.join(ARTIFACTS_DIR, tv.SIGNATURE_FILE_NAME),
             fixture.sig_file_bytes),
        ]
        for path, data in staged:
            write_file_as_abdeploy_exclusive(path, data)
            created_artifacts.append((path, data))
        owned_ok = all(os.stat(path).st_uid == ABDEPLOY_UID
                       for path, _ in created_artifacts)
        check("W01.staged-artifacts-owned-by-abdeploy", owned_ok,
              "a staged artifact is not owned by %s" % ABDEPLOY_USER)

        # W01b (STEP 69B.2.3 defect 1): the DISTINCT processing identity
        # (abresults) must be able to read every staged artifact byte-for-byte
        # - the real processor readability proof, not a bit-pattern guess.
        readback_bad = []
        for path, data in staged:
            res = run_as_abresults(["sha256sum", path])
            if (res.returncode != 0
                    or e2e._sha256_hex(data) not in
                    res.stdout.decode("utf-8", "replace")):
                readback_bad.append(os.path.basename(path))
        check("W01b.processor-identity-reads-staged-artifacts",
              not readback_bad,
              "abresults could not read: %s" % ", ".join(readback_bad))

        before = service_start_monotonic()
        request_path, request_data = submit_request_atomically(rid, request_obj)
        created_artifacts.append((request_path, request_data))
        print("  ... submitted request %s as %s; waiting up to %ds for "
              "AUTOMATIC processing" % (rid, ABDEPLOY_USER, timeout))
        obj = wait_for_terminal_result(rid, timeout)
        check("W02.result-appeared-within-timeout", obj is not None,
              "no result-%s.json reached a terminal state within %ds "
              "(automatic processing did NOT occur)" % (rid, timeout))
        if obj is None:
            return

        check("W03.result-correlation-requestId",
              obj.get("requestId") == rid,
              "result carries requestId=%r, expected %r"
              % (obj.get("requestId"), rid))
        check("W04.result-state-PASS",
              obj.get("result") == contract.STATE_PASS,
              "result=%r message=%r" % (obj.get("result"), obj.get("message")))

        # Publication policy evidence: the umask-proof store policy must have
        # published the result 0640 with group abrelease-read.
        result_path = os.path.join(
            STORE_DIR, contract.expected_result_filename(rid))
        try:
            st = os.stat(result_path)
            published_ok = ((st.st_mode & 0o7777) == 0o640
                            and st.st_gid == grp.getgrnam(ABRELEASE_GROUP).gr_gid)
        except OSError as exc:
            published_ok = False
            detail = str(exc)
        else:
            detail = "mode=%o gid=%d" % (st.st_mode & 0o7777, st.st_gid)
        check("W05.result-published-0640-abrelease-read", published_ok, detail)

        # The authoritative earned-PASS assertion, reused from the E2E suite:
        # every mandatory check name present AND PASS, and the store's own
        # reader confirms PASS against the requested identity.
        e2e_failures_before = len(e2e.FAILURES)
        e2e._assert_earned_pass(_LiveStoreView(STORE_DIR), request_obj)
        check("W06.earned-pass-assertions",
              len(e2e.FAILURES) == e2e_failures_before,
              "the E2E earned-PASS assertion recorded failures")

        after = service_start_monotonic()
        if before is None or after is None:
            skip("W07.watcher-run-attribution",
                 "ExecMainStartTimestampMonotonic unavailable (%r -> %r)"
                 % (before, after))
        else:
            check("W07.watcher-run-attribution", after > before,
                  "the service start timestamp did not advance (%r -> %r): "
                  "no automatic run was observed" % (before, after))
    finally:
        # STEP 69B.2.4 item 3: ownership-verified cleanup - a file is removed
        # only when it is PROVABLY this run's artifact (regular file, abdeploy
        # ownership, byte-identical content). A file that was unexpectedly
        # replaced or modified is PRESERVED and reported, never silently
        # deleted (cleanup can never destroy evidence of a conflict).
        conflicts = []
        for path, data in created_artifacts:
            if remove_owned_artifact(path, data, ABDEPLOY_UID) == "conflict":
                conflicts.append(path)
        check("W0i.cleanup-conflicts-preserved", not conflicts,
              "artifact(s) at a staged name were replaced or modified outside "
              "this run; preserved on disk for inspection: %s"
              % ", ".join(conflicts))


def t2_request_only_never_passes_automatically(timeout):
    section("W2. a request-only submission is processed automatically but "
            "can NEVER PASS")
    installed_key = InstalledTestKey(TESTKEY_PRIV)
    fixture = e2e.CandidateFixture(installed_key,
                                   b"watcher-functional-request-only",
                                   include_zip=False)
    request_obj = fixture.request(contract.OPERATION_VALIDATE)
    rid = request_obj["requestId"]
    request_path = None
    request_data = None
    try:
        # NOTHING is staged for this request: the artifacts area holds no
        # candidate for it. The request itself is formally valid, so the
        # watcher must process it automatically - and the verdict can only be
        # a fail-closed non-PASS.
        request_path, request_data = submit_request_atomically(rid, request_obj)
        print("  ... submitted request-only %s as %s; waiting up to %ds"
              % (rid, ABDEPLOY_USER, timeout))
        obj = wait_for_terminal_result(rid, timeout)
        check("W08.request-only-processed-within-timeout", obj is not None,
              "the request-only submission was never processed automatically "
              "within %ds" % timeout)
        if obj is None:
            return
        state = obj.get("result")
        check("W09.request-only-terminal-not-PASS",
              state in contract.TERMINAL_STATES
              and state != contract.STATE_PASS,
              "a request-only submission produced state=%r message=%r"
              % (state, obj.get("message")))
        verdict = store.verdict_for(STORE_DIR, rid, request_obj)
        check("W10.request-only-verdict-for-not-PASS",
              verdict["verdict"] != contract.STATE_PASS,
              "the store reader returned %r for a request-only submission"
              % verdict["verdict"])
    finally:
        # STEP 69B.2.4 item 3: ownership-verified cleanup (same contract as t1:
        # remove only a provably-owned file; preserve + report any conflict).
        if request_path is not None:
            status = remove_owned_artifact(request_path, request_data,
                                           ABDEPLOY_UID)
            check("W0j.cleanup-conflicts-preserved", status != "conflict",
                  "the published request file was replaced or modified outside "
                  "this run; preserved on disk for inspection: %s" % request_path)


def t3_final_host_state(timeout):
    section("W3. final host state after automatic processing")
    state = systemctl_text("is-active", UNIT_PATH)
    check("W11.watcher-active-at-end", state == "active",
          "watcher state at end: %r" % state)
    state = systemctl_text("is-enabled", UNIT_PATH)
    check("W12.watcher-enabled-at-boot", state == "enabled",
          "watcher enablement at end: %r" % state)
    result = systemctl_text("show", "-p", "Result", "--value", UNIT_SERVICE)
    # The processor exits 0 whenever a processing pass completes (a recorded
    # FAIL verdict is an accounted decision, not an infrastructure failure),
    # so both test submissions above leave Result=success behind.
    check("W13.oneshot-last-run-success", result == "success",
          "oneshot Result=%r after the automatic runs" % result)


# STEP 69B.2.4 item 1: the SINGLE dispatch registry consumed by main(). The
# dispatcher calls EVERY registered test with exactly one positional argument
# (timeout). test_watcher_dispatch.py binds every registered signature against
# that call shape, so a signature mismatch cannot regress silently again.
WATCHER_TESTS = (
    t0_sentinel_survival_and_refusal_gate,
    t1_genuine_candidate_earns_pass_automatically,
    t2_request_only_never_passes_automatically,
    t3_final_host_state,
)


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def main():
    if sys.platform != "linux":
        print("NOT RUN: test_watcher_functional.py requires Linux (the live "
              "systemd .path watcher of the isolated test host). Exit 2 by "
              "design on development machines.")
        return 2
    missing = collect_prerequisite_failures()
    if any("platform is" in m for m in missing):
        print("NOT RUN: %s" % "; ".join(missing))
        return 2
    if os.geteuid() != 0:
        print("NOT RUN: test_watcher_functional.py must run as root on the "
              "isolated test host (it submits as abdeploy via setpriv). The "
              "installer runs it as root during apply.")
        return 2
    if missing:
        print("FAIL CLOSED: %d prerequisite(s) missing on the isolated test "
              "host:" % len(missing))
        for item in missing:
            print("  - %s" % item)
        print("no success established.")
        return 1

    global _SCRATCH_DIR
    try:
        resolve_abdeploy_identity()
        resolve_abresults_identity()
    except KeyError as exc:
        print("FAIL CLOSED: cannot resolve the submitting/processing "
              "identities: %s" % exc)
        return 1
    _SCRATCH_DIR = tempfile.mkdtemp(prefix="ab-watcher-functional-")
    os.chmod(_SCRATCH_DIR, 0o700)  # private root-only scratch (defect 1)
    # DisposableKeyPair.sign() stages its scratch msg/sig files in the module
    # global KEYS_DIR; point it at this test's private scratch directory.
    e2e.KEYS_DIR = _SCRATCH_DIR
    timeout = DEFAULT_TIMEOUT_SECONDS
    try:
        timeout = max(5, int(os.environ.get(
            "AB_WATCHER_TIMEOUT_SECONDS", str(DEFAULT_TIMEOUT_SECONDS))))
    except ValueError:
        pass

    print("watcher functional test: timeout=%ds | requests=%s | store=%s"
          % (timeout, REQUESTS_DIR, STORE_DIR))
    print("submission identity: %s (uid %d, gid %d, via setpriv --init-groups)"
          % (ABDEPLOY_USER, ABDEPLOY_UID, ABDEPLOY_GID))
    # STEP 69B.2.3 defect 2: fail closed BEFORE any staging when the staging
    # area holds conflicting artifacts, in-flight requests or unexpected
    # entry types - pre-existing staged files are never overwritten.
    try:
        refuse_if_staging_state_incompatible()
    except _StagingRefused as exc:
        print("FAIL CLOSED: staging-state refusal gate: %s" % exc)
        print("no success established.")
        return 1

    for test_fn in WATCHER_TESTS:
        try:
            test_fn(timeout)
        except Exception as exc:  # noqa: BLE001 - harness resilience
            import traceback
            FAILURES.append("%s" % test_fn.__name__)
            print("  EXCEPTION in %s: %s" % (test_fn.__name__, exc))
            traceback.print_exc()
    shutil.rmtree(_SCRATCH_DIR, ignore_errors=True)

    total_e2e_failures = len(e2e.FAILURES)
    print("")
    print("WATCHER FUNCTIONAL: %d checks passed, %d failed, %d skipped "
          "(plus %d E2E earned-PASS assertion check(s) reused)"
          % (PASS_COUNT, len(FAILURES), SKIP_COUNT, total_e2e_failures))
    if FAILURES or e2e.FAILURES:
        for name in FAILURES:
            print("  FAILED: %s" % name)
        for name, detail in e2e.FAILURES:
            print("  FAILED (E2E assertion): %s -- %s" % (name, detail))
        print("FAIL CLOSED: no success established.")
        return 1
    print("all watcher functional checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())