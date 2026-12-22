# Server installation plan — protected results infrastructure (Step 69B.1)

**STATUS: PROPOSAL ONLY. Nothing in this document has been executed, and no
installation tooling assumes ownership of any production file.** This is the
reviewed, documented proposal for a future HUMAN-EXECUTED deployment on
abservers.com. Every step below is read-only planning; the actual deployment is
a separate, explicitly authorized operation.

Application under integration: AB Disk Analyzer (v1.2.1 in development;
production 1.2.0). Server: Debian 13, Python 3.13.5. Production SFTP chroot
`/srv/sftp/abdeploy/`, accounts `abdeploy` (UID 1001) and `webadmin`
(UID 1000). Trusted root-owned scripts in `/opt/abservers/scripts/`. Existing
systemd PathChanged pairs: `abservers-validate.service/.path`,
`abservers-rehearse.service/.path`.

**Confirmed production facts (owner read-only assessment, 2026-12-18; resolves
M-1 for the validation service — see §8):** the effective validation service is
`abservers-validate.service` with
`ExecStart=/usr/bin/python3 -I -B /opt/abservers/scripts/validate-signed-release.py`,
delivered by the drop-in override
`/etc/systemd/system/abservers-validate.service.d/10-signed-validation.conf`
(the override clears `ExecStart=` and restates the signed-validation command);
effective identity `User=abdeploy` / `Group=abdeploy`; `ProtectSystem=strict`
with `ReadWritePaths` and `ReadOnlyPaths` currently EMPTY. The trusted public
verification key is `/opt/abservers/keys/disk-analyzer.xml` (root:root, 0644);
the trusted script directory `/opt/abservers/scripts/` is root:root, 0755. Both
existing PathChanged watchers are ACTIVE. Filesystem capacity at assessment
time: 25 GB total, 24 GB available, with the staging, website and deployment
backup directories all on the SAME filesystem. The assessment was read-only and
modified nothing. No installation step in this plan may alter the
signed-validation override, the public-key trust configuration or the existing
units (preservation requirements: §7, §8, §9).

---

## 1. Why staging-owned status files are insufficient

The previously proposed design (SERVER-INTEGRATION-CONTRACT.md §2.2, superseded)
placed status files inside the staging area, which `abdeploy` owns and can
modify. That lets the uploading account forge authoritative results. In the
revised architecture, authoritative results live in a **protected area that
`abdeploy` cannot create, replace, modify, rename or delete**, written only by
a separate restricted identity.

## 2. Identities

| Identity | Status | Role |
|---|---|---|
| `abdeploy` (UID 1001) | EXISTS | SFTP upload account. Writes staging ONLY (existing restrictive permissions preserved: `staging/` and `staging/disk-analyzer/` are `abdeploy:abdeploy` **0750**, uploaded artifacts 0640 — owner inventory 2026-12-18; earlier documents that said 0755 for staging were WRONG and are corrected here and in SERVER-INTEGRATION-CONTRACT.md §2.4). Gets read-only access to the protected results area via **supplementary group membership in `abrelease-read`** — NOT via world-readable modes. No write rights anywhere in the protected area. No sudo. No shell hardening change. |
| `abrelease-read` (GID proposed) | **TO CREATE (group)** | Dedicated read-only group for the protected results area. Its ONLY purpose is to let explicitly-approved identities (principally `abdeploy`) read authoritative results without any world/others read bit. Membership is granted explicitly by root (a deliberate, audited human action); no other account gains access through it. |
| `webadmin` (UID 1000) | EXISTS | Website identity. **Gains nothing new.** Publication remains an explicit human action. |
| `abresults` (UID proposed 1002) | **TO CREATE** | Restricted server-side identity that owns the protected results area and runs the results-writer unit. System account: no login shell (`/usr/sbin/nologin`), no home directory requirements, no sudo, no SSH key. **Narrowly scoped access (requirement):** its ONLY staging access is traverse + read of `staging/disk-analyzer/requests/`; it has NO write access anywhere under staging, and its only WRITE location is the protected results area. `ab_result_store.py` keeps temp files private (0600) while writing and applies the approved publication policy (`abresults:abrelease-read` 0640) to the completed file BEFORE the atomic `os.replace` publishes it, so every published transition preserves the approved mode regardless of umask; any permission/ownership failure fails closed. |
| root | EXISTS | Owns the chroot root and all `/opt/abservers/scripts/` content. Only root can create the new account and directories below. |

Neither `abdeploy` nor `abresults` gets publication rights. Publication of
validated artifacts to the production website remains an explicit, human,
root-authorized action outside this infrastructure.

## 3. Directory ownership and permission matrix

All paths are inside the existing SFTP chroot `/srv/sftp/abdeploy/` (SFTP-visible
as `/`). Existing protections (root-owned chroot) are preserved and improved.

