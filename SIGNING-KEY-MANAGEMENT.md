# SIGNING-KEY-MANAGEMENT.md — update signing keys

How the update signing keys are created, stored, embedded, rotated and destroyed.
Read together with RELEASE-PROCEDURE.md (release workflow), UPDATE-SYSTEM.md §3
(security model), RELEASE-AUTOMATION.md (toolchain) and DEPLOYMENT.md (production
topology). Production signing of a prepared candidate is performed ONLY by a human,
interactively, via `tools\Sign-PreparedRelease.ps1` (masked password prompt; typed `SIGN`
confirmation; non-interactive sessions are refused). Automation must never run that tool,
never request or store production passwords, and never generate or replace production
keys.

## 1. Key facts

- Algorithm: RSA-3072, signatures RSA-PSS with SHA-256, Base64 detached signature.
- Two artifacts per key pair:
  - **Private key** (`*.prk`) — an `ABUPRK2` AUTHENTICATED (encrypt-then-MAC) container:
    magic `ABUPRK2` (7 bytes) | PBKDF2 salt (16) | iteration count (4, LE) |
    AES-CBC IV (16) | AES-256-CBC/PKCS7 ciphertext of the RSA parameters (UTF-8 JSON,
    Base64) | HMAC-SHA256 envelope MAC (32). Two INDEPENDENT keys are derived from the
    password with PBKDF2-HMAC-SHA256 (default 200,000 iterations): the first 32 bytes
    encrypt, the last 32 authenticate. The MAC is verified in constant time BEFORE
    decryption, so a tampered file or wrong password is rejected without ever decrypting
    attacker-controlled bytes. The legacy unauthenticated `ABUPRK1` container (no MAC)
    is still READ — with a warning recommending re-save as ABUPRK2 — but never written.
  - **Trust key** (`*.trust.xml`) — the PUBLIC half, embedded into the application as
    the resource `ABDiskAnalyzer.Resources.UpdateTrust.update-trust-key.xml`.
- The private key is NEVER stored in the repository, in logs, in application resources,
  in release packages or in command history. Passwords are entered interactively
  (`Read-Host -AsSecureString`); never passed as arguments, never saved to a file.
- **Production-publish gate.** `tools\Assert-UpdateTrustKey.ps1` runs automatically
  (MSBuild target `AssertProductionUpdateTrust`, `BeforeTargets="Publish"` in
  `ABDiskAnalyzer.csproj`) for every NON-test publish and FAILS the build when the trust
  key that would be embedded is missing, empty, malformed XML, marked with a non-production
  `keyOrigin`, or not a well-formed RSA SPKI of at least 3072 bits. A production build can
  therefore never ship a test key or no key. The gate is bypassed ONLY by
  `-p:AllowTestUpdateTrust=true`, which the isolated end-to-end update test uses for its
  disposable-key test builds (and those builds are never released).

## 2. Generating keys

Development / test keys (already permitted for the automated test suite — the suite
generates its own disposable in-memory keys and never touches these files):

```powershell
powershell -ExecutionPolicy Bypass -File tools\New-UpdateSigningKey.ps1 `
  -PrivateKeyPath <path-outside-repo>\abservers-update-test.prk `
  -TrustKeyPath <path-outside-repo>\abservers-update-test.trust.xml `
  -KeyOrigin test
```

**PRODUCTION keys require explicit user approval before generation.** When approved:

```powershell
powershell -ExecutionPolicy Bypass -File tools\New-UpdateSigningKey.ps1 `
  -PrivateKeyPath <secure-location-outside-repo>\abservers-update-prod.prk `
  -TrustKeyPath <path>\abservers-update-prod.trust.xml `
  -KeyOrigin prod
```

Rules:
- Store the production `.prk` OFFLINE (encrypted volume / password manager / hardware
  token), never on the web server, never inside the repository working tree.
- A production release build must NEVER embed or accept the test key. The trust key
  resource records `keyOrigin` (`test` | `prod`); the production-publish gate
  (`tools\Assert-UpdateTrustKey.ps1`, see §1) enforces this at publish time: any publish
  without `-p:AllowTestUpdateTrust=true` fails while the embedded trust key is the empty
  placeholder or a test-origin key.
