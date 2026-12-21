import VPNLib
import VPNProto

struct ManagerCallbacks: Sendable {
    var applySettings: @Sendable (Vpn_NetworkSettingsRequest) async throws -> Void
    var peerUpdate: @Sendable (Vpn_PeerUpdate) async -> Void
    var progress: @Sendable (ProgressStage, DownloadProgress?) -> Void
    var ended: @Sendable (String?) async -> Void
    var isCancelled: @Sendable () async -> Bool = { false }

    static let networkExtension = ManagerCallbacks(
        applySettings: { try await NEXPCServerDelegate.applyTunnelNetworkSettings(diff: $0) },
        peerUpdate: { try? await appXPCServerDelegate.onPeerUpdate(update: $0) },
        progress: { stage, progress in
            Task { try? await appXPCServerDelegate.onProgress(stage: stage, downloadProgress: progress) }
        },
        ended: { message in
            try? await NEXPCServerDelegate.cancelProvider(error: message.map {
                makeNSError(suffix: "Manager", desc: $0)
            })
        }
    )
}

extension Manager {
    func abort() async {
        readLoop?.cancel()
        try? await tunnelDaemon.close()
        await speaker.shutdownRPCs()
    }
}
