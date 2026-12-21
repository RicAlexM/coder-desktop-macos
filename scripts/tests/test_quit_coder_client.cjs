const assert = require("node:assert/strict")
const fs = require("node:fs")
const path = require("node:path")
const test = require("node:test")
const vm = require("node:vm")

const scriptPath = path.resolve(__dirname, "../fork-release/quit-coder-client.js")
const source = fs.readFileSync(scriptPath, "utf8")
const executable = "/Applications/Coder Desktop.app/Contents/MacOS/Coder Desktop"
const bundleID = "dev.ricalexm.coderdesktop"

function loadClient(app) {
    const lookups = []
    const context = vm.createContext({
        ObjC: { import: name => assert.equal(name, "AppKit"), unwrap: value => value },
        $: {
            NSRunningApplication: {
                runningApplicationWithProcessIdentifier(pid) {
                    lookups.push(pid)
                    return app
                }
            }
        }
    })
    vm.runInContext(source, context, { filename: scriptPath })
    return { run: context.run, lookups }
}

function fixture(overrides = {}) {
    let quits = 0
    const app = {
        isNil: () => false,
        executableURL: { path: executable },
        bundleIdentifier: bundleID,
        terminated: false,
        get terminate() { quits++; return true },
        ...overrides
    }
    return { app, quits: () => quits }
}

test("Rejects invalid process identifiers without looking up an application", () => {
    const { run, lookups } = loadClient(null)
    for (const pid of ["not-a-number", "0", "-1", "1.5"]) {
        assert.throws(() => run([pid, executable, bundleID]), /Invalid Coder Desktop/)
    }
    assert.deepEqual(lookups, [])
})

test("Rejects an application outside the target login context", () => {
    const { run } = loadClient({ isNil: () => true })
    assert.throws(() => run(["42", executable, bundleID]), /unavailable in this login context/)
})

test("Rejects a different executable or bundle identifier without requesting quit", () => {
    for (const app of [
        { executableURL: { path: "/Applications/Other.app/Contents/MacOS/Other" } },
        { bundleIdentifier: "other.example" }
    ]) {
        const process = fixture(app)
        const { run } = loadClient(process.app)
        assert.throws(() => run(["42", executable, bundleID]), /identity changed/)
        assert.equal(process.quits(), 0)
    }
})

test("Requests normal termination of the verified application", () => {
    const process = fixture()
    const { run, lookups } = loadClient(process.app)
    run(["42", executable, bundleID])
    assert.deepEqual(lookups, [42])
    assert.equal(process.quits(), 1)
})

test("Handles a rejected quit request and a process that already terminated", () => {
    const running = loadClient(fixture({ terminate: false }).app)
    assert.throws(() => running.run(["42", executable, bundleID]), /Could not request a normal/)
    const terminated = loadClient(fixture({ terminate: false, terminated: true }).app)
    assert.doesNotThrow(() => terminated.run(["42", executable, bundleID]))
})