| Path | Owner:Group | Mode | `abdeploy` | `abresults` | `webadmin` | Notes |
|---|---|---|---|---|---|---|
| `/srv/sftp/abdeploy` (chroot root) | root:root | 0755 | r-x (traverse) | r-x (traverse) | — | **CONFIRMED root:root 0755** (owner inventory 2026-12-18 — M-2 RESOLVED). This is what prevents `abdeploy` deleting/recreating the results tree. |
| `/srv/sftp/abdeploy/staging/` | abdeploy:abdeploy | **0750** | rwx | r-x | — | EXISTING production mode — owner inventory 2026-12-18 (earlier documents saying 0755 were wrong). PRESERVED unchanged: this step never loosens staging. |
| `/srv/sftp/abdeploy/staging/disk-analyzer/` | abdeploy:abdeploy | **0750** | rwx | r-x | — | EXISTING production mode 0750; uploaded artifacts generally **0640**. PRESERVED unchanged; no world-readable staging is created by this plan. |
| `/srv/sftp/abdeploy/staging/disk-analyzer/requests/` | abdeploy:abrelease-read | **2750** (setgid; created with the staging convention, not 0755) | rwx | r-x | — | **NEW.** Correlated request files land here. `abresults` reads; `abdeploy` owns (untrusted by design). Setgid (2) so every uploaded request inherits the `abrelease-read` group regardless of the creating process's primary group, plus a default ACL (`d:g::r--`) making uploads group-readable umask-proof (defence in depth; see the ACL design below). The implemented, tested model (installer STEP 69B.2.2 normalises this every run); restrictive group-only access never uses world bits. |
| `/srv/sftp/abdeploy/results/` | root:root | 0755 | r-x (traverse) | rwx | — | **NEW.** Parent traversal directory; root-owned so `abdeploy` cannot delete or recreate it. |
| `/srv/sftp/abdeploy/results/disk-analyzer/` | abresults:abrelease-read | **2750** | r-x (traverse) | rwx | — | **NEW.** Protected authoritative area. Setgid (2) so newly created children inherit the `abrelease-read` group; group r-x lets approved members traverse/read. `abdeploy` gets read access ONLY through `abrelease-read` group membership (never world bits), and cannot create/modify/remove/rename/replace authoritative results or replace this parent directory. |
| result files (`result-<32hex>.json`) | abresults:abrelease-read | **0640** | r-- (via group) | rw- (atomic replace) | — | **NEW.** Publication policy is applied by `ab_result_store.py` (`configure_publication_permissions`) to the completed temp file BEFORE the atomic `os.replace`, so every transition preserves the exact approved mode; `os.chmod` sets the mode exactly, so a restrictive umask cannot weaken it; permission/ownership errors fail closed. Temp files during writing are private (0600). |
| `/srv/sftp/abdeploy/results/disk-analyzer/rejected/` | abresults:abresults | 0700 | --- | rwx | — | **NEW.** Quarantine for malformed/oversize/unsafe staging content (moved by the restricted identity only; never deleted). Private internal records stay restricted to the writer identity — unrelated accounts have NO access to anything under the protected area except approved result reads via `abrelease-read`. |

Key traversal rule: `abdeploy` reaches the protected area only through the
root-owned `results/` parent (0755 = traverse + read for others). Because the
parent directory itself is root-owned and mode 0755, `abdeploy` cannot `rm -rf`
or `mkdir` anything inside `results/` — directory write permission comes from
ownership, and `abdeploy` does not own it. Inside
`results/disk-analyzer/` (2750, abresults:abrelease-read), `abdeploy` has
group read/traverse only: it can retrieve authoritative results but can never
create, modify, remove, rename or replace them, and it cannot replace the
parent directory. Unrelated accounts have no access at all (no world bits
anywhere in the protected area).

Restricted-identity scoping (confirmed requirement, 2026-12-18): `abresults`
may traverse `/srv/sftp/abdeploy` and read ONLY the request directory
(`staging/disk-analyzer/requests/`); it never writes under staging. Its only
writable location is the protected results area. The results-writer unit runs
with `ProtectSystem=strict` — confirmed as the shape the existing production
validation unit already uses — which makes the whole hierarchy read-only for the
service, so the unit template explicitly defines its single required writable
path: `ReadWritePaths=/srv/sftp/abdeploy/results/disk-analyzer` (§5). The
confirmed production validation unit runs `ProtectSystem=strict` with EMPTY
`ReadWritePaths`/`ReadOnlyPaths`, consistent with a read-only validation role;
this plan does not change it.

**ACL design for protected-area read access (Step 69B.1.2 section 2 — documented
here and reproduced live by `tests\test_posix_permissions.py`):** `abdeploy`'s
read access to the protected area is granted through the dedicated read-only group
`abrelease-read`, never world bits. The two staging parents keep their production
owner/group modes (0750 abdeploy:abdeploy) and receive TRAVERSE-ONLY named-group
ACL entries (`setfacl -m g:abrelease-read:--x` on `staging/` and
`staging/disk-analyzer/`) — execute only, no read bit — so `abresults` members can
walk the path to a known child but can never LIST or enumerate either staging
directory or read unrelated staged content. `requests/` is created setgid (2750,
abdeploy:abrelease-read) so the kernel assigns EVERY uploaded file the directory's
group regardless of the creating process's primary group (a non-setgid directory
never does this — the design never relies on that), and it additionally carries a
default ACL (`d:g::r--`) so uploaded requests are group-readable umask-proof as
defence in depth. No world bits are granted anywhere; unrelated identities have no
access. POSIX ACL support requires the Debian `acl` package (`setfacl`/`getfacl`;
kernel support is built into Debian kernels). The production permission-requirement
levels are never weakened by this design.

**Capacity (confirmed 2026-12-18):** 25 GB total / 24 GB available, with
staging, website and deployment backups all sharing the SAME filesystem. Every
new path in this plan lives on that filesystem. The design keeps the protected
area bounded (one small JSON result per request; retention by embedded
timestamps in `ab_result_store.py`; `rejected/` quarantine is bounded the same
way). No separate volume is assumed or required. Free space must be re-checked
immediately before the future installation (§9 step 1).

**No sudo is granted to any account.** The root-owned chroot is preserved. No
SSH host-key verification is weakened anywhere in this plan. There is no public
HTTP status endpoint in this step.

## 4. SFTP-visible paths (new contract)

| SFTP-visible path | Purpose | Direction |
|---|---|---|
| `/staging/disk-analyzer/` | Existing staging finals + triggers | Windows uploads (unchanged) |
| `/staging/disk-analyzer/requests/` | Correlated request JSON files | Windows uploads; server reads |
| `/results/disk-analyzer/` | Protected authoritative results | Server writes; Windows reads (read-only retrieval) |

The Windows tooling never lists or writes `/results/` unless the server
integration has been explicitly enabled locally (see §6 of the request-correlation
section in SERVER-INTEGRATION-CONTRACT.md); the default is DISABLED.

## 5. systemd configuration (templates, NOT installed)

Templates: `server/linux/systemd/ab-disk-results-writer.service` and
`.path`. They model the existing PathChanged pattern:

- `.path` watches `/srv/sftp/abdeploy/staging/disk-analyzer/requests`;
- `.service` (Type=oneshot, `User=abresults`) runs the processing script and
  hardening block copied from the existing production validation units
  (NoNewPrivileges, ProtectSystem=strict, ProtectHome, PrivateTmp,
  PrivateDevices, ProtectKernelTunables/Modules, ProtectControlGroups,
  RestrictSUIDSGID, LockPersonality, empty CapabilityBoundingSet,
  RestrictAddressFamilies=AF_UNIX, MemoryMax=256M, CPUQuota=50%) plus
  `ReadWritePaths=/srv/sftp/abdeploy/results/disk-analyzer`.

