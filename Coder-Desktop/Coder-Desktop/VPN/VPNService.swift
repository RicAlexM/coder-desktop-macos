import NetworkExtension
import os
import SwiftUI
import VPNLib
import VPNProto

@MainActor
protocol VPNService: ObservableObject {
    var state: VPNServiceState { get }
    var menuState: VPNMenuState { get }
    var progress: VPNProgress { get }
    func start() async
    func stop() async
    func configureTunnelProviderProtocol(proto: NETunnelProviderProtocol?)
    var startWhenReady: Bool { get set }
    var usesHeadlessConnection: Bool { get }
}

extension VPNService {
    var usesHeadlessConnection: Bool { false }
}

enum CoderConnectionMode: String, CaseIterable, Identifiable {
    case automatic
    case systemVPN
    case headless

    static let preferenceKey = "CoderConnectionMode"
    var id: Self { self }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .systemVPN: "macOS VPN"
        case .headless: "Headless"
        }
    }

    func usesHeadless(backgroundSession: Bool) -> Bool {
        self == .headless || (self == .automatic && backgroundSession)
    }
}

enum VPNServiceState: Equatable {
    case disabled
    case configuring
    case connecting
    case disconnecting
    case connected
    case failed(VPNServiceError)

    var canBeStarted: Bool {
        switch self {
        // A tunnel failure should not prevent a reconnect attempt
        case .disabled, .failed:
            true
        default:
            false
        }
    }
}

enum VPNServiceError: Error, Equatable {
    case internalError(String)
    case systemExtensionError(SystemExtensionState)
    case networkExtensionError(NetworkExtensionState)

    var description: String {
        switch self {
        case let .internalError(description):
            "Internal Error: \(description)"
        case let .systemExtensionError(state):
            "SystemExtensionError: \(state.description)"
        case let .networkExtensionError(state):
            "NetworkExtensionError: \(state.description)"
        }
    }

    var localizedDescription: String { description }
}

