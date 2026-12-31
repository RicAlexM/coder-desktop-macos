<!-- release: v0.8.6-rev.9 -->

## Fixes

- On Macs with multiple users signed in, Coder Desktop now checks the active
  desktop of the user requesting VPN approval. A different user can own the
  primary console while you use a separate graphical session.
- If your session is inactive, **Network** settings shows the pending VPN
  request. Coder Desktop retries when your session becomes active. Turn the
  switch off to cancel while keeping your account and File Sync connected.
- After you allow the VPN configuration, Coder Desktop continues connecting
  even when macOS reports the new profile as disconnected during setup.
- When macOS rejects a VPN start immediately while offline, Network settings
  checks the saved profile again so you can retry after reconnecting.

## Maintenance

- The per-account connection helper now uses the Coder SDK’s slim build,
  which leaves out the server trace exporter and its dependencies.
