"""Platform-independent behavioural tests for server-side portable ZIP verification
(Step 69B.2 section 5). Runs on any OS with Python 3 (stdlib only).

Run:  py -I server/linux/tests/test_zip_verify.py
      (from the repository root; -I isolates sys.path from the cwd)

These tests exercise ab_zip_verify.verify_portable_zip against the 15 verification
items and the failure modes the deployment pipeline must refuse: modified ZIP bytes,
wrong embedded executable, size mismatches, multiple entries, traversal/unsafe names,
symlink entries, directory entries, encrypted-flag entries, unsupported compression,
decompression-bomb limits, missing files and malformed authenticated expectations.

The module under test is deliberately dumb about trust: it compares ACTUAL on-disk
bytes against expected identities. These tests confirm it never manufactures a PASS
and never raises on untrusted content.
"""

import hashlib
import io
import os
import shutil
import stat
import sys
import tempfile
import traceback
import zipfile

# The library modules live one directory up.
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import ab_server_contract as contract   # noqa: E402
import ab_zip_verify as zv              # noqa: E402

PASS_COUNT = 0
FAILURES = []


def check(name, condition, detail=""):
    global PASS_COUNT
    if condition:
        PASS_COUNT += 1
    else:
        FAILURES.append("%s%s" % (name, (": " + detail) if detail else ""))
        print("FAIL %s %s" % (name, detail))


def section(label):
    print("--- %s" % label)


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

EXE_NAME = "ABDiskAnalyzer.exe"
VERSION = "1.2.1"
# A generous ceiling for the well-formed cases; individual tests tighten it.
BIG = 64 * 1024 * 1024


def make_exe_bytes(size=4096, seed=1):
    """Deterministic, incompressible-ish filler used as the 'executable' payload."""
    return bytes(((i * 31 + seed * 17 + (i * i)) % 251) for i in range(size))


