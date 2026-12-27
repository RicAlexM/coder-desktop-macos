@testable import Coder_Desktop
import Foundation
import Subprocess
import Testing
import VPNLib
import XCTest

@MainActor
@Suite(.timeLimit(.minutes(1)))
class FileSyncDaemonTests {
    let tempDir: URL
    let mutagenBinary: URL
    let mutagenDataDirectory: URL
    let mutagenAlphaDirectory: URL
    let mutagenBetaDirectory: URL

    /// Before each test
    init() throws {
        tempDir = FileManager.default.makeTempDir()!
        #if arch(arm64)
            let binaryName = "mutagen-darwin-arm64"
        #elseif arch(x86_64)
            let binaryName = "mutagen-darwin-amd64"
        #endif
        mutagenBinary = Bundle.main.url(forResource: binaryName, withExtension: nil)!
        mutagenDataDirectory = tempDir.appending(path: "mutagen")
        mutagenAlphaDirectory = tempDir.appending(path: "alpha")
        try FileManager.default.createDirectory(at: mutagenAlphaDirectory, withIntermediateDirectories: true)
        mutagenBetaDirectory = tempDir.appending(path: "beta")
        try FileManager.default.createDirectory(at: mutagenBetaDirectory, withIntermediateDirectories: true)
    }

    /// After each test
    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func statesEqual(_ first: DaemonState, _ second: DaemonState) -> Bool {
        switch (first, second) {
        case (.stopped, .stopped):
            true
        case (.running, .running):
            true
        case (.unavailable, .unavailable):
            true
        default:
            false
        }
    }

    @Test
    func fullSync() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        #expect(statesEqual(daemon.state, .stopped))
        #expect(daemon.sessionState.count == 0)

        // The daemon won't start until we create a session
        await daemon.tryStart()
        #expect(statesEqual(daemon.state, .stopped))
        #expect(daemon.sessionState.count == 0)

        var promptMessages: [String] = []
        try await daemon.createSession(
            arg: .init(
                alpha: .init(
                    path: mutagenAlphaDirectory.path(),
                    protocolKind: .local
                ),
                beta: .init(
                    path: mutagenBetaDirectory.path(),
                    protocolKind: .local
                )
            ),
            promptCallback: {
                promptMessages.append($0)
            }
        )

        // There should be at least one prompt message
        // Usually "Creating session..."
        #expect(promptMessages.count > 0)

        // Daemon should have started itself
        #expect(statesEqual(daemon.state, .running))
        #expect(daemon.sessionState.count == 1)

