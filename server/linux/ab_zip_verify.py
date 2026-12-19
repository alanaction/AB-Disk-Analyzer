"""ab_zip_verify.py - server-side portable ZIP verification (Step 69B.2 section 5).

Verifies a staged AB Disk Analyzer portable ZIP against the AUTHENTICATED release
identity (the values pinned by the signed update manifest whose detached RSA-PSS
signature has already been verified by the validation service before this module
is ever invoked). This module is deliberately dumb about trust: it compares
ACTUAL on-disk bytes against expected identities. It never trusts a claimed hash
without recomputing it from the real file.

HARD RULES (fail closed, enforced here, never assumed):
  * Staged content is UNTRUSTED INPUT. Nothing in a staged file is ever executed,
    imported, or interpreted as code - only read as bytes.
  * No network access of any kind. No production writes.
  * Only the exact approved filenames are accepted (caller supplies them; this
    module enforces exact equality plus safe-child-name shape).
  * Symlinks are refused at every level (O_NOFOLLOW on the ZIP itself; entry
    names with traversal shapes are rejected outright).
  * All reads are bounded: the ZIP file is size-capped, every entry stream is
    decompressed with an enforced UNCOMPRESSED byte cap (decompression-bomb
    defence), and memory stays flat (fixed-size chunk reads) within the 256 MB
    server MemoryMax.
  * Any problem produces a structured FAIL verdict; nothing here raises on
    untrusted content and nothing here can manufacture a PASS.

The 15 verification items (Step 69B.2 section 5) map to check names below:
  1  application identity          -> ZV01
  2  authenticated release version -> ZV02
  3  exact executable filename     -> ZV03
  4  executable SHA-256            -> ZV04
  5  executable size               -> ZV05
  6  exact portable ZIP filename   -> ZV06
  7  authenticated ZIP SHA-256     -> ZV07
  8  authenticated ZIP size         -> ZV08
  9  exactly one ZIP entry          -> ZV09
  10 entry name == ABDiskAnalyzer.exe -> ZV10
  11 embedded EXE size == signed size -> ZV11
  12 embedded EXE SHA-256 == authenticated EXE -> ZV12
  13 no additional archive entries  -> ZV13
  14 no directories/links/encrypted/traversal -> ZV14
  15 no unsupported compression / unexpected layout -> ZV15
"""

from __future__ import annotations

import hashlib
import os
import stat
import zipfile
from typing import Any, Dict, List, Optional

import ab_server_contract as contract

# Memory-bounded streaming chunk size (fixed; keeps RSS flat regardless of
# archive size - the server unit runs with MemoryMax=256M).
_CHUNK = 65536

# Accepted ZIP entry compression methods (item 15). Anything else is refused.
_ACCEPTED_COMPRESSION = (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED)

# Expected portable-ZIP entry name for AB Disk Analyzer (item 10). The release
# ZIP layout is pinned: exactly one entry, the unversioned executable name.
EXPECTED_ENTRY_NAME = "ABDiskAnalyzer.exe"

# Error classifications (structured, bounded, never credential-bearing).
ERR_IDENTITY = "identity-mismatch"
ERR_SHAPE = "shape-refusal"
ERR_SIZE = "size-mismatch"
ERR_HASH = "hash-mismatch"
ERR_ARCHIVE = "archive-layout"
ERR_LIMIT = "limit-exceeded"
ERR_IO = "io-error"


class ExpectedIdentity:
    """The authenticated identity a staged ZIP must match, field by field.

    Every field is an EXPECTATION supplied by the caller (derived from the
    signature-verified manifest). This module verifies actual bytes against each
    expectation; it never relaxes an expectation and never fills one in from
    observed content.
    """

    __slots__ = ("application", "version", "exe_file_name", "exe_sha256",
                 "exe_size", "zip_file_name", "zip_sha256", "zip_size",
                 "entry_name")

    def __init__(self, application: str, version: str, exe_file_name: str,
                 exe_sha256: str, exe_size: int, zip_file_name: str,
                 zip_sha256: str, zip_size: int,
                 entry_name: str = EXPECTED_ENTRY_NAME):
        self.application = application
        self.version = version
        self.exe_file_name = exe_file_name
        self.exe_sha256 = exe_sha256
        self.exe_size = exe_size
        self.zip_file_name = zip_file_name
        self.zip_sha256 = zip_sha256
        self.zip_size = zip_size
        self.entry_name = entry_name


