import Darwin
import Foundation
import VPNProto

/// The Coder CLI only publishes its own IPv6 service prefix and a split DNS resolver.
/// Reject unexpected network configuration before a privileged helper acts on it.
public struct HeadlessNetworkPolicy: Sendable, Equatable {
    public static let route = "fd60:627a:a42b::/48"
    public static let resolver = "fd60:627a:a42b::53"

    public private(set) var addresses: [String] = []
    public private(set) var hasRoute = false
    public private(set) var domains: [String] = []
    public private(set) var searchDomains: [String] = []
    public private(set) var matchDomainsNoSearch = true
    public private(set) var mtu: UInt32?

    public init() {}

    public mutating func merge(_ diff: Vpn_NetworkSettingsRequest) throws {
        var next = self
        if diff.hasIpv4Settings {
            guard diff.ipv4Settings.addrs.isEmpty, diff.ipv4Settings.includedRoutes.isEmpty,
                  diff.ipv4Settings.excludedRoutes.isEmpty, diff.ipv4Settings.router.isEmpty
            else { throw HeadlessNetworkError.unsupportedSettings }
        }
        if diff.hasIpv6Settings {
            let ipv6 = diff.ipv6Settings
            guard ipv6.addrs.count == ipv6.prefixLengths.count,
                  ipv6.addrs.allSatisfy(Self.isCoderAddress),
                  ipv6.prefixLengths.allSatisfy({ $0 == 128 }),
                  ipv6.excludedRoutes.isEmpty,
                  ipv6.includedRoutes.allSatisfy({
                      $0.destination == "fd60:627a:a42b::" && $0.prefixLength == 48 && $0.router.isEmpty
                  })
            else { throw HeadlessNetworkError.unsupportedSettings }
            next.addresses = Array(Set(ipv6.addrs)).sorted()
            next.hasRoute = !ipv6.includedRoutes.isEmpty
        }
        if diff.hasDnsSettings {
            let dns = diff.dnsSettings
            guard dns.servers.allSatisfy({ $0 == Self.resolver }),
                  dns.servers.isEmpty || !dns.matchDomains.isEmpty,
                  dns.matchDomains.allSatisfy(Self.isDomain),
                  dns.searchDomains.allSatisfy({ dns.matchDomains.contains($0) })
            else { throw HeadlessNetworkError.unsupportedSettings }
            next.domains = dns.servers.isEmpty ? [] : Array(Set(dns.matchDomains)).sorted()
            next.searchDomains = dns.servers.isEmpty ? [] : dns.searchDomains
            next.matchDomainsNoSearch = dns.matchDomainsNoSearch
        }
        if diff.mtu != 0 {
            guard (1280 ... 9000).contains(diff.mtu) else { throw HeadlessNetworkError.unsupportedSettings }
            next.mtu = diff.mtu
        }
        self = next
    }

    public static func isCoderAddress(_ address: String) -> Bool {
        var parsed = in6_addr()
        guard inet_pton(AF_INET6, address, &parsed) == 1 else { return false }
        return withUnsafeBytes(of: &parsed) {
            Array($0.prefix(6)) == [0xFD, 0x60, 0x62, 0x7A, 0xA4, 0x2B]
        }
    }

    private static func isDomain(_ domain: String) -> Bool {
        guard !domain.isEmpty, domain.utf8.count <= 253 else { return false }
        return domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (65 ... 90).contains($0) || (97 ... 122).contains($0) ||
                    (48 ... 57).contains($0) || $0 == 45
                }
        }
    }
}

public enum HeadlessNetworkError: LocalizedError {
    case unsupportedSettings

    public var errorDescription: String? {
        "The Coder server requested unsupported headless network settings."
    }
}
