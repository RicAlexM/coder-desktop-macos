import Foundation

public struct LocalReclaimProgress: Sendable {
    public let title: String
    public let completed: Int
    public let total: Int?
    public let fraction: Double?
    public let currentPath: String?
    public let remainingSeconds: Double?

    init(
        title: String, completed: Int = 0, total: Int? = nil, fraction: Double? = nil,
        currentPath: String? = nil, remainingSeconds: Double? = nil
    ) {
        self.title = title
        self.completed = completed
        self.total = total
        self.fraction = fraction
        self.currentPath = currentPath
        self.remainingSeconds = remainingSeconds
    }
}

public typealias LocalReclaimProgressHandler = @Sendable (LocalReclaimProgress) -> Void

/// Weight content reads and filesystem entries to provide an approximate progress
/// estimate even when one exclusion contains many small files or one large file.
final class ReclaimProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let title: String
    private let estimates: [String: Double]
    private let report: LocalReclaimProgressHandler
    private let started = Date()
    private var lastReport = Date.distantPast
    private var work: [String: Double] = [:]
    private var finished = Set<String>()

    init(title: String, estimates: [String: Double], report: @escaping LocalReclaimProgressHandler) {
        self.title = title
        self.estimates = estimates
        self.report = report
        report(.init(title: title, total: estimates.count, fraction: 0))
    }

    static func units(entries: Int, bytes: UInt64) -> Double {
        Double(entries) * 4096 + Double(bytes)
    }

    static func estimate(
        manifest: ReclaimManifest, localChecks: Int, remoteChecks: Int, preferWorkspace: Bool
    ) -> Double {
        let bytes = manifest.values.reduce(0) { $0 + $1.logicalBytes }
        let local = units(entries: manifest.count, bytes: bytes) * Double(localChecks)
        let remote = units(entries: manifest.count, bytes: preferWorkspace ? 0 : bytes) * Double(remoteChecks)
        return local + remote
    }

    func advance(path: String, entries: Int = 0, bytes: UInt64 = 0, done: Bool = false) {
        let update: LocalReclaimProgress? = lock.withLock {
            guard let estimate = estimates[path], !finished.contains(path) else { return nil }
            work[path, default: 0] += Self.units(entries: entries, bytes: bytes)
            if done {
                work[path] = estimate
                finished.insert(path)
            }
            let now = Date()
            guard done || now.timeIntervalSince(lastReport) >= 0.25 else { return nil }
            lastReport = now
            let totalWork = estimates.values.reduce(0, +)
            let completedWork = estimates.reduce(0.0) { $0 + min($1.value, work[$1.key, default: 0]) }
            let complete = finished.count == estimates.count
            let fraction = complete ? 1 : min(0.99, totalWork > 0 ? completedWork / totalWork : 0)
            let elapsed = now.timeIntervalSince(started)
            let remaining = elapsed > 2 && fraction > 0.03 && fraction < 0.97
                ? elapsed * (1 - fraction) / fraction : nil
            return .init(
                title: title, completed: finished.count, total: estimates.count, fraction: fraction,
                currentPath: done ? nil : path, remainingSeconds: remaining
            )
        }
        if let update { report(update) }
    }
}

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
    public let excludedBytes: UInt64
    public let warnings: [String]
    public let blocker: String?
    let sessionID: String
    let configuration: Data
    let root: URL
    let remote: Endpoint
    let manifests: [String: ReclaimManifest]
    let workspaceAuthoritativePaths: Set<String>

    public func usesWorkspaceCopy(for path: String) -> Bool {
        workspaceAuthoritativePaths.contains(path)
    }

    func blocked(by message: String) -> Self {
        .init(items: items, excludedBytes: excludedBytes, warnings: warnings, blocker: message,
              sessionID: sessionID, configuration: configuration, root: root, remote: remote,
              manifests: manifests, workspaceAuthoritativePaths: workspaceAuthoritativePaths)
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
        sessionID: String, configuration: Data, localPath: String, remote: Endpoint, patterns: [String],
        workspaceAuthority: WorkspaceReclaimPolicy = .empty, progress: @escaping LocalReclaimProgressHandler = { _ in }
    ) async throws -> LocalReclaimPreview {
        let rules = patterns.map { pattern in
            ExclusionPattern.homeHiddenPair.contains(pattern) ?
                ExclusionRule(pattern: pattern, groupID: ExclusionCatalogue.homeHiddenGroupID, scope: .home) :
                ExclusionRule(pattern: pattern)
        }
        let root = try LocalReclaimInventory.canonicalRoot(localPath)
        progress(.init(title: "1 of 3 · Finding excluded files"))
        let footprint = try await ExclusionPreview.scan(localPath: root.path, rules: rules) { count in
            progress(.init(title: "1 of 3 · Finding excluded files", completed: count))
        }
        guard !footprint.rootMissing else { throw LocalReclaimError.unsafePath }
        let matches = footprint.matches
        let scanned = try await localManifests(root: root, matches: matches, progress: progress)
        let authority = patterns.contains(where: { $0.hasPrefix("/") }) ? workspaceAuthority : .empty
        let planned = scanned.keys.sorted().flatMap { path in
            plannedSubtrees(path: path, manifest: scanned[path] ?? [:], authority: authority)
        }
        let local = Dictionary(uniqueKeysWithValues: planned.map { ($0.path, $0.manifest) })
        let authoritative = Set(planned.filter(\.workspaceAuthoritative).map(\.path))
        let remoteEstimates = Dictionary(uniqueKeysWithValues: planned.map {
            ($0.path, ReclaimProgressTracker.estimate(
                manifest: $0.manifest, localChecks: 0, remoteChecks: 1, preferWorkspace: $0.workspaceAuthoritative
            ))
        })
        let remoteProgress = ReclaimProgressTracker(
            title: "3 of 3 · Checking workspace files", estimates: remoteEstimates, report: progress
        )
        let remoteContents = try await LocalReclaimInventory.remote(
            endpoint: remote, paths: local.keys.sorted(), workspaceAuthoritativePaths: authoritative
        ) { path, entries, bytes, done in
            remoteProgress.advance(path: path, entries: entries, bytes: bytes, done: done)
        }

        let verified = verifiedCandidates(
            local: local, remote: remoteContents, authoritative: authoritative
        )
        var warnings = footprint.inaccessiblePaths.map { "Unreadable: " + $0 }
        warnings += footprint.skippedMounts.map { "Skipped mount: " + $0 }
        return .init(
            items: verified.items, excludedBytes: footprint.allocatedBytes, warnings: warnings, blocker: nil,
            sessionID: sessionID, configuration: configuration, root: root, remote: remote,
            manifests: verified.manifests, workspaceAuthoritativePaths: verified.authoritativePaths
        )
    }

    private static func localManifests(
        root: URL, matches: [ExclusionPreview.Match], progress: @escaping LocalReclaimProgressHandler
    ) async throws -> [String: ReclaimManifest] {
        let estimates = Dictionary(uniqueKeysWithValues: matches.map {
            ($0.path, ReclaimProgressTracker.units(entries: $0.entryCount, bytes: $0.logicalBytes))
        })
        let tracker = ReclaimProgressTracker(
            title: "2 of 3 · Checking local files", estimates: estimates, report: progress
        )
        let work = Task.detached(priority: .utility) {
            var manifests: [String: ReclaimManifest] = [:]
            for match in matches {
                try Task.checkCancellation()
                do {
                    manifests[match.path] = try LocalReclaimInventory.local(
                        root: root, relative: match.path, onWork: { entries, bytes in
                            tracker.advance(path: match.path, entries: entries, bytes: bytes)
                        }
                    )
                } catch {
                    try Task.checkCancellation()
                }
                tracker.advance(path: match.path, done: true)
            }
            return manifests
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private struct VerifiedCandidates {
        let items: [LocalReclaimPreview.Item]
        let manifests: [String: ReclaimManifest]
        let authoritativePaths: Set<String>
    }

    private static func verifiedCandidates(
        local: [String: ReclaimManifest], remote: [String: [String: ReclaimContent]], authoritative: Set<String>
    ) -> VerifiedCandidates {
        var manifests: [String: ReclaimManifest] = [:]
        var authoritativeCandidates = Set<String>()
        var items: [LocalReclaimPreview.Item] = []
        for path in local.keys.sorted() {
            guard let manifest = local[path], let workspace = remote[path] else { continue }
            let useWorkspace = authoritative.contains(path)
            let candidates = verifiedSubtrees(
                path: path, local: manifest, remote: workspace, workspaceAuthoritative: useWorkspace
            )
            for candidate in candidates {
                let bytes = candidate.manifest.values.reduce(UInt64(0)) { $0 + $1.allocated }
                manifests[candidate.path] = candidate.manifest
                if useWorkspace { authoritativeCandidates.insert(candidate.path) }
                items.append(.init(path: candidate.path, allocatedBytes: bytes, issue: nil))
            }
        }
        return .init(items: items, manifests: manifests, authoritativePaths: authoritativeCandidates)
    }

    private struct PlannedSubtree {
        let path: String
        let manifest: ReclaimManifest
        let workspaceAuthoritative: Bool
    }

    /// Separate a broader exclusion into non-overlapping parts whenever only a
    /// nested category (for example OpenCode under .local) is authoritative.
    private static func plannedSubtrees(
        path: String, manifest: ReclaimManifest, authority: WorkspaceReclaimPolicy
    ) -> [PlannedSubtree] {
        let useWorkspace = authority.allows(path)
        guard !useWorkspace, manifest[""]?.content.kind == "directory", authority.hasDescendant(in: path),
              manifest.keys.contains(where: { !$0.isEmpty && authority.allows(path + "/" + $0) })
        else { return [.init(path: path, manifest: manifest, workspaceAuthoritative: useWorkspace)] }
        return childManifests(manifest).flatMap { child in
            plannedSubtrees(path: path + "/" + child.name, manifest: child.manifest, authority: authority)
        }
    }

    private static func childManifests(_ local: ReclaimManifest) -> [(name: String, manifest: ReclaimManifest)] {
        let childGroups = Dictionary(grouping: local.keys.filter { !$0.isEmpty }) {
            String($0.split(separator: "/")[0])
        }
        return childGroups.keys.sorted().map { child in
            let prefix = child + "/"
            let manifest = Dictionary(uniqueKeysWithValues: (childGroups[child] ?? []).compactMap { key in
                local[key].map { (key == child ? "" : String(key.dropFirst(prefix.count)), $0) }
            })
            return (child, manifest)
        }
    }

    /// Keep maximal verifiable subtrees when a directory contains a mismatching
    /// file. A missing or changed sibling must not hide otherwise safe copies.
    private static func verifiedSubtrees(
        path: String, local: ReclaimManifest, remote: [String: ReclaimContent], workspaceAuthoritative: Bool
    ) -> [(path: String, manifest: ReclaimManifest)] {
        if LocalReclaimInventory.matches(local, remote: remote, workspaceAuthoritative: workspaceAuthoritative) {
            return [(path, local)]
        }
        guard local[""]?.content.kind == "directory", remote[""]?.kind == "directory" else { return [] }
        return childManifests(local).flatMap { child -> [(path: String, manifest: ReclaimManifest)] in
            let remoteChild = Dictionary(uniqueKeysWithValues: child.manifest.keys.compactMap { key in
                remote[child.name + (key.isEmpty ? "" : "/" + key)].map { (key, $0) }
            })
            return verifiedSubtrees(
                path: path + "/" + child.name, local: child.manifest, remote: remoteChild,
                workspaceAuthoritative: workspaceAuthoritative
            )
        }
    }

    private static func verifyRemote(
        _ preview: LocalReclaimPreview, path: String, onWork: @escaping @Sendable (Int, UInt64) -> Void
    ) async throws -> ReclaimManifest {
        guard let expected = preview.manifests[path], preview.items.contains(where: { $0.path == path && $0.eligible })
        else { throw LocalReclaimError.unsafePath }
        let useWorkspace = preview.workspaceAuthoritativePaths.contains(path)
        let remote = try await LocalReclaimInventory.remote(
            endpoint: preview.remote, paths: [path], workspaceAuthoritativePaths: useWorkspace ? [path] : []
        ) { _, entries, bytes, _ in onWork(entries, bytes) }
        guard LocalReclaimInventory.matches(expected, remote: remote[path], workspaceAuthoritative: useWorkspace) else {
            throw LocalReclaimError.remoteMismatch
        }
        return expected
    }

    static func verify(
        _ preview: LocalReclaimPreview, path: String, root: URL, relative: String,
        expectedLocal: ReclaimManifest? = nil, onWork: @escaping @Sendable (Int, UInt64) -> Void = { _, _ in }
    ) async throws {
        let expected = try await verifyRemote(preview, path: path, onWork: onWork)
        let current = try await Task.detached(priority: .utility) {
            try LocalReclaimInventory.local(root: root, relative: relative, onWork: onWork)
        }.value
        guard current == (expectedLocal ?? expected) else { throw LocalReclaimError.changed }
    }

    /// Finder may change filesystem metadata as part of trashing an item. Check the entire
    /// moved tree's content and record its new identities for the subsequent permanent removal.
    static func captureMoved(
        _ preview: LocalReclaimPreview, path: String, root: URL, relative: String,
        onWork: @escaping @Sendable (Int, UInt64) -> Void = { _, _ in }
    ) async throws -> ReclaimManifest {
        let expected = try await verifyRemote(preview, path: path, onWork: onWork)
        let current = try await Task.detached(priority: .utility) {
            try LocalReclaimInventory.local(root: root, relative: relative, onWork: onWork)
        }.value
        guard current.mapValues(\.content) == expected.mapValues(\.content) else {
            throw LocalReclaimError.changed
        }
        return current
    }

    /// Recheck immediately before changing the local filesystem. The operation is also used by disposable tests.
    static func modifyVerified(
        _ preview: LocalReclaimPreview, path: String, root: URL, relative: String,
        expectedLocal: ReclaimManifest? = nil, onWork: @escaping @Sendable (Int, UInt64) -> Void = { _, _ in },
        operation: @Sendable @escaping (URL) throws -> URL?
    ) async throws -> URL? {
        try await Task.detached(priority: .utility) {
            guard let expected = expectedLocal ?? preview.manifests[path],
                  try LocalReclaimInventory.local(root: root, relative: relative, onWork: onWork) == expected
            else {
                throw LocalReclaimError.changed
            }
            let url = try LocalReclaimInventory.candidate(root: root, relative: relative)
            return try operation(url)
        }.value
    }
}