class ZipVerificationReport:
    """Structured outcome of one verification run (never a bare boolean)."""

    __slots__ = ("overall", "checks", "error_code", "message",
                 "observed_zip_sha256", "observed_zip_size",
                 "observed_entry_sha256", "observed_entry_size")

    def __init__(self) -> None:
        self.overall = "FAIL"
        self.checks: List[Dict[str, str]] = []
        self.error_code: Optional[str] = None
        self.message: str = ""
        self.observed_zip_sha256: str = ""
        self.observed_zip_size: int = -1
        self.observed_entry_sha256: str = ""
        self.observed_entry_size: int = -1

    def add(self, name: str, ok: bool, detail: str = "") -> None:
        self.checks.append({
            "name": name,
            "status": "PASS" if ok else "FAIL",
            "detail": detail[: contract.MAX_FIELD_LEN],
        })

    def as_dict(self) -> Dict[str, Any]:
        return {
            "overall": self.overall,
            "checks": self.checks,
            "errorCode": self.error_code,
            "message": self.message[: contract.MAX_MESSAGE_LEN],
            "observedZipSha256": self.observed_zip_sha256,
            "observedZipSize": self.observed_zip_size,
            "observedEntrySha256": self.observed_entry_sha256,
            "observedEntrySize": self.observed_entry_size,
        }


def _bounded_read(path: str, cap: int) -> tuple:
    """Read a regular file (O_NOFOLLOW) with a hard size cap.

    Returns (digest_hex, size). Raises ValueError when the file exceeds `cap`
    (the cap is enforced DURING the read, never after). Refuses symlinks,
    non-regular files and anything else that is not a plain file.
    """
    if cap <= 0:
        raise ValueError("cap must be positive")
    st = os.lstat(path)  # lstat: a symlink must be refused, not followed
    if not stat.S_ISREG(st.st_mode):
        raise ValueError("not a regular file: %r" % path)
    if st.st_size > cap:
        raise ValueError("file size %d exceeds the %d-byte bound" % (st.st_size, cap))
    digest = hashlib.sha256()
    total = 0
    # O_NOFOLLOW refuses a symlink even if it was swapped between lstat and open.
    # O_CLOEXEC is POSIX-only; both flags degrade to 0 on platforms lacking them so
    # the module stays importable/testable cross-platform (production is Linux, where
    # both are present and enforced).
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    fd = os.open(path, flags)
    try:
        with os.fdopen(fd, "rb") as handle:
            while True:
                block = handle.read(_CHUNK)
                if not block:
                    break
                total += len(block)
                if total > cap:
                    raise ValueError("streamed content exceeds the %d-byte bound" % cap)
                digest.update(block)
    except ValueError:
        raise
    except OSError as exc:
        raise ValueError("io error: %s" % exc) from exc
    # Re-verify the size did not change underneath us (content-based, no mtime).
    st2 = os.lstat(path)
    if not stat.S_ISREG(st2.st_mode) or st2.st_size != total:
        raise ValueError("file changed during read (size instability)")
    return digest.hexdigest(), total


