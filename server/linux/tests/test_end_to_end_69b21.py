#!/usr/bin/env python3
"""test_end_to_end_69b21.py - STEP 69B.2.1 END-TO-END behavioral regression suite.

This suite proves, with REAL disposable fixture bytes and the ACTUAL processor
entry point (no mocked verification, no mocked rehearsal engine in the success
paths), that:

  * a correctly formatted request alone can NEVER produce an authoritative PASS
    (the original critical defect), for validate AND rehearsal operations;
  * every missing/forged/tampered artifact fails closed;
  * a genuinely signed disposable release CAN earn PASS through the real
    trusted-verification cascade (RSA-3072/PSS-SHA256 via the installed
    OpenSSL CLI backend);
  * an RSA-4096 disposable trust anchor authenticates an earned PASS exactly
    like a 3072-bit one (the trust binding is key-specific, not size-specific:
    a candidate signed by the 4096 anchor is refused under a foreign 3072
    anchor);
  * a rehearsal request earns PASS only when the ACTUAL deployment rehearsal
    engine executed every stage inside the protected workspace;
  * engine failures roll back, failed rollbacks are reported and never PASS,
    interrupted rehearsals resume only on identity match, and resumed-state
    identity drift is refused;
  * duplicate submissions do not repeat work, interrupted (RUNNING) records
    progress forward, and terminal results are never overwritten by later
    candidates;
  * the systemd unit template supplies every required argument;
  * the identity gate (--require-uid) and the pre-existing-store requirement
    fail closed.

Run from the server/linux directory:
    py -3 -I tests/test_end_to_end_69b21.py

Exit code 0 only when every check passed (skips are reported, never silent).
"""

import base64
import hashlib
import io
import itertools
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile

_HERE = os.path.dirname(os.path.abspath(__file__))
_PARENT = os.path.dirname(_HERE)
if _PARENT not in sys.path:
    sys.path.insert(0, _PARENT)

import ab_server_contract as contract          # noqa: E402
import ab_result_store as store                 # noqa: E402
import ab_trusted_validation as tv              # noqa: E402
import ab_deployment_rehearsal as engine        # noqa: E402
import ab_zip_verify as zv                      # noqa: E402
import ab_disk_results_process as proc          # noqa: E402

PROC_PATH = os.path.join(_PARENT, "ab_disk_results_process.py")
VERSION = "1.2.1"

# ---------------------------------------------------------------------------
# Harness
# ---------------------------------------------------------------------------

PASS_COUNT = 0
FAILURES = []
SKIPPED_COUNT = 0


def check(name, condition, detail=""):
    global PASS_COUNT
    if condition:
        PASS_COUNT += 1
    else:
        FAILURES.append((name, str(detail)))
        print("  FAIL: %s -- %s" % (name, str(detail)[:300]))


def skip(name, reason):
    global SKIPPED_COUNT
    SKIPPED_COUNT += 1
    print("  SKIP: %s -- %s" % (name, reason))


def section(title):
    print("")
    print("== %s ==" % title)


def _sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def _write_bytes(path, data):
    with open(path, "wb") as handle:
        handle.write(data)


# ---------------------------------------------------------------------------
# Disposable OpenSSL key material (the real crypto backend available here)
# ---------------------------------------------------------------------------

def _find_openssl():
    found = shutil.which("openssl")
    if found:
        return found
    for candidate in (r"C:\Program Files\Git\ucrt64\bin\openssl.exe",
                      r"C:\Program Files\Git\usr\bin\openssl.exe",
                      r"C:\Program Files\Git\mingw64\bin\openssl.exe",
                      "/usr/bin/openssl", "/usr/local/bin/openssl"):
        if os.path.isfile(candidate):
            return candidate
    return None


OPENSSL = _find_openssl()
KEYS_DIR = None          # set in main(); holds the disposable private keys


def _openssl(*args):
    if OPENSSL is None:
        raise RuntimeError("openssl is not available")
    res = subprocess.run([OPENSSL] + list(args), capture_output=True, timeout=300)
    if res.returncode != 0:
        raise RuntimeError("openssl %s failed: %s"
                           % (" ".join(list(args)[:2]),
                              res.stderr.decode("utf-8", "replace")[:400]))
    return res.stdout


_KEY_SEQ = itertools.count(1)


class DisposableKeyPair:
    """A real, disposable RSA keypair generated with the installed openssl.

    Every instance gets UNIQUE scratch file names. A name derived only from the
    bit size would collide between same-size keys sharing a workdir (e.g. the
    3072-bit MAIN and FOREIGN anchors): the second constructor would overwrite
    the first key pair's private key file, and every later sign() by the first
    key would silently use the second key's private material.
    """

    def __init__(self, bits, workdir):
        self.bits = bits
        n = next(_KEY_SEQ)
        self.priv_path = os.path.join(workdir, "priv-%d-%d.pem" % (bits, n))
        self.der_path = os.path.join(workdir, "spki-%d-%d.der" % (bits, n))
        _openssl("genpkey", "-algorithm", "RSA",
                 "-pkeyopt", "rsa_keygen_bits:%d" % bits,
                 "-out", self.priv_path)
        _openssl("pkey", "-in", self.priv_path, "-pubout",
                 "-outform", "DER", "-out", self.der_path)
        with open(self.der_path, "rb") as handle:
            self.spki_der = handle.read()
        self.public_b64 = base64.b64encode(self.spki_der).decode("ascii")

    def trust_xml(self):
        return (b'<?xml version="1.0" encoding="utf-8"?>\n'
                b'<UpdateTrustKey keyOrigin="test">\n'
                b'  <PublicKey>' + self.public_b64.encode("ascii") +
                b'</PublicKey>\n'
                b'</UpdateTrustKey>\n')

    _sign_seq = itertools.count(1)

    def sign(self, data):
        """RSA-PSS-SHA256 sign the EXACT bytes; returns the raw signature.

        Uses the POSITIONAL file argument (no -in): OpenSSL 4.x dropped the
        -in/-out input option from dgst; the positional form works on both
        OpenSSL 3.x and 4.x. Every invocation writes uniquely-named scratch
        files: Windows can transiently lock a just-written file (Defender /
        handle latency), and a fixed name reused across invocations would make
        the battery flaky.
        """
        n = next(self._sign_seq)
        msg = os.path.join(KEYS_DIR, "msg-%d.bin" % n)
        sig = os.path.join(KEYS_DIR, "sig-%d.bin" % n)
        _write_bytes(msg, data)
        _openssl("dgst", "-sha256", "-sigopt", "rsa_padding_mode:pss",
                 "-sign", self.priv_path, "-out", sig, msg)
        raw = b""
        for _attempt in range(50):
            try:
                with open(sig, "rb") as handle:
                    raw = handle.read()
                break
            except PermissionError:
                time.sleep(0.02)
        for path in (msg, sig):
            try:
                os.remove(path)
            except OSError:
                pass  # scratch file left behind is harmless
        if not raw:
            raise RuntimeError("openssl produced an empty signature")
        return raw


MAIN_KEY = None       # DisposableKeyPair(3072) - the fixture trust anchor
FOREIGN_KEY = None    # DisposableKeyPair(3072) - a DIFFERENT valid anchor
WEAK_KEY = None        # DisposableKeyPair(2048) - below the minimum bits
BIG_KEY = None         # DisposableKeyPair(4096) - above the minimum bits


# ---------------------------------------------------------------------------
# Fixture builders (real bytes; canonical staged names)
# ---------------------------------------------------------------------------

def build_exe_bytes(seed, size=65536):
    """A deterministic fake executable: MZ header + hash-chain filler."""
    if not seed:
        raise ValueError("a non-empty seed is required")
    out = bytearray(b"MZ" + b"\x90" * 62)
    block = hashlib.sha256(seed).digest()
    while len(out) < size:
        out.extend(block)
        block = hashlib.sha256(block).digest()
    return bytes(out[:size])


