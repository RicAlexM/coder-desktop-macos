import NetworkExtension
import os
import Security

enum NetworkExtensionState: Equatable {
    case unconfigured
    case awaitingConsoleSession
    case disabled
    case enabled
    case failed(String)

    var description: String {
        switch self {
        case .unconfigured:
            "NetworkExtension not configured, try logging in again"
        case .awaitingConsoleSession:
            "Initial VPN approval requires the active macOS login session"
        case .enabled:
            "NetworkExtension tunnel enabled"
        case .disabled:
            "NetworkExtension tunnel disabled"
        case let .failed(error):
            "NetworkExtension: \(error)"
        }
    }
}

/// An actor that handles configuring, enabling, and disabling the VPN tunnel via the
/// NetworkExtension APIs.
extension CoderVPNService {
    /// Restore the saved configuration only after macOS has registered the current extension.
    func restoreNetworkExtensionConfig(proto: NETunnelProviderProtocol?) async {
        do {
            let tm = try await getTunnelManager()
            if let proto, !tm.isEnabled || tm.connection.status == .invalid ||
                VPNProfileMigration.requiresReplacement(
                    saved: tm.protocolConfiguration as? NETunnelProviderProtocol, requested: proto
                )
            {
                await configureNetworkExtension(proto: proto)
                return
            }
            neState = .disabled
            serverAddress = tm.protocolConfiguration?.serverAddress
        } catch {
            neState = .unconfigured
            if let proto {
                await configureNetworkExtension(proto: proto)
            }
        }
    }

    func configureNetworkExtension(proto: NETunnelProviderProtocol) async {
        logger.info("configuring Coder VPN profile")
        let tm: NETunnelProviderManager
        let isNewProfile: Bool
        var awaitingAuthorization = false
        var networkAuthorization: AuthorizationRef?
        defer {
            if let networkAuthorization { AuthorizationFree(networkAuthorization, .destroyRights) }
            if awaitingAuthorization { AppActivationPolicy.endVPNAuthorization() }
        }
        do {
            (tm, isNewProfile) = try await prepareNetworkManager(proto: proto)
        } catch {
            logger.error("could not prepare VPN profile: \(error.localizedDescription)")
            neState = .failed("Failed to prepare VPN configuration: \(error.localizedDescription)")
            return
        }
        if isNewProfile {
            AppActivationPolicy.beginVPNAuthorization()
            awaitingAuthorization = true
            if VPNProfileMigration.awaitingConsoleSession {
                // Ask NetworkExtension to obtain network authorization in this login session.
                // macOS still decides whether additional VPN consent is required.
                let result = AuthorizationCreate(nil, nil, [.interactionAllowed, .extendRights], &networkAuthorization)
                guard result == errAuthorizationSuccess, let networkAuthorization else {
                    logger.error("could not create a VPN authorization reference: \(result)")
                    neState = .awaitingConsoleSession
                    return
                }
                tm.setAuthorization(networkAuthorization)
                logger.info("provided a VPN authorization reference for the background login session")
            }
        }

        tm.localizedDescription = "Coder"
        tm.protocolConfiguration = proto
        tm.isEnabled = true

        logger.info("saving Coder VPN profile")
        do {
            try await tm.saveToPreferences()
            try await tm.loadFromPreferences()
            guard tm.isEnabled, ownsTunnel(tm) else {
                neState = .failed("macOS did not save or enable the Coder VPN configuration.")
                return
            }
            serverAddress = proto.serverAddress
            neState = .disabled
            logger.info("verified Coder VPN profile")
        } catch {
            // This typically fails when the user declines the permission dialog
            logger.error("save tunnel failed: \(error)")
            neState = VPNProfileMigration.awaitingConsoleSession && awaitingAuthorization
                ? .awaitingConsoleSession
                : .failed("Failed to save configuration: \(error.localizedDescription)")
        }
    }

    private func prepareNetworkManager(
        proto: NETunnelProviderProtocol
    ) async throws -> (NETunnelProviderManager, Bool) {
        let tunnels = try await NETunnelProviderManager.loadAllFromPreferences().filter(ownsTunnel)
        if tunnels.count == 1, let existing = tunnels.first,
           VPNProfileMigration.canReuse(saved: existing.protocolConfiguration as? NETunnelProviderProtocol,
                                        requested: proto)
        {
            return (existing, false)
        }
        // A changed configuration, stale signing identity or duplicate profile requires recreation.
        for tunnel in tunnels {
            try await tunnel.removeFromPreferences()
        }
        let manager = NETunnelProviderManager()
        try await manager.loadFromPreferences()
        return (manager, true)
    }

    func checkInvalidVPNConfiguration() async {
        guard !configurationInProgress, neState == .enabled || neState == .disabled else { return }
        let current = try? await getTunnelManager()
        guard !configurationInProgress, neState == .enabled || neState == .disabled else { return }
        if current?.isEnabled == true, current?.connection.status != .invalid { return }
        neState = .unconfigured
    }

    func removeNetworkExtension() async throws(VPNServiceError) {
        do {
            let tunnels = try await NETunnelProviderManager.loadAllFromPreferences()
            for tunnel in tunnels where ownsTunnel(tunnel) {
                try await tunnel.removeFromPreferences()
            }
        } catch {
            throw .internalError(error.localizedDescription)
        }
    }

    func startTunnel() async {
        let tm: NETunnelProviderManager
        do {
            tm = try await getTunnelManager()
        } catch {
            logger.error("get tunnel: \(error)")
            neState = .failed("Failed to get VPN configuration: \(error.description)")
            return
        }
        do {
            try tm.connection.startVPNTunnel()
        } catch {
            logger.error("start tunnel: \(error)")
            neState = .failed("Failed to start VPN tunnel: \(error.localizedDescription)")
            return
        }
        logger.debug("started tunnel")
        neState = .enabled
    }

    func stopTunnel() async {
        do {
            let tm = try await getTunnelManager()
            tm.connection.stopVPNTunnel()
        } catch {
            logger.error("stop tunnel: \(error)")
            neState = .failed("Failed to stop VPN tunnel: \(error.localizedDescription)")
            return
        }
        logger.debug("stopped tunnel")
        neState = .disabled
    }

    private func ownsTunnel(_ manager: NETunnelProviderManager) -> Bool {
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
            == extensionBundle.bundleIdentifier
    }

    @discardableResult
    private func getTunnelManager() async throws(VPNServiceError) -> NETunnelProviderManager {
        var tunnels: [NETunnelProviderManager] = []
        do {
            tunnels = try await NETunnelProviderManager.loadAllFromPreferences().filter(ownsTunnel)
            logger.debug("loaded \(tunnels.count) tunnel(s)")
        } catch {
            throw .internalError("couldn't load tunnels: \(error)")
        }
        if tunnels.isEmpty {
            throw .internalError("no tunnels found")
        }
        return tunnels.first!
    }
}

/// we're going to mark NETunnelProviderManager as Sendable since there are official APIs that return
/// it async.
extension NETunnelProviderManager: @unchecked @retroactive Sendable {}
