# Coder Desktop for macOS

**RicAlexM fork of [Coder Desktop](https://github.com/coder/coder-desktop-macos)**

Coder Desktop connects your Mac to your Coder workspaces as though they were on
your local network, with no port-forwarding required. This fork extends the
native application with configurable file synchronization and local storage
management for code-sharing workspaces.

[Download the latest fork release](https://github.com/RicAlexM/coder-desktop-macos/releases/latest) ·
[Upstream documentation](https://coder.com/docs/user-guides/desktop) ·
[Fork release notes](FORK-RELEASE-NOTES.md)

## What this fork adds

### Headless Coder Connect

- **Settings → General → Connection mode** defaults to Automatic. A background
  macOS login, such as a separate Jump Desktop session, uses the installed
  Coder helper and the official signed Coder tunnel engine. You can also select
  Headless explicitly for a remote Mac, or macOS VPN for the standard provider.
- Headless connections require a macOS administrator account, use the same
  Coder sign-in and menu-bar controls, and support workspace DNS and File Sync.
  The connection is shared by local accounts on the Mac, and only one Coder
  connection can run at a time. Closing the owning app disconnects it.
- Headless mode avoids the first-time NetworkExtension VPN profile authorization
  that macOS presents in the active console session. The signed installer still
  requires its usual administrator approval.

### Workspace controls

- Select **Start Workspace** below a stopped workspace in the menu bar.
  The menu shows its startup status while Coder provisions the workspace.

### Git metadata synchronization

- **Per-folder control.** Edit a synchronized folder in the Coder File Sync
  window and enable **Sync Git metadata** to synchronize `.git` directories for
  existing and future repositories inside that folder.
- **Conflict review.** When enabling Git metadata sync, compare both endpoints
  before migrating the session. For divergent repositories, choose which copy
  to synchronize and retain the other in a private backup outside the sync root,
  or let Mutagen report unresolved conflicts.
- Git metadata sync is opt-in. Concurrent Git operations on both endpoints can
  conflict, and synchronized hooks may execute code.

### Exclusion presets and storage previews

- Open **Exclusion Settings** in the File Sync window to configure global
  defaults and per-workspace overrides. Select individual presets or all
  available presets, disable individual patterns, and add custom rules.
- Presets cover common editor and development caches, runtime files, AI tool
  state and workspace-home hidden files. Covered presets are identified and
  redundant rules are removed automatically where their scope permits.
- The opt-in **Home Hidden State** preset excludes hidden entries at the remote
  workspace home root while preserving the existing Git metadata setting.
  Nested repository dotfiles remain eligible for synchronization.
- Use **Exclusions → Review** in the folder editor to preview matching local
  paths and their estimated disk footprint before applying a policy.
  Existing synchronization sessions retain their rules until you explicitly
  review and apply them. A running session briefly pauses while its verified
  replacement is prepared, then resumes automatically.

### Reclaim local space safely

- Select a configured folder in File Sync and choose **Reclaim Local Space**.
- The preview shows excluded disk usage and the verified reclaimable portion,
  with progress throughout local and workspace verification. Matching subtrees
  are offered even if other files in the same directory differ.
- Allow removal of differing local copies per home category in the global,
  per-workspace or folder exclusion policy. The master option enables all home
  categories. Confirm the preferences again when reclaiming. Corresponding
  workspace copies must exist; Git, Mutagen and local-only paths remain protected.
- Confirm selected paths to move them to Finder's Trash. A separate confirmation
  and fresh verification are required before permanently removing local copies.
- Exclusion migration leaves existing files on both endpoints intact and resumes
  previously running sessions automatically. Reclaim
  operates on local copies only and requires that no other sync tool manages the
  affected paths.

### Security and release improvements

- Trusted workspace app-link approvals are stored in the macOS Keychain.
- Preserve the official Coder CLI's signature validation while using the fork's
  own Apple signing identity for the desktop app and its network extension.
- The fork uses Apple Developer ID signing and notarization, a fork-owned signed
  Sparkle update feed, and GitHub-hosted CI with native tests and security scans.

## Installation and upgrades

The fork supports macOS 15 or later and ships a universal installer for Apple
Silicon and Intel Macs.

1. Open the [releases page](https://github.com/RicAlexM/coder-desktop-macos/releases)
   and download the latest signed `.pkg` installer. Read the release notes and
   use the published SHA-256 checksums to verify it.
2. Quit Coder Desktop (and any previous Coder Desktop Fork installation) and
   wait for File Sync to stop, then run the installer.
3. Open **Coder Desktop** in Applications. macOS may request approval for the
   fork's VPN system extension, and you may need to sign in again if the original credentials belong to the upstream signing team.

The replacement installer named `Coder-Desktop-<version>.pkg` installs at
`/Applications/Coder Desktop.app` and retains verified backups of earlier apps.
It preserves the upstream session store and imports existing fork sessions,
including their Git metadata and exclusion rules. Overlapping imported sessions
and missing local folders are paused for review. Existing fork preferences take
precedence, with selected upstream settings imported when needed. The fork's
Apple signing team has its own protected credentials. Older fork VPN profiles
are automatically renewed with the saved fork sign-in after the new network
extension is approved. The installer also cleans up disconnected VPN profiles
owned by the original upstream Coder app, so the replacement can use the
standard **Coder** name.

Older installers named `Coder-Desktop-Fork-<version>.pkg` installed a separate
application. The replacement installer includes migration for these installs.

## Upstream features

- Make your workspaces accessible from a `.coder` hostname.
- Configure bidirectional file sync sessions between local and remote directories.
- Convenient one-click access to Coder workspace app IDEs, tools and VNC/RDP
  clients.

<img width="445" height="781" alt="image" src="https://github.com/user-attachments/assets/4b9fdc7d-aaf8-4049-892c-4552cb5675bc" />

## Upstream synchronization and release versions

This fork tracks stable releases from [coder/coder-desktop-macos](https://github.com/coder/coder-desktop-macos).
Fork changes are maintained alongside upstream updates, with workflow-file changes
reviewed explicitly. Releases use the upstream parent version with a fork
revision, for example `v0.8.6-rev.1`. Each new upstream stable release starts at
revision 1, and subsequent fork releases increment the revision.

See [Fork release automation](FORK-RELEASING.md) for release checks, signing,
notarization and migration details.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for source and development instructions.
Fork-specific changes are maintained in this repository.

## License

The Coder Desktop for macOS source is licensed under the GNU Affero General
Public License v3.0 (AGPL-3.0).

Some vendored files in this repo are licensed separately. The license for these
files can be found in the same directory as the files.
