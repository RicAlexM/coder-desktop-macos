## Revision 4 improvements

- Apply reviewed exclusion changes and automatically resume an already running
  sync after its verified replacement is ready.
- Show local and workspace verification progress, approximate remaining time,
  excluded disk usage and the amount verified for reclamation.
- Reclaim matching subtrees even when other files in an excluded directory
  cannot be verified. Configure workspace-authoritative home-state categories
  in global, workspace or folder exclusion settings, with an all-home-categories
  switch. Confirm the choice at reclaim time to remove stale local copies
  when corresponding workspace files exist. Local-only files and
  protected Git and Mutagen state remain intact.
- Clarify that Home Hidden State includes /.mutagen and extend AI Tool State
  to cover OpenCode data under /.local/share/opencode, including AI history.

## Revision 3 fix

- Make in-app updates wait for Coder Desktop to finish shutting down and
  gracefully stop any remaining app-owned Mutagen daemon before installing.
  Existing session configurations and synchronization archives are preserved.

## Revision 2 fixes

- Automatically remove disconnected VPN services from the replaced upstream
  Coder installation and normalize the replacement profile to **Coder** when
  that name is available.
- Distinguish workspace home-root presets from recursive presets covering a
  synced folder and its subfolders. Only show selected or covered patterns as
  enabled. Optimize narrower rules covered by
  selected tree-wide presets.
- Allow an exclusion migration when every reported scan problem is under a
  reviewed new exclusion (for example, absolute links in `.codex/tmp`). Keep
  the replacement paused for review and continue blocking unresolved conflicts,
  transition failures and scan problems outside the rules.

## Fork features

- **Git metadata synchronization per folder.** Opt in from the normal File Sync
  folder editor to synchronize Git history, refs, objects and other `.git` metadata
  for repositories inside that folder, including repositories created later.
- **Git metadata conflict review.** Compare divergent repositories before
  enabling synchronization. Keep the chosen metadata and retain the other
  copy in a private backup, or continue with Mutagen conflict reporting.
- **Configurable exclusions.** Global defaults, per-workspace policies, selectable
  presets and custom patterns for editor caches, development dependencies,
  runtime state and AI tooling. Covered presets are visible and redundant
  effective rules are optimized.
- **Workspace-home hidden-state preset.** Opt in to exclude dot-prefixed home
  entries while leaving nested repository configuration eligible and respecting
  the folder's Git metadata setting.
- **Exclusion preview and migration.** Inspect matching local paths and estimated
  storage before applying rules. Existing sessions retain their behavior until
  explicitly migrated. Running sessions resume after the reviewed replacement.
- **Reclaim Local Space.** Preview excluded local paths with verified workspace
  copies, then confirm moving selected paths to Trash. A second
  confirmation and verification are required for permanent local removal.

## Fixes and safety improvements

- Preserve existing synchronization configuration, including Git metadata and
  exclusion rules, while migrating sessions. Reject overlapping roots and
  unsafe or ambiguous migrations.
- Retain local and remote files when exclusion policies change. Local cleanup
  requires verified remote copies and leaves the remote workspace intact.
- Make folder editing and exclusion policy review part of the native File Sync
  window, with stable helper text and a compact layout.
- Automatically renew older fork VPN profiles after the current signed network
  extension is registered, reusing saved fork credentials and ignoring unrelated
  VPN status notifications. Normal macOS approval may still be required.
- During replacement installation, remove obsolete disconnected VPN profiles
  belonging to the upstream Coder app and restore the standard **Coder** VPN
  name when it is available.
- Store trusted workspace application-link approvals in the macOS Keychain and
  maintain official Coder CLI signature validation under the fork's own desktop
  signing identity.
- Build and verify the native application, run Swift and Actions CodeQL,
  SonarQube, Trivy, Gitleaks, OSV and Semgrep security checks, and require successful
  checks against the release source commit before signing and publication.
- Provide an Apple Developer ID signed and notarized universal installer and
  fork-owned signed Sparkle updates. The About panel and update dialogs display
  the public fork revision, with internal build numbers when needed to
  distinguish updates carrying the same release label.

## Installation and migration

Requires macOS 15 or later. Download the universal `.pkg` installer and verify
it using the included `SHA256SUMS.txt`. Quit current Coder Desktop installations
and wait for File Sync to stop before installing.

The replacement installer installs as **Coder Desktop** at
`/Applications/Coder Desktop.app`. It retains app backups and preserves the
existing upstream Mutagen state while importing any saved sessions from older
fork installations. Imported sessions with overlapping roots or missing local
folders pause for review. Existing fork preferences are retained and selected
upstream preferences are imported where needed. Because the fork has its own
Apple signing identity, macOS may prompt for VPN approval or require signing
in again.

Git metadata synchronization is optional. Concurrent Git operations can
conflict, and synced hooks may execute code. Review exclusion previews before
migrating sessions or reclaiming disk space.

See the [README](https://github.com/RicAlexM/coder-desktop-macos#readme) for
usage details and the [upstream documentation](https://coder.com/docs/user-guides/desktop)
for the original Coder Desktop features.
