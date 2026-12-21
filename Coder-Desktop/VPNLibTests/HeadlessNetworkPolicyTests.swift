import Testing
@testable import VPNLib
import VPNProto

struct HeadlessNetworkPolicyTests {
    @Test
    func combinesCoderNetworkUpdatesAndClearsDNS() throws {
        var policy = HeadlessNetworkPolicy()
        try policy.merge(.with {
            $0.ipv6Settings = .with {
                $0.addrs = ["fd60:627a:a42b:1234::1"]
                $0.prefixLengths = [128]
                $0.includedRoutes = [.with {
                    $0.destination = "fd60:627a:a42b::"
                    $0.prefixLength = 48
                }]
            }
        })
        try policy.merge(.with {
            $0.dnsSettings = .with {
                $0.servers = [HeadlessNetworkPolicy.resolver]
                $0.matchDomains = ["coder", "workspace.example"]
            }
        })
        #expect(policy.hasRoute)
        #expect(policy.addresses == ["fd60:627a:a42b:1234::1"])
        #expect(policy.domains == ["coder", "workspace.example"])
        try policy.merge(.with { $0.dnsSettings = .init() })
        #expect(policy.domains.isEmpty)
        #expect(policy.hasRoute)
    }

    @Test
    func rejectsDefaultRouteAndExternalDNSWithoutChangingState() throws {
        var policy = HeadlessNetworkPolicy()
        let original = policy
        #expect(throws: HeadlessNetworkError.self) {
            try policy.merge(.with {
                $0.ipv6Settings = .with {
                    $0.includedRoutes = [.with { $0.destination = "::"; $0.prefixLength = 0 }]
                }
            })
        }
        #expect(throws: HeadlessNetworkError.self) {
            try policy.merge(.with {
                $0.dnsSettings = .with {
                    $0.servers = ["1.1.1.1"]
                    $0.matchDomains = ["coder"]
                }
            })
        }
        #expect(throws: HeadlessNetworkError.self) {
            try policy.merge(.with {
                $0.dnsSettings = .with {
                    $0.servers = [HeadlessNetworkPolicy.resolver]
                    $0.matchDomains = [""]
                }
            })
        }
        #expect(policy == original)
    }

    @Test
    func rejectsAddressesOutsideCoder() {
        #expect(!HeadlessNetworkPolicy.isCoderAddress("fd7a:115c:a1e0::1"))
        #expect(!HeadlessNetworkPolicy.isCoderAddress("127.0.0.1"))
        #expect(!HeadlessNetworkPolicy.isCoderAddress("fd60:627a:a42b::1;command"))
        #expect(HeadlessNetworkPolicy.isCoderAddress("FD60:627A:A42B::1"))
    }
}
