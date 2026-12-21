<!-- release: v0.8.6-rev.5 -->

## New features

- Add a Headless Coder Connect mode using the existing privileged helper and
  signed Coder tunnel engine. Automatic mode selects it for background macOS
  login sessions, with an explicit connection-mode setting for remote Macs.
- Start stopped workspaces directly from the menu bar and see the current
  workspace startup status while Coder provisions the workspace.

## Fixes

- Request a normal Coder Desktop quit in logged-in macOS sessions before
  replacing the app during an upgrade, including background remote sessions.
- Show VPN configuration progress and keep the application in the foreground
  while macOS requests authorization for the standard system VPN.
- Clarify the option that allows removing excluded local copies whose content
  differs from the workspace copy.
- Apply reviewed exclusions to paths with existing Mutagen transition errors,
  including OpenCode runtime files. If Mutagen omits some problem paths from
  its report, disclose this during migration confirmation.