Existing production units are **not modified by this step**. A later migration
(replacement or drop-in `Restart=`/hardening additions) requires its own
authorization, backup and checksum verification (see §7 order of operations).

Confirmed 2026-12-18 (owner read-only assessment): the effective validation
unit `abservers-validate.service` runs as `User=abdeploy`/`Group=abdeploy`
with `ProtectSystem=strict` and EMPTY `ReadWritePaths`/`ReadOnlyPaths`; its
`ExecStart` is delivered by the drop-in override
`/etc/systemd/system/abservers-validate.service.d/10-signed-validation.conf`,
which must be preserved exactly (§7). The results-writer template above already
defines its writable paths explicitly for the same `ProtectSystem=strict`
reason: strict mode makes `/srv` read-only for the service, so
`ReadWritePaths=/srv/sftp/abdeploy/results/disk-analyzer` is the unit's ONLY
writable location and must stay exactly that — never broadened.

## 6. Script and trigger compatibility

- Legacy triggers keep working: `VALIDATE` content remains
  `"{manifestSha256}  {version}"` and `DEPLOY-DRYRUN` remains the rehearsal
  trigger. The existing production pipeline is untouched.
- Correlated requests are ADDITIVE: a `request-<requestId>.json` file in the new
  `requests/` directory. The server does not have to understand them for legacy
  behaviour to continue; nothing assumes it does.
- **A legacy trigger with no correlated identity NEVER establishes automated
  success under the new workflow.** The Windows side treats an observed legacy
  trigger or an observed upload as transfer evidence only.
- Migration strategy (deliberate, two-phase):
  1. Phase A (this step): Windows ships correlated request files alongside the
     unchanged legacy triggers; server integration stays DISABLED; no live use.
  2. Phase B (after server infrastructure is installed and verified): the
     restricted writer consumes requests and publishes protected results; the
     Windows side is enabled explicitly by a human (`Manage-Release.ps1`
     integration gate); legacy triggers remain as a compatibility fallback and
     are then retired by a separate decision.

## 7. Backup requirements before ANY future replacement

Before any future installation step replaces or modifies a production file:

1. Copy the file to `/opt/abservers/backups/disk-analyzer/<date>/` (root-owned).
2. Record its SHA-256 in a backup manifest **before** replacement.
3. Verify the replacement's SHA-256 after installation and append it to the same
   manifest.
4. Never replace: unrelated website files under `/var/www/abservers.com/`,
   existing deployment backups, SSH host keys, or any file this step did not
   explicitly plan to change.
5. **Preservation requirements (confirmed production configuration, 2026-12-18):**
   the signed-validation override
   `/etc/systemd/system/abservers-validate.service.d/10-signed-validation.conf`
   and the trusted public verification key `/opt/abservers/keys/disk-analyzer.xml`
   (root:root, 0644) must be PRESERVED EXACTLY — never replaced, regenerated,
   moved or re-permissioned by any future installation step. The proposed
   migration accommodates the existing override (it leaves the validation unit
   and its drop-in untouched); record both files' SHA-256 before installation
   and verify they are byte-identical afterwards (§9 step 3, §10).

No installer in this repository assumes ownership of unrelated website files or
existing deployment backups.

## 8. Missing production information (flagged explicitly)

Status after the owner's read-only production assessment of 2026-12-18. Items
still open must be collected by a human operator before installation; they are
deliberately NOT invented here:

- **M-1 — RESOLVED for the validation service (2026-12-18 assessment);
  residual open.** Confirmed: `abservers-validate.service` runs
  `User=abdeploy`/`Group=abdeploy`; `ExecStart=/usr/bin/python3 -I -B
  /opt/abservers/scripts/validate-signed-release.py` delivered by the drop-in
  override `/etc/systemd/system/abservers-validate.service.d/10-signed-validation.conf`
  (clears `ExecStart=` then restates it); `ProtectSystem=strict` with EMPTY
  `ReadWritePaths`/`ReadOnlyPaths`; both existing PathChanged watchers ACTIVE.
  RESIDUAL (still not collected): the effective `User=`/`Group=` and full unit
  text of `abservers-rehearse.service`. The results-writer template mirrors the
  confirmed validation shape plus its explicit `ReadWritePaths`; verify against
  the rehearse unit before copying anything to it.
- **M-2 — RESOLVED (owner inventory, 2026-12-18).** Actual ownership/mode
  recorded: chroot root `/srv/sftp/abdeploy/` is **root:root 0755** (the
  protected-area guarantee of §3 holds as designed); `staging/` is
  `abdeploy:abdeploy` **0750**; `staging/disk-analyzer/` is
  `abdeploy:abdeploy` **0750**; uploaded artifacts generally **0640**. The
  restrictive staging modes are PRESERVED — nothing in this plan loosens them.
  The new `requests/` directory follows the documented §3 model: setgid **2750**
  abdeploy:abrelease-read with a default ACL (`d:g::r--`) — group-only access,
  never world bits, never looser than the staging convention (Step 69B.2.2
  installer normalises it every run). No redesign was needed.
- **M-3 — PARTIALLY RESOLVED (2026-12-18).** Confirmed: the trusted script
  directory `/opt/abservers/scripts/` is root:root, 0755; the trusted public
  verification key `/opt/abservers/keys/disk-analyzer.xml` is root:root, 0644;
  the effective validation entry point is `validate-signed-release.py` (via the
  drop-in). STILL OPEN: the contents of the trusted production scripts
  (`ab-first-signature.py`, `ab-publish.py`, `install-disk-page.py`,
  `rehearse-disk-analyzer.py`, `validate-release.py`,
  `validate-signed-release.py`). Their behaviour is inventoried by description
  only; this repository does not reimplement or replace them.
- **M-4 — OPEN (sharpened by the 2026-12-18 assessment).** Whether the
  existing validation script already writes any status output, and where. The
  confirmed service shape (`ProtectSystem=strict`, EMPTY `ReadWritePaths`) means
  the validation service cannot persist writes into the chroot filesystem at
  all — any status it produces would be transient (PrivateTmp) or delivered by
  another mechanism. If persistent status exists, the restricted results area
  must absorb it in a later, authorized step — not silently in this one.
