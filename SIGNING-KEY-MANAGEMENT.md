# SIGNING-KEY-MANAGEMENT.md — update signing keys

How the update signing keys are created, stored, embedded, rotated and destroyed.
Read together with RELEASE-PROCEDURE.md (release workflow) and UPDATE-SYSTEM.md §3
(security model).

## 1. Key facts

- Algorithm: RSA-3072, signatures RSA-PSS with SHA-256, Base64 detached signature.
- Two artifacts per key pair:
  - **Private key** (`*.prk`) — an `ABUPRK1` encrypted container: magic `ABUPRK1`
    (7 bytes) | PBKDF2 salt (16) | iteration count (4, LE) | AES-CBC IV (16) |
    AES-256-CBC/PKCS7 ciphertext of the RSA parameters (UTF-8 JSON, Base64).
    Password-derived key: PBKDF2-HMAC-SHA256, default 200,000 iterations.
  - **Trust key** (`*.trust.xml`) — the PUBLIC half, embedded into the application as
    the resource `ABDiskAnalyzer.Resources.UpdateTrust.update-trust-key.xml`.
- The private key is NEVER stored in the repository, in logs, in application resources,
  in release packages or in command history. Passwords are entered interactively
  (`Read-Host -AsSecureString`); never passed as arguments, never saved to a file.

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
  resource records `keyOrigin` (`test` | `prod`); the shipped application only trusts a
  `prod`-origin key, and the empty placeholder fails closed.
- `tools\test-keys\` exists for disposable development material and is git-ignored; it
  must never contain production keys.

## 3. Embedding the trust key (build step)

The application reads the embedded resource
`src\ABDiskAnalyzer\Resources\UpdateTrust\update-trust-key.xml`. The file currently
checked in is the intentional EMPTY placeholder (fail closed: every check reports
"trust key unavailable" and no update is ever accepted).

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
| Signing tools (key gen, manifest, sign, verify) | Implemented in `tools\` |
| Disposable TEST keys for development | Permitted; suite uses in-memory keys |
| PRODUCTION key pair | **NOT generated — requires explicit user approval** |
| Embedded trust key | Intentional EMPTY placeholder (fail closed) |
| Key rotation | Documented above; requires explicit user action per release |

Remaining production requirements before a public 1.2.0+ update can be offered:
generate + secure the production key pair, embed the production trust key, publish the
signed manifest pair to abservers.com (RELEASE-PROCEDURE.md §4), and verify end-to-end
with a real client.