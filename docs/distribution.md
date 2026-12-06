# Signed macOS distribution

Notchly distribution uses **Developer ID Application: Ticketero LLC (9Y4W6PM474)**, the same Apple team as Kestro. Ordinary Debug and CI verification builds remain ad-hoc and are not distribution artifacts.

## Local preparation

The Developer ID certificate and its private key must already be available in the macOS keychain. The default configuration is the existing private `~/.kestro/release.env`, outside the repository. To select a different private config file, set `NOTCHLY_SIGNING_ENV`.

The release scripts read only these fields, without evaluating shell code:

- `APPLE_SIGNING_IDENTITY`: exactly the Ticketero LLC Developer ID Application identity.
- `APPLE_API_KEY`: App Store Connect API key ID.
- `APPLE_API_ISSUER`: App Store Connect API issuer ID.
- `APPLE_API_KEY_PATH`: path to the corresponding private .p8 file, outside the repository.

Do not copy private keys or credentials into the repository. The existing Sparkle public key and its private counterpart are independent from the Apple certificate and must not be rotated to create a candidate.

For a version that has a changelog section and comparison link:

```bash
bash scripts/release.sh 1.2.3
```

The script runs the same verification as CI, builds a Release app with the Developer ID, and packages it through `scripts/package-dmg.sh`. The packager rejects a bundle with the wrong identity, missing hardened runtime or missing secure timestamp. It re-signs nested code (including Sparkle helper binaries and XPC bundles) before the enclosing frameworks and app, then verifies their signatures.

Apple receives the app archive and final DMG through private notarization submissions. Both must be Accepted; both tickets are stapled and validated. The DMG checksum, signature, Gatekeeper assessment and the app mounted read-only from the image are checked. Mounting uses a temporary directory on the system filesystem so external-volume build directories work. The final DMG replaces an older DMG only after every check succeeds. Local preparation never publishes a release or pushes repository changes.

## GitHub Actions release

The verification workflow runs with read-only repository permissions. A tag-triggered release depends on that workflow, then imports the Developer ID identity into a temporary keychain, builds the signed app, runs the same signed packager, signs the final DMG with the existing Sparkle key and generates the appcast for review.

The release job requires these GitHub Actions secrets:

| Secret | Value |
|---|---|
| `APPLE_DEVELOPER_ID_P12` | Base64-encoded Developer ID Application certificate and private-key PKCS#12 |
| `APPLE_DEVELOPER_ID_PASSWORD` | Password for the PKCS#12 |
| `APPLE_API_KEY_P8` | Base64-encoded Apple notarization API private key file |
| `APPLE_API_KEY` | Apple API key ID |
| `APPLE_API_ISSUER` | Apple API issuer ID |
| `SPARKLE_PRIVATE_KEY` | Existing Sparkle EdDSA signing key |

The import and signing steps fail when a required credential is missing or the certificate does not match Ticketero LLC. Secrets must be configured by the authorized repository owner. The temporary keychain and .p8 are removed even on failure. Never write these secrets into workflow source, logs or documentation.

## Sparkle signing for an already published release

When the DMG was built, signed and notarized locally, run the manual GitHub Actions workflow **Sign Published Update** on main. Supply the version without `v` and the SHA256 of the exact published `Notchly.dmg`. The workflow requires only the existing `SPARKLE_PRIVATE_KEY` secret, not Apple distribution credentials.

It refuses drafts, prereleases, any version other than the latest stable release, and mismatching asset metadata or bytes. It checks the Developer ID, notarization tickets, mounted app version and embedded Sparkle public key before using the secret in a temporary file. EdDSA is then verified independently with the embedded public key. Only the generated appcast is uploaded as an artifact; the release asset and repository remain unchanged. Review the appcast artifact and commit the exact signed enclosure before announcing the update to installed apps.

## Verification

```bash
codesign --verify --deep --strict /path/to/Notchly.app
codesign --display --verbose=4 /path/to/Notchly.app
xcrun stapler validate /path/to/Notchly.app
spctl --assess --type execute --verbose=2 /path/to/Notchly.app
codesign --verify --strict /path/to/Notchly.dmg
xcrun stapler validate /path/to/Notchly.dmg
spctl --assess --type open --context context:primary-signature --verbose=2 /path/to/Notchly.dmg
hdiutil verify /path/to/Notchly.dmg
```

A successful local candidate is not a published release and does not prove that GitHub's secrets are configured. Confirm the remote workflow against the exact corrected commit when it is available there.
