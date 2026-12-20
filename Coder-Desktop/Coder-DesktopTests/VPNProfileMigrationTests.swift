@testable import Coder_Desktop
import NetworkExtension
import Testing

struct VPNProfileMigrationTests {
    @Test
    func refreshesOnlyAnUnmarkedOrOlderReleaseProfile() {
        let requested = NETunnelProviderProtocol()
        requested.providerConfiguration = ["token": "test-token", "other-setting": true]
        let old = NETunnelProviderProtocol()
        old.providerConfiguration = ["token": "test-token"]

        VPNProfileMigration.markReleaseProfile(requested, released: true)

        #expect(VPNProfileMigration.requiresReplacement(saved: old, requested: requested))
        #expect(VPNProfileMigration.requiresReplacement(saved: nil, requested: requested))
        #expect(!VPNProfileMigration.requiresReplacement(saved: requested, requested: requested))
        #expect(requested.providerConfiguration?["token"] as? String == "test-token")
        #expect(requested.providerConfiguration?["other-setting"] as? Bool == true)
        #expect(!VPNProfileMigration.acceptsNotifications(old, released: true))
        #expect(VPNProfileMigration.acceptsNotifications(requested, released: true))

        old.providerConfiguration?[VPNProfileMigration.identityKey] = "developer-id-v0"
        #expect(VPNProfileMigration.requiresReplacement(saved: old, requested: requested))
    }

    @Test
    func developmentProfileRetainsTheExistingBehavior() {
        let development = NETunnelProviderProtocol()
        development.providerConfiguration = ["token": "test-token"]
        VPNProfileMigration.markReleaseProfile(development, released: false)
        #expect(!VPNProfileMigration.requiresReplacement(saved: nil, requested: development))
        #expect(VPNProfileMigration.acceptsNotifications(development, released: false))
    }
}
