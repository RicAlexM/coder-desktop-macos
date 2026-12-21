import Foundation
import Testing
@testable import VPNLib

struct LocalReclaimTests {
    @Test
    // swiftlint:disable:next function_body_length
    func verifyMoveAndPurgeInDisposableDirectories() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let local = root.appending(path: "local")
        let remote = root.appending(path: "remote")
        let trash = root.appending(path: "trash")
        for directory in [local, remote, trash] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        for directory in [local, remote] {
            try FileManager.default.createDirectory(
                at: directory.appending(path: ".cache"), withIntermediateDirectories: true
            )
            try Data("same".utf8).write(to: directory.appending(path: ".cache/data"))
            try FileManager.default.createDirectory(
                at: directory.appending(path: ".mutagen"), withIntermediateDirectories: true
            )
        }
        try Data("local only".utf8).write(to: local.appending(path: ".unique"))
        try Data("remote only".utf8).write(to: remote.appending(path: ".cache/extra"))
        let preview = try await LocalReclaimEngine.preview(
            sessionID: "disposable", configuration: Data(), localPath: local.path,
            remote: .init(path: remote.path, protocolKind: .local), patterns: ["/.*", "!/.git"]
        )
        #expect(preview.items.filter(\.eligible).map(\.path) == [".cache"])
        let trashRoot = try LocalReclaimInventory.canonicalRoot(trash.path)
        try await LocalReclaimEngine.verify(preview, path: ".cache", root: preview.root, relative: ".cache")
        _ = try await LocalReclaimEngine.modifyVerified(
            preview, path: ".cache", root: preview.root, relative: ".cache"
        ) { source in
            let destination = trashRoot.appending(path: ".cache")
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }
        #expect(!FileManager.default.fileExists(atPath: local.appending(path: ".cache").path))
        // Simulate Finder updating directory metadata when moving an item to Trash.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1000)],
            ofItemAtPath: trashRoot.appending(path: ".cache").path
        )
        let moved = try await LocalReclaimEngine.captureMoved(
            preview, path: ".cache", root: trashRoot, relative: ".cache"
        )
        #expect(moved != preview.manifests[".cache"])
        // A later change in Trash must invalidate the receipt.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2000)],
            ofItemAtPath: trashRoot.appending(path: ".cache").path
        )
        await #expect(throws: LocalReclaimError.self) {
            try await LocalReclaimEngine.verify(
                preview, path: ".cache", root: trashRoot, relative: ".cache", expectedLocal: moved
            )
        }
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1000)],
            ofItemAtPath: trashRoot.appending(path: ".cache").path
        )
        try await LocalReclaimEngine.verify(
            preview, path: ".cache", root: trashRoot, relative: ".cache", expectedLocal: moved
        )
        _ = try await LocalReclaimEngine.modifyVerified(
            preview, path: ".cache", root: trashRoot, relative: ".cache", expectedLocal: moved
        ) { source in
            try FileManager.default.removeItem(at: source)
            return nil
        }
        #expect(try Data(contentsOf: remote.appending(path: ".cache/data")) == Data("same".utf8))
        #expect(try Data(contentsOf: remote.appending(path: ".cache/extra")) == Data("remote only".utf8))
        #expect(FileManager.default.fileExists(atPath: local.appending(path: ".unique").path))
        #expect(FileManager.default.fileExists(atPath: local.appending(path: ".mutagen").path))
    }

    @Test
    // swiftlint:disable:next function_body_length
    func reclaimMatchingSubtreesAndOptInToWorkspaceHomeCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let local = root.appending(path: "local")
        let remote = root.appending(path: "remote")
        defer { try? FileManager.default.removeItem(at: root) }
        for directory in [local, remote] {
            for path in [".local", ".codex", ".mutagen", "project/.history"] {
                try FileManager.default.createDirectory(
                    at: directory.appending(path: path), withIntermediateDirectories: true
                )
            }
            try Data("matching".utf8).write(to: directory.appending(path: ".local/matching"))
            try Data("protected".utf8).write(to: directory.appending(path: ".mutagen/state"))
        }
        for path in [".local/changed", ".local/not-ai", ".codex/state", "project/.history/state"] {
            try Data("old".utf8).write(to: local.appending(path: path))
            try Data("new".utf8).write(to: remote.appending(path: path))
        }
        try Data("local only".utf8).write(to: local.appending(path: ".local/missing"))
        let patterns = ["/.*", "!/.git", ".history"]
        let endpoint = Endpoint(path: remote.path, protocolKind: .local)
        let strict = try await LocalReclaimEngine.preview(
            sessionID: "disposable", configuration: Data(), localPath: local.path,
            remote: endpoint, patterns: patterns
        )
        #expect(strict.items.map(\.path) == [".local/matching"])
        let selectedCategory = try await LocalReclaimEngine.preview(
            sessionID: "disposable", configuration: Data(), localPath: local.path,
            remote: endpoint, patterns: patterns,
            workspaceAuthority: .init(groupIDs: ["ai_tool_state"], patterns: ["/.codex", "/.local/changed"])
        )
        #expect(selectedCategory.items.map(\.path) == [".codex", ".local/changed", ".local/matching"])
        #expect(selectedCategory.workspaceAuthoritativePaths == [".codex", ".local/changed"])

        let (stream, continuation) = AsyncStream<LocalReclaimProgress>.makeStream()
        defer { continuation.finish() }
        let collect = Task {
            var updates: [LocalReclaimProgress] = []
            for await update in stream {
                updates.append(update)
            }
            return updates
        }
        let preferred = try await LocalReclaimEngine.preview(
            sessionID: "disposable", configuration: Data(), localPath: local.path,
            remote: endpoint, patterns: patterns,
            workspaceAuthority: .init(groupIDs: ["home_hidden_state"], patterns: ["/.*", "!/.git"]),
            progress: { continuation.yield($0) }
        )
        continuation.finish()
        let updates = await collect.value
        #expect(updates.contains { $0.title.hasPrefix("1 of 3") })
        #expect(updates.contains { $0.title.hasPrefix("2 of 3") && $0.fraction == 1 })
        #expect(updates.contains { $0.title.hasPrefix("3 of 3") && $0.fraction == 1 })
        #expect(preferred.items.map(\.path) == [".codex", ".local/changed", ".local/matching", ".local/not-ai"])
        let expected = Set([".codex", ".local/changed", ".local/matching", ".local/not-ai"])
        #expect(preferred.workspaceAuthoritativePaths == expected)

        try Data("newer".utf8).write(to: remote.appending(path: ".codex/state"))
        try await LocalReclaimEngine.verify(preferred, path: ".codex", root: preferred.root, relative: ".codex")
        try FileManager.default.removeItem(at: remote.appending(path: ".codex/state"))
        await #expect(throws: LocalReclaimError.self) {
            try await LocalReclaimEngine.verify(preferred, path: ".codex", root: preferred.root, relative: ".codex")
        }
        try Data("local edit".utf8).write(to: local.appending(path: ".local/changed"))
        await #expect(throws: LocalReclaimError.self) {
            try await LocalReclaimEngine.verify(
                preferred, path: ".local/changed", root: preferred.root, relative: ".local/changed"
            )
        }
        #expect(try Data(contentsOf: local.appending(path: ".local/missing")) == Data("local only".utf8))
    }

    @Test
    func staleLocalAndRemoteDataAreRejected() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let local = root.appending(path: "local")
        let remote = root.appending(path: "remote")
        for directory in [local, remote] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("original".utf8).write(to: directory.appending(path: ".cache"))
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let preview = try await LocalReclaimEngine.preview(
            sessionID: "disposable", configuration: Data(), localPath: local.path,
            remote: .init(path: remote.path, protocolKind: .local), patterns: ["/.cache"]
        )
        #expect(preview.items.first?.eligible == true)
        try Data("changed".utf8).write(to: remote.appending(path: ".cache"))
        await #expect(throws: LocalReclaimError.self) {
            try await LocalReclaimEngine.verify(preview, path: ".cache", root: preview.root, relative: ".cache")
        }
        try Data("original".utf8).write(to: remote.appending(path: ".cache"))
        try Data("changed".utf8).write(to: local.appending(path: ".cache"))
        await #expect(throws: LocalReclaimError.self) {
            try await LocalReclaimEngine.verify(preview, path: ".cache", root: preview.root, relative: ".cache")
        }
    }
}
