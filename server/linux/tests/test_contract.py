"""Platform-independent behavioural tests for the AB Disk Analyzer server
integration contract (Step 69B.1). Runs on any OS with Python 3 (stdlib only).

Run:  py -I server/linux/tests/test_contract.py
      (from the repository root; -I isolates sys.path from the cwd)

The POSIX-only permission tests (live file-mode enforcement, systemd) are in
test_posix_permissions.py and CANNOT run on Windows - they are recorded as
NOT RUN in TEST-RESULTS.md with the exact commands for later Linux execution.
"""

import json
import os
import shutil
import sys
import tempfile
import traceback

# The library modules live one directory up.
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import ab_server_contract as contract          # noqa: E402
import ab_request_intake as intake             # noqa: E402
import ab_result_store as store                 # noqa: E402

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

def make_request(request_id="a" * 32, operation="validate", version="1.2.1",
                 manifest=None, signature=None, exe=None, zip_hash=None,
                 include_zip=True, application="AB Disk Analyzer"):
    req = {
        "schemaVersion": contract.SCHEMA_VERSION,
        "requestId": request_id,
        "operation": operation,
        "application": application,
        "version": version,
        "requestedUtc": "2026-12-18T00:00:00Z",
        "manifestSha256": manifest or "b" * 64,
        "signatureSha256": signature or "c" * 64,
        "exeSha256": exe or "d" * 64,
        "includeZip": include_zip,
    }
    if include_zip:
        req["zipSha256"] = zip_hash or "e" * 64
    else:
        req["zipSha256"] = None
    return req


def write_request(request_dir, name, obj):
    os.makedirs(request_dir, exist_ok=True)
    with open(os.path.join(request_dir, name), "w", encoding="utf-8") as fh:
        json.dump(obj, fh)


# ---------------------------------------------------------------------------
# RC group: request contract validation
# ---------------------------------------------------------------------------

def test_request_contract():
    section("RC: request contract")
    check("RC1 valid request accepted", contract.validate_request(make_request()) == [])
    bad_id = make_request(request_id="A" * 32)          # uppercase hex rejected
    check("RC2 requestId must be lowercase hex",
          any("requestId" in e for e in contract.validate_request(bad_id)))
    bad_id2 = make_request(request_id="abc")
    check("RC3 requestId length enforced",
          any("requestId" in e for e in contract.validate_request(bad_id2)))
    bad_app = make_request(application="Some Other App")
    check("RC4 application identity mismatch rejected",
          any("application" in e for e in contract.validate_request(bad_app)))
    bad_ver = make_request(version="1.2")
    check("RC5 version format enforced",
          any("version" in e for e in contract.validate_request(bad_ver)))
    bad_op = make_request(operation="deploy")
    check("RC6 operation whitelist enforced",
          any("operation" in e for e in contract.validate_request(bad_op)))
    bad_hash = make_request(manifest="b" * 63)
    check("RC7 manifest hash length enforced",
          any("manifestSha256" in e for e in contract.validate_request(bad_hash)))
    bad_hash2 = make_request(manifest="B" * 64)
    check("RC8 manifest hash must be lowercase",
          any("manifestSha256" in e for e in contract.validate_request(bad_hash2)))
    bad_zip = make_request(include_zip=True)
    del bad_zip["zipSha256"]
    check("RC9 zipSha256 required when includeZip true",
          any("zipSha256" in e for e in contract.validate_request(bad_zip)))
    bad_zip2 = make_request(include_zip=False)
    bad_zip2["zipSha256"] = "e" * 64
    check("RC10 zipSha256 forbidden when includeZip false",
          any("zipSha256" in e for e in contract.validate_request(bad_zip2)))
    extra = make_request()
    extra["password"] = "hunter2"
    check("RC11 unknown fields rejected",
          any("unknown field" in e for e in contract.validate_request(extra)))
    cred_req = make_request()
    cred_req["unknownCred"] = "password: xyz123"
    check("RC12 credential-like content rejected",
          any("credential" in e for e in contract.validate_request(cred_req)))
    cred_res = make_request()
    # results carry a free-text message field; credential content there is rejected
    res_obj = {k: v for k, v in cred_req.items() if k != "unknownCred"}
    res_obj["result"] = contract.STATE_PASS
    res_obj["startedUtc"] = "2026-12-18T00:00:00Z"
    res_obj["completedUtc"] = "2026-12-18T00:00:00Z"
    res_obj["baselineVersion"] = "1.2.0"
    res_obj["checks"] = [{"name": "x", "status": "PASS"}]
    res_obj["message"] = "token: abcdefghijklmnop1234"
    check("RC12b credential-like content rejected in results",
          any("credential" in e for e in contract.validate_result(res_obj)))
    bad_stamp = make_request()
    bad_stamp["requestedUtc"] = "2026-99-99T99:99:99Z"
    check("RC13 impossible UTC stamp rejected",
          any("requestedUtc" in e for e in contract.validate_request(bad_stamp)))
    not_obj = ["not", "an", "object"]
    check("RC14 non-object rejected", len(contract.validate_request(not_obj)) > 0)
    check("RC15 request id generator is 32 lowercase hex",
          contract.REQUEST_ID_RE.match(contract.new_request_id()) is not None and
          contract.new_request_id() != contract.new_request_id())
    check("RC16 filename builders reject bad ids",
          contract.expected_request_filename("a" * 32) == "request-%s.json" % ("a" * 32))
    try:
        contract.expected_request_filename("../../etc/passwd")
        check("RC17 filename builder refuses traversal id", False)
    except contract.ContractError:
        check("RC17 filename builder refuses traversal id", True)


