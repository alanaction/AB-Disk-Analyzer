#!/usr/bin/env python3
"""test_watcher_cleanup.py - STEP 69B.2.4 item 3 offline behavioral coverage.

Proves the watcher functional test's CLEANUP OWNERSHIP and REQUEST PUBLICATION
contracts without requiring Linux, root, systemd or any installation:

  C1  an EXISTING destination request is never overwritten: publication uses
      atomic no-replace semantics (the real os.link EEXIST kernel contract),
      so submitting over a pre-existing request file is REFUSED and the
      pre-existing file survives byte-for-byte; the in-flight tmp file is
      left in place (fail closed - the staging refusal gate then blocks the
      next run);
  C2  an UNEXPECTEDLY MODIFIED artifact is preserved: cleanup removes a file
      only when it is provably this run's own (regular file, expected owner,
      byte-identical content); a modified file is reported as a conflict and
      kept on disk;
  C3  an UNEXPECTEDLY REPLACED artifact is preserved: same contract as C2 for
      a file deleted and re-created with different content;
  C4  successful NORMAL cleanup: a provably-owned file is removed; expected
      absence is not an error; a wrong-owner file and a non-regular file are
      conflicts (preserved);
  C5  full offline publication round trip: submit -> exact bytes on disk ->
      tmp unlinked -> ownership-verified cleanup removes the request -> the
      same rid can be published again.

IDENTITY SUBSTITUTION (documented, fail-closed by design): this suite runs on
a development machine where the abdeploy/setpriv identity boundary does not
exist. The identity-dependent calls of test_watcher_functional (the exclusive
staged writer and the as-abdeploy runner) are substituted with local
equivalents that preserve the EXACT semantics under test - O_EXCL exclusive
creation and the EEXIST no-replace hard-link contract - while every file
operation is a real OS call. The authoritative identity-boundary proof remains
the live watcher functional suite on the isolated test host.

Exit codes: 0 = all checks passed; 1 = any check failed (fail closed).
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import test_watcher_functional as wf  # noqa: E402
import ab_server_contract as contract  # noqa: E402

# A contract-valid requestId: 32 lowercase hex characters.
RID = "0123456789abcdef0123456789abcdef"

PASS_COUNT = 0
FAILURES = []


def check(name, condition, detail=""):
    global PASS_COUNT
    if condition:
        PASS_COUNT += 1
    else:
        FAILURES.append(name)
        print("  FAIL: %s -- %s" % (name, str(detail)[:300]))


def section(title):
    print("")
    print("== %s ==" % title)


# ---------------------------------------------------------------------------
# Identity substitutions (documented above; semantics preserved exactly)
# ---------------------------------------------------------------------------

def _local_exclusive_writer(path, data):
    """O_EXCL exclusive creation: fails if the target already exists - the
    same contract the restricted writer's noclobber provides on the host."""
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.write(fd, data)
    finally:
        os.close(fd)


def _local_run_as_abdeploy(args, timeout=120):
    """Local stand-in for the as-abdeploy runner. `ln` is served by the real
    os.link syscall (EEXIST refusal when the destination exists - the exact
    no-replace contract the publication relies on); `rm -f` removes with
    absent-is-success semantics. Any other command falls through to a real
    subprocess execution."""
    args = [str(a) for a in args]
    try:
        if args and args[0] == "ln":
            os.link(args[1], args[2])
            return subprocess.CompletedProcess(args, 0, b"", b"")
        if args and args[0] == "rm":
            try:
                os.remove(args[-1])
            except FileNotFoundError:
                pass  # rm -f: absent is success
            return subprocess.CompletedProcess(args, 0, b"", b"")
        res = subprocess.run(args, capture_output=True)
        return subprocess.CompletedProcess(args, res.returncode,
                                           res.stdout or b"", res.stderr or b"")
    except OSError as exc:
        return subprocess.CompletedProcess(args, 1, b"",
                                           str(exc).encode("utf-8"))


def _fresh_scratch():
    """Point the watcher module's location constants at a private scratch tree
    and install the identity substitutions. Returns the scratch root."""
    scratch = tempfile.mkdtemp(prefix="ab-watcher-cleanup-")
    artifacts = os.path.join(scratch, "staging", "disk-analyzer")
    requests = os.path.join(artifacts, "requests")
    os.makedirs(requests)
    wf.REQUESTS_DIR = requests
    wf.ARTIFACTS_DIR = artifacts
    wf.write_file_as_abdeploy_exclusive = _local_exclusive_writer
    wf.run_as_abdeploy = _local_run_as_abdeploy
    return scratch


