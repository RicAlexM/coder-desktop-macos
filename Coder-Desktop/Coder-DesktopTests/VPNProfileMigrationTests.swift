@testable import Coder_Desktop
import CoreGraphics
import NetworkExtension
import Testing

struct VPNProfileMigrationTests {
    @Test
    func vpnApprovalUsesTheCallingSessionEvenWhenAnotherUserOwnsThePrimaryConsole() {
        let active: [String: Any] = [
            kCGSessionUserIDKey: NSNumber(value: 501),
            kCGSessionOnConsoleKey: true,
            kCGSessionLoginDoneKey: true,
        ]
        #expect(VPNProfileMigration.canPresentApproval(session: active, userID: 501))
        #expect(!VPNProfileMigration.canPresentApproval(session: active, userID: 502))
    }

    @Test
    func vpnApprovalWaitsForAnActiveLoggedInSession() {
        var session: [String: Any] = [kCGSessionUserIDKey: 501, kCGSessionOnConsoleKey: false,
                                      kCGSessionLoginDoneKey: true]
        #expect(!VPNProfileMigration.canPresentApproval(session: session, userID: 501))
        session[kCGSessionOnConsoleKey] = true
        session[kCGSessionLoginDoneKey] = false
        #expect(!VPNProfileMigration.canPresentApproval(session: session, userID: 501))
        session.removeValue(forKey: kCGSessionLoginDoneKey)
        #expect(!VPNProfileMigration.canPresentApproval(session: session, userID: 501))
        #expect(!VPNProfileMigration.canPresentApproval(session: nil, userID: 501))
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

@MainActor
struct IndependentConnectionStateTests {
    @Test
    func idleProfileNotificationsPreserveVPNApprovalAndRetry() {
        let service = CoderVPNService()
        let manager = NETunnelProviderManager()
        service.state = .connected
        service.sysExtnState = .installed
        service.systemVPNRequested = true

        service.systemVPNDidDisconnect(manager.connection)
        #expect(service.systemVPNRequested)
        #expect(service.tunnelState == .disabled)

        service.neState = .failed("Permission denied")
        service.systemVPNDidDisconnect(manager.connection)
        #expect(service.systemVPNRequested)
        #expect(service.systemVPNState == .failed(.networkExtensionError(.failed("Permission denied"))))

        service.tunnelState = .connecting
        service.systemVPNDidDisconnect(manager.connection)
        #expect(!service.systemVPNRequested)
        #expect(service.tunnelState == .disabled)
        #expect(service.state == .connected)
    }

    @Test(arguments: [VPNServiceState.connected, .disconnecting, .disabled])
    func leavingStartupCancelsThePendingStatusCheck(next: VPNServiceState) {
        let service = CoderVPNService()
        service.tunnelState = .connecting
        let check = Task<Void, Never> {}
        service.tunnelStartCheck = check
        service.tunnelState = .connecting
        #expect(!check.isCancelled)
        service.tunnelState = next
        #expect(check.isCancelled)
        #expect(service.tunnelStartCheck == nil)
    }

    @Test
    func cancelPendingApprovalKeepsTheAccountConnected() async {
        let service = CoderVPNService()
        service.state = .connected
        service.systemVPNRequested = true
        service.sysExtnState = .installed
        service.neState = .awaitingConsoleSession
        #expect(service.systemVPNState == .failed(.networkExtensionError(.awaitingConsoleSession)))

        await service.stopSystemVPN()

        #expect(!service.systemVPNRequested)
        #expect(service.neState == .unconfigured)
        #expect(service.systemVPNState == .disabled)
        #expect(service.state == .connected)
    }

    @Test
    func vpnTransitionsDoNotChangeTheAccountConnectionOrStopFileSync() async {
        let service = CoderVPNService()
        service.state = .connected
        var disconnects = 0
        service.onAccountDisconnected = { disconnects += 1 }
        service.systemVPNRequested = true
        service.sysExtnState = .installed
        service.neState = .enabled
        service.tunnelState = .connected
        #expect(service.systemVPNState == .connected)
        #expect(service.state == .connected)

        service.tunnelState = .failed(.internalError("Test VPN failure"))
        #expect(service.systemVPNState == .failed(.internalError("Test VPN failure")))
        #expect(service.state == .connected)
        await service.stopSystemVPN()
        #expect(service.systemVPNState == .disabled)
        #expect(service.state == .connected)
        #expect(disconnects == 0)
    }
}
