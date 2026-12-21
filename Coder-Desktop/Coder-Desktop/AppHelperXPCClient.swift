import Foundation
import NetworkExtension
import os
import VPNLib

/// This is the client for the app to communicate with the privileged helper.
@objc final class HelperXPCClient: NSObject, @unchecked Sendable {
    private var svc: CoderVPNService
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "HelperXPCClient")
    private var connection: NSXPCConnection?
    private let connectionLock = NSLock()

    init(vpn: CoderVPNService) {
        svc = vpn
        super.init()
    }

    func connect() -> NSXPCConnection {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        if let connection {
            return connection
        }

        let connection = NSXPCConnection(
            machServiceName: helperAppMachServiceName,
            options: .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(with: HelperAppXPCInterface.self)
        connection.exportedInterface = NSXPCInterface(with: AppXPCInterface.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [weak self, weak connection] in
            guard let self, let connection else { return }
            logger.error("XPC connection invalidated")
            connectionEnded(connection)
        }
        connection.interruptionHandler = { [weak self, weak connection] in
            guard let self, let connection else { return }
            logger.error("XPC connection interrupted")
            connectionEnded(connection)
        }
        logger.info("connecting to \(helperAppMachServiceName)")
        connection.setCodeSigningRequirement(Validator.xpcPeerRequirement)
        self.connection = connection
        connection.resume()
        return connection
    }

    private func connectionEnded(_ ended: NSXPCConnection) {
        let wasCurrent = connectionLock.withLock {
            guard connection === ended else { return false }
            connection = nil
            return true
        }
        guard wasCurrent else { return }
        ended.invalidate()
        Task { @MainActor in
            if self.svc.usesHeadlessConnection {
                self.svc.headlessConnectionLost()
            } else {
                _ = self.connect()
            }
        }
    }

    /// Establishes a connection to the Helper, so it can send messages back.
    func ping() async throws {
        let conn = connect()
        return try await withCheckedThrowingContinuation { continuation in
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ err in
                self.logger.error("failed to connect to HelperXPC \(err.localizedDescription, privacy: .public)")
                continuation.resume(throwing: err)
            }) as? HelperAppXPCInterface else {
                self.logger.error("failed to get proxy for HelperXPC")
                continuation.resume(throwing: XPCError.wrongProxyType)
                return
            }
            proxy.ping {
                self.logger.info("Connected to Helper over XPC")
                continuation.resume()
            }
        }
    }

    func getPeerState() async throws {
        let conn = connect()
        return try await withCheckedThrowingContinuation { continuation in
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ err in
                self.logger.error("failed to connect to HelperXPC \(err.localizedDescription, privacy: .public)")
                continuation.resume(throwing: err)
            }) as? HelperAppXPCInterface else {
                self.logger.error("failed to get proxy for HelperXPC")
                continuation.resume(throwing: XPCError.wrongProxyType)
                return
            }
            proxy.getPeerState { data in
                Task { @MainActor in
                    self.svc.onExtensionPeerState(data)
                }
                continuation.resume()
            }
        }
    }

    func startHeadless(sessionID: String, accessURL: URL, token: String, headers: Data?) async throws {
        let conn = connect()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ continuation.resume(throwing: $0) })
                as? HelperAppXPCInterface
            else {
                continuation.resume(throwing: XPCError.wrongProxyType)
                return
            }
            proxy.startHeadless(sessionID: sessionID, accessURL: accessURL, token: token, headers: headers) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func stopHeadless() async throws {
        let conn = connect()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ continuation.resume(throwing: $0) })
                as? HelperAppXPCInterface
            else {
                continuation.resume(throwing: XPCError.wrongProxyType)
                return
            }
            proxy.stopHeadless { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }
}

/// These methods are called by the Helper over XPC
extension HelperXPCClient: AppXPCInterface {
    func onHeadlessDisconnected(sessionID: String, error: String?, reply: @escaping () -> Void) {
        let reply = CompletionWrapper(reply)
        Task { @MainActor in
            svc.headlessConnectionLost(sessionID: sessionID, message: error)
            reply()
        }
    }

    func onPeerUpdate(_ diff: Data, reply: @escaping () -> Void) {
        let reply = CompletionWrapper(reply)
        Task { @MainActor in
            svc.onExtensionPeerUpdate(diff)
            reply()
        }
    }

    func onProgress(stage: ProgressStage, downloadProgress: DownloadProgress?, reply: @escaping () -> Void) {
        let reply = CompletionWrapper(reply)
        Task { @MainActor in
            svc.onProgress(stage: stage, downloadProgress: downloadProgress)
            reply()
        }
    }
}