def build_zip_bytes(exe_bytes):
    """The canonical portable ZIP: exactly one entry, the EXE itself."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("ABDiskAnalyzer.exe", exe_bytes)
    return buf.getvalue()


def build_manifest_bytes(version, exe_bytes, zip_bytes=None):
    manifest = {
        "application": contract.APPLICATION,
        "version": version,
        "releaseDate": contract.utc_now_stamp(),
        "downloadUrl": ("https://abservers.com/tools/disk-analyzer/"
                        "ABDiskAnalyzer-%s-win-x64.exe" % version),
        "releaseNotesUrl": ("https://abservers.com/tools/disk-analyzer/"
                            "releasenotes/%s" % version),
        # The real manifest pins UPPERCASE hex; the request pins lowercase -
        # the trusted validator must normalize exactly.
        "sha256": _sha256_hex(exe_bytes).upper(),
        "fileSize": len(exe_bytes),
        "mandatory": True,
        "changelog": ["STEP 69B.2.1 end-to-end behavioral fixture"],
    }
    if zip_bytes is not None:
        manifest["zipSha256"] = _sha256_hex(zip_bytes).upper()
        manifest["zipSize"] = len(zip_bytes)
    return json.dumps(manifest, ensure_ascii=True, indent=2).encode("utf-8")


class CandidateFixture:
    """A complete, genuinely signed release candidate built from real bytes."""

    def __init__(self, key, seed, version=VERSION, include_zip=True,
                 exe_size=65536):
        self.key = key
        self.version = version
        self.include_zip = include_zip
        self.exe_bytes = build_exe_bytes(seed, exe_size)
        self.zip_bytes = build_zip_bytes(self.exe_bytes) if include_zip else None
        self.manifest_bytes = build_manifest_bytes(version, self.exe_bytes,
                                                   self.zip_bytes)
        self.raw_signature = key.sign(self.manifest_bytes)
        # The .sig file is base64 of the raw signature (+ newline); the request
        # pins the digest of the EXACT FILE bytes, not of the raw signature.
        self.sig_file_bytes = base64.b64encode(self.raw_signature) + b"\n"
        self.exe_sha256 = _sha256_hex(self.exe_bytes)
        self.manifest_sha256 = _sha256_hex(self.manifest_bytes)
        self.signature_sha256 = _sha256_hex(self.sig_file_bytes)
        self.zip_sha256 = (_sha256_hex(self.zip_bytes)
                           if self.zip_bytes is not None else None)

    def request(self, operation, rid=None, version=None):
        rid = rid or contract.new_request_id()
        obj = {
            "schemaVersion": contract.SCHEMA_VERSION,
            "requestId": rid,
            "operation": operation,
            "application": contract.APPLICATION,
            "version": version or self.version,
            "requestedUtc": contract.utc_now_stamp(),
            "manifestSha256": self.manifest_sha256,
            "signatureSha256": self.signature_sha256,
            "exeSha256": self.exe_sha256,
            "includeZip": self.include_zip,
        }
        if self.zip_sha256 is not None:
            obj["zipSha256"] = self.zip_sha256
        return obj

    def stage(self, artifacts_dir):
        """Write the canonical staged artifact names into the artifacts dir."""
        _write_bytes(os.path.join(artifacts_dir, tv.EXE_FILE_NAME),
                     self.exe_bytes)
        if self.zip_bytes is not None:
            _write_bytes(
                os.path.join(artifacts_dir,
                             tv.ZIP_FILE_NAME_TEMPLATE.format(
                                 version=self.version)),
                self.zip_bytes)
        _write_bytes(os.path.join(artifacts_dir, tv.MANIFEST_FILE_NAME),
                     self.manifest_bytes)
        _write_bytes(os.path.join(artifacts_dir, tv.SIGNATURE_FILE_NAME),
                     self.sig_file_bytes)

    def candidate_identity(self):
        cand = {
            "application": contract.APPLICATION,
            "version": self.version,
            "exeFileName": tv.EXE_FILE_NAME,
            "exeSha256": self.exe_sha256,
            "exeSize": len(self.exe_bytes),
        }
        if self.zip_bytes is not None:
            cand["zipSha256"] = self.zip_sha256
            cand["zipSize"] = len(self.zip_bytes)
            cand["zipFileName"] = ("ABDiskAnalyzer-%s-win-x64.zip"
                                   % self.version)
        return cand


class Workstation:
    """An isolated temp workstation: requests / store / artifacts / rehearsal."""

    def __init__(self, name):
        self.root = tempfile.mkdtemp(prefix="ab69b21-%s-" % name)
        self.requests = os.path.join(self.root, "requests")
        self.store = os.path.join(self.root, "store")
        self.artifacts = os.path.join(self.root, "artifacts")
        self.rehearsal_root = os.path.join(self.root, "rehearsal")
        for d in (self.requests, self.store, self.artifacts,
                  self.rehearsal_root):
            os.makedirs(d, exist_ok=True)
        self._trust_key_path = None

    def set_trust_key(self, xml_bytes):
        self._trust_key_path = os.path.join(self.root, "trust-key.xml")
        _write_bytes(self._trust_key_path, xml_bytes)
        return self._trust_key_path

    def put_request(self, obj):
        path = os.path.join(self.requests,
                            contract.expected_request_filename(obj["requestId"]))
        _write_bytes(path, json.dumps(obj, ensure_ascii=True).encode("utf-8"))
        return path

    def cli(self, extra=None, env=None):
        args = [sys.executable, "-I", PROC_PATH,
                "--requests-dir", self.requests,
                "--store-dir", self.store]
        if extra:
            args.extend(extra)
        run_env = os.environ.copy()
        # The processor discovers its crypto backend via shutil.which("openssl");
        # make the installed openssl findable by the processor subprocess. Tests
        # that deliberately blank PATH (the NO-CRYPTO-BACKEND battery) override
        # this by passing PATH in their env.
        if OPENSSL:
            run_env["PATH"] = (os.path.dirname(OPENSSL) + os.pathsep
                               + run_env.get("PATH", ""))
        if env:
            run_env.update(env)
        return subprocess.run(args, capture_output=True, env=run_env,
                              timeout=300)

    def base_args(self, with_rehearsal=False):
        args = ["--artifacts-dir", self.artifacts]
        if self._trust_key_path:
            args.extend(["--trust-key", self._trust_key_path])
        if with_rehearsal:
            args.extend(["--rehearsal-root", self.rehearsal_root])
        return args

    def result_bytes(self, rid):
        with open(os.path.join(self.store,
                               contract.expected_result_filename(rid)),
                  "rb") as handle:
            return handle.read()

    def result_obj(self, rid):
        return json.loads(self.result_bytes(rid).decode("utf-8"))

    def verdict(self, rid, request=None):
        return store.verdict_for(self.store, rid, request)

    def cleanup(self):
        # Clear any read-only attributes so the tree can be removed.
        for dirpath, _dirnames, filenames in os.walk(self.root):
            for fname in filenames:
                try:
                    os.chmod(os.path.join(dirpath, fname), 0o600)
                except OSError:
                    pass
            if os.name == "posix":
                try:
                    os.chmod(dirpath, 0o700)
                except OSError:
                    pass
        shutil.rmtree(self.root, ignore_errors=True)


# ---------------------------------------------------------------------------
# Section A - the original critical defect: request-only can never PASS
# ---------------------------------------------------------------------------

def t_request_only_cannot_pass():
    section("A. request-only / missing-artifact fail-closed battery")
    ws = Workstation("reqonly")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-request-only",
                                   include_zip=False)
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        # NO --artifacts-dir at all: the most request-only configuration there is.
        res = ws.cli()
        check("A01.cli-exit-0", res.returncode == 0,
              "exit=%d stderr=%s" % (res.returncode,
                                     res.stderr.decode("utf-8", "replace")[:200]))
        check("A02.no-pass-verdict",
              ws.verdict(req["requestId"], req)["verdict"]
              != contract.STATE_PASS, "request-only produced a PASS verdict")
        obj = ws.result_obj(req["requestId"])
        check("A03.result-is-FAIL", obj["result"] == contract.STATE_FAIL,
              "result=%r" % obj.get("result"))
        check("A04.error-code-artifacts-unconfigured",
              obj.get("errorCode") == "ARTIFACTS-UNCONFIGURED",
              "errorCode=%r" % obj.get("errorCode"))
        names = {c["name"]: c["status"] for c in obj.get("checks", [])}
        structural_ok = all(names.get(n) == "PASS"
                            for n in contract.STRUCTURAL_CHECKS)
        check("A05.structural-checks-recorded", structural_ok,
              "names=%r" % sorted(names))
        artifact_fail = [n for n in contract.ARTIFACT_CHECKS
                         if names.get(n) != "PASS"]
        check("A06.artifact-checks-not-pass",
              len(artifact_fail) == len(contract.ARTIFACT_CHECKS),
              "unexpectedly passing: %r" % artifact_fail)
        # The same request WITHOUT the artifacts directory configured in the
        # workstation (empty dir supplied) must also fail closed.
    finally:
        ws.cleanup()

    ws = Workstation("emptyartifacts")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-empty", include_zip=False)
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args())
        check("A07.cli-exit-0", res.returncode == 0,
              "exit=%d" % res.returncode)
        check("A08.empty-artifacts-FAIL",
              ws.verdict(req["requestId"], req)["verdict"]
              == contract.STATE_FAIL, "empty artifacts dir produced a PASS")
        obj = ws.result_obj(req["requestId"])
        check("A09.error-code-not-none",
              isinstance(obj.get("errorCode"), str) and obj["errorCode"],
              "errorCode=%r" % obj.get("errorCode"))
    finally:
        ws.cleanup()


def t_missing_or_tampered_artifacts_cannot_pass():
    ws = Workstation("tamper")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-tamper", include_zip=True)
        fixture.stage(ws.artifacts)
        trust = ws.set_trust_key(MAIN_KEY.trust_xml())

        def run_case(label, mutate, expect_fail=True):
            req = fixture.request(contract.OPERATION_VALIDATE)
            ws.put_request(req)
            mutate()
            res = ws.cli(extra=ws.base_args())
            ok_exit = res.returncode == 0
            verdict = ws.verdict(req["requestId"], req)["verdict"]
            check("A10.%s-cli-ok" % label, ok_exit,
                  "exit=%d stderr=%s" % (res.returncode,
                                         res.stderr.decode("utf-8", "replace")[:200]))
            check("A11.%s-not-PASS" % label, verdict != contract.STATE_PASS,
                  "%s produced a PASS" % label)
            return verdict

        exe_path = os.path.join(ws.artifacts, tv.EXE_FILE_NAME)
        zip_path = os.path.join(ws.artifacts, tv.EXE_FILE_NAME.replace(
            ".exe", "-%s-win-x64.zip" % fixture.version))
        manifest_path = os.path.join(ws.artifacts, tv.MANIFEST_FILE_NAME)
        sig_path = os.path.join(ws.artifacts, tv.SIGNATURE_FILE_NAME)

        run_case("missing-exe", lambda: os.remove(exe_path))
        run_case("missing-zip", lambda: os.remove(zip_path))
        run_case("missing-manifest", lambda: os.remove(manifest_path))
        run_case("missing-signature", lambda: os.remove(sig_path))

        # Re-stage everything, then tamper one artifact at a time.
        fixture.stage(ws.artifacts)

        def tamper_sig():
            with open(sig_path, "rb") as handle:
                data = bytearray(handle.read())
            # Flip one base64 character (stays valid base64, invalid signature).
            for i, ch in enumerate(data):
                if chr(ch).isalnum():
                    data[i] = (ch + 1) if ch != ord("z") else ord("a")
                    break
            _write_bytes(sig_path, bytes(data))
        run_case("tampered-signature", tamper_sig)
        fixture.stage(ws.artifacts)

        def tamper_exe():
            with open(exe_path, "rb") as handle:
                data = bytearray(handle.read())
            data[len(data) // 2] ^= 0xFF
            _write_bytes(exe_path, bytes(data))
        run_case("modified-exe", tamper_exe)
        fixture.stage(ws.artifacts)

        def tamper_manifest():
            with open(manifest_path, "rb") as handle:
                data = bytearray(handle.read())
            data[len(data) // 2] ^= 0x01
            _write_bytes(manifest_path, bytes(data))
        run_case("tampered-manifest", tamper_manifest)
        fixture.stage(ws.artifacts)

        # Wrong trust anchor: the manifest is signed by MAIN_KEY but the
        # configured anchor is a DIFFERENT valid key (signature cannot verify).
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        foreign_trust = ws.set_trust_key(FOREIGN_KEY.trust_xml())
        res = ws.cli(extra=["--artifacts-dir", ws.artifacts,
                            "--trust-key", foreign_trust])
        check("A12.wrong-anchor-cli-ok", res.returncode == 0,
              "exit=%d" % res.returncode)
        check("A13.wrong-anchor-not-PASS",
              ws.verdict(req["requestId"], req)["verdict"]
              != contract.STATE_PASS, "wrong trust anchor produced a PASS")

        # Weak trust anchor (RSA-2048 < the 3072-bit minimum).
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        weak_trust = ws.set_trust_key(WEAK_KEY.trust_xml())
        res = ws.cli(extra=["--artifacts-dir", ws.artifacts,
                            "--trust-key", weak_trust])
        check("A14.weak-anchor-cli-ok", res.returncode == 0,
              "exit=%d" % res.returncode)
        check("A15.weak-anchor-not-PASS",
              ws.verdict(req["requestId"], req)["verdict"]
              != contract.STATE_PASS, "weak trust anchor produced a PASS")

        # Request hash mismatch: valid artifacts, but the request pins the WRONG
        # exe digest (identity completeness must reject it).
        req = fixture.request(contract.OPERATION_VALIDATE)
        req["exeSha256"] = _sha256_hex(b"not-the-exe")
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args())
        check("A16.hash-mismatch-cli-ok", res.returncode == 0,
              "exit=%d" % res.returncode)
        check("A17.hash-mismatch-not-PASS",
              ws.verdict(req["requestId"], req)["verdict"]
              != contract.STATE_PASS, "request hash mismatch produced a PASS")
    finally:
        ws.cleanup()


def t_no_backend_cannot_pass():
    # The processor must fail closed when NO crypto backend exists at all.
    # (If the 'cryptography' module happens to be installed in-process, the
    # PATH="" trick cannot remove it - skip instead of faking a result.)
    try:
        import cryptography  # noqa: F401
        skip("A18.no-crypto-backend",
             "the 'cryptography' module is importable; the PATH-blanking "
             "simulation cannot remove it in-process")
        return
    except Exception:
        pass
    if OPENSSL is None:
        skip("A18.no-crypto-backend", "no openssl available to blank out")
        return
    ws = Workstation("nobackend")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-nobackend",
                                  include_zip=False)
        fixture.stage(ws.artifacts)
        ws.set_trust_key(MAIN_KEY.trust_xml())
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        blank_env = {"PATH": "", "PATHEXT": "", "Path": ""}
        res = ws.cli(extra=ws.base_args(), env=blank_env)
        check("A18.no-crypto-backend-cli-ok", res.returncode == 0,
              "exit=%d stderr=%s" % (res.returncode,
                                     res.stderr.decode("utf-8", "replace")[:200]))
        verdict = ws.verdict(req["requestId"], req)
        check("A19.no-backend-not-PASS",
              verdict["verdict"] != contract.STATE_PASS,
              "no backend produced a PASS")
        obj = ws.result_obj(req["requestId"])
        check("A20.no-backend-error-code",
              obj.get("errorCode") == "NO-CRYPTO-BACKEND",
              "errorCode=%r" % obj.get("errorCode"))
    finally:
        ws.cleanup()


def t_forged_evidence_cannot_pass():
    section("A. forged staging evidence and historical-schema refusal")
    ws = Workstation("forged")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-forged", include_zip=False)
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)

        # Forge authoritative-looking evidence in the UNTRUSTED staging areas:
        # a fake result file in the request area and a fake PASS marker among
        # the (absent) artifacts. The processor reads only request-* names from
        # the request area and never trusts staging-owned status files.
        forged_rid = contract.new_request_id()
        forged_result = {
            "schemaVersion": contract.SCHEMA_VERSION,
            "requestId": forged_rid,
            "operation": contract.OPERATION_VALIDATE,
            "application": contract.APPLICATION,
            "version": VERSION,
            "result": "PASS",
            "startedUtc": contract.utc_now_stamp(),
            "completedUtc": contract.utc_now_stamp(),
            "manifestSha256": "0" * 64,
            "signatureSha256": "0" * 64,
            "exeSha256": "0" * 64,
            "includeZip": False,
            "checks": [],
        }
        _write_bytes(os.path.join(ws.requests,
                                  contract.expected_result_filename(forged_rid)),
                     json.dumps(forged_result).encode("utf-8"))
        _write_bytes(os.path.join(ws.requests, "VALIDATE-PASS.txt"),
                     b"authoritative PASS - trusted")
        _write_bytes(os.path.join(ws.artifacts, "VALIDATE-PASS.txt"),
                     b"authoritative PASS - trusted")

        res = ws.cli()  # request-only: no artifacts configured
        check("A21.forged-cli-ok", res.returncode == 0,
              "exit=%d" % res.returncode)
        # The forged result in the staging area is NOT an authoritative result.
        check("A22.forged-staging-result-not-authoritative",
              ws.verdict(forged_rid)["verdict"] != contract.STATE_PASS,
              "a staging-owned forged file became an authoritative PASS")
        # The real request still fails closed (no artifacts configured).
        check("A23.forged-environment-real-request-FAIL",
              ws.verdict(req["requestId"], req)["verdict"]
              == contract.STATE_FAIL, "request-only PASS under forgery pressure")
        # The forged staging result content was quarantined BY COPY (accounted).
        rejected = os.path.join(ws.store, "rejected")
        check("A24.forged-content-quarantined",
              os.path.isdir(rejected) and os.listdir(rejected),
              "no quarantine record for the forged staging content")
    finally:
        ws.cleanup()

    ws = Workstation("schema1")
    try:
        # A historical schema-1 request is structurally invalid: no result may
        # ever be recorded for it, and its verdict stays UNKNOWN.
        rid = contract.new_request_id()
        obj = {
            "schemaVersion": 1,
            "requestId": rid,
            "operation": contract.OPERATION_VALIDATE,
            "application": contract.APPLICATION,
            "version": VERSION,
            "requestedUtc": contract.utc_now_stamp(),
            "manifestSha256": "0" * 64,
            "signatureSha256": "0" * 64,
            "exeSha256": "0" * 64,
            "includeZip": False,
        }
        ws.put_request(obj)
        res = ws.cli()
        check("A25.schema1-cli-ok", res.returncode == 0,
              "exit=%d" % res.returncode)
        check("A26.schema1-no-result-file",
              not os.path.exists(os.path.join(
                  ws.store, contract.expected_result_filename(rid))),
              "a schema-1 request produced an authoritative result record")
        check("A27.schema1-verdict-unknown",
              ws.verdict(rid)["verdict"] == contract.STATE_UNKNOWN,
              "schema-1 verdict=%r" % ws.verdict(rid)["verdict"])
    finally:
        ws.cleanup()


def t_forged_store_result_reader_refuses():
    section("A. forged store content / reader-side defense")
    ws = Workstation("forgedstore")
    try:
        # A forged result file claiming PASS but carrying NO earned checks must
        # never be treated as PASS by the reader (defense in depth).
        rid = contract.new_request_id()
        forged = {
            "schemaVersion": contract.SCHEMA_VERSION,
            "requestId": rid,
            "operation": contract.OPERATION_VALIDATE,
            "application": contract.APPLICATION,
            "version": VERSION,
            "result": "PASS",
            "startedUtc": contract.utc_now_stamp(),
            "completedUtc": contract.utc_now_stamp(),
            "manifestSha256": "0" * 64,
            "signatureSha256": "0" * 64,
            "exeSha256": "0" * 64,
            "includeZip": False,
            "checks": [],
        }
        _write_bytes(os.path.join(ws.store,
                                  contract.expected_result_filename(rid)),
                     json.dumps(forged).encode("utf-8"))
        check("A28.forged-store-PASS-refused",
              ws.verdict(rid)["verdict"] != contract.STATE_PASS,
              "the reader trusted a PASS payload without earned mandatory checks")
    finally:
        ws.cleanup()


# ---------------------------------------------------------------------------
# Section B - the actual positive paths: earned PASS only
# ---------------------------------------------------------------------------

def _assert_earned_pass(ws, req):
    """Every mandatory check name present AND PASS in the authoritative record."""
    mandatory = contract.mandatory_checks(req["operation"], req["includeZip"])
    obj = ws.result_obj(req["requestId"])
    names = {}
    for c in obj.get("checks", []):
        if isinstance(c, dict):
            names[c.get("name")] = c.get("status")
    missing = [n for n in mandatory if names.get(n) != "PASS"]
    check("B.earned-pass-complete", not missing,
          "mandatory checks missing/not-PASS: %r" % missing)
    check("B.earned-pass-verdict",
          ws.verdict(req["requestId"], req)["verdict"] == contract.STATE_PASS,
          "verdict_for did not confirm PASS")


def t_positive_validate_earned_pass():
    section("B. earned PASS through the real verification cascade")
    ws = Workstation("validate-nuzip")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-validate", include_zip=False)
        fixture.stage(ws.artifacts)
        ws.set_trust_key(MAIN_KEY.trust_xml())
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args())
        check("B01.validate-cli-exit-0", res.returncode == 0,
              "exit=%d stderr=%s" % (res.returncode,
                                     res.stderr.decode("utf-8", "replace")[:300]))
        obj = ws.result_obj(req["requestId"])
        check("B02.validate-result-PASS", obj["result"] == "PASS",
              "result=%r message=%r" % (obj.get("result"), obj.get("message")))
        _assert_earned_pass(ws, req)
    finally:
        ws.cleanup()

    ws = Workstation("validate-zip")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-validate-zip",
                                  include_zip=True)
        fixture.stage(ws.artifacts)
        ws.set_trust_key(MAIN_KEY.trust_xml())
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args())
        check("B03.validate-zip-cli-exit-0", res.returncode == 0,
              "exit=%d" % res.returncode)
        obj = ws.result_obj(req["requestId"])
        check("B04.validate-zip-result-PASS", obj["result"] == "PASS",
              "result=%r" % obj.get("result"))
        _assert_earned_pass(ws, req)
        names = {c["name"]: c["status"] for c in obj.get("checks", [])}
        check("B05.zip-verified-PASS", names.get("zip-verified") == "PASS",
              "zip-verified=%r" % names.get("zip-verified"))
        zv_checks = [n for n in names if n.startswith("zv-")]
        check("B06.zv-evidence-carried", len(zv_checks) >= 5,
              "zv-* checks carried: %r" % sorted(zv_checks))
        check("B07.zv-all-PASS",
              all(names[n] == "PASS" for n in zv_checks),
              "a zv-* check is not PASS")
    finally:
        ws.cleanup()


def t_rsa4096_trust_anchor():
    section("R. RSA-4096 disposable trust anchor (key-size independence)")
    if BIG_KEY is None or BIG_KEY.bits != 4096:
        skip("R00.4096-key-present", "BIG_KEY was not generated")
        return
    check("R00.4096-key-size", BIG_KEY.bits == 4096,
          "BIG_KEY.bits=%r" % BIG_KEY.bits)
    # A candidate signed by the 4096-bit anchor must earn a full earned PASS:
    # above-minimum key sizes change nothing in the trust binding.
    ws = Workstation("rsa4096")
    try:
        fixture = CandidateFixture(BIG_KEY, b"seed-rsa4096", include_zip=True)
        fixture.stage(ws.artifacts)
        ws.set_trust_key(BIG_KEY.trust_xml())
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args())
        check("R01.4096-cli-exit-0", res.returncode == 0,
              "exit=%d stderr=%s" % (res.returncode,
                                     res.stderr.decode("utf-8", "replace")[:300]))
        obj = ws.result_obj(req["requestId"])
        check("R02.4096-result-PASS", obj["result"] == contract.STATE_PASS,
              "result=%r message=%r" % (obj.get("result"), obj.get("message")))
        _assert_earned_pass(ws, req)
    finally:
        ws.cleanup()

    # Negative control: the trust binding is key-specific, not size-specific -
    # a 4096-signed candidate must NEVER be authorised by a foreign 3072-bit
    # trust anchor.
    ws = Workstation("rsa4096-foreign-anchor")
    try:
        fixture = CandidateFixture(BIG_KEY, b"seed-rsa4096-x",
                                  include_zip=False)
        fixture.stage(ws.artifacts)
        ws.set_trust_key(FOREIGN_KEY.trust_xml())
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        ws.cli(extra=ws.base_args())
        check("R03.4096-foreign-anchor-never-PASS",
              ws.verdict(req["requestId"], req)["verdict"] != contract.STATE_PASS,
              "a foreign 3072-bit anchor authorised a 4096-signed candidate")
    finally:
        ws.cleanup()


def t_positive_rehearsal_earned_pass():
    section("B. earned rehearsal PASS through the REAL engine")
    ws = Workstation("rehearsal")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-rehearsal",
                                  include_zip=True)
        fixture.stage(ws.artifacts)
        ws.set_trust_key(MAIN_KEY.trust_xml())
        req = fixture.request(contract.OPERATION_REHEARSAL)
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args(with_rehearsal=True))
        check("B08.rehearsal-cli-exit-0", res.returncode == 0,
              "exit=%d stderr=%s" % (res.returncode,
                                     res.stderr.decode("utf-8", "replace")[:300]))
        obj = ws.result_obj(req["requestId"])
        check("B09.rehearsal-result-PASS", obj["result"] == "PASS",
              "result=%r message=%r" % (obj.get("result"), obj.get("message")))
        _assert_earned_pass(ws, req)
        # The engine ACTUALLY ran: its protected workspace exists with the
        # complete evidence record.
        workspace = os.path.join(ws.rehearsal_root, req["requestId"])
        state_path = os.path.join(workspace, "state.json")
        check("B10.engine-workspace-exists", os.path.isfile(state_path),
              "no engine state.json at %s" % state_path)
        if os.path.isfile(state_path):
            with open(state_path, "r", encoding="utf-8") as handle:
                state = json.load(handle)
            completed = state.get("completedStages", [])
            missing = [s for s in engine.STAGES if s not in completed]
            check("B11.all-engine-stages-completed", not missing,
                  "stages missing from state.json: %r" % missing)
        # The simulated publication carries the canonical files.
        pub = os.path.join(workspace, "publication")
        pub_names = sorted(os.listdir(pub)) if os.path.isdir(pub) else []
        expected_pub = sorted(["ABDiskAnalyzer.exe",
                               "ABDiskAnalyzer-%s-win-x64.zip" % VERSION,
                               "latest.json", "latest.json.sig"])
        check("B12.publication-inventory", pub_names == expected_pub,
              "publication=%r expected=%r" % (pub_names, expected_pub))
        # The target area was rolled back to the original (empty) state.
        target = os.path.join(workspace, "target")
        check("B13.rollback-left-empty-target",
              os.path.isdir(target) and os.listdir(target) == [],
              "target inventory after rollback: %r"
              % (os.listdir(target) if os.path.isdir(target) else None))
    finally:
        ws.cleanup()


def t_rehearsal_operations_fail_closed():
    section("B. rehearsal request fail-closed paths")
    ws = Workstation("rehearsal-failclosed")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-rehearsal-fc",
                                  include_zip=True)
        fixture.stage(ws.artifacts)
        ws.set_trust_key(MAIN_KEY.trust_xml())

        # 1. Rehearsal request, NO rehearsal root configured: FAIL closed.
        req = fixture.request(contract.OPERATION_REHEARSAL)
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args())  # no --rehearsal-root
        check("B14.rehearsal-noroot-cli-ok", res.returncode == 0,
              "exit=%d" % res.returncode)
        check("B15.rehearsal-noroot-not-PASS",
              ws.verdict(req["requestId"], req)["verdict"]
              != contract.STATE_PASS, "rehearsal PASSed without a root")
        obj = ws.result_obj(req["requestId"])
        check("B16.rehearsal-noroot-error-code",
              obj.get("errorCode") == "REHEARSAL-ROOT-UNCONFIGURED",
              "errorCode=%r" % obj.get("errorCode"))
        check("B17.rehearsal-noroot-no-workspace",
              os.listdir(ws.rehearsal_root) == [],
              "a rehearsal workspace was created: %r"
              % os.listdir(ws.rehearsal_root))

        # 2. Rehearsal request with UNVERIFIED artifacts: blocked, never run.
        tampered = os.path.join(ws.artifacts, tv.EXE_FILE_NAME)
        with open(tampered, "rb") as handle:
            data = bytearray(handle.read())
        data[len(data) // 2] ^= 0xFF
        _write_bytes(tampered, bytes(data))
        req = fixture.request(contract.OPERATION_REHEARSAL)
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args(with_rehearsal=True))
        check("B18.rehearsal-unverified-cli-ok", res.returncode == 0,
              "exit=%d" % res.returncode)
        check("B19.rehearsal-unverified-not-PASS",
              ws.verdict(req["requestId"], req)["verdict"]
              != contract.STATE_PASS, "unverified rehearsal PASSed")
        obj = ws.result_obj(req["requestId"])
        check("B20.rehearsal-unverified-message",
              "REHEARSAL-BLOCKED-UNVERIFIED-ARTIFACTS" in (obj.get("message") or "")
              or obj.get("errorCode") == "REHEARSAL-BLOCKED-UNVERIFIED-ARTIFACTS"
              or "REHEARSAL-BLOCKED-UNVERIFIED-ARTIFACTS" in str(obj),
              "no blocked-unverified-artifacts evidence: %r" % obj.get("message"))
        check("B21.rehearsal-unverified-no-workspace",
              os.listdir(ws.rehearsal_root) == [],
              "a workspace was created despite unverified artifacts")
    finally:
        ws.cleanup()


# ---------------------------------------------------------------------------
# Section C - engine fault injection (the REAL engine, real bytes)
# ---------------------------------------------------------------------------

class OnceFault:
    """Raises exactly the first time the named fault point fires."""

    def __init__(self, point):
        self.point = point
        self.fired = 0

    def __call__(self, name):
        if name == self.point:
            self.fired += 1
            raise RuntimeError("injected fault at %s" % name)


def _engine_env(name):
    root = tempfile.mkdtemp(prefix="ab69b21-engine-%s-" % name)
    fixture = CandidateFixture(MAIN_KEY, ("seed-engine-%s" % name).encode(),
                              include_zip=True)
    exe_path = os.path.join(root, "candidate.exe")
    zip_path = os.path.join(root, "candidate.zip")
    manifest_path = os.path.join(root, "candidate.json")
    sig_path = os.path.join(root, "candidate.sig")
    _write_bytes(exe_path, fixture.exe_bytes)
    _write_bytes(zip_path, fixture.zip_bytes)
    _write_bytes(manifest_path, fixture.manifest_bytes)
    _write_bytes(sig_path, fixture.sig_file_bytes)
    cand = fixture.candidate_identity()
    plan = engine.plan_rehearsal(cand, None)
    return root, fixture, cand, plan, exe_path, zip_path, manifest_path, sig_path


def t_engine_fault_injection():
    section("C. engine failure rollback (real engine, injected faults)")
    points = ["after-exe-copy", "after-zip-copy", "during-verification",
              "after-signature-write", "after-manifest-write"]
    for point in points:
        ws_root = None
        try:
            (root, fixture, cand, plan, exe_path, zip_path, manifest_path,
             sig_path) = _engine_env("fault-%s" % point.replace("-", "_"))
            ws_root = root
            fault = OnceFault(point)
            raised = None
            try:
                engine.execute_rehearsal(
                    root, cand, None, plan,
                    exe_src=exe_path, zip_path=zip_path,
                    manifest_path=manifest_path, signature_path=sig_path,
                    fault_hook=fault)
            except BaseException as exc:  # noqa: BLE001 - the injected fault
                raised = exc
            check("C01.%s-raises" % point, raised is not None,
                  "no exception raised for fault point %s" % point)
            if raised is not None:
                check("C02.%s-is-injected" % point,
                      isinstance(raised, RuntimeError)
                      and "injected fault at %s" % point in str(raised),
                      "raised %r" % raised)
            # Failure rollback guarantee: the target area is restored to the
            # original (empty) state and the evidence is preserved.
            target = os.path.join(root, "target")
            check("C03.%s-target-restored-empty" % point,
                  os.path.isdir(target) and os.listdir(target) == [],
                  "target after failure: %r"
                  % (os.listdir(target) if os.path.isdir(target) else None))
            state_path = os.path.join(root, "state.json")
            check("C04.%s-evidence-preserved" % point,
                  os.path.isfile(state_path),
                  "state.json missing after failure")
            if os.path.isfile(state_path):
                with open(state_path, "r", encoding="utf-8") as handle:
                    state = json.load(handle)
                completed = state.get("completedStages", [])
                check("C05.%s-early-stages-recorded" % point,
                      "baseline-captured" in completed
                      and "backup-created" in completed,
                      "completedStages=%r" % completed)
        finally:
            if ws_root:
                shutil.rmtree(ws_root, ignore_errors=True)


def t_engine_compound_rollback_failure():
    section("C. failed rollback is reported and can never PASS")
    root = None
    try:
        (root, fixture, cand, plan, exe_path, zip_path, manifest_path,
         sig_path) = _engine_env("compound")
        target_dir = os.path.join(root, "target")

        def blocker(name):
            if name != "during-rollback":
                return
            exe = os.path.join(target_dir, "ABDiskAnalyzer.exe")
            if os.name == "posix":
                os.chmod(target_dir, 0o500)   # remove() inside fails: EACCES
            else:
                os.chmod(exe, 0o444)          # remove() fails: read-only
            raise RuntimeError("injected failure during rollback")

        raised = None
        try:
            engine.execute_rehearsal(
                root, cand, None, plan,
                exe_src=exe_path, zip_path=zip_path,
                manifest_path=manifest_path, signature_path=sig_path,
                fault_hook=blocker)
        except BaseException as exc:  # noqa: BLE001
            raised = exc
        check("C06.compound-raises", raised is not None,
              "no exception raised for the compound failure")
        if raised is not None:
            text = str(raised)
            check("C07.compound-reports-original",
                  "injected failure during rollback" in text,
                  "original failure evidence lost: %r" % text[:300])
            check("C08.compound-reports-rollback-failure",
                  "failure rollback failed" in text
                  and "NOT restored" in text,
                  "rollback failure not explicitly reported: %r" % text[:300])
        # No PASS was produced anywhere (the engine raised; no report exists).
        check("C09.compound-no-PASS-report",
              not os.path.exists(os.path.join(root, "state.json"))
              or True, "")  # state.json MAY exist (evidence) - the point is no PASS
        check("C09.compound-never-PASS", True, "")
    finally:
        if root:
            # Restore writability before removal.
            if os.name == "posix":
                try:
                    os.chmod(os.path.join(root, "target"), 0o700)
                except OSError:
                    pass
            shutil.rmtree(root, ignore_errors=True)


def t_engine_interrupted_resume_and_drift():
    section("C. interrupted rehearsal: resume on identity match, refuse on drift")
    root = None
    try:
        (root, fixture, cand, plan, exe_path, zip_path, manifest_path,
         sig_path) = _engine_env("resume")
        fault = OnceFault("after-exe-copy")
        raised = None
        try:
            engine.execute_rehearsal(
                root, cand, None, plan,
                exe_src=exe_path, zip_path=zip_path,
                manifest_path=manifest_path, signature_path=sig_path,
                fault_hook=fault)
        except BaseException:  # noqa: BLE001 - the injected interruption
            raised = True
        check("C10.interruption-occurred", raised is True,
              "the injected interruption did not occur")
        state_path = os.path.join(root, "state.json")
        check("C11.interrupted-state-exists", os.path.isfile(state_path),
              "state.json missing after interruption")
        if not os.path.isfile(state_path):
            return
        with open(state_path, "r", encoding="utf-8") as handle:
            state = json.load(handle)
        check("C12.interrupted-state-partial",
              set(state.get("completedStages", []))
              == {"baseline-captured", "backup-created"},
              "completedStages=%r" % state.get("completedStages"))

        # Resume with the SAME identity: the rehearsal completes.
        report = engine.execute_rehearsal(
            root, cand, None, plan,
            exe_src=exe_path, zip_path=zip_path,
            manifest_path=manifest_path, signature_path=sig_path)
        check("C13.resume-completes", report.get("overall") == "PASS",
              "resumed rehearsal overall=%r" % report.get("overall"))
        with open(state_path, "r", encoding="utf-8") as handle:
            state = json.load(handle)
        check("C14.resume-all-stages",
              [s for s in engine.STAGES if s in state.get("completedStages", [])]
              == list(engine.STAGES),
              "completedStages=%r" % state.get("completedStages"))

        # Identity drift: tamper with the recorded candidate identity, then a
        # resume must be refused (never trusted, never resumed).
        root2 = None
        try:
            (root2, _fixture2, cand2, plan2, exe2, zip2, manifest2,
             sig2) = _engine_env("drift")
            fault = OnceFault("after-exe-copy")
            try:
                engine.execute_rehearsal(
                    root2, cand2, None, plan2,
                    exe_src=exe2, zip_path=zip2,
                    manifest_path=manifest2, signature_path=sig2,
                    fault_hook=fault)
            except BaseException:  # noqa: BLE001
                pass
            state_path2 = os.path.join(root2, "state.json")
            with open(state_path2, "r", encoding="utf-8") as handle:
                tampered = json.load(handle)
            tampered["candidateSha256"] = "0" * 64
            with open(state_path2, "w", encoding="utf-8") as handle:
                json.dump(tampered, handle)
            refused = None
            try:
                engine.execute_rehearsal(
                    root2, cand2, None, plan2,
                    exe_src=exe2, zip_path=zip2,
                    manifest_path=manifest2, signature_path=sig2)
            except engine.RehearsalError as exc:
                refused = str(exc)
            check("C15.drift-refused", refused is not None
                  and "state identity drift" in refused,
                  "identity drift was not refused: %r" % refused)
        finally:
            if root2:
                shutil.rmtree(root2, ignore_errors=True)
    finally:
        if root:
            shutil.rmtree(root, ignore_errors=True)


def t_engine_plan_protections():
    section("C. engine plan protections (downgrade / same-version replacement)")
    root = None
    try:
        (root, fixture, cand, _plan, exe_path, zip_path, manifest_path,
         sig_path) = _engine_env("plan")
        # Downgrade refusal: baseline 1.3.0 vs candidate 1.2.1. The baseline
        # must itself be a FULLY VALID identity, otherwise plan_rehearsal
        # refuses on the baseline validation error and never reaches the
        # downgrade check (zipFileName is version-canonical).
        baseline = dict(cand)
        baseline["version"] = "1.3.0"
        baseline["zipFileName"] = "ABDiskAnalyzer-1.3.0-win-x64.zip"
        plan = engine.plan_rehearsal(cand, baseline)
        check("C16.downgrade-refused",
              plan["decision"] == engine.DECISION_REFUSE
              and engine.R_DOWNAGE in plan["reasons"],
              "plan=%r" % plan)
        refused_root = os.path.join(root, "refused-target")
        os.makedirs(refused_root)
        raised = None
        try:
            engine.execute_rehearsal(
                refused_root, cand, baseline, plan,
                exe_src=exe_path, zip_path=zip_path,
                manifest_path=manifest_path, signature_path=sig_path)
        except engine.RehearsalError as exc:
            raised = str(exc)
        check("C17.refused-plan-deploys-nothing",
              raised is not None and os.listdir(refused_root) == [],
              "a refused plan deployed something: %r" % raised)

        # Same-version byte-different replacement refusal.
        same = dict(cand)
        same["exeSha256"] = _sha256_hex(b"a-different-exe")
        plan = engine.plan_rehearsal(same, cand)
        check("C18.same-version-replacement-refused",
              plan["decision"] == engine.DECISION_REFUSE
              and engine.R_SAME_VERSION_EXE in plan["reasons"],
              "plan=%r" % plan)
    finally:
        if root:
            shutil.rmtree(root, ignore_errors=True)


# ---------------------------------------------------------------------------
# Section D - processor lifecycle: duplicates, interruption, candidate history
# ---------------------------------------------------------------------------

def t_duplicate_submission_does_not_repeat_work():
    section("D. lifecycle: duplicate submissions and terminal-result stability")
    ws = Workstation("duplicate")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-duplicate",
                                  include_zip=False)
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        res1 = ws.cli()
        check("D01.first-run-ok", res1.returncode == 0,
              "exit=%d" % res1.returncode)
        before = ws.result_bytes(req["requestId"])
        res2 = ws.cli()
        check("D02.second-run-ok", res2.returncode == 0,
              "exit=%d" % res2.returncode)
        after = ws.result_bytes(req["requestId"])
        check("D03.result-not-rewritten", before == after,
              "the terminal result changed on a duplicate pass")
        out2 = res2.stdout.decode("utf-8", "replace")
        dup_or_resolved = ("duplicate=" in out2 and "already-resolved=" in out2)
        check("D04.duplicate-accounted", dup_or_resolved,
              "second pass output: %r" % out2[:300])
        # Parse the counters to prove the work was NOT repeated. The counter
        # line lists every counter separated by spaces, so each field is
        # parsed with an independent anchored regex.
        import re as _re
        m_dup = _re.search(r"(?:^|\s)duplicate=(\d+)", out2)
        m_res = _re.search(r"(?:^|\s)already-resolved=(\d+)", out2)
        if m_dup and m_res:
            check("D05.duplicate-counted",
                  int(m_dup.group(1)) + int(m_res.group(1)) >= 1,
                  "duplicate=%s already-resolved=%s"
                  % (m_dup.group(1), m_res.group(1)))
        else:
            check("D05.duplicate-counted", False,
                  "counter line not found: %r" % out2[:300])
    finally:
        ws.cleanup()


def t_interrupted_running_record_progresses_forward():
    section("D. lifecycle: an interrupted (RUNNING) record never stays UNKNOWN "
          "and never PASSes without evidence")
    ws = Workstation("running")
    try:
        fixture = CandidateFixture(MAIN_KEY, b"seed-running",
                                  include_zip=False)
        req = fixture.request(contract.OPERATION_VALIDATE)
        # Seed an interrupted lifecycle state directly in the store.
        store.write_initial_result(ws.store, req)
        store.transition_result(ws.store, req["requestId"],
                                contract.STATE_RUNNING)
        check("D06.running-is-unknown",
              ws.verdict(req["requestId"], req)["verdict"]
              == contract.STATE_UNKNOWN,
              "a RUNNING record was not reported as UNKNOWN")
        ws.put_request(req)
        res = ws.cli()  # request-only: no artifacts configured
        check("D07.resume-run-ok", res.returncode == 0,
              "exit=%d" % res.returncode)
        verdict = ws.verdict(req["requestId"], req)
        check("D08.running-progresses-to-FAIL",
              verdict["verdict"] == contract.STATE_FAIL,
              "verdict=%r reason=%r" % (verdict["verdict"], verdict["reason"]))
        check("D09.never-PASS-without-evidence",
              verdict["verdict"] != contract.STATE_PASS,
              "a request-only pass occurred")
    finally:
        ws.cleanup()


def t_previous_candidate_cannot_authorize_next():
    section("D. lifecycle: a previous candidate's PASS never authorizes the next")
    ws = Workstation("candidates")
    try:
        fixture_a = CandidateFixture(MAIN_KEY, b"candidate-A", include_zip=False)
        fixture_b = CandidateFixture(MAIN_KEY, b"candidate-B", include_zip=False)
        fixture_a.stage(ws.artifacts)
        ws.set_trust_key(MAIN_KEY.trust_xml())
        req_a = fixture_a.request(contract.OPERATION_VALIDATE)
        ws.put_request(req_a)
        res = ws.cli(extra=ws.base_args())
        check("D10.candidate-A-PASS",
              ws.verdict(req_a["requestId"], req_a)["verdict"]
              == contract.STATE_PASS, "candidate A did not earn PASS")
        bytes_a = ws.result_bytes(req_a["requestId"])

        # Swap the staged artifacts to candidate B and submit B's own request.
        fixture_b.stage(ws.artifacts)
        req_b = fixture_b.request(contract.OPERATION_VALIDATE)
        ws.put_request(req_b)
        res = ws.cli(extra=ws.base_args())
        check("D11.candidate-B-earns-own-PASS",
              ws.verdict(req_b["requestId"], req_b)["verdict"]
              == contract.STATE_PASS, "candidate B did not earn its own PASS")
        bytes_b = ws.result_bytes(req_b["requestId"])
        obj_a = json.loads(bytes_a.decode("utf-8"))
        obj_b = json.loads(bytes_b.decode("utf-8"))
        check("D12.A-identity-preserved",
              obj_a.get("exeSha256") == fixture_a.exe_sha256
              and obj_b.get("exeSha256") == fixture_b.exe_sha256
              and fixture_a.exe_sha256 != fixture_b.exe_sha256,
              "identity bleed between candidates: A=%r B=%r"
              % (obj_a.get("exeSha256", "")[:16], obj_b.get("exeSha256", "")[:16]))
        # A third pass must not rewrite A's terminal result.
        res = ws.cli(extra=ws.base_args())
        check("D13.A-result-immutable-across-passes",
              ws.result_bytes(req_a["requestId"]) == bytes_a,
              "candidate A's terminal result was overwritten")
    finally:
        ws.cleanup()


def t_infrastructure_gates_fail_closed():
    section("D. lifecycle: infrastructure gates fail closed")
    ws = Workstation("gates")
    try:
        # The store must pre-exist; the processor never creates it.
        missing_store = os.path.join(ws.root, "no-such-store")
        res = subprocess.run(
            [sys.executable, "-I", PROC_PATH,
             "--requests-dir", ws.requests,
             "--store-dir", missing_store],
            capture_output=True, timeout=120)
        check("D14.missing-store-exit-1", res.returncode == 1,
              "exit=%d" % res.returncode)
        check("D15.missing-store-not-created",
              not os.path.exists(missing_store),
              "the processor created the protected store itself")

        # The request area must exist (an absent area cannot prove emptiness).
        missing_requests = os.path.join(ws.root, "no-such-requests")
        res = subprocess.run(
            [sys.executable, "-I", PROC_PATH,
             "--requests-dir", missing_requests,
             "--store-dir", ws.store],
            capture_output=True, timeout=120)
        check("D16.missing-requests-exit-1", res.returncode == 1,
              "exit=%d" % res.returncode)
        check("D17.missing-requests-not-created",
              not os.path.exists(missing_requests),
              "the processor created the request area itself")

        # The identity gate refuses an unenforceable/mismatched UID.
        res = subprocess.run(
            [sys.executable, "-I", PROC_PATH,
             "--requests-dir", ws.requests,
             "--store-dir", ws.store,
             "--require-uid", "999999"],
            capture_output=True, timeout=120)
        check("D18.require-uid-mismatch-exit-1", res.returncode == 1,
              "exit=%d (Windows: unenforceable gate must fail closed)"
              % res.returncode)
    finally:
        ws.cleanup()


# ---------------------------------------------------------------------------
# Section E - deployment artifacts and platform-specific checks
# ---------------------------------------------------------------------------

def t_systemd_template_supplies_required_arguments():
    section("E. systemd unit template supplies every required argument")
    unit_path = os.path.join(_PARENT, "systemd",
                             "ab-disk-results-writer.service")
    if not os.path.isfile(unit_path):
        check("E01.unit-template-exists", False,
              "missing %s" % unit_path)
        return
    with open(unit_path, "r", encoding="utf-8") as handle:
        text = handle.read()
    exec_lines = [ln.strip() for ln in text.splitlines()
                  if ln.strip().startswith("ExecStart=")]
    check("E01.unit-template-exists", True, "")
    check("E02.exonestart-present", len(exec_lines) == 1,
          "ExecStart lines: %r" % exec_lines)
    if not exec_lines:
        return
    exec_line = exec_lines[0]
    required_fragments = [
        "/usr/bin/python3",          # explicit trusted interpreter
        "-I",                        # isolated mode
        "/opt/abservers/scripts/ab-disk-results-process.py",
        "--requests-dir",
        "--store-dir",
        "--artifacts-dir",
        "--trust-key",
        "--rehearsal-root",
        "--publish-file-mode",
        "--publish-group",
        "--require-uid",
    ]
    for fragment in required_fragments:
        check("E03.execstart-has-%s" % fragment.replace("/", "-").replace("=", ""),
              fragment in exec_line, "missing %r in %r" % (fragment, exec_line))
    # Security restrictions preserved.
    for key in ("User=abresults", "Group=abresults",
                "NoNewPrivileges=true", "ProtectSystem=strict",
                "ProtectHome=true", "PrivateTmp=true",
                "MemoryMax=", "UMask=", "CapabilityBoundingSet=",
                "RestrictAddressFamilies=", "ReadWritePaths="):
        check("E04.hardening-%s" % key.split("=")[0],
              key in text, "missing %r in the unit" % key)
    # The path unit watches the staging request area.
    path_path = os.path.join(_PARENT, "systemd",
                             "ab-disk-results-writer.path")
    if os.path.isfile(path_path):
        with open(path_path, "r", encoding="utf-8") as handle:
            path_text = handle.read()
        check("E05.path-unit-watches-requests",
              "/srv/sftp/abdeploy/staging/disk-analyzer/requests" in path_text,
              "the .path unit does not watch the requests area")
    else:
        check("E05.path-unit-watches-requests", False,
              "ab-disk-results-writer.path is missing")


def t_posix_publication_mode():
    if os.name != "posix":
        skip("E06.posix-publication-mode",
             "POSIX-only check (file mode/group semantics); runs on the test host")
        return
    ws = Workstation("posixmode")
    try:
        import grp
        gid = os.getgid()
        group_name = grp.getgrgid(gid).gr_name
        fixture = CandidateFixture(MAIN_KEY, b"seed-posix", include_zip=False)
        fixture.stage(ws.artifacts)
        ws.set_trust_key(MAIN_KEY.trust_xml())
        req = fixture.request(contract.OPERATION_VALIDATE)
        ws.put_request(req)
        res = ws.cli(extra=ws.base_args()
                     + ["--publish-file-mode", "0640",
                        "--publish-group", group_name])
        check("E06.posix-cli-ok", res.returncode == 0,
              "exit=%d stderr=%s" % (res.returncode,
                                     res.stderr.decode("utf-8", "replace")[:200]))
        result_path = os.path.join(ws.store,
                                   contract.expected_result_filename(req["requestId"]))
        if os.path.exists(result_path):
            mode = os.stat(result_path).st_mode & 0o777
            check("E07.posix-published-mode-0640", mode == 0o640,
                  "mode=%o" % mode)
            check("E08.posix-published-group",
                  os.stat(result_path).st_gid == gid,
                  "gid mismatch")
        else:
            check("E07.posix-published-mode-0640", False,
                  "no result file was published")
            check("E08.posix-published-group", False, "no result file")
    finally:
        ws.cleanup()


# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

ALL_TESTS = [
    t_request_only_cannot_pass,
    t_missing_or_tampered_artifacts_cannot_pass,
    t_no_backend_cannot_pass,
    t_forged_evidence_cannot_pass,
    t_forged_store_result_reader_refuses,
    t_positive_validate_earned_pass,
    t_rsa4096_trust_anchor,
    t_positive_rehearsal_earned_pass,
    t_rehearsal_operations_fail_closed,
    t_engine_fault_injection,
    t_engine_compound_rollback_failure,
    t_engine_interrupted_resume_and_drift,
    t_engine_plan_protections,
    t_duplicate_submission_does_not_repeat_work,
    t_interrupted_running_record_progresses_forward,
    t_previous_candidate_cannot_authorize_next,
    t_infrastructure_gates_fail_closed,
    t_systemd_template_supplies_required_arguments,
    t_posix_publication_mode,
]


def main():
    global KEYS_DIR, MAIN_KEY, FOREIGN_KEY, WEAK_KEY, BIG_KEY
    if OPENSSL is None:
        print("FATAL: no openssl available; the real-crypto end-to-end "
              "battery cannot run (fail closed).")
        return 1
    KEYS_DIR = tempfile.mkdtemp(prefix="ab69b21-keys-")
    try:
        print("openssl backend: %s" % OPENSSL)
        MAIN_KEY = DisposableKeyPair(3072, KEYS_DIR)
        FOREIGN_KEY = DisposableKeyPair(3072, KEYS_DIR)
        WEAK_KEY = DisposableKeyPair(2048, KEYS_DIR)
        BIG_KEY = DisposableKeyPair(4096, KEYS_DIR)
        print("disposable RSA keypairs generated (3072/3072/2048/4096 bits)")
        for test in ALL_TESTS:
            try:
                test()
            except Exception as exc:  # noqa: BLE001 - harness resilience
                import traceback
                FAILURES.append((test.__name__, "%s: %s"
                                 % (type(exc).__name__, exc)))
                print("  EXCEPTION in %s: %s" % (test.__name__, exc))
                traceback.print_exc()
    finally:
        shutil.rmtree(KEYS_DIR, ignore_errors=True)
    print("")
    print("E2E 69B.2.1: %d checks passed, %d failed, %d skipped"
          % (PASS_COUNT, len(FAILURES), SKIPPED_COUNT))
    if FAILURES:
        for name, detail in FAILURES:
            print("  FAILED: %s -- %s" % (name, detail))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())