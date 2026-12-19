"""ab_deployment_rehearsal.py - ZIP-aware deployment rehearsal for AB Disk
Analyzer (Step 69B.2; failure-path corrections in STEP 69B.2.1).

DEPLOYMENT REHEARSAL, ISOLATED BY DESIGN
-----------------------------------------
This module rehearses a portable release (EXE + optional ZIP + optional signed
manifest/signature pair) inside an operator-chosen PROTECTED TEMPORARY ROOT and
performs a SIMULATED deployment with a rollback exercise and restored-state
verification. It never touches a production location, never performs a live
publication, never elevates, never changes permissions outside the root it is
given, and never executes any content supplied through staging. The production
rehearsal script (rehearse-disk-analyzer.py, /opt/abservers/scripts/) is NOT
in this repository and its contents are deliberately NOT invented here; this
component is the version-controlled, testable reference implementation of the
rehearsal STAGES required by Step 69B.2 (INSTALLATION-PLAN.md section 13.4)
and the piece the future production integration may delegate to.

A SYNTACTICALLY CORRECT REHEARSAL REQUEST IS NEVER ENOUGH: a rehearsal PASS
result is only ever produced when this engine ACTUALLY executed every stage
below inside the protected root (contract.REHEARSAL_ENGINE_CHECKS mirrors the
stage list exactly).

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
6. Simulated publication - the versioned EXE, the portable ZIP and (when
   supplied) the signed manifest + detached signature are copied into
   <root>/publication/ under their canonical published names and the published
   bytes are re-verified against the authenticated identities. Absent manifest/
   signature sources are recorded as ABSENT, never fabricated.
7. Bounded streaming copies - every file copy streams in fixed blocks against
   an explicit size cap (256 MB MemoryMax compatibility); whole-file unbounded
   read() copies were removed in STEP 69B.2.1.
8. Exception-safe failure rollback - any failure after the backup stage
   triggers a restore of the target area from the backup; if the restore ITSELF
   fails, the error explicitly reports BOTH failures and the target is left
   unrestored (never silently PASS). The original failure evidence is always
   preserved in the raised error and in state.json.
9. Rollback exercise + COMPLETE restored-state inventory verification - the
   restoration stage compares the restored target against the captured backup
   inventory (every file name, size and SHA-256), not just the EXE.

FAULT INJECTION SEAM (testing)
------------------------------
execute_rehearsal accepts an optional fault_hook(name) callback, invoked at
the named failure points required by the STEP 69B.2.1 failure-path battery:
"after-exe-copy", "after-zip-copy", "after-signature-write",
"after-manifest-write", "during-verification", "during-rollback". Raising
from the hook simulates an interrupted/failed operation; the engine's
exception-safe rollback then engages. Production callers pass no hook.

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
import errno
import hashlib
import json
import os
import stat
import sys
import time
from typing import Any, Callable, Dict, List, Optional, Tuple

# Bootstrap sibling imports (see ab_disk_results_process.py for rationale).
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import ab_server_contract as contract
import ab_zip_verify as zv

EXIT_OK = 0
EXIT_FAIL = 1
EXIT_USAGE = 2

# Stage order is FORWARD-ONLY; a stage may never regress. The order mirrors
# contract.REHEARSAL_ENGINE_CHECKS exactly (plus the terminal "complete"
# progress marker); a rehearsal PASS requires every contract name present.
STAGES = (
    "baseline-captured",
    "backup-created",
    "deployment-simulated",
    "deployment-verified",
    "publication-simulated",
    "post-publication-verified",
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

# Streaming copy block size and the cap for published auxiliary files
# (manifest + signature are small JSON/XML documents; 1 MiB is generous).
COPY_BLOCK = 65536
PUBLISHED_AUX_BYTES = 1024 * 1024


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
        if not _is_positive_int(obj.get("zipSize", 0)):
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


def _copy_bounded(src: str, dst: str, cap: int) -> None:
    """Bounded streaming copy: symlinks refused, non-regular files refused,
    the size cap enforced DURING streaming, and source size stability
    re-checked afterwards. Replaces the unbounded whole-file read() copies
    (256 MB MemoryMax compatibility)."""
    if os.path.islink(src):
        raise RehearsalError("refusing symlink: %s" % src)
    if not os.path.isfile(src):
        raise RehearsalError("missing file: %s" % src)
    st = os.lstat(src)
    if not stat.S_ISREG(st.st_mode):
        raise RehearsalError("not a regular file: %s" % src)
    if st.st_size > cap:
        raise RehearsalError("file exceeds the %d-byte copy bound: %s"
                             % (cap, src))
    written = 0
    with open(src, "rb") as sh, open(dst, "wb") as dh:
        while True:
            block = sh.read(COPY_BLOCK)
            if not block:
                break
            written += len(block)
            if written > cap:
                raise RehearsalError("streamed content exceeds the %d-byte copy "
                                     "bound: %s" % (cap, src))
            dh.write(block)
    st2 = os.lstat(src)
    if st2.st_size != written:
        raise RehearsalError("source changed during copy (size instability): %s"
                             % src)


def _inventory_identity(directory: str) -> Dict[str, Dict[str, Any]]:
    """Complete file inventory of a directory: name -> {sha256, size}.
    Non-file entries make the inventory unverifiable and fail closed."""
    inv: Dict[str, Dict[str, Any]] = {}
    if not os.path.isdir(directory):
        return inv
    for name in sorted(os.listdir(directory)):
        path = os.path.join(directory, name)
        if os.path.islink(path):
            raise RehearsalError("refusing symlink in inventory: %s" % path)
        if not os.path.isfile(path):
            raise RehearsalError("non-file entry in protected area: %s" % path)
        inv[name] = _file_identity(path)
    return inv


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


def _is_transient_lock(exc: BaseException) -> bool:
    """True for OS-level file locks that clear on their own and are therefore
    worth retrying: Windows sharing/lock violations (an antivirus or Defender
    scan briefly holding a freshly written file) and POSIX EBUSY/EAGAIN.

    A lock that PERSISTS beyond the retry budget is NOT treated as transient any
    more - the caller still gets an explicit failure note, so the guarantee that
    a failed rollback never yields a PASS result is unchanged."""
    if isinstance(exc, PermissionError):
        # Windows ERROR_SHARING_VIOLATION (32) / ERROR_LOCK_VIOLATION (33).
        if getattr(exc, "winerror", None) in (32, 33):
            return True
    if isinstance(exc, OSError):
        if getattr(exc, "errno", None) in (errno.EBUSY, errno.EAGAIN):
            return True
    return False


def _attempt_failure_restore(backup_dir: str, target_dir: str, cap: int) -> Optional[str]:
    """Exception-safe restore of the target area from the rehearsal backup.

    Returns None when the restore succeeded, or a human-readable description
    of why it could not be completed. Never raises - the caller preserves the
    ORIGINAL failure evidence regardless.

    Transient OS-level locks on freshly written files (Windows sharing
    violations while an antivirus/Defender scan holds the EXE, POSIX EBUSY)
    are retried with a bounded exponential backoff. This makes the rollback MORE
    robust, never less: a lock that persists beyond the retry budget is still
    reported as an explicit failure, so a failed rollback can never masquerade
    as success. The restore body is idempotent (it clears the target area and
    re-copies from the backup), so retrying the whole body is safe."""
    attempts = 8
    delay = 0.02
    for attempt in range(attempts):
        try:
            if not os.path.isdir(backup_dir):
                return "backup directory is absent - the original state cannot be reconstructed"
            if os.path.isdir(target_dir):
                for name in sorted(os.listdir(target_dir)):
                    path = os.path.join(target_dir, name)
                    if os.path.islink(path):
                        return "symlink in target area refuses restore: %s" % path
                    if os.path.isfile(path):
                        os.remove(path)
            else:
                os.makedirs(target_dir)
            for name in sorted(os.listdir(backup_dir)):
                src = os.path.join(backup_dir, name)
                if os.path.isfile(src) and not os.path.islink(src):
                    _copy_bounded(src, os.path.join(target_dir, name), cap)
            return None
        except (RehearsalError, OSError) as exc:
            if _is_transient_lock(exc) and attempt < attempts - 1:
                time.sleep(delay)
                delay = min(delay * 2.0, 0.25)
                continue
            return "%s: %s" % (type(exc).__name__, exc)
    return "failure rollback did not complete"  # defensive; unreachable in practice


DEFAULT_MAX_ZIP_BYTES = 256 * 1024 * 1024
DEFAULT_MAX_ENTRY_BYTES = 512 * 1024 * 1024


def execute_rehearsal(root: str, candidate: Dict[str, Any],
                      baseline: Optional[Dict[str, Any]],
                      plan: Dict[str, Any], *,
                      exe_src: str,
                      zip_path: Optional[str] = None,
                      zip_expected: Optional[Any] = None,
                      manifest_path: Optional[str] = None,
                      signature_path: Optional[str] = None,
                      max_zip_bytes: int = DEFAULT_MAX_ZIP_BYTES,
                      max_entry_bytes: int = DEFAULT_MAX_ENTRY_BYTES,
                      fault_hook: Optional[Callable[[str], None]] = None
                      ) -> Dict[str, Any]:
    """Run the full simulated rehearsal inside `root`.

    `root` must be an existing directory and is the ONLY location this
    function writes to. `exe_src` is the path to the candidate EXE bytes
    (read with a hard size cap; symlinks refused). `manifest_path` /
    `signature_path` optionally supply the signed manifest + detached
    signature for the simulated publication stage; absent sources are
    recorded as ABSENT, never fabricated. `fault_hook`, when supplied, is
    invoked at every named failure point (testing seam; production callers
    pass None). Stages proceed forward-only with evidence recorded in
    <root>/state.json; an interrupted rehearsal resumes only when the
    recorded identity still matches the current request exactly.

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
    pub_dir = os.path.join(root, "publication")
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
    # The backup IS the captured original state: every later failure restores
    # from it, and the restoration stage compares against it exactly.
    if "backup-created" not in completed:
        if os.path.exists(backup_dir):
            raise RehearsalError("backup directory already exists from an "
                                 "earlier rehearsal - refusing to overwrite; "
                                 "clean the root or complete the rehearsal")
        os.makedirs(backup_dir)
        if os.path.isdir(target_dir) and os.listdir(target_dir):
            for name in sorted(os.listdir(target_dir)):
                src = os.path.join(target_dir, name)
                if os.path.isfile(src) and not os.path.islink(src):
                    _copy_bounded(src, os.path.join(backup_dir, name),
                                  max(max_entry_bytes, max_zip_bytes))
        mark("backup-created", {"backupEntries": sorted(os.listdir(backup_dir))})
        report["checks"].append({"name": "backup-created", "status": "PASS",
                                 "detail": "rollback backup captured"})

    # ---- Exception-safe failure rollback wraps every mutating stage below.
    # Any failure after the backup stage triggers a restore of the target from
    # the backup; if the restore itself fails, the error explicitly reports BOTH
    # failures (the original evidence is always preserved). A failed rollback
    # can never result in a PASS.
    try:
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
            _copy_bounded(exe_src, dst_exe, max_entry_bytes)
            if fault_hook is not None:
                fault_hook("after-exe-copy")
            if zip_path is not None:
                if os.path.islink(zip_path):
                    raise RehearsalError("refusing symlink candidate ZIP: %s" % zip_path)
                if not os.path.isfile(zip_path):
                    raise RehearsalError("candidate ZIP not found: %s" % zip_path)
                _copy_bounded(zip_path,
                              os.path.join(target_dir, canonical_zip_name),
                              max_zip_bytes)
                if fault_hook is not None:
                    fault_hook("after-zip-copy")
            mark("deployment-simulated", {"installed": sorted(os.listdir(target_dir))})
            report["checks"].append({"name": "deployment-simulated", "status": "PASS",
                                     "detail": "candidate bytes written to target"})

        # Stage 4: deployment verification - hashes compared against the identity,
        # never trusted from the copy operation.
        if "deployment-verified" not in completed:
            if fault_hook is not None:
                fault_hook("during-verification")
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

        # Stage 5: simulated publication - the versioned EXE, the portable ZIP
        # and (when supplied) the signed manifest + detached signature are
        # published under their canonical names inside the protected root.
        if "publication-simulated" not in completed:
            os.makedirs(pub_dir, exist_ok=True)
            _copy_bounded(exe_src,
                          os.path.join(pub_dir, "ABDiskAnalyzer.exe"),
                          max_entry_bytes)
            if fault_hook is not None:
                fault_hook("after-exe-copy")
            if zip_path is not None:
                _copy_bounded(zip_path,
                              os.path.join(pub_dir, canonical_zip_name),
                              max_zip_bytes)
                if fault_hook is not None:
                    fault_hook("after-zip-copy")
            if signature_path is not None:
                _copy_bounded(signature_path,
                              os.path.join(pub_dir, "latest.json.sig"),
                              PUBLISHED_AUX_BYTES)
                if fault_hook is not None:
                    fault_hook("after-signature-write")
            if manifest_path is not None:
                _copy_bounded(manifest_path,
                              os.path.join(pub_dir, "latest.json"),
                              PUBLISHED_AUX_BYTES)
                if fault_hook is not None:
                    fault_hook("after-manifest-write")
            published = sorted(os.listdir(pub_dir))
            mark("publication-simulated", {"published": published,
                                           "manifestPresent": manifest_path is not None,
                                           "signaturePresent": signature_path is not None})
            report["checks"].append({"name": "publication-simulated", "status": "PASS",
                                     "detail": "published inventory: %s" % ", ".join(published)})

        # Stage 6: post-publication verification - the published bytes are
        # re-verified against the authenticated identities, never trusted from
        # the copy operation.
        if "post-publication-verified" not in completed:
            if fault_hook is not None:
                fault_hook("during-verification")
            expected_names = {"ABDiskAnalyzer.exe"}
            if zip_path is not None:
                expected_names.add(canonical_zip_name)
            if manifest_path is not None:
                expected_names.add("latest.json")
            if signature_path is not None:
                expected_names.add("latest.json.sig")
            actual_names = set(os.listdir(pub_dir))
            if actual_names != expected_names:
                raise RehearsalError("publication inventory mismatch: expected %s, "
                                     "found %s" % (sorted(expected_names),
                                                  sorted(actual_names)))
            exe_ident = _file_identity(os.path.join(pub_dir, "ABDiskAnalyzer.exe"))
            if exe_ident["sha256"] != candidate["exeSha256"] \
                    or exe_ident["size"] != candidate["exeSize"]:
                raise RehearsalError("published EXE does not match the candidate identity")
            if zip_path is not None:
                zip_ident = _file_identity(os.path.join(pub_dir, canonical_zip_name))
                if zip_ident["sha256"] != candidate["zipSha256"] \
                        or zip_ident["size"] != candidate["zipSize"]:
                    raise RehearsalError("published ZIP does not match the candidate identity")
            if manifest_path is not None:
                if _file_identity(os.path.join(pub_dir, "latest.json")) \
                        != _file_identity(manifest_path):
                    raise RehearsalError("published manifest does not byte-match the source")
            if signature_path is not None:
                if _file_identity(os.path.join(pub_dir, "latest.json.sig")) \
                        != _file_identity(signature_path):
                    raise RehearsalError("published signature does not byte-match the source")
            mark("post-publication-verified", {"published": sorted(expected_names)})
            report["checks"].append({"name": "post-publication-verified", "status": "PASS",
                                     "detail": "published bytes re-verified against the identities"})

        # Stage 7: rollback exercise - restore the backup over the target.
        if "rollback-exercised" not in completed:
            if fault_hook is not None:
                fault_hook("during-rollback")
            for name in sorted(os.listdir(target_dir)):
                path = os.path.join(target_dir, name)
                if os.path.isfile(path):
                    os.remove(path)
            if os.path.isdir(backup_dir):
                for name in sorted(os.listdir(backup_dir)):
                    src = os.path.join(backup_dir, name)
                    if os.path.isfile(src) and not os.path.islink(src):
                        _copy_bounded(src, os.path.join(target_dir, name),
                                      max(max_entry_bytes, max_zip_bytes))
            mark("rollback-exercised", {"restoredFrom": "backup"})
            report["checks"].append({"name": "rollback-exercised", "status": "PASS",
                                     "detail": "target restored from backup"})

        # Stage 8: restored-state verification - COMPLETE inventory comparison.
        # The restored target must equal the captured backup (the original
        # state) exactly: every file name, size and SHA-256. The baseline
        # identity checks remain as defense in depth.
        if "restoration-verified" not in completed:
            restored_exe = os.path.join(target_dir, "ABDiskAnalyzer.exe")
            if baseline is not None and baseline.get("exeSha256") is not None:
                if not os.path.exists(restored_exe):
                    raise RehearsalError("restored state lost the installed EXE")
                ident = _file_identity(restored_exe)
                if ident["sha256"] != baseline["exeSha256"] or ident["size"] != baseline["exeSize"]:
                    raise RehearsalError("restored EXE does not match the baseline identity")
            else:
                # First-install rehearsal: the correct restored state is an EMPTY
                # target area (nothing was installed before).
                if os.path.exists(restored_exe):
                    raise RehearsalError("first-install rehearsal left an EXE behind "
                                         "after rollback")
            target_inventory = _inventory_identity(target_dir)
            backup_inventory = _inventory_identity(backup_dir)
            if target_inventory != backup_inventory:
                raise RehearsalError("restored inventory does not match the original "
                                     "state: target=%s backup=%s"
                                     % (sorted(target_inventory), sorted(backup_inventory)))
            mark("restoration-verified", {"ok": True,
                                          "inventory": sorted(target_inventory)})
            report["checks"].append({"name": "restoration-verified", "status": "PASS",
                                     "detail": "restored inventory equals the original state"})
    except BaseException as exc:
        # Exception-safe failure rollback: guarantee a restore attempt and keep
        # the ORIGINAL failure evidence in the raised error. A failed rollback
        # is explicitly reported and can never become a PASS.
        note = _attempt_failure_restore(backup_dir, target_dir,
                                        max(max_entry_bytes, max_zip_bytes))
        if note is not None:
            raise RehearsalError(
                "rehearsal failed (%s: %s) AND the failure rollback failed (%s); "
                "the target area is NOT restored - original failure evidence is "
                "preserved in state.json" % (type(exc).__name__, exc, note)) from exc
        raise

    # Stage 9: completion record.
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
    parser.add_argument("--candidate-manifest", default=None,
                        help="path to the signed manifest (latest.json) bytes "
                             "for the simulated publication stage")
    parser.add_argument("--candidate-signature", default=None,
                        help="path to the detached signature (latest.json.sig) "
                             "bytes for the simulated publication stage")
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
            manifest_path=args.candidate_manifest,
            signature_path=args.candidate_signature,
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