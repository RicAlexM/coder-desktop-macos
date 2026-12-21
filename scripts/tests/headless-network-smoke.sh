#!/bin/bash
set -euo pipefail

products="$1"
packages="$2"
generated_maps="$products/../../Intermediates.noindex/GeneratedModuleMaps"
root="$(cd "$(dirname "$0")/../.." && pwd)"
temp_dir="$(mktemp -d)"
trap 'rm -rf -- "$temp_dir"' EXIT
app="$temp_dir/HeadlessSmoke.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>dev.ricalexm.coderdesktop.headless-smoke</string>
    <key>CFBundleExecutable</key><string>HeadlessSmoke</string>
</dict>
</plist>
PLIST

module_args=()
for name in CNIOLLHTTP CNIOPosix CNIOWASI CNIOLinux CNIODarwin CNIOFreeBSD CNIOOpenBSD CNIOAtomics CNIOBoringSSLShims CGRPCNIOTransportZlib; do
    module_args+=(-Xcc "-fmodule-map-file=$generated_maps/$name.modulemap")
done
for module_map in \
    swift-atomics/Sources/_AtomicsShims/include/module.modulemap \
    swift-nio/Sources/CNIOWindows/include/module.modulemap \
    swift-nio-ssl/Sources/CNIOBoringSSL/include/module.modulemap \
    swift-crypto/Sources/CCryptoBoringSSL/include/module.modulemap; do
    module_args+=(-Xcc "-fmodule-map-file=$packages/checkouts/$module_map")
done

xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macos15.0" \
    -F "$products" -I "$products" "${module_args[@]}" \
    -framework VPNLib -framework CoderSDK \
    -Xlinker -rpath -Xlinker "$products" \
    "$root/Coder-Desktop/Coder-DesktopHelper/HeadlessTunnel.swift" \
    "$root/scripts/tests/headless-network-smoke.swift" \
    -o "$app/Contents/MacOS/HeadlessSmoke"

if [[ "${3:-}" == --policy-only ]]; then
    LLVM_PROFILE_FILE="$temp_dir/smoke.profraw" "$app/Contents/MacOS/HeadlessSmoke" --policy-only
else
    [[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || {
        echo "Run the privileged network test only on a disposable GitHub-hosted runner." >&2
        exit 1
    }
    sudo env LLVM_PROFILE_FILE="$temp_dir/smoke.profraw" "$app/Contents/MacOS/HeadlessSmoke"
fi