- **M-5 — OPEN.** The UID/GID allocation policy on the host (proposed
  `abresults` = 1002 must be confirmed free).

## 9. Installation order (future, human-executed)

1. Collect the REMAINING missing information (M-4, M-5 and the M-3 script
   contents; M-1 is resolved for the validation service and M-2 is resolved —
   both recorded in §8) and record the answers in this file. Re-check filesystem
   free space (24 GB was available at the 2026-12-18 assessment; staging,
   website and backups share that one filesystem — §3 capacity note).
2. Create account `abresults` (no shell, no sudo) with confirmed free UID, and
   create the dedicated read-only group `abrelease-read` with a confirmed free
   GID. Grant `abdeploy` membership in `abrelease-read` (explicit, audited,
   root-executed) — this is the ONLY access path by which the uploading account
   reads authoritative results.
3. Back up every file/directory that will be touched (root-owned backup dir +
   SHA-256 manifest, §7). Record the SHA-256 of the signed-validation override
   `/etc/systemd/system/abservers-validate.service.d/10-signed-validation.conf`
   and the trusted public key `/opt/abservers/keys/disk-analyzer.xml`; both are
   PRESERVATION-ONLY files (§7 item 5) — they are never replaced, and their
   hashes must be re-verified byte-identical after every step (§10).
4. Create `staging/disk-analyzer/requests/` (owned by `abdeploy:abrelease-read`,
   mode **2750** setgid with a default ACL `d:g::r--` — group-only access per
   the §3 model; never 0755, never world-readable). The Step 69B.2.2 installer
   normalises this ownership/mode/ACL on every run.
5. Create `results/` (root-owned parent, 0755) and
   `results/disk-analyzer/` (`abresults:abrelease-read`, mode **2750** —
   setgid so new children inherit the group) and
   `results/disk-analyzer/rejected/` (`abresults:abresults`, 0700).
6. Install the two systemd templates from §5 **after** they have been reviewed
   against the confirmed production unit shape (M-1, §8); `systemctl
   daemon-reload`; enable the `.path` unit. The existing validation/rehearse
   units and the signed-validation override are NOT modified.
7. Install the results processing script (contents TBD — see M-3/M-4) under
   `/opt/abservers/scripts/`, root-owned, mode 0755, and verify SHA-256.
8. Verify: as `abdeploy`, attempt to write inside `results/disk-analyzer/`
   (must FAIL); as `abresults`, write and read a test result (must SUCCEED);
   confirm existing VALIDATE/DEPLOY-DRYRUN behaviour is unchanged.
9. Only then, and only after explicit owner approval, enable the server
   integration on the Windows side (default remains DISABLED).

## 10. Verification procedures

- Permission matrix probe (read-only checks): `stat -c '%U:%G %a %n'` on every
  path in §3, compared against the table; any mismatch fails closed.
- Negative tests: `abdeploy` create/replace/rename/delete attempts inside the
  protected area must all fail with EACCES/EPERM; symlink creation by `abdeploy`
  inside staging must be rejected by the reader (fail closed). `abresults` write
  attempts anywhere under `staging/` must also FAIL with EACCES/EPERM (its only
  writable location is the protected results area — §2/§3).
- Preservation checks: the SHA-256 of the signed-validation override
  `/etc/systemd/system/abservers-validate.service.d/10-signed-validation.conf`
  and of the trusted public key `/opt/abservers/keys/disk-analyzer.xml` must be
  byte-identical before and after the installation (§7 item 5); any change is a
  hard failure and the installation must be rolled back (§11).
- Functional test: drop one correlated request, confirm exactly one protected
  result transitions PENDING → RUNNING → terminal; drop a malformed request,
  confirm it lands in `rejected/` and never produces a PASS.
- Legacy test: existing VALIDATE trigger behaviour byte-identical after install.

## 11. Rollback

- Disable: `systemctl disable --now ab-disk-results-writer.path` restores
  legacy-only behaviour instantly; the Windows side keeps integration DISABLED
  by default, so rollback needs no client change.
- Remove: delete only the paths created in §9 steps 4–5 and the two unit files;
  restore any backed-up file from the §7 backup with SHA-256 verification.
  Never roll back by deleting backups or touching `/var/www/abservers.com/`.

---

## 12. Future integration dependency: `/opt/abservers/scripts/ab-disk-results-process.py`

**STATUS UPDATE (Step 69B.2.1, 2026-12-19): the processor is IMPLEMENTED IN
THIS REPOSITORY** as `server/linux/ab_disk_results_process.py` (72/0 checks in
`server/linux/tests/test_disk_results_process.py`; 149-check end-to-end
behavioral suite `server/linux/tests/test_end_to_end_69b21.py` exercises the REAL
processor entry point), honouring the interface in §12.1 below. STEP 69B.2.1
ELIMINATED the request-only-PASS defect found by independent review: the processor
now enforces the full lifecycle request → structure → PENDING → RUNNING → actual
operation → authoritative-evidence verification → PASS/FAIL/UNKNOWN, and a
correctly formatted request with NO artifacts can never produce a PASS (every
missing dependency fails closed). It is **NOT INSTALLED on any server** — the
production path `/opt/abservers/scripts/ab-disk-results-process.py` still does not
exist, the results-writer `.path`/`.service` pair remains uninstalled, and the
Windows integration gate stays DISABLED (the default). Installation remains a
future, human-executed action (§9; the generated installer is §15 and
tools/Install-IsolatedTestHost.ps1). The §12.2 collection list is still open: the
processor consumes correlated REQUEST files through the repository libraries and
never assumes how the legacy production scripts report outcomes; M-3/M-4 must
still be collected before any production-facing integration. Nothing in Step
69B.1, 69B.1.1, 69B.2 or 69B.2.1 installs, enables, deploys or simulates it on a
server.

### 12.1 Precise integration interface the processor must satisfy

The processor is the ONLY bridge between the existing trusted production scripts
and the protected results store. Its required interface (all of it enforced by
the repository libraries, so the processor itself stays small):

