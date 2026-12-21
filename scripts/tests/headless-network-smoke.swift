import Darwin
import Foundation
import VPNLib
import VPNProto

/// Compiled with the actual helper implementation. Run the privileged portion
/// only on a disposable macOS CI runner.
@main
struct HeadlessNetworkSmoke {
    static func main() async throws {
        let domain = "coder-smoke-\(UUID().uuidString.lowercased()).invalid"
        let settings = Vpn_NetworkSettingsRequest.with {
            $0.ipv6Settings = .with {
                $0.addrs = ["fd60:627a:a42b:1234::1"]
                $0.prefixLengths = [128]
                $0.includedRoutes = [.with {
                    $0.destination = "fd60:627a:a42b::"
                    $0.prefixLength = 48
                }]
            }
            $0.dnsSettings = .with {
                $0.servers = [HeadlessNetworkPolicy.resolver]
                $0.matchDomains = [domain]
                $0.matchDomainsNoSearch = true
            }
        }
        var policy = HeadlessNetworkPolicy()
        try policy.merge(settings)
        try require(policy.hasRoute && policy.domains == [domain], "Valid Coder settings were rejected")
        if CommandLine.arguments.contains("--policy-only") {
            print("Headless network policy smoke test passed")
            return
        }

        try require(geteuid() == 0, "Kernel integration requires an isolated administrator-owned runner")
        let defaultInterface = try routeInterface(["default"])
        let tunnel = try HeadlessTunnel()
        let interface = tunnel.interface
        do {
            try await tunnel.apply(settings)
            let ready = await tunnel.isReady
            try require(ready, "The Coder interface did not become ready")
            let workspaceInterface = try routeInterface(["-inet6", HeadlessNetworkPolicy.resolver])
            try require(workspaceInterface == interface, "Traffic does not use the Coder interface")
            try await waitForDNS(domain, present: true)
            let currentDefault = try routeInterface(["default"])
            try require(currentDefault == defaultInterface, "The default route changed")
            await tunnel.close()
        } catch {
            await tunnel.close()
            throw error
        }
        try await waitForDNS(domain, present: false)
        try require(if_nametoindex(interface) == 0, "The Coder interface was not removed")
        let remainingInterface = try routeInterface(["-inet6", HeadlessNetworkPolicy.resolver])
        try require(remainingInterface != interface, "The Coder route was not removed")
        print("Headless interface, IPv6 routing, split DNS and cleanup passed")
    }

    static func waitForDNS(_ domain: String, present: Bool) async throws {
        for _ in 0 ..< 30 {
            let output = try command("/usr/sbin/scutil", ["--dns"])
            let found = output.components(separatedBy: "\n\n").contains {
                $0.contains(domain) && $0.contains(HeadlessNetworkPolicy.resolver)
            }
            if found == present {
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw SmokeError("The system resolver did not \(present ? "register" : "remove") the Coder DNS domain")
    }

    static func routeInterface(_ args: [String]) throws -> String? {
        let output = try command("/sbin/route", ["-n", "get"] + args)
        return output.split(separator: "\n").first {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("interface:")
        }?.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
    }

    static func command(_ executable: String, _ args: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: output, encoding: .utf8) ?? ""
    }

    static func require(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw SmokeError(message)
        }
    }

    struct SmokeError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) {
            errorDescription = message
        }
    }
}
