# VERSIONING.md — semantic versioning policy (AB Disk Analyzer)

This document is the permanent, normative description of how AB Disk Analyzer versions
are chosen, compared, synchronized and enforced. It implements the semantic-versioning
requirements of the release-management task (2026-12-17) and is enforced mechanically by
`tools\Update-Version.ps1` — never by manual editing alone.

## 1. Version format

- Format: **MAJOR.MINOR.PATCH** (e.g. `1.2.0`). No prerelease suffixes are used in
  shipped versions.
- Every segment is compared **numerically, segment by segment** (left to right), never as
  a whole number and never as text. `1.10.0` is NEWER than `1.9.0`; `1.2.10` is newer
  than `1.2.9`. The same numeric per-segment comparison is used in three places and they
  must never diverge:
  - `tools\Update-Version.ps1` (release tooling),
  - `tools\ReleaseConfiguration.ps1` → `Compare-ReleaseVersion` (staging/status gates),
  - the application itself (`Services\Updates\UpdateVersion.cs`, T35).

## 2. What each segment means for this product

| Segment | Increment when | Example |
|---------|---------------|---------|
| MAJOR | a breaking change to user data, settings format, snapshot format, or the update/trust contract | 2.0.0 |
| MINOR | a new user-facing capability is added (spec amendment), or a substantial non-breaking feature lands | 1.2.0 (update system) |
| PATCH | bug fixes, performance work, documentation-only or internal hardening with no new capability | 1.2.1 |

The classification is RECORDED, not just applied: `tools\pending-release.json` stores the
pending version, the classification that produced it, and the cryptographically
authenticated production baseline version. The file is committed to Git so classification
decisions persist across sessions and context compaction.

## 3. The rules Update-Version.ps1 enforces

1. **No auto-downgrade.** A target version lower than the current pending version, or
   lower than the authenticated production baseline, is refused.
2. **No duplicate increments.** Re-running an increment with no intervening change is
   refused or is a no-op: the tool never bumps the same change twice.
3. **MAJOR is gated.** A MAJOR increment requires explicit `-ConfirmMajor` (a human
   decision); the tool refuses without it.
4. **Explicit targets are validated.** `-TargetVersion` must be a valid
   MAJOR.MINOR.PATCH; malformed input is refused before anything is written.
5. **`-ChangeType Auto`** chooses Patch for bug-fix/no-feature work and refuses to guess
   MAJOR. It never downgrades below the pending floor: if the computed target would be
   lower than the recorded pending version, the pending version is retained.
6. **`-VerifyOnly`** changes nothing — it only reports consistency.
7. The pending production baseline is obtained by **cryptographically authenticating** the
   live production manifest (`Get-AuthenticatedProductionManifest`); an unreachable or
   unauthenticated baseline never silently permits a downgrade — the tool fails closed on
   the comparison it can perform and reports the situation honestly.

## 4. Version synchronization (single source of truth)

`src\ABDiskAnalyzer\ABDiskAnalyzer.csproj` `<Version>` is the ONE authoritative version.
Everything else is derived or checked by `tools\Update-Version.ps1`:

| Location | Form | Managed by |
|----------|------|------------|
| `ABDiskAnalyzer.csproj` `<Version>` | `MAJOR.MINOR.PATCH` | Update-Version.ps1 (authoritative write) |
| `ABDiskAnalyzer.csproj` `<FileVersion>` / `<AssemblyVersion>` | `MAJOR.MINOR.PATCH.0` | Update-Version.ps1 |
| `src\ABDiskAnalyzer\app.manifest` `assemblyIdentity` version | `MAJOR.MINOR.PATCH.0` | Update-Version.ps1 |
| Update manifest `version` field | `MAJOR.MINOR.PATCH` | New-UpdateManifest.ps1 (from csproj) |
| `tools\pending-release.json` `pendingVersion` | `MAJOR.MINOR.PATCH` | Update-Version.ps1 |
| About dialog / CLI / exports / snapshots | runtime value | `Utilities\AppInfo.cs` reads InformationalVersion — never hardcoded |

Historical references (CHANGELOG entries for released versions, TEST-RESULTS history,
ROADMAP entries) are NEVER rewritten by a version bump — they are historical records.

## 5. Current state (2026-12-17)

- Production (installed in the field): **1.1.0** — cryptographically authenticated.
- Pending development version: **1.2.0** (classification: minor — the application update
  system is a new user-facing capability). The release-management implementation task
  deliberately did NOT increment the pending version beyond 1.2.0.
- **1.1.0 predates the update system.** A machine running 1.1.0 has no updater and cannot
  update itself to 1.2.0 automatically; the first 1.2.0 installation must be obtained
  manually (download). From 1.2.0 onward, updates arrive through the signature-verified
  update system (UPDATE-SYSTEM.md).

## 6. Natural-language version commands

See RELEASE-AUTOMATION.md §"Natural-language commands" for the full mapping. In short:

- "Update the version appropriately" → `Update-Version.ps1 -ChangeType Auto` (Patch/Minor
  semantics, never MAJOR without approval, never a downgrade).
- "Prepare release 1.2.0" → `Update-Version.ps1 -TargetVersion 1.2.0` then
  `Prepare-Release.ps1`.
- Any requested version that would be a downgrade or a MAJOR without approval is refused
  with an explanation — never silently applied.