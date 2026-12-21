import Foundation
import NetworkExtension
import VPNLib
import VPNProto

extension CoderVPNService {
    func startAccountConnection() async {
        guard let proto = accountConfiguration,
              let address = proto.serverAddress, let url = URL(string: address),
              let token = proto.providerConfiguration?["token"] as? String
        else {
            tunnelState = .failed(.internalError("Sign in to configure Coder Connect."))
            return
        }
        let generation = UUID()
        accountGeneration = generation
        tunnelState = .connecting
        do {
            await beforeAccountConnect?()
            guard accountGeneration == generation, tunnelState == .connecting else { return }
            let literalHeaders = (proto.providerConfiguration?["literalHeaders"] as? Data)
                .flatMap { try? JSONDecoder().decode([LiteralHeader].self, from: $0) } ?? []
            let headers = literalHeaders.map { AccountTransportHeader(name: $0.name, value: $0.value) }
            let catalog = try await accountTransport.start(url: url, token: token, headers: headers)
            guard accountGeneration == generation, tunnelState == .connecting else { return }
            configureIDE(for: catalog)
            await onAccountConnected?(url, catalog.userID)
            guard accountGeneration == generation, tunnelState == .connecting else { return }
            applyAccountCatalog(catalog)
            tunnelState = .connected
            onStart?()
            catalogTask = Task {
                while !Task.isCancelled, accountGeneration == generation {
                    do {
                        try await Task.sleep(for: .seconds(5))
                        let catalog = try await AccountTransport.catalog()
                        guard !Task.isCancelled, accountGeneration == generation else { return }
                        configureIDE(for: catalog)
                        applyAccountCatalog(catalog)
                    } catch {
                        guard !Task.isCancelled, accountGeneration == generation else { return }
                        await accountTransport.stop()
                        await onAccountDisconnected?()
                        accountConnectionLost(sessionID: generation.uuidString, message: error.localizedDescription)
                        return
                    }
                }
            }
        } catch {
            guard accountGeneration == generation, tunnelState == .connecting else { return }
            await accountTransport.stop()
            tunnelState = .failed(.internalError(error.localizedDescription))
        }
    }

    private func configureIDE(for catalog: AccountWorkspaceCatalog) {
        do {
            try AccountTransportPaths.updateIDEConfiguration(hosts: catalog.hostnames, suffixes: catalog.sshDomains)
            sshConfigurationError = nil
        } catch {
            sshConfigurationError = error.localizedDescription
        }
    }

    func stopAccountConnection() async {
        guard tunnelState == .connected || tunnelState == .connecting else { return }
        accountGeneration = UUID()
        tunnelState = .disconnecting
        catalogTask?.cancel()
        catalogTask = nil
        await accountTransport.stop()
        await onAccountDisconnected?()
        tunnelState = .disabled
        menuState.clear()
    }

    private func applyAccountCatalog(_ catalog: AccountWorkspaceCatalog) {
        var updated = VPNMenuState()
        for workspace in catalog.workspaces {
            let status: Vpn_Workspace.Status = switch workspace.status {
            case "running": .running
            case "stopped": .stopped
            case "starting": .starting
            case "stopping": .stopping
            case "pending": .pending
            default: .unknown
            }
            updated.workspaces[workspace.id] = Workspace(id: workspace.id, name: workspace.name, buildStatus: status)
            guard status == .running else { continue }
            for agent in workspace.agents {
                guard let host = agent.hosts.first else { continue }
                let status: AgentStatus = agent.status == "connected" ? .available : .connecting
                updated.agents[agent.id] = Agent(id: agent.id, name: agent.name, status: status, hosts: agent.hosts,
                                                 wsName: workspace.name, wsID: workspace.id, primaryHost: host)
            }
        }
        menuState = updated
    }

    func accountConnectionLost(sessionID: String? = nil, message: String? = nil) {
        let active = tunnelState == .connected || tunnelState == .connecting
        let current = sessionID == nil || sessionID == accountGeneration.uuidString
        guard usesAccountConnection, active, current else { return }
        accountGeneration = UUID()
        menuState.clear()
        tunnelState = .failed(.internalError(message ?? "The account connection ended. Reconnect to continue."))
    }
}
