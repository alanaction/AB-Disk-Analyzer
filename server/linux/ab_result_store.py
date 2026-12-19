"""ab_result_store.py - authoritative server-result writer/reader for AB Disk
Analyzer protected results (Step 69B.1).

This is the component that will run under the RESTRICTED server-side identity
(proposed 'abresults', see INSTALLATION-PLAN.md) to maintain
/result files in the protected area (/srv/sftp/abdeploy/results/disk-analyzer/
inside the chroot, SFTP-visible as /results/disk-analyzer/).

Design guarantees (mirrored by tests test_contract.py):
  * every write is ATOMIC: content is written to a unique temp file in the
    store directory, fsync'ed, then os.replace'd into place;
  * lifecycle is FORWARD-ONLY: PENDING -> RUNNING -> terminal, never backwards,
    never sideways (PASS cannot become FAIL via a second write), and an existing
    result can never be silently overwritten by an unrelated request because the
    filename is bound to the requestId and the payload is contract-validated
    first;
  * malformed / oversize / credential-bearing / symlinked content is rejected
    fail closed;
  * retention and staleness decisions use the EMBEDDED content timestamps
    (startedUtc / completedUtc), never filesystem mtimes.

This module is a LIBRARY. It performs no networking and executes nothing.
"""

from __future__ import annotations

import json
import os
import secrets
from typing import Callable, Dict, List, Optional, Tuple

import ab_server_contract as contract


class ResultStoreError(RuntimeError):
    """Fail-closed store error (never raised for untrusted content - those are
    reported as verdicts, not exceptions, so a hostile file cannot crash the
    reader into an unchecked path)."""