def _read(path):
    with open(path, "rb") as handle:
        return handle.read()


# ---------------------------------------------------------------------------
# C1 - an existing destination request is NEVER overwritten
# ---------------------------------------------------------------------------

def c1_existing_destination_request():
    section("C1. an existing destination request is never overwritten")
    scratch = _fresh_scratch()
    try:
        final_path = os.path.join(
            wf.REQUESTS_DIR, contract.expected_request_filename(RID))
        planted = b"PRE-EXISTING REQUEST FILE - MUST SURVIVE PUBLICATION"
        with open(final_path, "wb") as handle:
            handle.write(planted)

        raised = False
        try:
            wf.submit_request_atomically(RID, {"requestId": RID})
        except RuntimeError:
            raised = True
        check("C1a.publication-refused-on-existing-destination", raised,
              "submit_request_atomically SUCCEEDED over a pre-existing request "
              "file - publication is not no-replace")
        check("C1b.pre-existing-request-preserved-byte-for-byte",
              os.path.isfile(final_path) and _read(final_path) == planted,
              "the pre-existing request file was overwritten or removed")
        # Fail closed: the refused publication leaves its in-flight tmp file,
        # which the staging-state refusal gate then refuses to run past.
        tmp_path = os.path.join(
            wf.ARTIFACTS_DIR, ".watcher-functional-%s.tmp" % RID)
        check("C1c.in-flight-tmp-left-in-place-fail-closed",
              os.path.isfile(tmp_path),
              "the refused publication removed its tmp file silently; the "
              "fail-closed refusal gate would not see the conflict")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


# ---------------------------------------------------------------------------
# C2 - an unexpectedly MODIFIED artifact is preserved
# ---------------------------------------------------------------------------

def c2_unexpected_modification():
    section("C2. an unexpectedly modified artifact is preserved")
    scratch = _fresh_scratch()
    try:
        artifact = os.path.join(wf.ARTIFACTS_DIR, "modified-artifact.bin")
        expected = b"THIS-EXACT-BELONGS-TO-THIS-INVOCATION"
        wf.write_file_as_abdeploy_exclusive(artifact, expected)
        owner_uid = os.stat(artifact).st_uid

        # An outside writer modifies the file in place.
        with open(artifact, "wb") as handle:
            handle.write(b"TAMPERED-CONTENT")

        status = wf.remove_owned_artifact(artifact, expected, owner_uid)
        check("C2a.modified-artifact-reported-as-conflict",
              status == "conflict",
              "remove_owned_artifact returned %r for a modified file" % status)
        check("C2b.modified-artifact-preserved",
              os.path.isfile(artifact) and _read(artifact) == b"TAMPERED-CONTENT",
              "cleanup destroyed the unexpectedly-modified artifact (it must be "
              "preserved for inspection)")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


# ---------------------------------------------------------------------------
# C3 - an unexpectedly REPLACED artifact is preserved
# ---------------------------------------------------------------------------

def c3_unexpected_replacement():
    section("C3. an unexpectedly replaced artifact is preserved")
    scratch = _fresh_scratch()
    try:
        artifact = os.path.join(wf.ARTIFACTS_DIR, "staged-artifact.bin")
        expected = b"ORIGINAL-BYTES-OF-THIS-INVOCATION"
        wf.write_file_as_abdeploy_exclusive(artifact, expected)
        owner_uid = os.stat(artifact).st_uid

        # An outside writer replaces the file (delete + re-create: new inode,
        # new content - exactly what an unexpected replacement looks like).
        os.remove(artifact)
        with open(artifact, "wb") as handle:
            handle.write(b"REPLACED-BY-SOMEONE-ELSE")

        status = wf.remove_owned_artifact(artifact, expected, owner_uid)
        check("C3a.replaced-artifact-reported-as-conflict",
              status == "conflict",
              "remove_owned_artifact returned %r for a replaced file" % status)
        check("C3b.replaced-artifact-preserved",
              os.path.isfile(artifact) and _read(artifact) == b"REPLACED-BY-SOMEONE-ELSE",
              "cleanup destroyed the unexpectedly-replaced artifact")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


# ---------------------------------------------------------------------------
# C4 - successful normal cleanup (+ absence / ownership / type branches)
# ---------------------------------------------------------------------------