@MainActor
final class CoderVPNService: NSObject, VPNService {
    var logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "vpn")
    lazy var xpc: HelperXPCClient = .init(vpn: self)
    let usesHeadlessConnection: Bool
    private var headlessConfiguration: NETunnelProviderProtocol?
    private var headlessGeneration = UUID()
    var onHeadlessStateChanged: ((VPNServiceState) -> Void)?

    @Published private(set) var tunnelState: VPNServiceState = .disabled {
        didSet {
            if usesHeadlessConnection { onHeadlessStateChanged?(tunnelState) }
            if tunnelState == .connecting {
                progress = .init(stage: .initial, downloadProgress: nil)
            }
            if case let .failed(tunnelError) = tunnelState, tunnelState != oldValue,
               tunnelError != .networkExtensionError(.unconfigured)
            {
                onFailure?(tunnelError)
            }
        }
    }

    @Published var sysExtnState: SystemExtensionState = .uninstalled {
        didSet {
            if case .failed = sysExtnState, sysExtnState != oldValue {
                onFailure?(.systemExtensionError(sysExtnState))
            }
        }
    }

    @Published var neState: NetworkExtensionState = .unconfigured {
        didSet {
            if case .failed = neState, neState != oldValue {
                onFailure?(.networkExtensionError(neState))
            }
        }
    }

    var state: VPNServiceState {
        if usesHeadlessConnection {
            if configurationInProgress { return .configuring }
            if startWhenReady, headlessConfiguration != nil, tunnelState.canBeStarted {
                startWhenReady = false
                Task { await start() }
            }
            return tunnelState
        }
        guard sysExtnState == .installed else {
            return .failed(.systemExtensionError(sysExtnState))
        }
        if configurationInProgress { return .configuring }
        guard neState == .enabled || neState == .disabled else {
            return .failed(.networkExtensionError(neState))
        }
        if startWhenReady, tunnelState.canBeStarted {
            startWhenReady = false
            Task { await start() }
        }
        return tunnelState
    }

    @Published private(set) var progress: VPNProgress = .init(stage: .initial, downloadProgress: nil)

    @Published private(set) var menuState: VPNMenuState = .init()

    // Whether the VPN should start as soon as possible
    var startWhenReady: Bool = false
    var onStart: (() -> Void)?
    var onSystemExtensionInstalled: (() -> Void)?
    private var configurationTask: Task<Void, Never>?
    @Published private(set) var configurationInProgress = false
    var onFailure: ((VPNServiceError) -> Void)?

    /// systemExtnDelegate holds a reference to the SystemExtensionDelegate so that it doesn't get
    /// garbage collected while the OSSystemExtensionRequest is in flight, since the OS framework
    /// only stores a weak reference to the delegate.
    var systemExtnDelegate: SystemExtensionDelegate<CoderVPNService>?

    var serverAddress: String?

    override init() {
        let mode = CoderConnectionMode(rawValue: UserDefaults.standard.string(
            forKey: CoderConnectionMode.preferenceKey
        ) ?? "") ?? .automatic
        usesHeadlessConnection = mode.usesHeadless(backgroundSession: VPNProfileMigration.awaitingConsoleSession)
        super.init()
    }

    func start() async {
        if configurationInProgress {
            startWhenReady = true
            return
        }
        switch tunnelState {
        case .disabled, .failed:
            break
        default:
            return
        }

        menuState.clear()
        if usesHeadlessConnection {
            await startHeadless()
            return
        }
        await startTunnel()
        logger.debug("network extension enabled")
    }

    func stop() async {
        if usesHeadlessConnection {
            await stopHeadless()
            return
        }
        guard tunnelState == .connected else { return }
        await stopTunnel()
        logger.info("network extension stopped")
    }

    func restoreNetworkExtensionConfiguration(proto: NETunnelProviderProtocol?) {
        enqueueConfiguration {
            await self.restoreNetworkExtensionConfig(proto: proto)
        }
    }

    private func enqueueConfiguration(_ operation: @escaping @MainActor () async -> Void) {
        let previous = configurationTask
        configurationTask = Task {
            await previous?.value
            configurationInProgress = true
            defer { configurationInProgress = false }
            await operation()
        }
    }

    func configureTunnelProviderProtocol(proto: NETunnelProviderProtocol?) {
        if usesHeadlessConnection {
            let previous = headlessConfiguration
            headlessConfiguration = proto
            serverAddress = proto?.serverAddress
            if proto == nil { startWhenReady = false }
            if previous != nil, proto.map({ VPNProfileMigration.canReuse(saved: previous, requested: $0) }) != true {
                enqueueConfiguration { await self.stopHeadless() }
            }
            if startWhenReady, proto != nil, tunnelState.canBeStarted {
                startWhenReady = false
                Task { await start() }
            }
            objectWillChange.send()
            return
        }
        // Startup restoration will use the latest saved sign-in once activation completes.
        guard proto == nil || sysExtnState == .installed else { return }
        enqueueConfiguration { [self] in
            if let proto {
                serverAddress = proto.serverAddress
                await configureNetworkExtension(proto: proto)
                // this just configures the VPN, it doesn't enable it
                tunnelState = .disabled
            } else {
                do throws(VPNServiceError) {
                    try await removeNetworkExtension()
                    neState = .unconfigured
                    tunnelState = .disabled
                } catch {
                    logger.error("failed to remove configuration: \(error)")
                    neState = .failed("Failed to remove configuration: \(error.description)")
                }
            }
        }
    }

    private func startHeadless() async {
        guard let proto = headlessConfiguration,
              let address = proto.serverAddress, let url = URL(string: address),
              let token = proto.providerConfiguration?["token"] as? String
        else {
            tunnelState = .failed(.internalError("Sign in to configure Coder Connect."))
            return
        }
        let generation = UUID()
        headlessGeneration = generation
        tunnelState = .connecting
        do {
            try await xpc.startHeadless(sessionID: generation.uuidString, accessURL: url, token: token,
                                        headers: proto.providerConfiguration?["literalHeaders"] as? Data)
            guard headlessGeneration == generation, tunnelState == .connecting else { return }
            tunnelState = .connected
            onStart?()
            try? await xpc.getPeerState()
        } catch {
            guard headlessGeneration == generation, tunnelState == .connecting else { return }
            tunnelState = .failed(.internalError(error.localizedDescription))
        }
    }

    private func stopHeadless() async {
        guard tunnelState == .connected || tunnelState == .connecting else { return }
        headlessGeneration = UUID()
        tunnelState = .disconnecting
        do {
            try await xpc.stopHeadless()
            tunnelState = .disabled
        } catch {
            tunnelState = .failed(.internalError(error.localizedDescription))
        }
        menuState.clear()
    }

    func headlessConnectionLost(sessionID: String? = nil, message: String? = nil) {
        let active = tunnelState == .connected || tunnelState == .connecting
        let current = sessionID == nil || sessionID == headlessGeneration.uuidString
        guard usesHeadlessConnection, active, current else { return }
        headlessGeneration = UUID()
        menuState.clear()
        tunnelState = .failed(.internalError(message ?? "The headless connection ended. Reconnect to continue."))
    }

    func onExtensionPeerUpdate(_ diff: Data) {
        if usesHeadlessConnection, tunnelState != .connecting, tunnelState != .connected { return }
        logger.info("network extension peer update")
        do {
            let msg = try Vpn_PeerUpdate(serializedBytes: diff)
            debugPrint(msg)
            applyPeerUpdate(with: msg)
        } catch {
            logger.error("failed to decode peer update \(error)")
        }
    }

    func onExtensionPeerState(_ data: Data?) {
        guard let data else {
            logger.error("could not retrieve peer state from network extension, it may not be running")
            return
        }
        logger.info("received network extension peer state")
        do {
            let msg = try Vpn_PeerUpdate(serializedBytes: data)
            debugPrint(msg)
            menuState.clear()
            applyPeerUpdate(with: msg)
        } catch {
            logger.error("failed to decode peer update \(error)")
        }
    }

    func onProgress(stage: ProgressStage, downloadProgress: DownloadProgress?) {
        progress = .init(stage: stage, downloadProgress: downloadProgress)
    }

    func applyPeerUpdate(with update: Vpn_PeerUpdate) {
        // Delete agents
        update.deletedAgents.forEach { menuState.deleteAgent(withId: $0.id) }
        update.deletedWorkspaces.forEach { menuState.deleteWorkspace(withId: $0.id) }
        // Upsert workspaces before agents to populate agent workspace names
        update.upsertedWorkspaces.forEach { menuState.upsertWorkspace($0) }
        update.upsertedAgents.forEach { menuState.upsertAgent($0) }
    }
}

