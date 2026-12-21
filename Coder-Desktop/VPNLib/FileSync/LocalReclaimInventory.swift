import CryptoKit
import Darwin
import Foundation
import Subprocess

/// Only regular files, directories and links are eligible. Links are compared by their literal target.
struct ReclaimContent: Codable, Equatable, Sendable {
    let kind: String
    let digest: String
}

struct ReclaimLocalEntry: Equatable, Sendable {
    let content: ReclaimContent
    let device: dev_t
    let inode: ino_t
    let mode: mode_t
    let modified: Int
    let modifiedNanoseconds: Int
    let allocated: UInt64
    let logicalBytes: UInt64

    init(content: ReclaimContent, info: stat) {
        self.content = content
        device = info.st_dev
        inode = info.st_ino
        mode = info.st_mode
        modified = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        allocated = UInt64(max(0, info.st_blocks)) * 512
        logicalBytes = content.kind == "file" ? UInt64(max(0, info.st_size)) : 0
    }
}

typealias ReclaimManifest = [String: ReclaimLocalEntry]

enum LocalReclaimInventory {
    static func protected(_ path: String) -> Bool {
        path.split(separator: "/").contains { [".git", ".mutagen"].contains($0.lowercased()) }
    }

    static func canonicalRoot(_ path: String) throws -> URL {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        guard let resolved = realpath(url.path, nil) else { throw LocalReclaimError.unsafePath }
        defer { free(resolved) }
        let canonical = URL(fileURLWithPath: String(cString: resolved))
        guard canonical.path != "/", !protected(canonical.path) else { throw LocalReclaimError.unsafePath }
        return canonical
    }

    static func candidate(root: URL, relative: String) throws -> URL {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw LocalReclaimError.unsafePath
        }
        guard !protected(relative) else { throw LocalReclaimError.protectedPath }
        let url = root.appending(path: relative)
        try verifyParent(url)
        return url
    }

    static func verifyParent(_ url: URL) throws {
        let parent = url.deletingLastPathComponent()
        guard try canonicalRoot(parent.path).path == parent.path else { throw LocalReclaimError.unsafePath }
    }

    static func local(
        root: URL, relative: String, onWork: (Int, UInt64) -> Void = { _, _ in }
    ) throws -> ReclaimManifest {
        let url = try candidate(root: root, relative: relative)
        var rootInfo = stat()
        guard lstat(root.path, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR else {
            throw LocalReclaimError.unsafePath
        }
        var manifest: ReclaimManifest = [:]
        try walk(url, relative: "", device: rootInfo.st_dev, manifest: &manifest, onWork: onWork)
        return manifest
    }

    private static func walk(
        _ url: URL, relative: String, device: dev_t, manifest: inout ReclaimManifest, onWork: (Int, UInt64) -> Void
    ) throws {
        try Task.checkCancellation()
        try verifyParent(url)
        guard !protected(url.lastPathComponent) else { throw LocalReclaimError.protectedPath }
        var before = stat()
        guard lstat(url.path, &before) == 0, before.st_dev == device else {
            throw LocalReclaimError.unsafePath
        }
        let content: ReclaimContent
        switch before.st_mode & S_IFMT {
        case S_IFDIR:
            guard try canonicalRoot(url.path).path == url.path else { throw LocalReclaimError.unsafePath }
            for child in try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                let path = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
                try walk(child, relative: path, device: device, manifest: &manifest, onWork: onWork)
            }
            content = .init(kind: "directory", digest: "")
        case S_IFREG:
            content = try regularFile(url, info: before, onWork: onWork)
        case S_IFLNK:
            let target = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            content = .init(kind: "link", digest: digest(Data(target.utf8)))
        default:
            throw LocalReclaimError.protectedPath
        }
        try verifyParent(url)
        var after = stat()
        guard lstat(url.path, &after) == 0, unchanged(before, after) else {
            throw LocalReclaimError.changed
        }
        manifest[relative] = .init(content: content, info: after)
        onWork(1, 0)
    }

    private static func regularFile(
        _ url: URL, info: stat, onWork: (Int, UInt64) -> Void
    ) throws -> ReclaimContent {
        guard info.st_nlink == 1 else { throw LocalReclaimError.protectedPath }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw LocalReclaimError.unsafePath }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, unchanged(info, opened) else { throw LocalReclaimError.changed }
        // A resource fork contains local data that a normal remote file hash cannot verify.
        let forkSize = fgetxattr(fd, "com.apple.ResourceFork", nil, 0, 0, 0)
        guard forkSize == 0 || (forkSize == -1 && errno == ENOATTR) else {
            throw LocalReclaimError.protectedPath
        }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
            onWork(0, UInt64(data.count))
        }
        var after = stat()
        guard fstat(fd, &after) == 0, unchanged(opened, after) else { throw LocalReclaimError.changed }
        return .init(kind: "file", digest: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private static func unchanged(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode &&
            a.st_size == b.st_size && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec &&
            a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func remote(
        endpoint: Endpoint, paths: [String], workspaceAuthoritativePaths: Set<String> = [],
        progress: @escaping @Sendable (String, Int, UInt64, Bool) -> Void = { _, _, _, _ in }
    ) async throws -> [String: [String: ReclaimContent]] {
        switch endpoint.protocolKind {
        case .local:
            let root = try canonicalRoot(endpoint.path)
            let task = Task.detached(priority: .utility) {
                var result: [String: [String: ReclaimContent]] = [:]
                for path in paths {
                    try Task.checkCancellation()
                    if let manifest = try? local(root: root, relative: path, onWork: { entries, bytes in
                        progress(path, entries, bytes, false)
                    }) {
                        result[path] = manifest.mapValues(\.content)
                    }
                    progress(path, 0, 0, true)
                }
                return result
            }
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        case let .ssh(host):
            return try await sshInventory(
                host: host, root: endpoint.path, paths: paths, workspaceAuthoritativePaths: workspaceAuthoritativePaths,
                progress: progress
            )
        }
    }

    static func matches(
        _ local: ReclaimManifest, remote: [String: ReclaimContent]?, workspaceAuthoritative: Bool = false
    ) -> Bool {
        guard let remote, !local.isEmpty else { return false }
        return local.allSatisfy { entry in
            guard let copy = remote[entry.key] else { return false }
            return workspaceAuthoritative ? copy.kind == entry.value.content.kind : copy == entry.value.content
        }
    }
}
