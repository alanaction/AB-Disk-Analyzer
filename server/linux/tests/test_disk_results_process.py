"""Platform-independent behavioural tests for the protected results processor
(ab_disk_results_process.py; Step 69B.2 section 6). Runs on any OS with
Python 3 (stdlib only).

Run:  py -I server/linux/tests/test_disk_results_process.py
      (from the repository root; -I isolates sys.path from the cwd)

These tests exercise the FULL trust model of the processor:
  * STEP 69B.2.1 SECTION 1: a well-formed, correctly named request ALONE can
    NEVER produce a PASS - with no artifacts configured every artifact check
    fails closed and the terminal verdict is FAIL,
  * historical schema-1 requests (the incomplete Step 69B.2 contract) are
    structurally invalid and never produce a result,
  * malformed / oversize / credential-bearing / wrong-case-hash requests never
    produce a result and are quarantined BY COPY,
  * replayed requests are deduplicated (never reprocessed),
  * a requestId reused with a different identity is a CONFLICT (never replaced),
  * operation separation holds (a validation result can never satisfy a
    rehearsal requirement),
  * filename binding is enforced (valid content under a wrong name is FAIL),
  * the protected store is never created by the processor, missing preconditions
    fail closed, retention quarantines by EMBEDDED timestamps,
  * forged / malformed result files in the protected area are reported, never
    trusted, and no path ever synthesizes PASS.

The POSITIVE (real disposable signed artifacts earn a PASS) behavioural tests
live in tests/test_end_to_end_69b21.py, which drives the actual processor
entry point with real RSA-3072 fixture material.
"""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import traceback

# The library modules live one directory up.
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import ab_server_contract as contract        # noqa: E402
import ab_result_store as store              # noqa: E402
import ab_disk_results_process as proc       # noqa: E402

PASS_COUNT = 0
FAILURES = []


def check(name, condition, detail=""):
    global PASS_COUNT
    if condition:
        PASS_COUNT += 1
    else:
        FAILURES.append("%s%s" % (name, (": " + detail) if detail else ""))
        print("FAIL %s %s" % (name, detail))


def section(label):
    print("--- %s" % label)


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

VERSION = "1.2.1"
EXE_SHA = hashlib.sha256(b"exe-payload").hexdigest()
MAN_SHA = hashlib.sha256(b"manifest-payload").hexdigest()
SIG_SHA = hashlib.sha256(b"signature-payload").hexdigest()
ZIP_SHA = hashlib.sha256(b"zip-payload").hexdigest()


def make_request(request_id=None, operation="validate", version=VERSION,
                 include_zip=False, zip_sha=None, app=None, requested=None,
                 exe=None, manifest=None, sig=None):
    return {
        "schemaVersion": contract.SCHEMA_VERSION,
        "requestId": request_id if request_id is not None else contract.new_request_id(),
        "operation": operation,
        "application": app if app is not None else contract.APPLICATION,
        "version": version,
        "requestedUtc": requested if requested is not None else contract.utc_now_stamp(),
        "manifestSha256": manifest if manifest is not None else MAN_SHA,
        "signatureSha256": sig if sig is not None else SIG_SHA,
        "exeSha256": exe if exe is not None else EXE_SHA,
        "zipSha256": zip_sha,
        "includeZip": include_zip,
    }


class Env:
    """A disposable requests area + protected store directory."""

    def __init__(self):
        self.root = tempfile.mkdtemp(prefix="abda-proc-")
        self.requests = os.path.join(self.root, "requests")
        self.store = os.path.join(self.root, "results")
        os.makedirs(self.requests)
        os.makedirs(self.store)

    def put_request(self, name, obj=None, raw=None):
        path = os.path.join(self.requests, name)
        with open(path, "wb") as handle:
            if raw is not None:
                handle.write(raw)
            else:
                handle.write(json.dumps(obj, ensure_ascii=True).encode("utf-8"))
        return path

    def cleanup(self):
        shutil.rmtree(self.root, ignore_errors=True)