- `tools\test-keys\` exists for disposable development material and is git-ignored; it
  must never contain production keys.

### Isolated end-to-end update testing (disposable keys only)

`tools\Test-EndToEndUpdate.ps1` performs a full self-update round trip between two
separately published disposable application builds WITHOUT touching any production
credential or the live update server:

- it generates a fresh in-memory RSA-3072 key pair per run (random password, ABUPRK2
  round-trip self-check), writes a `keyOrigin="test"` trust key and signs feed manifests
  with the disposable private key;
- it publishes OLD (99.0.0) and NEW (99.0.1) disposable builds with
  `-p:AllowTestUpdateTrust=true -p:UpdateTrustKeyFile=<disposable trust key>`, snapshots
  any existing publish folder first and restores it afterwards;
- the disposable builds enable the in-app E2E channel (`--ab-update-e2e <feedDir>`),
  which replaces ONLY the HTTP transport with a local feed handler; every cryptographic
  and verification step (signature over raw bytes, manifest validation, staging, SHA-256,
  helper handshake, replacement, health confirmation, rollback) is the real production
  code path. The channel is gated on a NON-EMPTY test-origin trust key, so production
  builds (empty placeholder or production key) reject the argument;
- no production key, no live endpoint and no existing release is involved at any point.

Platform note (verified empirically on this machine): on Windows PowerShell 5.1 /
.NET Framework, `[System.Security.Cryptography.RSA]::Create()` (no arguments) returns the
CAPI-based `RSACryptoServiceProvider`, whose `SignData`/`VerifyData` REJECT
`RSASignaturePadding.Pss` ("Specified padding mode is not valid for this algorithm"). All
PSS operations in `tools\` therefore use an explicit `RSACng`. Also, `RSAParameters`
byte arrays exported/imported by the framework on this platform are BIG-ENDIAN (proven by
the P·Q == N identity); the hand-built SPKI DER in `tools\UpdateSigningCommon.ps1` follows
the standard DER big-endian convention and imports correctly into the .NET 8 application.

## 3. Embedding the trust key (build step)

The application reads the embedded resource
`src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml`. The file currently
checked in is the PERMANENT PRODUCTION PUBLIC trust key (`keyOrigin="prod"`, RSA-3072,
generated 2026-12-17 02:31 UTC by the user; committed as-is — never regenerated or
modified by project tooling). Before that key existed the resource was an intentional
EMPTY placeholder, so every build failed closed ("trust key unavailable"; no update
accepted) — the fail-closed design is unchanged.

To embed a production trust key (only after explicit approval):

1. Copy the `.trust.xml` public-key content into
   `src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml`, keeping the
   `<UpdateTrustKey keyOrigin="prod">` element.
2. Rebuild; run the update test suite (T37 asserts foreign/test signatures are never
   accepted) and the signing tools round-trip (`New-UpdateManifest` → `Sign-UpdateManifest`
   → `Test-UpdateManifest`, exit 0).
3. Commit the trust-key change together with the version bump for that release.

The trust key is PUBLIC — committing it is expected and safe. The private key never
enters Git at any point.

## 4. Rotation procedure (explicit, authenticated, out-of-band)

Rotation is NEVER automatic and never fetched from the update endpoint. Procedure:

1. Generate the new key pair (new `.prk` + `.trust.xml`) with `-KeyOrigin prod`.
2. Ship the new trust key to clients inside a release SIGNED with the OLD private key
   (the trust the user already has). The application does not auto-trust a replacement
   key in this release; rotation therefore requires an explicit client-side trust update
   (installer/manual step) — document this in the release notes.
3. Only after the rotated trust key is distributed AND a grace period has passed, start
   signing manifests with the new private key.
4. Keep the old private key available (revoked, not deleted) for the duration of the
   grace period so old manifests can still be re-verified; destroy it per §5 only when
   no client can still need it.

## 5. Compromise and destruction

- If a private key is suspected compromised: generate a replacement immediately, treat
  §4 as an emergency rotation, and publish a release note. Do NOT silently re-key.
- Destroying a key means securely deleting the `.prk` file (shred/overwrite) from all
  copies; keep an archived copy ONLY if required for verifying historical manifests,
  and record the decision here.
- No key material may ever be committed, logged, echoed to a terminal transcript that is
  stored, or included in a release package.

## 6. Current status (v1.2.0)

| Item | Status |
|------|--------|
| Signing tools (key gen, manifest, sign, verify) | Implemented in `tools\` (explicit RSACng for PSS on Windows PowerShell 5.1) |
| Password confirmation (signing tools) | Fixed 2026-12-16: `Read-SecurePasswordOnce` compared two `ConvertFrom-SecureString` envelopes — DPAPI gives identical plaintexts DIFFERENT envelopes, so matching passwords were rejected. Confirmation now compares secret CONTENTS directly (`Test-SecureStringEqual`, constant-time, unmanaged buffers, zero-freed); empty passwords are rejected. Verified with disposable in-memory credentials (15/15 checks, TEST-RESULTS.md) |
| Private-key container format | ABUPRK2 (AES-256-CBC + HMAC-SHA256 encrypt-then-MAC, constant-time MAC check); legacy ABUPRK1 readable with warning only |
| Production-publish gate | `tools\Assert-UpdateTrustKey.ps1` wired into the csproj (`BeforeTargets="Publish"`); validated: empty/missing/test-origin/malformed keys all block a production publish |
| Disposable TEST keys for development | Permitted; unit suite uses in-memory keys; E2E test uses fresh per-run in-memory keys (§2) |
| Isolated end-to-end update testing | `tools\Test-EndToEndUpdate.ps1` — disposable keys + disposable builds only; no production credential, no live server |
| PRODUCTION key pair | Generated by the user 2026-12-17 (public trust key committed; private key held by the user OUTSIDE the repository and the web server per §2 rules) |
| Embedded trust key | Production PUBLIC key embedded (`keyOrigin="prod"`, RSA-3072; T45 verifies the embedded material and that the E2E gate stays shut for it) |
| Key rotation | Documented above; requires explicit user action per release |

Remaining production requirements before a public 1.2.0+ update can be offered:
publish the signed manifest pair to abservers.com (RELEASE-PROCEDURE.md §4), and verify
end-to-end with a real client. (The production key pair was generated and the public
trust key embedded 2026-12-17; the private key must remain secured per §2.)