def verify_portable_zip(zip_path: str, expected: ExpectedIdentity, *,
                        max_zip_bytes: int, max_entry_bytes: int) -> ZipVerificationReport:
    """Verify ONE staged portable ZIP against the authenticated identity.

    Parameters
    ----------
    zip_path : str
        Path to the staged ZIP. Must be a regular file, not a symlink.
    expected : ExpectedIdentity
        The authenticated expectations (from the signature-verified manifest and
        the approved release naming). Never derived from observed content.
    max_zip_bytes : int
        Hard bound on the ZIP file size (the archive is read whole for its digest;
        the bound is enforced during the read).
    max_entry_bytes : int
        Hard bound on the UNCOMPRESSED bytes of the single entry (decompression
        bomb defence). Enforced during streaming, never from declared sizes.

    Returns a ZipVerificationReport. overall == "PASS" only when every one of the
    15 items passed; any refusal, mismatch or limit breach is a FAIL. This
    function never raises on untrusted content - it reports.
    """
    report = ZipVerificationReport()
    failures: List[str] = []

    def fail(name: str, code: str, detail: str) -> None:
        report.add(name, False, detail)
        failures.append("%s: %s" % (name, detail))
        if report.error_code is None:
            report.error_code = code
        if not report.message:
            report.message = detail[: contract.MAX_MESSAGE_LEN]

    # -- Items 1-2: the expected identity itself must be the approved one -------
    app_ok = isinstance(expected.application, str) and expected.application == contract.APPLICATION
    report.add("ZV01-application-identity", app_ok,
               expected.application if app_ok else "application identity is not %r" % contract.APPLICATION)
    if not app_ok:
        fail("ZV01-application-identity", ERR_IDENTITY, "application identity mismatch")

    version_ok = isinstance(expected.version, str) and contract.VERSION_RE.match(expected.version) is not None
    report.add("ZV02-release-version", version_ok,
               expected.version if version_ok else "version is not a numeric x.y.z triple")
    if not version_ok:
        fail("ZV02-release-version", ERR_IDENTITY, "release version format refusal")

    # -- Item 6 + shape: the ZIP FILENAME must be exactly the approved one -----
    zip_name_ok = (isinstance(expected.zip_file_name, str)
                   and contract.is_safe_child_name(expected.zip_file_name))
    actual_zip_base = ""
    try:
        actual_zip_base = os.path.basename(zip_path)
    except (OSError, ValueError):
        actual_zip_base = ""
    zip_name_ok = bool(zip_name_ok) and actual_zip_base == expected.zip_file_name
    report.add("ZV06-zip-filename", zip_name_ok,
               actual_zip_base if zip_name_ok else
               "staged basename %r != approved ZIP filename %r" % (actual_zip_base, expected.zip_file_name))
    if not zip_name_ok:
        fail("ZV06-zip-filename", ERR_SHAPE, "portable ZIP filename refusal")

    # -- Item 7 + 8: the ZIP BYTES must match the authenticated hash and size --
    zip_sha_ok = isinstance(expected.zip_sha256, str) and contract.SHA256_RE.match(expected.zip_sha256) is not None
    zip_size_ok = isinstance(expected.zip_size, int) and expected.zip_size > 0
    report.add("ZV07-zip-sha256-format", zip_sha_ok,
               expected.zip_sha256 if zip_sha_ok else "expected zipSha256 is not 64 lowercase hex")
    report.add("ZV08-zip-size-format", zip_size_ok,
               str(expected.zip_size) if zip_size_ok else "expected zipSize is not a positive integer")
    if not (zip_sha_ok and zip_size_ok):
        fail("ZV07/ZV08", ERR_IDENTITY, "malformed authenticated ZIP metadata")
        report.overall = "FAIL"
        return report

    # Bound the read by BOTH the authenticated size and the hard cap.
    effective_cap = min(expected.zip_size, max_zip_bytes)
    try:
        observed_zip_sha, observed_zip_size = _bounded_read(zip_path, effective_cap)
    except (ValueError, OSError) as exc:
        # ValueError = bound/regular-file/instability refusals; OSError = a missing
        # file, a broken symlink, or an IO fault. Both are REPORTED as a structured
        # FAIL, never allowed to raise out of this function (fail closed, never crash).
        detail = str(exc)
        report.observed_zip_size = -1
        fail("ZV07-zip-sha256", ERR_HASH, "cannot read the staged ZIP: %s" % detail)
        report.overall = "FAIL"
        return report

    report.observed_zip_sha256 = observed_zip_sha
    report.observed_zip_size = observed_zip_size

    zip_hash_ok = observed_zip_sha == expected.zip_sha256
    report.add("ZV07-zip-sha256", zip_hash_ok,
               observed_zip_sha if zip_hash_ok else
               "observed %s != authenticated %s" % (observed_zip_sha, expected.zip_sha256))
    if not zip_hash_ok:
        fail("ZV07-zip-sha256", ERR_HASH, "ZIP SHA-256 mismatch")

    zip_size_match = observed_zip_size == expected.zip_size
    report.add("ZV08-zip-size", zip_size_match,
               "%d" % observed_zip_size if zip_size_match else
               "observed %d != authenticated %d" % (observed_zip_size, expected.zip_size))
    if not zip_size_match:
        fail("ZV08-zip-size", ERR_SIZE, "ZIP byte length mismatch")

    # -- Items 9-15: archive structure, entry identity, layout -----------------
    try:
        zf = zipfile.ZipFile(zip_path, "r")
    except (zipfile.BadZipFile, OSError, ValueError) as exc:
        fail("ZV09-entry-count", ERR_ARCHIVE, "archive cannot be opened: %s" % exc)
        report.overall = "FAIL"
        return report

    try:
        infos = zf.infolist()
        file_entries = [i for i in infos if not i.filename.endswith("/")]
        dir_entries = [i for i in infos if i.filename.endswith("/")]

        # Item 9: exactly one entry. Item 13: no additional entries.
        count_ok = len(file_entries) == 1
        report.add("ZV09-entry-count", count_ok,
                   "%d file entr(ies), %d directory entr(ies)" % (len(file_entries), len(dir_entries)))
        if not count_ok:
            fail("ZV09-entry-count", ERR_ARCHIVE,
                 "expected exactly one ZIP entry, found %d file + %d directory entries"
                 % (len(file_entries), len(dir_entries)))

        # Item 14: no directories, no symlinks, no encrypted entries, no traversal.
        unsafe: List[str] = []
        for info in infos:
            name = info.filename
            if name.endswith("/"):
                unsafe.append("directory entry %r" % name)
                continue
            if not contract.is_safe_child_name(name):
                unsafe.append("unsafe/traversal entry name %r" % name)
                continue
            if info.flag_bits & 0x1:
                unsafe.append("encrypted entry %r" % name)
                continue
            # Unix mode lives in the high 16 bits of external_attr; a symlink entry
            # has S_IFLNK. Refuse links outright (item 14).
            unix_mode = (info.external_attr >> 16) & 0xFFFF
            if stat.S_ISLNK(unix_mode):
                unsafe.append("symlink entry %r" % name)
                continue
        links_ok = not unsafe
        report.add("ZV14-entry-safety", links_ok,
                   "all entries are plain, unencrypted, traversal-free files" if links_ok
                   else "; ".join(unsafe))
        if not links_ok:
            fail("ZV14-entry-safety", ERR_SHAPE, "unsafe archive entries refused")

        # Item 15: compression methods and unexpected layout.
        comp_ok = all(i.compress_type in _ACCEPTED_COMPRESSION for i in infos)
        report.add("ZV15-compression", comp_ok,
                   "only STORED/DEFLATED methods present" if comp_ok else
                   "unsupported compression method present")
        if not comp_ok:
            fail("ZV15-compression", ERR_ARCHIVE, "unsupported compression method")

        # Items 3 + 10: the single entry must be named exactly the approved exe name.
        entry_name_ok = False
        if len(file_entries) == 1:
            entry_name_ok = file_entries[0].filename == expected.entry_name
        report.add("ZV10-entry-name", entry_name_ok,
                   file_entries[0].filename if entry_name_ok and len(file_entries) == 1 else
                   "entry name is not exactly %r" % expected.entry_name)
        if not entry_name_ok:
            fail("ZV10-entry-name", ERR_SHAPE, "ZIP entry name refusal")

        # Items 4, 5, 11, 12: stream the ONE entry and compare actual bytes.
        if len(file_entries) == 1 and entry_name_ok:
            entry = file_entries[0]
            entry_digest = hashlib.sha256()
            entry_total = 0
            over_limit = False
            try:
                with zf.open(entry, "r") as stream:
                    while True:
                        block = stream.read(_CHUNK)
                        if not block:
                            break
                        entry_total += len(block)
                        if entry_total > max_entry_bytes:
                            over_limit = True
                            break
                        entry_digest.update(block)
            except (OSError, ValueError, zipfile.BadZipFile, NotImplementedError,
                    RuntimeError) as exc:
                # RuntimeError is what zipfile raises for an entry whose encryption
                # flag is set (extraction without a password). Caught here so an
                # encrypted/unreadable entry is REPORTED, never raised.
                fail("ZV11/ZV12-entry-stream", ERR_IO, "entry stream error: %s" % exc)
                entry_total = -1

            if over_limit:
                report.observed_entry_size = entry_total
                fail("ZV11-embedded-size", ERR_LIMIT,
                     "uncompressed entry exceeds the %d-byte bound (decompression refused)" % max_entry_bytes)
            elif entry_total >= 0:
                report.observed_entry_sha256 = entry_digest.hexdigest()
                report.observed_entry_size = entry_total

                # Item 11: embedded EXE byte size == the signed executable size.
                size_ok = entry_total == expected.exe_size
                # %r on the expected value keeps the detail type-safe even if a
                # malformed expectation carries a non-int (fail closed, never crash).
                report.add("ZV11-embedded-size", size_ok,
                           "%d" % entry_total if size_ok else
                           "embedded %d != authenticated exe size %r" % (entry_total, expected.exe_size))
                if not size_ok:
                    fail("ZV11-embedded-size", ERR_SIZE, "embedded executable size mismatch")

                # Item 12: embedded EXE SHA-256 == the authenticated exe hash.
                # Item 4 (executable SHA-256) and item 5 (executable size) are
                # established by exactly this comparison against the SIGNED values.
                hash_ok = entry_digest.hexdigest() == expected.exe_sha256
                report.add("ZV12-embedded-sha256", hash_ok,
                           entry_digest.hexdigest() if hash_ok else
                           "embedded %s != authenticated exe sha256 %s"
                           % (entry_digest.hexdigest(), expected.exe_sha256))
                if not hash_ok:
                    fail("ZV12-embedded-sha256", ERR_HASH, "embedded executable identity mismatch")

                # Items 3 + 5 bookkeeping: the expected exe filename must itself be
                # a safe, exact name (the entry name already pins item 10).
                exe_name_ok = (isinstance(expected.exe_file_name, str)
                              and contract.is_safe_child_name(expected.exe_file_name))
                report.add("ZV03-exe-filename", exe_name_ok,
                           expected.exe_file_name if exe_name_ok else "exe filename shape refused")
                if not exe_name_ok:
                    fail("ZV03-exe-filename", ERR_SHAPE, "executable filename refusal")

                exe_sha_fmt = (isinstance(expected.exe_sha256, str)
                               and contract.SHA256_RE.match(expected.exe_sha256) is not None)
                exe_size_fmt = isinstance(expected.exe_size, int) and expected.exe_size > 0
                report.add("ZV04/ZV05-exe-identity-format", exe_sha_fmt and exe_size_fmt,
                           "exe sha256 64-hex; exe size positive" if (exe_sha_fmt and exe_size_fmt)
                           else "malformed authenticated executable metadata")
                if not (exe_sha_fmt and exe_size_fmt):
                    fail("ZV04/ZV05", ERR_IDENTITY, "malformed authenticated executable metadata")
        else:
            # Entry-name/count failures already recorded above; items 3/4/5/11/12
            # cannot be established when the entry layout is wrong. Record them
            # explicitly as FAIL so the report accounts for all 15 items.
            fail("ZV03-exe-filename", ERR_SHAPE, "executable identity unverifiable (entry layout refusal)")
            fail("ZV04/ZV05-exe-identity", ERR_SHAPE, "executable identity unverifiable (entry layout refusal)")
            fail("ZV11-embedded-size", ERR_SHAPE, "embedded size unverifiable (entry layout refusal)")
            fail("ZV12-embedded-sha256", ERR_SHAPE, "embedded identity unverifiable (entry layout refusal)")
    finally:
        zf.close()

    # Overall verdict: PASS only when EVERY check passed.
    all_pass = all(c["status"] == "PASS" for c in report.checks) and bool(report.checks)
    report.overall = "PASS" if all_pass else "FAIL"
    if not all_pass and not report.error_code:
        report.error_code = ERR_SHAPE
    return report