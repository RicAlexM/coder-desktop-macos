import Darwin
import Foundation
import SystemConfiguration
import VPNLib
import VPNProto

/// Owns exactly one kernel tunnel and its temporary split DNS registration.
/// All system changes are performed by the installed privileged helper.
actor HeadlessTunnel {
    let file: FileHandle
    let interface: String
    private var policy = HeadlessNetworkPolicy()
    private var dnsStore: SCDynamicStore?
    private let dnsKey = "State:/Network/Service/\(UUID().uuidString)/DNS" as CFString
    private var closed = false
    var isReady: Bool { !closed && policy.hasRoute && !policy.addresses.isEmpty }

    init() throws {
        let fd = socket(AF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL)
        guard fd >= 0 else { throw Self.posixError() }
        do {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Self.posixError() }
            var info = ctl_info()
            withUnsafeMutableBytes(of: &info.ctl_name) {
                $0.copyBytes(from: "com.apple.net.utun_control".utf8)
            }
            // CTLIOCGINFO is a C function-like ioctl macro and is not imported by Swift.
            let getControlInfo: UInt = 0xC064_4E03
            guard ioctl(fd, getControlInfo, &info) == 0 else { throw Self.posixError() }
            var address = sockaddr_ctl()
            address.sc_len = UInt8(MemoryLayout<sockaddr_ctl>.size)
            address.sc_family = UInt8(AF_SYSTEM)
            address.ss_sysaddr = UInt16(AF_SYS_CONTROL)
            address.sc_id = info.ctl_id
            address.sc_unit = 0
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_ctl>.size))
                }
            }
            guard result == 0 else { throw Self.posixError() }
            var name = [CChar](repeating: 0, count: Int(IFNAMSIZ))
            var length = socklen_t(name.count)
            guard getsockopt(fd, SYSPROTO_CONTROL, 2, &name, &length) == 0 else { throw Self.posixError() }
            let nameBytes = name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            guard let interfaceName = String(bytes: nameBytes, encoding: .utf8) else { throw Self.posixError() }
            interface = interfaceName
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    func apply(_ diff: Vpn_NetworkSettingsRequest) throws {
        guard !closed else { throw CancellationError() }
        var next = policy
        try next.merge(diff)
        if next == policy { return }
        do {
            if let mtu = next.mtu, mtu != policy.mtu {
                try execute("/sbin/ifconfig", [interface, "mtu", String(mtu)])
            }
            for address in Set(next.addresses).subtracting(policy.addresses) {
                try execute("/sbin/ifconfig", [interface, "inet6", address, "prefixlen", "128", "alias", "up"])
            }
            if next.hasRoute && !policy.hasRoute {
                // add fails if another connection already owns the route.
                try execute("/sbin/route", [
                    "-n", "add", "-inet6", HeadlessNetworkPolicy.route, "-interface", interface,
                ])
                let routing = try execute("/sbin/route", ["-n", "get", "-inet6", HeadlessNetworkPolicy.resolver])
                let selected = routing.split(separator: "\n").first {
                    $0.trimmingCharacters(in: .whitespaces).hasPrefix("interface:")
                }?.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
                guard selected == interface else {
                    throw makeNSError(suffix: "Headless", desc: "Another connection owns Coder's workspace route.")
                }
            }
            if next.domains != policy.domains || next.hasRoute != policy.hasRoute ||
                next.searchDomains != policy.searchDomains || next.matchDomainsNoSearch != policy.matchDomainsNoSearch
            {
                try publishDNS(next)
            }
            if !next.hasRoute, policy.hasRoute {
                try execute("/sbin/route", [
                    "-n", "delete", "-inet6", HeadlessNetworkPolicy.route, "-interface", interface,
                ])
            }
            for address in Set(policy.addresses).subtracting(next.addresses) {
                try execute("/sbin/ifconfig", [interface, "inet6", address, "-alias"])
            }
            policy = next
        } catch {
            // Remove the entire owned interface if a partially applied update fails.
            close()
            throw error
        }
    }

    private func publishDNS(_ settings: HeadlessNetworkPolicy) throws {
        if let dnsStore {
            guard SCDynamicStoreRemoveValue(dnsStore, dnsKey) else { throw Self.dnsError() }
            self.dnsStore = nil
        }
        guard settings.hasRoute, !settings.domains.isEmpty else { return }
        guard let store = SCDynamicStoreCreate(nil, "Coder Headless" as CFString, nil, nil) else {
            throw Self.dnsError()
        }
        let config: [String: Any] = [
            "ServerAddresses": [HeadlessNetworkPolicy.resolver],
            "SupplementalMatchDomains": settings.domains,
            "SupplementalMatchDomainsNoSearch": settings.matchDomainsNoSearch ? 1 : 0,
            "SearchDomains": settings.searchDomains,
            "InterfaceName": interface,
        ]
        guard SCDynamicStoreAddTemporaryValue(store, dnsKey, config as CFDictionary) else { throw Self.dnsError() }
        dnsStore = store
    }

    func close() {
        guard !closed else { return }
        closed = true
        if let dnsStore { SCDynamicStoreRemoveValue(dnsStore, dnsKey) }
        dnsStore = nil
        // Routes bound to this interface disappear when the last descriptor is closed.
        _ = try? execute("/sbin/ifconfig", [interface, "down"])
        try? file.close()
    }

    @discardableResult
    private func execute(_ path: String, _ args: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let detail = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            throw makeNSError(suffix: "Headless",
                              desc: "Unable to configure Coder's tunnel interface (\(path)): \(detail)")
        }
        return detail
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func dnsError() -> NSError {
        makeNSError(suffix: "Headless", desc: "Unable to register Coder's split DNS resolver.")
    }
}