1. **Inputs (read-only):**
   - `/srv/sftp/abdeploy/staging/disk-analyzer/requests/request-<32hex>.json`
     — classified with `ab_request_intake.classify_request_file` (ACCEPT /
     DUPLICATE / CONFLICT / MALFORMED / STALE / UNSAFE_NAME). Staging content is
     untrusted: no path from a request is ever followed or executed.
   - The existing signed-validation outcome of `validate-signed-release.py`
     (triggered by the legacy `VALIDATE` file, content
     `"<manifestSha256>  <version>"`) and the rehearsal outcome of
     `rehearse-disk-analyzer.py` (triggered by `DEPLOY-DRYRUN`). HOW these
     scripts report outcomes today is **unknown and must be collected** (M-3/
     M-4) before the processor is written; the processor must NOT assume they
     write anything.
2. **Outputs (only via `ab_result_store`):**
   - `write_initial_result` / `transition_result` for each correlated request
     (forward-only lifecycle PENDING → RUNNING → PASS/FAIL/UNKNOWN; PASS only
     when every check PASSes; FAIL only with an errorCode; conflicting identity
     on the same requestId refused; terminal states never overwritten).
   - Publication policy configured at startup:
     `configure_publication_permissions(file_mode=0o640, group="abrelease-read")`
     so published files are exactly `abresults:abrelease-read` 0640 regardless
     of umask; the store lock serializes concurrent writers.
   - Retention by embedded timestamps only (`retain_results`), never mtimes.
3. **Boundaries it must respect:** runs as `abresults` under
   `ProtectSystem=strict` with the single `ReadWritePaths` entry
   `/srv/sftp/abdeploy/results/disk-analyzer`; never writes under staging;
   never publishes to the website; never touches the signed-validation override,
   the trusted public key or the existing publisher; no sudo, no elevation.
4. **Trigger semantics:** the processor consumes the CORRELATED request files,
   not the legacy trigger files. Legacy triggers keep driving the existing
   production scripts unchanged; the processor must never delete or modify them.

### 12.2 Production script contents required before the next phase (collection list)

A human operator must provide these READ-ONLY before the processor is designed;
their contents are deliberately NOT invented in this repository (M-3):

| Production artifact | Why it is needed |
|---|---|
| `/opt/abservers/scripts/validate-signed-release.py` | How a signed validation records its outcome (file? journal log? exit code?) determines how the processor learns validation results. |
| `/opt/abservers/scripts/rehearse-disk-analyzer.py` (and the effective unit text of `abservers-rehearse.service` — M-1 residual) | Same question for rehearsal outcomes; rehearsal must never be able to satisfy a validation query. |
| `/opt/abservers/scripts/ab-first-signature.py`, `ab-publish.py`, `install-disk-page.py`, `validate-release.py` | To confirm the processor does not collide with or duplicate existing behaviour, and that preservation requirements (§7 item 5) are honoured. |
| Effective `User=`/`Group=` and full unit text of `abservers-rehearse.service` | M-1 residual; the results-writer template must be verified against it before installation. |
| Host UID/GID allocation policy (M-5) | Confirm proposed `abresults` UID and `abrelease-read` GID are free. |
| Whether any persistent status output already exists (M-4) | If it does, the protected area absorbs it in a later authorized step — never silently here. |

---

## 13. Step 69B.2 preparation assessment (PLANNING ONLY — recorded 2026-12-19; Step 69B.2 development authorized 2026-12-19 — this task performs DEVELOPMENT AND ISOLATED TESTING ONLY; no production access, no installation)

The owner's isolated Debian 13.8 LXC test environment (ABServers-Release-Test,
10.0.0.149, Python 3.13.5, unprivileged Proxmox LXC, ZFS-backed, functional
POSIX ACL) has executed the COMMITTED harness from 5368566: contract suite
76 PASS / 0 FAIL, and the POSIX battery 47 PASS / 0 FAIL / 2 BLOCKED (PP13a/
PP13b — accurate pre-installation results; BLOCKED is never counted as a pass).
An earlier run of a temporarily corrected LOCAL COPY before the 69B.1.4 harness
corrections was recorded as 44 PASS / 1 FAIL; the committed-harness results above
supersede it. The concise list below is the production script content /
configuration information a human operator must collect (read-only) before any
production-facing phase. Nothing here is invented, guessed or connected to; every
item is a collection requirement.

### 13.1 Real protected server results processing

1. Deployment of the results processor to production. The processor IS
   IMPLEMENTED IN THIS REPOSITORY (server/linux/ab_disk_results_process.py,
   Step 69B.2; see the §12 status update); what remains open is the human-executed
   installation (§9) plus the §12.2 collection list (how the legacy production
   scripts report outcomes — M-3/M-4 — which the processor must never assume).
2. The effective unit text and `User=`/`Group=` of the production validation and
   rehearsal units (M-1 residual) — the results-writer templates must be verified
   against them before installation; the signed-validation override
   `10-signed-validation.conf` and the public trust key
   `/opt/abservers/keys/disk-analyzer.xml` are preserved byte-identical (§7).
3. Host UID/GID allocation policy (M-5) — confirm the proposed `abresults` UID
   and `abrelease-read` GID are free, and confirm the staging area modes
   (abdeploy:abdeploy 0750, artifacts 0640) stay PRESERVED (never loosened).
4. SFTP chroot layout confirmation for the results path
   (`/srv/sftp/abdeploy/results/disk-analyzer` reachable from the writer's
   ProtectSystem=strict ReadWritePaths), including whether `/srv/sftp` is the
   production chroot root or a bind.

### 13.2 Authenticated portable ZIP verification

5. The signed-manifest field set the server will accept for ZIP trust: the
   OPTIONAL `zipSha256`/`zipSize` fields are PROPOSED in
   SERVER-INTEGRATION-CONTRACT.md §3 — the owner must decide whether the Windows
   manifest generator starts emitting them (client change = new authorization),
   or whether ZIP trust stays client-side only.
6. The canonical portable-ZIP download URL contract (already implemented
   client-side in tools\Test-ProductionRelease.ps1) — confirm the production
   URL layout matches, read-only, before any server-side ZIP handling exists.
7. Whether the production server will EVER verify ZIP contents (new capability)
   or only record client-computed digests (no server change) — a decision, not
   an assumption.

### 13.3 Validation result integration

8. How `validate-signed-release.py` records its outcome today (M-3): outcome
   file, journal log, exit code, or nothing — the processor must not assume.
