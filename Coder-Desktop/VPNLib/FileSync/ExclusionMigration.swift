internal import MutagenProto
import Darwin
import Foundation

public extension MutagenDaemon {
    /// Stage the replacement paused, retire its predecessor, then restore the prior running state.
    /// Excluded files are retained on both endpoints.
    func stageExclusionMigration(
        id: String, expectedPatterns: [String], patterns: [String], syncsVCSMetadata: Bool,
        allowUnlistedProblems: Bool = false,
        promptCallback: (@MainActor (String) -> Void)? = nil
    ) async throws(DaemonError) {
        guard !stagingExclusionMigration, !reclaimingLocalSpace else {
            throw .sessionUpdateFailure("An exclusion migration is already in progress.")
        }
        stagingExclusionMigration = true
        defer { stagingExclusionMigration = false }
        await refreshSessions()
        guard case .running = state else { throw .daemonNotRunning }
        guard let original = sessionState.first(where: { $0.id == id }), original.exclusionPatterns == expectedPatterns
        else {
            throw .sessionUpdateFailure("The session configuration changed. Refresh and preview the exclusions again.")
        }
        guard original.syncsVCSMetadata == syncsVCSMetadata else {
            throw .sessionUpdateFailure("Save Git metadata and exclusion changes separately.")
        }
        guard original.supportsExclusionMigration else {
            throw .sessionUpdateFailure(ExclusionError.unsupportedSession.localizedDescription)
        }
        try validateExclusions(
            patterns: patterns, alpha: original.rawSession.alpha.path, beta: original.rawSession.beta.path
        )
        try ensureNoOverlappingSession(original)
        let replacementID = try await prepareExclusionReplacement(
            original: original, patterns: patterns, syncsVCSMetadata: syncsVCSMetadata,
            allowUnlistedProblems: allowUnlistedProblems, promptCallback: promptCallback
        )
        guard let replacement = sessionState.first(where: { $0.id == replacementID }) else {
            throw .sessionUpdateFailure("The replacement session could not be retrieved.")
        }
        let shouldResume = replacement.rawSession.labels[FileSyncSession.resumeReplacementLabel] == "true"
        try await finishMetadataUpdate(original: original, replacementID: replacementID, shouldResume: shouldResume)
    }

    internal func prepareExclusionReplacement(
        original: FileSyncSession, patterns: [String], syncsVCSMetadata: Bool,
        allowUnlistedProblems: Bool = false,
        promptCallback: (@MainActor (String) -> Void)?
    ) async throws(DaemonError) -> String {
        let replacements = sessionState.filter { $0.replacesSessionID == original.id }
        guard replacements.count <= 1 else {
            throw .sessionUpdateFailure("Multiple paused replacements require review before continuing.")
        }
        if let replacement = replacements.first {
            guard replacement.rawSession.paused, replacement.exclusionPatterns == patterns,
                  replacement.syncsVCSMetadata == syncsVCSMetadata,
                  let backup = replacement.rawSession.labels[FileSyncSession.exclusionBackupLabel]
            else { throw .sessionUpdateFailure("Resolve the previous paused migration first.") }
            try verifyExclusionBackup(id: backup, original: original)
            let resume = replacement.rawSession.labels[FileSyncSession.resumeReplacementLabel]
            guard resume == "true" || resume == "false" else {
                throw .sessionUpdateFailure("The pending migration has an invalid resume setting.")
            }
            try verifyExclusionReplacement(
                replacement, original: original, patterns: patterns, backup: backup, shouldResume: resume == "true"
            )
            return replacement.id
        }
        try ensureMigrationReady(original: original, patterns: patterns, allowUnlistedProblems: allowUnlistedProblems)
        let backup = try saveExclusionBackup(original: original)
        let shouldResume = !original.rawSession.paused
        let replacementID = try await createMetadataReplacement(
            original: original, syncsVCSMetadata: syncsVCSMetadata, shouldResume: shouldResume,
            exclusionPatterns: patterns, exclusionBackup: backup, promptCallback: promptCallback
        )
        guard let replacement = sessionState.first(where: { $0.id == replacementID }) else {
            throw .sessionUpdateFailure("The replacement configuration could not be retrieved.")
        }
        try verifyExclusionReplacement(
            replacement, original: original, patterns: patterns, backup: backup, shouldResume: shouldResume
        )
        return replacementID
    }

