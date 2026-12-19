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
     active and enabled at boot when the test ends.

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
block. Authoritative result files written by the processor into the protected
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
            missing.append("%s group missing" % ABLRELEASE_GROUP)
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
SETPRIV = shutil.which("setpriv") or "setpriv"
_SCRATCH_DIR = None
_SRC_SEQ = itertools.count(1)


def resolve_abdeploy_identity():
    global ABDEPLOY_UID, ABDEPLOY_GID
    pw = pwd.getpwnam(ABDEPLOY_USER)
    ABDEPLOY_UID = pw.pw_uid
    ABDEPLOY_GID = pw.pw_gid


def run_as_abdeploy(args, timeout=120):
    """Run a command AS abdeploy (uid/gid + full supplementary group set via
    initgroups). This is the identity path a real SFTP upload would take."""
    cmd = [SETPRIV, "--reuid", str(ABDEPLOY_UID),
           "--regid", str(ABDEPLOY_GID), "--init-groups", "--"] + list(args)
    return subprocess.run(cmd, capture_output=True, timeout=timeout)


def write_file_as_abdeploy(path, data):
    """Create `path` owned by abdeploy with exactly these bytes.

    Root stages the bytes in a private scratch file; abdeploy copies them into
    place. The mode is normalised to 0644 so the restricted processor identity
    can read it regardless of the submitting account's umask.
    """
    scratch = os.path.join(_SCRATCH_DIR, "src-%d.bin" % (next(_SRC_SEQ)))
    with open(scratch, "wb") as handle:
        handle.write(data)
    os.chmod(scratch, 0o644)
    res = run_as_abdeploy(["cp", scratch, path])
    if res.returncode != 0:
        raise RuntimeError(
            "cp as %s failed for %s: %s"
            % (ABDEPLOY_USER, path,
               res.stderr.decode("utf-8", "replace")[:200]))
    os.chmod(path, 0o644)
    try:
        os.remove(scratch)
    except OSError:
        pass  # a leftover scratch file is harmless


def submit_request_atomically(rid, request_obj):
    """Place request-<rid>.json into the MONITORED requests area as abdeploy.

    The bytes are first copied to a dot-named temp file inside the artifacts
    area - which the watcher does NOT watch - then renamed into the requests
    area with a single atomic rename, so the processor can never observe a
    partially written request file.
    """
    request_path = os.path.join(
        REQUESTS_DIR, contract.expected_request_filename(rid))
    tmp_path = os.path.join(ARTIFACTS_DIR,
                            ".watcher-functional-%s.tmp" % rid)
    write_file_as_abdeploy(tmp_path,
                           json.dumps(request_obj, ensure_ascii=True).encode("utf-8"))
    res = run_as_abdeploy(["mv", tmp_path, request_path])
    if res.returncode != 0:
        raise RuntimeError(
            "atomic mv as %s failed: %s"
            % (ABDEPLOY_USER, res.stderr.decode("utf-8", "replace")[:200]))
    return request_path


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
    created_paths = []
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
            write_file_as_abdeploy(path, data)
            created_paths.append(path)
        owned_ok = all(os.stat(path).st_uid == ABDEPLOY_UID
                       for path in created_paths)
        check("W01.staged-artifacts-owned-by-abdeploy", owned_ok,
              "a staged artifact is not owned by %s" % ABDEPLOY_USER)

        before = service_start_monotonic()
        request_path = submit_request_atomically(rid, request_obj)
        created_paths.append(request_path)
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
        for path in created_paths:
            try:
                os.remove(path)
            except OSError:
                pass  # cleanup is best-effort; leftover files are harmless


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
    try:
        # NOTHING is staged for this request: the artifacts area holds no
        # candidate for it. The request itself is formally valid, so the
        # watcher must process it automatically - and the verdict can only be
        # a fail-closed non-PASS.
        request_path = submit_request_atomically(rid, request_obj)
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
        if request_path is not None:
            try:
                os.remove(request_path)
            except OSError:
                pass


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
    except KeyError as exc:
        print("FAIL CLOSED: cannot resolve the abdeploy identity: %s" % exc)
        return 1
    _SCRATCH_DIR = tempfile.mkdtemp(prefix="ab-watcher-functional-")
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
    for test_fn in (t1_genuine_candidate_earns_pass_automatically,
                    t2_request_only_never_passes_automatically,
                    t3_final_host_state):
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