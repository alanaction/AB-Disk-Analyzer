# LINUX-TESTING.md — Linux testing procedure for the server-side Python components

Status: DOCUMENTED PROCEDURE (Step 69B.2, 2026-12-19; Step 69B.2.1 added the
end-to-end behavioral suite `test_end_to_end_69b21.py`; Step 69B.2.2 added the watcher
functional suite `test_watcher_functional.py`). This document describes how to
run the Linux-facing test suites. The owner-executed Debian 13.8 LXC run of
2026-12-19 (hostname ABServers-Release-Test, IP 10.0.0.149, Python 3.13.5) ran the
UNMODIFIED COMMITTED harness from 5368566: the Python CONTRACT suite
(`test_contract.py`) → 76 passed / 0 failures, and the POSIX battery
(`test_posix_permissions.py`) → 47 passed / 0 failures / 2 BLOCKED (PP13a/PP13b —
accurate pre-installation status: the results processor is not installed at
`/opt/abservers/scripts/` and the results-writer unit is not installed; BLOCKED is
never counted as a pass). An earlier 44/1 run on a temporarily corrected LOCAL copy
(Step 69B.1.4 era) is preserved in TEST-RESULTS.md as history and is superseded by the
committed-harness run. Step 69B.1.4's harness corrections (duplicate makedirs removed,
getfacl initialization + NOT RUN gate, staging-root ownership mirrored to the
owner-confirmed environment, the unrelated-application artifact created as a real 0640
file with PP8h/PP8i positive controls and EACCES-only negative assertions, and the PP13
split into PP13a static validation / PP13b installed-service readiness with BLOCKED
semantics) are CONFIRMED working on real Linux by that run.

Six suites live in `server/linux/`:

| Suite | File | Requirements | Exit codes |
|---|---|---|---|
| Python contract tests (= server-side contract regression) | `tests/test_contract.py` | plain user account; Python 3; stdlib only | 0 pass / 1 failure |
| POSIX permission battery | `tests/test_posix_permissions.py` | POSIX OS; root (euid 0); `setpriv`; `setfacl`/`getfacl`; ACL-capable filesystem | 0 pass / 1 failure / 2 NOT RUN |
| Portable-ZIP verification (Step 69B.2) | `tests/test_zip_verify.py` | Python 3; stdlib only | 0 pass / 1 failure |
| Protected results processor (Step 69B.2) | `tests/test_disk_results_process.py` | Python 3; stdlib only | 0 pass / 1 failure |
| Deployment rehearsal (Step 69B.2) | `tests/test_deployment_rehearsal.py` | Python 3; stdlib only | 0 pass / 1 failure |
| End-to-end 69B.2.1 behavioral suite (Step 69B.2.1; RSA-4096 coverage added in Step 69B.2.2) | `tests/test_end_to_end_69b21.py` | Python 3; stdlib only (E06 posix-publication-mode check is POSIX-only and SKIPs elsewhere) | 0 pass / 1 failure |
| Watcher functional suite (Step 69B.2.2) | `tests/test_watcher_functional.py` | POSIX OS; root (euid 0); the INSTALLED isolated test host (watcher unit active+enabled, abdeploy/abresults identities, trust-key material); `setpriv`; `openssl`; `systemctl` | 0 pass / 1 failure / 2 NOT RUN |

Both run under `python3 -I` (isolated mode): no user site-packages, no cwd injection, no
environment-dependent imports. The production modules (`ab_server_contract.py`,
`ab_result_store.py`) are stdlib-only by design.

---

## 1. Disposable Debian 13 environment (manual procedure)

Use a THROWAWAY environment (VM, container, or cloud instance). The POSIX battery creates a
root-owned sandbox tree and switches between numeric identities (UID/GID 1001–1004 via
`setpriv`); it must never be run on a production host, and it creates NO permanent accounts.

### 1.1 Minimum required packages

```
apt-get update
apt-get install -y acl util-linux python3
```

- `acl` — provides `setfacl` and `getfacl` (required by the battery's ACL checks; the
  battery reports NOT RUN without them).
- `util-linux` — provides `setpriv` (identity switching; preinstalled in the Debian base
  system, listed for completeness).
