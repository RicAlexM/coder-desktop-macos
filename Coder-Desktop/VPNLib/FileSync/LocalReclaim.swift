import Foundation

public enum LocalReclaimError: LocalizedError {
    case unavailable
    case unsafePath
    case protectedPath
    case changed
    case remoteMismatch
    case configuration(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Local space reclamation is unavailable for this session."
        case .unsafePath: "A path is unreadable, crosses a mount, or cannot be safely resolved."
        case .protectedPath: "Contains protected Git or Mutagen state, linked files, resource forks, or special files."
        case .changed: "Files or the session changed since review. Refresh the preview."
        case .remoteMismatch: "A complete matching workspace copy could not be verified."
        case let .configuration(message): message
        }
    }
}

public struct LocalReclaimPreview: Sendable {
    public struct Item: Identifiable, Sendable {
        public let path: String
        public let allocatedBytes: UInt64
        public let issue: String?
        public var id: String { path }
        public var eligible: Bool { issue == nil }
    }

    public let items: [Item]
    public let warnings: [String]
    public let blocker: String?
    let sessionID: String
    let configuration: Data
    let root: URL
    let remote: Endpoint
    let manifests: [String: ReclaimManifest]

    func blocked(by message: String) -> Self {
        .init(items: items, warnings: warnings, blocker: message, sessionID: sessionID,
              configuration: configuration, root: root, remote: remote, manifests: manifests)
    }
}

public struct LocalReclaimReceipt: Sendable {
    public struct Item: Identifiable, Sendable {
        public let path: String
        public let allocatedBytes: UInt64
        let trashURL: URL
        public var id: String { path }
    }

    public let items: [Item]
    public let issue: String?
    let preview: LocalReclaimPreview
    let trashRoot: URL
    let trashManifests: [String: ReclaimManifest]
}

enum LocalReclaimEngine {
    static func preview(
        sessionID: String, configuration: Data, localPath: String, remote: Endpoint, patterns: [String]
    ) async throws -> LocalReclaimPreview {
        let rules = patterns.map { pattern in
            ExclusionPattern.homeHiddenPair.contains(pattern) ?
                ExclusionRule(pattern: pattern, groupID: ExclusionCatalogue.homeHiddenGroupID, scope: .home) :
                ExclusionRule(pattern: pattern)
        }
        let root = try LocalReclaimInventory.canonicalRoot(localPath)
        let footprint = try await ExclusionPreview.scan(localPath: root.path, rules: rules)
        guard !footprint.rootMissing else { throw LocalReclaimError.unsafePath }
        let matches = footprint.matches
        let local = await Task.detached(priority: .utility) {
            var manifests: [String: ReclaimManifest] = [:]
            var issues: [String: String] = [:]
            for match in matches {
                do {
                    manifests[match.path] = try LocalReclaimInventory.local(root: root, relative: match.path)
                } catch {
                    issues[match.path] = error.localizedDescription
                }
            }
            return (manifests, issues)
        }.value
        let remoteContents = try await LocalReclaimInventory.remote(endpoint: remote, paths: local.0.keys.sorted())
        let items = matches.map { match in
            let readable = local.0[match.path]
            let verified = readable.map {
                LocalReclaimInventory.matches($0, remote: remoteContents[match.path])
            } ?? false
            return LocalReclaimPreview.Item(
                path: match.path, allocatedBytes: match.allocatedBytes,
                issue: verified ? nil : local.1[match.path] ?? LocalReclaimError.remoteMismatch.localizedDescription
            )
        }
        var warnings = footprint.inaccessiblePaths.map { "Unreadable: " + $0 }
        warnings += footprint.skippedMounts.map { "Skipped mount: " + $0 }
        return .init(
            items: items, warnings: warnings, blocker: nil, sessionID: sessionID, configuration: configuration,
            root: root, remote: remote, manifests: local.0
        )
    }

    private static func verifyRemote(_ preview: LocalReclaimPreview, path: String) async throws -> ReclaimManifest {
        guard let expected = preview.manifests[path], preview.items.contains(where: { $0.path == path && $0.eligible })
        else { throw LocalReclaimError.unsafePath }
        let remote = try await LocalReclaimInventory.remote(endpoint: preview.remote, paths: [path])
        guard LocalReclaimInventory.matches(expected, remote: remote[path]) else {
            throw LocalReclaimError.remoteMismatch
        }
        return expected
    }

    static func verify(
        _ preview: LocalReclaimPreview, path: String, root: URL, relative: String,
        expectedLocal: ReclaimManifest? = nil
    ) async throws {
        let expected = try await verifyRemote(preview, path: path)
        let current = try await Task.detached(priority: .utility) {
            try LocalReclaimInventory.local(root: root, relative: relative)
        }.value
        guard current == (expectedLocal ?? expected) else { throw LocalReclaimError.changed }
    }

    /// Finder may change filesystem metadata as part of trashing an item. Check the entire
    /// moved tree's content and record its new identities for the subsequent permanent removal.
    static func captureMoved(
        _ preview: LocalReclaimPreview, path: String, root: URL, relative: String
    ) async throws -> ReclaimManifest {
        let expected = try await verifyRemote(preview, path: path)
        let current = try await Task.detached(priority: .utility) {
            try LocalReclaimInventory.local(root: root, relative: relative)
        }.value
        guard current.mapValues(\.content) == expected.mapValues(\.content) else {
            throw LocalReclaimError.changed
        }
        return current
    }

    /// Recheck immediately before changing the local filesystem. The operation is also used by disposable tests.
    static func modifyVerified(
        _ preview: LocalReclaimPreview, path: String, root: URL, relative: String,
        expectedLocal: ReclaimManifest? = nil, operation: @Sendable @escaping (URL) throws -> URL?
    ) async throws -> URL? {
        try await Task.detached(priority: .utility) {
            guard let expected = expectedLocal ?? preview.manifests[path],
                  try LocalReclaimInventory.local(root: root, relative: relative) == expected
            else {
                throw LocalReclaimError.changed
            }
            let url = try LocalReclaimInventory.candidate(root: root, relative: relative)
            return try operation(url)
        }.value
    }
}
