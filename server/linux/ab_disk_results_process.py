"""ab_disk_results_process.py - protected results processor for AB Disk Analyzer
server integration (STEP 69B.2; CRITICAL corrections in STEP 69B.2.1).

This is the component that runs under the RESTRICTED server-side identity
(proposed 'abresults'; see INSTALLATION-PLAN.md) to consume the correlated
request files staged by the Windows release manager and to maintain the
AUTHORITATIVE result records in the protected results area
(/srv/sftp/abdeploy/results/disk-analyzer/ inside the chroot, SFTP-visible as
/results/disk-analyzer/).

TRUST MODEL (read this before changing anything)
-----------------------------------------------
* Request files arriving in the staging request area are UNTRUSTED INPUT. They
  are classified by ab_request_intake (contract validation, deduplication,
  conflict detection) and every decision is content-based - never mtime-based.
* STEP 69B.2.1 SECTION 1: A CORRECTLY FORMATTED REQUEST ALONE CAN NEVER
  PRODUCE A PASS. The lifecycle is:
      request received -> structure checked -> PENDING -> RUNNING ->
      ACTUAL operation performed -> authoritative evidence verified ->
      PASS, FAIL or UNKNOWN.
  A terminal PASS result is written only when EVERY check named by
  ab_server_contract.mandatory_checks(operation, includeZip) is present and
  PASS. Those names include the artifact-trust checks (only ever produced by
  ab_trusted_validation after the detached signature was verified over the
  exact manifest bytes and the EXE/ZIP identities were established from the
  actual staged bytes) and - for rehearsal operations - the rehearsal-engine
  checks (only ever produced when ab_deployment_rehearsal ACTUALLY executed
  every stage inside the protected root). Missing validation engine, artifacts,
  trust key, crypto backend, rehearsal root or rehearsal engine all fail closed
  to FAIL; they can never be converted into a PASS.
* The request-level structural checks (contract-valid, filename-bound,
  identity-coherent, zip-metadata-consistent, operation-bound) are honest
  records of request authentication; they establish nothing on their own.
* This processor reads the staged artifact bytes (EXE, ZIP, manifest,
  signature) READ-ONLY, through the bounded, symlink-refusing readers in
  ab_trusted_validation. The staging artifacts remain abdeploy-owned; the
  restricted processor identity receives narrowly scoped read access via
  additive ACL grants that PRESERVE the restrictive staging mode bits
  (INSTALLATION-PLAN.md M-2 / STEP 69B.1.1). The exact bytes verified are
  the exact bytes handed to the rehearsal engine, which re-hashes them.
* Staged application files are NEVER executed and no staged module is ever
  imported. Nothing here performs networking, elevates, or changes
  permissions/ownership.
* A malformed, oversize, credential-bearing, unsafe-named or conflicting
  request NEVER produces a PASS. Rejected content is quarantined BY COPY into
  the protected area's rejected/ directory (the processor can never delete or
  modify anything under staging - it has no write access there by design);
  the originals remain staging-owned.
* A result is authoritative only when read from the protected area and fully
  correlated against the exact requested identity (ab_result_store +
  ab_server_contract.correlate_result). The store enforces forward-only
  lifecycle, PASS requires every mandatory check name present and PASS, FAIL
  requires an errorCode.

LIFECYCLE
----------
PENDING (written by write_initial_result) -> RUNNING (processing begins) ->
terminal PASS / FAIL. Terminal results are never overwritten. Cross-pass
deduplication and conflict detection work by REBUILDING the intake identity
state from the protected store at every startup (scan_store), so replays and
conflicts are caught even though processed request files remain in staging
forever (the processor cannot remove them). A request whose result is already
terminal is never re-processed (already_resolved) - duplicate operations do
not repeat work.

RETENTION
---------
retain_results() quarantines (by rename, never by silent deletion) terminal
results whose EMBEDDED completedUtc is older than the configured window.
Non-terminal results and unparseable timestamps are always retained.

EXIT CODES
----------
0  the pass completed: every request file found was accounted for
   (processed, quarantined or deduplicated), no infrastructure failure.
   NOTE: a completed pass accounts for the request files; the VERDICTS it
   recorded (PASS/FAIL) live in the protected store and are only authoritative
   when read back from there by the restricted identity.
1  infrastructure failure (protected store missing/unwritable, request area
   missing, store-lock timeout, unexpected store error). Fail closed: a
   non-zero exit NEVER means success.
2  usage error (bad arguments).

This module is a LIBRARY + CLI. It performs no networking and executes nothing
supplied through staging.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import secrets
import sys
from typing import Any, Dict, List, Optional, Tuple

# Bootstrap sibling imports: the processor must work however it is launched
# (systemd ExecStart, plain interpreter, or `python -I`, which does NOT
# prepend the script's directory to sys.path).
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import ab_server_contract as contract
import ab_request_intake as intake
import ab_result_store as store
import ab_trusted_validation as tv
import ab_deployment_rehearsal as rehearsal_engine


EXIT_OK = 0
EXIT_INFRA = 1
EXIT_USAGE = 2

DEFAULT_RETENTION_DAYS = 90

# Outcome counter keys (report["counts"]).
_COUNT_KEYS = ("accept", "duplicate", "conflict", "malformed", "unsafe_name",
               "stale", "quarantined", "already_resolved")

# Error codes used for FAIL verdicts (stable, machine-readable).
ERR_NO_MANDATORY_SET = "MANDATORY-CHECK-SET-UNKNOWN"
ERR_MANDATORY_MISSING = "MANDATORY-CHECKS-MISSING"
ERR_REHEARSAL_ROOT_UNCONFIGURED = "REHEARSAL-ROOT-UNCONFIGURED"
ERR_REHEARSAL_ENGINE_FAILED = "REHEARSAL-ENGINE-FAILED"
ERR_ARTIFACTS_UNCONFIGURED = "ARTIFACTS-UNCONFIGURED"


class ProcessorError(RuntimeError):
    """Infrastructure failure - fail closed; never raised for untrusted
    content (those are reported as decisions, not exceptions)."""


# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

def _bounded_text(value, limit: int = contract.MAX_FIELD_LEN) -> str:
    """Bound any value (often attacker-influenced) to a safe printable length."""
    if not isinstance(value, str):
        value = repr(value)
    if len(value) > limit:
        value = value[: max(0, limit - 3)] + "..."
    return value


def _read_request_bytes(path: str) -> Tuple[Optional[bytes], Optional[str]]:
    """Bounded read of a staging request file for quarantine purposes.

    Refuses symlinks (O_NOFOLLOW on POSIX; best-effort islink check on other
    platforms) and non-regular files. Returns (raw_bytes|None, reason|None).
    """
    try:
        if os.path.islink(path):
            return None, "symlink refused"
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(path, flags)
        try:
            raw = os.read(fd, contract.MAX_REQUEST_BYTES + 1)
        finally:
            os.close(fd)
        return raw, None
    except OSError as exc:
        return None, "unreadable: %s" % exc


def _atomic_write_private(path: str, data: bytes) -> None:
    """Atomic bounded write of a quarantine envelope, private to the writer
    (0600). Quarantine content is forensic evidence of REJECTED input and is
    never granted to anyone else, whatever the result publication policy is."""
    directory = os.path.dirname(path) or "."
    tmp = os.path.join(directory, ".ab-qtmp-%s.json" % secrets.token_hex(8))
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        if os.name == "posix":
            os.chmod(tmp, 0o600)  # chmod sets the mode exactly (umask-proof)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _read_trust_key_bytes(path: Optional[str]) -> Optional[bytes]:
    """Bounded read of the configured public trust key file.

    Returns None when no path is configured (=> the trust-anchor check fails
    closed). Raises ProcessorError when a configured path cannot be read -
    misconfiguration is an infrastructure failure, never a silent downgrade.
    """
    if path is None:
        return None
    if not isinstance(path, str) or not path:
        raise ProcessorError("trust key path must be a non-empty string")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(tv.MAX_MANIFEST_BYTES + 1)
    except OSError as exc:
        raise ProcessorError("cannot read the configured trust key %r: %s"
                             % (path, exc))
    if len(raw) > tv.MAX_MANIFEST_BYTES:
        raise ProcessorError("trust key material exceeds the size bound")
    return raw


def _load_baseline_identity(path: Optional[str]) -> Optional[Dict[str, Any]]:
    """Load and validate the operator-supplied baseline identity file.

    None when unconfigured (first-install rehearsal semantics). Raises
    ProcessorError on unreadable or invalid content - a misconfigured baseline
    is an infrastructure failure, never a silent downgrade.
    """
    if path is None:
        return None
    if not isinstance(path, str) or not path:
        raise ProcessorError("baseline path must be a non-empty string")
    try:
        with open(path, "rb") as handle:
            raw = handle.read(contract.MAX_REQUEST_BYTES + 1)
    except OSError as exc:
        raise ProcessorError("cannot read the baseline identity file %r: %s"
                             % (path, exc))
    if len(raw) > contract.MAX_REQUEST_BYTES:
        raise ProcessorError("baseline identity file exceeds the size bound")
    try:
        obj = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError) as exc:
        raise ProcessorError("baseline identity file is not valid UTF-8 JSON: %s"
                             % exc)
    errors = rehearsal_engine.validate_candidate_identity(obj)
    if errors:
        raise ProcessorError("baseline identity is invalid: %s"
                             % "; ".join(errors[:8]))
    return obj


# ---------------------------------------------------------------------------
# Dedup state reconstruction (cross-pass memory)
# ---------------------------------------------------------------------------

def build_dedup_state(store_dir: str) -> Tuple[Dict[str, dict], Dict[str, tuple], List[dict]]:
    """Rebuild the intake dedup/conflict state from the PROTECTED result store.

    Processed request files remain in the staging request area forever (the
    processor has no staging write access), so every pass must re-establish
    which requestIds are already recorded and with which identity. The state
    is rebuilt ONLY from store-validated result records (scan_store applies
    the full result contract); unexpected store entries are reported, never
    trusted.
    """
    valid, unexpected = store.scan_store(store_dir)
    record_store: Dict[str, dict] = {}
    identity_store: Dict[str, tuple] = {}
    for obj in valid:
        rid = str(obj.get("requestId", ""))
        ident = contract.request_identity(obj)
        ident.pop("requestId", None)
        identity_store[rid] = tuple(sorted(ident.items()))
        record_store[rid] = {
            "requestId": rid,
            "operation": str(obj.get("operation", "")),
            "version": str(obj.get("version", "")),
            "identity": list(identity_store[rid]),
            "accepted": True,
        }
    # The rejected/ quarantine subdirectory is an expected child of the store
    # directory (retain_results and the quarantine writer create it); it is
    # not an unexpected entry.
    unexpected_filtered = [u for u in unexpected if u.get("entry") != "rejected"]
    return record_store, identity_store, unexpected_filtered


def _re_admit_interrupted_requests(decisions: list, requests_dir: str,
                                    store_dir: str) -> int:
    """STEP 69B.2.1 crash-window recovery (fail closed in both directions).

    A request whose recorded lifecycle state in the PROTECTED store is
    non-terminal (PENDING/RUNNING) means an earlier pass was interrupted
    before it earned a verdict - e.g. the process was killed after recording
    RUNNING but before the terminal transition. Without recovery that request
    would classify DUPLICATE on every later pass and its lifecycle would stall
    at UNKNOWN forever.

    Recovery rule: ONLY a DUPLICATE decision whose recorded state is PENDING or
    RUNNING is re-admitted as ACCEPT. Terminal records (PASS/FAIL) stay
    DUPLICATE, so "duplicate operations do not repeat work" still holds. The
    re-admitted request is re-parsed from the staging file itself and then goes
    through the FULL normal acceptance pipeline (structural authentication,
    store idempotence, artifact verification, earned verdict) - recovery never
    skips a check and never manufactures a verdict.
    """
    recovered = 0
    for decision in decisions:
        if decision.outcome != intake.DUPLICATE:
            continue
        recorded = store.verdict_for(store_dir, decision.request_id)
        obj = recorded.get("result")
        state = obj.get("result") if isinstance(obj, dict) else None
        if state not in (contract.STATE_PENDING, contract.STATE_RUNNING):
            continue  # terminal / missing / malformed record: leave untouched
        raw, _reason = _read_request_bytes(
            os.path.join(requests_dir, decision.filename))
        if raw is None:
            continue  # fail closed: an unreadable request stays DUPLICATE
        outcome2, rid2, _reasons2, obj2 = intake.classify_request_bytes(raw)
        if outcome2 != intake.ACCEPT or rid2 != decision.request_id:
            continue  # staging content changed underneath us: fail closed
        decision.outcome = intake.ACCEPT
        decision.raw_state = obj2
        decision.reasons = [
            "crash-window recovery: re-admitted after an interrupted pass "
            "(recorded state was %s)" % state]
        recovered += 1
    return recovered


# ---------------------------------------------------------------------------
# Request-level authentication (structural checks only - these establish
# NOTHING on their own; the artifact/rehearsal checks earn the verdict)
# ---------------------------------------------------------------------------

def _identity_coherence_failures(obj: dict) -> List[str]:
    """Independent re-verification of the identity fields the processor binds
    to. This deliberately does NOT trust the intake verdict: every field is
    re-checked against the contract primitives."""
    failures: List[str] = []
    rid = obj.get("requestId")
    if not isinstance(rid, str) or contract.REQUEST_ID_RE.match(rid) is None:
        failures.append("requestId does not match the 32-lowercase-hex contract")
    if obj.get("operation") not in contract.OPERATIONS:
        failures.append("operation is not one of %r" % (contract.OPERATIONS,))
    if obj.get("application") != contract.APPLICATION:
        failures.append("application identity mismatch")
    version = obj.get("version")
    if not isinstance(version, str) or contract.VERSION_RE.match(version) is None:
        failures.append("version is not a numeric x.y.z triple")
    for field in ("manifestSha256", "signatureSha256", "exeSha256"):
        value = obj.get(field)
        if not isinstance(value, str) or contract.SHA256_RE.match(value) is None:
            failures.append("%s is not 64 lowercase hex characters" % field)
    zip_value = obj.get("zipSha256")
    include_zip = obj.get("includeZip")
    if include_zip is True:
        if not isinstance(zip_value, str) or contract.SHA256_RE.match(zip_value) is None:
            failures.append("zipSha256 is required (64 lowercase hex) when includeZip is true")
    else:
        if zip_value is not None:
            failures.append("zipSha256 must be null when includeZip is false")
    if not isinstance(include_zip, bool):
        failures.append("includeZip must be a JSON boolean")
    return failures


def _check_record(name: str, ok: bool, detail: str) -> dict:
    return {
        "name": name,
        "status": contract.STATE_PASS if ok else contract.STATE_FAIL,
        "detail": _bounded_text(detail),
    }


def authenticate_request(obj: dict, filename: str) -> List[dict]:
    """Run the request-level STRUCTURAL check battery for an ACCEPTED request.

    Returns the checks list (bounded by the store). Every check is an honest
    record of what THIS component verified. The structural checks alone can
    never establish a PASS: the verdict additionally requires the artifact
    checks (ab_trusted_validation) and, for rehearsal operations, the
    rehearsal-engine checks (ab_deployment_rehearsal).
    """
    checks: List[dict] = []

    # C1 contract-valid: the strict request contract, re-verified here.
    errors = contract.validate_request(obj)
    checks.append(_check_record(
        "contract-valid", not errors,
        "contract validation clean" if not errors
        else "; ".join(_bounded_text(e) for e in errors[:5])))

    # C2 filename-bound: the file name must be exactly request-<requestId>.json.
    rid = obj.get("requestId") if isinstance(obj.get("requestId"), str) else ""
    expected_name = ""
    if contract.REQUEST_ID_RE.match(rid):
        expected_name = contract.expected_request_filename(rid)
    bound = bool(expected_name) and filename == expected_name
    checks.append(_check_record(
        "filename-bound", bound,
        "file name binds the request to its requestId" if bound
        else "file name %r does not match the contract name %r" % (
            _bounded_text(filename), _bounded_text(expected_name))))

    # C3 identity-coherent: independent re-check of every identity field.
    failures = _identity_coherence_failures(obj)
    checks.append(_check_record(
        "identity-coherent", not failures,
        "identity fields internally coherent" if not failures
        else "; ".join(_bounded_text(f) for f in failures[:5])))

    # C4 zip-metadata-consistent: the includeZip <-> zipSha256 pair rule.
    zip_ok = True
    zip_detail = "zip metadata pair consistent with includeZip"
    if obj.get("includeZip") is True:
        zv = obj.get("zipSha256")
        if not isinstance(zv, str) or contract.SHA256_RE.match(zv) is None:
            zip_ok = False
            zip_detail = "includeZip is true but zipSha256 is not 64 lowercase hex"
    else:
        if obj.get("zipSha256") is not None:
            zip_ok = False
            zip_detail = "includeZip is false but zipSha256 is pinned"
    checks.append(_check_record("zip-metadata-consistent", zip_ok, zip_detail))

    return checks


# ---------------------------------------------------------------------------
# Quarantine (copy into the protected area; never a staging deletion)
# ---------------------------------------------------------------------------

def quarantine_content(store_dir: str, filename: str, outcome: str,
                       reasons, raw: Optional[bytes]) -> Optional[str]:
    """Copy rejected request content into the protected area's rejected/
    directory as a bounded forensic envelope. Returns the written file name,
    or None when the content could not be read (the decision is still
    reported). The processor NEVER deletes or modifies anything under staging:
    quarantine is copy-only, and the staging originals stay staging-owned.
    """
    envelope = {
        "schemaVersion": contract.SCHEMA_VERSION,
        "kind": "intake-quarantine",
        "quarantinedUtc": contract.utc_now_stamp(),
        "originalFilename": _bounded_text(filename),
        "intakeOutcome": outcome,
        "reasons": [_bounded_text(r) for r in list(reasons)[:20]],
        "contentSha256": hashlib.sha256(raw).hexdigest() if raw is not None else None,
        "contentBytes": len(raw) if raw is not None else None,
    }
    data = json.dumps(envelope, ensure_ascii=True, sort_keys=True,
                      separators=(",", ":")).encode("utf-8")
    if len(data) > contract.MAX_RESULT_BYTES:
        # Never happens with the bounded fields above, but fail closed anyway.
        raise ProcessorError("quarantine envelope exceeds the size bound")
    rejected_dir = os.path.join(store_dir, "rejected")
    os.makedirs(rejected_dir, exist_ok=True)
    name = "quarantined-%s.json" % secrets.token_hex(8)
    _atomic_write_private(os.path.join(rejected_dir, name), data)
    return name


# ---------------------------------------------------------------------------
# The earned-verdict logic (STEP 69B.2.1 section 1)
# ---------------------------------------------------------------------------

def _failure_error_code(failed: List[dict], missing: List[str],
                        artifact_error_code: Optional[str]) -> str:
    """Deterministic, fail-closed errorCode for a FAIL verdict."""
    structural_failed = [c for c in failed if c["name"] in contract.STRUCTURAL_CHECKS]
    if structural_failed:
        return "REQUEST-%s" % structural_failed[0]["name"].upper()
    artifact_failed = [c for c in failed if c["name"] in contract.ARTIFACT_CHECKS
                       or c["name"] == "zip-verified"]
    if artifact_failed:
        return artifact_error_code or "ARTIFACT-VERIFICATION-FAILED"
    engine_failed = [c for c in failed if c["name"] in contract.REHEARSAL_ENGINE_CHECKS]
    if engine_failed:
        return ERR_REHEARSAL_ENGINE_FAILED
    if missing:
        return ERR_MANDATORY_MISSING
    return ERR_NO_MANDATORY_SET


def _evaluate_verdict(checks: List[dict], operation: Any,
                      include_zip: Any,
                      artifact_error_code: Optional[str]) -> Tuple[bool, str, str]:
    """Compute the terminal verdict. Returns (is_pass, error_code, message).

    A PASS requires EVERY mandatory check name (contract.mandatory_checks) to
    be present AND PASS. An empty mandatory set (unknown operation) can never
    authorize a PASS.
    """
    mandatory = contract.mandatory_checks(operation, include_zip)
    failed = [c for c in checks if c["status"] != contract.STATE_PASS]
    passed_names = {c["name"] for c in checks if c["status"] == contract.STATE_PASS}
    missing = [name for name in mandatory if name not in passed_names]
    if not mandatory:
        return False, ERR_NO_MANDATORY_SET, (
            "no mandatory check set exists for operation %r; refusing PASS"
            % _bounded_text(str(operation)))
    if failed or missing:
        error_code = _failure_error_code(failed, missing, artifact_error_code)
        detail = []
        if failed:
            detail.append("failed checks: %s"
                          % ", ".join(c["name"] for c in failed[:12]))
        if missing:
            detail.append("mandatory checks missing: %s" % ", ".join(missing[:12]))
        return False, error_code, "; ".join(detail)
    return True, None, "all mandatory checks earned"


# ---------------------------------------------------------------------------
# The processing pass
# ---------------------------------------------------------------------------

def _classify_store_failure(exc: BaseException) -> str:
    """Classify a store exception: a content identity conflict is a per-request
    security decision (reported, pass continues); anything else is an
    infrastructure failure (fail closed, pass aborts)."""
    text = str(exc)
    if "different identity" in text:
        return "conflict"
    return "infra"


def _run_rehearsal_engine(rehearsal_root: str, request_obj: dict,
                          tv_report: "tv.ArtifactVerificationReport",
                          baseline: Optional[Dict[str, Any]],
                          *, max_zip_bytes: int,
                          max_entry_bytes: int) -> Tuple[List[dict], Optional[str], str]:
    """Execute the ACTUAL deployment rehearsal engine for one request.

    Returns (engine_checks, error_code, message). The engine runs inside the
    per-requestId protected workspace <rehearsal_root>/<requestId>; a refusal,
    failure or exception is reported as a FAIL - it is never converted into a
    PASS. Engine checks carry the exact contract check names, so they feed the
    mandatory-check verdict directly.
    """
    request_id = str(request_obj.get("requestId", ""))
    if contract.REQUEST_ID_RE.match(request_id) is None:
        return [], "REHEARSAL-REQUEST-ID-INVALID", "requestId is not contract-valid"
    version = str(request_obj.get("version", ""))
    include_zip = request_obj.get("includeZip") is True

    root = os.path.join(os.path.abspath(rehearsal_root), request_id)
    try:
        os.makedirs(root, exist_ok=True)
        if os.name == "posix":
            os.chmod(root, 0o700)  # private to the writer identity
    except OSError as exc:
        return [], "REHEARSAL-ROOT-UNAVAILABLE", (
            "cannot create the protected rehearsal workspace: %s" % exc)
    if not os.path.isdir(root):
        return [], "REHEARSAL-ROOT-UNAVAILABLE", "rehearsal workspace is not a directory"

    # The candidate identity is built ONLY from the VERIFIED artifact report
    # (the processor never builds an identity from unverified claims).
    candidate: Dict[str, Any] = {
        "application": contract.APPLICATION,
        "version": version,
        "exeFileName": tv.EXE_FILE_NAME,
        "exeSha256": tv_report.exe_sha256,
        "exeSize": tv_report.exe_size,
    }
    if include_zip:
        candidate["zipSha256"] = tv_report.zip_sha256
        candidate["zipSize"] = tv_report.zip_size
        candidate["zipFileName"] = tv_report.zip_file_name

    plan = rehearsal_engine.plan_rehearsal(candidate, baseline)
    if plan["decision"] != rehearsal_engine.DECISION_ALLOW:
        return [], "REHEARSAL-PLAN-REFUSED", "; ".join(plan["reasons"])[: contract.MAX_MESSAGE_LEN]

    try:
        report = rehearsal_engine.execute_rehearsal(
            root, candidate, baseline, plan,
            exe_src=tv_report.exe_path,
            zip_path=tv_report.zip_path if include_zip else None,
            zip_expected=None,
            manifest_path=tv_report.manifest_path,
            signature_path=tv_report.signature_path,
            max_zip_bytes=max_zip_bytes,
            max_entry_bytes=max_entry_bytes)
    except rehearsal_engine.RehearsalError as exc:
        return [], ERR_REHEARSAL_ENGINE_FAILED, _bounded_text("rehearsal failed: %s" % exc,
                                                              contract.MAX_MESSAGE_LEN)
    except OSError as exc:
        return [], ERR_REHEARSAL_ENGINE_FAILED, _bounded_text(
            "rehearsal infrastructure error: %s" % exc, contract.MAX_MESSAGE_LEN)

    if report.get("overall") != "PASS":
        return [], ERR_REHEARSAL_ENGINE_FAILED, "rehearsal engine reported a non-PASS outcome"
    engine_checks = [_check_record(c["name"], c["status"] == "PASS", c["detail"])
                     for c in report.get("checks", [])]
    return engine_checks, None, "rehearsal engine executed every stage"


def run(requests_dir: str, store_dir: str, *,
        retention_days: Optional[int] = DEFAULT_RETENTION_DAYS,
        dry_run: bool = False,
        publish_file_mode: Optional[int] = None,
        publish_group=None,
        lock_timeout: Optional[float] = None,
        artifacts_dir: Optional[str] = None,
        trust_key_path: Optional[str] = None,
        rehearsal_root: Optional[str] = None,
        baseline_json_path: Optional[str] = None,
        require_uid: Optional[int] = None,
        max_exe_bytes: int = tv.DEFAULT_MAX_EXE_BYTES,
        max_zip_bytes: int = tv.DEFAULT_MAX_ZIP_BYTES,
        max_entry_bytes: int = tv.DEFAULT_MAX_ENTRY_BYTES) -> dict:
    """Execute ONE processing pass. Returns the report dict.

    Raises ProcessorError for infrastructure failures (missing/unwritable
    protected store, missing request area, lock timeout, unexpected store
    errors, misconfigured trust key/baseline/UID gate) - the caller must treat
    any exception as failure, never success.
    """
    # ---- configuration validation (fail closed) ----
    if retention_days is not None:
        if isinstance(retention_days, bool) or not isinstance(retention_days, int) \
                or retention_days < 0:
            raise ProcessorError("retention_days must be a non-negative integer or None")
    if lock_timeout is not None:
        if isinstance(lock_timeout, bool) or not isinstance(lock_timeout, (int, float)) \
                or lock_timeout <= 0:
            raise ProcessorError("lock_timeout must be a positive number of seconds")
    if publish_file_mode is not None or publish_group is not None:
        # The store itself fails closed on non-POSIX when a policy is configured;
        # the failure surfaces here as an infrastructure error (exit 1).
        store.configure_publication_permissions(publish_file_mode, publish_group)
    if lock_timeout is not None:
        store.configure_lock_timeout(lock_timeout)
    if not isinstance(requests_dir, str) or not requests_dir:
        raise ProcessorError("requests_dir must be a non-empty path")
    if not isinstance(store_dir, str) or not store_dir:
        raise ProcessorError("store_dir must be a non-empty path")
    if os.path.abspath(requests_dir) == os.path.abspath(store_dir):
        raise ProcessorError("the request area and the protected store must be distinct directories")
    for name, cap in (("max_exe_bytes", max_exe_bytes),
                      ("max_zip_bytes", max_zip_bytes),
                      ("max_entry_bytes", max_entry_bytes)):
        value = locals()[name]
        if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
            raise ProcessorError("%s must be a positive integer" % name)
    if require_uid is not None:
        # An identity gate that cannot be enforced is worse than none: fail
        # closed rather than silently ignore it.
        if os.name != "posix" or not hasattr(os, "getuid"):
            raise ProcessorError("--require-uid is only enforceable on POSIX; "
                                 "refusing to run unenforced")
        if os.getuid() != require_uid:
            raise ProcessorError("processor runs as uid %d, not the required uid %d "
                                 "(fail closed)" % (os.getuid(), require_uid))

    # ---- precondition: the protected store must already exist (never created here) ----
    if not os.path.isdir(store_dir):
        raise ProcessorError("the protected results directory %r is not present; "
                             "refusing to create it (installation is a separate, "
                             "authorized step)" % store_dir)
    if not os.path.isdir(requests_dir):
        raise ProcessorError("the staging request area %r is not present; an absent "
                             "request area cannot prove that no requests exist "
                             "(fail closed)" % requests_dir)

    # ---- trusted-verification configuration (fail closed when absent) ----
    trust_key_bytes = _read_trust_key_bytes(trust_key_path)
    baseline_identity = _load_baseline_identity(baseline_json_path)
    backend = tv.detect_backend()  # None => artifact checks fail closed

    counts = {key: 0 for key in _COUNT_KEYS}
    processed_ids: List[str] = []
    quarantined_files: List[str] = []
    conflict_ids: List[str] = []

    # ---- rebuild cross-pass dedup state from the protected store ----
    record_store, identity_store, unexpected_store = build_dedup_state(store_dir)

    # ---- intake classification of the (untrusted) staging request area ----
    decisions = intake.intake_scan(requests_dir, record_store, identity_store)

    # ---- STEP 69B.2.1 crash-window recovery (never in a dry run) ----
    # Requests whose recorded lifecycle state is non-terminal are re-admitted so
    # an interrupted pass cannot strand them at UNKNOWN forever; terminal
    # records stay DUPLICATE and are never reprocessed.
    if not dry_run:
        _re_admit_interrupted_requests(decisions, requests_dir, store_dir)

    for decision in decisions:
        outcome = decision.outcome
        if outcome == intake.ACCEPT:
            counts["accept"] += 1
            obj = decision.raw_state
            if obj is None:  # defensive: ACCEPT always carries the parsed object
                raise ProcessorError("intake accepted a request without parsed content")
            filename = decision.filename

            # Independent request-level STRUCTURAL authentication battery.
            checks = authenticate_request(obj, filename)

            store_result = None
            if not dry_run:
                try:
                    store_result = store.write_initial_result(store_dir, obj)
                except (store.ResultStoreError, OSError) as exc:
                    if _classify_store_failure(exc) == "conflict":
                        counts["conflict"] += 1
                        conflict_ids.append(str(decision.request_id))
                        if contract.is_safe_child_name(filename):
                            raw, _reason = _read_request_bytes(
                                os.path.join(requests_dir, filename))
                            qname = quarantine_content(
                                store_dir, filename, intake.CONFLICT,
                                decision.reasons, raw)
                            if qname:
                                counts["quarantined"] += 1
                                quarantined_files.append(qname)
                        continue
                    raise ProcessorError("store failure while recording request %s: %s"
                                         % (decision.request_id, exc))

                # Forward lifecycle: RUNNING, then the earned terminal state.
                try:
                    store.transition_result(store_dir, str(decision.request_id),
                                            contract.STATE_RUNNING)
                except (store.ResultStoreError, OSError) as exc:
                    if "terminal" not in str(exc):
                        raise ProcessorError("store failure transitioning request %s to RUNNING: %s"
                                             % (decision.request_id, exc))
                    # The result is already terminal: a previous pass earned the
                    # verdict. Never overwrite it; count as already resolved.
                    counts["already_resolved"] += 1
                    continue

                # C5 operation-bound: the recorded result must echo the exact
                # requested operation (operation separation).
                recorded_op = ""
                if isinstance(store_result, dict):
                    recorded_op = str(store_result.get("operation", ""))
                op_ok = recorded_op == obj.get("operation")
                checks.append(_check_record(
                    "operation-bound", op_ok,
                    "recorded result echoes operation %r" % _bounded_text(str(obj.get("operation")))
                    if op_ok else
                    "recorded operation %r does not match requested %r"
                    % (_bounded_text(recorded_op), _bounded_text(str(obj.get("operation"))))))

                # ---- TRUSTED ARTIFACT VERIFICATION (the actual operation) ----
                # This is where a request-only path ends: without verified
                # artifacts there are no artifact checks, the mandatory set is
                # incomplete, and the verdict is FAIL - never PASS.
                tv_report = tv.verify_staged_artifacts(
                    artifacts_dir, obj, trust_key_bytes,
                    backend=backend,
                    max_exe_bytes=max_exe_bytes,
                    max_zip_bytes=max_zip_bytes,
                    max_entry_bytes=max_entry_bytes)
                for check in tv_report.checks:
                    checks.append(_check_record(check["name"],
                                                check["status"] == "PASS",
                                                check["detail"]))

                # ---- ACTUAL DEPLOYMENT REHEARSAL (rehearsal operations) ----
                rehearsal_error_code: Optional[str] = None
                rehearsal_message = ""
                if obj.get("operation") == contract.OPERATION_REHEARSAL:
                    if tv_report.overall != "PASS":
                        rehearsal_error_code = "REHEARSAL-BLOCKED-UNVERIFIED-ARTIFACTS"
                        rehearsal_message = ("rehearsal was NOT executed: the staged "
                                             "artifacts did not verify, so there is no "
                                             "authenticated candidate to rehearse")
                    elif rehearsal_root is None:
                        rehearsal_error_code = ERR_REHEARSAL_ROOT_UNCONFIGURED
                        rehearsal_message = ("rehearsal was NOT executed: no protected "
                                             "rehearsal root is configured for this pass")
                    else:
                        engine_checks, engine_code, engine_message = _run_rehearsal_engine(
                            rehearsal_root, obj, tv_report, baseline_identity,
                            max_zip_bytes=max_zip_bytes,
                            max_entry_bytes=max_entry_bytes)
                        checks.extend(engine_checks)
                        rehearsal_error_code = engine_code
                        rehearsal_message = engine_message

                # ---- the earned verdict ----
                is_pass, error_code, message = _evaluate_verdict(
                    checks, obj.get("operation"), obj.get("includeZip"),
                    tv_report.error_code)
                if not is_pass and rehearsal_error_code:
                    # The rehearsal-specific code IS the precise diagnosis for
                    # a failed rehearsal: it states WHY there is no rehearsal
                    # verdict (blocked at the artifact gate, root unconfigured,
                    # or the engine failed). The generic verdict diagnostics
                    # are never lost - they remain in the message and the
                    # checks list. Fail-closed semantics are unchanged: this
                    # only relabels a FAIL errorCode, never the verdict.
                    error_code = rehearsal_error_code
                if not is_pass:
                    if rehearsal_message and rehearsal_message not in message:
                        message = "%s | %s" % (message, rehearsal_message)
                # STEP 69B.2.1: rehearsal results record the authenticated
                # baseline identity version so the Windows client can correlate
                # the rehearsal result against the exact baseline it expected
                # (pending-release.json baselineProductionVersion). Without a
                # configured baseline (first-install semantics) nothing is
                # recorded and the result's baselineVersion stays the empty
                # default.
                record_baseline_version = None
                if obj.get("operation") == contract.OPERATION_REHEARSAL:
                    if baseline_identity:
                        record_baseline_version = str(
                            baseline_identity.get("version") or "")
                try:
                    if is_pass:
                        store.transition_result(
                            store_dir, str(decision.request_id),
                            contract.STATE_PASS,
                            checks=checks,
                            baseline_version=record_baseline_version,
                            message=_bounded_text(
                                message + " | structural request authentication, trusted "
                                "artifact verification (RSA-PSS-SHA256 signature over the "
                                "exact manifest bytes; EXE/ZIP identities from the actual "
                                "staged bytes)"
                                + (" | actual deployment rehearsal engine executed"
                                   if obj.get("operation") == contract.OPERATION_REHEARSAL
                                   else ""),
                                contract.MAX_MESSAGE_LEN))
                    else:
                        store.transition_result(
                            store_dir, str(decision.request_id),
                            contract.STATE_FAIL,
                            checks=checks,
                            baseline_version=record_baseline_version,
                            error_code=_bounded_text(error_code),
                            message=_bounded_text(message, contract.MAX_MESSAGE_LEN))
                except (store.ResultStoreError, OSError) as exc:
                    if "terminal" in str(exc):
                        counts["already_resolved"] += 1
                        continue
                    raise ProcessorError("store failure finalizing request %s: %s"
                                         % (decision.request_id, exc))

            if not dry_run and len(processed_ids) < 100:
                processed_ids.append(str(decision.request_id))

        elif outcome in (intake.MALFORMED, intake.CONFLICT, intake.UNSAFE_NAME):
            if outcome == intake.CONFLICT:
                counts["conflict"] += 1
                conflict_ids.append(str(decision.request_id))
            elif outcome == intake.MALFORMED:
                counts["malformed"] += 1
            else:
                counts["unsafe_name"] += 1
            if not dry_run and contract.is_safe_child_name(decision.filename):
                # Copy-only quarantine of the rejected content (the staging
                # original is never deleted or modified by this component).
                full = os.path.join(requests_dir, decision.filename)
                if os.path.isfile(full) and not os.path.islink(full):
                    raw, _reason = _read_request_bytes(full)
                    qname = quarantine_content(store_dir, decision.filename,
                                               outcome, decision.reasons, raw)
                    if qname:
                        counts["quarantined"] += 1
                        quarantined_files.append(qname)

        elif outcome == intake.DUPLICATE:
            counts["duplicate"] += 1

        elif outcome == intake.STALE:
            # Declared by the intake module but never emitted by its current
            # scan implementation (stale detection requires comparing against
            # the staged artifacts, which this identity cannot read). Counted
            # defensively; it would never be treated as success.
            counts["stale"] += 1

        else:
            # Unknown outcome: fail closed.
            raise ProcessorError("unknown intake outcome %r for file %r"
                                 % (outcome, decision.filename))

    # ---- retention sweep (embedded timestamps only) ----
    retention = None
    if retention_days is not None and not dry_run:
        quarantined, retained = store.retain_results(store_dir, retention_days)
        retention = {"quarantined": len(quarantined), "retained": len(retained)}

    report = {
        "dryRun": bool(dry_run),
        "counts": counts,
        "processedRequestIds": processed_ids,
        "conflictRequestIds": conflict_ids[:100],
        "quarantinedFiles": quarantined_files[:100],
        "unexpectedStoreEntries": unexpected_store[:100],
        "retention": retention,
        "intakeDecisions": len(decisions),
    }
    return report


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def _parse_octal(value: str) -> int:
    mode = int(value, 8)
    if not (0 <= mode <= 0o777):
        raise argparse.ArgumentTypeError("file mode must be in 0..0777")
    return mode


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        prog="ab_disk_results_process.py",
        description="Protected results processor for AB Disk Analyzer server "
                    "integration (runs under the restricted server identity). "
                    "A structurally valid request alone can NEVER produce a "
                    "PASS: the verdict requires the mandatory trusted "
                    "artifact checks (and, for rehearsal operations, the "
                    "actual rehearsal engine stages).")
    parser.add_argument("--requests-dir", required=True,
                        help="staging request area (untrusted input)")
    parser.add_argument("--store-dir", required=True,
                        help="protected results directory (must already exist)")
    parser.add_argument("--retention-days", type=int, default=DEFAULT_RETENTION_DAYS,
                        help="quarantine terminal results older than this many days "
                             "(by embedded completedUtc); -1 disables retention")
    parser.add_argument("--dry-run", action="store_true",
                        help="classify and report only; write NOTHING to the store")
    parser.add_argument("--publish-file-mode", type=_parse_octal, default=None,
                        help="POSIX mode for published result files (e.g. 0640); "
                             "default: private to the writer (0600)")
    parser.add_argument("--publish-group", default=None,
                        help="group name or numeric GID for published files")
    parser.add_argument("--lock-timeout", type=float, default=None,
                        help="store-lock acquisition timeout in seconds")
    parser.add_argument("--artifacts-dir", default=None,
                        help="protected staging artifacts directory holding the "
                             "canonical candidate files (ABDiskAnalyzer.exe, "
                             "ABDiskAnalyzer-<version>-win-x64.zip, latest.json, "
                             "latest.json.sig). Absent => every artifact check "
                             "fails closed and no request can ever PASS.")
    parser.add_argument("--trust-key", default=None,
                        help="path to the approved public trust key XML "
                             "(UpdateTrustKey). Absent => the trust-anchor "
                             "check fails closed.")
    parser.add_argument("--rehearsal-root", default=None,
                        help="protected temporary root for deployment rehearsals; "
                             "a per-requestId workspace is created inside it. "
                             "Absent => rehearsal requests fail closed.")
    parser.add_argument("--baseline-json", default=None,
                        help="path to the authenticated baseline identity JSON "
                             "(absent = first-install rehearsal semantics)")
    parser.add_argument("--require-uid", type=int, default=None,
                        help="refuse to process unless the effective POSIX uid "
                             "equals this value (fail-closed identity gate)")
    parser.add_argument("--max-exe-bytes", type=int,
                        default=tv.DEFAULT_MAX_EXE_BYTES)
    parser.add_argument("--max-zip-bytes", type=int,
                        default=tv.DEFAULT_MAX_ZIP_BYTES)
    parser.add_argument("--max-entry-bytes", type=int,
                        default=tv.DEFAULT_MAX_ENTRY_BYTES)
    args = parser.parse_args(argv)

    retention_days = None if args.retention_days < 0 else args.retention_days
    try:
        report = run(args.requests_dir, args.store_dir,
                     retention_days=retention_days,
                     dry_run=args.dry_run,
                     publish_file_mode=args.publish_file_mode,
                     publish_group=args.publish_group,
                     lock_timeout=args.lock_timeout,
                     artifacts_dir=args.artifacts_dir,
                     trust_key_path=args.trust_key,
                     rehearsal_root=args.rehearsal_root,
                     baseline_json_path=args.baseline_json,
                     require_uid=args.require_uid,
                     max_exe_bytes=args.max_exe_bytes,
                     max_zip_bytes=args.max_zip_bytes,
                     max_entry_bytes=args.max_entry_bytes)
    except ProcessorError as exc:
        print("PROCESSOR FAILED (infrastructure): %s" % exc)
        print("no success is established by a failed pass")
        return EXIT_INFRA
    except Exception as exc:  # fail closed: any unexpected error is a failure
        print("PROCESSOR FAILED (unexpected %s): %s" % (type(exc).__name__, exc))
        return EXIT_INFRA

    counts = report["counts"]
    print("processing pass complete: intake decisions=%d | accept=%d duplicate=%d "
          "conflict=%d malformed=%d unsafe-name=%d stale=%d quarantined=%d "
          "already-resolved=%d" % (report["intakeDecisions"], counts["accept"],
                                   counts["duplicate"], counts["conflict"],
                                   counts["malformed"], counts["unsafe_name"],
                                   counts["stale"], counts["quarantined"],
                                   counts["already_resolved"]))
    if report["conflictRequestIds"]:
        print("WARNING: identity CONFLICT(s) for requestId(s): %s - rejected content "
              "was quarantined BY COPY; established results were never overwritten"
              % ", ".join(report["conflictRequestIds"]))
    if report["unexpectedStoreEntries"]:
        print("WARNING: unexpected entr(ies) in the protected store (reported, never "
              "trusted or deleted): %s"
              % ", ".join(str(u.get("entry")) for u in report["unexpectedStoreEntries"]))
    if report["retention"] is not None:
        print("retention: quarantined=%d retained=%d"
              % (report["retention"]["quarantined"], report["retention"]["retained"]))
    if report["dryRun"]:
        print("dry run: nothing was written")
    # A pass that completed accounts for every request file; conflicts and
    # malformed content are accounted decisions, not infrastructure failures.
    # The VERDICTS recorded in the protected store are authoritative only when
    # read back from there by the restricted identity.
    return EXIT_OK


if __name__ == "__main__":
    sys.exit(main())