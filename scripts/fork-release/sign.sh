#!/bin/bash
set -euo pipefail
umask 077
TEAM=P5Z5G4224Y
ID=dev.ricalexm.coderdesktop
APP="$1/Coder Desktop.app"
OUT="$2"
mkdir -p "$OUT"
temp_dir="$(mktemp -d)"
keychain="$temp_dir/release.keychain-db"
cleanup() {
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
    rm -rf -- "$temp_dir"
}
trap cleanup EXIT
required=(APPLE_APPLICATION_P12 APPLE_APPLICATION_P12_PASSWORD APPLE_INSTALLER_P12 APPLE_INSTALLER_P12_PASSWORD APPLE_APP_PROFILE APPLE_VPN_PROFILE APPLE_NOTARY_KEY APPLE_NOTARY_KEY_ID APPLE_NOTARY_ISSUER_ID SPARKLE_PRIVATE_KEY SPARKLE_PUBLIC_KEY)
for name in "${required[@]}"; do
    [[ -n "${!name:-}" ]] || { echo "Missing release credential: $name" >&2; exit 1; }
done
printf '%s' "$APPLE_APPLICATION_P12" | base64 -D > "$temp_dir/application.p12"
printf '%s' "$APPLE_INSTALLER_P12" | base64 -D > "$temp_dir/installer.p12"
printf '%s' "$APPLE_APP_PROFILE" | base64 -D > "$temp_dir/app.provisionprofile"
printf '%s' "$APPLE_VPN_PROFILE" | base64 -D > "$temp_dir/vpn.provisionprofile"
printf '%s\n' "$APPLE_NOTARY_KEY" > "$temp_dir/notary.p8"
printf '%s\n' "$SPARKLE_PRIVATE_KEY" > "$temp_dir/sparkle.key"
keychain_password="$(openssl rand -hex 32)"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 7200 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
# Make Apple's current signing intermediate available to this isolated runner
# keychain. It chains to the built-in Apple Root CA; never override trust.
curl --fail --location --silent --show-error \
    https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer -o "$temp_dir/DeveloperIDG2CA.cer"
echo "f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a  $temp_dir/DeveloperIDG2CA.cer" | shasum -a 256 -c -
security import "$temp_dir/DeveloperIDG2CA.cer" -k "$keychain"
security list-keychains -d user -s "$keychain"

security import "$temp_dir/application.p12" -k "$keychain" -P "$APPLE_APPLICATION_P12_PASSWORD" -T /usr/bin/codesign
security import "$temp_dir/installer.p12" -k "$keychain" -P "$APPLE_INSTALLER_P12_PASSWORD" -T /usr/bin/productsign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
# The certificate subject OU, rather than a display-name suffix, identifies
# the developer team. Both certificates must belong to the fork's team.
invalid_identity=false
for type in Application Installer; do
    if [[ "$type" == Application ]]; then
        identity_file="$temp_dir/application.p12"
        password_name=APPLE_APPLICATION_P12_PASSWORD
    else
        identity_file="$temp_dir/installer.p12"
        password_name=APPLE_INSTALLER_P12_PASSWORD
    fi
    # Read only public certificate metadata from each imported identity.
    /usr/bin/openssl pkcs12 -in "$identity_file" -clcerts -nokeys -passin "env:$password_name" -out "$temp_dir/$type-leaf.pem"
    subject="$(/usr/bin/openssl x509 -in "$temp_dir/$type-leaf.pem" -noout -subject -nameopt RFC2253)"
    /usr/bin/openssl x509 -in "$temp_dir/$type-leaf.pem" -noout -subject -issuer -dates
    if [[ "$subject" != *"CN=Developer ID $type:"* ]] || ! printf '%s\n' "$subject" | grep -Eq "(^|[,/])OU[[:space:]]*=[[:space:]]*$TEAM([,/]|$)"; then
        echo "Expected a Developer ID $type certificate issued to $TEAM; check the corresponding .p12 export." >&2
        invalid_identity=true
    fi