    private func ensureMigrationReady(
        original: FileSyncSession, patterns: [String], allowUnlistedProblems: Bool
    ) throws(DaemonError) {
        guard original.endpointsConnected else {
            throw .sessionUpdateFailure("Resume this sync and wait for both endpoints to connect.")
        }
        guard case .ok = original.status else {
            throw .sessionUpdateFailure("Wait for scanning to finish and resolve any conflicts before applying rules.")
        }
        let compiled: [ExclusionPattern]
        do {
            compiled = try ExclusionPattern.compile(patterns)
        } catch {
            throw .sessionUpdateFailure(error.localizedDescription)
        }
        try Self.checkExclusionMigrationProblems(
            original.errors, patterns: compiled, allowUnlistedProblems: allowUnlistedProblems
        )
    }

    internal static func checkExclusionMigrationProblems(
        _ errors: [FileSyncError], patterns: [ExclusionPattern], allowUnlistedProblems: Bool
    ) throws(DaemonError) {
        var uncoveredPaths = Set<String>()
        for error in errors {
            switch error {
            case let .problem(_, _, path, _):
                // The replacement starts with a fresh two-way-safe baseline.
                // Covered scan and transition paths will be ignored on both endpoints.
                guard ExclusionPattern.excludesProblemPath(path, using: patterns) else {
                    guard !path.isEmpty else {
                        throw .sessionUpdateFailure(
                            "Resolve the sync problem before applying rules. " + error.description
                        )
                    }
                    uncoveredPaths.insert(path)
                    continue
                }
            case .generic:
                throw .sessionUpdateFailure("Resolve the sync problem before applying rules. " + error.description)
            case .excludedProblems:
                continue
            }
        }
        if !uncoveredPaths.isEmpty {
            throw .uncoveredExclusionProblems(paths: uncoveredPaths.sorted())
        }
        try checkUnlistedProblems(errors, allowUnlistedProblems: allowUnlistedProblems)
    }

    private static func checkUnlistedProblems(
        _ errors: [FileSyncError], allowUnlistedProblems: Bool
    ) throws(DaemonError) {
        for error in errors {
            guard case let .excludedProblems(endpoint, type, count) = error, count > 0 else { continue }
            let hasListedProblems = errors.contains { listed in
                guard case let .problem(listedEndpoint, listedType, _, _) = listed else { return false }
                return listedEndpoint == endpoint && listedType == type
            }
            // Mutagen caps its problem list. Only proceed after the user has
            // acknowledged unlisted problems and all displayed paths are covered.
            guard allowUnlistedProblems, hasListedProblems else {
                throw .sessionUpdateFailure("Mutagen has additional unlisted sync problems. " +
                    "Review and confirm the migration again before applying rules.")
            }
        }
    }

    private func verifyExclusionReplacement(
        _ replacement: FileSyncSession, original: FileSyncSession, patterns: [String],
        backup: String, shouldResume: Bool
    ) throws(DaemonError) {
        var expected = original.rawSession.configuration
        expected.ignores = patterns
        expected.ignoreSyntax = .mutagen
        var labels = original.rawSession.labels
        labels[FileSyncSession.replacesSessionLabel] = original.id
        labels[FileSyncSession.resumeReplacementLabel] = shouldResume ? "true" : "false"
        labels[FileSyncSession.exclusionBackupLabel] = backup
        let actual = replacement.rawSession
        guard actual.paused, actual.configuration == expected, actual.alpha == original.rawSession.alpha,
              actual.beta == original.rawSession.beta,
              actual.configurationAlpha == original.rawSession.configurationAlpha,
              actual.configurationBeta == original.rawSession.configurationBeta,
              actual.name == original.rawSession.name,
              actual.labels == labels
        else {
            throw .sessionUpdateFailure("The paused replacement configuration does not match the reviewed rules.")
        }
    }

