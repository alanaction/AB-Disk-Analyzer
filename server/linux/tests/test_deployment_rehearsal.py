"""Platform-independent behavioural tests for the ZIP-aware deployment rehearsal
library (Step 69B.2 section 8). Runs on any OS with Python 3 (stdlib only).

Run:  py -I server/linux/tests/test_deployment_rehearsal.py
      (from the repository root; -I isolates sys.path from the cwd)

These tests exercise ab_deployment_rehearsal against the protections the
deployment pipeline must retain: baseline capture, downgrade refusal,
same-version EXE replacement refusal, same-version metadata-change refusal,
ZIP authentication (present and historical/no-ZIP), simulated deployment,
rollback exercise, restored-hash comparison, interrupted-rehearsal resume with
identity-drift refusal, and the CLI exit-code contract. Untrusted content must
always produce a REFUSE decision or a structured failure - never a crash and
never an ALLOW.
"""

import hashlib
import io
import json
import os
import shutil
import sys
import tempfile
import traceback
import zipfile

# The library modules live one directory up.
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import ab_server_contract as contract  # noqa: E402
import ab_deployment_rehearsal as dr   # noqa: E402

PASS_COUNT = 0
FAILURES = []
SKIPPED = []


def check(name, condition, detail=""):
    global PASS_COUNT
    if condition:
        PASS_COUNT += 1
    else:
        FAILURES.append("%s%s" % (name, (": " + detail) if detail else ""))
        print("FAIL %s %s" % (name, detail))


def skip(name, reason):
    SKIPPED.append("%s (%s)" % (name, reason))
    print("SKIP %s (%s)" % (name, reason))


def section(label):
    print("--- %s" % label)


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

EXE_NAME = "ABDiskAnalyzer.exe"


def make_exe_bytes(size=4096, seed=1):
    """Deterministic filler used as the 'executable' payload."""
    return bytes(((i * 31 + seed * 17 + (i * i)) % 251) for i in range(size))