9. The exact request-file identity fields the server should echo into protected
   results (requestId 32-hex, version, manifest/signature/exe/ZIP SHA-256s) —
   already fixed in ab_server_contract.py; confirm the server side can carry
   them without schema drift.

### 13.4 Deployment rehearsal integration

10. How `rehearse-disk-analyzer.py` reports rehearsal outcomes today (M-3/M-4),
    and the effective `abservers-rehearse.service` unit text (M-1 residual) —
    rehearsal must never be able to satisfy a validation query; the two result
    kinds stay separate (SR19–SR20 client-side separation is the model).
11. The DEPLOY-DRYRUN trigger preservation requirement: confirm the existing
    trigger file content/semantics are unchanged after installation (§10 legacy
    test).

### 13.5 Interruption recovery

12. Confirmation that the client-side durable journal + per-requestId correlation
    records (STEP 69B.1/69B.1.2, tests JR1–JR17/WF21–WF22) are sufficient for
    the owner's recovery expectations, and whether the server needs its own
    durable record (PROPOSED; not designed here).
13. The owner's rollback expectations for the protected area (retention window,
    `retain_results` policy) — embedded timestamps only, never mtimes.

### 13.6 Preservation of the existing signed update contract

14. Nothing in 69B.2 may change the RSA-3072/PSS-SHA256 verification order
    (signature verified BEFORE any field is trusted), the embedded public trust
    key, or the HTTPS-only abservers.com origin. The collection list above must
    be reviewed against CLAUDE.md scope rules and UPDATE-SYSTEM.md at 69B.2
    authorization time.
15. The 1.1.0→1.2.0 manual first-install constraint stays documented wherever
    update behaviour is described (DEPLOYMENT.md §4); 69B.2 must not imply
    otherwise.

Standing rules for 69B.2 (from ROADMAP.md / CLAUDE.md): screenshots never
fabricated; local preview before publication; unrelated website content
protected; no unrestricted production website access for Claude; production
publication always requires explicit human authorization; previous-version
downloads preserved.

## 14. Trusted validation evidence architecture (Step 69B.2 section 7;
## STEP 69B.2.1: the trusted artifact-validation component is now IMPLEMENTED
## IN THIS REPOSITORY as server/linux/ab_trusted_validation.py)

This section records the DESIGN of the trusted-evidence chain that turns an
owner-triggered validation into an authoritative, non-forgeable result the
Windows client may rely on. It is design documentation for a future
human-executed installation; nothing here is installed or connected by this
task. The architecture deliberately introduces NO new trust mechanism: every
forge-resistance property below is enforced by permissions and code that
already exist in this repository and are covered by committed tests.

**STEP 69B.2.1 addition — trusted artifact validation (IMPLEMENTED in code).**
`server/linux/ab_trusted_validation.py` is the TRUSTED component that runs under
the restricted processor identity and independently establishes the identity of the
staged release candidate BEFORE any manifest field is trusted: (1) the detached
signature is verified (RSA-3072/PSS-SHA256) over the EXACT bytes of latest.json
using the approved public trust anchor — no manifest field is parsed as
authoritative before this succeeds; (2) the manifest is then authenticated
field-by-field against the request identity and the ACTUAL staged bytes (EXE
digest/size, ZIP digest/size); (3) the portable ZIP is verified with the
established ab_zip_verify module. Design rules: established cryptographic
implementations only (`cryptography` when importable, else the system `openssl`
CLI; if NEITHER is available every signature-dependent check FAILS CLOSED — the
module never produces a PASS without a crypto backend and never hand-rolls RSA);
bounded reads enforced DURING the read (never after); symlinks refused (O_NOFOLLOW
+ lstat); the exact bytes verified are the exact bytes the processor hands to the
remainder of the operation; staged application files are NEVER executed and no
staged module is ever imported (the ZIP is opened as data only). This is the
component that makes the request-only-PASS path impossible: an independently
verified signature + byte-identity check stands between a staging-supplied request
and any authoritative result.

### 14.1 Identities and the evidence chain

1. **Uploader identity (`abdeploy`, the existing SFTP account).** Uploads
   request files into `staging/disk-analyzer/requests/` (2750 setgid
   abdeploy:abrelease-read + default ACL `d:g::r--` — the §3 model, normalised
   by the Step 69B.2.2 installer). By design the uploader can
   create and delete in the REQUEST area only. It has NO write access to the
   protected results area — enforced at the filesystem level (protected area
   is `abresults:abrelease-read` 2750; the uploader is not `abresults` and
   has no write ACL there) and proven by the POSIX battery PP3–PP6
   (uploader cannot create/modify/rename/delete protected results), PP7e
   (writer cannot create in the request area) and PP12 (a symlink planted by
   the uploader inside staging is never trusted). **The uploader can never
   forge results** — not by policy, but by permission topology.
2. **Restricted reader/trigger identity.** The existing production validation
   and rehearsal services already run as `abdeploy` with `ProtectSystem=strict`
   and read-only paths (§8, owner-confirmed 2026-12-18). They keep triggering
   the legacy `VALIDATE` / `DEPLOY-DRYRUN` contract unchanged.
3. **Results writer identity (`abresults`, proposed UID 1002).** The ONLY
   identity that may create/transition files in the protected results area
   (`results/disk-analyzer/` 2750 setgid, published files 0640
   abresults:abrelease-read, umask-proof publication policy in
   `ab_result_store.py`). It writes exclusively through the repository
   libraries: forward-only lifecycle (PENDING → RUNNING → terminal), terminal
   states never overwritten, conflicting identity on the same requestId
   refused and quarantined (`rejected/`, copy-only 0600), retention by
   embedded timestamps only.
4. **Read-only consumers.** `abdeploy` reads authoritative results through
   membership in the dedicated read-only group `abrelease-read` — the only
   access path from the uploading account to results (§9 step 2). No world
   bits anywhere; unrelated identities have no access (PP9a–PP9e).

### 14.2 Evidence handoff: staging → processor → protected results

- Request files carry a correlation identity (32-hex requestId bound to the
  exact manifest/signature/exe/ZIP identity) validated by
  `ab_server_contract.py` whitelists; unknown fields are rejected, and
  `includeZip` requires a well-formed `zipSha256`.
