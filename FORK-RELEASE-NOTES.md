<!-- release: v0.8.6-rev.5 -->

## New features

- Automatically connect each signed-in macOS user to their Coder account,
  including background remote logins. File Sync, workspace browsing and SSH/IDE
  access use the account's workspace permissions and independent sync state.
- Offer macOS VPN independently in Network settings for applications that
  require transparent workspace networking. Starting or stopping it does not
  interrupt File Sync or the signed-in workspace connection. The upgrade
  retires previous Coder VPN profiles once and preserves new profiles on later updates.
- Start stopped workspaces directly from the menu bar and see the current
  workspace startup status while Coder provisions the workspace.
- Suggest relevant exclusion presets when applying rules is blocked by known
  Mutagen problem paths, with a direct path to the folder's exclusion preview.

## Fixes

- When creating a sync with Git metadata, show the SSH fingerprint for an
  unknown workspace host. After approval, retry the comparison with strict
  host key checking. A changed key blocks setup.
- Request a normal Coder Desktop quit in logged-in macOS sessions before
  replacing the app during an upgrade, including background remote sessions.
- Clarify the option that allows removing excluded local copies whose content
  differs from the workspace copy.
- Apply reviewed exclusions to paths with existing Mutagen transition errors,
  including OpenCode runtime files. If Mutagen omits some problem paths from
  its report, disclose this during migration confirmation.