        // Write a file to Alpha
        let alphaFile = mutagenAlphaDirectory.appendingPathComponent("test.txt")
        try "Hello, World!".write(to: alphaFile, atomically: true, encoding: .utf8)
        #expect(
            await eventually(timeout: .seconds(5), interval: .milliseconds(100)) { @MainActor in
                FileManager.default.fileExists(
                    atPath: self.mutagenBetaDirectory.appending(path: "test.txt").path()
                )
            }
        )

        try await daemon.deleteSessions(ids: daemon.sessionState.map(\.id))
        #expect(daemon.sessionState.count == 0)
        // Daemon should have stopped itself once all sessions are deleted
        #expect(statesEqual(daemon.state, .stopped))
    }

    @Test
    func folderMetadataMigration() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        let beta = mutagenBetaDirectory
        let oldRepository = mutagenAlphaDirectory.appending(path: "existing/.git")
        try FileManager.default.createDirectory(at: oldRepository, withIntermediateDirectories: true)
        try "ref: refs/heads/main".write(to: oldRepository.appending(path: "HEAD"), atomically: true, encoding: .utf8)
        let trackedFile = mutagenAlphaDirectory.appending(path: "existing/file.txt")
        try "example".write(to: trackedFile, atomically: true, encoding: .utf8)

        try await daemon.createSession(arg: .init(
            alpha: .init(path: mutagenAlphaDirectory.path(), protocolKind: .local),
            beta: .init(path: mutagenBetaDirectory.path(), protocolKind: .local)
        ))
        let original = try #require(daemon.sessionState.first)
        #expect(!original.syncsVCSMetadata)
        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(100)) { @MainActor in
            FileManager.default.fileExists(atPath: beta.appending(path: "existing/file.txt").path())
        })
        #expect(!FileManager.default.fileExists(
            atPath: mutagenBetaDirectory.appending(path: "existing/.git/HEAD").path()
        ))

        try await daemon.pauseSessions(ids: [original.id])
        try await daemon.updateSessionMetadata(id: original.id, syncsVCSMetadata: true)
        let migrated = try #require(daemon.sessionState.first)
        #expect(daemon.sessionState.count == 1)
        #expect(migrated.id != original.id)
        #expect(migrated.syncsVCSMetadata)
        #expect(migrated.status.isResumable)
        try await daemon.resumeSessions(ids: [migrated.id])

        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(100)) { @MainActor in
            FileManager.default.fileExists(atPath: beta.appending(path: "existing/.git/HEAD").path())
        })
        let newRepository = mutagenAlphaDirectory.appending(path: "new/.git")
        try FileManager.default.createDirectory(at: newRepository, withIntermediateDirectories: true)
        try "ref: refs/heads/main".write(
            to: newRepository.appending(path: "HEAD"), atomically: true, encoding: .utf8
        )
        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(100)) { @MainActor in
            FileManager.default.fileExists(atPath: beta.appending(path: "new/.git/HEAD").path())
        })

        try await daemon.pauseSessions(ids: [migrated.id])
        try await daemon.updateSessionMetadata(id: migrated.id, syncsVCSMetadata: false)
        let disabled = try #require(daemon.sessionState.first)
        #expect(!disabled.syncsVCSMetadata)
        #expect(disabled.status.isResumable)
        #expect(FileManager.default.fileExists(
            atPath: mutagenBetaDirectory.appending(path: "existing/.git/HEAD").path()
        ))
        try await daemon.deleteSessions(ids: [disabled.id])
    }

    @Test
    func folderMetadataIsIndependent() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        let otherAlpha = tempDir.appending(path: "other-alpha")
        let otherBeta = tempDir.appending(path: "other-beta")
        for (alpha, beta) in [(mutagenAlphaDirectory, mutagenBetaDirectory), (otherAlpha, otherBeta)] {
            try FileManager.default.createDirectory(
                at: alpha.appending(path: ".git"), withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(at: beta, withIntermediateDirectories: true)
            try "ref: refs/heads/main".write(to: alpha.appending(path: ".git/HEAD"), atomically: true, encoding: .utf8)
            try await daemon.createSession(arg: .init(
                alpha: .init(path: alpha.path(), protocolKind: .local),
                beta: .init(path: beta.path(), protocolKind: .local)
            ))
        }
        let firstPath = mutagenAlphaDirectory.path()
        let first = try #require(daemon.sessionState.first { $0.alphaPath == firstPath })
        let second = try #require(daemon.sessionState.first { $0.alphaPath == otherAlpha.path() })
        try await daemon.pauseSessions(ids: [first.id, second.id])
        try await daemon.updateSessionMetadata(id: first.id, syncsVCSMetadata: true)
        let firstEnabled = try #require(daemon.sessionState.first { $0.alphaPath == firstPath })
        #expect(firstEnabled.syncsVCSMetadata)
        #expect(daemon.sessionState.first { $0.id == second.id }?.syncsVCSMetadata == false)
        try await daemon.resumeSessions(ids: [firstEnabled.id, second.id])
        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(100)) { @MainActor in
            FileManager.default.fileExists(atPath: self.mutagenBetaDirectory.appending(path: ".git/HEAD").path())
        })
        #expect(!FileManager.default.fileExists(atPath: otherBeta.appending(path: ".git/HEAD").path()))

        try await daemon.pauseSessions(ids: [firstEnabled.id, second.id])
        try await daemon.updateSessionMetadata(id: second.id, syncsVCSMetadata: true)
        let secondEnabled = try #require(daemon.sessionState.first { $0.alphaPath == otherAlpha.path() })
        try await daemon.updateSessionMetadata(id: firstEnabled.id, syncsVCSMetadata: false)
        let firstDisabled = try #require(daemon.sessionState.first { $0.alphaPath == firstPath })
        #expect(!firstDisabled.syncsVCSMetadata)
        #expect(daemon.sessionState.first { $0.id == secondEnabled.id }?.syncsVCSMetadata == true)
        #expect(daemon.sessionState.count == 2)
        try await daemon.deleteSessions(ids: [firstDisabled.id, secondEnabled.id])
    }

    @Test
    func autoStopStart() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        #expect(statesEqual(daemon.state, .stopped))
        #expect(daemon.sessionState.count == 0)

        try await daemon.createSession(
            arg: .init(
                alpha: .init(
                    path: mutagenAlphaDirectory.path(),
                    protocolKind: .local
                ),
                beta: .init(
                    path: mutagenBetaDirectory.path(),
                    protocolKind: .local
                )
            )
        )

        try await daemon.createSession(
            arg: .init(
                alpha: .init(
                    path: mutagenAlphaDirectory.path(),
                    protocolKind: .local
                ),
                beta: .init(
                    path: mutagenBetaDirectory.path(),
                    protocolKind: .local
                )
            )
        )

        #expect(statesEqual(daemon.state, .running))
        #expect(daemon.sessionState.count == 2)

        try await daemon.deleteSessions(ids: [daemon.sessionState[0].id])
        #expect(daemon.sessionState.count == 1)
        #expect(statesEqual(daemon.state, .running))

        try await daemon.deleteSessions(ids: [daemon.sessionState[0].id])
        #expect(daemon.sessionState.count == 0)
        #expect(statesEqual(daemon.state, .stopped))
    }

    @Test
    func orphaned() async throws {
        let daemon1 = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        await daemon1.refreshSessions()
        try await daemon1.createSession(arg:
            .init(
                alpha: .init(
                    path: mutagenAlphaDirectory.path(),
                    protocolKind: .local
                ),
                beta: .init(
                    path: mutagenBetaDirectory.path(),
                    protocolKind: .local
                )
            ))
        #expect(statesEqual(daemon1.state, .running))
        #expect(daemon1.sessionState.count == 1)

        let daemon2 = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        await daemon2.tryStart()
        #expect(statesEqual(daemon2.state, .running))

        // Daemon 2 should have killed daemon 1, causing it to fail
        #expect(daemon1.state.isFailed)
    }
}

