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
        let preview = try await daemon.previewLocalReclaim(id: original.id)
        #expect(preview.items.first?.eligible == true)
        #expect(preview.blocker == nil)
        let replacement = try await daemon.prepareExclusionReplacement(
            original: original, patterns: ["/.cache", "/.other"], syncsVCSMetadata: false, promptCallback: nil
        )
        let blocked = try await daemon.previewLocalReclaim(id: original.id)
        #expect(blocked.blocker != nil)
        await #expect(throws: LocalReclaimError.self) {
            try await daemon.moveExcludedToTrash(preview: preview, paths: [".cache"])
        }
        #expect(try Data(contentsOf: local) == bytes)
        #expect(try Data(contentsOf: remote) == bytes)
        try await daemon.deleteSessions(ids: [replacement, original.id])
    }
}