- `python3` — Debian 13 ships Python 3.13 as `python3`. Required Python: 3.10 or newer
  (the suites use only stdlib features available there: f-strings, `os.geteuid`,
  `subprocess.run(capture_output=True)`). No pip packages of any kind are required.

### 1.2 Required Python version

Any CPython 3.10+. Debian 13 default (`python3` → 3.13) is the reference environment.
The suites are deliberately stdlib-only; no virtualenv is needed. Always invoke with `-I`
(isolated mode) so the tests cannot be affected by ambient `PYTHONPATH`/site-packages.

### 1.3 Required ACL utilities and setpriv

- `setfacl` / `getfacl` (package `acl`): the battery's traverse-only ACL design
  (staging parents 0750, results access granted only through named-group ACL entries)
  cannot be exercised without them.
- `setpriv` (package `util-linux`): every simulated identity (1001 uploader, 1002 writer,
  1004 unrelated) is created with numeric IDs only — never as a permanent account. The
  battery applies an explicit group policy on every invocation (`--groups` when supplementary
  groups are required, `--clear-groups` when none are), so a failed identity switch or a
  failed helper launch is never counted as a successful permission-denied test.

### 1.4 Read-only prerequisite checks

Run these BEFORE the battery; each mirrors one of the battery's own fail-closed NOT RUN
gates. They change nothing:

```
id -u                                   # must print 0 (the battery requires root)
python3 --version                        # 3.10 or newer
command -v setpriv                        # must print a path
command -v setfacl getfacl                # must print paths
python3 -c "import os; print(os.name)"   # must print 'posix'
```

The battery itself re-checks all of these at start-up and exits 2 (NOT RUN) with the exact
missing prerequisite named if any check fails — an unavailable prerequisite is never a
false PASS.

### 1.5 Exact test commands

From the repository root (any path works; the suites locate their own modules by absolute
path derived from `__file__`):

```
python3 -I server/linux/tests/test_contract.py
sudo -H python3 -I server/linux/tests/test_posix_permissions.py
python3 -I server/linux/tests/test_zip_verify.py
python3 -I server/linux/tests/test_disk_results_process.py
python3 -I server/linux/tests/test_deployment_rehearsal.py
python3 -I server/linux/tests/test_end_to_end_69b21.py
sudo -H python3 -I server/linux/tests/test_watcher_functional.py
```

(If already root, drop the `sudo -H`.) PowerShell-equivalent on the development workstation
is documented in the repository root docs; on Windows the POSIX battery correctly reports
NOT RUN (exit 2) and that is the accurate, expected result.

### 1.6 Expected successful outcomes

- `test_contract.py`: exit 0; all applicable checks PASS, 0 failures. (On Windows two
  checks are reported SKIP; on Linux they are applicable and must pass.) The owner's
  2026-12-19 Debian run recorded 76 passed / 0 failures for this suite.
- `test_posix_permissions.py`: exit 0; every executed check PASS, including the
  Step 69B.1.3 additions PP0g (trusted-module import provenance), PP7f/PP7g/PP7h
  (default-ACL inheritance proof on uploader-created request files), PP14 (restrictive
  production directory permissions and published-result shape preserved after the whole
  battery) and the Step 69B.1.4 additions: PP8h/PP8i (the unrelated application's staged
  artifact is a real 0640 uploader:uploader file and the uploader can read it — a positive
  control proving the negative PP8e/PP9e tests deny an EXISTING file, never a missing one)
  and the PP13 split (PP13a static unit validation, PP13b installed-service readiness).
  Every negative permission assertion is accepted only on a specific EACCES/EPERM denial
  (`access_denied()`); a missing file or command error can never count as a passing
  denial. The battery prints its own identity-verification results (PP0a–PP0c) first; if
  any identity switch failed it refuses to continue rather than recording false results.