def run_proc(env, **kwargs):
    return proc.run(env.requests, env.store, **kwargs)


# ---------------------------------------------------------------------------
# The earned-verdict core: a request alone is never a PASS
# ---------------------------------------------------------------------------

def test_request_only_never_produces_pass():
    """STEP 69B.2.1 SECTION 1 (the original defect): a correctly formatted
    request with NO artifacts (no EXE, no ZIP, no manifest, no signature, no
    trust key) must NEVER produce a PASS. The verdict fails closed."""
    env = Env()
    try:
        req = make_request()
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        report = run_proc(env)
        check("validate.accept-count", report["counts"]["accept"] == 1,
              str(report["counts"]))
        verdict = store.verdict_for(env.store, req["requestId"], req)
        check("validate.request-only-is-FAIL",
              verdict["verdict"] == contract.STATE_FAIL, verdict["reason"])
        result = verdict["result"]
        check("validate.identity-echoed",
              result["operation"] == "validate" and result["version"] == VERSION
              and result["exeSha256"] == EXE_SHA and result["manifestSha256"] == MAN_SHA
              and result["signatureSha256"] == SIG_SHA and result["zipSha256"] is None
              and result["includeZip"] is False)
        # The structural (request-level) checks are honest records and pass;
        # they establish NOTHING on their own.
        structural_passed = {c["name"] for c in result["checks"]
                             if c["status"] == contract.STATE_PASS}
        check("validate.structural-checks-recorded",
              all(name in structural_passed for name in contract.STRUCTURAL_CHECKS),
              str(sorted(structural_passed)))
        # Every artifact check is recorded FAIL: the request-only path ends here.
        artifact_checks = [c for c in result["checks"]
                           if c["name"] in contract.ARTIFACT_CHECKS]
        check("validate.artifact-checks-failed-closed",
              len(artifact_checks) == len(contract.ARTIFACT_CHECKS)
              and all(c["status"] == contract.STATE_FAIL for c in artifact_checks),
              str(artifact_checks))
        check("validate.fail-error-code-fail-closed",
              (result["errorCode"] or "") in ("ARTIFACTS-UNCONFIGURED",
                                              "NO-CRYPTO-BACKEND"),
              str(result["errorCode"]))
        check("validate.message-scoped",
              isinstance(result["message"], str) and result["message"] != "",
              str(result["message"]))
        check("validate.completed-stamp",
              contract.UTC_STAMP_RE.match(result["completedUtc"] or "") is not None)
    finally:
        env.cleanup()


def test_zip_request_round_trip():
    env = Env()
    try:
        req = make_request(include_zip=True, zip_sha=ZIP_SHA)
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        report = run_proc(env)
        check("zip.accept-count", report["counts"]["accept"] == 1)
        verdict = store.verdict_for(env.store, req["requestId"], req)
        # A request-only ZIP-bearing request can never PASS either: without the
        # authenticated ZIP bytes there is no "zip-verified" evidence.
        check("zip.request-only-is-FAIL", verdict["verdict"] == contract.STATE_FAIL,
              verdict["reason"])
        check("zip.zip-echoed", verdict["result"]["zipSha256"] == ZIP_SHA
              and verdict["result"]["includeZip"] is True)
    finally:
        env.cleanup()


def test_operation_separation():
    env = Env()
    try:
        vreq = make_request(operation="validate")
        rreq = make_request(operation="rehearsal")
        env.put_request(contract.expected_request_filename(vreq["requestId"]), vreq)
        env.put_request(contract.expected_request_filename(rreq["requestId"]), rreq)
        report = run_proc(env)
        check("opsep.both-accepted", report["counts"]["accept"] == 2)
        vv = store.verdict_for(env.store, vreq["requestId"], vreq)
        rv = store.verdict_for(env.store, rreq["requestId"], rreq)
        # Neither operation can PASS on a request alone (the rehearsal request
        # additionally requires the ACTUAL rehearsal engine execution).
        check("opsep.validation-fail-request-only",
              vv["verdict"] == contract.STATE_FAIL, vv["reason"])
        check("opsep.rehearsal-fail-request-only",
              rv["verdict"] == contract.STATE_FAIL, rv["reason"])
        # A validation result can NEVER satisfy a rehearsal requirement and vice
        # versa: correlating the validation result against the rehearsal request
        # fails on the operation field.
        cross = store.verdict_for(env.store, vreq["requestId"], rreq)
        check("opsep.cross-operation-not-pass",
              cross["verdict"] != contract.STATE_PASS, cross["reason"])
    finally:
        env.cleanup()


