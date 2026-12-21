<!-- release: v0.8.6-rev.5 -->

## New features

- Support independent Coder Connect sessions for separate macOS users,
  including background remote logins. File Sync, workspace browsing and SSH/IDE
  access use the signed-in account's workspace permissions without a shared VPN.
- Keep macOS VPN available as an explicit mode for applications that require
  transparent workspace networking. The upgrade retires previous Coder VPN
  profiles once and preserves profiles created by this mode on later updates.
- Start stopped workspaces directly from the menu bar and see the current
  workspace startup status while Coder provisions the workspace.

## Fixes

- Request a normal Coder Desktop quit in logged-in macOS sessions before
  replacing the app during an upgrade, including background remote sessions.
- Clarify the option that allows removing excluded local copies whose content
  differs from the workspace copy.
- Apply reviewed exclusions to paths with existing Mutagen transition errors,
  including OpenCode runtime files. If Mutagen omits some problem paths from
  its report, disclose this during migration confirmation.
