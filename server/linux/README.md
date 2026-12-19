# server/linux — Linux server deployment components (Step 69B.1)

Version-controlled home for the Linux server-side integration components of
AB Disk Analyzer, kept separate from the application source (`src/`) and the
Windows release tooling (`tools/`).

## Contents

| File | Purpose |
|---|---|
| `ab_server_contract.py` | Shared request/result contract: schema constants, strict validation, request-ID generation, credential-content scanning, path-safety checks. Library only — no I/O, no networking. |
| `ab_request_intake.py` | Server-side intake classification of staging request files: ACCEPT / DUPLICATE / CONFLICT / MALFORMED / STALE / UNSAFE_NAME. Content-based decisions; mtimes never trusted. |
| `ab_result_store.py` | Authoritative result writer/reader: atomic replacement, forward-only lifecycle, PASS gating, retention by embedded timestamps, symlink/oversize rejection, inter-process store-lock serialization of every mutation (competing writers can never overwrite each other's decisions), and a configurable publication permission policy (temp files private 0600 while writing; approved mode/group applied via os.chmod BEFORE the atomic publish, umask-proof, fail-closed). |
| `systemd/ab-disk-results-writer.service` | TEMPLATE (not installed): restricted `abresults` identity unit, hardening copied from the existing production validation units. |
| `systemd/ab-disk-results-writer.path` | TEMPLATE (not installed): PathChanged watcher on the staging request area. |
| `INSTALLATION-PLAN.md` | Reviewed proposal for the future human-executed deployment: identities, ownership/permission matrix, installation order, backup requirements, verification, rollback, and the flagged missing production information (M-1..M-5). |
| `tests/test_contract.py` | Platform-independent behavioural tests (stdlib only). Run: `py -I server/linux/tests/test_contract.py` |
| `tests/test_posix_permissions.py` | POSIX-only permission tests. CANNOT run on Windows — recorded NOT RUN with exact commands (see the file docstring and TEST-RESULTS.md). |

## What this directory is NOT

- It does **not** reimplement or replace the existing trusted production
  scripts in `/opt/abservers/scripts/` (their contents were not available and
  are deliberately not invented — see INSTALLATION-PLAN.md M-3).
- It does **not** install anything: no systemd unit here is installed, no
  account is created, no permission is changed by anything in this repository.
- It never imports or executes anything supplied through staging; staging
  content is treated as untrusted input validated fail-closed.

## Confirmed production facts (owner read-only assessment, 2026-12-18)

M-1 is RESOLVED for the validation service: `abservers-validate.service` runs
`/usr/bin/python3 -I -B /opt/abservers/scripts/validate-signed-release.py` as
`User=abdeploy`/`Group=abdeploy`, delivered by the drop-in override
`10-signed-validation.conf`, with `ProtectSystem=strict` and EMPTY
`ReadWritePaths`/`ReadOnlyPaths`; both PathChanged watchers are ACTIVE; the
trusted public key `/opt/abservers/keys/disk-analyzer.xml` is root:root 0644;
the trusted scripts directory `/opt/abservers/scripts/` is root:root 0755;
staging, website and deployment backups share one 25 GB filesystem (24 GB
available at assessment time. The assessment was read-only — production was
NOT modified.

M-2 is RESOLVED (Step 69B.1.1): the owner's inventory confirmed the chroot root
`/srv/sftp/abdeploy/` is root:root **0755**, while `staging/` and
`staging/disk-analyzer/` are abdeploy:abdeploy **0750** with uploaded artifacts
generally 0640. The restrictive staging modes are PRESERVED — no document or
template loosens them (earlier documents that said staging was 0755 were wrong
and have been corrected). Protected-area read access for `abdeploy` is granted
through a dedicated read-only group **`abrelease-read`** (results directory
abresults:abrelease-read 2750, published result files 0640) — never world bits;
unrelated accounts have no access.

Details, the updated permission matrix, the preservation requirements (the
override and the public key are never replaced), the future
`ab-disk-results-process.py` integration dependency (§12 of the installation
plan — NOT implemented, deliberately not fabricated) and the remaining open
items (M-4, M-5, M-3 script contents, rehearse-unit identity) are in
`INSTALLATION-PLAN.md` §§2-5, 7-9, 12.

## Design constraints honoured

- Production integration is DISABLED by default on the Windows side until the
  server infrastructure is installed and explicitly enabled.
- Legacy triggers (`VALIDATE`, `DEPLOY-DRYRUN`) keep working unchanged; an
  un-correlated legacy request never establishes automated success.
- No public HTTP status endpoint, no sudo, no weakening of SSH host-key
  verification, no changes to website files.