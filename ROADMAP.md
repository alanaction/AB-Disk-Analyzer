# ROADMAP.md — AB Disk Analyzer

Status legend: **candidate** = idea only, not committed, not scheduled.

## 1.0.0 (released 2026-12-15)
See CHANGELOG.md. Read-only analysis, portable single-file exe, 26/26 tests.

## 1.1.0 (released 2026-12-16)
See CHANGELOG.md + PROJECT_SPECIFICATION.md addendum. User-authorized file deletion
(Recycle Bin / permanent, Read-Only Mode default ON) plus folder deletion in the
Directory Explorer tab (user authorization 2026-12-16), 37/37 harness tests
(T25–T34 new).

## 1.2.0 (in development on `development`, 2026-12-16)
See CHANGELOG.md + PROJECT_SPECIFICATION.md Addendum 3 + UPDATE-SYSTEM.md.
User-authorized application update system: signed manifest checks (RSA-3072/PSS-SHA256,
fail closed), portable elevation-free self-update with backup/rollback, anonymous startup
auto-checks, signing tooling. Tests T35–T44 added (suite 46 passed / 1 failed — T08
pre-existing elevated-session environment issue). Production signing keys NOT generated
(requires explicit user approval); the embedded trust key is the intentional empty
placeholder, so current builds accept no updates.

## Post-1.1 candidates (uncommitted)

- **Localization** — additional UI languages (currently English only;
  `SatelliteResourceLanguages=en`).
- **ARM64 build** — win-arm64 publish profile, pending hardware for verification.
- **Windows Server compatibility testing** — explicitly *not* claimed until tested
  (spec requirement). Would require a Server test machine.
- **Live FSLogix validation** — validate FsLogixAnalyzer against a real FSLogix
  container environment (currently unit-level coverage only).
- **Performance benchmarks** — no benchmark numbers are claimed anywhere; any future
  benchmarks must be measured and recorded in TEST-RESULTS.md first.
- **License decision** — an open-source license must not be assigned without explicit
  approval (spec constraint). Until then: freeware, all rights reserved.
- **Code signing** — only if a legitimate certificate is provided (spec constraint).

## Explicitly out of scope for v1.x by product definition

- Cleanup, compression, moving files (file and folder deletion arrived in 1.1.0,
  user-authorized; see above).
- Registry cleanup, permission or ownership changes.
- Telemetry, AppData persistence by default, admin requirement. (Auto-update arrived in
  1.2.0 by explicit user authorization — bounded by UPDATE-SYSTEM.md: anonymous checks,
  signature-verified, portable, no elevation. No telemetry of any kind remains out of
  scope.)