/* global ObjC, $ */
// Run in the application's login session with the application's user credentials.
ObjC.import("AppKit")

function run(argv) {
    const pid = Number(argv[0])
    const expectedExecutable = argv[1]
    const expectedBundleID = argv[2]
    if (!Number.isInteger(pid) || pid <= 0) {
        throw Error("Invalid Coder Desktop process identifier.")
    }
    const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(pid)
    if (app.isNil()) {
        throw Error("Coder Desktop is unavailable in this login context.")
    }
    const executable = ObjC.unwrap(app.executableURL.path)
    const bundleID = ObjC.unwrap(app.bundleIdentifier)
    if (executable !== expectedExecutable || bundleID !== expectedBundleID) {
        throw Error("Coder Desktop process identity changed.")
    }
    if (!app.terminate && !app.terminated) {
        throw Error("Could not request a normal Coder Desktop quit.")
    }
}