- BLOCKED lines (Step 69B.1.4, wording updated in Step 69B.2): pre-installation the
  battery is EXPECTED to print BLOCKED status lines for the results processor at
  `/opt/abservers/scripts/ab-disk-results-process.py` (PP13a findings that concern ONLY
  that path; PP13b when the unit is not installed). The processor IS implemented in this
  repository (`server/linux/ab_disk_results_process.py`, tested by
  `tests/test_disk_results_process.py`) but is NOT INSTALLED on any server — BLOCKED is
  the accurate pre-installation status, not a harness defect. BLOCKED is never counted as
  a passing check and never affects the exit code on its own. No dummy processor is
  created and no executable is fabricated to force a result; full systemd verification
  remains a mandatory requirement before installation approval.

- `test_end_to_end_69b21.py` (Step 69B.2.1; RSA-4096 coverage added in Step 69B.2.2):
  exit 0; every check PASS except the one POSIX-only check (E06
  posix-publication-mode), which is SKIPPED on non-POSIX hosts and must pass on Linux.
  This suite exercises the REAL protected-processor entry point with real disposable
  fixture bytes and proves the STEP 69B.2 request-only-PASS defect is eliminated: a valid
  request with no artifacts, a missing/invalid/modified artifact, a request-hash mismatch,
  forged staging evidence, a historical request-only PASS and a previous-candidate PASS all
  fail closed, while an actual valid disposable signed release and an actual successful
  rehearsal pass. The Step 69B.2.2 section additionally proves key-size independence: an
  earned PASS under a disposable RSA-4096 anchor, and refusal of a 4096-signed candidate
  under a foreign 3072-bit anchor. On Windows it records 155 passed / 0 failed / 1 skipped;
  the Linux run must reproduce the same (with E06 applicable and passing).
- `test_watcher_functional.py` (Step 69B.2.2): exit 0; every check PASS. This suite proves
  AUTOMATIC processing through the actual installed `.path` watcher — it NEVER invokes the
  processor manually (only read-only `systemctl` queries). It requires the installed
  isolated test host: the watcher unit active AND enabled, the abdeploy/abresults
  identities, the trust-key pair match, the requests/store directories, `setpriv`,
  `openssl` and `systemctl`. It stages a genuine candidate signed with the installed
  disposable TEST private key as abdeploy, submits the request atomically, waits a bounded
  timeout for the automatic terminal result (default 120 s; override with
  `AB_WATCHER_TIMEOUT_SECONDS`), verifies requestId correlation, PASS state and the
  published 0640/abrelease-read mode, reuses the full earned-PASS assertion, and proves a
  request-only submission can never yield a terminal PASS. It leaves the authoritative
  result files in the store by design (they are the proof of automatic processing) and
  removes exactly its own request/staged artifacts. Gates: non-Linux or non-root → exit 2
  (NOT RUN); missing prerequisites → exit 1 listing every failure (fail closed). It must
  only ever run on the isolated ABServers-Release-Test host — never on production.

Record the REAL output in TEST-RESULTS.md after an actual run. Do not record a Linux pass
for the battery without executing the complete battery.

### 1.7 Troubleshooting

- `NOT RUN: ... requires root` — run under sudo; the battery creates a root-owned sandbox
  and cannot run unprivileged.
- `NOT RUN: setpriv (util-linux) is required` — `apt-get install -y util-linux`.
- `NOT RUN: setfacl is required` / `NOT RUN: getfacl is required` — `apt-get install -y acl`
  (the `acl` package provides both; Step 69B.1.4 added the getfacl NOT RUN gate — a missing
  ACL tool is never a false pass).
- `setfacl: Operation not supported` — the sandbox filesystem does not support POSIX ACLs
  (e.g. a mount with `noacl`). Use the default ext4 root filesystem; do not point TMPDIR
  at a noacl mount.
- Identity-verification failure (PP0a–PP0c) — `setpriv` refused the requested UID/GID or
  group policy; check that the kernel has not restricted unprivileged setpriv usage
  (`kernel.yama`/apparmor policies on the host). The battery fails closed here; never
  work around it by weakening a check.
- A helper launch failure must NEVER appear as a passing permission-denied test. If the
  battery reports an unexpected identity mismatch, treat the whole run as invalid and
  investigate before recording anything.

### 1.8 Cleanup behavior