    internal func validateExclusions(patterns: [String], alpha: String, beta: String) throws(DaemonError) {
        do {
            try ExclusionRoot.validate(alpha)
            try ExclusionRoot.validate(beta)
            _ = try ExclusionPattern.compile(patterns)
        } catch { throw .sessionUpdateFailure(error.localizedDescription) }
    }

    private func ensureNoOverlappingSession(_ original: FileSyncSession) throws(DaemonError) {
        for session in sessionState where session.id != original.id && session.replacesSessionID != original.id {
            let endpoints = [session.rawSession.alpha, session.rawSession.beta]
            for source in [original.rawSession.alpha, original.rawSession.beta] {
                for other in endpoints where source.protocol == other.protocol &&
                    source.host.caseInsensitiveCompare(other.host) == .orderedSame
                {
                    if exclusionPathsOverlap(source.path, other.path, local: source.protocol == .local) {
                        throw .sessionUpdateFailure("Another sync session has overlapping endpoints.")
                    }
                }
            }
        }
    }

    internal func exclusionPathsOverlap(_ first: String, _ second: String, local: Bool) -> Bool {
        let firstPath = local ? canonicalLocalPath(first) : normalizedRemotePath(first)
        let secondPath = local ? canonicalLocalPath(second) : normalizedRemotePath(second)
        guard let firstPath, let secondPath else { return true }
        let a = firstPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let b = secondPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return a.isEmpty || b.isEmpty || a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    /// Resolve the nearest existing ancestor so missing roots still compare against their canonical parent.
    private func canonicalLocalPath(_ path: String) -> String? {
        var url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
        var suffix: [String] = []
        while true {
            let path = url.path(percentEncoded: false)
            if let resolved = realpath(path, nil) {
                defer { free(resolved) }
                let ancestor = URL(fileURLWithPath: String(cString: resolved))
                return suffix.reversed().reduce(ancestor) { $0.appending(path: $1) }.path(percentEncoded: false)
            }
            guard errno == ENOENT, path != "/" else { return nil }
            suffix.append(url.lastPathComponent)
            url.deleteLastPathComponent()
        }
    }

    private func normalizedRemotePath(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/")
        guard !parts.contains("..") else { return nil }
        return "/" + parts.filter { $0 != "." }.joined(separator: "/")
    }

    private func saveExclusionBackup(original: FileSyncSession) throws(DaemonError) -> String {
        let id = UUID().uuidString
        let directory = mutagenDataDirectory.appending(path: "exclusion-migration-backups")
        for session in sessionState {
            for endpoint in [session.rawSession.alpha, session.rawSession.beta] where endpoint.protocol == .local {
                if exclusionPathsOverlap(endpoint.path, directory.path(percentEncoded: false), local: true) {
                    throw .sessionUpdateFailure("The configuration backup directory overlaps a synchronized root.")
                }
            }
        }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let file = directory.appending(path: id + ".pb")
            try original.rawSession.serializedData().write(to: file, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path(percentEncoded: false)
            )
            try verifyExclusionBackup(id: id, original: original)
            return id
        } catch {
            throw .sessionUpdateFailure("Could not save and verify the configuration: \(error.localizedDescription)")
        }
    }

    private func verifyExclusionBackup(id: String, original: FileSyncSession) throws(DaemonError) {
        guard UUID(uuidString: id) != nil else { throw .sessionUpdateFailure("Invalid migration backup identifier.") }
        let file = mutagenDataDirectory.appending(path: "exclusion-migration-backups").appending(path: id + ".pb")
        do {
            let backup = try Synchronization_Session(serializedBytes: Data(contentsOf: file))
            guard backup.identifier == original.id, backup.configuration == original.rawSession.configuration,
                  backup.alpha == original.rawSession.alpha, backup.beta == original.rawSession.beta,
                  backup.configurationAlpha == original.rawSession.configurationAlpha,
                  backup.configurationBeta == original.rawSession.configurationBeta
            else { throw DaemonError.sessionUpdateFailure("The migration backup does not match the original session.") }
        } catch { throw .sessionUpdateFailure("Unable to verify the migration backup: \(error.localizedDescription)") }
    }
}
