import CoreGraphics
import Foundation
import NetworkExtension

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
        !canPresentApproval(session: CGSessionCopyCurrentDictionary() as? [String: Any], userID: getuid())
    }

    /// The primary console can belong to another user while this GUI session
    /// is active on its own console. Check the session that will show the prompt.
    static func canPresentApproval(session: [String: Any]?, userID: uid_t) -> Bool {
        guard let session, let sessionUserID = session[kCGSessionUserIDKey] as? uid_t else { return false }
        return sessionUserID == userID &&
            session[kCGSessionOnConsoleKey] as? Bool == true &&
            session[kCGSessionLoginDoneKey] as? Bool == true
    }
}
