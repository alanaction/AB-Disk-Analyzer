"""POSIX-ONLY tests for the protected results permission model (Step 69B.1).

These tests CANNOT run on Windows: they enforce live file-mode behaviour
(owner/mode based access control, EACCES on writes by the staging account) and
observe systemd unit shape. On this development host they are recorded as
NOT RUN in TEST-RESULTS.md with the exact commands below.

Run on an isolated Linux environment (as a NON-root user first, then as root
for the privileged setup steps):

    sudo python3 -m venv /tmp/abda-posix-venv        # no packages needed;
                                                     # stdlib-only, venv optional
    python3 -I server/linux/tests/test_posix_permissions.py

The test creates its own sandbox tree under a temporary directory that MIMICS
the production ownership layout (three identities via real UIDs when run as
root; otherwise it self-skips with a clear NOT RUN report). It never touches
any production path.

Exit codes: 0 = all executed tests passed; 1 = failure; 2 = environment
insufficient (recorded as NOT RUN, not as a pass).
"""

import os
import shutil
import subprocess
import sys
import tempfile

EXIT_NOT_RUN = 2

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

    # Sandbox layout mirroring INSTALLATION-PLAN.md section 3.
    tmp = tempfile.mkdtemp(prefix="abda-posix-")
    staging = os.path.join(tmp, "staging", "disk-analyzer")
    requests_dir = os.path.join(staging, "requests")
    results = os.path.join(tmp, "results")
    results_da = os.path.join(results, "disk-analyzer")
    try:
        os.makedirs(requests_dir)
        os.makedirs(results_da)
        os.makedirs(os.path.join(results_da, "rejected"))

        # Ownership: chroot root + results parent root-owned 0755; staging
        # abdeploy-owned; results area abresults-owned; abdeploy read-only.
        subprocess.run(["chown", "root:root", tmp, results], check=True)
        subprocess.run(["chmod", "0755", tmp, results], check=True)
        subprocess.run(["chown", "1001:1001", staging, requests_dir], check=True)
        subprocess.run(["chmod", "0755", staging, requests_dir], check=True)
        subprocess.run(["chown", "1002:1002", results_da,
                        os.path.join(results_da, "rejected")], check=True)
        subprocess.run(["chmod", "0755", results_da,
                        os.path.join(results_da, "rejected")], check=True)

        def run_as_abdeploy(args):
            return subprocess.run(["setpriv", "--reuid", "1001", "--regid", "1001",
                                  "--reuid", "1001"] + args,
                                 capture_output=True, text=True)

        # PP1: abdeploy CAN read a protected result placed by abresults.
        req = {
            "schemaVersion": 1, "requestId": "a" * 32, "operation": "validate",
            "application": "AB Disk Analyzer", "version": "1.2.1",
            "requestedUtc": "2026-12-18T00:00:00Z",
            "manifestSha256": "b" * 64, "signatureSha256": "c" * 64,
            "exeSha256": "d" * 64, "zipSha256": "e" * 64, "includeZip": True,
        }
        res = store.write_initial_result(results_da, req)
        check("PP1 result readable by staging account (others bits)",
              run_as_abdeploy(["cat", os.path.join(results_da,
                        contract.expected_result_filename("a" * 32))]).returncode == 0)

        # PP2-PP5: abdeploy CANNOT create / replace / rename / delete in the
        # protected area (directory write permission comes from ownership).
        target = os.path.join(results_da, "forged.json")
        check("PP2 abdeploy cannot create in protected area",
              run_as_abdeploy(["touch", target]).returncode != 0)
        check("PP3 abdeploy cannot replace a protected result",
              run_as_abdeploy(["sh", "-c",
                              "echo forged > %s" % os.path.join(
                                  results_da, contract.expected_result_filename("a" * 32))
                              ]).returncode != 0)
        check("PP4 abdeploy cannot rename within protected area",
              run_as_abdeploy(["mv", os.path.join(results_da,
                          contract.expected_result_filename("a" * 32)),
                          os.path.join(results_da, "x.json")]).returncode != 0)
        check("PP5 abdeploy cannot delete the protected area or its files",
              run_as_abdeploy(["rm", "-rf", results_da]).returncode != 0 and
              os.path.isdir(results_da))

        # PP6: abdeploy cannot remove/recreate the root-owned results parent.
        check("PP6 abdeploy cannot delete the root-owned results parent",
              run_as_abdeploy(["rmdir", results]).returncode != 0 and os.path.isdir(results))

        # PP7: reader rejects a symlink planted by abdeploy inside staging.
        link_path = os.path.join(staging, "result-" + "b" * 32 + ".json")
        run_as_abdeploy(["ln", "-s", "/etc/passwd", link_path])
        verdict = store.verdict_for(staging, "b" * 32, req)
        check("PP7 symlink in untrusted area is never trusted",
              verdict["verdict"] != contract.STATE_PASS)

        # PP8: systemd template shape sanity (parse with systemd-analyze if present).
        template = os.path.join(os.path.dirname(os.path.dirname(
            os.path.abspath(__file__))), "systemd",
            "ab-disk-results-writer.service")
        if shutil.which("systemd-analyze") and os.path.isfile(template):
            r = subprocess.run(["systemd-analyze", "verify", template],
                               capture_output=True, text=True)
            check("PP8 results-writer template verifies", r.returncode == 0, r.stderr)
        else:
            print("SKIP PP8: systemd-analyze unavailable or template not found")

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