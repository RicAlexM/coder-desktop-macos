@testable import Coder_Desktop
import NetworkExtension
import Testing

struct VPNProfileMigrationTests {
    @Test
    func connectionBackendSelection() {
        #expect(!CoderConnectionMode.automatic.usesHeadless(backgroundSession: false))
        #expect(CoderConnectionMode.automatic.usesHeadless(backgroundSession: true))
        #expect(CoderConnectionMode.headless.usesHeadless(backgroundSession: false))
        #expect(!CoderConnectionMode.systemVPN.usesHeadless(backgroundSession: true))
    }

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
    func reusesOnlyAnUnchangedProfile() throws {
        let saved = NETunnelProviderProtocol()
        saved.providerBundleIdentifier = "dev.ricalexm.coderdesktop.VPN"
        saved.serverAddress = "https://coder.example.com"
        saved.providerConfiguration = ["token": "test-token"]
        VPNProfileMigration.markReleaseProfile(saved, released: true)
        let requested = try #require(saved.copy() as? NETunnelProviderProtocol)
        #expect(VPNProfileMigration.canReuse(saved: saved, requested: requested))
        #expect(!VPNProfileMigration.canReuse(saved: nil, requested: requested))

        requested.providerConfiguration?["token"] = "changed-token"
        #expect(!VPNProfileMigration.canReuse(saved: saved, requested: requested))
        requested.providerConfiguration = saved.providerConfiguration
        requested.serverAddress = "https://other.example.com"
        #expect(!VPNProfileMigration.canReuse(saved: saved, requested: requested))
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