def build_zip_bytes(entries, default_compress=zipfile.ZIP_STORED):
    """Build an in-memory ZIP. entries is a list of (name, data, compress_type)."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=default_compress) as zf:
        for name, data, ctype in entries:
            zi = zipfile.ZipInfo(name)
            zi.compress_type = ctype
            zf.writestr(zi, data)
    return buf.getvalue()


def sha_hex(data):
    return hashlib.sha256(data).hexdigest()


def write_bytes(path, data):
    with open(path, "wb") as handle:
        handle.write(data)


def read_bytes(path):
    with open(path, "rb") as handle:
        return handle.read()


def make_expected(zpath, exe_bytes, version=VERSION, app=contract.APPLICATION,
                  zip_name=None, entry_name=EXE_NAME,
                  zip_sha=None, zip_size=None, exe_sha=None, exe_size=None):
    """Build an ExpectedIdentity. Hash/size expectations default to the REAL bytes so
    individual tests can override exactly one field to provoke a refusal."""
    zb = read_bytes(zpath)
    if zip_name is None:
        zip_name = os.path.basename(zpath)
    if zip_sha is None:
        zip_sha = sha_hex(zb)
    if zip_size is None:
        zip_size = len(zb)
    if exe_sha is None:
        exe_sha = sha_hex(exe_bytes)
    if exe_size is None:
        exe_size = len(exe_bytes)
    return zv.ExpectedIdentity(
        application=app, version=version,
        exe_file_name=EXE_NAME, exe_sha256=exe_sha, exe_size=exe_size,
        zip_file_name=zip_name, zip_sha256=zip_sha, zip_size=zip_size,
        entry_name=entry_name)


def set_general_purpose_flag(data, bit):
    """Flip one bit of the general-purpose flag in every local + central header."""
    b = bytearray(data)
    for sig, flag_off in ((b"PK\x03\x04", 6), (b"PK\x01\x02", 8)):
        i = 0
        while True:
            i = b.find(sig, i)
            if i < 0:
                break
            cur = b[i + flag_off] | (b[i + flag_off + 1] << 8)
            cur |= bit
            b[i + flag_off] = cur & 0xFF
            b[i + flag_off + 1] = (cur >> 8) & 0xFF
            i += 4
    return bytes(b)


def run_verify(zpath, expected, max_zip=BIG, max_entry=BIG):
    return zv.verify_portable_zip(zpath, expected,
                                  max_zip_bytes=max_zip, max_entry_bytes=max_entry)


def check_names(report):
    return {c["name"] for c in report.checks}


def failed_names(report):
    return {c["name"] for c in report.checks if c["status"] == "FAIL"}


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

def test_positive_control():
    section("zip-verify positive control")
    exe = make_exe_bytes()
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_DEFLATED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "ABDiskAnalyzer-1.2.1-win-x64.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        report = run_verify(zpath, exp)
        check("positive overall PASS", report.overall == "PASS", report.message)
        check("positive every check PASS", all(c["status"] == "PASS" for c in report.checks),
              "failed: %s" % sorted(failed_names(report)))
        check("positive observed zip sha recorded", report.observed_zip_sha256 == exp.zip_sha256)
        check("positive observed entry sha recorded", report.observed_entry_sha256 == exp.exe_sha256)
        check("positive observed sizes recorded",
              report.observed_zip_size == exp.zip_size and report.observed_entry_size == exp.exe_size)
        check("positive report serialises", isinstance(report.as_dict(), dict)
              and report.as_dict()["overall"] == "PASS")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_stored_and_deflated_both_accepted():
    section("zip-verify accepted compression methods")
    exe = make_exe_bytes(2048)
    for ctype, label in ((zipfile.ZIP_STORED, "STORED"), (zipfile.ZIP_DEFLATED, "DEFLATED")):
        zb = build_zip_bytes([(EXE_NAME, exe, ctype)])
        tmp = tempfile.mkdtemp()
        try:
            zpath = os.path.join(tmp, "approved.zip")
            write_bytes(zpath, zb)
            report = run_verify(zpath, make_expected(zpath, exe))
            check("%s accepted" % label, report.overall == "PASS", report.message)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


def test_zip_bytes_mismatch():
    section("zip-verify modified ZIP bytes")
    exe = make_exe_bytes()
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_DEFLATED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        # Tamper with the archive on disk AFTER the expectation was pinned.
        tampered = bytearray(zb)
        tampered[len(tampered) // 2] ^= 0xFF
        write_bytes(zpath, bytes(tampered))
        report = run_verify(zpath, exp)
        check("tampered zip overall FAIL", report.overall == "FAIL")
        check("tampered zip hash refusal recorded",
              "ZV07-zip-sha256" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_wrong_embedded_exe():
    section("zip-verify wrong embedded executable")
    exe = make_exe_bytes()
    other = bytearray(exe)
    other[0] ^= 0xFF  # same length, different first byte -> hash differs, size matches
    other = bytes(other)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_DEFLATED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        # Pin the ZIP identity to the REAL archive but the EXE identity to different bytes.
        exp = make_expected(zpath, other)
        report = run_verify(zpath, exp)
        check("wrong exe overall FAIL", report.overall == "FAIL")
        check("wrong exe hash refusal recorded",
              "ZV12-embedded-sha256" in failed_names(report), sorted(failed_names(report)))
        check("wrong exe size still matches (isolates hash)",
              "ZV11-embedded-size" not in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_embedded_size_mismatch():
    section("zip-verify embedded size mismatch")
    exe = make_exe_bytes()
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_DEFLATED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe, exe_size=len(exe) + 1)
        report = run_verify(zpath, exp)
        check("size mismatch overall FAIL", report.overall == "FAIL")
        check("embedded size refusal recorded",
              "ZV11-embedded-size" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_declared_zip_size_too_small():
    section("zip-verify declared ZIP size below actual (bound refusal)")
    exe = make_exe_bytes()
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_DEFLATED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe, zip_size=len(zb) - 1)
        report = run_verify(zpath, exp)
        check("declared-too-small overall FAIL", report.overall == "FAIL")
        check("read refusal recorded", any("cannot read" in c["detail"] for c in report.checks
                                           if c["status"] == "FAIL"),
              [c["detail"] for c in report.checks if c["status"] == "FAIL"])
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_multiple_entries():
    section("zip-verify multiple entries refused")
    exe = make_exe_bytes(1024)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_STORED),
                          ("extra.txt", b"not allowed", zipfile.ZIP_STORED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        report = run_verify(zpath, exp)
        check("multiple entries overall FAIL", report.overall == "FAIL")
        check("entry count refusal recorded",
              "ZV09-entry-count" in failed_names(report), sorted(failed_names(report)))
        check("entry name refusal recorded",
              "ZV10-entry-name" in failed_names(report), sorted(failed_names(report)))
        check("unverifiable exe identity accounted for",
              "ZV11-embedded-size" in failed_names(report)
              and "ZV12-embedded-sha256" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_traversal_entry_name():
    section("zip-verify traversal / unsafe entry name refused")
    exe = make_exe_bytes(512)
    zb = build_zip_bytes([("../evil.exe", exe, zipfile.ZIP_STORED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        report = run_verify(zpath, exp)
        check("traversal entry overall FAIL", report.overall == "FAIL")
        check("entry safety refusal recorded",
              "ZV14-entry-safety" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_symlink_entry():
    section("zip-verify symlink entry refused")
    exe = make_exe_bytes(512)
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as zf:
        zi = zipfile.ZipInfo(EXE_NAME)
        zi.compress_type = zipfile.ZIP_STORED
        # Mark the entry as a regular file with the S_IFLNK bit set in the unix mode.
        zi.external_attr = (stat.S_IFLNK | 0o777) << 16
        zf.writestr(zi, exe)
    zb = buf.getvalue()
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        report = run_verify(zpath, exp)
        check("symlink entry overall FAIL", report.overall == "FAIL")
        check("symlink entry safety refusal recorded",
              "ZV14-entry-safety" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_directory_entry():
    section("zip-verify directory entry refused")
    exe = make_exe_bytes(512)
    zb = build_zip_bytes([("subdir/", b"", zipfile.ZIP_STORED),
                          (EXE_NAME, exe, zipfile.ZIP_STORED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        report = run_verify(zpath, exp)
        check("directory entry overall FAIL", report.overall == "FAIL")
        check("directory entry safety refusal recorded",
              "ZV14-entry-safety" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_encrypted_flag_entry():
    section("zip-verify encrypted-flag entry refused")
    exe = make_exe_bytes(512)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_STORED)])
    zb = set_general_purpose_flag(zb, 0x1)  # set the encryption bit in every header
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        report = run_verify(zpath, exp)
        check("encrypted-flag entry overall FAIL", report.overall == "FAIL")
        # The entry-safety check must have seen the encryption flag.
        check("encrypted-flag entry safety refusal recorded",
              "ZV14-entry-safety" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_unsupported_compression():
    section("zip-verify unsupported compression refused")
    exe = make_exe_bytes(4096)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_BZIP2)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        report = run_verify(zpath, exp)
        check("bzip2 entry overall FAIL", report.overall == "FAIL")
        check("compression refusal recorded",
              "ZV15-compression" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_decompression_limit():
    section("zip-verify decompression-bomb limit")
    # Highly compressible payload: tiny on disk, large once decompressed.
    exe = b"\x00" * (2 * 1024 * 1024)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_DEFLATED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe)
        # Cap the UNCOMPRESSED entry well below the real payload.
        report = run_verify(zpath, exp, max_entry=64 * 1024)
        check("bomb overall FAIL", report.overall == "FAIL")
        check("entry limit refusal recorded",
              any("ZV11" in n and "exceeds" in c["detail"]
                  for n, c in ((c["name"], c) for c in report.checks)
                  if c["status"] == "FAIL")
              or "ZV11-embedded-size" in failed_names(report),
              sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_missing_file():
    section("zip-verify missing file is reported, never raised")
    exe = make_exe_bytes(256)
    tmp = tempfile.mkdtemp()
    try:
        missing = os.path.join(tmp, "does-not-exist.zip")
        exp = zv.ExpectedIdentity(
            application=contract.APPLICATION, version=VERSION,
            exe_file_name=EXE_NAME, exe_sha256=sha_hex(exe), exe_size=len(exe),
            zip_file_name="approved.zip", zip_sha256="a" * 64, zip_size=1,
            entry_name=EXE_NAME)
        raised = False
        try:
            report = run_verify(missing, exp)
        except Exception:
            raised = True
            report = None
        check("missing file does not raise", not raised)
        if report is not None:
            check("missing file overall FAIL", report.overall == "FAIL")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_malformed_expectations():
    section("zip-verify malformed authenticated expectations")
    exe = make_exe_bytes(256)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_STORED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)

        # Bad zip hash format -> early refusal.
        exp = make_expected(zpath, exe, zip_sha="not-a-hash")
        check("bad zip hash format FAIL", run_verify(zpath, exp).overall == "FAIL")

        # Bad version format -> refusal.
        exp = make_expected(zpath, exe, version="not-a-version")
        check("bad version FAIL", run_verify(zpath, exp).overall == "FAIL")

        # Wrong application identity -> refusal.
        exp = make_expected(zpath, exe, app="Wrong App")
        check("wrong application FAIL", run_verify(zpath, exp).overall == "FAIL")

        # None application / version must not raise.
        raised = False
        try:
            run_verify(zpath, make_expected(zpath, exe, app=None))
            run_verify(zpath, make_expected(zpath, exe, version=None))
        except Exception:
            raised = True
        check("None identity fields do not raise", not raised)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_zip_filename_mismatch():
    section("zip-verify staged filename must equal the approved name")
    exe = make_exe_bytes(256)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_STORED)])
    tmp = tempfile.mkdtemp()
    try:
        # Write the archive under a DIFFERENT name than the approved one.
        zpath = os.path.join(tmp, "unexpected-name.zip")
        write_bytes(zpath, zb)
        exp = make_expected(zpath, exe, zip_name="approved-name.zip")
        report = run_verify(zpath, exp)
        check("filename mismatch overall FAIL", report.overall == "FAIL")
        check("filename refusal recorded",
              "ZV06-zip-filename" in failed_names(report), sorted(failed_names(report)))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def test_never_raises_on_any_input():
    section("zip-verify never raises on untrusted content")
    exe = make_exe_bytes(256)
    zb = build_zip_bytes([(EXE_NAME, exe, zipfile.ZIP_STORED)])
    tmp = tempfile.mkdtemp()
    try:
        zpath = os.path.join(tmp, "approved.zip")
        write_bytes(zpath, zb)
        cases = []
        # Traversal-shaped approved ZIP name, empty hashes, negative sizes, huge caps=0.
        cases.append(make_expected(zpath, exe, zip_name="../evil.zip"))
        cases.append(make_expected(zpath, exe, zip_sha="", zip_size=0))
        # Executable identity fields literally None (the helper computes defaults for
        # None, so build the expectation directly here).
        cases.append(zv.ExpectedIdentity(
            application=contract.APPLICATION, version=VERSION,
            exe_file_name=None, exe_sha256=None, exe_size=None,
            zip_file_name="approved.zip", zip_sha256=sha_hex(zb), zip_size=len(zb),
            entry_name=EXE_NAME))
        cases.append(make_expected(zpath, exe, version="", app=""))
        for i, exp in enumerate(cases):
            raised = False
            try:
                run_verify(zpath, exp)
            except Exception:
                raised = True
            check("case %d does not raise" % i, not raised)
        # A zero max_zip_bytes cap must refuse, not crash.
        raised = False
        try:
            rep = run_verify(zpath, make_expected(zpath, exe), max_zip=0)
            check("zero cap yields FAIL verdict", rep.overall == "FAIL")
        except Exception:
            raised = True
        check("zero cap does not raise", not raised)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    tests = [
        test_positive_control,
        test_stored_and_deflated_both_accepted,
        test_zip_bytes_mismatch,
        test_wrong_embedded_exe,
        test_embedded_size_mismatch,
        test_declared_zip_size_too_small,
        test_multiple_entries,
        test_traversal_entry_name,
        test_symlink_entry,
        test_directory_entry,
        test_encrypted_flag_entry,
        test_unsupported_compression,
        test_decompression_limit,
        test_missing_file,
        test_malformed_expectations,
        test_zip_filename_mismatch,
        test_never_raises_on_any_input,
    ]
    for t in tests:
        try:
            t()
        except Exception:
            FAILURES.append("%s raised: %s" % (t.__name__, traceback.format_exc()))
            print("ERROR %s\n%s" % (t.__name__, traceback.format_exc()))
    print()
    print("zip-verify checks passed: %d" % PASS_COUNT)
    print("zip-verify failures: %d" % len(FAILURES))
    for f in FAILURES:
        print("  FAIL: %s" % f)
    sys.exit(1 if FAILURES else 0)


if __name__ == "__main__":
    main()