- `ab_request_intake.classify_request_file` classifies every upload
  (ACCEPT / DUPLICATE / CONFLICT / MALFORMED / STALE / UNSAFE_NAME); nothing
  from a request path is ever followed or executed.
- The processor (`ab_disk_results_process.py`) builds its dedup state from the
  PROTECTED store only — never from staging content — and quarantines
  conflicting or forged-looking content copy-only.
- The Windows client never trusts a bare file: it resolves correlation through
  durable per-requestId records, requires the full 64-hex identity match
  (`Get-ServerResultCorrelationFailures`), and treats absence, malformed
  records, foreign requestIds and ties as UNKNOWN (SR21–SR22, JR11–JR15).
  A stage advances ONLY on a fully correlated PASS (`Get-ExternalStageEvidence`,
  WF23–WF24).

### 14.3 Do not grant (standing, verbatim)

- Do not grant: Production publication permissions.
- Do not grant: Passwordless sudo.
- Do not grant: Unrestricted staging write access.
- Do not grant: Unrestricted filesystem access.
- Do not grant: Access to production private keys.
- Do not grant: Authority for the uploader to forge results.

### 14.4 Behavioral coverage of the boundary

The trust boundary above is not asserted by documentation alone: the POSIX
battery (PP3–PP6b, PP7a–PP7h, PP8a–PP8g, PP9a–PP9e, PP12) enforces the
permission topology live on Debian with real identities; the processor suite
(72 checks) covers forged results, identity conflicts, quarantine and
fail-closed guards at library level; the end-to-end behavioral suite
(server/linux/tests/test_end_to_end_69b21.py, 149 checks) exercises the REAL
processor entry point with real disposable fixture bytes and proves the
request-only/mismatched/forged/historical-PASS cases all fail closed; the
client-side SR/JR/WF suites enforce absence-is-never-success on Windows.
PP13a/PP13b remain BLOCKED until the unit is actually installed — accurately,
never as a pass.

## 15. Test-only installation procedure (Step 69B.2 section 11 — GENERATED,
## NOT EXECUTED; human-operator runbook for the DISPOSABLE test environment only)

**Executable installer (STEP 69B.2.1; hardened in STEP 69B.2.2):** this
procedure is also available as a generated script,
`tools/Install-IsolatedTestHost.ps1`, with `-Mode plan` (default),
`-Mode apply`, `-Mode verify`, `-Mode rollback` and `-Mode cleanup`. It was
GENERATED but NOT
EXECUTED (only its offline plan mode was verified on the development
workstation): no connection to either Linux server has been made. The
STEP 69B.2.2 hardening makes watcher activation fail-closed: the
`ab-disk-results-writer.path` unit is explicitly enabled and started
immediately, any enablement/activation failure is fatal, the watcher is
positively verified active AND enabled, the oneshot service's completion is
verified with systemd exit-status semantics (Result=success AND
ExecMainStatus=0), installation cannot report success with an inactive
watcher, and the requests area is normalised every run (2750
abdeploy:abrelease-read, setgid + default ACL). Like this runbook it enforces
the scope guard below (it refuses production Web-Server and 10.0.0.148 and
requires positive identification of the isolated test host), uses disposable
test trust material exclusively, and never deletes an account or file it did
not create or explicitly manage.

**Scope guard:** this procedure targets the owner's DISPOSABLE test container
ABServers-Release-Test (10.0.0.149) ONLY. **Production Web-Server 10.0.0.148
must never be targeted by this procedure** — every step below verifies the
target host identity before acting and refuses to continue if the target is not
the disposable test environment. No step may ever be run against 10.0.0.148.
This task generated the procedure; it did NOT execute any of it.

Default mode is PLAN/VERIFY: the operator reviews the plan and runs the
verification steps first. APPLY happens only on an explicit human action,
never automatically, and never as part of the guided release workflow.

1. **Preconditions (verify, read-only).** Confirm the target host is the
   disposable test container (hostname ABServers-Release-Test / 10.0.0.149);
   confirm Python 3.13.x, `setpriv`, `getfacl`/`setfacl`, `openssl`,
   `systemctl`; snapshot a clean baseline (file list + SHA-256 manifest) of
   everything the procedure will touch. Refuse to continue if the target is not
   the disposable environment.
2. **Disposable trust material ONLY.** Generate a disposable RSA key pair
   INSIDE the test container for test-origin signature verification
   (`keyOrigin="test"`); production private keys are never touched, copied,
   referenced or generated. The embedded production PUBLIC trust key
   `/opt/abservers/keys/disk-analyzer.xml` is PRESERVATION-ONLY and is never
   replaced, re-permissioned or removed.
3. **Identities.** Create the proposed test identities with the confirmed
   free IDs (owner confirmed 2026-12-18: UID 1002, GID 1002, GID 1003 —
   recheck before applying): `abresults` (no shell, no sudo) and group
   `abrelease-read`; grant the test uploader (abdeploy-equivalent) membership.
4. **Hierarchy.** Create the production-mirroring hierarchy exactly as §3
   documents (staging 0750 abdeploy:abdeploy; requests/ 2750 setgid + default
   ACL; results/ root 0755 parent; results/disk-analyzer/ 2750
   abresults:abrelease-read; rejected/ 0700). Restrictive staging modes are
   PRESERVED, never loosened.
5. **Deploy + enable.** Copy the repository processor to the test path
   `/opt/abservers/scripts/ab-disk-results-process.py` (root:root 0755,
   SHA-256 recorded); install the two template units from §5 after review;
   `systemctl daemon-reload`; enable the `.path` unit. STEP 69B.2.2 makes this
   fail-closed: the watcher is explicitly enabled AND started immediately, any
   enablement/activation failure aborts installation, the watcher is verified
   active and enabled, and the oneshot service's completion is verified
   (Result=success AND ExecMainStatus=0) — installation can never report
   success with an inactive watcher. Existing validation/rehearse units and the
   signed-validation override are NOT modified.
6. **Verify.** Run the POSIX battery, the watcher functional test
   (`test_watcher_functional.py` — proves AUTOMATIC processing through the
   installed watcher; see server/linux/LINUX-TESTING.md) and the
   contract/zip/processor/rehearsal suites AS the simulated identities; confirm
   PP13a/PP13b transition from BLOCKED to PASS only when the unit is genuinely
   installed; run the §10 negative tests (uploader cannot write the protected
   area; writer cannot write staging; symlink never trusted; malformed request
   quarantined, never PASS).
