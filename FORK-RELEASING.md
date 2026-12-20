# Fork releases

Releases on [RicAlexM/coder-desktop-macos](https://github.com/RicAlexM/coder-desktop-macos/releases) follow the upstream stable version with a fork-specific revision. For example, the first release based on upstream `v0.8.6` is `v0.8.6-rev.1`. Subsequent manually requested revisions increment the suffix. A new stable upstream release starts at revision 1.

The Fork release workflow runs every six hours, after the scheduled upstream sync. It waits until the upstream release commit is an ancestor of fork main. Upstream merges involving workflow changes still require review through the existing sync process. The automatic schedule is activated with the repository variable `FORK_RELEASE_ENABLED=true`. To publish another revision on demand, run **Fork release** on main with **Publish the next revision** selected.

Each release builds the universal macOS app, runs native CI and CodeQL, signs the app and its components with Developer ID Application, signs the installer with Developer ID Installer, obtains and staples Apple's notarization tickets, and validates both signatures. Only then does it publish the installer, checksums and the signed Sparkle appcast. A failed signing run can be retried with the original build by entering its run ID in the **source_run** field. The recovery planner verifies that the unsigned archive and all native and CodeQL checks succeeded and that application build inputs are unchanged. Published releases and tags are preserved. If an interrupted draft was built from an earlier main commit, review the draft before another release.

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

The release installer targets `/Applications/Coder Desktop Fork.app` and the fork's helper. It preserves the existing fork's file-sync storage. Quit the fork and disconnect its VPN before using the standalone installer.
