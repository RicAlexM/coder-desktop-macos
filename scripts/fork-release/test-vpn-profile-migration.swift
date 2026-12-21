import Foundation

@main
enum VPNMigrationTests {
    static func profile(_ id: String, _ provider: String?, _ name: String, disconnected: Bool = true) -> VPNService {
        VPNService(id: id, provider: provider, name: name, disconnected: disconnected)
    }

    static func main() throws {
        let upstream = profile("upstream", VPNService.upstreamProvider, "Coder")
        let fork = profile("fork", VPNService.forkProvider, "Coder 2")
        let unrelated = profile("other", "com.example.vpn", "Other")
        let renamed = profile("fork-2", VPNService.forkProvider, "Coder")
        let occupied = profile("unrelated", nil, "Coder")

        let migration = try VPNMigrationPlan.make(services: [upstream, fork, unrelated])
        precondition(migration.remove == ["upstream", "fork"])

        let firstInstall = try VPNMigrationPlan.make(services: [upstream, unrelated])
        precondition(firstInstall.remove == ["upstream"])

        let alreadyMigrated = try VPNMigrationPlan.make(services: [unrelated])
        precondition(alreadyMigrated.remove.isEmpty)

        let retry = try VPNMigrationPlan.make(services: [fork, unrelated])
        precondition(retry.remove == ["fork"])

        let collision = try VPNMigrationPlan.make(services: [fork, occupied])
        precondition(collision.remove == ["fork"])

        let multiple = try VPNMigrationPlan.make(services: [fork, renamed, unrelated])
        precondition(multiple.remove == ["fork", "fork-2"])

        let activeUpstream = profile("upstream", VPNService.upstreamProvider, "Coder", disconnected: false)
        let activeFork = profile("fork", VPNService.forkProvider, "Coder 2", disconnected: false)
        for services in [[activeUpstream, fork], [upstream, activeFork]] {
            do {
                _ = try VPNMigrationPlan.make(services: services)
                fatalError("Expected a connected VPN to prevent migration")
            } catch is VPNMigrationError {
                // Expected: the caller has to wait for disconnection.
            }
        }
        print("VPN profile migration tests passed.")
    }
}
