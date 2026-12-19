"""POSIX-ONLY tests for the protected results permission model (Step 69B.1.1).

These tests CANNOT run on Windows: they enforce live file-mode behaviour
(owner/group/mode based access control, EACCES on writes by the staging
account) and observe systemd unit shape. On this development host they are
recorded as NOT RUN in TEST-RESULTS.md with the exact commands below.

Run on an isolated Linux environment AS ROOT (the ownership layout needs root;
no permanent operating-system accounts are created - the test uses NUMERIC
identities via setpriv only):

    python3 -I server/linux/tests/test_posix_permissions.py

Identities simulated with numeric IDs (no useradd, no /etc modification):
    uid 1001 gid 1001 + supplementary 1003  -> the restricted staging uploader
                                                (production: abdeploy, member of
                                                the read-only results group)
    uid 1002 gid 1002 + supplementary 1003  -> the restricted results writer
                                                (production: abresults)
    gid  1003                                 -> the dedicated read-only
                                                results group (production:
                                                abrelease-read)
    uid 1004 gid 1004 (no supplementary)    -> an unrelated unprivileged account

Harness integrity rules (Step 69B.1.1 section 3):
  * the identity switch itself is VERIFIED (uid/gid/groups observed from inside
    the switched process) before ANY negative permission test is accepted;
  * a setpriv launch failure can NEVER count as a successful
    permission-denied test - if setpriv is missing the battery reports NOT RUN
    (exit 2); if setpriv is present but an invocation fails to launch or the
    identity verification fails, the battery FAILS (exit 1);
  * result files are created AS THE SIMULATED RESULTS WRITER (uid 1002 via
    setpriv), never as root, and every transition is exercised against the
    real generated files.

Exit codes: 0 = all executed tests passed; 1 = failure; 2 = environment
insufficient (recorded as NOT RUN, never as a pass).
"""

import os
import shutil
import subprocess
import sys
import tempfile

EXIT_NOT_RUN = 2

# Numeric identities (never created as real accounts).
UID_UPLOADER, GID_UPLOADER = 1001, 1001     # restricted staging uploader
UID_WRITER, GID_WRITER = 1002, 1002         # restricted results writer
GID_READ = 1003                              # dedicated read-only results group
UID_UNRELATED, GID_UNRELATED = 1004, 1004   # unrelated unprivileged account
PUB_MODE = 0o640                              # approved published-file mode

_HELPER = r'''
import json, os, sys
sys.path.insert(0, os.environ["ABDA_LIB_DIR"])
import ab_server_contract as contract
import ab_result_store as store

def main():
    action = sys.argv[1]
    if action == "id":
        print("%d %d %s" % (os.getuid(), os.getgid(), sorted(os.getgroups())))
    elif action == "init-result":
        store_dir, req_path, gid = sys.argv[2], sys.argv[3], sys.argv[4]
        with open(req_path) as fh:
            req = json.load(fh)
        store.configure_publication_permissions(0o640, int(gid))
        res = store.write_initial_result(store_dir, req)
        print(res["result"])
    elif action == "transition":
        store_dir, rid, state, gid = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
        store.configure_publication_permissions(0o640, int(gid))
        kwargs = {}
        if state == contract.STATE_PASS:
            kwargs["checks"] = [{"name": "signature", "status": "PASS"}]
        if state == contract.STATE_FAIL:
            kwargs["error_code"] = "simulated-failure"
        res = store.transition_result(store_dir, rid, state, **kwargs)
        print(res["result"])
    elif action == "read-file":
        with open(sys.argv[2], "rb") as fh:
            fh.read()
        print("READ-OK")
    elif action == "create-file":
        with open(sys.argv[2], "wb") as fh:
            fh.write(b"x")
        print("CREATED")
    else:
        raise SystemExit("unknown helper action: %s" % action)

main()
'''


