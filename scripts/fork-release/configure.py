#!/usr/bin/env python3
"""Apply fork identity to a disposable, unsigned release checkout."""

import base64
import os
import plistlib
import re
from pathlib import Path

TEAM = "P5Z5G4224Y"
IDENTIFIER = "dev.ricalexm.coderdesktop"
OLD_IDENTIFIER = "com.coder.Coder-Desktop"
OLD_TEAM = "4399GN35BJ"
APP = Path("Coder-Desktop/Coder-Desktop")
HELPER = Path("Coder-Desktop/Coder-DesktopHelper")

version = os.environ["FORK_RELEASE_VERSION"]
public_key = os.environ["SPARKLE_PUBLIC_KEY"].strip()
if not re.fullmatch(r"\d+\.\d+\.\d+-rev\.[1-9]\d*", version):
    raise ValueError("Invalid fork version")
if len(base64.b64decode(public_key, validate=True)) != 32:
    raise ValueError("Invalid Sparkle public key")

# Source-level XPC and code-signature requirements must agree with the profiles.
paths = [
    Path("Coder-Desktop/project.yml"),
    Path("scripts/build.sh"),
    Path("Coder-Desktop/VPN/Info.plist"),
    HELPER / f"{OLD_IDENTIFIER}.Helper.plist",
    Path("Coder-Desktop/VPNLib/XPC.swift"),
    HELPER / "Manager.swift",
    *Path("scripts/signing/entitlements").glob("*.plist"),
]
for path in paths:
    text = path.read_text()
    updated = text.replace(OLD_IDENTIFIER, IDENTIFIER).replace(OLD_TEAM, TEAM)
    if text != updated:
        path.write_text(updated)
old_helper = HELPER / f"{OLD_IDENTIFIER}.Helper.plist"
new_helper = HELPER / f"{IDENTIFIER}.Helper.plist"
old_helper.rename(new_helper)
new_helper.write_text(new_helper.read_text().replace("/Applications/Coder Desktop.app", "/Applications/Coder Desktop Fork.app"))

app_info = APP / "Info.plist"
info = plistlib.loads(app_info.read_bytes())
info.pop("CFBundleURLTypes", None)
info["NetworkExtension"]["NEMachServiceName"] = info["NetworkExtension"]["NEMachServiceName"].replace(OLD_IDENTIFIER, IDENTIFIER)
info.update({
    "CFBundleDisplayName": "Coder Desktop Fork",
    "ForkReleaseVersion": version,
    "SUFeedURL": "https://github.com/RicAlexM/coder-desktop-macos/releases/latest/download/appcast.xml",
    "SUPublicEDKey": public_key,
    "SUVerifyUpdateBeforeExtraction": True,
    "SURequireSignedFeed": True,
    "SUEnableAutomaticChecks": True,
    "SUAllowsAutomaticUpdates": False,
})
app_info.write_bytes(plistlib.dumps(info, sort_keys=False))

def replace(path, before, after):
    original = path.read_text()
    if original.count(before) != 1:
        raise ValueError(f"Fork configuration needs review: {path}: {before}")
    path.write_text(original.replace(before, after))

# The downloaded upstream Coder CLI retains its official signing requirement.
replace(Path("Coder-Desktop/VPNLib/Validate.swift"),
        f'private static let xpcPeerTeamIdentifier = "{OLD_TEAM}"',
        f'private static let xpcPeerTeamIdentifier = "{TEAM}"')
replace(APP / "VPN/NetworkExtension.swift", 'tm.localizedDescription = "Coder"', 'tm.localizedDescription = "Coder Fork"')
replace(APP / "Coder_DesktopApp.swift", 'title: "Coder Desktop",', 'title: "Coder Desktop Fork",')
replace(Path("Coder-Desktop/VPNLib/FileSync/FileSyncDaemon.swift"),
        '.appending(path: "Coder Desktop").appending(path: "Mutagen")',
        '.appending(path: "Coder Desktop Fork").appending(path: "Mutagen")')
replace(APP / "About.swift", 'https://github.com/coder/coder-desktop-macos',
        'https://github.com/RicAlexM/coder-desktop-macos')
replace(APP / "About.swift", '["CFBundleShortVersionString"]', '["ForkReleaseVersion"]')
replace(APP / "UpdaterService.swift", 'inOutBundleDisplayVersion.pointee = bundleVersion as NSString',
        'inOutBundleDisplayVersion.pointee = (Bundle.main.object(forInfoDictionaryKey: "ForkReleaseVersion") as? String ?? bundleVersion) as NSString')
replace(Path("scripts/build.sh"), '  -configuration "Release" \\', '  -configuration "Release" \\\n  -jobs 2 \\')