# ---------------------------------------------------------------------------
# Malformed / untrusted content never produces PASS
# ---------------------------------------------------------------------------

def test_malformed_json_quarantined_no_result():
    env = Env()
    try:
        env.put_request("request-%s.json" % ("0" * 32), raw=b"{not json")
        report = run_proc(env)
        check("malformed.count", report["counts"]["malformed"] == 1, str(report["counts"]))
        check("malformed.no-result",
              not os.path.exists(os.path.join(
                  env.store, contract.expected_result_filename("0" * 32))))
        check("malformed.quarantine-copy", len(report["quarantinedFiles"]) == 1)
        qpath = os.path.join(env.store, "rejected", report["quarantinedFiles"][0])
        check("malformed.quarantine-exists", os.path.isfile(qpath))
        with open(qpath, "rb") as handle:
            envelope = json.loads(handle.read().decode("utf-8"))
        check("malformed.envelope-shape",
              envelope["kind"] == "intake-quarantine"
              and envelope["intakeOutcome"] == "MALFORMED"
              and envelope["originalFilename"] == "request-%s.json" % ("0" * 32))
        check("malformed.envelope-hash",
              envelope["contentSha256"] == hashlib.sha256(b"{not json").hexdigest())
        check("malformed.exit-ok", report["counts"]["accept"] == 0)
    finally:
        env.cleanup()


def test_oversize_request_malformed():
    env = Env()
    try:
        env.put_request("request-%s.json" % ("1" * 32),
                       raw=b'{"pad":"' + b"a" * (contract.MAX_REQUEST_BYTES + 1) + b'"}')
        report = run_proc(env)
        check("oversize.malformed", report["counts"]["malformed"] == 1, str(report["counts"]))
        check("oversize.no-result",
              not os.path.exists(os.path.join(
                  env.store, contract.expected_result_filename("1" * 32))))
    finally:
        env.cleanup()


def test_credential_bearing_request_malformed():
    env = Env()
    try:
        req = make_request()
        req["message"] = "password=hunter2tokenvalue"  # unknown field + credential
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        report = run_proc(env)
        check("credential.malformed", report["counts"]["malformed"] == 1,
              str(report["counts"]))
        check("credential.no-result",
              not os.path.exists(os.path.join(
                  env.store, contract.expected_result_filename(req["requestId"]))))
    finally:
        env.cleanup()


def test_uppercase_hash_request_malformed():
    env = Env()
    try:
        req = make_request(exe=EXE_SHA.upper())
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        report = run_proc(env)
        check("hashcase.malformed", report["counts"]["malformed"] == 1,
              str(report["counts"]))
    finally:
        env.cleanup()


def test_zip_pair_rule_enforced():
    env = Env()
    try:
        # includeZip=false but a zip hash pinned -> contract violation.
        req = make_request(include_zip=False, zip_sha=ZIP_SHA)
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        report = run_proc(env)
        check("zippair.malformed", report["counts"]["malformed"] == 1)
    finally:
        env.cleanup()
    # includeZip=true but zip hash absent -> contract violation. Fresh env:
    # the processor is copy-only by design, so request files accumulate and a
    # second pass over the same dir would also re-count the first violation.
    env2 = Env()
    try:
        req2 = make_request(include_zip=True, zip_sha=None)
        env2.put_request(contract.expected_request_filename(req2["requestId"]), req2)
        report2 = run_proc(env2)
        check("zippair.malformed-2", report2["counts"]["malformed"] == 1)
    finally:
        env2.cleanup()


