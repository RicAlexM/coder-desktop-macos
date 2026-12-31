import NetworkExtension
import os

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
    /// Observe a matching connection at launch without creating a VPN profile
    /// or requesting authorization for an account using private File Sync.
    func restoreNetworkExtensionConfig(proto: NETunnelProviderProtocol) async {
        guard let tm = try? await getTunnelManager(proto: proto), matchesAccount(proto),
              let connection = tm.connection as? NETunnelProviderSession,
              tm.isEnabled, connection.status != .invalid else { return }
        if connection.status == .connected || connection.status == .connecting || connection.status == .reasserting {
            vpnDidUpdate(connection)
        }
    }

    func configureNetworkExtension(proto: NETunnelProviderProtocol) async {
        logger.info("configuring Coder VPN profile")
        let tm: NETunnelProviderManager
        let isNewProfile: Bool
        var awaitingAuthorization = false
        defer {
            if awaitingAuthorization { AppActivationPolicy.endVPNAuthorization() }
        }
        do {
            (tm, isNewProfile) = try await prepareNetworkManager(proto: proto)
        } catch let error as VPNServiceError where error == .networkExtensionError(.awaitingConsoleSession) {
            neState = .awaitingConsoleSession
            return
        } catch {
            logger.error("could not prepare VPN profile: \(error.localizedDescription)")
            neState = .failed("Failed to prepare VPN configuration: \(error.localizedDescription)")
            return
        }
        if isNewProfile {
            AppActivationPolicy.beginVPNAuthorization()
            awaitingAuthorization = true
            if VPNProfileMigration.awaitingConsoleSession {
                neState = .awaitingConsoleSession
                return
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
        guard systemVPNRequested, matchesAccount(proto) else {
            throw VPNServiceError.internalError("The VPN configuration request was canceled.")
        }
        if let existing = tunnels.first(where: {
            VPNProfileMigration.canReuse(saved: $0.protocolConfiguration as? NETunnelProviderProtocol, requested: proto)
        }) {
            return (existing, false)
        }
        // The macOS packet tunnel is shared. Never disconnect an active VPN
        // belonging to a different Coder sign-in as a side effect of enabling it.
        guard tunnels.allSatisfy({ $0.connection.status == .disconnected || $0.connection.status == .invalid }) else {
            throw VPNServiceError.internalError("The Coder VPN is already in use by another account on this Mac.")
        }
        guard !VPNProfileMigration.awaitingConsoleSession else {
            throw VPNServiceError.networkExtensionError(.awaitingConsoleSession)
        }
        for tunnel in tunnels {
            try await tunnel.removeFromPreferences()
        }
        let manager = NETunnelProviderManager()
        try await manager.loadFromPreferences()
        return (manager, true)
    }

    func checkInvalidVPNConfiguration() async {
        guard systemVPNRequested, !configurationInProgress, let proto = accountConfiguration else { return }
        let current = try? await getTunnelManager(proto: proto)
        guard systemVPNRequested, !configurationInProgress, matchesAccount(proto) else { return }
        if current?.isEnabled == true, current?.connection.status != .invalid { return }
        neState = .unconfigured
        tunnelState = .disabled
    }

    /// Remove only the old sign-in's profile on account change or sign-out.
    func retireSystemVPN(proto: NETunnelProviderProtocol) async {
        await stopTunnel(proto: proto)
        do {
            let tunnels = try await NETunnelProviderManager.loadAllFromPreferences().filter(ownsTunnel)
            for tunnel in tunnels where VPNProfileMigration.canReuse(
                saved: tunnel.protocolConfiguration as? NETunnelProviderProtocol, requested: proto
            ) {
                try await tunnel.removeFromPreferences()
            }
        } catch {
            logger.error("failed to retire previous Coder VPN configuration: \(error.localizedDescription)")
        }
        neState = .unconfigured
        tunnelState = .disabled
    }

    func startTunnel(proto: NETunnelProviderProtocol) async {
        do {
            let tm = try await getTunnelManager(proto: proto)
            guard systemVPNRequested, matchesAccount(proto) else { return }
            if let connection = tm.connection as? NETunnelProviderSession,
               connection.status == .connected || connection.status == .connecting || connection.status == .reasserting
            {
                vpnDidUpdate(connection)
                return
            }
            tunnelState = .connecting
            try tm.connection.startVPNTunnel()
            neState = .enabled
            checkTunnelStart(proto: proto)
            logger.debug("started tunnel")
        } catch {
            logger.error("start tunnel: \(error)")
            neState = .failed("Failed to start VPN tunnel: \(error.localizedDescription)")
            tunnelState = .disabled
        }
    }

    /// macOS may reject an offline start before delivering a status change.
    /// Re-read the saved profile once. Never restart or stop a tunnel here.
    private func checkTunnelStart(proto: NETunnelProviderProtocol) {
        tunnelStartCheck?.cancel()
        let generation = accountGeneration
        tunnelStartCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self,
                  let manager = try? await getTunnelManager(proto: proto),
                  !Task.isCancelled, systemVPNRequested, tunnelState == .connecting,
                  accountGeneration == generation, matchesAccount(proto),
                  manager.connection.status == .disconnected else { return }
            systemVPNDidDisconnect(manager.connection)
        }
    }

    func stopTunnel(proto: NETunnelProviderProtocol) async {
        if let tm = try? await getTunnelManager(proto: proto),
           tm.connection.status != .disconnected, tm.connection.status != .invalid
        {
            tunnelState = .disconnecting
            tm.connection.stopVPNTunnel()
            logger.debug("stopped tunnel")
        } else {
            tunnelState = .disabled
        }
        neState = .disabled
    }

    private func ownsTunnel(_ manager: NETunnelProviderManager) -> Bool {
        (manager.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier
            == extensionBundle.bundleIdentifier
    }

    @discardableResult
    private func getTunnelManager(
        proto: NETunnelProviderProtocol
    ) async throws(VPNServiceError) -> NETunnelProviderManager {
        do {
            let tunnels = try await NETunnelProviderManager.loadAllFromPreferences().filter(ownsTunnel)
            if let matching = tunnels.first(where: {
                VPNProfileMigration.canReuse(saved: $0.protocolConfiguration as? NETunnelProviderProtocol,
                                             requested: proto)
            }) { return matching }
        } catch {
            throw .internalError("couldn't load tunnels: \(error)")
        }
        throw .internalError("No Coder VPN profile for this account.")
    }
}

/// we're going to mark NETunnelProviderManager as Sendable since there are official APIs that return
/// it async.
extension NETunnelProviderManager: @unchecked @retroactive Sendable {}