The battery creates one sandbox root with `tempfile.mkdtemp` and removes it at the end
(`shutil.rmtree(..., ignore_errors=True)`). It creates NO permanent operating-system
accounts (all identities are numeric, applied per-process via `setpriv`), changes no system
configuration, and writes nothing outside its sandbox plus the test process's own stdout.
A disposable VM/container can therefore be reused or discarded freely; there is no
residual state to clean.

---

## 2. GitHub Actions feasibility assessment (PRIVATE repository)

**Assessment: feasible.** GitHub Free plans include Actions minutes for private
repositories, and the `ubuntu-latest` hosted runners satisfy every prerequisite of both
suites without paid add-ons:

- Ubuntu runners ship `setpriv` (util-linux) and support POSIX ACLs on their ext4 root
  filesystem; the `acl` package is installable with the runner's passwordless sudo.
- The runner user has passwordless sudo, so the battery's root requirement is satisfied.
- Python 3.12 (`ubuntu-24.04` image) meets the 3.10+ requirement; both suites are
  stdlib-only, so no dependency installation step is needed beyond `acl`.
- Caveats: (a) hosted runners are Ubuntu, not Debian 13 — the suites are distribution-
  agnostic POSIX code, but a `container: debian:13` job is the faithful option if exact
  Debian parity is ever required; (b) private-repo minutes are a paid-plan resource on
  Free tier allowance — the PROPOSED workflow below is therefore MANUAL-ONLY
  (`workflow_dispatch`) so it never runs automatically and never consumes minutes
  without an explicit human action.

**Nothing in this task enables GitHub Actions, creates a workflow file under
`.github/workflows/`, or changes repository settings.** The workflow below is a DESIGN
RECOMMENDATION only; creating the file would activate it, which is forbidden until the
owner authorizes it in a later phase.

## 3. PROPOSED GitHub Actions workflow (DESIGN ONLY — not installed)

Proposed location if ever authorized: `.github/workflows/linux-server-tests.yml`.
Manual trigger only; no push/schedule trigger; no production contact of any kind (all
tests run against fixtures and the battery's own sandbox).

```yaml
# PROPOSED DESIGN ONLY - Step 69B.1.3. Do not create this file until the owner
# authorizes GitHub Actions for this repository. Manual trigger only so it can
# never consume runner minutes without an explicit human action.
name: linux-server-tests (proposed)
on: workflow_dispatch

jobs:
  python-syntax-validation:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Syntax-validate every server-side Python module
        run: |
          python3 -I -m py_compile \
            server/linux/ab_server_contract.py \
            server/linux/ab_result_store.py \
            server/linux/tests/test_contract.py \
            server/linux/tests/test_posix_permissions.py

  python-contract-tests:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Run the Python contract suite (isolated mode)
        run: python3 -I server/linux/tests/test_contract.py

  posix-permission-tests:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Install ACL utilities (setpriv ships with util-linux, preinstalled)
        run: sudo apt-get update && sudo apt-get install -y acl
      - name: Read-only prerequisite check
        run: |
          test "$(id -u)" = "0" || echo "not root yet"
          command -v setpriv && command -v setfacl && command -v getfacl
      - name: Run the POSIX permission battery as root
        run: sudo python3 -I server/linux/tests/test_posix_permissions.py

  server-contract-regression-debian13:
    # Faithful-Debian parity job: same contract suite inside a Debian 13 container.
    runs-on: ubuntu-latest
    container: debian:13
    steps:
      - uses: actions/checkout@v4
      - name: Run the server-side contract regression suite
        run: python3 -I server/linux/tests/test_contract.py
```

Notes on the proposal:

- The four jobs map exactly to the four requested coverage areas: Python syntax
  validation, Python contract tests, POSIX permission tests in an isolated Linux
  environment, and server-side contract regression (run twice by design — once on the
  hosted Ubuntu image, once inside a real Debian 13 container for distribution parity).
- No job touches production: no SFTP, no HTTPS to abservers.com, no signing keys, no
  credentials. The POSIX battery builds its own sandbox and cleans it up.
- If minutes consumption ever becomes a concern, the manual trigger plus the repository's
  existing self-test discipline (run locally after any tooling change) keeps CI cost at
  zero unless a human explicitly dispatches it.