extension FileSyncDaemonTests {
    /// Mutagen can begin a scan between the test's observation and the
    /// migration's fresh session snapshot. Retry only the transient preflight.
    func stageWhenWatching(_ stage: () async throws -> Void) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while true {
            do {
                try await stage()
                return
            } catch let error as DaemonError {
                guard case let .sessionUpdateFailure(message) = error,
                      message == "Wait for scanning to finish and resolve any conflicts before applying rules.",
                      ContinuousClock.now < deadline, !Task.isCancelled
                else { throw error }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    enum MigrationRejection {
        case uncoveredPath(String)
        case unlistedProblems
    }

    func expectMigrationRejection(_ expected: MigrationRejection, _ stage: () async throws -> Void) async {
        do {
            try await stageWhenWatching(stage)
            Issue.record("Migration unexpectedly passed")
        } catch {
            switch (expected, error as? DaemonError) {
            case let (.uncoveredPath(path), .uncoveredExclusionProblems(paths)):
                #expect(paths == [path])
                let guidance = "Resolve the sync problems or exclude their paths before applying rules."
                #expect(error.localizedDescription == "\(guidance)\n\n\(path)")
            case (.unlistedProblems, .sessionUpdateFailure):
                #expect(error.localizedDescription.contains("additional unlisted sync problems"))
            default:
                Issue.record("Unexpected migration error: \(error)")
            }
        }
    }
}

extension FileSyncDaemonTests {
    @Test
    func accountRequiredBeforeStartingFileSync() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, requiresCoderAccount: true,
                                   mutagenDataDirectory: mutagenDataDirectory)
        await daemon.tryStart()
        #expect(statesEqual(daemon.state, .stopped))
        await #expect(throws: DaemonError.self) {
            try await daemon.createSession(arg: .init(
                alpha: .init(path: mutagenAlphaDirectory.path(), protocolKind: .local),
                beta: .init(path: mutagenBetaDirectory.path(), protocolKind: .local)
            ))
        }
        #expect(daemon.sessionState.isEmpty)
    }
}
