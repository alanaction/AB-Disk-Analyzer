"""ab_trusted_validation.py - trusted server-side artifact validation.

STEP 69B.2.1 section 2. This is the TRUSTED component: it runs under the
restricted processor identity and independently establishes the identity of the
staged release candidate BEFORE any manifest field is trusted:

  1. The detached signature is verified (RSA-PSS-SHA256) over the EXACT bytes
     of latest.json using the approved public trust anchor. No manifest field
     is parsed as authoritative before this succeeds.
  2. The manifest is then authenticated field-by-field against the request
     identity and the actual staged bytes (EXE digest/size, ZIP digest/size).
  3. The portable ZIP is verified with the established ab_zip_verify module.

Design rules (permanent):
  - Established cryptographic implementations only. Two backends are supported:
    the `cryptography` module when importable, otherwise the system `openssl`
    CLI. If NEITHER is available there is no crypto backend and every
    signature-dependent check fails CLOSED - this module never produces a PASS
    without one. RSA math is never hand-rolled.
  - Bounded reads everywhere: the manifest/signature caps and the EXE/ZIP caps
    are enforced DURING the read (never after), symlinks are refused
    (O_NOFOLLOW + lstat), and the exact bytes verified are the exact bytes the
    processor hands to the remainder of the operation (the verified paths are
    exposed on the report).
  - Staged application files are NEVER executed and no staged module is ever
    imported. The ZIP is opened as data only.
  - Fail closed: every failure mode produces a FAIL check with a stable
    error code; nothing in this module can raise a PASS into existence.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from typing import Any, Dict, List, Optional, Tuple

import ab_server_contract as contract
import ab_zip_verify as zv

# ---------------------------------------------------------------------------
# Bounds (fail-closed caps; enforced during reads, never from declared sizes)
# ---------------------------------------------------------------------------

MAX_MANIFEST_BYTES = 262144            # 256 KiB - latest.json is small JSON
MAX_SIGNATURE_BYTES = 65536            # 64 KiB - a base64 signature blob
DEFAULT_MAX_EXE_BYTES = 512 * 1024 * 1024
DEFAULT_MAX_ZIP_BYTES = 256 * 1024 * 1024
DEFAULT_MAX_ENTRY_BYTES = 512 * 1024 * 1024

# Canonical staged artifact names (Stage-Release.ps1 contract). These are the
# ONLY names this module resolves inside the artifacts directory.
EXE_FILE_NAME = "ABDiskAnalyzer.exe"
MANIFEST_FILE_NAME = "latest.json"
SIGNATURE_FILE_NAME = "latest.json.sig"
ZIP_FILE_NAME_TEMPLATE = "ABDiskAnalyzer-{version}-win-x64.zip"

TRUST_KEY_ORIGIN_TEST = "test"
TRUST_KEY_ORIGIN_PROD = "prod"
MIN_TRUST_KEY_BITS = 3072

# Manifest top-level whitelist (the tooling that produces it is trusted; the
# BYTES it produced are still verified, and unknown fields are refused).
MANIFEST_FIELDS = (
    "application", "version", "releaseDate", "downloadUrl",
    "releaseNotesUrl", "sha256", "fileSize", "mandatory", "changelog",
    "zipSha256", "zipSize",
)
MANIFEST_URL_HOST = "abservers.com"

_PSS_BIT_RE = re.compile(r"Public-Key:\s*\((\d+)\s*bit\)")


class TrustedValidationError(RuntimeError):
    """Configuration-level failure (never raised for content problems: those
    are reported as FAIL checks, fail closed)."""


class TrustAnchorError(TrustedValidationError):
    """The public trust key material was rejected (fail closed)."""


# ---------------------------------------------------------------------------
# Crypto backends (pluggable, fail closed)
# ---------------------------------------------------------------------------

class CryptoBackend:
    """Interface: RSA public key size extraction + RSA-PSS-SHA256 verify."""

    name = "none"

    def rsa_public_key_bits(self, spki_der: bytes) -> int:
        raise NotImplementedError

    def verify_pss_sha256(self, spki_der: bytes, message: bytes,
                           signature: bytes) -> bool:
        raise NotImplementedError


class CryptographyBackend(CryptoBackend):
    """Backend backed by the `cryptography` module (when installed)."""

    name = "cryptography"

    def __init__(self, module: Any) -> None:
        self._crypto = module

    def _load(self, spki_der: bytes):
        from cryptography.hazmat.primitives.serialization import (
            load_der_public_key,
        )
        return load_der_public_key(spki_der)

    def rsa_public_key_bits(self, spki_der: bytes) -> int:
        try:
            from cryptography.hazmat.primitives.asymmetric import rsa
            key = self._load(spki_der)
            if isinstance(key, rsa.RSAPublicKey):
                return int(key.key_size)
        except Exception:
            pass
        return 0  # fail closed: unknown shape => 0 bits => anchor check FAILs

    def verify_pss_sha256(self, spki_der: bytes, message: bytes,
                           signature: bytes) -> bool:
        try:
            from cryptography.hazmat.primitives import hashes
            from cryptography.hazmat.primitives.asymmetric import padding
            key = self._load(spki_der)
            key.verify(
                signature,
                message,
                padding.PSS(
                    mgf=padding.MGF1(hashes.SHA256()),
                    # Matches the .NET convention: salt length == digest length
                    # (SHA-256 => 32 bytes), which is also the OpenSSL 3.x
                    # default for RSA-PSS with SHA-256.
                    salt_length=padding.PSS.DIGEST_LENGTH,
                ),
                hashes.SHA256(),
            )
            return True
        except Exception:
            # InvalidSignature, malformed key/signature, any backend error:
            # all fail closed to "not verified".
            return False


class OpenSslCliBackend(CryptoBackend):
    """Backend delegating every RSA operation to the system `openssl` CLI.

    The invocation is the empirically proven one:
        openssl dgst -sha256 -sigopt rsa_padding_mode:pss \
            -verify <pub.pem> -signature <sig.bin> <msg.bin>
    OpenSSL 3.x defaults the PSS salt length to the digest length (32 for
    SHA-256), matching the .NET verification contract; no explicit salt-length
    option is required or accepted here.
    """

    name = "openssl-cli"

    def __init__(self, openssl_path: str) -> None:
        self._openssl = openssl_path

    def _run(self, args: List[str], timeout: float = 60.0) -> Tuple[int, str]:
        proc = subprocess.run(
            [self._openssl] + args,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            timeout=timeout,
        )
        out = (proc.stdout or b"").decode("utf-8", "replace")
        err = (proc.stderr or b"").decode("utf-8", "replace")
        return proc.returncode, (out + "\n" + err)

    def _pem(self, spki_der: bytes) -> str:
        b64 = base64.b64encode(spki_der).decode("ascii")
        lines = [b64[i:i + 64] for i in range(0, len(b64), 64)]
        return ("-----BEGIN PUBLIC KEY-----\n" + "\n".join(lines)
                + "\n-----END PUBLIC KEY-----\n")

    def rsa_public_key_bits(self, spki_der: bytes) -> int:
        workdir = None
        try:
            workdir = tempfile.mkdtemp(prefix="abtv-")
            pem = os.path.join(workdir, "pub.pem")
            with open(pem, "wb") as handle:
                handle.write(self._pem(spki_der).encode("ascii"))
            _rc, text = self._run(["pkey", "-pubin", "-in", pem,
                                    "-noout", "-text"])
            match = _PSS_BIT_RE.search(text)
            if match is None:
                return 0
            return int(match.group(1))
        except Exception:
            return 0  # fail closed
        finally:
            if workdir is not None:
                shutil.rmtree(workdir, ignore_errors=True)

    def verify_pss_sha256(self, spki_der: bytes, message: bytes,
                           signature: bytes) -> bool:
        workdir = None
        try:
            workdir = tempfile.mkdtemp(prefix="abtv-")
            pem = os.path.join(workdir, "pub.pem")
            msg = os.path.join(workdir, "msg.bin")
            sig = os.path.join(workdir, "sig.bin")
            with open(pem, "wb") as handle:
                handle.write(self._pem(spki_der).encode("ascii"))
            with open(msg, "wb") as handle:
                handle.write(message)
            with open(sig, "wb") as handle:
                handle.write(signature)
            _rc, text = self._run([
                "dgst", "-sha256", "-sigopt", "rsa_padding_mode:pss",
                "-verify", pem, "-signature", sig, msg,
            ])
            # Fail closed: a PASS requires the explicit "Verified OK" marker.
            return "Verified OK" in text
        except Exception:
            return False  # fail closed (timeout, missing binary, any error)
        finally:
            if workdir is not None:
                shutil.rmtree(workdir, ignore_errors=True)


def detect_backend(openssl_path: Optional[str] = None) -> Optional[CryptoBackend]:
    """Return the best available backend, or None (=> everything fails closed).

    Preference order: `cryptography` module, then an explicit openssl path,
    then `openssl` on PATH. Detection never raises.
    """
    try:
        import cryptography as _crypto  # noqa: F401
        return CryptographyBackend(_crypto)
    except Exception:
        pass
    candidates: List[str] = []
    if openssl_path:
        candidates.append(openssl_path)
    found = shutil.which("openssl")
    if found:
        candidates.append(found)
    for candidate in candidates:
        try:
            if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                return OpenSslCliBackend(candidate)
        except OSError:
            continue
    return None


# ---------------------------------------------------------------------------
# Trust anchor
# ---------------------------------------------------------------------------

class TrustAnchor:
    """A parsed public trust key (the embedded/installed UpdateTrustKey XML)."""

    __slots__ = ("key_origin", "spki_der")

    def __init__(self, key_origin: str, spki_der: bytes) -> None:
        self.key_origin = key_origin
        self.spki_der = spki_der


def parse_trust_key(raw: bytes) -> TrustAnchor:
    """Parse the UpdateTrustKey XML. Raises TrustAnchorError on ANY problem.

    Accepted shape (mirrors the C# UpdateTrustKey resource):
        <UpdateTrustKey keyOrigin="test|prod">
          <PublicKey>base64-of-SPKI-DER</PublicKey>
        </UpdateTrustKey>
    """
    if raw is None or len(raw) == 0:
        raise TrustAnchorError("trust key material is empty")
    if len(raw) > MAX_MANIFEST_BYTES:
        raise TrustAnchorError("trust key material exceeds the size bound")
    try:
        root = ET.fromstring(raw)
    except ET.ParseError as exc:
        raise TrustAnchorError("trust key XML is malformed: %s" % exc) from exc
    if root.tag != "UpdateTrustKey":
        raise TrustAnchorError("trust key root element is not UpdateTrustKey")
    origin = root.attrib.get("keyOrigin")
    if origin not in (TRUST_KEY_ORIGIN_TEST, TRUST_KEY_ORIGIN_PROD):
        raise TrustAnchorError("trust key keyOrigin must be 'test' or 'prod'")
    node = root.find("PublicKey")
    if node is None or node.text is None:
        raise TrustAnchorError("trust key has no <PublicKey> element")
    cleaned = re.sub(r"\s+", "", node.text)
    if not cleaned:
        raise TrustAnchorError("trust key <PublicKey> is empty")
    try:
        spki = base64.b64decode(cleaned, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise TrustAnchorError("trust key <PublicKey> is not valid base64") from exc
    if not spki:
        raise TrustAnchorError("trust key public key decoded to zero bytes")
    return TrustAnchor(origin, spki)


# ---------------------------------------------------------------------------
# Bounded reads (fail closed; symlinks refused; caps enforced during read)
# ---------------------------------------------------------------------------

def _open_bounded(path: str, cap: int):
    st = os.lstat(path)  # a symlink must be refused, not followed
    if not stat.S_ISREG(st.st_mode):
        raise ValueError("not a regular file: %r" % path)
    if st.st_size > cap:
        raise ValueError("file size %d exceeds the %d-byte bound" % (st.st_size, cap))
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    fd = os.open(path, flags)
    return os.fdopen(fd, "rb")


def _read_bounded_bytes(path: str, cap: int) -> bytes:
    """Read a whole small file with a hard cap enforced DURING the read."""
    total = 0
    chunks: List[bytes] = []
    with _open_bounded(path, cap) as handle:
        while True:
            block = handle.read(65536)
            if not block:
                break
            total += len(block)
            if total > cap:
                raise ValueError("streamed content exceeds the %d-byte bound" % cap)
            chunks.append(block)
    st2 = os.lstat(path)
    if not stat.S_ISREG(st2.st_mode) or st2.st_size != total:
        raise ValueError("file changed during read (size instability)")
    return b"".join(chunks)


def _digest_bounded_file(path: str, cap: int) -> Tuple[str, int]:
    """SHA-256 + size of a larger file (EXE/ZIP), cap enforced during read."""
    digest = hashlib.sha256()
    total = 0
    with _open_bounded(path, cap) as handle:
        while True:
            block = handle.read(65536)
            if not block:
                break
            total += len(block)
            if total > cap:
                raise ValueError("streamed content exceeds the %d-byte bound" % cap)
            digest.update(block)
    st2 = os.lstat(path)
    if not stat.S_ISREG(st2.st_mode) or st2.st_size != total:
        raise ValueError("file changed during read (size instability)")
    return digest.hexdigest(), total


def _decode_signature_base64(raw: bytes) -> bytes:
    """Decode the .sig file: base64 of the raw RSA-PSS signature.

    The C# producer emits clean base64; whitespace is tolerated (the C#
    reader also tolerates it) but anything else fails closed.
    """
    if len(raw) == 0:
        raise ValueError("signature file is empty")
    cleaned = re.sub(rb"\s+", b"", raw)
    try:
        return base64.b64decode(cleaned, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ValueError("signature file is not valid base64") from exc


# ---------------------------------------------------------------------------
# The verification report
# ---------------------------------------------------------------------------

class ArtifactVerificationReport:
    """Structured outcome of one trusted verification run (never a boolean).

    `checks` carries every check this module produced (the four mandatory
    ARTIFACT_CHECK names, plus "zip-verified" when includeZip, plus the
    ab_zip_verify evidence checks when the ZIP was verified). `overall` is
    PASS only when EVERY check recorded here is PASS.
    """

    def __init__(self) -> None:
        self.checks: List[Dict[str, str]] = []
        self.error_code: Optional[str] = None
        self.message: str = ""
        # Verified paths (the exact bytes verified are the bytes the processor
        # must reuse downstream - the rehearsal engine re-hashes these same
        # files against the identity established here).
        self.manifest_path: Optional[str] = None
        self.signature_path: Optional[str] = None
        self.exe_path: Optional[str] = None
        self.zip_path: Optional[str] = None
        # Verified identity (populated only when overall == "PASS").
        self.version: str = ""
        self.exe_sha256: str = ""
        self.exe_size: int = -1
        self.zip_sha256: str = ""
        self.zip_size: int = -1
        self.zip_file_name: str = ""
        self.manifest_obj: Optional[Dict[str, Any]] = None

    def add(self, name: str, ok: bool, detail: str = "") -> None:
        self.checks.append({
            "name": name,
            "status": "PASS" if ok else "FAIL",
            "detail": detail[: contract.MAX_FIELD_LEN],
        })

    @property
    def overall(self) -> str:
        if not self.checks:
            return "FAIL"  # no evidence at all can never be a PASS
        if all(c["status"] == "PASS" for c in self.checks):
            return "PASS"
        return "FAIL"

    def first_failure(self) -> Optional[Dict[str, str]]:
        for check in self.checks:
            if check["status"] != "PASS":
                return check
        return None

    def as_dict(self) -> Dict[str, Any]:
        return {
            "overall": self.overall,
            "checks": self.checks,
            "errorCode": self.error_code,
            "message": self.message[: contract.MAX_MESSAGE_LEN],
        }


def _fail_all_artifact_checks(report: ArtifactVerificationReport,
                               include_zip: bool, code: str, detail: str) -> None:
    names = list(contract.ARTIFACT_CHECKS)
    if include_zip:
        names.append("zip-verified")
    for name in names:
        report.add(name, False, detail[: contract.MAX_FIELD_LEN])
    report.error_code = code
    report.message = detail[: contract.MAX_MESSAGE_LEN]


# ---------------------------------------------------------------------------
# Manifest authentication (only ever called AFTER signature verification)
# ---------------------------------------------------------------------------

def _authenticate_manifest_fields(manifest: Dict[str, Any], request: Dict[str, Any],
                                   exe_digest: str, exe_size: int,
                                   zip_digest: Optional[str],
                                   zip_size: Optional[int]) -> List[str]:
    """Field-by-field authentication of the SIGNATURE-VERIFIED manifest.

    Returns a list of violation strings; empty means every field matched the
    request identity and the actual staged bytes.
    """
    errors: List[str] = []
    unknown = [key for key in manifest if key not in MANIFEST_FIELDS]
    if unknown:
        errors.append("manifest has unknown fields: %r" % sorted(unknown)[:8])
    for required in ("application", "version", "releaseDate", "downloadUrl",
                     "sha256", "fileSize", "mandatory", "changelog"):
        if required not in manifest:
            errors.append("manifest missing field: %s" % required)
    if errors:
        return errors

    if manifest["application"] != contract.APPLICATION:
        errors.append("manifest application identity mismatch")
    if manifest["version"] != request["version"]:
        errors.append("manifest version (%r) != request version (%r)"
                      % (manifest["version"], request["version"]))
    if not isinstance(manifest["version"], str) or contract.VERSION_RE.match(
            manifest["version"]) is None:
        errors.append("manifest version is not a numeric x.y.z triple")
    release_date = manifest["releaseDate"]
    if not isinstance(release_date, str) or \
            contract.UTC_STAMP_RE.match(release_date) is None:
        errors.append("manifest releaseDate is not a valid UTC stamp")
    for url_field in ("downloadUrl", "releaseNotesUrl"):
        url = manifest.get(url_field)
        if not isinstance(url, str) or not url.startswith("https://"):
            errors.append("manifest %s is not an https URL" % url_field)
        else:
            host = url.split("/")[2].lower().split(":")[0]
            # EXACT host match - never a substring check (abservers.com.evil.com
            # would pass a substring test).
            if host != MANIFEST_URL_HOST:
                errors.append("manifest %s host is not exactly %s"
                              % (url_field, MANIFEST_URL_HOST))
    # The hash the manifest pins for the EXE must equal the request's pin and
    # the ACTUAL staged EXE digest (lowercase hex throughout).
    pinned = manifest["sha256"]
    if not isinstance(pinned, str) or len(pinned) != 64:
        errors.append("manifest sha256 is not 64 characters")
    elif pinned.lower() != request["exeSha256"]:
        errors.append("manifest sha256 does not match the request's exeSha256 pin")
    elif pinned.lower() != exe_digest:
        errors.append("manifest sha256 does not match the actual staged EXE digest")
    file_size = manifest["fileSize"]
    if not isinstance(file_size, int) or isinstance(file_size, bool) or file_size <= 0:
        errors.append("manifest fileSize is not a positive integer")
    elif file_size != exe_size:
        errors.append("manifest fileSize (%d) != actual EXE size (%d)"
                      % (file_size, exe_size))
    if not isinstance(manifest["mandatory"], bool):
        errors.append("manifest mandatory is not a JSON boolean")
    changelog = manifest["changelog"]
    if not isinstance(changelog, list) or len(changelog) > 200:
        errors.append("manifest changelog is not a bounded list")
    else:
        for entry in changelog:
            if not isinstance(entry, str) or not entry:
                errors.append("manifest changelog contains a non-string entry")
                break
    # ZIP metadata: all-or-nothing pair, bound to the request and actual bytes.
    has_zip_sha = "zipSha256" in manifest
    has_zip_size = "zipSize" in manifest
    include_zip = request["includeZip"] is True
    if include_zip:
        if not (has_zip_sha and has_zip_size):
            errors.append("manifest is missing the ZIP metadata pair")
        else:
            zip_sha = manifest["zipSha256"]
            if not isinstance(zip_sha, str) or len(zip_sha) != 64:
                errors.append("manifest zipSha256 is not 64 characters")
            elif zip_sha.lower() != request["zipSha256"]:
                errors.append("manifest zipSha256 does not match the request pin")
            elif zip_sha.lower() != zip_digest:
                errors.append("manifest zipSha256 does not match the actual ZIP digest")
            zip_declared = manifest["zipSize"]
            if not isinstance(zip_declared, int) or isinstance(zip_declared, bool) \
                    or zip_declared <= 0:
                errors.append("manifest zipSize is not a positive integer")
            elif zip_declared != zip_size:
                errors.append("manifest zipSize (%d) != actual ZIP size (%d)"
                              % (zip_declared, zip_size))
    else:
        if has_zip_sha or has_zip_size:
            errors.append("manifest carries ZIP metadata but the request excludes the ZIP")
    return errors


# ---------------------------------------------------------------------------
# The trusted verification entry point
# ---------------------------------------------------------------------------

def verify_staged_artifacts(artifacts_dir: Optional[str],
                            request: Dict[str, Any],
                            trust_key_bytes: Optional[bytes],
                            *,
                            backend: Optional[CryptoBackend] = None,
                            openssl_path: Optional[str] = None,
                            max_manifest_bytes: int = MAX_MANIFEST_BYTES,
                            max_signature_bytes: int = MAX_SIGNATURE_BYTES,
                            max_exe_bytes: int = DEFAULT_MAX_EXE_BYTES,
                            max_zip_bytes: int = DEFAULT_MAX_ZIP_BYTES,
                            max_entry_bytes: int = DEFAULT_MAX_ENTRY_BYTES,
                            ) -> ArtifactVerificationReport:
    """Independently verify the staged candidate for ONE request.

    Parameters
    ----------
    artifacts_dir : str or None
        The protected staging directory holding the canonical artifact names.
        None means "not configured" => every artifact check fails closed.
    request : dict
        The authenticated request object (already contract-valid; the caller
        is responsible for that). Its identity pins are cross-checked against
        the ACTUAL bytes here, never trusted on their own.
    trust_key_bytes : bytes or None
        Raw UpdateTrustKey XML (the approved public anchor). None => fail
        closed on the trust-anchor check.
    backend : CryptoBackend or None
        Explicit backend override; None => auto-detect (fail closed if none).

    Returns an ArtifactVerificationReport. `overall == "PASS"` only when every
    check this run recorded is PASS; any missing artifact, bad signature,
    missing backend or identity mismatch is a FAIL. This function never raises
    for content problems.
    """
    report = ArtifactVerificationReport()
    include_zip = request.get("includeZip") is True
    version = request.get("version", "") if isinstance(request, dict) else ""

    if backend is None:
        backend = detect_backend(openssl_path)
    if backend is None:
        _fail_all_artifact_checks(
            report, include_zip, "NO-CRYPTO-BACKEND",
            "no cryptographic backend available (fail closed): install the "
            "'cryptography' module or make 'openssl' available to the processor")
        return report

    # -- 1. artifacts directory shape ------------------------------------
    if not isinstance(artifacts_dir, str) or not artifacts_dir:
        _fail_all_artifact_checks(
            report, include_zip, "ARTIFACTS-UNCONFIGURED",
            "artifacts directory is not configured for this processor")
        return report
    try:
        dir_st = os.lstat(artifacts_dir)
        if not stat.S_ISDIR(dir_st.st_mode):
            raise ValueError("artifacts path is not a directory")
    except (OSError, ValueError) as exc:
        _fail_all_artifact_checks(
            report, include_zip, "ARTIFACTS-UNAVAILABLE",
            "artifacts directory unavailable: %s" % exc)
        return report

    # -- 2. bounded reads of every artifact (symlinks refused) -------------
    manifest_bytes: Optional[bytes] = None
    signature_bytes: Optional[bytes] = None
    exe_digest: Optional[str] = None
    exe_size: Optional[int] = None
    zip_digest: Optional[str] = None
    zip_size: Optional[int] = None

    manifest_path = os.path.join(artifacts_dir, MANIFEST_FILE_NAME)
    signature_path = os.path.join(artifacts_dir, SIGNATURE_FILE_NAME)
    exe_path = os.path.join(artifacts_dir, EXE_FILE_NAME)
    zip_path = os.path.join(artifacts_dir,
                            ZIP_FILE_NAME_TEMPLATE.format(version=version))

    read_errors: List[str] = []

    def _try_read(label: str, path: str, cap: int, is_small: bool) -> None:
        nonlocal manifest_bytes, signature_bytes, exe_digest, exe_size
        nonlocal zip_digest, zip_size
        try:
            if is_small:
                data = _read_bounded_bytes(path, cap)
                if label == "manifest":
                    manifest_bytes = data
                else:
                    signature_bytes = data
            else:
                hex_digest, size = _digest_bounded_file(path, cap)
                if label == "exe":
                    exe_digest, exe_size = hex_digest, size
                else:
                    zip_digest, zip_size = hex_digest, size
        except (OSError, ValueError) as exc:
            read_errors.append("%s: %s" % (label, exc))

    _try_read("manifest", manifest_path, max_manifest_bytes, True)
    _try_read("signature", signature_path, max_signature_bytes, True)
    _try_read("exe", exe_path, max_exe_bytes, False)
    if include_zip:
        _try_read("zip", zip_path, max_zip_bytes, False)

    # -- 3. trust anchor ------------------------------------------------
    anchor_ok = False
    anchor_detail = ""
    spki_der: Optional[bytes] = None
    if trust_key_bytes is None:
        anchor_detail = "trust key is not configured (fail closed)"
    else:
        try:
            anchor = parse_trust_key(trust_key_bytes)
            bits = backend.rsa_public_key_bits(anchor.spki_der)
            if bits >= MIN_TRUST_KEY_BITS:
                anchor_ok = True
                spki_der = anchor.spki_der
                anchor_detail = "keyOrigin=%s, RSA %d bits" % (anchor.key_origin, bits)
            else:
                anchor_detail = ("trust anchor public key is only %d bits "
                                 "(minimum %d)" % (bits, MIN_TRUST_KEY_BITS))
        except TrustAnchorError as exc:
            anchor_detail = "trust anchor rejected: %s" % exc
    report.add("trust-anchor-valid", anchor_ok, anchor_detail)

    # -- 4. detached signature over the EXACT manifest bytes ----------------
    signature_ok = False
    signature_detail = ""
    if manifest_bytes is None:
        signature_detail = "manifest bytes unavailable; signature cannot be verified"
    elif signature_bytes is None:
        signature_detail = "signature file is missing"
    elif not anchor_ok or spki_der is None:
        signature_detail = "no usable trust anchor; signature cannot be verified"
    else:
        try:
            sig_raw = _decode_signature_base64(signature_bytes)
        except ValueError as exc:
            sig_raw = b""
            signature_detail = str(exc)
        if sig_raw and not signature_detail:
            signature_ok = backend.verify_pss_sha256(spki_der, manifest_bytes, sig_raw)
            if not signature_ok:
                signature_detail = "RSA-PSS-SHA256 verification FAILED over the manifest bytes"
            else:
                signature_detail = "RSA-PSS-SHA256 signature verified over the exact manifest bytes"
        elif signature_detail:
            pass  # detail already set above
        else:
            signature_detail = "signature decoded to zero bytes"
    # The request pins the signature file digest too; that pin is cross-checked
    # against the ACTUAL signature bytes here (request identity completeness).
    if signature_ok and signature_bytes is not None:
        actual_sig_digest = hashlib.sha256(signature_bytes).hexdigest()
        if actual_sig_digest != request.get("signatureSha256"):
            signature_ok = False
            signature_detail = "signature file digest does not match the request's signatureSha256 pin"
    report.add("signature-verified", signature_ok, signature_detail)

    # -- 5. manifest authentication (ONLY after the signature verified) -----
    manifest_ok = False
    manifest_detail = ""
    manifest_obj: Optional[Dict[str, Any]] = None
    if not signature_ok:
        manifest_detail = "manifest NOT authenticated: signature verification did not succeed"
    elif manifest_bytes is None:
        manifest_detail = "manifest bytes unavailable"
    elif hashlib.sha256(manifest_bytes).hexdigest() != request.get("manifestSha256"):
        # The request pins the exact manifest it expects; the staged manifest
        # must be those exact bytes (request identity completeness).
        manifest_detail = ("actual manifest digest does not match the request's "
                           "manifestSha256 pin")
    else:
        try:
            parsed = json.loads(manifest_bytes.decode("utf-8"))
        except (ValueError, UnicodeDecodeError) as exc:
            parsed = None
            manifest_detail = "manifest is not valid UTF-8 JSON: %s" % exc
        if parsed is not None:
            if not isinstance(parsed, dict):
                manifest_detail = "manifest is not a JSON object"
            else:
                manifest_obj = parsed
                violations = []
                if exe_digest is None or exe_size is None:
                    violations.append("actual EXE bytes unavailable for identity comparison")
                if include_zip and (zip_digest is None or zip_size is None):
                    violations.append("actual ZIP bytes unavailable for identity comparison")
                if not violations:
                    violations = _authenticate_manifest_fields(
                        parsed, request, exe_digest, exe_size,
                        zip_digest, zip_size)
                if violations:
                    manifest_detail = "; ".join(violations[:8])[: contract.MAX_FIELD_LEN]
                else:
                    manifest_ok = True
                    manifest_detail = "manifest authenticated against the request identity and actual bytes"
    report.add("manifest-authenticated", manifest_ok, manifest_detail)

    # -- 6. EXE identity (actual bytes vs manifest pin vs request pin) ------
    exe_ok = False
    exe_detail = ""
    if not manifest_ok:
        exe_detail = "EXE identity not established: manifest is not authenticated"
    elif exe_digest is None or exe_size is None:
        exe_detail = "actual EXE bytes unavailable"
    else:
        expected_sha = ""
        expected_size = -1
        try:
            expected_sha = str(manifest_obj["sha256"]).lower()
            expected_size = int(manifest_obj["fileSize"])
        except (KeyError, TypeError, ValueError):
            pass
        if expected_sha != request.get("exeSha256") or expected_sha != exe_digest:
            exe_detail = "EXE digest mismatch between manifest, request and actual bytes"
        elif expected_size != exe_size:
            exe_detail = "EXE size mismatch between manifest and actual bytes"
        else:
            exe_ok = True
            exe_detail = "actual EXE digest/size match the authenticated identity"
    report.add("exe-identity-verified", exe_ok, exe_detail)

    # -- 7. ZIP (established ab_zip_verify implementation) ------------------
    zip_ok = False
    zip_detail = ""
    if include_zip:
        if not manifest_ok:
            zip_detail = "ZIP not verified: manifest is not authenticated"
        elif zip_digest is None or zip_size is None:
            zip_detail = "actual ZIP bytes unavailable"
        else:
            expected = zv.ExpectedIdentity(
                contract.APPLICATION, request["version"], EXE_FILE_NAME,
                request["exeSha256"], exe_size,
                zv_expected_zip_name(version), request["zipSha256"],
                int(manifest_obj["zipSize"]) if isinstance(manifest_obj, dict) else -1,
            )
            try:
                zv_report = zv.verify_portable_zip(
                    zip_path, expected,
                    max_zip_bytes=max_zip_bytes,
                    max_entry_bytes=max_entry_bytes)
            except Exception as exc:  # fail closed on ANY verifier exception
                zv_report = None
                zip_detail = "ZIP verifier raised: %s" % exc
            if zv_report is not None:
                zip_ok = zv_report.overall == "PASS"
                zip_detail = zv_report.message or (
                    "portable ZIP verified" if zip_ok else "portable ZIP verification failed")
                if not zip_ok and zv_report.error_code:
                    zip_detail = "%s: %s" % (zv_report.error_code, zip_detail)
                # Carry the ZIP verifier's own evidence checks into the result.
                for check in zv_report.checks:
                    report.add("zv-" + check["name"],
                               check["status"] == "PASS", check["detail"])
    if include_zip:
        report.add("zip-verified", zip_ok, zip_detail)

    # -- 8. finalize -----------------------------------------------------
    failure = report.first_failure()
    if failure is None:
        report.error_code = None
        report.message = "all artifact checks passed"
        report.manifest_path = manifest_path
        report.signature_path = signature_path
        report.exe_path = exe_path
        if include_zip:
            report.zip_path = zip_path
            report.zip_sha256 = zip_digest or ""
            report.zip_size = zip_size or -1
            report.zip_file_name = zv_expected_zip_name(version)
        report.version = request["version"]
        report.exe_sha256 = exe_digest or ""
        report.exe_size = exe_size if exe_size is not None else -1
        report.manifest_obj = manifest_obj
    else:
        report.error_code = report.error_code if report.error_code else failure["name"]
        message = failure["detail"]
        if read_errors:
            message = "%s | read failures: %s" % (message, "; ".join(read_errors[:6]))
        report.message = message[: contract.MAX_MESSAGE_LEN]
    return report


def zv_expected_zip_name(version: Any) -> str:
    """The canonical staged portable-ZIP filename for a version."""
    if not isinstance(version, str) or contract.VERSION_RE.match(version) is None:
        raise TrustedValidationError("version is not a numeric x.y.z triple")
    return ZIP_FILE_NAME_TEMPLATE.format(version=version)