extension CoderVPNService {
    func vpnDidUpdate(_ connection: NETunnelProviderSession) {
        switch (tunnelState, connection.status) {
        // Any -> Disconnected: Update UI w/ error if present
        case (_, .disconnected):
            connection.fetchLastDisconnectError { err in
                Task { @MainActor in
                    self.tunnelState = if let err {
                        .failed(.internalError(err.localizedDescription))
                    } else {
                        .disabled
                    }
                }
            }
        // Connecting -> Connecting: no-op
        case (.connecting, .connecting):
            break
        // Connected -> Connected: no-op
        case (.connected, .connected):
            break
        // Non-connecting -> Connecting: Establish XPC
        case (_, .connecting):
            // Detached to run ASAP
            // TODO: Switch to `Task.immediate` once stable
            Task.detached { try? await self.xpc.ping() }
            tunnelState = .connecting
        // Non-connected -> Connected:
        // - Retrieve Peers
        // - Run `onStart` closure
        case (_, .connected):
            onStart?()
            // Detached to run ASAP
            // TODO: Switch to `Task.immediate` once stable
            Task.detached { try? await self.xpc.getPeerState() }
            tunnelState = .connected
        // Any -> Reasserting
        case (_, .reasserting):
            tunnelState = .connecting
        // Any -> Disconnecting
        case (_, .disconnecting):
            tunnelState = .disconnecting
        // Any -> Invalid
        case (_, .invalid):
            // Removing/replacing a VPN can send a delayed notification from its old manager.
            // Check the currently saved profile before declaring the new configuration invalid.
            Task { await checkInvalidVPNConfiguration() }
        @unknown default:
            tunnelState = .disabled
        }
    }
}
