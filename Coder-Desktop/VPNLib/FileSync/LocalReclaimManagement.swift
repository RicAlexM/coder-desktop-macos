internal import MutagenProto
import Foundation

public extension MutagenDaemon {
    func previewLocalReclaim(
        id: String, workspaceAuthority: WorkspaceReclaimPolicy, progress: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimPreview {
        let session = try await reclaimSession(id: id, checkOverlaps: false)
        let raw = session.rawSession
        let remote = Endpoint(
            path: raw.beta.path, protocolKind: raw.beta.protocol == .local ? .local : .ssh(host: raw.beta.host)
        )
        let preview = try await LocalReclaimEngine.preview(
            sessionID: id, configuration: raw.serializedData(), localPath: raw.alpha.path,
            remote: remote, patterns: session.exclusionPatterns,
            workspaceAuthority: workspaceAuthority, progress: progress
        )
        try await verifyReclaimSession(preview, checkOverlaps: false)
        do {
            try await verifyReclaimSession(preview)
            return preview
        } catch {
            return preview.blocked(by: error.localizedDescription)
        }
    }

    // swiftlint:disable:next function_body_length
    func moveExcludedToTrash(
        preview: LocalReclaimPreview, paths: Set<String>, progress: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimReceipt {
        guard !reclaimingLocalSpace, !stagingExclusionMigration, !paths.isEmpty, preview.blocker == nil else {
            throw LocalReclaimError.unavailable
        }
        reclaimingLocalSpace = true
        defer { reclaimingLocalSpace = false }
        try await verifyReclaimSession(preview)
        let trash = try FileManager.default.url(
            for: .trashDirectory, in: .userDomainMask, appropriateFor: preview.root, create: true
        )
        let trashRoot = try LocalReclaimInventory.canonicalRoot(trash.path)
        try ensureTrashOutsideSyncs(trashRoot)
        var moved: [LocalReclaimReceipt.Item] = []
        var trashManifests: [String: ReclaimManifest] = [:]
        var issue: String?
        let tracker = ReclaimProgressTracker(
            title: "Moving verified files to Trash",
            estimates: Dictionary(uniqueKeysWithValues: preview.manifests.filter { paths.contains($0.key) }.map {
                ($0.key, ReclaimProgressTracker.estimate(
                    manifest: $0.value, localChecks: 3, remoteChecks: 2,
                    preferWorkspace: preview.workspaceAuthoritativePaths.contains($0.key)
                ))
            }), report: progress
        )
        for path in paths.sorted() {
            tracker.advance(path: path)
            let onWork: @Sendable (Int, UInt64) -> Void = { entries, bytes in
                tracker.advance(path: path, entries: entries, bytes: bytes)
            }
            do {
                try await LocalReclaimEngine.verify(
                    preview, path: path, root: preview.root, relative: path, onWork: onWork
                )
                try await verifyReclaimSession(preview)
                try ensureTrashOutsideSyncs(trashRoot)
                let trashed = try await LocalReclaimEngine.modifyVerified(
                    preview, path: path, root: preview.root, relative: path, onWork: onWork
                ) { source in
                    var destination: NSURL?
                    try FileManager.default.trashItem(at: source, resultingItemURL: &destination)
                    return destination as URL?
                }
                guard let destination = trashed else {
                    throw LocalReclaimError.configuration(
                        "A path was moved to Trash, but its destination could not be verified."
                    )
                }
                let item = LocalReclaimReceipt.Item(
                    path: path, allocatedBytes: preview.items.first { $0.path == path }?.allocatedBytes ?? 0,
                    trashURL: trashRoot.appending(path: destination.lastPathComponent)
                )
                moved.append(item)
                guard try LocalReclaimInventory.canonicalRoot(destination.deletingLastPathComponent().path).path ==
                    trashRoot.path else { throw LocalReclaimError.unsafePath }
                trashManifests[path] = try await LocalReclaimEngine.captureMoved(
                    preview, path: path, root: trashRoot, relative: item.trashURL.lastPathComponent, onWork: onWork
                )
                tracker.advance(path: path, done: true)
            } catch {
                issue = error.localizedDescription
                break
            }
        }
        return .init(items: moved, issue: issue, preview: preview, trashRoot: trashRoot,
                     trashManifests: trashManifests)
    }

    /// Purge just the receipts the user has reviewed. Never empty the system Trash.
    func permanentlyRemoveExcluded(
        receipt: LocalReclaimReceipt, progress: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimReceipt {
        guard !reclaimingLocalSpace, !stagingExclusionMigration, receipt.issue == nil, !receipt.items.isEmpty else {
            throw LocalReclaimError.unavailable
        }
        reclaimingLocalSpace = true
        defer { reclaimingLocalSpace = false }
        var remaining = receipt.items
        var issue: String?
        let tracker = ReclaimProgressTracker(
            title: "Verifying and permanently removing local copies",
            estimates: Dictionary(uniqueKeysWithValues: receipt.trashManifests.map {
                ($0.key, ReclaimProgressTracker.estimate(
                    manifest: $0.value, localChecks: 2, remoteChecks: 1,
                    preferWorkspace: receipt.preview.workspaceAuthoritativePaths.contains($0.key)
                ))
            }), report: progress
        )
        for item in receipt.items {
            tracker.advance(path: item.path)
            let onWork: @Sendable (Int, UInt64) -> Void = { entries, bytes in
                tracker.advance(path: item.path, entries: entries, bytes: bytes)
            }
            do {
                guard let manifest = receipt.trashManifests[item.path] else { throw LocalReclaimError.changed }
                try await LocalReclaimEngine.verify(
                    receipt.preview, path: item.path, root: receipt.trashRoot,
                    relative: item.trashURL.lastPathComponent, expectedLocal: manifest, onWork: onWork
                )
                try await verifyReclaimSession(receipt.preview)
                try ensureTrashOutsideSyncs(receipt.trashRoot)
                _ = try await LocalReclaimEngine.modifyVerified(
                    receipt.preview, path: item.path, root: receipt.trashRoot,
                    relative: item.trashURL.lastPathComponent, expectedLocal: manifest, onWork: onWork
                ) { url in
                    try FileManager.default.removeItem(at: url)
                    return nil
                }
                remaining.removeAll { $0.id == item.id }
                tracker.advance(path: item.path, done: true)
            } catch {
                issue = error.localizedDescription
                break
            }
        }
        return .init(items: remaining, issue: issue, preview: receipt.preview, trashRoot: receipt.trashRoot,
                     trashManifests: receipt.trashManifests)
    }

    private func verifyReclaimSession(
        _ preview: LocalReclaimPreview, checkOverlaps: Bool = true
    ) async throws {
        let session = try await reclaimSession(id: preview.sessionID, checkOverlaps: checkOverlaps)
        guard try session.rawSession == Synchronization_Session(serializedBytes: preview.configuration),
              try LocalReclaimInventory.canonicalRoot(session.alphaPath).path == preview.root.path
        else {
            throw LocalReclaimError.changed
        }
    }

    private func reclaimSession(id: String, checkOverlaps: Bool = true) async throws -> FileSyncSession {
        await refreshSessions()
        guard case .running = state, !stagingExclusionMigration,
              let session = sessionState.first(where: { $0.id == id }),
              case .ok = session.status, session.endpointsConnected, session.errors.isEmpty,
              session.supportsExclusionMigration, !session.exclusionPatterns.isEmpty
        else {
            throw LocalReclaimError.configuration("Use a connected, conflict-free session with active exclusion rules.")
        }
        let raw = session.rawSession
        guard raw.alpha.protocol == .local, [.local, .ssh].contains(raw.beta.protocol),
              raw.beta.path.hasPrefix("/"), raw.beta.user.isEmpty, raw.beta.port == 0,
              raw.beta.environment.isEmpty, raw.beta.parameters.isEmpty
        else {
            throw LocalReclaimError.configuration("This endpoint configuration cannot be safely verified.")
        }
        try validateExclusions(patterns: session.exclusionPatterns, alpha: raw.alpha.path, beta: raw.beta.path)
        guard !reclaimEndpointsOverlap(raw.alpha, raw.beta) else {
            throw LocalReclaimError.configuration("The local and workspace roots overlap.")
        }
        if checkOverlaps { try ensureReclaimNoOverlap(raw) }
        return session
    }

    private func ensureReclaimNoOverlap(_ raw: Synchronization_Session) throws {
        let source = [raw.alpha, raw.beta]
        for saved in try reclaimKnownSessions() where saved.session.identifier != raw.identifier || saved.external {
            if source.contains(where: { endpoint in
                [saved.session.alpha, saved.session.beta].contains { reclaimEndpointsOverlap(endpoint, $0) }
            }) {
                throw LocalReclaimError.configuration(
                    "Another saved sync overlaps this folder, including paused sessions. " +
                        "Retire or reconfigure that session before reclaiming space."
                )
            }
        }
    }

    private func reclaimEndpointsOverlap(_ a: Url_URL, _ b: Url_URL) -> Bool {
        a.protocol == b.protocol && a.host.caseInsensitiveCompare(b.host) == .orderedSame &&
            exclusionPathsOverlap(a.path, b.path, local: a.protocol == .local)
    }

    private func ensureTrashOutsideSyncs(_ trash: URL) throws {
        for saved in try reclaimKnownSessions() {
            for endpoint in [saved.session.alpha, saved.session.beta] where endpoint.protocol == .local {
                if exclusionPathsOverlap(endpoint.path, trash.path, local: true) {
                    throw LocalReclaimError.configuration("The macOS Trash overlaps a synchronized folder.")
                }
            }
        }
    }

    private func reclaimKnownSessions() throws -> [(session: Synchronization_Session, external: Bool)] {
        let manager = FileManager.default
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        var directories = [
            support.appending(path: "Coder Desktop/Mutagen"),
            support.appending(path: "Coder Desktop Fork/Mutagen"),
            manager.homeDirectoryForCurrentUser.appending(path: ".mutagen"),
        ]
        if let custom = ProcessInfo.processInfo.environment["MUTAGEN_DATA_DIRECTORY"], !custom.isEmpty {
            directories.append(URL(fileURLWithPath: custom))
        }
        var result = sessionState.map { (session: $0.rawSession, external: false) }
        for directory in directories where directory.resolvingSymlinksInPath() !=
            mutagenDataDirectory.resolvingSymlinksInPath()
        {
            let sessions = directory.appending(path: "sessions")
            let files: [URL]
            do {
                files = try manager.contentsOfDirectory(
                    at: sessions, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
                )
            } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                error.code == NSFileReadNoSuchFileError
            {
                continue
            } catch {
                throw LocalReclaimError.configuration("Could not inspect other saved sync sessions: " +
                    error.localizedDescription)
            }
            for file in files where file.lastPathComponent.hasPrefix("sync_") {
                let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
                    throw LocalReclaimError.unsafePath
                }
                let session = try Synchronization_Session(serializedBytes: Data(contentsOf: file))
                guard session.identifier == file.lastPathComponent else { throw LocalReclaimError.unsafePath }
                result.append((session: session, external: true))
            }
        }
        return result
    }
}
