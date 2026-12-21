import CoderSDK
import Foundation
import os
import VPNLib
import VPNProto

/// This listener handles XPC connections from the Coder Desktop System Network
/// Extension (`com.coder.Coder-Desktop.VPN`).
class HelperNEXPCServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private var logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "HelperNEXPCServer")
    private var conns: [NSXPCConnection] = []

    /// Hold a reference to the tun file handle
    /// to prevent it from being closed.
    private var tunFile: FileHandle?

    override init() {
        super.init()
    }

    func listener(_: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        logger.info("new active connection")
        newConnection.exportedInterface = NSXPCInterface(with: HelperNEXPCInterface.self)
        newConnection.exportedObject = self
        newConnection.remoteObjectInterface = NSXPCInterface(with: NEXPCInterface.self)
        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            conns.removeAll { $0 == newConnection }
            logger.debug("connection invalidated")
        }
        newConnection.interruptionHandler = { [weak self] in
            guard let self else { return }
            conns.removeAll { $0 == newConnection }
            logger.debug("connection interrupted")
        }
        newConnection.setCodeSigningRequirement(helperNEPeerRequirement)
        newConnection.resume()
        conns.append(newConnection)
        return true
    }

    func cancelProvider(error: Error?) async throws {
        try await withCheckedThrowingContinuation { continuation in
            guard let proxy = conns.last?.remoteObjectProxyWithErrorHandler({ err in
                self.logger.error("failed to connect to HelperNEXPC \(err.localizedDescription, privacy: .public)")
                continuation.resume(throwing: err)
            }) as? NEXPCInterface else {
                self.logger.error("failed to get proxy for HelperNEXPCInterface")
                continuation.resume(throwing: XPCError.wrongProxyType)
                return
            }
            proxy.cancelProvider(error: error) {
                self.logger.info("provider cancelled")
                continuation.resume()
            }
        } as Void
    }

    func applyTunnelNetworkSettings(diff: Vpn_NetworkSettingsRequest) async throws {
        let bytes = try diff.serializedData()
        return try await withCheckedThrowingContinuation { continuation in
            guard let proxy = conns.last?.remoteObjectProxyWithErrorHandler({ err in
                self.logger.error("failed to connect to HelperNEXPC \(err.localizedDescription, privacy: .public)")
                continuation.resume(throwing: err)
            }) as? NEXPCInterface else {
                self.logger.error("failed to get proxy for HelperNEXPCInterface")
                continuation.resume(throwing: XPCError.wrongProxyType)
                return
            }
            proxy.applyTunnelNetworkSettings(diff: bytes) {
                self.logger.info("applied tunnel network setting")
                continuation.resume()
            }
        }
    }
}

extension HelperNEXPCServer: HelperNEXPCInterface {
    // swiftlint:disable:next function_parameter_count
    func startDaemon(
        accessURL: URL,
        token: String,
        tun: FileHandle,
        headers: Data?,
        dangerousDisableSignatureValidation: Bool,
        reply: @escaping (Error?) -> Void
    ) {
        logger.info("startDaemon called")
        let reply = CallbackWrapper(reply)
        Task { @MainActor in
            guard headlessSession == nil, globalManager == nil, !networkExtensionStarting else {
                reply(makeNSError(suffix: "Manager", desc: "A Coder connection is already running."))
                return
            }
            networkExtensionStarting = true
            defer { networkExtensionStarting = false }
            tunFile = tun
            var candidate: Manager?
            do throws(ManagerError) {
                let manager = try await Manager(
                    cfg: .init(
                        apiToken: token,
                        serverUrl: accessURL,
                        tunFd: tun.fileDescriptor,
                        literalHeaders: headers.flatMap {
                            try? JSONDecoder().decode(
                                [HTTPHeader].self,
                                from: $0
                            )
                        } ?? [],
                        dangerousDisableSignatureValidation: dangerousDisableSignatureValidation
                    )
                )
                candidate = manager
                try await manager.startVPN()
                globalManager = manager
            } catch {
                await candidate?.abort()
                tunFile = nil
                reply(makeNSError(suffix: "Manager", desc: error.description))
                return
            }
            reply(nil)
        }
    }

    func stopDaemon(reply: @escaping (Error?) -> Void) {
        logger.info("stopDaemon called")
        let reply = CallbackWrapper(reply)
        Task { @MainActor in
            guard headlessSession == nil, let manager = globalManager else {
                logger.error("stopDaemon called with nil Manager")
                reply(makeNSError(suffix: "Manager", desc: "Missing Manager"))
                return
            }
            do throws(ManagerError) {
                try await manager.stopVPN()
            } catch {
                await manager.abort()
                globalManager = nil
                tunFile = nil
                reply(makeNSError(suffix: "Manager", desc: error.description))
                return
            }
            globalManager = nil
            tunFile = nil
            reply(nil)
        }
    }
}