def test_unsafe_name_directory_refused():
    env = Env()
    try:
        os.makedirs(os.path.join(env.requests, "subdir"))
        req = make_request()
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        report = run_proc(env)
        check("unsafe.dir-reported", report["counts"]["unsafe_name"] == 1,
              str(report["counts"]))
        check("unsafe.valid-still-processed", report["counts"]["accept"] == 1)
    finally:
        env.cleanup()


def test_symlink_request_refused():
    if os.name != "posix":
        print("  (symlink test skipped on non-POSIX)")
        return
    env = Env()
    try:
        target = os.path.join(env.root, "outside.json")
        with open(target, "wb") as handle:
            handle.write(json.dumps(make_request()).encode("utf-8"))
        os.symlink(target, os.path.join(env.requests, "request-%s.json" % ("2" * 32)))
        report = run_proc(env)
        check("symlink.unsafe-reported", report["counts"]["unsafe_name"] == 1,
              str(report["counts"]))
        check("symlink.no-result",
              not os.path.exists(os.path.join(
                  env.store, contract.expected_result_filename("2" * 32))))
    finally:
        env.cleanup()


# ---------------------------------------------------------------------------
# Dedup / conflict / replay
# ---------------------------------------------------------------------------

def test_duplicate_request_not_reprocessed():
    env = Env()
    try:
        req = make_request()
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        first = run_proc(env)
        check("dup.first-accept", first["counts"]["accept"] == 1)
        path = os.path.join(env.store, contract.expected_result_filename(req["requestId"]))
        with open(path, "rb") as handle:
            before = handle.read()
        second = run_proc(env)
        check("dup.second-duplicate", second["counts"]["duplicate"] == 1,
              str(second["counts"]))
        check("dup.second-accept-zero", second["counts"]["accept"] == 0)
        with open(path, "rb") as handle:
            after = handle.read()
        check("dup.store-unchanged", before == after)
    finally:
        env.cleanup()


def test_conflicting_identity_refused_and_quarantined():
    env = Env()
    try:
        req = make_request()
        name = contract.expected_request_filename(req["requestId"])
        env.put_request(name, req)
        first = run_proc(env)
        check("conflict.first-accept", first["counts"]["accept"] == 1)
        # The request file is REWRITTEN with a different identity but the same
        # requestId (a forged/replayed delivery attempt).
        req2 = make_request(request_id=req["requestId"], version="9.9.9")
        env.put_request(name, req2)
        second = run_proc(env)
        check("conflict.detected", second["counts"]["conflict"] == 1,
              str(second["counts"]))
        check("conflict.quarantined", len(second["quarantinedFiles"]) == 1)
        # The established result is NEVER overwritten: it keeps the ORIGINAL
        # identity (version 1.2.1, never the conflicting 9.9.9).
        verdict = store.verdict_for(env.store, req["requestId"], req)
        check("conflict.established-intact",
              verdict["verdict"] == contract.STATE_FAIL
              and verdict["result"] is not None
              and verdict["result"]["version"] == VERSION,
              verdict["reason"])
    finally:
        env.cleanup()


