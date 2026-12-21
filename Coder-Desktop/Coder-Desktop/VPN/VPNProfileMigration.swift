import Foundation
import NetworkExtension
import SystemConfiguration

/// A versioned marker in our own VPN profile distinguishes a configuration
/// created by the distributed app from older development-signed profiles.
enum VPNProfileMigration {
    static let identityKey = "CoderDesktopVPNProfileIdentity"
    static let releaseIdentity = "developer-id-v1"

    static var isReleaseBuild: Bool {
        Bundle.main.object(forInfoDictionaryKey: "MigrateLegacyForkSyncState") as? Bool == true
    }

    static func markReleaseProfile(_ proto: NETunnelProviderProtocol, released: Bool) {
        if released {
            proto.providerConfiguration?[identityKey] = releaseIdentity
        }
    }

    static func requiresReplacement(saved: NETunnelProviderProtocol?, requested: NETunnelProviderProtocol) -> Bool {
        guard let identity = requested.providerConfiguration?[identityKey] as? String else { return false }
        return saved?.providerConfiguration?[identityKey] as? String != identity
    }

    static func canReuse(saved: NETunnelProviderProtocol?, requested: NETunnelProviderProtocol) -> Bool {
        guard let saved, !requiresReplacement(saved: saved, requested: requested) else { return false }
        return saved.providerBundleIdentifier == requested.providerBundleIdentifier &&
            saved.serverAddress == requested.serverAddress &&
            NSDictionary(dictionary: saved.providerConfiguration ?? [:])
            .isEqual(to: requested.providerConfiguration ?? [:])
    }

    static func acceptsNotifications(_ proto: NETunnelProviderProtocol, released: Bool) -> Bool {
        !released || proto.providerConfiguration?[identityKey] as? String == releaseIdentity
    }

    static var awaitingConsoleSession: Bool {
        var consoleUserID: uid_t = 0
        guard SCDynamicStoreCopyConsoleUser(nil, &consoleUserID, nil) != nil else { return false }
        return consoleUserID != getuid()
    }
}
