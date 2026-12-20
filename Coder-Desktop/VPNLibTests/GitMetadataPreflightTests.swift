import Foundation
import Testing
@testable import VPNLib

@Suite(.timeLimit(.minutes(1)))
struct GitMetadataPreflightTests {
    private let directory: URL
    private let local: URL
    private let remote: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        local = directory.appending(path: "Mac folder")
        remote = directory.appending(path: "Workspace folder")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
    }

    private func write(_ content: String, repository: String, root: URL) throws {
        let metadata = root.appending(path: repository).appending(path: ".git")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try content.write(to: metadata.appending(path: "HEAD"), atomically: true, encoding: .utf8)
    }

    private func inspect() async throws -> GitMetadataPreflight {
        try await GitMetadataPreflight.inspect(
            alpha: .init(path: local.path(), protocolKind: .local),
            beta: .init(path: remote.path(), protocolKind: .local)
        )
    }

    @Test
    func comparesSharedRepositoriesAndBacksUpSelectedCopy() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("local tip", repository: "conflicting repo", root: local)
        try write("remote tip", repository: "conflicting repo", root: remote)
        try write("identical", repository: "same", root: local)
        try write("identical", repository: "same", root: remote)
        try write("one sided", repository: "only here", root: local)
        let report = try await inspect()
        let conflict = try #require(report.conflicts.first)
        #expect(report.conflicts.count == 1)
        #expect(conflict.id == "conflicting repo/.git")
        #expect(conflict.differingPaths == ["HEAD"])
        #expect(conflict.supportsBackupResolution)
        let backups = try await report.resolve(
            alpha: .init(path: local.path(), protocolKind: .local),
            beta: .init(path: remote.path(), protocolKind: .local), resolutions: [conflict.id: .keepLocal]
        )
        let backup = try #require(backups.first)
        #expect(backup.endpoint == "Workspace")
        let backupHead = URL(filePath: backup.path).appending(path: "HEAD")
        #expect(try String(contentsOf: backupHead, encoding: .utf8) == "remote tip")
        #expect(!FileManager.default.fileExists(atPath: remote.appending(path: "conflicting repo/.git").path()))
        let localHead = local.appending(path: "conflicting repo/.git/HEAD")
        #expect(try String(contentsOf: localHead, encoding: .utf8) == "local tip")
        #expect(try await inspect().conflicts.isEmpty)
    }

    @Test
    func refusesStaleReviewAndProtectedRoots() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try write("local tip", repository: "repo", root: local)
        try write("remote tip", repository: "repo", root: remote)
        let stale = try await inspect()
        try write("changed tip", repository: "repo", root: remote)
        let alpha = Endpoint(path: local.path(), protocolKind: .local)
        let beta = Endpoint(path: remote.path(), protocolKind: .local)
        await #expect(throws: GitMetadataPreflightError.self) {
            try await stale.resolve(alpha: alpha, beta: beta, resolutions: ["repo/.git": .keepLocal])
        }
        let current = try await inspect()
        await #expect(throws: GitMetadataPreflightError.self) {
            try await current.resolve(
                alpha: alpha, beta: beta, resolutions: ["repo/.git": .keepLocal], remoteProtectedPaths: [remote.path()]
            )
        }
        #expect(try String(contentsOf: remote.appending(path: "repo/.git/HEAD"), encoding: .utf8) == "changed tip")
    }
}