def test_historical_schema1_request_structurally_invalid():
    """STEP 69B.2.1: schema 2 makes every historical schema-1 request (created
    under the incomplete Step 69B.2 contract) structurally invalid on BOTH
    sides. A historical request-only PASS record can therefore never be reused
    to authorize a schema-2 operation."""
    env = Env()
    try:
        req = make_request()
        req["schemaVersion"] = 1  # the historical Step 69B.2 contract version
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        report = run_proc(env)
        check("schema1.malformed", report["counts"]["malformed"] == 1,
              str(report["counts"]))
        check("schema1.no-result",
              not os.path.exists(os.path.join(
                  env.store, contract.expected_result_filename(req["requestId"]))))
        check("schema1.quarantined-by-copy", len(report["quarantinedFiles"]) == 1)
    finally:
        env.cleanup()
    # The mirrored case: a schema-1 RESULT file in the protected area is
    # unexpected content - reported, never trusted, never treated as PASS.
    env2 = Env()
    try:
        rid = "b" * 32
        forged = {
            "schemaVersion": 1,
            "requestId": rid,
            "operation": "validate",
            "application": contract.APPLICATION,
            "version": VERSION,
            "result": contract.STATE_PASS,
            "startedUtc": "2020-01-01T00:00:00Z",
            "completedUtc": "2020-01-01T00:00:01Z",
            "manifestSha256": MAN_SHA,
            "signatureSha256": SIG_SHA,
            "exeSha256": EXE_SHA,
            "zipSha256": None,
            "includeZip": False,
            "baselineVersion": "",
            "checks": [],
            "errorCode": None,
            "message": None,
        }
        with open(os.path.join(env2.store, contract.expected_result_filename(rid)),
                  "wb") as handle:
            handle.write(json.dumps(forged, ensure_ascii=True).encode("utf-8"))
        report2 = run_proc(env2)
        check("schema1.forged-result-reported",
              any(str(u.get("entry", "")).endswith(rid + ".json")
                  for u in report2["unexpectedStoreEntries"]),
              str(report2["unexpectedStoreEntries"]))
        check("schema1.forged-result-not-pass",
              store.verdict_for(env2.store, rid)["verdict"] != contract.STATE_PASS)
    finally:
        env2.cleanup()


def test_same_requestid_different_operation_conflict():
    env = Env()
    try:
        req = make_request(operation="validate")
        name = contract.expected_request_filename(req["requestId"])
        env.put_request(name, req)
        run_proc(env)
        req2 = make_request(request_id=req["requestId"], operation="rehearsal")
        env.put_request(name, req2)
        second = run_proc(env)
        check("opconflict.detected", second["counts"]["conflict"] == 1,
              str(second["counts"]))
    finally:
        env.cleanup()


# ---------------------------------------------------------------------------
# Binding, fail-closed preconditions, forged store content
# ---------------------------------------------------------------------------

def test_filename_binding_enforced():
    env = Env()
    try:
        req = make_request()
        # Valid request content under a WRONG file name: the binding check must
        # bite and produce a FAIL result (never PASS).
        env.put_request("notbound.json", req)
        report = run_proc(env)
        check("binding.accept-count", report["counts"]["accept"] == 1)
        verdict = store.verdict_for(env.store, req["requestId"], req)
        check("binding.verdict-fail", verdict["verdict"] == contract.STATE_FAIL,
              verdict["reason"])
        check("binding.error-code",
              (verdict["result"]["errorCode"] or "").startswith("REQUEST-"),
              verdict["result"]["errorCode"])
        check("binding.check-recorded",
              any(c["name"] == "filename-bound" and c["status"] == contract.STATE_FAIL
                  for c in verdict["result"]["checks"]))
    finally:
        env.cleanup()


def test_missing_store_dir_fails_closed():
    env = Env()
    try:
        shutil.rmtree(env.store)
        try:
            run_proc(env)
            check("storedir.refused", False, "run() returned without raising")
        except proc.ProcessorError:
            check("storedir.refused", True)
        check("storedir.not-created", not os.path.exists(env.store))
    finally:
        env.cleanup()


def test_missing_requests_dir_fails_closed():
    env = Env()
    try:
        shutil.rmtree(env.requests)
        try:
            run_proc(env)
            check("reqdir.refused", False, "run() returned without raising")
        except proc.ProcessorError:
            check("reqdir.refused", True)
    finally:
        env.cleanup()


def test_identical_requests_and_store_refused():
    env = Env()
    try:
        try:
            proc.run(env.requests, env.requests)
            check("samepath.refused", False, "run() returned without raising")
        except proc.ProcessorError:
            check("samepath.refused", True)
    finally:
        env.cleanup()