def c4_normal_cleanup():
    section("C4. successful normal cleanup and the absence/ownership branches")
    scratch = _fresh_scratch()
    try:
        artifact = os.path.join(wf.ARTIFACTS_DIR, "normal-artifact.bin")
        expected = b"NORMAL-ARTIFACT-BYTES"
        wf.write_file_as_abdeploy_exclusive(artifact, expected)
        owner_uid = os.stat(artifact).st_uid

        status = wf.remove_owned_artifact(artifact, expected, owner_uid)
        check("C4a.owned-artifact-removed", status == "removed",
              "remove_owned_artifact returned %r for a provably-owned file"
              % status)
        check("C4b.owned-artifact-gone", not os.path.exists(artifact),
              "the provably-owned artifact still exists after cleanup")

        status = wf.remove_owned_artifact(artifact, expected, owner_uid)
        check("C4c.expected-absence-is-not-an-error", status == "absent",
              "remove_owned_artifact returned %r for an absent path" % status)

        # Wrong owner: preserved (cleanup can never remove a file whose
        # ownership changed under it).
        other = os.path.join(wf.ARTIFACTS_DIR, "wrong-owner.bin")
        wf.write_file_as_abdeploy_exclusive(other, expected)
        status = wf.remove_owned_artifact(other, expected, owner_uid + 1)
        check("C4d.wrong-owner-reported-as-conflict", status == "conflict",
              "remove_owned_artifact returned %r for a wrong-owner file"
              % status)
        check("C4e.wrong-owner-file-preserved", os.path.isfile(other),
              "the wrong-owner file was removed")

        # Non-regular file at a canonical name: preserved.
        dir_at_name = os.path.join(wf.ARTIFACTS_DIR, "dir-at-canonical-name")
        os.makedirs(dir_at_name)
        status = wf.remove_owned_artifact(dir_at_name, expected, owner_uid)
        check("C4f.non-regular-file-reported-as-conflict", status == "conflict",
              "remove_owned_artifact returned %r for a directory" % status)
        check("C4g.non-regular-file-preserved", os.path.isdir(dir_at_name),
              "the directory was destroyed")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


# ---------------------------------------------------------------------------
# C5 - full offline publication round trip
# ---------------------------------------------------------------------------

def c5_publication_round_trip():
    section("C5. full publication round trip (submit -> verify -> cleanup -> "
            "re-publish)")
    scratch = _fresh_scratch()
    try:
        request_obj = {"requestId": RID, "operation": contract.OPERATION_VALIDATE}
        request_path, request_data = wf.submit_request_atomically(
            RID, request_obj)

        expected_bytes = json.dumps(request_obj, ensure_ascii=True).encode("utf-8")
        check("C5a.returned-bytes-match-the-file",
              request_data == expected_bytes and _read(request_path) == expected_bytes,
              "the published request file does not carry the recorded bytes")
        tmp_path = os.path.join(
            wf.ARTIFACTS_DIR, ".watcher-functional-%s.tmp" % RID)
        check("C5b.tmp-unlinked-after-publication", not os.path.exists(tmp_path),
              "the in-flight tmp file survived publication")
        check("C5c.published-filename-contract",
              os.path.basename(request_path) == contract.expected_request_filename(RID),
              "the published file name violates the contract")

        status = wf.remove_owned_artifact(request_path, request_data,
                                           os.stat(request_path).st_uid)
        check("C5d.ownership-verified-cleanup-removes-the-request",
              status == "removed" and not os.path.exists(request_path),
              "cleanup did not remove the provably-owned request (status=%r)"
              % status)

        # After a successful cleanup the same rid can be published again.
        again_path, again_data = wf.submit_request_atomically(RID, request_obj)
        check("C5e.re-publication-after-cleanup",
              again_path == request_path and _read(again_path) == again_data,
              "re-publishing the same rid after cleanup failed")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def main():
    print("watcher cleanup regression: platform=%s python=%s"
          % (sys.platform, sys.version.split()[0]))
    c1_existing_destination_request()
    c2_unexpected_modification()
    c3_unexpected_replacement()
    c4_normal_cleanup()
    c5_publication_round_trip()
    print("")
    print("WATCHER CLEANUP: %d checks passed, %d failed"
          % (PASS_COUNT, len(FAILURES)))
    if FAILURES:
        for name in FAILURES:
            print("  FAILED: %s" % name)
        print("FAIL CLOSED: no success established.")
        return 1
    print("all watcher cleanup checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())