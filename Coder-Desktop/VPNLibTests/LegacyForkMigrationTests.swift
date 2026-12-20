import Foundation
import MutagenProto
import Testing
@testable import VPNLib

@MainActor
struct LegacyForkMigrationTests {
    private func makeSession(
        _ id: String, local: URL, remote: String, paused: Bool = false
    ) -> Synchronization_Session {
        Synchronization_Session.with {
            $0.identifier = id
            $0.alpha.protocol = .local
            $0.alpha.path = local.path
            $0.beta.protocol = .ssh
            $0.beta.host = "test.workspace"
            $0.beta.path = remote
            $0.configuration.ignoreVcsmode = .propagate
            $0.configuration.ignores = ["/.cache", "/.*", "!/.git"]
            $0.paused = paused
        }
    }

    private func writeSession(_ session: Synchronization_Session, into store: URL) throws {
        for name in ["sessions", "archives"] {
            try FileManager.default.createDirectory(at: store.appending(path: name), withIntermediateDirectories: true)
        }
        try session.serializedData().write(to: store.appending(path: "sessions").appending(path: session.identifier))
        try Data("test archive".utf8).write(to: store.appending(path: "archives").appending(path: session.identifier))
    }

    @Test
    func preservesConfigurationAndArchivesInDisposableStores() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let legacy = root.appending(path: "legacy")
        let current = root.appending(path: "current")
        let originalFolder = root.appending(path: "original")
        let forkFolder = root.appending(path: "fork")
        for folder in [originalFolder, forkFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let official = makeSession("sync_official", local: originalFolder, remote: "/original", paused: true)
        let fork = makeSession("sync_fork", local: forkFolder, remote: "/fork")
        try writeSession(official, into: current)
        try writeSession(fork, into: legacy)
        let originalBytes = try Data(contentsOf: current.appending(path: "sessions/sync_official"))
        let daemon = MutagenDaemon(mutagenDataDirectory: current)
        let result = try #require(try daemon.migrateLegacyForkState(from: legacy))
        #expect(result.imported == 1)
        #expect(result.pausedForReview == 0)
        #expect(try Data(contentsOf: current.appending(path: "sessions/sync_official")) == originalBytes)
        #expect(try Data(contentsOf: current.appending(path: "sessions/sync_fork")) == fork.serializedData())
        #expect(try Data(contentsOf: current.appending(path: "archives/sync_fork")) == Data("test archive".utf8))
        #expect(FileManager.default.fileExists(atPath: result.backup.appending(path: "sessions/sync_fork").path))
        #expect(try daemon.migrateLegacyForkState(from: legacy) == nil)
    }

    @Test
    func pausesOverlappingImportedSession() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let legacy = root.appending(path: "legacy")
        let current = root.appending(path: "current")
        let local = root.appending(path: "local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let official = makeSession("sync_official", local: local, remote: "/project")
        var fork = makeSession("sync_fork", local: local, remote: "/other")
        try writeSession(official, into: current)
        try writeSession(fork, into: legacy)
        let daemon = MutagenDaemon(mutagenDataDirectory: current)
        let result = try #require(try daemon.migrateLegacyForkState(from: legacy))
        fork.paused = true
        #expect(result.pausedForReview == 1)
        #expect(try Data(contentsOf: current.appending(path: "sessions/sync_fork")) == fork.serializedData())
        #expect(try Data(contentsOf: current.appending(path: "sessions/sync_official")) == official.serializedData())
    }

    @Test
    func retainsBothStoresOnConflictingSessionID() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let legacy = root.appending(path: "legacy")
        let current = root.appending(path: "current")
        let local = root.appending(path: "local")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let official = makeSession("sync_duplicate", local: local, remote: "/official")
        let fork = makeSession("sync_duplicate", local: local, remote: "/fork")
        try writeSession(official, into: current)
        try writeSession(fork, into: legacy)
        let daemon = MutagenDaemon(mutagenDataDirectory: current)
        #expect(throws: DaemonError.self) {
            try daemon.migrateLegacyForkState(from: legacy)
        }
        #expect(try Data(contentsOf: current.appending(path: "sessions/sync_duplicate")) == official.serializedData())
        #expect(try Data(contentsOf: legacy.appending(path: "sessions/sync_duplicate")) == fork.serializedData())
    }
}