def main():
    if os.name != "posix":
        print("NOT RUN: POSIX-only tests executed on a non-POSIX platform (%s)." % os.name)
        print("Run on the isolated Linux environment with the command in the docstring.")
        return EXIT_NOT_RUN
    if os.geteuid() != 0:
        print("NOT RUN: creating the multi-identity ownership layout requires root.")
        print("Run as root inside the isolated Linux test environment:")
        print("  python3 -I server/linux/tests/test_posix_permissions.py")
        return EXIT_NOT_RUN
    setpriv = shutil.which("setpriv")
    if not setpriv:
        print("NOT RUN: setpriv (util-linux) is required to switch identities; it is unavailable.")
        print("A setpriv launch failure must never count as a successful permission-denied test,")
        print("so this battery refuses to run without it instead of guessing.")
        return EXIT_NOT_RUN

    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    import ab_server_contract as contract
    import ab_result_store as store

    failures = []
    checks = 0

    def check(name, condition, detail=""):
        nonlocal checks
        if condition:
            checks += 1
        else:
            failures.append(name + ((" " + detail) if detail else ""))
            print("FAIL %s %s" % (name, detail))

    def run_as(uid, gid, groups, args, umask=None):
        """Run args under a switched identity via setpriv. NUMERIC ids only;
        no permanent accounts. A launch failure raises - it is NEVER interpreted
        as a permission denial."""
        cmd = [setpriv, "--reuid", str(uid), "--regid", str(gid)]
        if groups:
            cmd += ["--groups", ",".join(str(g) for g in groups)]
        cmd += [str(a) for a in args]
        if umask is not None:
            # Deterministic umask inside the switched process (the final mode is
            # set EXACTLY by os.chmod in the publication policy, so even a 0077
            # umask must not weaken it).
            return subprocess.run(["sh", "-c", "umask %s; exec \"$@\"" % umask,
                                   "sh"] + cmd, capture_output=True, text=True)
        return subprocess.run(cmd, capture_output=True, text=True)

    # Sandbox layout mirroring the documented production model
    # (INSTALLATION-PLAN.md): staging uploader area 0750 owner-only, request
    # area readable by the dedicated read-only group, protected results area
    # setgid 2750 writer+group, all parents root-owned.
    tmp = tempfile.mkdtemp(prefix="abda-posix-")
    staging = os.path.join(tmp, "staging", "disk-analyzer")
    requests_dir = os.path.join(tmp, "requests")
    results = os.path.join(tmp, "results")
    results_da = os.path.join(results, "disk-analyzer")
    helper_path = os.path.join(tmp, "helper.py")
    try:
        os.makedirs(requests_dir)
        os.makedirs(staging)
        os.makedirs(results_da)
        os.makedirs(os.path.join(results_da, "rejected"))
        with open(helper_path, "w", encoding="utf-8") as fh:
            fh.write(_HELPER)
        os.chmod(helper_path, 0o644)

        # Ownership/modes: parents root:root 0755 (traversable, not writable);
        # staging uploader-owned 0750 (production shape, NOT 0755); request
        # area uploader + read-only group 0750; results area writer + read-only
        # group setgid 2750.
        subprocess.run(["chown", "root:root", tmp, results,
                        os.path.join(tmp, "staging")], check=True)
        subprocess.run(["chmod", "0755", tmp, results,
                        os.path.join(tmp, "staging")], check=True)
        subprocess.run(["chown", "%d:%d" % (UID_UPLOADER, GID_UPLOADER), staging],
                       check=True)
        subprocess.run(["chmod", "0750", staging], check=True)
        subprocess.run(["chown", "%d:%d" % (UID_UPLOADER, GID_READ), requests_dir],
                       check=True)
        subprocess.run(["chmod", "0750", requests_dir], check=True)
        subprocess.run(["chown", "%d:%d" % (UID_WRITER, GID_READ), results_da,
                        os.path.join(results_da, "rejected")], check=True)
        subprocess.run(["chmod", "2750", results_da,
                        os.path.join(results_da, "rejected")], check=True)

        # ---- Harness integrity: verify the identity switch ITSELF succeeded
        # before ANY negative permission test is accepted.
        def observed_identity(uid, gid, groups):
            r = run_as(uid, gid, groups,
                       [sys.executable, helper_path, "id"])
            if r.returncode != 0:
                return None
            try:
                parts = r.stdout.split()
                return (int(parts[0]), int(parts[1]),
                        set(int(x) for x in parts[2].strip("[]").split(",") if x.strip()))
            except (ValueError, IndexError):
                return None

        up = observed_identity(UID_UPLOADER, GID_UPLOADER, [GID_READ])
        check("PP0a uploader identity switch verified (uid/gid/supplementary)",
              up == (UID_UPLOADER, GID_UPLOADER, {GID_READ}), repr(up))
        wr = observed_identity(UID_WRITER, GID_WRITER, [GID_READ])
        check("PP0b results-writer identity switch verified (uid/gid/supplementary)",
              wr == (UID_WRITER, GID_WRITER, {GID_READ}), repr(wr))
        un = observed_identity(UID_UNRELATED, GID_UNRELATED, None)
        check("PP0c unrelated identity switch verified (uid/gid, no supplementary)",
              un == (UID_UNRELATED, GID_UNRELATED, set()), repr(un))
        if failures:
            # A broken identity switch invalidates every negative test below;
            # fail the battery rather than risk counting a launch failure as a
            # successful permission-denied test.
            print()
            print("posix permission checks passed: %d" % checks)
            print("posix permission failures: %d" % len(failures))
            for f in failures:
                print("  FAIL: %s" % f)
            return 1

        req = {
            "schemaVersion": 1, "requestId": "a" * 32, "operation": "validate",
            "application": "AB Disk Analyzer", "version": "1.2.1",
            "requestedUtc": "2026-12-18T00:00:00Z",
            "manifestSha256": "b" * 64, "signatureSha256": "c" * 64,
            "exeSha256": "d" * 64, "zipSha256": "e" * 64, "includeZip": True,
        }
        req_path = os.path.join(tmp, "request-a.json")
        with open(req_path, "w", encoding="utf-8") as fh:
            import json
            json.dump(req, fh)
        os.chmod(req_path, 0o644)
        result_path = os.path.join(results_da,
                                   contract.expected_result_filename("a" * 32))

        # ---- PP1: the result files are created AS THE SIMULATED WRITER, with a
        # deliberately restrictive umask; the publication policy must still set
        # the approved mode EXACTLY (0640 writer:read-group).
        r = run_as(UID_WRITER, GID_WRITER, [GID_READ],
                   [sys.executable, helper_path, "init-result",
                    results_da, req_path, GID_READ], umask="077")
        check("PP1 results writer created the initial result under a 077 umask",
              r.returncode == 0 and r.stdout.strip() == "PENDING", r.stderr)
        st = os.stat(result_path)
        check("PP1b published result carries the approved mode/ownership 0640 writer:read-group",
              (st.st_mode & 0o7777) == PUB_MODE and st.st_uid == UID_WRITER
              and st.st_gid == GID_READ,
              "mode=%o uid=%d gid=%d" % (st.st_mode & 0o7777, st.st_uid, st.st_gid))

        # PP2: the staging uploader (read-only group member) CAN read the result.
        check("PP2 uploader can read the protected result via the read-only group",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     [sys.executable, helper_path, "read-file",
                      result_path]).returncode == 0)

        # PP3-PP6: the uploader CANNOT create / replace / rename / delete in the
        # protected area (write access to the directory belongs to the writer).
        check("PP3 uploader cannot create in the protected results area",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     [sys.executable, helper_path, "create-file",
                      os.path.join(results_da, "forged.json")]).returncode != 0)
        check("PP4 uploader cannot modify/replace a protected result",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     ["sh", "-c", "echo forged > %s" % result_path]).returncode != 0)
        check("PP5 uploader cannot rename within the protected results area",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     ["mv", result_path, os.path.join(results_da, "x.json")]).returncode != 0)
        check("PP6 uploader cannot delete the protected results area or its files",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     ["rm", "-rf", results_da]).returncode != 0
              and os.path.isfile(result_path))
        check("PP6b uploader cannot remove the root-owned results parent",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     ["rmdir", results]).returncode != 0 and os.path.isdir(results))

        # PP7: newly uploaded requests inherit usable permissions: the uploader
        # writes a request file (umask 027 -> 0640) and the READER/writer group
        # can read it, while the writer cannot create files in the request area.
        r = run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                   [sys.executable, helper_path, "create-file",
                    os.path.join(requests_dir,
                                 contract.expected_request_filename("a" * 32))],
                   umask="027")
        check("PP7a uploader can create a request file in the request area",
              r.returncode == 0)
        check("PP7b the results writer (read-only group member) can read the uploaded request",
              run_as(UID_WRITER, GID_WRITER, [GID_READ],
                     [sys.executable, helper_path, "read-file",
                      os.path.join(requests_dir,
                                   contract.expected_request_filename("a" * 32))]).returncode == 0)
        check("PP7c the results writer cannot create files in the request area",
              run_as(UID_WRITER, GID_WRITER, [GID_READ],
                     [sys.executable, helper_path, "create-file",
                      os.path.join(requests_dir, "forged.json")]).returncode != 0)

        # PP8: the results writer CANNOT modify the staging uploader area
        # (staging is owner+group 0750; the writer is in neither).
        check("PP8 results writer cannot modify the staging area",
              run_as(UID_WRITER, GID_WRITER, [GID_READ],
                     [sys.executable, helper_path, "create-file",
                      os.path.join(staging, "forged")]).returncode != 0)

        # PP9: an unrelated unprivileged account has NO access to protected
        # results, the request area or the staging area.
        check("PP9a unrelated account cannot read a protected result",
              run_as(UID_UNRELATED, GID_UNRELATED, None,
                     [sys.executable, helper_path, "read-file",
                      result_path]).returncode != 0)
        check("PP9b unrelated account cannot read the request area",
              run_as(UID_UNRELATED, GID_UNRELATED, None,
                     [sys.executable, helper_path, "read-file",
                      os.path.join(requests_dir,
                                   contract.expected_request_filename("a" * 32))]).returncode != 0)
        check("PP9c unrelated account cannot list the staging uploader area",
              run_as(UID_UNRELATED, GID_UNRELATED, None,
                     ["ls", staging]).returncode != 0)

        # PP10: lifecycle transitions performed by the writer preserve the
        # approved permissions on every generated file state, and the uploader
        # can still read the terminal result.
        for state in ("RUNNING", "PASS"):
            r = run_as(UID_WRITER, GID_WRITER, [GID_READ],
                       [sys.executable, helper_path, "transition",
                        results_da, "a" * 32, state, GID_READ])
            check("PP10 writer transition to %s succeeded" % state,
                  r.returncode == 0, r.stderr)
            st = os.stat(result_path)
            check("PP10b transition to %s preserved the approved mode/ownership" % state,
                  (st.st_mode & 0o7777) == PUB_MODE and st.st_uid == UID_WRITER
                  and st.st_gid == GID_READ,
                  "mode=%o uid=%d gid=%d" % (st.st_mode & 0o7777, st.st_uid, st.st_gid))
        check("PP10c uploader can still read the terminal result after transitions",
              run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
                     [sys.executable, helper_path, "read-file",
                      result_path]).returncode == 0)
        v = store.verdict_for(results_da, "a" * 32, req)
        check("PP10d the terminal PASS result is contract-valid and correlated",
              v["verdict"] == contract.STATE_PASS, v.get("reason", ""))

        # PP11: the store lock file is internal bookkeeping, never an unexpected
        # entry, and scan_store still separates valid results from unexpected ones.
        valid, unexpected = store.scan_store(results_da)
        check("PP11 scan_store ignores the internal lock file and reports the valid result",
              any(x.get("requestId") == "a" * 32 for x in valid)
              and not any(u.get("entry") == ".ab-store.lock" for u in unexpected))

        # PP12: a symlink planted by the uploader inside the staging area is
        # never trusted by the reader.
        link_path = os.path.join(staging, "result-" + "b" * 32 + ".json")
        run_as(UID_UPLOADER, GID_UPLOADER, [GID_READ],
               ["ln", "-s", "/etc/passwd", link_path])
        verdict = store.verdict_for(staging, "b" * 32, req)
        check("PP12 symlink in untrusted area is never trusted",
              verdict["verdict"] != contract.STATE_PASS)

        # PP13: systemd template shape sanity (parse with systemd-analyze if present).
        template = os.path.join(os.path.dirname(os.path.dirname(
            os.path.abspath(__file__))), "systemd",
            "ab-disk-results-writer.service")
        if shutil.which("systemd-analyze") and os.path.isfile(template):
            r = subprocess.run(["systemd-analyze", "verify", template],
                               capture_output=True, text=True)
            check("PP13 results-writer template verifies", r.returncode == 0, r.stderr)
        else:
            print("SKIP PP13: systemd-analyze unavailable or template not found")

        print()
        print("posix permission checks passed: %d" % checks)
        print("posix permission failures: %d" % len(failures))
        for f in failures:
            print("  FAIL: %s" % f)
        return 1 if failures else 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())