def build_zip_bytes(entries, default_compress=zipfile.ZIP_STORED):
    """Build an in-memory ZIP. entries is a list of (name, data, compress_type)."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=default_compress) as zf:
        for name, data, ctype in entries:
            zi = zipfile.ZipInfo(name)
            zi.compress_type = ctype
            zf.writestr(zi, data)
    return buf.getvalue()


def sha_hex(data):
    return hashlib.sha256(data).hexdigest()


def candidate_sha(obj):
    """The identity digest the module records in state.json."""
    return hashlib.sha256(json.dumps(obj, sort_keys=True).encode("utf-8")).hexdigest()


def write_bytes(path, data):
    with open(path, "wb") as handle:
        handle.write(data)


def read_bytes(path):
    with open(path, "rb") as handle:
        return handle.read()


def make_identity(version, exe_bytes, zip_bytes=None):
    """A well-formed candidate/baseline identity computed from REAL bytes."""
    obj = {
        "application": contract.APPLICATION,
        "version": version,
        "exeFileName": EXE_NAME,
        "exeSha256": sha_hex(exe_bytes),
        "exeSize": len(exe_bytes),
    }
    if zip_bytes is not None:
        obj["zipSha256"] = sha_hex(zip_bytes)
        obj["zipSize"] = len(zip_bytes)
        obj["zipFileName"] = "ABDiskAnalyzer-%s-win-x64.zip" % version
    return obj


def make_env():
    """A fresh temporary root directory."""
    return tempfile.mkdtemp(prefix="abrehearsal-")


def seed_installed(root, exe_bytes):
    """Pretend a previous version is installed inside the rehearsal root."""
    target = os.path.join(root, "target")
    os.makedirs(target, exist_ok=True)
    write_bytes(os.path.join(target, EXE_NAME), exe_bytes)


def state_path(root):
    return os.path.join(root, "state.json")


def load_state(root):
    with open(state_path(root), "r", encoding="utf-8") as handle:
        return json.load(handle)


# ---------------------------------------------------------------------------
# 1. Version comparison
# ---------------------------------------------------------------------------

def test_version_comparison():
    section("version comparison")
    check("cmp.equal", dr.compare_versions("1.2.1", "1.2.1") == 0)
    check("cmp.less", dr.compare_versions("1.2.0", "1.2.1") == -1)
    check("cmp.greater", dr.compare_versions("1.2.2", "1.2.1") == 1)
    # Numeric per-segment: 1.2.10 must be NEWER than 1.2.9, never lexicographic.
    check("cmp.numeric-patch", dr.compare_versions("1.2.10", "1.2.9") == 1)
    check("cmp.numeric-minor", dr.compare_versions("1.10.0", "1.9.9") == 1)
    check("cmp.major", dr.compare_versions("2.0.0", "10.0.0") == -1)
    for bad in ("1.2", "1.2.3.4", "", "v1.2.3", "1.2.x", "01.02.03.04",
                None, 121, "1.2.3 ", " 1.2.3"):
        for arg, other in ((bad, "1.2.3"), ("1.2.3", bad)):
            try:
                dr.compare_versions(arg, other)
                check("cmp.malformed-refused", False,
                      "malformed %r was not refused" % (bad,))
            except dr.RehearsalError:
                check("cmp.malformed-refused", True)


# ---------------------------------------------------------------------------
# 2. Candidate identity validation
# ---------------------------------------------------------------------------

def test_identity_validation():
    section("candidate identity validation")
    exe = make_exe_bytes(64)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_STORED)])
    good = make_identity("1.2.1", exe, zb)
    check("ident.valid-full", dr.validate_candidate_identity(good) == [])
    historical = make_identity("1.2.0", exe)
    check("ident.valid-historical-no-zip",
          dr.validate_candidate_identity(historical) == [])

    def violates(obj, label):
        errs = dr.validate_candidate_identity(obj)
        check("ident.violation." + label, len(errs) > 0,
              "expected a violation, got none")

    bad_cases = {
        "unknown-field": dict(good, secret="x"),
        "wrong-application": dict(good, application="Other App"),
        "missing-application": {k: v for k, v in good.items() if k != "application"},
        "bad-version": dict(good, version="1.2"),
        "bad-version-four": dict(good, version="1.2.3.4"),
        "wrong-exe-name": dict(good, exeFileName="abdiskanalyzer.exe"),
        "uppercase-exe-sha": dict(good, exeSha256=good["exeSha256"].upper()),
        "short-exe-sha": dict(good, exeSha256=good["exeSha256"][:63]),
        "exe-size-zero": dict(good, exeSize=0),
        "exe-size-bool": dict(good, exeSize=True),
        "exe-size-float": dict(good, exeSize=4096.0),
        "zip-sha-only": {k: v for k, v in good.items() if k != "zipSize"},
        "zip-size-only": {k: v for k, v in good.items() if k != "zipSha256"},
        "bad-zip-sha": dict(good, zipSha256="c" * 63),
        "bad-zip-name": dict(good, zipFileName="ABDiskAnalyzer-1.2.1-win-x86.zip"),
        "mismatched-zip-name-version": dict(good, version="1.2.2"),
    }
    for label, obj in bad_cases.items():
        violates(obj, label)

    # Non-dict and exotic inputs must be REFUSED, never raised.
    for junk in (None, [], "string", 42, [good]):
        try:
            errs = dr.validate_candidate_identity(junk)
            check("ident.junk-refused", len(errs) > 0)
        except Exception:
            check("ident.junk-refused", False, traceback.format_exc())


# ---------------------------------------------------------------------------
# 3. Planning matrix
# ---------------------------------------------------------------------------

def test_plan_matrix():
    section("planning matrix")
    exe_old = make_exe_bytes(4096, seed=1)
    exe_new = make_exe_bytes(4097, seed=2)
    zb_old = build_zip_bytes([(EXE_NAME, exe_old, zipfile.ZIP_STORED)])
    zb_new = build_zip_bytes([(EXE_NAME, exe_new, zipfile.ZIP_STORED)])

    base = make_identity("1.2.0", exe_old)
    cand_up = make_identity("1.2.1", exe_new, zb_new)
    cand_down = make_identity("1.1.9", exe_old)
    cand_same_exe_diff = make_identity("1.2.0", exe_new)
    cand_same_meta = make_identity("1.2.0", exe_old, zb_new)
    cand_identical = make_identity("1.2.0", exe_old)

    p = dr.plan_rehearsal(cand_up, base)
    check("plan.upgrade-allowed", p["decision"] == dr.DECISION_ALLOW)
    check("plan.upgrade-compare", p["versionCompare"] == 1)
    check("plan.upgrade-zip-required", p["zipStatus"] == "required")

    p = dr.plan_rehearsal(cand_down, base)
    check("plan.downgrade-refused", p["decision"] == dr.DECISION_REFUSE)
    check("plan.downgrade-reason", dr.R_DOWNAGE in p["reasons"])

    p = dr.plan_rehearsal(cand_same_exe_diff, base)
    check("plan.same-version-exe-refused", p["decision"] == dr.DECISION_REFUSE)
    check("plan.same-version-exe-reason", dr.R_SAME_VERSION_EXE in p["reasons"])

    p = dr.plan_rehearsal(cand_same_meta, base)
    check("plan.same-version-meta-refused", p["decision"] == dr.DECISION_REFUSE)
    check("plan.same-version-meta-reason", dr.R_SAME_VERSION_META in p["reasons"])

    p = dr.plan_rehearsal(cand_identical, base)
    check("plan.identical-redeployment-allowed",
          p["decision"] == dr.DECISION_ALLOW, json.dumps(p))

    # First install: no baseline at all.
    p = dr.plan_rehearsal(cand_up, None)
    check("plan.first-install-allowed", p["decision"] == dr.DECISION_ALLOW)
    check("plan.first-install-compare-none", p["versionCompare"] is None)

    # Historical candidate without ZIP metadata against a historical baseline:
    # fully usable, ZIP status recorded as ABSENT (never fabricated).
    hist_base = make_identity("1.2.0", exe_old)
    hist_cand = make_identity("1.2.1", exe_new)
    p = dr.plan_rehearsal(hist_cand, hist_base)
    check("plan.historical-allowed", p["decision"] == dr.DECISION_ALLOW)
    check("plan.historical-zip-absent", p["zipStatus"] == "absent")

    # Malformed candidate or baseline always refuses, never crashes.
    # (None is NOT junk for the baseline: it means first-install and is legal.)
    for junk in (None, [], "x", 7, {}, {"version": "1.2.1"}):
        p = dr.plan_rehearsal(junk, base)
        check("plan.junk-candidate-refused", p["decision"] == dr.DECISION_REFUSE)
    for junk in ([], "x", 7, {}, {"version": "1.2.1"}):
        p = dr.plan_rehearsal(cand_up, junk)
        check("plan.junk-baseline-refused", p["decision"] == dr.DECISION_REFUSE)

    # Zip pair rule inside planning: sha without size must refuse.
    broken = make_identity("1.2.1", exe_new)
    broken["zipSha256"] = "d" * 64
    p = dr.plan_rehearsal(broken, base)
    check("plan.zip-pair-refused", p["decision"] == dr.DECISION_REFUSE)


# ---------------------------------------------------------------------------
# 4. Execution: happy paths
# ---------------------------------------------------------------------------

def test_execute_with_zip():
    section("execute: candidate with authenticated ZIP")
    root = make_env()
    try:
        exe_old = make_exe_bytes(4096, seed=1)
        exe_new = make_exe_bytes(4097, seed=2)
        zb_old = build_zip_bytes([(EXE_NAME, exe_old, zipfile.ZIP_STORED)])
        zb_new = build_zip_bytes([(EXE_NAME, exe_new, zipfile.ZIP_STORED)])
        base = make_identity("1.2.0", exe_old)
        cand = make_identity("1.2.1", exe_new, zb_new)
        plan = dr.plan_rehearsal(cand, base)
        check("exec.zip.plan-allowed", plan["decision"] == dr.DECISION_ALLOW)

        seed_installed(root, exe_old)
        exe_path = os.path.join(root, "..", "candidate-1.2.1.exe")
        exe_path = os.path.abspath(exe_path)
        zip_path = os.path.abspath(exe_path + ".zip")
        write_bytes(exe_path, exe_new)
        write_bytes(zip_path, zb_new)
        try:
            report = dr.execute_rehearsal(
                root, cand, base, plan,
                exe_src=exe_path, zip_path=zip_path)
        finally:
            for pth in (exe_path, zip_path):
                if os.path.exists(pth):
                    os.remove(pth)
        check("exec.zip.overall-pass", report["overall"] == "PASS")
        check("exec.zip.all-stages", report["stages"] == list(dr.STAGES))
        st = load_state(root)
        check("exec.zip.state-identity", st["candidateSha256"] == candidate_sha(cand))
        check("exec.zip.state-baseline", st["baseline"] == base)
        check("exec.zip.state-complete",
              st["completedStages"] == list(dr.STAGES))
        # Rollback exercise: the target must hold the BASELINE exe again.
        restored = read_bytes(os.path.join(root, "target", EXE_NAME))
        check("exec.zip.restored-baseline", restored == exe_old)
        # The verified ZIP was deployed under the canonical name before rollback;
        # after rollback the target holds only the restored baseline files.
        check("exec.zip.target-contents",
              sorted(os.listdir(os.path.join(root, "target"))) == [EXE_NAME])
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_execute_without_zip():
    section("execute: historical candidate without ZIP metadata")
    root = make_env()
    try:
        exe_old = make_exe_bytes(4096, seed=1)
        exe_new = make_exe_bytes(4097, seed=2)
        base = make_identity("1.2.0", exe_old)
        cand = make_identity("1.2.1", exe_new)
        plan = dr.plan_rehearsal(cand, base)
        check("exec.nozip.plan-allowed", plan["decision"] == dr.DECISION_ALLOW)
        check("exec.nozip.zip-absent", plan["zipStatus"] == "absent")

        seed_installed(root, exe_old)
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-nozip.exe"))
        write_bytes(exe_path, exe_new)
        try:
            report = dr.execute_rehearsal(root, cand, base, plan, exe_src=exe_path)
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)
        check("exec.nozip.overall-pass", report["overall"] == "PASS")
        check("exec.nozip.all-stages", report["stages"] == list(dr.STAGES))
        restored = read_bytes(os.path.join(root, "target", EXE_NAME))
        check("exec.nozip.restored-baseline", restored == exe_old)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_execute_first_install():
    section("execute: first-install rehearsal (no baseline)")
    root = make_env()
    try:
        exe_new = make_exe_bytes(4097, seed=2)
        cand = make_identity("1.2.1", exe_new)
        plan = dr.plan_rehearsal(cand, None)
        check("exec.first.plan-allowed", plan["decision"] == dr.DECISION_ALLOW)

        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-first.exe"))
        write_bytes(exe_path, exe_new)
        try:
            report = dr.execute_rehearsal(root, cand, None, plan, exe_src=exe_path)
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)
        check("exec.first.overall-pass", report["overall"] == "PASS")
        st = load_state(root)
        check("exec.first.state-baseline-null", st["baseline"] is None)
        # Correct restored state of a first-install rehearsal: nothing installed.
        target = os.path.join(root, "target")
        check("exec.first.target-empty-after-rollback", os.listdir(target) == [])
    finally:
        shutil.rmtree(root, ignore_errors=True)


# ---------------------------------------------------------------------------
# 5. Execution: refusals and fail-closed behaviour
# ---------------------------------------------------------------------------

def test_refused_plan_never_deploys():
    section("execution: refused plan deploys nothing")
    root = make_env()
    try:
        exe_old = make_exe_bytes(4096, seed=1)
        exe_new = make_exe_bytes(4097, seed=2)
        base = make_identity("1.2.0", exe_old)
        cand = make_identity("1.1.9", exe_old)  # downgrade
        plan = dr.plan_rehearsal(cand, base)
        check("refuse.plan-is-refused", plan["decision"] == dr.DECISION_REFUSE)
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-down.exe"))
        write_bytes(exe_path, exe_old)
        try:
            try:
                dr.execute_rehearsal(root, cand, base, plan, exe_src=exe_path)
                check("refuse.execute-raised", False, "refused plan did not raise")
            except dr.RehearsalError:
                check("refuse.execute-raised", True)
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)
        # Nothing was created inside the root.
        check("refuse.root-untouched", os.listdir(root) == [])
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_zip_metadata_requires_zip_bytes():
    section("execution: ZIP identity without ZIP bytes fails closed")
    root = make_env()
    try:
        exe_new = make_exe_bytes(4097, seed=2)
        zb = build_zip_bytes([(EXE_NAME, exe_new, zipfile.ZIP_STORED)])
        cand = make_identity("1.2.1", exe_new, zb)
        plan = dr.plan_rehearsal(cand, None)
        check("zipbytes.plan-allowed", plan["decision"] == dr.DECISION_ALLOW)
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-zb.exe"))
        write_bytes(exe_path, exe_new)
        try:
            try:
                dr.execute_rehearsal(root, cand, None, plan, exe_src=exe_path)
                check("zipbytes.raised", False, "missing ZIP bytes was not refused")
            except dr.RehearsalError as exc:
                check("zipbytes.raised", "ZIP metadata" in str(exc))
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_corrupt_zip_bytes_refused():
    section("execution: modified ZIP bytes fail authentication")
    root = make_env()
    try:
        exe_new = make_exe_bytes(4097, seed=2)
        zb = build_zip_bytes([(EXE_NAME, exe_new, zipfile.ZIP_STORED)])
        cand = make_identity("1.2.1", exe_new, zb)
        plan = dr.plan_rehearsal(cand, None)
        seed_installed(root, make_exe_bytes(128, seed=9))
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-cz.exe"))
        write_bytes(exe_path, exe_new)
        zip_path = os.path.abspath(exe_path + ".zip")
        # One byte flipped in the archive: the authenticated hash no longer matches.
        corrupt = bytearray(zb)
        corrupt[len(corrupt) // 2] ^= 0x01
        write_bytes(zip_path, bytes(corrupt))
        try:
            try:
                dr.execute_rehearsal(root, cand, None, plan,
                                     exe_src=exe_path, zip_path=zip_path)
                check("corruptzip.raised", False,
                      "corrupt ZIP was not refused")
            except dr.RehearsalError as exc:
                check("corruptzip.raised", dr.R_ZIP_BYTES_FAILED in str(exc))
        finally:
            for pth in (exe_path, zip_path):
                if os.path.exists(pth):
                    os.remove(pth)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_wrong_embedded_exe_refused():
    section("execution: ZIP embedding the wrong EXE fails")
    root = make_env()
    try:
        exe_new = make_exe_bytes(4097, seed=2)
        exe_impostor = make_exe_bytes(4097, seed=3)
        zb = build_zip_bytes([(EXE_NAME, exe_impostor, zipfile.ZIP_STORED)])
        # The identity authenticates exe_new; the ZIP embeds a different EXE.
        cand = make_identity("1.2.1", exe_new)
        cand["zipSha256"] = sha_hex(zb)
        cand["zipSize"] = len(zb)
        cand["zipFileName"] = "ABDiskAnalyzer-1.2.1-win-x64.zip"
        plan = dr.plan_rehearsal(cand, None)
        check("wrongexe.plan-allowed", plan["decision"] == dr.DECISION_ALLOW)
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-we.exe"))
        write_bytes(exe_path, exe_new)
        zip_path = os.path.abspath(exe_path + ".zip")
        write_bytes(zip_path, zb)
        try:
            try:
                dr.execute_rehearsal(root, cand, None, plan,
                                     exe_src=exe_path, zip_path=zip_path)
                check("wrongexe.raised", False,
                      "ZIP with wrong embedded EXE was not refused")
            except dr.RehearsalError as exc:
                check("wrongexe.raised", dr.R_ZIP_BYTES_FAILED in str(exc))
        finally:
            for pth in (exe_path, zip_path):
                if os.path.exists(pth):
                    os.remove(pth)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_baseline_mismatch_refused():
    section("execution: declared baseline must match the installed state")
    root = make_env()
    try:
        exe_old = make_exe_bytes(4096, seed=1)
        exe_other = make_exe_bytes(4096, seed=5)
        exe_new = make_exe_bytes(4097, seed=2)
        base = make_identity("1.2.0", exe_old)
        cand = make_identity("1.2.1", exe_new)
        plan = dr.plan_rehearsal(cand, base)

        # (a) Installed state does not match the declared baseline identity.
        seed_installed(root, exe_other)
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-bm.exe"))
        write_bytes(exe_path, exe_new)
        try:
            try:
                dr.execute_rehearsal(root, cand, base, plan, exe_src=exe_path)
                check("baseline.mismatch-raised", False,
                      "mismatched installed state was not refused")
            except dr.RehearsalError as exc:
                check("baseline.mismatch-raised", dr.R_BASELINE_MISMATCH in str(exc))
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)

        # (b) A baseline is declared but nothing is installed at all.
        root2 = make_env()
        try:
            exe_path2 = os.path.abspath(os.path.join(root2, "..", "candidate-bm2.exe"))
            write_bytes(exe_path2, exe_new)
            try:
                try:
                    dr.execute_rehearsal(root2, cand, base, plan, exe_src=exe_path2)
                    check("baseline.absent-raised", False,
                          "declared baseline with no installed state was not refused")
                except dr.RehearsalError as exc:
                    check("baseline.absent-raised",
                          dr.R_BASELINE_MISMATCH in str(exc))
            finally:
                if os.path.exists(exe_path2):
                    os.remove(exe_path2)
        finally:
            shutil.rmtree(root2, ignore_errors=True)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_exe_size_cap_enforced():
    section("execution: candidate EXE size cap")
    root = make_env()
    try:
        exe_new = make_exe_bytes(4097, seed=2)
        cand = make_identity("1.2.1", exe_new)
        plan = dr.plan_rehearsal(cand, None)
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-cap.exe"))
        write_bytes(exe_path, exe_new)
        try:
            try:
                dr.execute_rehearsal(root, cand, None, plan,
                                     exe_src=exe_path, max_entry_bytes=64)
                check("cap.raised", False, "oversized EXE was not refused")
            except dr.RehearsalError as exc:
                check("cap.raised", "size cap" in str(exc))
            # Zero/negative caps are rejected up front.
            for cap in (0, -1):
                try:
                    dr.execute_rehearsal(root, cand, None, plan,
                                         exe_src=exe_path, max_entry_bytes=cap)
                    check("cap.zero-refused", False, "non-positive cap accepted")
                except dr.RehearsalError:
                    check("cap.zero-refused", True)
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_missing_root_and_missing_exe():
    section("execution: infrastructure refusals")
    root = make_env()
    try:
        exe_new = make_exe_bytes(64, seed=2)
        cand = make_identity("1.2.1", exe_new)
        plan = dr.plan_rehearsal(cand, None)
        # A root that does not exist is refused.
        try:
            dr.execute_rehearsal(os.path.join(root, "no-such-root"),
                                 cand, None, plan, exe_src="unused")
            check("infra.missing-root-raised", False)
        except dr.RehearsalError:
            check("infra.missing-root-raised", True)
        # A missing EXE source is refused.
        try:
            dr.execute_rehearsal(root, cand, None, plan,
                                 exe_src=os.path.join(root, "no-such-exe"))
            check("infra.missing-exe-raised", False)
        except dr.RehearsalError:
            check("infra.missing-exe-raised", True)
    finally:
        shutil.rmtree(root, ignore_errors=True)


def test_symlink_exe_refused():
    section("execution: symlinked candidate EXE refused")
    root = make_env()
    try:
        exe_new = make_exe_bytes(64, seed=2)
        cand = make_identity("1.2.1", exe_new)
        plan = dr.plan_rehearsal(cand, None)
        real = os.path.join(root, "real-exe")
        write_bytes(real, exe_new)
        link = os.path.join(root, "link-exe")
        try:
            os.symlink(real, link)
        except (OSError, NotImplementedError, AttributeError) as exc:
            skip("symlink.exe", "platform cannot create symlinks: %s" % exc)
            return
        try:
            try:
                dr.execute_rehearsal(root, cand, None, plan, exe_src=link)
                check("symlink.exe-refused", False,
                      "symlinked EXE was accepted")
            except dr.RehearsalError:
                check("symlink.exe-refused", True)
        finally:
            try:
                os.remove(link)
            except OSError:
                pass
    finally:
        shutil.rmtree(root, ignore_errors=True)


# ---------------------------------------------------------------------------
# 6. Interruption recovery and forged state
# ---------------------------------------------------------------------------

def test_resume_and_drift():
    section("interruption recovery and forged state")
    exe_old = make_exe_bytes(4096, seed=1)
    exe_new = make_exe_bytes(4097, seed=2)
    base = make_identity("1.2.0", exe_old)
    cand = make_identity("1.2.1", exe_new)

    # (a) A completed rehearsal re-runs idempotently with the same identity.
    root = make_env()
    try:
        seed_installed(root, exe_old)
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-rs.exe"))
        write_bytes(exe_path, exe_new)
        try:
            report1 = dr.execute_rehearsal(
                root, cand, base, dr.plan_rehearsal(cand, base), exe_src=exe_path)
            check("resume.first-pass", report1["overall"] == "PASS")
            report2 = dr.execute_rehearsal(
                root, cand, base, dr.plan_rehearsal(cand, base), exe_src=exe_path)
            check("resume.idempotent-pass", report2["overall"] == "PASS")
            check("resume.idempotent-stages", report2["stages"] == list(dr.STAGES))
            # Restored state is still the baseline, not the candidate.
            check("resume.restored-still-baseline",
                  read_bytes(os.path.join(root, "target", EXE_NAME)) == exe_old)
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)
    finally:
        shutil.rmtree(root, ignore_errors=True)

    # (b) Drifted candidate identity refuses to resume.
    root = make_env()
    try:
        seed_installed(root, exe_old)
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-dr.exe"))
        write_bytes(exe_path, exe_new)
        try:
            dr.execute_rehearsal(
                root, cand, base, dr.plan_rehearsal(cand, base), exe_src=exe_path)
            drifted = dict(cand, version="1.2.2")
            try:
                dr.execute_rehearsal(
                    root, drifted, base, dr.plan_rehearsal(drifted, base),
                    exe_src=exe_path)
                check("resume.drift-refused", False,
                      "drifted candidate resumed instead of refusing")
            except dr.RehearsalError as exc:
                check("resume.drift-refused", "identity drift" in str(exc))
            # Drifted baseline also refuses.
            drifted_base = make_identity("1.1.9", exe_old)
            try:
                dr.execute_rehearsal(
                    root, cand, drifted_base, dr.plan_rehearsal(cand, drifted_base),
                    exe_src=exe_path)
                check("resume.baseline-drift-refused", False)
            except dr.RehearsalError as exc:
                check("resume.baseline-drift-refused", "identity drift" in str(exc))
            # Baseline disappeared entirely.
            try:
                dr.execute_rehearsal(root, cand, None,
                                     dr.plan_rehearsal(cand, None), exe_src=exe_path)
                check("resume.baseline-vanished-refused", False)
            except dr.RehearsalError as exc:
                check("resume.baseline-vanished-refused", "identity drift" in str(exc))
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)
    finally:
        shutil.rmtree(root, ignore_errors=True)

    # (c) Forged / corrupt state fails closed. Each case seeds a hostile
    # state.json and requires the run to refuse rather than resume.
    forged_cases = [
        # Identity digest does not match the current request.
        ("forged-sha",
         json.dumps({"candidateSha256": "0" * 64,
                     "completedStages": []}).encode("utf-8"), base),
        # Identity matches, but the recorded baseline (None) disagrees with the
        # current request's baseline: "baseline disappeared" drift must refuse.
        ("forged-stages-baseline",
         json.dumps({"candidateSha256": candidate_sha(cand),
                     "completedStages": ["complete"],
                     "baseline": None}).encode("utf-8"), base),
        ("not-json", b"\x00\xff not json", base),
        ("not-object", b"[1, 2, 3]", base),
    ]
    for label, payload, req_baseline in forged_cases:
        root = make_env()
        try:
            seed_installed(root, exe_old)
            write_bytes(state_path(root), payload)
            exe_path = os.path.abspath(os.path.join(root, "..", "candidate-fg.exe"))
            write_bytes(exe_path, exe_new)
            try:
                dr.execute_rehearsal(
                    root, cand, req_baseline,
                    dr.plan_rehearsal(cand, req_baseline), exe_src=exe_path)
                check("state." + label, False,
                      "forged/corrupt state %s produced a PASS" % label)
            except dr.RehearsalError:
                check("state." + label, True)
            finally:
                if os.path.exists(exe_path):
                    os.remove(exe_path)
        finally:
            shutil.rmtree(root, ignore_errors=True)


def test_preexisting_backup_refused():
    section("execution: pre-existing backup is never overwritten")
    root = make_env()
    try:
        exe_new = make_exe_bytes(64, seed=2)
        cand = make_identity("1.2.1", exe_new)
        plan = dr.plan_rehearsal(cand, None)
        os.makedirs(os.path.join(root, "backup"))
        exe_path = os.path.abspath(os.path.join(root, "..", "candidate-bk.exe"))
        write_bytes(exe_path, exe_new)
        try:
            try:
                dr.execute_rehearsal(root, cand, None, plan, exe_src=exe_path)
                check("backup.preexisting-refused", False,
                      "pre-existing backup was overwritten")
            except dr.RehearsalError as exc:
                check("backup.preexisting-refused", "backup" in str(exc).lower())
        finally:
            if os.path.exists(exe_path):
                os.remove(exe_path)
    finally:
        shutil.rmtree(root, ignore_errors=True)


# ---------------------------------------------------------------------------
# 7. CLI contract
# ---------------------------------------------------------------------------

def cli(args):
    """Run the CLI main() capturing nothing; argparse errors raise SystemExit."""
    try:
        return dr.main(args)
    except SystemExit as exc:
        return int(exc.code)


def cli_files(root):
    """Write candidate/baseline/exe/zip fixture files OUTSIDE the root."""
    exe_new = make_exe_bytes(4097, seed=2)
    exe_old = make_exe_bytes(4096, seed=1)
    zb = build_zip_bytes([(EXE_NAME, exe_new, zipfile.ZIP_STORED)])
    cand = make_identity("1.2.1", exe_new, zb)
    base = make_identity("1.2.0", exe_old)
    cand_path = os.path.join(root, "candidate.json")
    base_path = os.path.join(root, "baseline.json")
    exe_path = os.path.join(root, "candidate.exe")
    zip_path = os.path.join(root, "candidate.zip")
    write_bytes(cand_path, json.dumps(cand).encode("utf-8"))
    write_bytes(base_path, json.dumps(base).encode("utf-8"))
    write_bytes(exe_path, exe_new)
    write_bytes(zip_path, zb)
    return cand, base, cand_path, base_path, exe_path, zip_path


def test_cli():
    section("CLI contract")
    work = make_env()
    try:
        rehearsal_root = os.path.join(work, "rehearsal")
        os.makedirs(rehearsal_root)
        exe_old = make_exe_bytes(4096, seed=1)
        cand, base, cand_path, base_path, exe_path, zip_path = cli_files(work)

        # (1) Full run against an installed baseline: exit 0, restoration verified.
        seed_installed(rehearsal_root, exe_old)
        rc = cli(["--root", rehearsal_root, "--candidate", cand_path,
                  "--baseline", base_path, "--candidate-exe", exe_path,
                  "--candidate-zip", zip_path])
        check("cli.full-run-exit0", rc == dr.EXIT_OK)
        st = load_state(rehearsal_root)
        check("cli.full-run-complete", st["completedStages"] == list(dr.STAGES))
        check("cli.full-run-restored",
              read_bytes(os.path.join(rehearsal_root, "target", EXE_NAME)) == exe_old)

        # (2) Refused plan in apply mode exits 1 and deploys nothing.
        root2 = os.path.join(work, "refuse")
        os.makedirs(root2)
        downgrade = make_identity("1.1.9", exe_old)
        dg_path = os.path.join(work, "downgrade.json")
        write_bytes(dg_path, json.dumps(downgrade).encode("utf-8"))
        rc = cli(["--root", root2, "--candidate", dg_path,
                  "--baseline", base_path, "--candidate-exe", exe_path,
                  "--candidate-zip", zip_path])
        check("cli.refuse-apply-exit1", rc == dr.EXIT_FAIL)
        check("cli.refuse-apply-nothing-written", os.listdir(root2) == [])

        # (3) Refused plan in plan-only mode exits 0 (honest verdict).
        rc = cli(["--root", root2, "--candidate", dg_path,
                  "--baseline", base_path, "--candidate-exe", exe_path,
                  "--plan-only"])
        check("cli.refuse-plan-only-exit0", rc == dr.EXIT_OK)

        # (4) Usage errors exit 2.
        rc = cli(["--candidate", cand_path])  # missing --root etc.
        check("cli.missing-required-args-exit2", rc == dr.EXIT_USAGE)
        rc = cli(["--root", rehearsal_root, "--candidate",
                  os.path.join(work, "does-not-exist.json"),
                  "--candidate-exe", exe_path])
        check("cli.missing-candidate-exit2", rc == dr.EXIT_USAGE)
        bad_path = os.path.join(work, "bad.json")
        write_bytes(bad_path, b"{not json")
        rc = cli(["--root", rehearsal_root, "--candidate", bad_path,
                  "--candidate-exe", exe_path])
        check("cli.corrupt-candidate-exit2", rc == dr.EXIT_USAGE)
        rc = cli(["--root", rehearsal_root, "--candidate", cand_path,
                  "--baseline", base_path, "--candidate-exe", exe_path,
                  "--max-exe-bytes", "0"])
        check("cli.zero-cap-exit2", rc == dr.EXIT_USAGE)
        rc = cli(["--root", rehearsal_root, "--candidate", cand_path,
                  "--baseline", base_path, "--candidate-exe", exe_path,
                  "--max-zip-bytes", "-5"])
        check("cli.negative-cap-exit2", rc == dr.EXIT_USAGE)

        # (5) Plan-only against a non-existent root succeeds without creating it.
        ghost = os.path.join(work, "ghost")
        rc = cli(["--root", ghost, "--candidate", cand_path,
                  "--baseline", base_path, "--candidate-exe", exe_path,
                  "--plan-only"])
        check("cli.plan-only-no-root-exit0", rc == dr.EXIT_OK)
        check("cli.plan-only-created-nothing", not os.path.exists(ghost))

        # (6) First-install rehearsal (no --baseline): exit 0.
        root3 = os.path.join(work, "first")
        os.makedirs(root3)
        rc = cli(["--root", root3, "--candidate", cand_path,
                  "--candidate-exe", exe_path, "--candidate-zip", zip_path])
        check("cli.first-install-exit0", rc == dr.EXIT_OK)
        st3 = load_state(root3)
        check("cli.first-install-baseline-null", st3["baseline"] is None)

        # (7) ZIP metadata in the identity but no --candidate-zip: fail closed.
        root4 = os.path.join(work, "nozipflag")
        os.makedirs(root4)
        rc = cli(["--root", root4, "--candidate", cand_path,
                  "--candidate-exe", exe_path])
        check("cli.zip-required-exit1", rc == dr.EXIT_FAIL)

        # (8) Corrupt ZIP against an authenticated identity: exit 1.
        root5 = os.path.join(work, "corruptzip")
        os.makedirs(root5)
        bad_zip = os.path.join(work, "corrupt.zip")
        write_bytes(bad_zip, b"PK\x03\x04 garbage")
        rc = cli(["--root", root5, "--candidate", cand_path,
                  "--candidate-exe", exe_path, "--candidate-zip", bad_zip])
        check("cli.corrupt-zip-exit1", rc == dr.EXIT_FAIL)

        # (9) Oversized candidate EXE (cap below the real size): fail closed.
        root6 = os.path.join(work, "oversize")
        os.makedirs(root6)
        rc = cli(["--root", root6, "--candidate", cand_path,
                  "--candidate-exe", exe_path, "--max-exe-bytes", "16"])
        check("cli.oversized-exe-exit1", rc == dr.EXIT_FAIL)

        # (10) Plan-only ALLOW prints a verdict and exits 0 (already covered by 5).
        # A baseline identity file that is itself malformed exits 2.
        bad_base = os.path.join(work, "bad-baseline.json")
        write_bytes(bad_base, json.dumps({"version": "nope"}).encode("utf-8"))
        rc = cli(["--root", work, "--candidate", cand_path,
                  "--baseline", bad_base, "--candidate-exe", exe_path,
                  "--plan-only"])
        check("cli.malformed-baseline-exit2", rc == dr.EXIT_USAGE)
    finally:
        shutil.rmtree(work, ignore_errors=True)


# ---------------------------------------------------------------------------
# 8. Confinement: the rehearsal writes only inside its root
# ---------------------------------------------------------------------------

def test_confinement():
    section("confinement: writes stay inside the root")
    parent = make_env()
    try:
        exe_old = make_exe_bytes(4096, seed=1)
        exe_new = make_exe_bytes(4097, seed=2)
        zb = build_zip_bytes([(EXE_NAME, exe_new, zipfile.ZIP_STORED)])
        base = make_identity("1.2.0", exe_old)
        cand = make_identity("1.2.1", exe_new, zb)
        root = os.path.join(parent, "rehearsal")
        os.makedirs(root)
        seed_installed(root, exe_old)
        exe_path = os.path.join(parent, "outside.exe")
        zip_path = os.path.join(parent, "outside.zip")
        write_bytes(exe_path, exe_new)
        write_bytes(zip_path, zb)
        # Snapshot AFTER the fixtures exist: the rehearsal must add nothing
        # outside its root beyond what the test itself created.
        before = set(os.listdir(parent))
        try:
            report = dr.execute_rehearsal(
                root, cand, base, dr.plan_rehearsal(cand, base),
                exe_src=exe_path, zip_path=zip_path)
            check("confinement.pass", report["overall"] == "PASS")
        finally:
            pass
        after = set(os.listdir(parent))
        new_entries = after - before
        check("confinement.no-strays",
              new_entries == set(), "unexpected entries outside the root: %r"
              % sorted(new_entries))
        # Everything the rehearsal produced lives under the root.
        found = []
        for dirpath, dirnames, filenames in os.walk(root):
            for name in filenames:
                found.append(os.path.relpath(os.path.join(dirpath, name), root))
        # The rehearsal now also produces a publication/ subtree (simulated
        # publication of the versioned EXE + portable ZIP). Accept either the
        # backup-seeded layout or the empty-baseline layout, each including the
        # publication files.
        pub_zip_name = "ABDiskAnalyzer-%s-win-x64.zip" % cand["version"]
        check("confinement.root-only-writes",
              sorted(found) == sorted(["state.json",
                                       os.path.join("target", EXE_NAME),
                                       os.path.join("backup", EXE_NAME),
                                       os.path.join("publication", EXE_NAME),
                                       os.path.join("publication", pub_zip_name)])
              or sorted(found) == sorted([
                  "state.json",
                  os.path.join("target", EXE_NAME),
                  os.path.join("publication", EXE_NAME),
                  os.path.join("publication", pub_zip_name)]),
              "unexpected layout under root: %r" % sorted(found))
    finally:
        shutil.rmtree(parent, ignore_errors=True)


# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

ALL_TESTS = [
    test_version_comparison,
    test_identity_validation,
    test_plan_matrix,
    test_execute_with_zip,
    test_execute_without_zip,
    test_execute_first_install,
    test_refused_plan_never_deploys,
    test_zip_metadata_requires_zip_bytes,
    test_corrupt_zip_bytes_refused,
    test_wrong_embedded_exe_refused,
    test_baseline_mismatch_refused,
    test_exe_size_cap_enforced,
    test_missing_root_and_missing_exe,
    test_symlink_exe_refused,
    test_resume_and_drift,
    test_preexisting_backup_refused,
    test_cli,
    test_confinement,
]


def main():
    for test in ALL_TESTS:
        try:
            test()
        except Exception:
            FAILURES.append("%s raised: %s" % (test.__name__,
                                               traceback.format_exc()))
            print("ERROR %s\n%s" % (test.__name__, traceback.format_exc()))
    total = PASS_COUNT + len(FAILURES)
    print()
    print("deployment rehearsal suite: %d passed / %d failed"
          % (PASS_COUNT, len(FAILURES)))
    if SKIPPED:
        print("skipped: %s" % "; ".join(SKIPPED))
    if FAILURES:
        print("FAILURES:")
        for failure in FAILURES:
            print("  - %s" % failure)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())