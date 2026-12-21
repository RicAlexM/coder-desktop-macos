<!-- release: v0.8.6-rev.5 -->

## New features

- Start stopped workspaces directly from the menu bar and see the current
  workspace startup status while Coder provisions the workspace.

## Fixes

- Show VPN configuration progress and keep the application in the foreground
  while macOS requests authorization. Provide a macOS authorization reference
  during first-time setup in a background login session, with automatic retry
  on console activation if authorization is unavailable.
- Clarify the option that allows removing excluded local copies whose content
  differs from the workspace copy.
- Apply reviewed exclusions to paths with existing Mutagen transition errors,
  including OpenCode runtime files. If Mutagen omits some problem paths from
  its report, disclose this during migration confirmation.
