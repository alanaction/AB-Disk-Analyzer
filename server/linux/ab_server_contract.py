r"""ab_server_contract.py - shared request/result contract for AB Disk Analyzer
server integration (Step 69B.1).

Pure standard library. Windows PowerShell 5.1 side mirrors this contract in
tools\ (ReleaseConfiguration.ps1 / Stage-Release.ps1 / Manage-Release.ps1);
SERVER-INTEGRATION-CONTRACT.md is the canonical schema document.

SECURITY MODEL (see SERVER-INTEGRATION-CONTRACT.md sections 2-4):
  * Requests are UNTRUSTED INPUTS written by the SFTP upload account (abdeploy)
    into the staging request area. They are validated strictly (whitelist fields,
    exact identity binding) but a request alone never establishes success.
  * Results are AUTHORITATIVE only when written by the restricted server-side
    identity into the protected results area (/results/disk-analyzer/), where the
    staging account has read-only access. A result is trusted ONLY after full
    correlation against the exact requested identity.
  * Legacy trigger files (VALIDATE / DEPLOY-DRYRUN) keep working for the existing
    production pipeline, but an un-correlated legacy request NEVER establishes
    automated success under this workflow.
  * Filesystem mtimes are never trusted; every staleness/duplicate decision is
    content-based (requestId, identity hashes, embedded UTC timestamps).

This module is a LIBRARY only. Nothing here connects to a server, imports anything
supplied through staging, or executes any external content.
"""

from __future__ import annotations

import hashlib
import re
import secrets
from typing import Any, Dict, List, Optional, Tuple

# ---------------------------------------------------------------------------
# Contract constants (single source of truth; mirrored in ReleaseConfiguration.ps1)
# ---------------------------------------------------------------------------

# STEP 69B.2.1: schema 2. The Step 69B.2 processor could establish a request-only
# PASS without verifying any artifact bytes; schema 2 makes every historical
# schema-1 request AND result structurally invalid on BOTH sides, so a
# request-only PASS record created under the incomplete contract can never be
# confused with, or reused to authorize, a schema-2 operation. Under schema 2 a
# PASS result may only be written after the operation was ACTUALLY performed and
# its authoritative evidence verified (see ab_trusted_validation.py).
SCHEMA_VERSION = 2
APPLICATION = "AB Disk Analyzer"

OPERATION_VALIDATE = "validate"
OPERATION_REHEARSAL = "rehearsal"
OPERATIONS = (OPERATION_VALIDATE, OPERATION_REHEARSAL)

# Lifecycle states for server results. PENDING/RUNNING are non-terminal;
# PASS/FAIL are terminal verdicts; UNKNOWN is a terminal "cannot establish"
# verdict that must NEVER be treated as success.
STATE_PENDING = "PENDING"
STATE_RUNNING = "RUNNING"
STATE_PASS = "PASS"
STATE_FAIL = "FAIL"
STATE_UNKNOWN = "UNKNOWN"
RESULT_STATES = (STATE_PENDING, STATE_RUNNING, STATE_PASS, STATE_FAIL, STATE_UNKNOWN)
TERMINAL_STATES = (STATE_PASS, STATE_FAIL, STATE_UNKNOWN)

# Only forward transitions are permitted; a result may never move backwards or
# be replaced by an unrelated operation (enforced by ab_result_store).
STATE_ORDER = {
    STATE_PENDING: 0,
    STATE_RUNNING: 1,
    STATE_PASS: 2,
    STATE_FAIL: 2,
    STATE_UNKNOWN: 2,
}

# Bounded sizes (mirror ReleaseConfiguration.ps1 contract limits).
MAX_REQUEST_BYTES = 16384          # 16 KiB - a request is a small JSON object
MAX_RESULT_BYTES = 65536           # 64 KiB - a result may carry a bounded checks[]
MAX_CHECKS = 200
MAX_MESSAGE_LEN = 4096
MAX_FIELD_LEN = 512