/// This listener handles XPC connections from the Coder Desktop App
/// (`com.coder.Coder-Desktop`).
class HelperAppXPCServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private var logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "HelperAppXPCServer")
    private var conns: [NSXPCConnection] = []
    private let connectionLock = NSLock()
    private var headlessClients: Set<ObjectIdentifier> = []

    private var nativeConnection: NSXPCConnection? {
        connectionLock.withLock { conns.last { !headlessClients.contains(ObjectIdentifier($0)) } }
    }

    private func removeConnection(_ connection: NSXPCConnection) {
        connectionLock.withLock {
            conns.removeAll { $0 === connection }
            _ = headlessClients.remove(ObjectIdentifier(connection))
        }
    }

    override init() {
        super.init()
    }

    func listener(_: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        logger.info("new app connection")
        newConnection.exportedInterface = NSXPCInterface(with: HelperAppXPCInterface.self)
        newConnection.exportedObject = self
        newConnection.remoteObjectInterface = NSXPCInterface(with: AppXPCInterface.self)
        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            let callerID = ObjectIdentifier(newConnection)
            removeConnection(newConnection)
            logger.debug("app connection invalidated")
            Task { @MainActor in
                if let session = headlessSession, session.ownerID == callerID { await session.stop() }
            }
        }
        newConnection.interruptionHandler = { [weak self] in
            guard let self else { return }
            let callerID = ObjectIdentifier(newConnection)
            removeConnection(newConnection)
            Task { @MainActor in
                if let session = headlessSession, session.ownerID == callerID { await session.stop() }
            }
        }
        newConnection.setCodeSigningRequirement(helperAppPeerRequirement)
        connectionLock.withLock { conns.append(newConnection) }
        newConnection.resume()
        return true
    }

    func onPeerUpdate(update: Vpn_PeerUpdate) async throws {
        let bytes = try update.serializedData()
        return try await withCheckedThrowingContinuation { continuation in
            guard let proxy = nativeConnection?.remoteObjectProxyWithErrorHandler({ err in
                self.logger.error("failed to connect to HelperAppXPC \(err.localizedDescription, privacy: .public)")
                continuation.resume(throwing: err)
            }) as? AppXPCInterface else {
                self.logger.error("failed to get proxy for HelperAppXPCInterface")
                continuation.resume(throwing: XPCError.wrongProxyType)
                return
            }
            proxy.onPeerUpdate(bytes) {
                self.logger.info("sent peer update")
                continuation.resume()
            }
        }
    }

    func onProgress(stage: ProgressStage, downloadProgress: DownloadProgress?) async throws {
        try await withCheckedThrowingContinuation { continuation in
            guard let proxy = nativeConnection?.remoteObjectProxyWithErrorHandler({ err in
                self.logger.error("failed to connect to HelperAppXPC \(err.localizedDescription, privacy: .public)")
                continuation.resume(throwing: err)
            }) as? AppXPCInterface else {
                self.logger.error("failed to get proxy for HelperAppXPCInterface")
                continuation.resume(throwing: XPCError.wrongProxyType)
                return
            }
            proxy.onProgress(stage: stage, downloadProgress: downloadProgress) {
                self.logger.info("sent progress update")
                continuation.resume()
            }
        } as Void
    }
}

extension HelperAppXPCServer: HelperAppXPCInterface {
    func getPeerState(with reply: @escaping (Data?) -> Void) {
        logger.info("getPeerState called")
        let reply = CallbackWrapper(reply)
        let callerID = NSXPCConnection.current().map(ObjectIdentifier.init)
        Task { @MainActor in
            if let session = headlessSession, session.ownerID != callerID {
                reply(nil)
                return
            }
            if headlessSession == nil, let callerID,
               connectionLock.withLock({ headlessClients.contains(callerID) })
            {
                reply(nil)
                return
            }
            let data = try? await globalManager?.getPeerState().serializedData()
            reply(data)
        }
    }

    func ping(reply: @escaping () -> Void) {
        reply()
    }

    func startHeadless(sessionID: String, accessURL: URL, token: String, headers: Data?,
                       reply: @escaping (Error?) -> Void)
    {
        let reply = CallbackWrapper(reply)
        guard let caller = NSXPCConnection.current() else {
            reply(makeNSError(suffix: "Headless", desc: "Missing authenticated application connection."))
            return
        }
        let callerID = ObjectIdentifier(caller)
        connectionLock.withLock { _ = headlessClients.insert(callerID) }
        Task { @MainActor in
            guard let caller = connectionLock.withLock({ conns.first { ObjectIdentifier($0) == callerID } }) else {
                reply(makeNSError(suffix: "Headless", desc: "The application connection has closed."))
                return
            }
            guard HeadlessSession.isAdministrator(caller.effectiveUserIdentifier) else {
                reply(makeNSError(suffix: "Headless",
                                  desc: "Headless connections require a macOS administrator account."))
                return
            }
            guard headlessSession == nil, globalManager == nil, !networkExtensionStarting else {
                reply(makeNSError(suffix: "Headless", desc: "A Coder connection is already running on this Mac."))
                return
            }
            do {
                let session = try HeadlessSession(owner: caller, sessionID: sessionID)
                headlessSession = session
                try await session.start(accessURL: accessURL, token: token, headers: headers)
                reply(nil)
            } catch {
                reply(makeNSError(suffix: "Headless", desc: error.localizedDescription))
            }
        }
    }

    func stopHeadless(reply: @escaping (Error?) -> Void) {
        let reply = CallbackWrapper(reply)
        let callerID = NSXPCConnection.current().map(ObjectIdentifier.init)
        Task { @MainActor in
            if let session = headlessSession {
                guard session.ownerID == callerID else {
                    reply(makeNSError(suffix: "Headless", desc: "The Coder connection belongs to another app session."))
                    return
                }
                await session.stop()
            }
            reply(nil)
        }
    }
}