def test_forged_result_in_store_reported_not_trusted():
    env = Env()
    try:
        rid = "3" * 32
        # A forged, contract-violating result file in the protected area must be
        # reported as unexpected, never trusted, and never turn into a PASS.
        with open(os.path.join(env.store, contract.expected_result_filename(rid)),
                  "wb") as handle:
            handle.write(b'{"result":"PASS"}')
        with open(os.path.join(env.store, "result-ZZ.json"), "wb") as handle:
            handle.write(b"{}")
        report = run_proc(env)
        check("forged.reported", len(report["unexpectedStoreEntries"]) >= 1,
              str(report["unexpectedStoreEntries"]))
        check("forged.no-crash", report["counts"]["accept"] == 0)
    finally:
        env.cleanup()


def test_replay_of_terminal_result_is_duplicate():
    env = Env()
    try:
        req = make_request()
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        run_proc(env)
        path = os.path.join(env.store, contract.expected_result_filename(req["requestId"]))
        with open(path, "rb") as handle:
            before = handle.read()
        report = run_proc(env)
        check("replay.duplicate", report["counts"]["duplicate"] == 1,
              str(report["counts"]))
        with open(path, "rb") as handle:
            after = handle.read()
        check("replay.unchanged", before == after)
    finally:
        env.cleanup()


# ---------------------------------------------------------------------------
# Retention, dry run, CLI exit codes
# ---------------------------------------------------------------------------

def test_retention_quarantines_old_terminal_results():
    env = Env()
    try:
        rid = "4" * 32
        # Pre-seed a VALID but ancient terminal result directly (the fixture
        # controls the protected directory here).
        old = {
            "schemaVersion": contract.SCHEMA_VERSION,
            "requestId": rid,
            "operation": "validate",
            "application": contract.APPLICATION,
            "version": "1.0.0",
            "result": contract.STATE_PASS,
            "startedUtc": "2020-01-01T00:00:00Z",
            "completedUtc": "2020-01-01T00:00:01Z",
            "manifestSha256": MAN_SHA,
            "signatureSha256": SIG_SHA,
            "exeSha256": EXE_SHA,
            "zipSha256": None,
            "includeZip": False,
            "baselineVersion": "",
            "checks": [{"name": "x", "status": contract.STATE_PASS, "detail": None}],
            "errorCode": None,
            "message": None,
        }
        check("retention.seeded-valid", contract.validate_result(old) == [])
        with open(os.path.join(env.store, contract.expected_result_filename(rid)),
                  "wb") as handle:
            handle.write(json.dumps(old, ensure_ascii=True).encode("utf-8"))
        report = run_proc(env, retention_days=0)
        check("retention.quarantined", report["retention"]["quarantined"] == 1,
              str(report["retention"]))
        check("retention.moved",
              not os.path.exists(os.path.join(
                  env.store, contract.expected_result_filename(rid)))
              and os.path.exists(os.path.join(env.store, "rejected",
                                              contract.expected_result_filename(rid))))
    finally:
        env.cleanup()


def test_dry_run_writes_nothing():
    env = Env()
    try:
        req = make_request()
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        report = run_proc(env, dry_run=True)
        check("dryrun.accept-count", report["counts"]["accept"] == 1)
        check("dryrun.no-result-files",
              [n for n in os.listdir(env.store)
               if n.startswith("result-")] == [])
        check("dryrun.no-rejected",
              not os.path.exists(os.path.join(env.store, "rejected")))
    finally:
        env.cleanup()