done
if [[ "$invalid_identity" == true ]]; then exit 1; fi
application_id="$(security find-identity -v -p codesigning "$keychain" | awk '/Developer ID Application/ {print $2}')"
installer_id="$(security find-identity -v -p basic "$keychain" | awk '/Developer ID Installer/ {print $2}')"
if [[ ! "$application_id" =~ ^[0-9A-Fa-f]{40}$ || ! "$installer_id" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    echo "Expected one valid Developer ID Application and Installer identity." >&2
    security find-identity -p basic "$keychain"
    security find-identity -p codesigning "$keychain"
    exit 1
fi
unset APPLE_APPLICATION_P12 APPLE_INSTALLER_P12 APPLE_APPLICATION_P12_PASSWORD APPLE_INSTALLER_P12_PASSWORD APPLE_APP_PROFILE APPLE_VPN_PROFILE APPLE_NOTARY_KEY SPARKLE_PRIVATE_KEY
for kind in app vpn; do
    security cms -D -i "$temp_dir/$kind.provisionprofile" > "$temp_dir/$kind.profile.plist"
done
python3 - "$temp_dir" "$application_id" <<'PY'
import datetime, hashlib, plistlib, sys
from pathlib import Path
directory = Path(sys.argv[1])
certificate = sys.argv[2].lower()
for kind, identifier in [('app', 'dev.ricalexm.coderdesktop'), ('vpn', 'dev.ricalexm.coderdesktop.VPN')]:
    with (directory / f'{kind}.profile.plist').open('rb') as file:
        profile = plistlib.load(file)
    entitlement = profile['Entitlements']
    assert profile['ExpirationDate'] > datetime.datetime.utcnow(), f'{kind} profile expired'
    assert profile.get('ProvisionsAllDevices'), f'{kind} needs a Developer ID profile'
    assert entitlement['com.apple.application-identifier'] == f'P5Z5G4224Y.{identifier}', f'{kind} profile identifier differs'
    assert 'packet-tunnel-provider-systemextension' in entitlement['com.apple.developer.networking.networkextension']
    assert any(hashlib.sha1(cert).hexdigest() == certificate for cert in profile['DeveloperCertificates']), f'{kind} profile does not include the signing certificate'
PY
SYSEXT="$APP/Contents/Library/SystemExtensions/$ID.VPN.systemextension"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")" == "$ID" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist")" == "$BUILD_VERSION" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CommitHash' "$APP/Contents/Info.plist")" == "${SOURCE_COMMIT:0:7}" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :ForkReleaseVersion' "$APP/Contents/Info.plist")" == "${RELEASE_TAG#v}" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$APP/Contents/Info.plist")" == "$SPARKLE_PUBLIC_KEY" ]]
cp "$temp_dir/app.provisionprofile" "$APP/Contents/embedded.provisionprofile"
cp "$temp_dir/vpn.provisionprofile" "$SYSEXT/Contents/embedded.provisionprofile"
for kind in app vpn helper; do
    sed -e "s/4399GN35BJ/$TEAM/g" -e "s/com.coder.Coder-Desktop/$ID/g" "scripts/signing/entitlements/$kind.plist" > "$temp_dir/$kind.entitlements"
done
# Ensure the Sparkle private seed corresponds to the public key in the app.
cat > "$temp_dir/check.swift" <<'SWIFT'
import CryptoKit
import Foundation
let seed = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: seed)!)
guard key.publicKey.rawRepresentation.base64EncodedString() == CommandLine.arguments[2] else {
    fatalError("Sparkle public and private keys differ")
}
SWIFT
swift "$temp_dir/check.swift" "$temp_dir/sparkle.key" "$SPARKLE_PUBLIC_KEY"
sign() {
    codesign --force --timestamp --options runtime --keychain "$keychain" --sign "$application_id" "$@"
}
agents="$APP/Contents/Resources/mutagen-agents.tar.gz"
mkdir "$temp_dir/agents"
python3 - "$agents" "$temp_dir/agents" <<'PY'
import re, sys, tarfile
with tarfile.open(sys.argv[1]) as archive:
    members = archive.getmembers()
    names = [member.name for member in members]
    if len(names) != len(set(names)) or any(not member.isfile() or not re.fullmatch(r'[a-z0-9]+_[a-z0-9]+', member.name) for member in members):
        raise SystemExit("Unexpected Mutagen archive members")
    archive.extractall(sys.argv[2], filter="data")
