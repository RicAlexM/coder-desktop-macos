# Fork releases

Releases on [RicAlexM/coder-desktop-macos](https://github.com/RicAlexM/coder-desktop-macos/releases) follow the upstream stable version with a fork-specific revision. For example, the first release based on upstream `v0.8.6` is `v0.8.6-rev.1`. Subsequent manually requested revisions increment the suffix. A new stable upstream release starts at revision 1.

The signed rev.5 preview used build `0.8.6.30005`. The official `v0.8.6-rev.5` uses `0.8.6.30006` so Sparkle offers the update. Later revisions of 0.8.6 retain this offset. New upstream versions start at build suffix 30001.

The Fork release workflow runs every six hours, after the scheduled upstream sync. It waits until the upstream release commit is an ancestor of fork main. Upstream merges involving workflow changes still require review through the existing sync process. The automatic schedule is activated with the repository variable `FORK_RELEASE_ENABLED=true`. To publish another revision on demand, run **Fork release** on main with **Publish the next revision** selected.

A release is eligible for signing only when native CI, Swift, Go and GitHub Actions CodeQL, SonarQube, Trivy, Gitleaks, OSV, Semgrep and credential validation have all passed for the exact source commit. The release workflow waits for existing checks and starts any missing workflows on main. It builds a universal macOS app in parallel, signs it and its components with Developer ID Application, signs the installer with Developer ID Installer, obtains and staples Apple's notarization tickets, and validates both signatures. It publishes the installer, checksums and signed Sparkle appcast after successful verification.

Immediately before making the draft public, the publication job checks the exact release and archive commits again. Every required job must be present and successful. The latest check runs and commit statuses must also pass, including any new scans. A missing result, pending rerun, failure, skipped job or API error blocks publication. The release workflow excludes its own check suites to avoid waiting for its running publication job. After correcting a failure, use the workflow to retry. Keep manual publication subject to the same gate.

A signing or installer packaging failure can be retried with a retained unsigned archive using the **source_run** input, provided the application build inputs are unchanged. Both the original archive's source commit and the current packaging commit must pass release validation. The app retains its original build commit, and the release tag identifies the validated packaging commit. An explicitly authorized replacement of an already published revision 1 can be prepared using **replacement_tag**. That workflow retains the signed installer as an artifact for review before the existing release or tag is withdrawn. Normal releases remain automatic. Universal archives default to GitHub-hosted macOS ARM runners. Set `FORK_RELEASE_USE_INTEL=true` to use GitHub-hosted Intel for archive recovery if ARM capacity is unavailable.

For each release, replace [FORK-RELEASE-NOTES.md](FORK-RELEASE-NOTES.md) with the changes since the preceding fork release and set its first line to `<!-- release: vX.Y.Z-rev.N -->` using the exact release tag. The publication job uses those notes only when the tag matches. For automatic releases without matching notes, it summarizes the commits since the previous published fork tag (or the upstream parent for the first release).

## Signing setup

Use Apple Developer Team `P5Z5G4224Y` and the existing fork identifiers:

- App: `dev.ricalexm.coderdesktop`
- Network system extension: `dev.ricalexm.coderdesktop.VPN`
- App group: `P5Z5G4224Y.dev.ricalexm.coderdesktop`
- Helper: `dev.ricalexm.coderdesktop.Helper`

Create two Developer ID provisioning profiles associated with the Developer ID Application certificate. Enable the packet-tunnel network extension and the appropriate app capabilities for both identifiers.

Set the following in GitHub Actions secrets, preferably in the `fork-release` environment restricted to main.

| Secret | Value |
|---|---|
| `APPLE_APPLICATION_P12` | Base64 Developer ID Application identity (.p12) |
| `APPLE_APPLICATION_P12_PASSWORD` | Application .p12 export password |
| `APPLE_INSTALLER_P12` | Base64 Developer ID Installer identity (.p12) |
| `APPLE_INSTALLER_P12_PASSWORD` | Installer .p12 export password |
| `APPLE_APP_PROFILE` | Base64 Developer ID app provisioning profile |
| `APPLE_VPN_PROFILE` | Base64 Developer ID VPN provisioning profile |
| `APPLE_NOTARY_KEY` | Raw App Store Connect API key (.p8) |
| `APPLE_NOTARY_KEY_ID` | App Store Connect API key ID |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect issuer ID |
| `SPARKLE_PRIVATE_KEY` | Fork-specific Sparkle EdDSA private key export |

Set the repository variable `SPARKLE_PUBLIC_KEY` to the corresponding Sparkle public key. Back up the signing identities and the Sparkle private key securely. The published app checks the fork-owned signed update feed and presents available installer updates. Package installation requires administrator authorization.

The release installer targets `/Applications/Coder Desktop.app` and installs the fork's signed helper. Quit both Coder Desktop installations before using the standalone installer. The installer verifies and retains a copy of any previous application in `/Library/Application Support/Coder Desktop Install Backups`. Once the new helper is active, it archives the legacy fork application and the inactive upstream helper.

On first launch, Coder Desktop uses the upstream Mutagen storage location and imports saved sessions from the old fork's storage under `~/Library/Application Support/Coder Desktop Fork/Mutagen`. The original fork state is retained in a sibling backup directory named `Mutagen-migrated-<UUID>`. Imported sessions that overlap another session or have a missing local folder are paused for review. Existing fork preferences take precedence, with selected original settings copied where necessary. The fork uses its own Apple signing identity, so macOS may request VPN approval and signing in again.