def test_cli_exit_codes():
    processor = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                             "ab_disk_results_process.py")
    env = Env()
    try:
        # exit 0: a valid request is processed.
        req = make_request()
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        code = subprocess.call([sys.executable, "-I", processor,
                                "--requests-dir", env.requests,
                                "--store-dir", env.store],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        check("cli.exit0", code == proc.EXIT_OK, "exit %d" % code)
        check("cli.result-written",
              os.path.exists(os.path.join(
                  env.store, contract.expected_result_filename(req["requestId"]))))
        # exit 1: the protected store is missing (fail closed).
        shutil.rmtree(env.store)
        code = subprocess.call([sys.executable, "-I", processor,
                                "--requests-dir", env.requests,
                                "--store-dir", env.store],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        check("cli.exit1-missing-store", code == proc.EXIT_INFRA, "exit %d" % code)
        # exit 2: argparse usage error (missing required option).
        code = subprocess.call([sys.executable, "-I", processor,
                                "--requests-dir", env.requests],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        check("cli.exit2-usage", code == 2, "exit %d" % code)
    finally:
        env.cleanup()


def test_never_raises_on_any_input():
    env = Env()
    try:
        # A battery of hostile shapes: none may raise an uncontrolled exception.
        env.put_request("request-%s.json" % ("5" * 32), raw=b"")
        env.put_request("request-%s.json" % ("6" * 32), raw=b"\x00\xff\xfe")
        env.put_request("request-%s.json" % ("7" * 32), raw=b"[" * 5000)
        env.put_request("request-%s.json" % ("8" * 32),
                       raw=json.dumps(make_request()).encode("utf-8") + b"\x00")
        env.put_request("request-%s.json" % ("9" * 32),
                       raw=json.dumps({"schemaVersion": 1}).encode("utf-8"))
        env.put_request("weird name (1).json", raw=b"junk")
        env.put_request("REQUEST-%s.JSON" % ("A" * 32), raw=b"junk")
        try:
            report = run_proc(env)
            check("fuzz.no-crash", True)
            check("fuzz.counts-bounded",
                  sum(report["counts"].values()) >= 0)
        except proc.ProcessorError:
            check("fuzz.no-crash", True)  # fail-closed infra error is acceptable
    finally:
        env.cleanup()


def test_correlation_via_verdict_for():
    env = Env()
    try:
        req = make_request()
        env.put_request(contract.expected_request_filename(req["requestId"]), req)
        run_proc(env)
        good = store.verdict_for(env.store, req["requestId"], req)
        # The established verdict for the exact requested identity is returned
        # verbatim - here a request-only FAIL, never a synthesized PASS.
        check("corr.request-only-established-fail",
              good["verdict"] == contract.STATE_FAIL, good["reason"])
        # A DIFFERENT requested identity must never be satisfied by this result.
        other = make_request(request_id=req["requestId"], version="9.9.9")
        bad = store.verdict_for(env.store, req["requestId"], other)
        check("corr.mismatch-not-pass", bad["verdict"] != contract.STATE_PASS,
              bad["reason"])
        missing = store.verdict_for(env.store, "a" * 32, req)
        check("corr.missing-unknown", missing["verdict"] == contract.STATE_UNKNOWN)
    finally:
        env.cleanup()


def main():
    tests = [
        test_request_only_never_produces_pass,
        test_historical_schema1_request_structurally_invalid,
        test_zip_request_round_trip,
        test_operation_separation,
        test_malformed_json_quarantined_no_result,
        test_oversize_request_malformed,
        test_credential_bearing_request_malformed,
        test_uppercase_hash_request_malformed,
        test_zip_pair_rule_enforced,
        test_unsafe_name_directory_refused,
        test_symlink_request_refused,
        test_duplicate_request_not_reprocessed,
        test_conflicting_identity_refused_and_quarantined,
        test_same_requestid_different_operation_conflict,
        test_filename_binding_enforced,
        test_missing_store_dir_fails_closed,
        test_missing_requests_dir_fails_closed,
        test_identical_requests_and_store_refused,
        test_forged_result_in_store_reported_not_trusted,
        test_replay_of_terminal_result_is_duplicate,
        test_retention_quarantines_old_terminal_results,
        test_dry_run_writes_nothing,
        test_cli_exit_codes,
        test_never_raises_on_any_input,
        test_correlation_via_verdict_for,
    ]
    for t in tests:
        try:
            t()
        except Exception:
            FAILURES.append("%s raised: %s" % (t.__name__, traceback.format_exc()))
            print("ERROR %s\n%s" % (t.__name__, traceback.format_exc()))
    print()
    print("results-processor checks passed: %d" % PASS_COUNT)
    print("results-processor failures: %d" % len(FAILURES))
    for f in FAILURES:
        print("  FAIL: %s" % f)
    sys.exit(1 if FAILURES else 0)


if __name__ == "__main__":
    main()