PY
for arch in amd64 arm64; do
    sign --identifier "darwin_$arch" "$temp_dir/agents/darwin_$arch"
    sign --identifier "darwin_$arch" "$APP/Contents/Resources/mutagen-darwin-$arch"
done
sign --identifier "$ID.AccountTransport" "$APP/Contents/Resources/coder-account-transport"
# Keep the original flat archive member names expected by Mutagen.
(cd "$temp_dir/agents" && COPYFILE_DISABLE=1 tar --no-xattrs -czf "$agents" -- *)
for embedded in "$SPARKLE"/XPCServices/*.xpc "$SPARKLE/Updater.app" "$SPARKLE/Autoupdate"; do
    sign --preserve-metadata=identifier,entitlements "$embedded"
done
sign --preserve-metadata=identifier,entitlements "$APP/Contents/Frameworks/Sparkle.framework"
for dylib in "$APP"/Contents/Frameworks/*.dylib; do
    [[ -f "$dylib" ]] || continue
    sign --preserve-metadata=identifier "$dylib"
done
for framework in "$SYSEXT"/Contents/Frameworks/*.framework; do
    sign "$framework"
done
sign --entitlements "$temp_dir/helper.entitlements" --identifier "$ID.Helper" "$APP/Contents/MacOS/$ID.Helper"
sign --entitlements "$temp_dir/vpn.entitlements" "$SYSEXT"
sign --entitlements "$temp_dir/app.entitlements" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

notarize() {
    local file="$1" result="$temp_dir/notary.json" submission status
    local auth=(--key "$temp_dir/notary.p8" --key-id "$APPLE_NOTARY_KEY_ID" --issuer "$APPLE_NOTARY_ISSUER_ID")
    xcrun notarytool submit "$file" "${auth[@]}" --wait --timeout 30m --output-format json > "$result" || true
    status="$(/usr/bin/plutil -extract status raw -o - "$result")"
    if [[ "$status" != Accepted ]]; then
        submission="$(/usr/bin/plutil -extract id raw -o - "$result")"
        xcrun notarytool log "$submission" "${auth[@]}" || true
        return 1
    fi
    echo "Apple notarization accepted: $(basename "$file")"
}
ditto -c -k --keepParent "$APP" "$temp_dir/app.zip"
notarize "$temp_dir/app.zip"
xcrun stapler staple "$APP"
# Signing and stapling run under a restrictive umask to protect credentials.
# The entire application bundle is distributable and installed as root.
# Make its signature resources and provisioning profiles readable by users.
chmod -R -P a+rX "$APP"
codesign --verify --deep --strict "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"
mkdir "$temp_dir/payload"
ditto "$APP" "$temp_dir/payload/Coder Desktop.app"
pkgbuild --analyze --root "$temp_dir/payload" "$temp_dir/components.plist"
python3 - "$temp_dir/components.plist" <<'PY'
import plistlib, sys
from pathlib import Path
file = Path(sys.argv[1])
components = plistlib.loads(file.read_bytes())
assert len(components) == 1
components[0].update(BundleIsRelocatable=False, BundleHasStrictIdentifier=False, BundleOverwriteAction='upgrade')
file.write_bytes(plistlib.dumps(components))
PY
mkdir "$temp_dir/installer-scripts"
cp scripts/fork-release/{preinstall,postinstall,wait-for-coder-shutdown.sh,quit-coder-client.js} "$temp_dir/installer-scripts/"
# Build and exercise the installer migration using the public SystemConfiguration API.
migration_source=scripts/fork-release/vpn-profile-migration.swift
swiftc -parse-as-library -D VPN_MIGRATION_TESTS "$migration_source" \
    scripts/fork-release/test-vpn-profile-migration.swift -o "$temp_dir/test-vpn-profile-migration"
"$temp_dir/test-vpn-profile-migration"
for arch in arm64 x86_64; do
    xcrun swiftc -parse-as-library -target "$arch-apple-macos15.0" \
        "$migration_source" -o "$temp_dir/vpn-profile-migration-$arch"
done
lipo -create "$temp_dir/vpn-profile-migration-arm64" "$temp_dir/vpn-profile-migration-x86_64" \
    -output "$temp_dir/installer-scripts/vpn-profile-migration"
sign --identifier "$ID.vpn-profile-migration" "$temp_dir/installer-scripts/vpn-profile-migration"
pkg="$OUT/Coder-Desktop-${RELEASE_TAG}.pkg"
pkgbuild --root "$temp_dir/payload" --component-plist "$temp_dir/components.plist" --install-location /Applications --identifier "$ID.pkg" --version "$BUILD_VERSION" --scripts "$temp_dir/installer-scripts" "$temp_dir/unsigned.pkg"
productsign --timestamp --sign "$installer_id" --keychain "$keychain" "$temp_dir/unsigned.pkg" "$pkg"
pkgutil --check-signature "$pkg"
notarize "$pkg"
xcrun stapler staple "$pkg"
xcrun stapler validate "$pkg"
spctl --assess --type install --verbose=2 "$pkg"
# Inspect the actual package payload, since installed ownership changes to root.
pkgutil --expand-full "$pkg" "$temp_dir/package-inspection"
payload_app="$temp_dir/package-inspection/Payload/Coder Desktop.app"
[[ -d "$payload_app" ]]
cmp scripts/fork-release/wait-for-coder-shutdown.sh "$temp_dir/package-inspection/Scripts/wait-for-coder-shutdown.sh"
migration_helper="$temp_dir/package-inspection/Scripts/vpn-profile-migration"
codesign --verify --strict -R="anchor apple generic and identifier \"$ID.vpn-profile-migration\" and certificate leaf[subject.OU] = \"$TEAM\"" "$migration_helper"
architectures=" $(lipo -archs "$migration_helper") "
[[ "$architectures" == *" arm64 "* && "$architectures" == *" x86_64 "* ]]
unreadable="$(find "$payload_app" \( \( -type f ! -perm -0444 \) -o \( -type d ! -perm -0555 \) \) -print -quit)"
if [[ -n "$unreadable" ]]; then
    echo "Packaged app contains a resource unavailable to ordinary macOS users: $unreadable" >&2
    exit 1
fi

# Pinned to the same Sparkle version as the app's Swift package.
curl --fail --location --silent --show-error https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz -o "$temp_dir/sparkle.tar.xz"
echo "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27  $temp_dir/sparkle.tar.xz" | shasum -a 256 -c -
tar -xJf "$temp_dir/sparkle.tar.xz" -C "$temp_dir" bin/sign_update
signature="$("$temp_dir/bin/sign_update" --ed-key-file "$temp_dir/sparkle.key" -p "$pkg")"
python3 scripts/fork-release/appcast.py "$pkg" "$signature"
"$temp_dir/bin/sign_update" --ed-key-file "$temp_dir/sparkle.key" "$OUT/appcast.xml"
"$temp_dir/bin/sign_update" --ed-key-file "$temp_dir/sparkle.key" --verify "$OUT/appcast.xml"
(cd "$OUT" && shasum -a 256 ./*.pkg appcast.xml > SHA256SUMS.txt)