# Request IDs: 128 bits from a CSPRNG -> lowercase hex, 32 chars.
REQUEST_ID_RE = re.compile(r"^[0-9a-f]{32}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
VERSION_RE = re.compile(r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$")
UTC_STAMP_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")

# Request whitelist (STRICT: unknown top-level fields are rejected - the request
# area is staging-owned and therefore untrusted input).
REQUEST_FIELDS = (
    "schemaVersion", "requestId", "operation", "application", "version",
    "requestedUtc", "manifestSha256", "signatureSha256", "exeSha256",
    "zipSha256", "includeZip",
)

# Result whitelist (server-written; the Windows reader applies the same checks).
RESULT_FIELDS = (
    "schemaVersion", "requestId", "operation", "application", "version",
    "result", "startedUtc", "completedUtc", "manifestSha256", "signatureSha256",
    "exeSha256", "zipSha256", "includeZip", "baselineVersion", "checks",
    "errorCode", "message",
)

CHECK_FIELDS = ("name", "status", "detail")

# ---------------------------------------------------------------------------
# Mandatory check names (STEP 69B.2.1 sections 1/4/7)
#
# A result may establish PASS ONLY when it carries, for its operation, EVERY
# check named here with status PASS. The Windows authorization gate
# (tools\Manage-Release.ps1 Get-ExternalStageEvidence) requires the same names:
# a structurally valid request alone can NEVER satisfy them, because the
# artifact-evidence checks below are only ever recorded after the actual
# operation was performed and its authoritative evidence verified. The names
# are mirrored in tools\ReleaseConfiguration.ps1.
# ---------------------------------------------------------------------------

# Request-level structural checks (recorded for every accepted request; they
# establish nothing on their own - the artifact/rehearsal checks below are
# what a PASS result must additionally carry).
STRUCTURAL_CHECKS = (
    "contract-valid",
    "filename-bound",
    "identity-coherent",
    "zip-metadata-consistent",
    "operation-bound",
)

# Artifact-trust checks (validate AND rehearsal operations): produced only by
# ab_trusted_validation after the detached signature was verified over the exact
# manifest bytes and the artifact identities were established from those bytes.
ARTIFACT_CHECKS = (
    "trust-anchor-valid",
    "signature-verified",
    "manifest-authenticated",
    "exe-identity-verified",
)

# Rehearsal-engine checks: produced only when ab_deployment_rehearsal
# ACTUALLY executed every stage to completion inside the protected root.
REHEARSAL_ENGINE_CHECKS = (
    "baseline-captured",
    "backup-created",
    "deployment-simulated",
    "deployment-verified",
    "publication-simulated",
    "post-publication-verified",
    "rollback-exercised",
    "restoration-verified",
)


def mandatory_checks(operation: Any, include_zip: Any) -> Tuple[str, ...]:
    """The exact set of check names a terminal PASS result for this operation
    must carry (every name present AND PASS). Fail closed on unknown input."""
    if operation == OPERATION_VALIDATE:
        names = list(STRUCTURAL_CHECKS) + list(ARTIFACT_CHECKS)
        if include_zip is True:
            names.append("zip-verified")
        return tuple(names)
    if operation == OPERATION_REHEARSAL:
        names = list(STRUCTURAL_CHECKS) + list(ARTIFACT_CHECKS)
        if include_zip is True:
            names.append("zip-verified")
        names.extend(REHEARSAL_ENGINE_CHECKS)
        return tuple(names)
    return ()  # unknown operation: no check set can ever authorize a PASS

# Credential-like content must never appear in requests or results (the same
# fail-closed spirit as tools\Update-Changelog.ps1). Patterns are deliberately
# conservative: they can only cause a rejection, never a bypass.
_CREDENTIAL_PATTERNS = (
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    re.compile(r"(?i)\bpassword\s*[:=]\s*\S"),
    re.compile(r"(?i)\bapi[_-]?key\s*[:=]\s*\S"),
    re.compile(r"(?i)\btoken\s*[:=]\s*[0-9a-zA-Z]{16,}"),
    re.compile(r"(?i)\bbearer\s+[0-9a-zA-Z._\-]{16,}"),
)


class ContractError(ValueError):
    """Raised when untrusted content violates the contract (fail closed)."""


# ---------------------------------------------------------------------------
# Identity helpers
# ---------------------------------------------------------------------------

def new_request_id() -> str:
    """Generate a unique, unpredictable request ID (128 bits, lowercase hex)."""
    return secrets.token_hex(16)


def _is_sha256(value: Any) -> bool:
    return isinstance(value, str) and SHA256_RE.match(value) is not None


def _is_utc(value: Any) -> bool:
    if not isinstance(value, str) or UTC_STAMP_RE.match(value) is None:
        return False
    # Format check plus real calendar validity (rejects 2026-99-99T99:99:99Z).
    try:
        from datetime import datetime, timezone
        datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError:
        return False
    return True


def _has_credential_content(value: str) -> bool:
    return any(p.search(value) for p in _CREDENTIAL_PATTERNS)


def _check_unknown_fields(obj: Dict[str, Any], allowed: Tuple[str, ...]) -> List[str]:
    errors: List[str] = []
    for key in obj:
        if key not in allowed:
            errors.append("unknown field: %r" % key)
    return errors


def _check_strings(obj: Dict[str, Any], errors: List[str]) -> None:
    for key, value in obj.items():
        if isinstance(value, str) and _has_credential_content(value):
            errors.append("credential-like content in field %r" % key)


# ---------------------------------------------------------------------------
# Request contract (Windows -> server; staging area is UNTRUSTED input)
# ---------------------------------------------------------------------------

def validate_request(obj: Any) -> List[str]:
    """Return a list of violation strings; an EMPTY list means valid.

    Never raises on malformed structure - callers treat a non-empty list as
    rejection. Strict whitelist: unknown fields are violations.
    """
    errors: List[str] = []
    if not isinstance(obj, dict):
        return ["request is not a JSON object"]
    errors.extend(_check_unknown_fields(obj, REQUEST_FIELDS))
    # Credential scan runs on the raw object FIRST, so credential-bearing
    # content is always reported even when other violations exist.
    _check_strings(obj, errors)
    for required in ("schemaVersion", "requestId", "operation", "application",
                     "version", "requestedUtc", "manifestSha256",
                     "signatureSha256", "exeSha256", "includeZip"):
        if required not in obj:
            errors.append("missing field: %s" % required)
    if errors:
        return errors

    if obj["schemaVersion"] != SCHEMA_VERSION:
        errors.append("unsupported schemaVersion: %r" % obj["schemaVersion"])
    if not isinstance(obj["requestId"], str) or REQUEST_ID_RE.match(obj["requestId"]) is None:
        errors.append("requestId is not 32 lowercase hex characters")
    if obj["operation"] not in OPERATIONS:
        errors.append("operation must be one of %r" % (OPERATIONS,))
    if obj["application"] != APPLICATION:
        errors.append("application identity mismatch")
    if not isinstance(obj["version"], str) or VERSION_RE.match(obj["version"]) is None:
        errors.append("version is not a numeric x.y.z triple")
    if not _is_utc(obj["requestedUtc"]):
        errors.append("requestedUtc is not a valid yyyy-MM-ddTHH:mm:ssZ stamp")
    for hash_field in ("manifestSha256", "signatureSha256", "exeSha256"):
        if not _is_sha256(obj.get(hash_field)):
            errors.append("%s is not 64 lowercase hex characters" % hash_field)
    include_zip = obj.get("includeZip")
    if not isinstance(include_zip, bool):
        errors.append("includeZip must be a JSON boolean")
    else:
        if include_zip:
            if not _is_sha256(obj.get("zipSha256")):
                errors.append("zipSha256 is required (64 lowercase hex) when includeZip is true")
        else:
            if "zipSha256" in obj and obj["zipSha256"] is not None:
                # A request that does not include the ZIP must not pin one.
                errors.append("zipSha256 must be absent or null when includeZip is false")
    _check_strings(obj, errors)
    return errors


def request_identity(obj: Dict[str, Any]) -> Dict[str, str]:
    """Extract the exact release-candidate identity a request binds to.

    Used for correlation: a result authorizes ONLY the identity it echoes.
    """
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
# Result contract (server -> Windows; authoritative only in the protected area)
# ---------------------------------------------------------------------------

def validate_result(obj: Any) -> List[str]:
    """Return a list of violation strings; an EMPTY list means valid."""
    errors: List[str] = []
    if not isinstance(obj, dict):
        return ["result is not a JSON object"]
    errors.extend(_check_unknown_fields(obj, RESULT_FIELDS))
    # Credential scan runs on the raw object FIRST (see validate_request).
    _check_strings(obj, errors)
    for required in ("schemaVersion", "requestId", "operation", "application",
                     "version", "result", "startedUtc"):
        if required not in obj:
            errors.append("missing field: %s" % required)
    if errors:
        return errors

    if obj["schemaVersion"] != SCHEMA_VERSION:
        errors.append("unsupported schemaVersion: %r" % obj["schemaVersion"])
    if not isinstance(obj["requestId"], str) or REQUEST_ID_RE.match(obj["requestId"]) is None:
        errors.append("requestId is not 32 lowercase hex characters")
    if obj["operation"] not in OPERATIONS:
        errors.append("operation must be one of %r" % (OPERATIONS,))
    if obj["application"] != APPLICATION:
        errors.append("application identity mismatch")
    if not isinstance(obj["version"], str) or VERSION_RE.match(obj["version"]) is None:
        errors.append("version is not a numeric x.y.z triple")
    if obj["result"] not in RESULT_STATES:
        errors.append("result state must be one of %r" % (RESULT_STATES,))
    if not _is_utc(obj["startedUtc"]):
        errors.append("startedUtc is not a valid stamp")
    completed = obj.get("completedUtc")
    if obj["result"] in TERMINAL_STATES:
        if not _is_utc(completed):
            errors.append("completedUtc is required (valid stamp) for terminal states")
    else:
        if completed is not None:
            errors.append("completedUtc must be null for non-terminal states")
    for hash_field in ("manifestSha256", "signatureSha256", "exeSha256"):
        if not _is_sha256(obj.get(hash_field)):
            errors.append("%s is not 64 lowercase hex characters" % hash_field)
    include_zip = obj.get("includeZip")
    if not isinstance(include_zip, bool):
        errors.append("includeZip must be a JSON boolean")
    else:
        if include_zip and not _is_sha256(obj.get("zipSha256")):
            errors.append("zipSha256 is required when includeZip is true")
        if not include_zip and obj.get("zipSha256") is not None:
            errors.append("zipSha256 must be null when includeZip is false")
    if not isinstance(obj.get("baselineVersion"), str):
        errors.append("baselineVersion must be a string")
    checks = obj.get("checks")
    if not isinstance(checks, list):
        errors.append("checks must be a list")
    else:
        if len(checks) > MAX_CHECKS:
            errors.append("checks list exceeds %d entries" % MAX_CHECKS)
        for i, check in enumerate(checks):
            if not isinstance(check, dict):
                errors.append("checks[%d] is not an object" % i)
                continue
            errors.extend("checks[%d]: %s" % (i, e)
                          for e in _check_unknown_fields(check, CHECK_FIELDS))
            for key in ("name", "status"):
                if not isinstance(check.get(key), str) or not check.get(key):
                    errors.append("checks[%d].%s must be a non-empty string" % (i, key))
            if "status" in check and check["status"] not in (STATE_PASS, STATE_FAIL):
                errors.append("checks[%d].status must be PASS or FAIL" % i)
            detail = check.get("detail")
            if detail is not None:
                if not isinstance(detail, str) or len(detail) > MAX_FIELD_LEN:
                    errors.append("checks[%d].detail must be a string <= %d chars" % (i, MAX_FIELD_LEN))
    message = obj.get("message")
    if message is not None and (not isinstance(message, str) or len(message) > MAX_MESSAGE_LEN):
        errors.append("message must be a string <= %d chars or null" % MAX_MESSAGE_LEN)
    error_code = obj.get("errorCode")
    if error_code is not None and (not isinstance(error_code, str) or len(error_code) > MAX_FIELD_LEN):
        errors.append("errorCode must be a string <= %d chars or null" % MAX_FIELD_LEN)
    _check_strings(obj, errors)
    return errors


def correlate_result(result: Dict[str, Any], request: Dict[str, Any]) -> List[str]:
    """Return a list of correlation failures between a result and its request.

    A result may establish success ONLY when this returns empty AND the result
    was read from the PROTECTED area by the restricted identity. Every identity
    field must match the exact requested identity - a result for a previous
    release, a different operation, or a different candidate never authorizes
    the current request. A rehearsal result can never satisfy a validation
    requirement and vice versa (operation is part of the identity).
    """
    failures: List[str] = []
    rid = request_identity(request)
    for field in ("requestId", "operation", "application", "version",
                  "manifestSha256", "signatureSha256", "exeSha256",
                  "zipSha256", "includeZip"):
        if field == "includeZip":
            got = "true" if result.get("includeZip") is True else "false"
        else:
            got = "" if result.get(field) is None else str(result.get(field, ""))
        want = rid[field]
        if got != want:
            failures.append("result.%s (%r) does not match request (%r)" % (field, got, want))
    if result.get("result") not in TERMINAL_STATES:
        failures.append("result state %r is not terminal" % result.get("result"))
    return failures


# ---------------------------------------------------------------------------
# Path / name safety (staging content is untrusted; reject unsafe shapes)
# ---------------------------------------------------------------------------

def is_safe_child_name(name: Any) -> bool:
    """Fail-closed child-name check shared by listing parsers.

    Rejects: non-strings, empty names, '.'/'..', anything containing a path
    separator, absolute paths, drive letters, backslashes, control characters,
    and names whose length exceeds the field bound. Mirrors the shared
    fail-closed listing parser in the Windows tooling.
    """
    if not isinstance(name, str) or not name:
        return False
    if len(name) > MAX_FIELD_LEN:
        return False
    if name in (".", ".."):
        return False
    if any(ch in name for ch in ("/", "\\")):
        return False
    if any(ord(ch) < 0x20 for ch in name):
        return False
    if re.match(r"^[A-Za-z]:", name):
        return False
    return True


def expected_request_filename(request_id: str) -> str:
    if not isinstance(request_id, str) or REQUEST_ID_RE.match(request_id) is None:
        raise ContractError("requestId is not valid; refusing to build a filename")
    return "request-%s.json" % request_id


def expected_result_filename(request_id: str) -> str:
    if not isinstance(request_id, str) or REQUEST_ID_RE.match(request_id) is None:
        raise ContractError("requestId is not valid; refusing to build a filename")
    return "result-%s.json" % request_id


def file_sha256(path: str) -> str:
    """SHA-256 of a local file, streamed (used by tests and the store)."""
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(65536), b""):
            digest.update(block)
    return digest.hexdigest()


def utc_now_stamp() -> str:
    from datetime import datetime, timezone
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")