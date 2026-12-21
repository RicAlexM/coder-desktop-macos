import Foundation
import NetworkExtension
import VPNLib
import VPNProto

extension CoderVPNService {
    /// Serialize broker shutdown and launch, so a new login cannot reuse an
    /// earlier user's socket or synchronization process.
    func scheduleAccountConnection(connect: Bool, retryDelay: Duration? = nil) {
        let generation = UUID()
        accountGeneration = generation
        catalogTask?.cancel()
        catalogTask = nil
        menuState.clear()
        if retryDelay == nil { state = connect ? .connecting : .disabled }
        let previous = accountTask
        previous?.cancel()
        accountTask = Task { [weak self] in
            await previous?.value
            guard let self, accountGeneration == generation else { return }
            await onAccountDisconnected?()
            await accountTransport.stop()
            guard connect, accountGeneration == generation else { return }
            if let retryDelay { try? await Task.sleep(for: retryDelay) }
            guard accountGeneration == generation, !Task.isCancelled else { return }
            await startAccountConnection(generation: generation)
        }
    }

    private func startAccountConnection(generation: UUID) async {
        guard let proto = accountConfiguration,
              let address = proto.serverAddress, let url = URL(string: address),
              let token = proto.providerConfiguration?["token"] as? String
        else { return }
        state = .connecting
        do {
            let literalHeaders = (proto.providerConfiguration?["literalHeaders"] as? Data)
                .flatMap { try? JSONDecoder().decode([LiteralHeader].self, from: $0) } ?? []
            let headers = literalHeaders.map { AccountTransportHeader(name: $0.name, value: $0.value) }
            let catalog = try await accountTransport.start(url: url, token: token, headers: headers)
            guard accountGeneration == generation, state == .connecting else { return }
            configureIDE(for: catalog)
            await onAccountConnected?(url, catalog.userID)
            guard accountGeneration == generation, state == .connecting else { return }
            applyAccountCatalog(catalog)
            state = .connected
            onStart?()
            catalogTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled, accountGeneration == generation {
                    do {
                        try await Task.sleep(for: .seconds(5))
                        let catalog = try await AccountTransport.catalog()
                        guard !Task.isCancelled, accountGeneration == generation else { return }
                        configureIDE(for: catalog)
                        applyAccountCatalog(catalog)
                    } catch {
                        guard !Task.isCancelled, accountGeneration == generation else { return }
                        accountConnectionLost(message: error.localizedDescription)
                        return
                    }
                }
            }
        } catch {
            guard accountGeneration == generation, state == .connecting else { return }
            accountConnectionLost(message: error.localizedDescription)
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

    private func accountConnectionLost(message: String) {
        guard accountConfiguration != nil else { return }
        state = .failed(.internalError(message))
        scheduleAccountConnection(connect: true, retryDelay: .seconds(5))
    }
}
