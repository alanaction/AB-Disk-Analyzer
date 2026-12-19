"""ab_deployment_rehearsal.py - ZIP-aware deployment rehearsal for AB Disk
Analyzer (Step 69B.2).

DEPLOYMENT REHEARSAL, ISOLATED BY DESIGN
-----------------------------------------
This module rehearses a portable release (EXE + optional ZIP) inside an
operator-chosen PROTECTED TEMPORARY ROOT and performs a SIMULATED deployment
with a rollback exercise and restored-hash comparison. It never touches a
production location, never performs a live publication, never elevates, never
changes permissions outside the root it is given, and never executes any
content supplied through staging. The production rehearsal script
(rehearse-disk-analyzer.py, /opt/abservers/scripts/) is NOT in this
repository and its contents are deliberately NOT invented here; this component
is the version-controlled, testable reference implementation of the rehearsal
STAGES required by Step 69B.2 (INSTALLATION-PLAN.md section 13.4) and the
piece the future production integration may delegate to.

PROTECTIONS IMPLEMENTED (all fail closed)
-----------------------------------------
1. Baseline capture - the pre-rehearsal installed state is captured and
   re-verified by hashing BEFORE anything is simulated.
2. Downgrade block - a candidate older than the baseline is refused.
3. Same-version EXE replacement block - same version with a different EXE
   identity is refused.
4. Same-version metadata change block - same version with any other identity
   change (ZIP pairing, sizes, application) is refused.
5. ZIP authentication - when the candidate carries ZIP metadata, the ZIP bytes
   are verified through ab_zip_verify BEFORE the rehearsal proceeds; a
   candidate without ZIP metadata (the historical v1.2.0 generation) remains
   a fully usable baseline/candidate - ZIP checks are recorded as ABSENT,
   never fabricated as passing.
6. Simulated deployment, rollback exercise and restored-hash comparison -
   every stage records evidence; the restoration check compares the restored
   files against the CAPTURED baseline hashes, never against trust.

INTERRUPTION RECOVERY
---------------------
Progress is tracked in <root>/state.json, forward-only. A resumed run
re-verifies every recorded identity against the current request; drifted or
forged state fails closed rather than resuming. A stage is never recorded
complete without its evidence being re-checkable.

EXIT CODES (CLI)
----------------
0  rehearsal completed (allowed plan fully executed and restoration verified)
   or a plan-only run produced a verdict (ALLOW or REFUSE both exit 0 for
   plan-only; a REFUSED --apply run exits 1).
1  rehearsal failure, refused apply, or infrastructure failure. Fail closed:
   a non-zero exit NEVER means success.
2  usage error.

This module is a LIBRARY + CLI. It performs no networking.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
from typing import Any, Dict, List, Optional, Tuple

# Bootstrap sibling imports (see ab_disk_results_process.py for rationale).
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import ab_server_contract as contract
import ab_zip_verify as zv

EXIT_OK = 0
EXIT_FAIL = 1
EXIT_USAGE = 2

# Stage order is FORWARD-ONLY; a stage may never regress.
STAGES = (
    "baseline-captured",
    "backup-created",
    "deployment-simulated",
    "deployment-verified",
    "rollback-exercised",
    "restoration-verified",
    "complete",
)

DECISION_ALLOW = "ALLOW"
DECISION_REFUSE = "REFUSE"

# Refusal reason codes (stable, machine-readable). Identity/structure problems
# are reported as human-readable violation messages from
# validate_candidate_identity; these codes cover the version-based decisions
# and the two hard fail-closed infrastructure refusals.
R_DOWNAGE = "downgrade-refused"
R_SAME_VERSION_EXE = "same-version-exe-replacement"
R_SAME_VERSION_META = "same-version-metadata-change"
R_ZIP_BYTES_FAILED = "zip-bytes-verification-failed"
R_BASELINE_MISMATCH = "baseline-identity-mismatch"


class RehearsalError(RuntimeError):
    """Infrastructure / fail-closed error. Untrusted candidate content is
    never an exception source here - it produces a REFUSE decision."""


def _is_version(value: Any) -> bool:
    return isinstance(value, str) and contract.VERSION_RE.match(value) is not None


def _segments(version: str) -> Tuple[int, ...]:
    return tuple(int(p) for p in version.split("."))


def compare_versions(a: str, b: str) -> int:
    """Numeric per-segment comparison of two strict 3-component versions.

    Malformed input FAILS CLOSED (RehearsalError) - it is never coerced.
    """
    if not _is_version(a) or not _is_version(b):
        raise RehearsalError("compare_versions: malformed version input")
    sa, sb = _segments(a), _segments(b)
    n = max(len(sa), len(sb))
    sa = sa + (0,) * (n - len(sa))
    sb = sb + (0,) * (n - len(sb))
    if sa < sb:
        return -1
    if sa > sb:
        return 1
    return 0


def _is_sha256(value: Any) -> bool:
    return isinstance(value, str) and len(value) == 64 and all(
        c in "0123456789abcdef" for c in value)


def _is_positive_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def validate_candidate_identity(obj: Any) -> List[str]:
    """Strict validation of a candidate identity object. Returns violations
    (empty = valid). Never raises on malformed structure."""
    errors: List[str] = []
    if not isinstance(obj, dict):
        return ["candidate identity is not a JSON object"]
    allowed = {"application", "version", "exeFileName", "exeSha256",
               "exeSize", "zipSha256", "zipSize", "zipFileName"}
    unknown = sorted(set(obj) - allowed)
    if unknown:
        errors.append("unknown identity fields: %s" % ", ".join(unknown))
    if obj.get("application") != contract.APPLICATION:
        errors.append("application mismatch")
    if not _is_version(obj.get("version")):
        errors.append("version is not a strict 3-component semantic version")
    if obj.get("exeFileName") != "ABDiskAnalyzer.exe":
        errors.append("exeFileName must be ABDiskAnalyzer.exe")
    if not _is_sha256(obj.get("exeSha256")):
        errors.append("exeSha256 must be 64 lowercase hex characters")
    if not _is_positive_int(obj.get("exeSize")):
        errors.append("exeSize must be a positive integer")
    has_zip_sha = "zipSha256" in obj and obj["zipSha256"] is not None
    has_zip_size = "zipSize" in obj and obj["zipSize"] is not None
    if has_zip_sha != has_zip_size:
        errors.append("zipSha256/zipSize must appear together (pair rule)")
    elif has_zip_sha:
        if not _is_sha256(obj["zipSha256"]):
            errors.append("zipSha256 must be 64 lowercase hex characters")
        if not _is_positive_int(obj["zipSize"]):
            errors.append("zipSize must be a positive integer")
        if obj.get("zipFileName") != "ABDiskAnalyzer-%s-win-x64.zip" % obj.get("version"):
            errors.append("zipFileName must be the canonical portable ZIP name")
    return errors


def plan_rehearsal(candidate: Dict[str, Any],
                    baseline: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """Decide whether a candidate may be rehearsed against a baseline.

    Returns {"decision": ALLOW|REFUSE, "reasons": [...], "zipStatus": ...,
    "versionCompare": ...}. Fails closed on every ambiguity; a malformed
    candidate or baseline is always a REFUSE, never a crash and never an
    ALLOW.
    """
    reasons: List[str] = []
    candidate_errors = validate_candidate_identity(candidate)
    if candidate_errors:
        return {"decision": DECISION_REFUSE,
                "reasons": ["candidate identity: " + e for e in candidate_errors],
                "zipStatus": "not-evaluated", "versionCompare": None}
    if baseline is not None:
        baseline_errors = validate_candidate_identity(baseline)
        if baseline_errors:
            return {"decision": DECISION_REFUSE,
                    "reasons": ["baseline identity: " + e for e in baseline_errors],
                    "zipStatus": "not-evaluated", "versionCompare": None}

    version_compare = compare_versions(candidate["version"], baseline["version"]) \
        if baseline is not None else None

    # Protection 2: downgrade block.
    if baseline is not None and version_compare < 0:
        reasons.append(R_DOWNAGE)
    # Protections 3 + 4: same-version replacement / metadata change.
    if baseline is not None and version_compare == 0:
        exe_differs = candidate["exeSha256"] != baseline["exeSha256"] or \
            candidate["exeSize"] != baseline["exeSize"]
        other_differs = (candidate.get("zipSha256") != baseline.get("zipSha256")
                         or candidate.get("zipSize") != baseline.get("zipSize")
                         or candidate.get("zipFileName") != baseline.get("zipFileName"))
        if exe_differs:
            reasons.append(R_SAME_VERSION_EXE)
        elif other_differs:
            reasons.append(R_SAME_VERSION_META)
        # Byte-identical same-version redeployment is a no-op, not a
        # replacement; it is allowed and recorded as such.

    # Protection 5: ZIP authentication is decided by the CALLER when the ZIP
    # bytes are available; the plan records the expectation.
    zip_status = "absent" if candidate.get("zipSha256") is None else "required"

    decision = DECISION_REFUSE if reasons else DECISION_ALLOW
    return {"decision": decision, "reasons": reasons,
            "zipStatus": zip_status, "versionCompare": version_compare}


def _atomic_write_json(path: str, obj: Dict[str, Any]) -> None:
    tmp = path + ".tmp-%d" % os.getpid()
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(obj, handle, sort_keys=True, indent=1)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, path)


def _file_identity(path: str) -> Dict[str, Any]:
    """Hash + size of a regular file (symlinks refused)."""
    if os.path.islink(path):
        raise RehearsalError("refusing symlink: %s" % path)
    if not os.path.isfile(path):
        raise RehearsalError("missing file: %s" % path)
    return {"sha256": contract.file_sha256(path),
            "size": os.path.getsize(path)}


def _read_state(state_path: str) -> Optional[Dict[str, Any]]:
    if not os.path.exists(state_path):
        return None
    try:
        with open(state_path, "r", encoding="utf-8") as handle:
            obj = json.load(handle)
    except (ValueError, OSError) as exc:
        raise RehearsalError("rehearsal state is unreadable/malformed: %s" % exc)
    if not isinstance(obj, dict):
        raise RehearsalError("rehearsal state is not a JSON object")
    return obj


def _assert_state_matches(state: Dict[str, Any],
                          candidate: Dict[str, Any],
                          baseline: Optional[Dict[str, Any]]) -> None:
    """Resume safety: a recorded state whose identity differs from the current
    request fails closed - it is never trusted and never resumed."""
    if state.get("candidateSha256") != hashlib.sha256(
            json.dumps(candidate, sort_keys=True).encode("utf-8")).hexdigest():
        raise RehearsalError("state identity drift: candidate changed since the "
                             "interrupted rehearsal started - refusing to resume")
    recorded_baseline = state.get("baseline")
    if baseline is None and recorded_baseline is not None:
        raise RehearsalError("state identity drift: baseline disappeared since "
                             "the interrupted rehearsal started")
    if baseline is not None and recorded_baseline != baseline:
        raise RehearsalError("state identity drift: baseline changed since the "
                             "interrupted rehearsal started")


DEFAULT_MAX_ZIP_BYTES = 256 * 1024 * 1024
DEFAULT_MAX_ENTRY_BYTES = 512 * 1024 * 1024


def execute_rehearsal(root: str, candidate: Dict[str, Any],
                      baseline: Optional[Dict[str, Any]],
                      plan: Dict[str, Any], *,
                      exe_src: str,
                      zip_path: Optional[str] = None,
                      zip_expected: Optional[Any] = None,
                      max_zip_bytes: int = DEFAULT_MAX_ZIP_BYTES,
                      max_entry_bytes: int = DEFAULT_MAX_ENTRY_BYTES) -> Dict[str, Any]:
    """Run the full simulated rehearsal inside `root`.

    `root` must be an existing directory and is the ONLY location this
    function writes to. `exe_src` is the path to the candidate EXE bytes
    (read with a hard size cap; symlinks refused). Stages proceed forward-only
    with evidence recorded in <root>/state.json; an interrupted rehearsal
    resumes only when the recorded identity still matches the current request
    exactly.

    A REFUSED plan never deploys anything: execute_rehearsal raises
    RehearsalError before touching the target area.
    """
    if plan.get("decision") != DECISION_ALLOW:
        raise RehearsalError("refused plan cannot be executed: %s"
                             % ", ".join(plan.get("reasons") or ["no reasons"]))
    if not os.path.isdir(root):
        raise RehearsalError("rehearsal root does not exist: %s" % root)
    if max_zip_bytes <= 0 or max_entry_bytes <= 0:
        raise RehearsalError("decompression bounds must be positive")
    if candidate.get("zipSha256") is not None and zip_path is None:
        # Fail closed: an identity that carries authenticated ZIP metadata MUST
        # be accompanied by the ZIP bytes; the verification is never skipped.
        raise RehearsalError("candidate carries ZIP metadata but no ZIP bytes "
                             "were supplied - refusing to skip authentication")
    root = os.path.abspath(root)
    state_path = os.path.join(root, "state.json")
    target_dir = os.path.join(root, "target")
    backup_dir = os.path.join(root, "backup")
    # ab_zip_verify requires the staged archive's basename to equal the
    # authenticated ZIP filename, so the copy uses the canonical name.
    canonical_zip_name = None
    if candidate.get("zipSha256") is not None:
        canonical_zip_name = "ABDiskAnalyzer-%s-win-x64.zip" % candidate["version"]

    state = _read_state(state_path)
    if state is not None:
        _assert_state_matches(state, candidate, baseline)
        completed = [s for s in state.get("completedStages", []) if s in STAGES]
    else:
        completed = []

    def mark(stage: str, evidence: Dict[str, Any]) -> None:
        if stage in completed:
            return
        completed.append(stage)
        _atomic_write_json(state_path, {
            "candidateSha256": hashlib.sha256(
                json.dumps(candidate, sort_keys=True).encode("utf-8")).hexdigest(),
            "baseline": baseline,
            "completedStages": [s for s in STAGES if s in completed],
            "lastEvidence": evidence,
            "updatedUtc": contract.utc_now_stamp(),
        })

    report: Dict[str, Any] = {"stages": [], "checks": [], "overall": "FAIL"}

    # Stage 1: baseline capture (re-verified by hashing, never trusted).
    if "baseline-captured" not in completed:
        captured: Dict[str, Any] = {"present": False}
        installed_exe = os.path.join(target_dir, "ABDiskAnalyzer.exe")
        if os.path.exists(installed_exe):
            ident = _file_identity(installed_exe)
            captured = {"present": True, "exeSha256": ident["sha256"],
                        "exeSize": ident["size"]}
            if baseline is not None:
                if (captured["exeSha256"] != baseline.get("exeSha256")
                        or captured["exeSize"] != baseline.get("exeSize")):
                    raise RehearsalError(R_BASELINE_MISMATCH +
                                         ": installed state does not match the "
                                         "declared baseline identity")
        elif baseline is not None:
            raise RehearsalError(R_BASELINE_MISMATCH +
                                 ": a baseline identity was declared but no "
                                 "installed state exists in the target area")
        mark("baseline-captured", captured)
        report["checks"].append({"name": "baseline-captured", "status": "PASS",
                                 "detail": json.dumps(captured, sort_keys=True)})

    # Stage 2: backup of the current target state (rollback exercise needs it).
    if "backup-created" not in completed:
        if os.path.exists(backup_dir):
            raise RehearsalError("backup directory already exists from an "
                                 "earlier rehearsal - refusing to overwrite; "
                                 "clean the root or complete the rehearsal")
        os.makedirs(backup_dir)
        if os.path.isdir(target_dir) and os.listdir(target_dir):
            for name in sorted(os.listdir(target_dir)):
                src = os.path.join(target_dir, name)
                dst = os.path.join(backup_dir, name)
                if os.path.isfile(src) and not os.path.islink(src):
                    with open(src, "rb") as sh, open(dst, "wb") as dh:
                        dh.write(sh.read())
        mark("backup-created", {"backupEntries": sorted(os.listdir(backup_dir))})
        report["checks"].append({"name": "backup-created", "status": "PASS",
                                 "detail": "rollback backup captured"})

    # Stage 3: simulated deployment.
    if "deployment-simulated" not in completed:
        os.makedirs(target_dir, exist_ok=True)
        if os.path.islink(exe_src):
            raise RehearsalError("refusing symlink candidate EXE: %s" % exe_src)
        if not os.path.isfile(exe_src):
            raise RehearsalError("candidate EXE bytes not found: %s" % exe_src)
        if os.path.getsize(exe_src) > max_entry_bytes:
            raise RehearsalError("candidate EXE exceeds the entry size cap "
                                 "(%d bytes)" % max_entry_bytes)
        dst_exe = os.path.join(target_dir, "ABDiskAnalyzer.exe")
        with open(exe_src, "rb") as sh, open(dst_exe, "wb") as dh:
            dh.write(sh.read())
        if zip_path is not None:
            if os.path.islink(zip_path):
                raise RehearsalError("refusing symlink candidate ZIP: %s" % zip_path)
            if not os.path.isfile(zip_path):
                raise RehearsalError("candidate ZIP not found: %s" % zip_path)
            with open(zip_path, "rb") as sh, \
                    open(os.path.join(target_dir, canonical_zip_name), "wb") as dh:
                dh.write(sh.read())
        mark("deployment-simulated", {"installed": sorted(os.listdir(target_dir))})
        report["checks"].append({"name": "deployment-simulated", "status": "PASS",
                                 "detail": "candidate bytes written to target"})

    # Stage 4: deployment verification - hashes compared against the identity,
    # never trusted from the copy operation.
    if "deployment-verified" not in completed:
        ident = _file_identity(os.path.join(target_dir, "ABDiskAnalyzer.exe"))
        if ident["sha256"] != candidate["exeSha256"] or ident["size"] != candidate["exeSize"]:
            raise RehearsalError("deployed EXE does not match the candidate identity")
        if zip_path is not None and candidate.get("zipSha256") is not None:
            expected = zip_expected
            if expected is None:
                expected = zv.ExpectedIdentity(
                    contract.APPLICATION, candidate["version"],
                    candidate["exeFileName"], candidate["exeSha256"],
                    candidate["exeSize"],
                    "ABDiskAnalyzer-%s-win-x64.zip" % candidate["version"],
                    candidate["zipSha256"], candidate["zipSize"])
            zip_report = zv.verify_portable_zip(
                os.path.join(target_dir, canonical_zip_name), expected,
                max_zip_bytes=max_zip_bytes, max_entry_bytes=max_entry_bytes)
            if zip_report.overall != "PASS":
                raise RehearsalError(R_ZIP_BYTES_FAILED + ": %s" % zip_report.message)
            report["checks"].append({"name": "zip-verified", "status": "PASS",
                                     "detail": "%d checks" % len(zip_report.checks)})
        mark("deployment-verified", {"exeSha256": ident["sha256"],
                                     "exeSize": ident["size"]})
        report["checks"].append({"name": "deployment-verified", "status": "PASS",
                                 "detail": "installed hashes match the identity"})

    # Stage 5: rollback exercise - restore the backup over the target.
    if "rollback-exercised" not in completed:
        for name in sorted(os.listdir(target_dir)):
            path = os.path.join(target_dir, name)
            if os.path.isfile(path):
                os.remove(path)
        if os.path.isdir(backup_dir):
            for name in sorted(os.listdir(backup_dir)):
                src = os.path.join(backup_dir, name)
                if os.path.isfile(src):
                    with open(src, "rb") as sh, \
                            open(os.path.join(target_dir, name), "wb") as dh:
                        dh.write(sh.read())
        mark("rollback-exercised", {"restoredFrom": "backup"})
        report["checks"].append({"name": "rollback-exercised", "status": "PASS",
                                 "detail": "target restored from backup"})

    # Stage 6: restored-hash comparison against the CAPTURED baseline.
    if "restoration-verified" not in completed:
        restored_exe = os.path.join(target_dir, "ABDiskAnalyzer.exe")
        if baseline is not None and baseline.get("exeSha256") is not None:
            if not os.path.exists(restored_exe):
                raise RehearsalError("restored state lost the installed EXE")
            ident = _file_identity(restored_exe)
            if ident["sha256"] != baseline["exeSha256"] or ident["size"] != baseline["exeSize"]:
                raise RehearsalError("restored EXE does not match the baseline identity")
            report["checks"].append({"name": "restoration-verified", "status": "PASS",
                                     "detail": "restored hashes equal the baseline"})
        else:
            # First-install rehearsal: the correct restored state is an EMPTY
            # target area (nothing was installed before).
            if os.path.exists(restored_exe):
                raise RehearsalError("first-install rehearsal left an EXE behind "
                                     "after rollback")
            report["checks"].append({"name": "restoration-verified", "status": "PASS",
                                     "detail": "rollback restored the empty pre-state"})
        mark("restoration-verified", {"ok": True})

    # Stage 7: completion record.
    mark("complete", {"overall": "PASS"})
    report["overall"] = "PASS"
    report["stages"] = [s for s in STAGES if s in completed]
    report["statePath"] = state_path
    return report


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        prog="ab_deployment_rehearsal.py",
        description="ZIP-aware deployment rehearsal (simulated, isolated root)")
    parser.add_argument("--root", required=True,
                        help="protected temporary rehearsal root (must exist)")
    parser.add_argument("--candidate", required=True,
                        help="JSON file with the candidate identity object")
    parser.add_argument("--baseline", default=None,
                        help="JSON file with the baseline identity object "
                             "(absent = first-install rehearsal)")
    parser.add_argument("--candidate-exe", required=True,
                        help="path to the candidate EXE bytes")
    parser.add_argument("--candidate-zip", default=None,
                        help="path to the candidate portable ZIP (required "
                             "when the candidate carries ZIP metadata)")
    parser.add_argument("--plan-only", action="store_true",
                        help="evaluate the plan and exit without touching the "
                             "target area")
    parser.add_argument("--max-exe-bytes", type=int,
                        default=DEFAULT_MAX_ENTRY_BYTES)
    parser.add_argument("--max-zip-bytes", type=int,
                        default=DEFAULT_MAX_ZIP_BYTES)
    args = parser.parse_args(argv)

    if args.max_exe_bytes <= 0 or args.max_zip_bytes <= 0:
        print("usage: size caps must be positive", file=sys.stderr)
        return EXIT_USAGE

    def load_identity(path: Optional[str], label: str) -> Optional[Dict[str, Any]]:
        if path is None:
            return None
        try:
            with open(path, "rb") as handle:
                raw = handle.read(contract.MAX_REQUEST_BYTES)
            obj = json.loads(raw.decode("utf-8"))
        except (OSError, ValueError, UnicodeDecodeError) as exc:
            print("error: cannot read %s identity file: %s" % (label, exc),
                  file=sys.stderr)
            return None
        errors = validate_candidate_identity(obj)
        if errors:
            print("error: %s identity is invalid: %s" % (label, "; ".join(errors)),
                  file=sys.stderr)
            return None
        return obj

    candidate = load_identity(args.candidate, "candidate")
    if candidate is None:
        return EXIT_USAGE
    baseline = load_identity(args.baseline, "baseline") if args.baseline else None
    if args.baseline is not None and baseline is None:
        return EXIT_USAGE

    plan = plan_rehearsal(candidate, baseline)
    print("plan: %s%s" % (plan["decision"],
                           "" if not plan["reasons"] else
                           " reasons=" + ",".join(plan["reasons"])))
    if plan["decision"] != DECISION_ALLOW:
        # A refused plan is a valid, honest outcome: exit 0 for plan-only
        # evaluation; an --apply style run must fail (exit 1) so callers can
        # never mistake a refusal for a rehearsal.
        if args.plan_only:
            return EXIT_OK
        return EXIT_FAIL

    if args.plan_only:
        return EXIT_OK

    # The rehearsal only ever reads candidate bytes from the caller-supplied
    # paths and writes INSIDE the root; the EXE source is passed straight to
    # the library, which enforces its own size cap and refuses symlinks.
    try:
        report = execute_rehearsal(
            os.path.abspath(args.root), candidate, baseline, plan,
            exe_src=args.candidate_exe,
            zip_path=args.candidate_zip,
            zip_expected=None,
            max_zip_bytes=args.max_zip_bytes,
            max_entry_bytes=args.max_exe_bytes)
    except RehearsalError as exc:
        print("rehearsal failed: %s" % exc, file=sys.stderr)
        return EXIT_FAIL
    except OSError as exc:
        print("rehearsal infrastructure error: %s" % exc, file=sys.stderr)
        return EXIT_FAIL

    print("rehearsal: %s stages=%s" % (report["overall"],
                                        ",".join(report["stages"])))
    return EXIT_OK if report["overall"] == "PASS" else EXIT_FAIL


if __name__ == "__main__":
    sys.exit(main())