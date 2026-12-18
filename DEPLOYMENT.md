# DEPLOYMENT.md — production deployment architecture

Permanent description of how a release reaches production for AB Disk Analyzer, and the
hard boundary between what automation may do and what only a human may do. This document
describes the architecture; it does NOT authorize anyone (including Claude) to execute
production steps. **No production infrastructure was created, modified or exercised by
the release-automation implementation task (2026-12-17).**

## 1. Deployment topology

```
developer machine                         abservers.com (production)
─────────────────                           ──────────────────────
E:\ABServers\Deployment\DiskAnalyzer\
  <version>\            (candidate)
  Logs\                 (tool logs, rotated)
        │
        │  Stage-Release.ps1 (OpenSSH SFTP, alias "abservers-deploy",
        │  host-key verification intact)
        ▼
                                        /staging/disk-analyzer/
                                            ABDiskAnalyzer-<v>.exe
                                            latest.json
                                            latest.json.sig
                                            VALIDATE  (or DEPLOY-DRYRUN for rehearsal)
        ── server-side validation (human/server process) ──
                                            /updates/disk-analyzer/latest.json[.sig]
                                            /downloads/disk-analyzer/ABDiskAnalyzer-<v>.exe
```

- **Staging area:** `/staging/disk-analyzer/` on the production server. Uploads always go
  under unique temporary names first, are size-verified remotely AND download-back
  SHA-256 verified (mismatch = cleanup + refusal), and only then renamed to their final
  names with OpenSSH's no-clobber rename; the renamed finals are re-verified by size and
  download-back hash before the run is reported successful. Existing remote finals are
  backed down to a local backup directory before being replaced (backup failure is a hard
  refusal). A failed upload therefore leaves no final-named artifact and no trigger
  (verified by harness tests S3, S8–S12).
- **Trigger contract:** the presence of a trigger file is the signal for the next stage.
  - `DEPLOY-DRYRUN` — rehearsal only; created by `Stage-Release.ps1 -Rehearse`.
  - `VALIDATE` — requests server-side validation; created only by an explicit human
    invocation of Stage-Release without `-Rehearse`.
  - `DEPLOY` — the live publication trigger. **Stage-Release hard-refuses to create it.**
    Live publication is entirely a human/server-side process.
- **Trigger content:** `<sha256-of-exact-signed-latest.json>  <version>` — the
  publication authorization hash (see §2).

## 2. Publication authorization hash

The authoritative authorization value for publishing a manifest is the **SHA-256 of the
exact signed `latest.json` bytes** — not of the exe, not of a re-serialized JSON, not of
the `.sig` file. Consequences:

- The signature covers the exact manifest bytes; the authorization hash identifies those
  exact bytes. Any re-serialization, pretty-printing or BOM addition invalidates both.
- `latest.json` must be served UTF-8 **without BOM**; the server must not compress,
  re-encode or otherwise alter the body after signing.
- The hash is computed by `Get-Sha256Hex` over the candidate's `latest.json` at staging
  time and recorded in the trigger content; it is also reproducible from the repository at
  any time by hashing the signed file.

## 3. What automation may do vs. what only a human may do

| Step | Automation | Human |
|------|------------|-------|
| Version management, changelog, pending state | ✔ | approves MAJOR |
| Build + test gate + artifact assembly | ✔ | reviews results |
| Signing with the production private key | **never** | ✔ (Sign-PreparedRelease.ps1, interactive) |
| SFTP upload to staging | ✔ (after human signing) | — |
| Server-side validation / live swap | **never** | ✔ |
| Merging development → main, tags, GitHub Releases | **never** | explicit approval each time |
| Production key generation/rotation | never | ✔ (SIGNING-KEY-MANAGEMENT.md) |

## 4. The 1.1.0 → 1.2.0 bridge

**Version 1.1.0 predates the update system.** Machines running 1.1.0 contain no updater
and therefore cannot receive 1.2.0 automatically. The first 1.2.0 deployment must be
performed manually (download and run the new exe). From a machine running 1.2.0 onward,
future updates arrive through the signature-verified update system (UPDATE-SYSTEM.md).
This is a one-time bridge, not a defect.

## 5. Rollback and recovery

- Client-side: every installed update keeps a `.abrollback` backup beside the exe; the
  startup health audit restores it if the new version fails to start (RollbackCount ≥ 2
  stops the loop). See UPDATE-SYSTEM.md.
- Server-side: a bad published manifest is replaced by the previous known-good signed
  pair (RELEASE-PROCEDURE.md §6). Clients that have not installed the bad version simply
  see the older manifest.
- Staging failures leave temporary uploads in place for inspection; finals are only
  created after all three size checks pass.

## 6. Prohibited actions (permanent)

The release-automation implementation must not, and no future automation may:
access production private signing keys, request or store production passwords, generate
replacement production keys, modify the production public trust key, bypass trust-key
validation, weaken signature verification, disable TLS or SSH host verification, modify
production server configuration, upload to the web server without explicit human
authorization, invoke production validation or rehearsal triggers, publish a release,
create GitHub releases or production tags, merge into main, force-push, or alter
repository visibility. See also CLAUDE.md (Git & GitHub workflow) and §23 of the
release-management task.