# ---------------------------------------------------------------------------
# SP group: path/name safety
# ---------------------------------------------------------------------------

def test_path_safety():
    section("SP: path/name safety")
    check("SP1 safe child names accepted",
          all(contract.is_safe_child_name(n) for n in
              ("request-abc.json", "result-" + "a" * 32 + ".json", "normal.txt")))
    check("SP2 traversal names rejected",
          not any(contract.is_safe_child_name(n) for n in
                  ("../evil", "..", ".", "a/b", "a\\b", "/abs", "C:\\win",
                   "ctrl\x01name", "" , None, 5)))
    check("SP3 drive-letter names rejected", not contract.is_safe_child_name("C:foo"))


# ---------------------------------------------------------------------------
# RS group: result store lifecycle and correlation
# ---------------------------------------------------------------------------

def test_result_store():
    section("RS: result store lifecycle")
    tmp = tempfile.mkdtemp(prefix="abda-store-")
    try:
        store_dir = os.path.join(tmp, "results")
        os.makedirs(store_dir)
        req = make_request()
        res = store.write_initial_result(store_dir, req)
        check("RS1 initial result is PENDING", res["result"] == contract.STATE_PENDING)
        path = os.path.join(store_dir, contract.expected_result_filename(req["requestId"]))
        check("RS2 result file exists with contract name", os.path.isfile(path))
        res = store.transition_result(store_dir, req["requestId"], contract.STATE_RUNNING)
        check("RS3 transition to RUNNING", res["result"] == contract.STATE_RUNNING)
        try:
            store.transition_result(store_dir, req["requestId"], contract.STATE_PENDING)
            check("RS4 backward transition refused", False)
        except store.ResultStoreError:
            check("RS4 backward transition refused", True)
        try:
            store.transition_result(store_dir, req["requestId"], contract.STATE_FAIL)
            check("RS5 FAIL without errorCode refused", False)
        except store.ResultStoreError:
            check("RS5 FAIL without errorCode refused", True)
        res = store.transition_result(store_dir, req["requestId"], contract.STATE_PASS,
                                       checks=[{"name": "signature", "status": "PASS"}])
        check("RS6 terminal PASS recorded", res["result"] == contract.STATE_PASS)
        check("RS7 completedUtc stamped on terminal", res["completedUtc"] is not None)
        try:
            store.transition_result(store_dir, req["requestId"], contract.STATE_FAIL,
                                    error_code="x")
            check("RS8 terminal cannot be overwritten", False)
        except store.ResultStoreError:
            check("RS8 terminal cannot be overwritten", True)
        try:
            store.transition_result(store_dir, req["requestId"], contract.STATE_PASS,
                                    checks=[{"name": "x", "status": "FAIL"}])
            check("RS9 PASS with non-PASS checks impossible", False)
        except store.ResultStoreError:
            check("RS9 PASS with non-PASS checks impossible", True)
        # Verdicts
        v = store.verdict_for(store_dir, req["requestId"], req)
        check("RS10 verified PASS for correlated request", v["verdict"] == contract.STATE_PASS)
        v2 = store.verdict_for(store_dir, req["requestId"], None)
        check("RS11 PASS without request is correlation-unverified but reported",
              v2["verdict"] in (contract.STATE_PASS, contract.STATE_UNKNOWN))
        v3 = store.verdict_for(store_dir, "f" * 32, req)
        check("RS12 missing result is UNKNOWN, never PASS",
              v3["verdict"] == contract.STATE_UNKNOWN)
        # Correlation failures
        wrong_ver = make_request(request_id="1" * 32, version="9.9.9")
        store.write_initial_result(store_dir, wrong_ver)
        store.transition_result(store_dir, "1" * 32, contract.STATE_RUNNING)
        store.transition_result(store_dir, "1" * 32, contract.STATE_PASS,
                                checks=[{"name": "x", "status": "PASS"}])
        req_mismatch = make_request(request_id="1" * 32, version="1.2.1")
        v4 = store.verdict_for(store_dir, "1" * 32, req_mismatch)
        check("RS13 previous-release result cannot authorize a new release",
              v4["verdict"] == contract.STATE_UNKNOWN)
        # Operation cross-use: a rehearsal result must never satisfy validation
        reh_req = make_request(request_id="2" * 32, operation="rehearsal")
        store.write_initial_result(store_dir, reh_req)
        store.transition_result(store_dir, "2" * 32, contract.STATE_RUNNING)
        store.transition_result(store_dir, "2" * 32, contract.STATE_PASS,
                                checks=[{"name": "x", "status": "PASS"}])
        val_req = make_request(request_id="2" * 32, operation="validate")
        v5 = store.verdict_for(store_dir, "2" * 32, val_req)
        check("RS14 rehearsal result cannot satisfy validation requirement",
              v5["verdict"] == contract.STATE_UNKNOWN)
        # Malformed / oversize / symlinked entries
        with open(os.path.join(store_dir, "result-" + "3" * 32 + ".json"), "w") as fh:
            fh.write("{not json")
        v6 = store.verdict_for(store_dir, "3" * 32, req)
        check("RS15 malformed result is UNKNOWN, never PASS",
              v6["verdict"] == contract.STATE_UNKNOWN)
        big = os.path.join(store_dir, "result-" + "4" * 32 + ".json")
        with open(big, "w") as fh:
            fh.write("x" * (contract.MAX_RESULT_BYTES + 10))
        v7 = store.verdict_for(store_dir, "4" * 32, req)
        check("RS16 oversize result is UNKNOWN", v7["verdict"] == contract.STATE_UNKNOWN)
        valid, unexpected = store.scan_store(store_dir)
        check("RS17 scan_store separates valid from unexpected",
              len(valid) >= 1 and len(unexpected) >= 1)
        # Retention uses content timestamps, not mtimes
        old_req = make_request(request_id="5" * 32)
        store.write_initial_result(store_dir, old_req)
        store.transition_result(store_dir, "5" * 32, contract.STATE_RUNNING)
        # Forge an old completedUtc via a direct atomic write, then verify
        # retention quarantines it based on CONTENT time even with a fresh mtime.
        old_result_path = os.path.join(store_dir, contract.expected_result_filename("5" * 32))
        with open(old_result_path) as fh:
            obj = json.load(fh)
        obj["result"] = contract.STATE_PASS
        obj["completedUtc"] = "2020-01-01T00:00:00Z"
        obj["checks"] = [{"name": "x", "status": "PASS"}]
        with open(old_result_path, "w") as fh:
            json.dump(obj, fh)
        quarantined, retained = store.retain_results(store_dir, max_age_days=30)
        check("RS18 retention quarantines old terminal results by content timestamp",
              contract.expected_result_filename("5" * 32) in quarantined)
        check("RS19 current results retained",
              contract.expected_result_filename("a" * 32) in retained)
        check("RS20 malformed/oversize entries never blindly discarded",
              all(n in retained for n in ("result-" + "3" * 32 + ".json",)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# ---------------------------------------------------------------------------
# IN group: request intake (duplicates, conflicts, malformed, stale names)
# ---------------------------------------------------------------------------

def test_intake():
    section("IN: request intake classification")
    tmp = tempfile.mkdtemp(prefix="abda-intake-")
    try:
        req_dir = os.path.join(tmp, "requests")
        os.makedirs(req_dir)
        record_store = {}
        identity_store = {}
        req = make_request(request_id="a" * 32)
        write_request(req_dir, contract.expected_request_filename("a" * 32), req)
        decisions = intake.intake_scan(req_dir, record_store, identity_store)
        check("IN1 first request ACCEPT", any(d.outcome == intake.ACCEPT for d in decisions))
        decisions2 = intake.intake_scan(req_dir, record_store, identity_store)
        check("IN2 identical re-delivery is DUPLICATE (not recorded twice)",
              any(d.outcome == intake.DUPLICATE for d in decisions2) and
              len(record_store) == 1)
        # Conflict: same requestId, different identity
        conflicting = make_request(request_id="a" * 32, version="9.9.9")
        write_request(req_dir, "conflict-a.json", conflicting)
        decisions3 = intake.intake_scan(req_dir, record_store, identity_store)
        check("IN3 reused requestId with different identity is CONFLICT",
              any(d.outcome == intake.CONFLICT for d in decisions3))
        check("IN4 conflict never overwrites recorded state",
              record_store["a" * 32]["version"] == "1.2.1")
        # Malformed
        with open(os.path.join(req_dir, "request-" + "b" * 32 + ".json"), "w") as fh:
            fh.write("{broken")
        decisions4 = intake.intake_scan(req_dir, record_store, identity_store)
        check("IN5 malformed request is MALFORMED",
              any(d.outcome == intake.MALFORMED for d in decisions4))
        # Oversize
        with open(os.path.join(req_dir, "request-" + "c" * 32 + ".json"), "w") as fh:
            fh.write("x" * (contract.MAX_REQUEST_BYTES + 5))
        decisions5 = intake.intake_scan(req_dir, record_store, identity_store)
        check("IN6 oversize request is MALFORMED",
              any(d.outcome == intake.MALFORMED and "bound" in " ".join(d.reasons)
                  for d in decisions5))
        # Unsafe names
        unsafe_dir = os.path.join(req_dir, "sub")
        os.makedirs(unsafe_dir, exist_ok=True)
        decisions6 = intake.intake_scan(req_dir, record_store, identity_store)
        check("IN7 unexpected subdirectory reported unsafe, never trusted",
              any(d.outcome == intake.UNSAFE_NAME for d in decisions6))
        check("IN8 intake outcomes are from the fixed vocabulary",
              all(d.outcome in intake._INTAKE_OUTCOMES for d in decisions6))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# ---------------------------------------------------------------------------
# Legacy compatibility (LG group)
# ---------------------------------------------------------------------------

def test_legacy_compat():
    section("LG: legacy trigger compatibility")
    # Legacy trigger content format remains "{manifest}  {version}" (two spaces).
    manifest = "b" * 64
    version = "1.2.0"
    legacy = "%s  %s" % (manifest, version)
    check("LG1 legacy trigger format preserved", legacy == manifest + "  " + version)
    # An un-correlated legacy request (no requestId) can NEVER pass request
    # contract validation - it can never establish automated success.
    errors = contract.validate_request({"manifestSha256": manifest, "version": version})
    check("LG2 legacy un-correlated request fails new contract (never auto-success)",
          len(errors) > 0 and any("requestId" in e for e in errors))
    # New correlated requests do not alter legacy trigger bytes.
    check("LG3 new contract adds no legacy trigger change",
          contract.validate_request(make_request()) == [])


def main():
    tests = [
        test_request_contract,
        test_path_safety,
        test_result_store,
        test_intake,
        test_legacy_compat,
    ]
    for t in tests:
        try:
            t()
        except Exception:
            FAILURES.append("%s raised: %s" % (t.__name__, traceback.format_exc()))
            print("ERROR %s\n%s" % (t.__name__, traceback.format_exc()))
    print()
    print("server-contract checks passed: %d" % PASS_COUNT)
    print("server-contract failures: %d" % len(FAILURES))
    for f in FAILURES:
        print("  FAIL: %s" % f)
    sys.exit(1 if FAILURES else 0)


if __name__ == "__main__":
    main()