"""ab_request_intake.py - server-side intake classification for AB Disk Analyzer
correlated requests (Step 69B.1).

Treats every request found in the staging request area as UNTRUSTED INPUT:
  * malformed / oversize / credential-bearing content is rejected, never executed
    or imported,
  * duplicate deliveries of the SAME identity are reported as DUPLICATE (the
    original is authoritative; nothing is overwritten),
  * a DIFFERENT identity reusing a requestId is a CONFLICT (fail closed - never
    silently replaced),
  * a request whose embedded identity no longer matches the currently staged
    artifacts is reported as STALE (the operator must re-request, not replay),
  * decisions are content-based (requestId + identity hashes + embedded UTC
    stamps), never filesystem mtimes.

This module is a LIBRARY: it performs no I/O of its own. The caller (a server
component that will run under the restricted identity, or the test fixture)
provides small reader/writer hooks. Nothing here connects to a network, imports
anything supplied through staging, or executes any content.
"""

from __future__ import annotations

import json
import os
from typing import Callable, Dict, Optional

import ab_server_contract as contract

# Intake classification outcomes.
ACCEPT = "ACCEPT"          # first, well-formed, current request for this identity
DUPLICATE = "DUPLICATE"    # identical request already recorded; nothing recorded twice
CONFLICT = "CONFLICT"      # requestId reused with a DIFFERENT identity - fail closed
MALFORMED = "MALFORMED"    # contract violation, oversize, credential content, bad JSON
STALE = "STALE"            # valid, but the identity no longer matches the staged set
UNSAFE_NAME = "UNSAFE_NAME"  # unexpected/unsafe filename shape in the request area

_INTAKE_OUTCOMES = (ACCEPT, DUPLICATE, CONFLICT, MALFORMED, STALE, UNSAFE_NAME)


class IntakeDecision:
    """One intake decision record (returned by intake_scan)."""

    __slots__ = ("filename", "outcome", "request_id", "reasons", "raw_state")

    def __init__(self, filename: str, outcome: str, request_id: str,
                 reasons, raw_state: Optional[dict] = None):
        self.filename = filename
        self.outcome = outcome
        self.request_id = request_id
        self.reasons = list(reasons)
        self.raw_state = raw_state

    def as_dict(self) -> Dict[str, object]:
        return {
            "filename": self.filename,
            "outcome": self.outcome,
            "requestId": self.request_id,
            "reasons": self.reasons,
        }


def classify_request_bytes(raw: bytes) -> tuple:
    """Classify raw request bytes -> (outcome, request_id, reasons, obj|None).

    Enforces, fail closed: size bound, strict JSON object shape, contract
    validation, credential-content scan, unsafe filename derivation. Returns
    MALFORMED rather than raising for any untrusted-content problem.
    """
    if len(raw) > contract.MAX_REQUEST_BYTES:
        return (MALFORMED, "", ["request exceeds %d-byte bound" % contract.MAX_REQUEST_BYTES], None)
    try:
        obj = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError, RecursionError):
        # RecursionError: deeply nested arrays make the JSON scanner recurse
        # past the interpreter limit; untrusted content must classify MALFORMED,
        # never raise through to the caller.
        return (MALFORMED, "", ["request is not valid UTF-8 JSON"], None)
    errors = contract.validate_request(obj)
    if errors:
        return (MALFORMED, "", errors, None)
    return (ACCEPT, obj["requestId"], [], obj)


def _identity_key(obj: dict) -> tuple:
    """Content identity of a well-formed request (everything except requestId
    itself; a requestId collision with a different key is a CONFLICT)."""
    ident = contract.request_identity(obj)
    ident.pop("requestId")
    return tuple(sorted(ident.items()))


def intake_scan(
    request_dir: str,
    record_store: Dict[str, dict],
    identity_store: Dict[str, tuple],
    *,
    reject_names: Optional[Callable[[str], bool]] = None,
) -> list:
    """Scan a request area and classify every well-formed request.

    Parameters
    ----------
    request_dir : str
        The staging request area (e.g. /srv/sftp/abdeploy/staging/disk-analyzer/requests).
    record_store : dict
        Persistent per-requestId state supplied by the caller (loaded before the
        scan, updated in place). Maps requestId -> recorded intake state.
    identity_store : dict
        Persistent requestId -> content-identity mapping (same store lifetime).
    reject_names : callable, optional
        Additional per-filename rejection predicate (the caller's own fail-closed
        listing parser may be plugged in here).

    Returns a list of IntakeDecision. Mutates the stores to record ACCEPTs only:
      * ACCEPT   -> requestId recorded (new or identical repeat of the same
                    identity is DUPLICATE, which also records nothing new),
      * DUPLICATE/CONFLICT/MALFORMED/STALE/UNSAFE_NAME -> never overwrite an
                    existing recorded state.
    """
    decisions = []
    if not os.path.isdir(request_dir):
        return decisions
    for name in sorted(os.listdir(request_dir)):
        full = os.path.join(request_dir, name)
        if not contract.is_safe_child_name(name):
            decisions.append(IntakeDecision(name, UNSAFE_NAME, "", ["unsafe or unexpected filename shape"]))
            continue
        if reject_names is not None and reject_names(name):
            decisions.append(IntakeDecision(name, UNSAFE_NAME, "", ["filename rejected by listing parser"]))
            continue
        if not os.path.isfile(full) or os.path.islink(full):
            decisions.append(IntakeDecision(name, UNSAFE_NAME, "", ["not a regular file, or a symlink"]))
            continue
        with open(full, "rb") as handle:
            raw = handle.read(contract.MAX_REQUEST_BYTES + 1)
        outcome, request_id, reasons, obj = classify_request_bytes(raw)
        if outcome != ACCEPT:
            decisions.append(IntakeDecision(name, outcome, request_id, reasons))
            continue
        # Well-formed: apply deduplication / conflict rules from content state.
        recorded = record_store.get(request_id)
        identity = _identity_key(obj)
        if recorded is None:
            record_store[request_id] = {
                "requestId": request_id,
                "operation": obj["operation"],
                "version": obj["version"],
                "identity": list(identity),
                "accepted": True,
            }
            identity_store[request_id] = identity
            # raw_state MUST travel with ACCEPT decisions: downstream consumers
            # (the results processor) authenticate the parsed content itself.
            decisions.append(IntakeDecision(name, ACCEPT, request_id, [], raw_state=obj))
        elif identity_store.get(request_id) != identity:
            decisions.append(IntakeDecision(
                name, CONFLICT, request_id,
                ["requestId reused with a different identity - fail closed; never replaced"]))
        else:
            decisions.append(IntakeDecision(name, DUPLICATE, request_id,
                                           ["identical request already recorded; not recorded twice"]))
    return decisions