7. **Rollback / cleanup.** Disable the units; remove ONLY the paths created in
   steps 3–5; restore anything backed up in step 1 with SHA-256 verification;
   never roll back by touching unrelated files, `/var/www/abservers.com/`, the
   signed-validation override or the public trust key. The Windows integration
   gate stays DISABLED (default) throughout — enablement is a separate, later,
   explicit human action (`Manage-Release.ps1 -Action enable-server-integration`)
   and is NOT part of this test-only procedure.

## 16. SSH readiness assessment (STEP 69B.2.5 section 5 — documented
## 2026-12-20; CLAUDE has established NO SSH or SFTP connection to ANY host,
## and weakens NO existing target identity protection)

**Transport shape (as implemented).** `tools/Install-IsolatedTestHost.ps1`
connects from the Windows workstation using the built-in OpenSSH client
(`ssh.exe` / `scp.exe`) with `-o BatchMode=yes`. BatchMode never prompts:
**key-based authentication is mandatory** — a password-only setup fails closed
with "cannot reach the target host". The installer stages the bootstrap over
`scp`, executes it over `ssh`, and propagates the bootstrap's exit status.

**Authentication requirements (all owner-executed).**
1. OpenSSH client present on the workstation (standard on Windows 10/11).
2. An operator key pair whose PUBLIC half is installed in
   `root@ABServers-Release-Test (10.0.0.149):/root/.ssh/authorized_keys`
   (mode 0600). The private key never leaves the workstation.
3. Host-key trust: the installer uses
   `StrictHostKeyChecking=accept-new` (trust-on-first-use). The owner should
   observe the container's host-key fingerprint OUT-OF-BAND (container console:
   `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`) before or immediately
   after first contact and confirm it matches the recorded `known_hosts`
   entry. Never weaken this to `StrictHostKeyChecking=no` or
   `UserKnownHostsFile=NUL` — that would defeat the target identity protections
   below, which STEP 69B.2.5 does NOT relax: the installer refuses
   `Web-Server` and `10.0.0.148` BEFORE any connection, requires the target
   to be exactly `ABServers-Release-Test` / `10.0.0.149`, and the bootstrap's
   `identify_host` positively identifies the remote test host.
4. No production credential, password, token or endpoint is involved at any
   point in this readiness path.

**Owner-executed readiness checks (Windows PowerShell).** Steps 1–3 involve no
connection to any host; step 4 is the first contact and is owner-executed:

```powershell
# 1. OpenSSH client present?
Get-Command ssh.exe, scp.exe | Format-Table Name, Version, Source
ssh -V

# 2. Test container SSH port reachable from this workstation?
Test-NetConnection 10.0.0.149 -Port 22

# 3. Record the container's host-key fingerprint OUT-OF-BAND (via the
#    container console), e.g.:  ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub

# 4. Key-based, non-interactive auth works (the exact shape the installer
#    requires)? Expect: ABServers-Release-Test / root / Linux.
ssh -o BatchMode=yes -o ConnectTimeout=10 root@10.0.0.149 "hostname; id -un; uname -sr"

#    First contact records the host key (accept-new); verify it against step 3:
ssh-keygen -F 10.0.0.149

# 5. If no suitable key exists yet (owner-executed; private key never leaves
#    the workstation):
ssh-keygen -t ed25519 -f "$HOME\.ssh\abservers_release_test"
#    then append the .pub half to root@10.0.0.149:/root/.ssh/authorized_keys
#    via the container console (mode 0600), and re-run step 4.
```

**Readiness verdict.** The workstation-side prerequisites are verifiable with
the read-only checks above; the only outstanding prerequisites before a
HUMAN-EXECUTED installer run are (a) the operator public key installed in the
test container's `authorized_keys` and (b) out-of-band host-key fingerprint
confirmation. `-Mode plan` remains usable offline for plan review without any
connection. No SSH or SFTP connection has been established by CLAUDE for this
assessment, and this section authorizes none.

---

## 17. Legacy residual staging directory and post-recovery handling
## (STEP 69B.2.9.1 — documented 2026-12-20 from the owner's first native
## read-only diagnostic; no remote change is made by this section)

**Observed fact (owner-executed native read-only diagnostic, 2026-12-20).**
The interrupted installation on ABServers-Release-Test left exactly one residual
staging directory: `/var/tmp/ab-di-stage-20261220114028`. It was created by the
ORIGINAL interrupted installer commit **e06541f**, which predates the identity
marker (`.ab-stage-marker`) introduced in later corrections. The directory
therefore carries NO attribution marker by construction — this is expected, not
evidence of tampering.

**Handling policy (unchanged, never weakened).**
1. Attribution requires ALL of: name pattern `ab-di-stage-<digits>`, real
   directory, numeric uid 0, and the exact bootstrap.sh/modules/tests/systemd
   shape PLUS the identity marker where the generating installer version would
   have written one. The attribution requirements are NEVER relaxed to make this
   directory automatically eligible for removal.
2. Because it predates the marker, the marker-less directory is UNATTRIBUTABLE
   under the current rules and is therefore PRESERVED with a WARNING by
   reconcile_residual_staging during apply, rollback and cleanup. It survives
   every recovery attempt byte-identical (proven by harness scenarios S38).
3. Its presence does NOT block recovery: apply refuses only on an
   UNKNOWN/malformed manifest, an unexpected host identity, or unresolved
   recovery evidence — not on the existence of a preserved unattributable
   residual. A positively-verified legacy empty-attribution manifest is the
   authorized entry into controlled recovery even while the residual remains.

**Post-recovery handling (owner-executed, future).** After a successfully
completed recovery (status axes verified, functional tests green), the directory
may be removed ONLY by a human operator who has independently confirmed it is
stale content from the interrupted e06541f attempt (e.g. via the container
console: contents listing, creation time, absence of any running installer).
The installer itself never removes it automatically, and no step of this task
removed it. If the directory is instead deliberately retained as evidence, that
is equally acceptable — preservation is the safe default and removal is the
human decision.

---

*This file is planning material checked into the repository for review. It does
not execute anything, does not connect to the production server, and does not
modify production services.*