def _atomic_write_json(path: str, obj: dict) -> None:
    """Write obj as JSON to path atomically (unique temp + fsync + os.replace)."""
    directory = os.path.dirname(path) or "."
    tmp = os.path.join(directory, ".ab-tmp-%s.json" % secrets.token_hex(8))
    data = json.dumps(obj, ensure_ascii=True, sort_keys=True,
                      separators=(",", ":")).encode("utf-8")
    if len(data) > contract.MAX_RESULT_BYTES:
        raise ResultStoreError("refusing to write result exceeding %d-byte bound"
                               % contract.MAX_RESULT_BYTES)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(data)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    # Directory durability (POSIX); a no-op on Windows.
    try:
        dir_fd = os.open(directory, os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except OSError:
        pass


def _read_bounded_json(path: str) -> Optional[dict]:
    """Read at most MAX_RESULT_BYTES+1; return parsed object or None."""
    try:
        if os.path.islink(path):
            return None
        with open(path, "rb") as handle:
            raw = handle.read(contract.MAX_RESULT_BYTES + 1)
    except OSError:
        return None
    if len(raw) > contract.MAX_RESULT_BYTES:
        return None
    try:
        obj = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    return obj if isinstance(obj, dict) else None


# ---------------------------------------------------------------------------
# Writer side (restricted identity)
# ---------------------------------------------------------------------------

def write_initial_result(store_dir: str, request: dict) -> dict:
    """Create the PENDING result for a validated request (fail closed if the
    request is malformed, if the store directory is missing, or if a result for
    this requestId already exists with DIFFERENT identity content)."""
    errors = contract.validate_request(request)
    if errors:
        raise ResultStoreError("request failed contract validation: %s" % "; ".join(errors[:5]))
    if not os.path.isdir(store_dir):
        raise ResultStoreError("protected results directory is not present (refusing to create it)")
    request_id = request["requestId"]
    path = os.path.join(store_dir, contract.expected_result_filename(request_id))
    existing = _read_bounded_json(path)
    if existing is not None:
        if contract.request_identity(request) != _identity_of(existing):
            raise ResultStoreError("a result already exists for this requestId with a different identity")
        return existing
    result = {
        "schemaVersion": contract.SCHEMA_VERSION,
        "requestId": request_id,
        "operation": request["operation"],
        "application": request["application"],
        "version": request["version"],
        "result": contract.STATE_PENDING,
        "startedUtc": contract.utc_now_stamp(),
        "completedUtc": None,
        "manifestSha256": request["manifestSha256"],
        "signatureSha256": request["signatureSha256"],
        "exeSha256": request["exeSha256"],
        "zipSha256": request.get("zipSha256"),
        "includeZip": bool(request["includeZip"]),
        "baselineVersion": "",
        "checks": [],
        "errorCode": None,
        "message": "awaiting server processing",
    }
    _atomic_write_json(path, result)
    return result


def transition_result(store_dir: str, request_id: str, new_state: str,
                      *, checks: Optional[List[dict]] = None,
                      baseline_version: Optional[str] = None,
                      error_code: Optional[str] = None,
                      message: Optional[str] = None) -> dict:
    """Advance a result through its forward-only lifecycle.

    Raises ResultStoreError when the transition is not forward, when the state
    is unknown, or when the target state lacks required fields. Never moves a
    terminal result to another terminal state.
    """
    if new_state not in contract.RESULT_STATES:
        raise ResultStoreError("unknown result state %r" % (new_state,))
    path = os.path.join(store_dir, contract.expected_result_filename(request_id))
    existing = _read_bounded_json(path)
    if existing is None:
        raise ResultStoreError("no result exists for requestId %s" % request_id)
    order_old = contract.STATE_ORDER[existing["result"]]
    order_new = contract.STATE_ORDER[new_state]
    if new_state in contract.TERMINAL_STATES and existing["result"] in contract.TERMINAL_STATES:
        raise ResultStoreError("terminal result %r cannot be overwritten with %r"
                               % (existing["result"], new_state))
    if order_new < order_old:
        raise ResultStoreError("backward transition %r -> %r refused"
                               % (existing["result"], new_state))
    updated = dict(existing)
    updated["result"] = new_state
    if new_state in contract.TERMINAL_STATES:
        updated["completedUtc"] = contract.utc_now_stamp()
        if new_state == contract.STATE_PASS:
            # A PASS verdict requires every recorded check to have passed.
            if not checks or any(c.get("status") != contract.STATE_PASS for c in checks):
                raise ResultStoreError("refusing PASS: checks are missing or not all PASS")
        if new_state == contract.STATE_FAIL and not error_code:
            raise ResultStoreError("refusing FAIL without an errorCode")
    if checks is not None:
        if len(checks) > contract.MAX_CHECKS:
            raise ResultStoreError("checks list exceeds bound")
        for c in checks:
            if not isinstance(c, dict) or set(c) - set(contract.CHECK_FIELDS):
                raise ResultStoreError("invalid check record")
            if c.get("status") not in (contract.STATE_PASS, contract.STATE_FAIL):
                raise ResultStoreError("invalid check status")
        updated["checks"] = checks
    if baseline_version is not None:
        updated["baselineVersion"] = baseline_version
    if error_code is not None:
        updated["errorCode"] = error_code
    if message is not None:
        if len(message) > contract.MAX_MESSAGE_LEN:
            raise ResultStoreError("message exceeds bound")
        updated["message"] = message
    _atomic_write_json(path, updated)
    return updated


def _identity_of(obj: dict) -> dict:
    """Identity projection of a result/request record for comparison."""
    return {
        "requestId": str(obj.get("requestId", "")),
        "operation": str(obj.get("operation", "")),
        "application": str(obj.get("application", "")),
        "version": str(obj.get("version", "")),
        "manifestSha256": str(obj.get("manifestSha256", "")),
        "signatureSha256": str(obj.get("signatureSha256", "")),
        "exeSha256": str(obj.get("exeSha256", "")),
        "zipSha256": "" if obj.get("zipSha256") is None else str(obj.get("zipSha256", "")),
        "includeZip": "true" if obj.get("includeZip") else "false",
    }


# ---------------------------------------------------------------------------
# Reader side (Windows retrieval / restricted-identity verification)
# ---------------------------------------------------------------------------

def verdict_for(store_dir: str, request_id: str, request: Optional[dict] = None) -> dict:
    """Read the authoritative verdict for a requestId; NEVER synthesizes PASS.

    Returns a dict with keys:
      verdict:  PASS | FAIL | UNKNOWN | MISSING
      reason:   human-readable explanation
      result:   the parsed result object or None

    Rules (fail closed):
      * missing file                         -> UNKNOWN (never PASS; a missing
        result alone does not prove a request was never received),
      * malformed / oversize / credential-bearing -> UNKNOWN,
      * non-terminal state                    -> UNKNOWN (in progress),
      * FAIL or contract violation             -> FAIL,
      * PASS only when the payload is valid, terminal, and (when the request is
        supplied) fully correlated against the exact requested identity - a
        rehearsal result can never satisfy a validation requirement and vice
        versa because operation is part of the identity.
    """
    path = os.path.join(store_dir, contract.expected_result_filename(request_id))
    obj = _read_bounded_json(path)
    if obj is None:
        return {"verdict": contract.STATE_UNKNOWN,
                "reason": "no authoritative result found or result is malformed/oversized; "
                          "a missing result does not prove the request was never received",
                "result": None}
    errors = contract.validate_result(obj)
    if errors:
        return {"verdict": contract.STATE_UNKNOWN,
                "reason": "result failed contract validation: %s" % "; ".join(errors[:5]),
                "result": obj}
    state = obj["result"]
    if state in (contract.STATE_PENDING, contract.STATE_RUNNING):
        return {"verdict": contract.STATE_UNKNOWN,
                "reason": "result state is %s (in progress)" % state,
                "result": obj}
    if state == contract.STATE_FAIL:
        return {"verdict": contract.STATE_FAIL,
                "reason": "server reported FAIL (errorCode=%s)" % obj.get("errorCode"),
                "result": obj}
    # Terminal PASS: correlate against the exact requested identity when known.
    if request is not None:
        failures = contract.correlate_result(obj, request)
        if failures:
            return {"verdict": contract.STATE_UNKNOWN,
                    "reason": "result PASS failed correlation: %s" % "; ".join(failures[:5]),
                    "result": obj}
    return {"verdict": contract.STATE_PASS, "reason": "PASS verified against requested identity",
            "result": obj}


def retain_results(store_dir: str, max_age_days: int) -> Tuple[List[str], List[str]]:
    """Retention sweep based on EMBEDDED content timestamps, never mtimes.

    Removes (by quarantine rename into rejected/, never by silent deletion)
    terminal results whose completedUtc is older than max_age_days. Non-terminal
    results and unparseable timestamps are always retained (fail closed).

    Returns (quarantined_names, retained_names).
    """
    if max_age_days < 0:
        raise ResultStoreError("max_age_days must be >= 0")
    quarantined: List[str] = []
    retained: List[str] = []
    if not os.path.isdir(store_dir):
        return quarantined, retained
    import datetime
    cutoff = datetime.datetime.now(datetime.timezone.utc).timestamp() - (max_age_days * 86400)
    rejected_dir = os.path.join(store_dir, "rejected")
    for name in sorted(os.listdir(store_dir)):
        full = os.path.join(store_dir, name)
        if not contract.is_safe_child_name(name) or not (name.startswith("result-") and name.endswith(".json")):
            retained.append(name)
            continue
        obj = _read_bounded_json(full)
        if obj is None:
            retained.append(name)  # unparseable content is never discarded blindly
            continue
        completed = obj.get("completedUtc")
        if obj.get("result") not in contract.TERMINAL_STATES or not isinstance(completed, str):
            retained.append(name)
            continue
        try:
            stamp = datetime.datetime.strptime(completed, "%Y-%m-%dT%H:%M:%SZ").replace(
                tzinfo=datetime.timezone.utc).timestamp()
        except ValueError:
            retained.append(name)
            continue
        if stamp < cutoff:
            if not os.path.isdir(rejected_dir):
                os.makedirs(rejected_dir, exist_ok=True)
            os.replace(full, os.path.join(rejected_dir, name))
            quarantined.append(name)
        else:
            retained.append(name)
    return quarantined, retained


def scan_store(store_dir: str) -> Tuple[List[dict], List[dict]]:
    """Inventory a protected results directory.

    Returns (valid_results, unexpected_entries). Unexpected entries (names that
    are not result-<32hex>.json, symlinks, non-regular files, oversize or
    malformed payloads) are reported, never trusted or deleted by this module.
    """
    valid: List[dict] = []
    unexpected: List[dict] = []
    if not os.path.isdir(store_dir):
        return valid, [{"entry": store_dir, "reason": "directory not present"}]
    for name in sorted(os.listdir(store_dir)):
        full = os.path.join(store_dir, name)
        if not contract.is_safe_child_name(name):
            unexpected.append({"entry": name, "reason": "unsafe or unexpected filename"})
            continue
        expected_name = None
        if name.startswith("result-") and name.endswith(".json"):
            rid = name[len("result-"):-len(".json")]
            if contract.REQUEST_ID_RE.match(rid):
                expected_name = name
        if expected_name is None:
            unexpected.append({"entry": name, "reason": "not a result-<requestId>.json file"})
            continue
        obj = _read_bounded_json(full)
        if obj is None or contract.validate_result(obj):
            unexpected.append({"entry": name, "reason": "malformed, oversize or credential-bearing payload"})
            continue
        valid.append(obj)
    return valid, unexpected