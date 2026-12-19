"""ab_disk_results_process.py - protected results processor for AB Disk Analyzer
server integration (STEP 69B.2, section 6).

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
* This processor by design has NO access to the staged artifact bytes (the EXE,
  the ZIP, the manifest, the signature). The restricted identity that runs this
  component may traverse/read ONLY the request area; the artifacts remain
  abdeploy-owned and unreadable to it. Consequently a PASS verdict written by
  this component means REQUEST-LEVEL AUTHENTICATION ONLY:
    - the request satisfies the strict contract (whitelist fields, exact
      identity binding, bounded size, no credential content),
    - the request file is bound to its requestId by FILENAME
      (request-<requestId>.json),
    - the identity fields are internally coherent (operation, application,
      version, hash shapes, includeZip <-> zipSha256 rule),
    - the request is new (not a duplicate replay, not an identity conflict),
    - the operation recorded in the store matches the requested operation
      (a validation result can never satisfy a rehearsal requirement).
  It does NOT cryptographically verify any artifact bytes. The claimed hashes
  are recorded as CLAIMS bound to the request identity, never as facts verified
  by this component. Artifact verification is the job of the signed-validation
  service and the protected evidence handoff (INSTALLATION-PLAN.md sections
  5-7); nothing here may ever claim to have done it.
* A malformed, oversize, credential-bearing, unsafe-named or conflicting
  request NEVER produces a result record and never produces PASS. Rejected
  content is quarantined BY COPY into the protected area's rejected/
  directory (the processor can never delete or modify anything under staging -
  it has no write access there by design); the originals remain staging-owned.
* A result is authoritative only when read from the protected area and fully
  correlated against the exact requested identity (ab_result_store +
  ab_server_contract.correlate_result). This processor never synthesizes a
  verdict it has not earned: the store enforces forward-only lifecycle, PASS
  requires every recorded check to have passed, FAIL requires an errorCode.

LIFECYCLE
----------
PENDING (written by write_initial_result) -> RUNNING (processing begins) ->
terminal PASS / FAIL. Terminal results are never overwritten. Cross-pass
deduplication and conflict detection work by REBUILDING the intake identity
state from the protected store at every startup (scan_store), so replays and
conflicts are caught even though processed request files remain in staging
forever (the processor cannot remove them).

RETENTION
---------
retain_results() quarantines (by rename, never by silent deletion) terminal
results whose EMBEDDED completedUtc is older than the configured window.
Non-terminal results and unparseable timestamps are always retained.

EXIT CODES
----------
0  the pass completed: every request file found was accounted for
   (processed, quarantined or deduplicated), no infrastructure failure.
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
from typing import Dict, List, Optional, Tuple

# Bootstrap sibling imports: the processor must work however it is launched
# (systemd ExecStart, plain interpreter, or `python -I`, which does NOT
# prepend the script's directory to sys.path).
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import ab_server_contract as contract
import ab_request_intake as intake
import ab_result_store as store


EXIT_OK = 0
EXIT_INFRA = 1
EXIT_USAGE = 2

DEFAULT_RETENTION_DAYS = 90

# Outcome counter keys (report["counts"]).
_COUNT_KEYS = ("accept", "duplicate", "conflict", "malformed", "unsafe_name",
               "stale", "quarantined", "already_resolved")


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


# ---------------------------------------------------------------------------
# Request-level authentication (the ONLY scope this component may claim)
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
    """Run the full request-level check battery for an ACCEPTED request.

    Returns the checks list (bounded by the store). Every check is an honest
    record of what THIS component verified; nothing here verifies artifact
    bytes, and no check may claim to.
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


def run(requests_dir: str, store_dir: str, *,
        retention_days: Optional[int] = DEFAULT_RETENTION_DAYS,
        dry_run: bool = False,
        publish_file_mode: Optional[int] = None,
        publish_group=None,
        lock_timeout: Optional[float] = None) -> dict:
    """Execute ONE processing pass. Returns the report dict.

    Raises ProcessorError for infrastructure failures (missing/unwritable
    protected store, missing request area, lock timeout, unexpected store
    errors) - the caller must treat any exception as failure, never success.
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

    # ---- precondition: the protected store must already exist (never created here) ----
    if not os.path.isdir(store_dir):
        raise ProcessorError("the protected results directory %r is not present; "
                             "refusing to create it (installation is a separate, "
                             "authorized step)" % store_dir)
    if not os.path.isdir(requests_dir):
        raise ProcessorError("the staging request area %r is not present; an absent "
                             "request area cannot prove that no requests exist "
                             "(fail closed)" % requests_dir)

    counts = {key: 0 for key in _COUNT_KEYS}
    processed_ids: List[str] = []
    quarantined_files: List[str] = []
    conflict_ids: List[str] = []

    # ---- rebuild cross-pass dedup state from the protected store ----
    record_store, identity_store, unexpected_store = build_dedup_state(store_dir)

    # ---- intake classification of the (untrusted) staging request area ----
    decisions = intake.intake_scan(requests_dir, record_store, identity_store)

    for decision in decisions:
        outcome = decision.outcome
        if outcome == intake.ACCEPT:
            counts["accept"] += 1
            obj = decision.raw_state
            if obj is None:  # defensive: ACCEPT always carries the parsed object
                raise ProcessorError("intake accepted a request without parsed content")
            filename = decision.filename

            # Independent request-level authentication battery.
            checks = authenticate_request(obj, filename)
            failed = [c for c in checks if c["status"] != contract.STATE_PASS]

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
                failed = [c for c in checks if c["status"] != contract.STATE_PASS]

                try:
                    if failed:
                        first_failed = failed[0]["name"]
                        store.transition_result(
                            store_dir, str(decision.request_id),
                            contract.STATE_FAIL,
                            checks=checks,
                            error_code="REQUEST-%s" % first_failed.upper(),
                            message="request-level authentication failed: %s"
                                    % "; ".join(c["name"] for c in failed))
                    else:
                        store.transition_result(
                            store_dir, str(decision.request_id),
                            contract.STATE_PASS,
                            checks=checks,
                            message=("request-level authentication complete (contract, "
                                     "filename binding, identity coherence, dedup state, "
                                     "operation separation). This component does NOT verify "
                                     "artifact bytes; claimed hashes are claims bound to the "
                                     "request identity, not server-verified facts."))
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
                    "Verdicts are REQUEST-LEVEL AUTHENTICATION ONLY - this "
                    "component never verifies artifact bytes.")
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
    args = parser.parse_args(argv)

    retention_days = None if args.retention_days < 0 else args.retention_days
    try:
        report = run(args.requests_dir, args.store_dir,
                     retention_days=retention_days,
                     dry_run=args.dry_run,
                     publish_file_mode=args.publish_file_mode,
                     publish_group=args.publish_group,
                     lock_timeout=args.lock_timeout)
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
    return EXIT_OK


if __name__ == "__main__":
    sys.exit(main())