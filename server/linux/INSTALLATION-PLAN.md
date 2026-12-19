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
| `abdeploy` (UID 1001) | EXISTS | SFTP upload account. Writes staging ONLY. Gets read-only (others-bits) access to the protected results area. No write rights anywhere in the protected area. No sudo. No shell hardening change. |
| `webadmin` (UID 1000) | EXISTS | Website identity. **Gains nothing new.** Publication remains an explicit human action. |
| `abresults` (UID proposed 1002) | **TO CREATE** | Restricted server-side identity that owns the protected results area and runs the results-writer unit. System account: no login shell (`/usr/sbin/nologin`), no home directory requirements, no sudo, no SSH key. |
| root | EXISTS | Owns the chroot root and all `/opt/abservers/scripts/` content. Only root can create the new account and directories below. |

Neither `abdeploy` nor `abresults` gets publication rights. Publication of
validated artifacts to the production website remains an explicit, human,
root-authorized action outside this infrastructure.

## 3. Directory ownership and permission matrix

All paths are inside the existing SFTP chroot `/srv/sftp/abdeploy/` (SFTP-visible
as `/`). Existing protections (root-owned chroot) are preserved and improved.

| Path | Owner:Group | Mode | `abdeploy` | `abresults` | `webadmin` | Notes |
|---|---|---|---|---|---|---|
| `/srv/sftp/abdeploy` (chroot root) | root:root | 0755 | r-x (traverse) | r-x (traverse) | — | **Must be root-owned.** This is what prevents `abdeploy` deleting/recreating the results tree. Verify, do not assume (see §8 M-2). |
| `/srv/sftp/abdeploy/staging/disk-analyzer/` | abdeploy:abdeploy | 0755 | rwx | r-x | — | Unchanged. Staging content is UNTRUSTED input. |
| `/srv/sftp/abdeploy/staging/disk-analyzer/requests/` | abdeploy:abdeploy | 0755 | rwx | r-x | — | **NEW.** Correlated request files land here. `abresults` reads; `abdeploy` owns (untrusted by design). |
| `/srv/sftp/abdeploy/results/` | root:root | 0755 | r-x (traverse) | rwx | — | **NEW.** Parent traversal directory; root-owned so `abdeploy` cannot delete or recreate it. |
| `/srv/sftp/abdeploy/results/disk-analyzer/` | abresults:abresults | 0755 | r-x (read/traverse) | rwx | — | **NEW.** Protected authoritative area. Result files 0644 (others-read lets `abdeploy` retrieve them; only `abresults` can write). |
| `/srv/sftp/abdeploy/results/disk-analyzer/rejected/` | abresults:abresults | 0755 | r-x | rwx | — | **NEW.** Quarantine for malformed/oversize/unsafe staging content (moved by the restricted identity only; never deleted). |

Key traversal rule: `abdeploy` reaches the protected area only through the
root-owned `results/` parent (0755 = traverse + read for others). Because the
parent directory itself is root-owned and mode 0755, `abdeploy` cannot `rm -rf`
or `mkdir` anything inside `results/` — directory write permission comes from
ownership, and `abdeploy` does not own it.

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

No installer in this repository assumes ownership of unrelated website files or
existing deployment backups.

## 8. Missing production information (flagged explicitly)

The following are NOT known and must be collected by a human operator before
installation. They are deliberately NOT invented here:

- **M-1**: Effective `User=`/`Group=` and full unit text of the existing
  `abservers-validate.service` and `abservers-rehearse.service` (the validation
  drop-in contents have not been collected). The results-writer template assumes
  the same hardening shape; verify before copying.
- **M-2**: Actual ownership/mode of the chroot root `/srv/sftp/abdeploy/` and
  of `staging/disk-analyzer/` (must be confirmed root-owned/0755 for §3 to
  hold; if `abdeploy` owns the chroot root, the protected-area guarantee weakens
  and §3 must be redesigned, not assumed).
- **M-3**: Contents of the trusted production scripts
  (`ab-first-signature.py`, `ab-publish.py`, `install-disk-page.py`,
  `rehearse-disk-analyzer.py`, `validate-release.py`,
  `validate-signed-release.py`). Their behaviour is inventoried by description
  only; this repository does not reimplement or replace them.
- **M-4**: Whether the existing validation script already writes any status
  output, and where. If it does, the restricted results area must absorb it in a
  later, authorized step — not silently in this one.
- **M-5**: The UID/GID allocation policy on the host (proposed `abresults` =
  1002 must be confirmed free).

## 9. Installation order (future, human-executed)

1. Collect M-1..M-5 and record answers in this file.
2. Create account `abresults` (no shell, no sudo) with confirmed free UID.
3. Back up every file/directory that will be touched (root-owned backup dir +
   SHA-256 manifest, §7).
4. Create `staging/disk-analyzer/requests/` (owned by `abdeploy`, 0755).
5. Create `results/` and `results/disk-analyzer/` (root-owned parent,
   `abresults`-owned area, 0755) and `results/disk-analyzer/rejected/`.
6. Install the two systemd templates from §5 **after** they have been reviewed
   against M-1; `systemctl daemon-reload`; enable the `.path` unit.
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
  inside staging must be rejected by the reader (fail closed).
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

*This file is planning material checked into the repository for review. It does
not execute anything, does not connect to the production server, and does not
modify production services.*