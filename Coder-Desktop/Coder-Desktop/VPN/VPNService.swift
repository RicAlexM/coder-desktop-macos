import NetworkExtension
import os
import SwiftUI
import VPNLib

@MainActor
protocol VPNService: ObservableObject {
    var state: VPNServiceState { get }
    var menuState: VPNMenuState { get }
    var progress: VPNProgress { get }
    func start() async
    func stop() async
    func configureTunnelProviderProtocol(proto: NETunnelProviderProtocol?)
    var systemVPNState: VPNServiceState { get }
    func startSystemVPN() async
    func stopSystemVPN() async
    var sshConfigurationError: String? { get }
}

extension VPNService {
    var sshConfigurationError: String? { nil }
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
    let accountTransport = AccountTransport()
    var catalogTask: Task<Void, Never>?
    var accountConfiguration: NETunnelProviderProtocol?
    var accountGeneration = UUID()
    var accountTask: Task<Void, Never>?
    private var accountServiceReady = false
    var onAccountStateChanged: ((VPNServiceState) -> Void)?
    @Published var sshConfigurationError: String?
    @Published var state: VPNServiceState = .disabled {
        didSet { onAccountStateChanged?(state) }
    }

    @Published var systemVPNRequested = false
    private var startSystemVPNWhenSignedIn = false
    var tunnelStartCheck: Task<Void, Never>?
    @Published var tunnelState: VPNServiceState = .disabled {
        didSet {
            if tunnelState != .connecting {
                tunnelStartCheck?.cancel()
                tunnelStartCheck = nil
            }
            if tunnelState == .connecting {
                progress = .init(stage: .initial, downloadProgress: nil)
            }
            if case let .failed(tunnelError) = tunnelState, tunnelState != oldValue {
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

    var systemVPNState: VPNServiceState {
        if configurationInProgress, systemVPNRequested { return .configuring }
        if tunnelState == .disconnecting { return .disconnecting }
        guard systemVPNRequested else { return .disabled }
        if sysExtnState == .uninstalled { return .configuring }
        guard sysExtnState == .installed else {
            return .failed(.systemExtensionError(sysExtnState))
        }
        guard neState == .enabled || neState == .disabled else {
            return .failed(.networkExtensionError(neState))
        }
        return tunnelState
    }

    @Published private(set) var progress: VPNProgress = .init(stage: .initial, downloadProgress: nil)

    @Published var menuState: VPNMenuState = .init()

    var onStart: (() -> Void)?
    var onAccountConnected: ((URL, UUID) async -> Void)?
    var onAccountDisconnected: (() async -> Void)?
    private var configurationTask: Task<Void, Never>?
    @Published private(set) var configurationInProgress = false
    var onFailure: ((VPNServiceError) -> Void)?

    /// systemExtnDelegate holds a reference to the SystemExtensionDelegate so that it doesn't get
    /// garbage collected while the OSSystemExtensionRequest is in flight, since the OS framework
    /// only stores a weak reference to the delegate.
    var systemExtnDelegate: SystemExtensionDelegate<CoderVPNService>?

    override init() {
        super.init()
    }

    func activateConnections(proto: NETunnelProviderProtocol?, startVPNOnLaunch: Bool) {
        accountServiceReady = true
        startSystemVPNWhenSignedIn = startVPNOnLaunch
        accountConfiguration = proto
        scheduleAccountConnection(connect: proto != nil)
        if let proto { restoreOrStartSystemVPN(proto: proto) }
    }

    func start() async {
        guard accountConfiguration != nil, state.canBeStarted else { return }
        scheduleAccountConnection(connect: true)
        await accountTask?.value
    }

    func stop() async {
        scheduleAccountConnection(connect: false)
        await accountTask?.value
    }

    func startSystemVPN() async {
        guard let proto = accountConfiguration, tunnelState != .connected, tunnelState != .connecting
        else { return }
        systemVPNRequested = true
        if sysExtnState != .installed {
            if sysExtnState != .needsUserApproval { installSystemExtension() }
            return
        }
        enqueueConfiguration { [self] in
            guard systemVPNRequested, matchesAccount(proto),
                  tunnelState != .connected, tunnelState != .connecting else { return }
            await configureNetworkExtension(proto: proto)
            guard systemVPNRequested, matchesAccount(proto), neState == .disabled else { return }
            await startTunnel(proto: proto)
        }
    }

    func stopSystemVPN() async {
        systemVPNRequested = false
        startSystemVPNWhenSignedIn = false
        if neState == .awaitingConsoleSession {
            neState = .unconfigured
            return
        }
        guard let proto = accountConfiguration else { return }
        enqueueConfiguration { [self] in
            await stopTunnel(proto: proto)
        }
        await configurationTask?.value
    }

    private func restoreOrStartSystemVPN(proto: NETunnelProviderProtocol) {
        if startSystemVPNWhenSignedIn {
            startSystemVPNWhenSignedIn = false
            Task { await startSystemVPN() }
        } else {
            enqueueConfiguration { [self] in
                guard matchesAccount(proto) else { return }
                await restoreNetworkExtensionConfig(proto: proto)
            }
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

    func matchesAccount(_ proto: NETunnelProviderProtocol) -> Bool {
        VPNProfileMigration.canReuse(saved: accountConfiguration, requested: proto)
    }

    func configureTunnelProviderProtocol(proto: NETunnelProviderProtocol?) {
        let previous = accountConfiguration
        let unchanged = proto.map(matchesAccount) ?? (previous == nil)
        guard !unchanged else { return }
        accountConfiguration = proto
        guard accountServiceReady else { return }
        scheduleAccountConnection(connect: proto != nil)
        if let previous {
            let oldToken = previous.providerConfiguration?["token"] as? String
            let newToken = proto?.providerConfiguration?["token"] as? String
            let sameLogin = proto?.serverAddress == previous.serverAddress && newToken == oldToken
            let restartVPN = systemVPNRequested && sameLogin
            systemVPNRequested = false
            enqueueConfiguration { [self] in
                await retireSystemVPN(proto: previous)
                if restartVPN, let proto, matchesAccount(proto) {
                    systemVPNRequested = true
                    guard sysExtnState == .installed else {
                        installSystemExtension()
                        return
                    }
                    await configureNetworkExtension(proto: proto)
                    guard systemVPNRequested, matchesAccount(proto), neState == .disabled else { return }
                    await startTunnel(proto: proto)
                }
            }
        } else if let proto {
            restoreOrStartSystemVPN(proto: proto)
        }
    }

    /// The VPN helper still establishes the system tunnel, but the menu always
    /// uses the authenticated account catalog. Shared VPN peer updates cannot
    /// replace the signed-in user's workspace list.
    func onExtensionPeerUpdate(_: Data) {}

    func onExtensionPeerState(_: Data?) {}

    func onProgress(stage: ProgressStage, downloadProgress: DownloadProgress?) {
        progress = .init(stage: stage, downloadProgress: downloadProgress)
    }
}

extension CoderVPNService {
    func vpnDidUpdate(_ connection: NETunnelProviderSession) {
        guard let proto = connection.manager.protocolConfiguration as? NETunnelProviderProtocol,
              matchesAccount(proto)
        else { return }
        switch connection.status {
        case .disconnected:
            systemVPNDidDisconnect(connection)
        case .connecting, .reasserting:
            guard tunnelState != .disconnecting else { return }
            if tunnelState != .connecting { Task.detached { try? await self.xpc.ping() } }
            systemVPNRequested = true
            sysExtnState = .installed
            neState = .enabled
            tunnelState = .connecting
        case .connected:
            guard tunnelState != .disconnecting else { return }
            systemVPNRequested = true
            sysExtnState = .installed
            neState = .enabled
            tunnelState = .connected
        case .disconnecting:
            tunnelState = .disconnecting
        case .invalid:
            Task { await checkInvalidVPNConfiguration() }
        @unknown default:
            tunnelState = .disabled
        }
    }

    func systemVPNDidDisconnect(_ connection: NEVPNConnection) {
        // Loading or saving an idle profile can report .disconnected before
        // startVPNTunnel. Only a running or starting tunnel can disconnect.
        if systemVPNRequested, tunnelState.canBeStarted { return }

        let generation = accountGeneration
        let wasRequested = systemVPNRequested
        systemVPNRequested = false
        tunnelState = .disabled
        guard wasRequested else { return }
        connection.fetchLastDisconnectError { err in
            Task { @MainActor in
                guard !self.systemVPNRequested, self.accountGeneration == generation, let err else { return }
                self.systemVPNRequested = true
                self.tunnelState = .failed(.internalError(err.localizedDescription))
            }
        }
    }
}
