#!/bin/bash
set -euo pipefail

[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]] || {
    echo "Run the privileged installer quit test only on a disposable GitHub-hosted runner." >&2
    exit 1
}
root="$(cd "$(dirname "$0")/../.." && pwd)"
probe="$(mktemp -d "$RUNNER_TEMP/coder-installer-quit.XXXXXX")"
probe="$(cd "$probe" && pwd -P)"
app="$probe/QuitProbe.app"
executable="$app/Contents/MacOS/Coder Desktop"
pid=""
cleanup() {
    if [[ -n "$pid" && ! -f "$probe/quit" && "$(ps -p "$pid" -o comm= 2>/dev/null || true)" == "$executable" ]]; then
        # This is a disposable fixture, never an installed application.
        kill -TERM "$pid" 2>/dev/null || true
    fi
    rm -rf -- "$probe"
}
trap cleanup EXIT
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>dev.ricalexm.coderdesktop</string>
    <key>CFBundleExecutable</key><string>Coder Desktop</string>
    <key>LSUIElement</key><true/>
</dict></plist>
PLIST
cat > "$probe/Probe.swift" <<'SWIFT'
import AppKit

@MainActor
final class Delegate: NSObject, NSApplicationDelegate {
    let directory = Bundle.main.bundleURL.deletingLastPathComponent()

    func applicationDidFinishLaunching(_: Notification) {
        try! String(getpid()).write(to: directory.appending(path: "pid"), atomically: true, encoding: .utf8)
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        try! "graceful".write(to: directory.appending(path: "quit"), atomically: true, encoding: .utf8)
        return .terminateNow
    }
}

@main
struct Probe {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = Delegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
SWIFT
xcrun swiftc -parse-as-library -module-cache-path "$probe/cache" "$probe/Probe.swift" -o "$executable"
/usr/bin/open -g -n "$app"
for attempt in {1..50}; do
    [[ -f "$probe/pid" ]] && break
    sleep 0.2
done
pid="$(cat "$probe/pid")"

# The real JXA script must reject a mismatched identity before we request Quit.
if /usr/bin/osascript -l JavaScript "$root/scripts/fork-release/quit-coder-client.js" \
    "$pid" "$executable" invalid.example; then
    echo "Installer accepted a mismatched application identity." >&2
    exit 1
fi
[[ ! -f "$probe/quit" ]]

# Execute the quit request inside a real PackageKit preinstall script. A
# regular sudo invocation does not reproduce the installer's execution context.
mkdir "$probe/package-scripts"
cp "$root/scripts/fork-release/"{wait-for-coder-shutdown.sh,quit-coder-client.js} "$probe/package-scripts/"
printf '%s\n' "$app" > "$probe/package-scripts/probe-app"
printf '%s\n' "$pid" > "$probe/package-scripts/probe-pid"
cat > "$probe/package-scripts/preinstall" <<'PREINSTALL'
#!/bin/bash
set -euo pipefail
script_dir="$(dirname "$0")"
APP="$(cat "$script_dir/probe-app")"
LEGACY="$APP.legacy"
source "$script_dir/wait-for-coder-shutdown.sh"
request_coder_client_quit "$(cat "$script_dir/probe-pid")"
PREINSTALL
chmod 755 "$probe/package-scripts/preinstall"
pkgbuild --nopayload --scripts "$probe/package-scripts" \
    --identifier dev.ricalexm.coderdesktop.quit-probe --version 1 "$probe/QuitProbe.pkg"
sudo -n /usr/sbin/installer -pkg "$probe/QuitProbe.pkg" -target / -verboseR
for attempt in {1..50}; do
    if [[ -f "$probe/quit" && "$(ps -p "$pid" -o comm= 2>/dev/null || true)" != "$executable" ]]; then
        break
    fi
    sleep 0.2
done
[[ "$(cat "$probe/quit")" == graceful ]]
[[ "$(ps -p "$pid" -o comm= 2>/dev/null || true)" != "$executable" ]]
echo "PackageKit requested a normal quit in the target user's login session."
