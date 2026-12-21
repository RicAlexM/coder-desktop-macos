import CoderSDK
import Darwin
import Foundation
import VPNLib
import VPNProto

/// A headless connection belongs to the authenticated XPC connection that started it.
/// Retain the reservation through asynchronous startup and teardown.
@MainActor
final class HeadlessSession {
    private let owner: NSXPCConnection
    private let sessionID: String
    var ownerID: ObjectIdentifier { ObjectIdentifier(owner) }
    private let tunnel: HeadlessTunnel
    private var manager: Manager?
    private var cancelled = false
    private var failureMessage: String?
    private var starting = true
    private var stopping = false

    init(owner: NSXPCConnection, sessionID: String) throws {
        self.owner = owner
        self.sessionID = sessionID
        tunnel = try HeadlessTunnel()
    }

    static func isAdministrator(_ uid: uid_t) -> Bool {
        guard uid != 0, let user = getpwuid(uid) else { return false }
        var count: Int32 = 128
        var groups = [gid_t](repeating: 0, count: Int(count))
        guard getgrouplist(user.pointee.pw_name, Int32(bitPattern: user.pointee.pw_gid), &groups, &count) >= 0
        else { return false }
        return groups.prefix(Int(count)).contains(80) // macOS's local admin group
    }

    func start(accessURL: URL, token: String, headers: Data?) async throws {
        let callbacks = ManagerCallbacks(
            applySettings: { [weak self, tunnel] diff in
                do {
                    try await tunnel.apply(diff)
                } catch {
                    Task { await self?.stop(message: error.localizedDescription) }
                    throw error
                }
            },
            peerUpdate: { [weak self] update in await self?.sendPeerUpdate(update) },
            progress: { [weak self] stage, progress in
                Task { @MainActor in self?.sendProgress(stage, progress) }
            },
            ended: { [weak self] message in await self?.stop(message: message ?? "Coder stopped unexpectedly.") },
            isCancelled: { [weak self] in await self?.cancelled ?? true }
        )
        do {
            let manager = try await Manager(
                cfg: .init(
                    apiToken: token,
                    serverUrl: accessURL,
                    tunFd: tunnel.file.fileDescriptor,
                    literalHeaders: headers.map { try JSONDecoder().decode([HTTPHeader].self, from: $0) } ?? [],
                    dangerousDisableSignatureValidation: false
                ),
                callbacks: callbacks
            )
            self.manager = manager
            guard !cancelled else { throw CancellationError() }
            try await manager.startVPN()
            // The Coder daemon may answer the start RPC before its first route update.
            for _ in 0 ..< 100 {
                if cancelled { break }
                if await tunnel.isReady { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard !cancelled else { throw CancellationError() }
            guard await tunnel.isReady else {
                throw makeNSError(suffix: "Headless", desc: "Coder did not configure its workspace route.")
            }
            globalManager = manager
            starting = false
        } catch {
            starting = false
            await stop(message: nil)
            if let failureMessage {
                throw makeNSError(suffix: "Headless", desc: failureMessage)
            }
            throw error
        }
    }

    func stop(message: String? = nil) async {
        cancelled = true
        if let message, failureMessage == nil { failureMessage = message }
        guard !stopping else { return }
        if starting, manager == nil {
            // Manager may still be downloading or spawning with our descriptor.
            // The startup reservation stays in place until it observes cancellation.
            return
        }
        stopping = true
        if let manager { await manager.abort() }
        await tunnel.close()
        globalManager = nil
        if !starting, headlessSession === self {
            headlessSession = nil
        }
        if let message {
            proxy?.onHeadlessDisconnected(sessionID: sessionID, error: message) {}
        }
        stopping = false
    }

    private var proxy: AppXPCInterface? {
        owner.remoteObjectProxyWithErrorHandler { _ in } as? AppXPCInterface
    }

    private func sendPeerUpdate(_ update: Vpn_PeerUpdate) {
        guard !cancelled, let bytes = try? update.serializedData() else { return }
        proxy?.onPeerUpdate(bytes) {}
    }

    private func sendProgress(_ stage: ProgressStage, _ progress: DownloadProgress?) {
        guard !cancelled else { return }
        proxy?.onProgress(stage: stage, downloadProgress: progress) {}
    }
}
