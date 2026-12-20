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
