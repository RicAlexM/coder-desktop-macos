import Foundation
import Testing
@testable import VPNLib

extension FileSyncDaemonTests {
    @Test
    func reclaimPreviewBlocksPausedOverlappingSession() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        let local = mutagenAlphaDirectory.appending(path: ".cache")
        let remote = mutagenBetaDirectory.appending(path: ".cache")
        let bytes = Data("disposable copy".utf8)
        try bytes.write(to: local)
        try bytes.write(to: remote)
        try await daemon.createSession(arg: .init(
            alpha: .init(path: mutagenAlphaDirectory.path(), protocolKind: .local),
            beta: .init(path: mutagenBetaDirectory.path(), protocolKind: .local),
            exclusionPatterns: ["/.cache"]
        ))
        #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            return session.endpointsConnected
        })
        let original = try #require(daemon.sessionState.first)
        let preview = try await waitForReclaimPreview(daemon, id: original.id)
        #expect(preview.items.first?.eligible == true)
        #expect(preview.blocker == nil)
        let replacement = try await daemon.prepareExclusionReplacement(
            original: original, patterns: ["/.cache", "/.other"], syncsVCSMetadata: false, promptCallback: nil
        )
        let blocked = try await waitForReclaimPreview(daemon, id: original.id)
        #expect(blocked.blocker?.contains("overlaps") == true)
        await #expect(throws: LocalReclaimError.self) {
            try await daemon.moveExcludedToTrash(preview: preview, paths: [".cache"])
        }
        #expect(try Data(contentsOf: local) == bytes)
        #expect(try Data(contentsOf: remote) == bytes)
        try await daemon.deleteSessions(ids: [replacement, original.id])
    }

    /// Creating the paused replacement may briefly cause the original watcher to rescan.
    private func waitForReclaimPreview(_ daemon: MutagenDaemon, id: String) async throws -> LocalReclaimPreview {
        let transient = "Use a connected, conflict-free session with active exclusion rules."
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            do {
                let preview = try await daemon.previewLocalReclaim(id: id)
                if preview.blocker != transient { return preview }
            } catch let LocalReclaimError.configuration(message) where message == transient {
                // Wait for Mutagen to return to its connected watching state.
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw LocalReclaimError.configuration("The disposable sync never reached a stable reclaim preview.")
    }
}
