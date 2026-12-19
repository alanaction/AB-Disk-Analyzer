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
    filename is bound to the requestId and the requestId-named file can never
    be replaced by an UNRELATED identity once established;
  * malformed / oversize / credential-bearing / symlinked content is rejected
    fail closed;
  * retention and staleness decisions use the EMBEDDED content timestamps
    (startedUtc / completedUtc), never filesystem mtimes;
  * every mutation (write_initial_result / transition_result / retain_results)
    is serialized by an exclusive inter-process store lock (Step 69B.1.1), so
    competing writers can never read identical previous state and overwrite
    each other's decisions;
  * published result files carry the APPROVED publication permission policy
    (configure_publication_permissions) applied to the completed temp file
    BEFORE the atomic os.replace publishes it - os.chmod sets the mode exactly,
    so a restrictive umask cannot weaken it, and any permission/ownership
    failure fails closed. The default unconfigured policy keeps files private
    to the writer (0600) - safe everywhere; the production deployment
    configures abresults:abrelease-read 0640 (see INSTALLATION-PLAN.md).

This module is a LIBRARY. It performs no networking and executes nothing.
"""

from __future__ import annotations

import json
import os
import secrets
import time
from typing import Callable, Dict, List, Optional, Tuple

import ab_server_contract as contract


class ResultStoreError(RuntimeError):
    """Fail-closed store error (never raised for untrusted content - those are
    reported as verdicts, not exceptions, so a hostile file cannot crash the
    reader into an unchecked path)."""


# ---------------------------------------------------------------------------
# Publication permission policy (Step 69B.1.1 section 1)
# ---------------------------------------------------------------------------

_PUB_FILE_MODE: Optional[int] = None
_PUB_GROUP = None


def configure_publication_permissions(file_mode=None, group=None) -> None:
    """Set the publication permission policy applied to every result file
    BEFORE it is atomically published.

    file_mode: exact POSIX mode for published result files (e.g. 0o640), or
               None to keep the private writer default (0600, safe everywhere).
    group:     group NAME or numeric GID for published files, or None to keep
               the writer's primary group.

    Enforcement happens on the completed temp file BEFORE os.replace publishes
    it, so every transition of a published file preserves the policy (rename
    keeps the inode's mode/ownership; retention quarantines by rename only).
    os.chmod sets the mode EXACTLY, so a restrictive umask cannot weaken the
    final mode. Any permission/ownership error fails closed (ResultStoreError)
    and the unpublished temp file is removed. On non-POSIX platforms a
    configured policy FAILS CLOSED: ownership cannot be approved there, so the
    store refuses to publish with unapproved permissions rather than pretend.
    """
    global _PUB_FILE_MODE, _PUB_GROUP
    if file_mode is not None:
        if isinstance(file_mode, bool) or not isinstance(file_mode, int) \
                or not (0 <= file_mode <= 0o777):
            raise ResultStoreError("publication file_mode must be an integer in 0..0777")
    if group is not None and not isinstance(group, (int, str)):
        raise ResultStoreError("publication group must be a group name or numeric GID")
    if group is not None and isinstance(group, str) and not group.strip():
        raise ResultStoreError("publication group must not be empty")
    _PUB_FILE_MODE = file_mode
    _PUB_GROUP = group


def _resolve_group_gid(group) -> int:
    """Resolve a group name or numeric GID string to a numeric GID, failing
    closed when it cannot be resolved (an unresolvable group is never guessed)."""
    if isinstance(group, bool) or not isinstance(group, (int, str)):
        raise ResultStoreError("publication group must be a group name or numeric GID")
    if isinstance(group, int):
        return group
    text = str(group).strip()
    if text.isdigit():
        return int(text)
    try:
        import grp
        return grp.getgrnam(text).gr_gid
    except (KeyError, ImportError, OSError) as exc:
        raise ResultStoreError(
            "publication group %r could not be resolved to a GID" % (group,)) from exc


def _apply_publication_permissions(tmp_path: str) -> None:
    """Apply the configured publication policy to a completed temp file BEFORE
    it is atomically published. Fail closed: every permission/ownership error
    propagates as a ResultStoreError and the caller removes the temp file."""
    if _PUB_FILE_MODE is None and _PUB_GROUP is None:
        return  # no policy configured: the file stays private to the writer
    if os.name != "posix":
        raise ResultStoreError(
            "a publication permission policy is configured but platform %r cannot "
            "enforce POSIX ownership/mode publication; refusing to publish with "
            "unapproved permissions" % (os.name,))
    # Every permission/ownership failure is NORMALIZED into the documented
    # ResultStoreError (never suppressed, never ignored): an unprivileged
    # account chowning to a group it is not a member of gets EPERM, and an
    # unresolvable/foreign group name never resolves silently. The caller
    # (_atomic_write_json) removes the unpublished temp file, so the store
    # fails closed with no partial publication.
    if _PUB_FILE_MODE is not None:
        try:
            os.chmod(tmp_path, _PUB_FILE_MODE)  # chmod sets the mode exactly (umask-proof)
        except OSError as exc:
            raise ResultStoreError(
                "publication file mode %04o could not be applied: %s"
                % (_PUB_FILE_MODE, exc)) from exc
    if _PUB_GROUP is not None:
        try:
            os.chown(tmp_path, -1, _resolve_group_gid(_PUB_GROUP))
        except OSError as exc:
            raise ResultStoreError(
                "publication group %r could not be applied to a published file: %s"
                % (_PUB_GROUP, exc)) from exc


# ---------------------------------------------------------------------------
# Exclusive inter-process store lock (Step 69B.1.1 section 6)
# ---------------------------------------------------------------------------

_LOCK_NAME = ".ab-store.lock"
_LOCK_TIMEOUT_SECONDS = 30.0


def configure_lock_timeout(seconds) -> None:
    """Set the store-lock acquisition timeout (seconds). Tests use a short
    timeout to prove the fail-closed timeout path; production keeps the default."""
    global _LOCK_TIMEOUT_SECONDS
    if isinstance(seconds, bool) or not isinstance(seconds, (int, float)) or seconds <= 0:
        raise ResultStoreError("store lock timeout must be a positive number of seconds")
    _LOCK_TIMEOUT_SECONDS = float(seconds)


def _is_internal_entry(name: str) -> bool:
    """True for the store's own bookkeeping files (lock, atomic-write temps);
    these are never result entries and must never be reported as unexpected."""
    return name == _LOCK_NAME or name.startswith(".ab-tmp-")


def _lock_fd(fd: int) -> None:
    """Acquire an EXCLUSIVE, NON-BLOCKING advisory lock on the open fd."""
    if os.name == "posix":
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    else:
        import msvcrt
        os.lseek(fd, 0, os.SEEK_SET)
        msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)


def _unlock_fd(fd: int) -> None:
    try:
        if os.name == "posix":
            import fcntl
            fcntl.flock(fd, fcntl.LOCK_UN)
        else:
            import msvcrt
            os.lseek(fd, 0, os.SEEK_SET)
            msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
    except OSError:
        pass


class _StoreLock:
    """Exclusive inter-process lock that serializes every store mutation.

    The lock file lives INSIDE the protected results directory (owned by the
    restricted writer identity, private 0600), so it inherits the area's access
    control. POSIX flock and Windows mandatory LockFile both contend across
    separate open file descriptions even within one process, so competing
    writers (threads or processes) are genuinely serialized. Acquisition is a
    bounded retry loop: a timeout raises ResultStoreError (fail closed) rather
    than hanging forever on an abandoned lock holder.
    """

    def __init__(self, store_dir: str):
        self._path = os.path.join(store_dir, _LOCK_NAME)
        self._fd = -1

    def __enter__(self):
        deadline = time.monotonic() + _LOCK_TIMEOUT_SECONDS
        self._fd = os.open(self._path, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            while True:
                try:
                    _lock_fd(self._fd)
                    return self
                except OSError:
                    if time.monotonic() >= deadline:
                        raise ResultStoreError(
                            "timed out after %.1f seconds acquiring the store lock %s; "
                            "another writer is active or an abandoned lock was held"
                            % (_LOCK_TIMEOUT_SECONDS, self._path))
                    time.sleep(0.01)
        except BaseException:
            self._close_fd()
            raise

    def _close_fd(self) -> None:
        if self._fd >= 0:
            try:
                os.close(self._fd)
            except OSError:
                pass
            self._fd = -1

    def __exit__(self, exc_type, exc, tb):
        try:
            if self._fd >= 0:
                _unlock_fd(self._fd)
        finally:
            self._close_fd()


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
        # The completed file receives the APPROVED publication policy BEFORE it
        # is atomically published: os.chmod sets the mode exactly (umask-proof)
        # and os.chown assigns the approved group. os.replace then publishes the
        # very same inode, so the final file carries the approved permissions.
        # Any permission/ownership failure raises here (fail closed) and the
        # except-block below removes the unpublished temp file.
        _apply_publication_permissions(tmp)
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
    # The existence check and the write are ONE serialized critical section:
    # two concurrent initial requests for the same requestId can never both
    # establish ownership, and a conflicting identity can never silently
    # overwrite an established record.
    with _StoreLock(store_dir):
        existing = _read_bounded_json(path)
        if existing is not None:
            if contract.request_identity(request) != _identity_of(existing):
                raise ResultStoreError("a result already exists for this requestId with a different identity")
            return existing
        result = _build_initial_result(request)
        _atomic_write_json(path, result)
    return result


def _build_initial_result(request: dict) -> dict:
    request_id = request["requestId"]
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
    # The read-modify-write is ONE serialized critical section: competing
    # writers can never read identical previous state and silently overwrite
    # each other's decisions (terminal outcomes, lifecycle order).
    with _StoreLock(store_dir):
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
                # STEP 69B.2.1: a PASS must additionally carry EVERY check name
                # the contract mandates for this operation. The mandatory set is
                # recomputed from the RECORDED identity (never from caller
                # claims): a request-only record can never accumulate the
                # artifact/rehearsal names it never earned, and an unknown
                # operation has no mandatory set at all - it can never PASS.
                mandatory = contract.mandatory_checks(existing.get("operation"),
                                                     existing.get("includeZip"))
                if not mandatory:
                    raise ResultStoreError(
                        "refusing PASS: no mandatory check set exists for the "
                        "recorded operation")
                recorded_names = {c.get("name") for c in checks}
                missing = [name for name in mandatory if name not in recorded_names]
                if missing:
                    raise ResultStoreError(
                        "refusing PASS: mandatory checks missing: %s"
                        % ", ".join(missing[:12]))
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
    # STEP 69B.2.1 defense in depth: a PASS payload is authoritative only when
    # it carries EVERY check name the contract mandates for its operation. The
    # writer also refuses to record such a verdict, but the reader must never
    # trust a file claiming PASS without the earned evidence either.
    mandatory = contract.mandatory_checks(obj.get("operation"), obj.get("includeZip"))
    recorded_names = {c.get("name") for c in obj.get("checks", []) if isinstance(c, dict)}
    missing = [name for name in mandatory if name not in recorded_names]
    if not mandatory or missing:
        return {"verdict": contract.STATE_UNKNOWN,
                "reason": "PASS payload lacks earned mandatory checks: %s"
                          % (", ".join(missing[:12]) if missing else "no mandatory set"),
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
    # The whole sweep is serialized: retention can never race an active
    # operation (a result being written or transitioned mid-sweep).
    with _StoreLock(store_dir):
        for name in sorted(os.listdir(store_dir)):
            if _is_internal_entry(name):
                continue  # the store's own lock/temp files are not result entries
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
        if _is_internal_entry(name):
            continue  # the store's own lock/temp files are internal bookkeeping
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