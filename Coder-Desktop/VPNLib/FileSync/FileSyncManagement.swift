internal import MutagenProto
import Foundation

public extension MutagenDaemon {
    func refreshSessions() async {
        guard case .running = state else { return }
        let directory = mutagenDataDirectory
        let sessions: Synchronization_ListResponse
        do {
            sessions = try await client!.sync.list(Synchronization_ListRequest.with { req in
                req.selection = .with { selection in
                    selection.all = true
                }
            })
        } catch {
            guard case .running = state, mutagenDataDirectory == directory else { return }
            state = .failed(.grpcFailure(error))
            return
        }
        guard case .running = state, mutagenDataDirectory == directory else { return }
        sessionState = sessions.sessionStates.map { FileSyncSession(state: $0) }
    }

    func createSession(
        arg: CreateSyncSessionRequest,
        promptCallback: (@MainActor (String) -> Void)? = nil
    ) async throws(DaemonError) {
        guard !stagingExclusionMigration, !reclaimingLocalSpace else {
            throw .sessionUpdateFailure("An exclusion migration is already in progress.")
        }
        if !arg.exclusionPatterns.isEmpty {
            try validateExclusions(patterns: arg.exclusionPatterns, alpha: arg.alpha.path, beta: arg.beta.path)
        }
        if case .stopped = state {
            do throws(DaemonError) {
                try await start()
            } catch {
                state = .failed(error)
                throw error
            }
        }
        guard case .running = state else { throw .daemonNotRunning }
        let specification = Synchronization_CreationSpecification.with {
            $0.alpha = arg.alpha.mutagenURL
            $0.beta = arg.beta.mutagenURL
            $0.configuration = .with {
                $0.ignoreVcsmode = arg.syncsVCSMetadata ? .propagate : .ignore
                if !arg.exclusionPatterns.isEmpty {
                    $0.ignores = arg.exclusionPatterns
                    $0.ignoreSyntax = .mutagen
                }
            }
            $0.configurationAlpha = Synchronization_Configuration()
            $0.configurationBeta = Synchronization_Configuration()
        }
        _ = try await createSession(specification: specification, promptCallback: promptCallback)
        await refreshSessions()
    }

    private func createSession(
        specification: Synchronization_CreationSpecification,
        promptCallback: (@MainActor (String) -> Void)?
    ) async throws(DaemonError) -> String {
        guard case .running = state else { throw .daemonNotRunning }
        return try await withPrompter(promptCallback: promptCallback) { promptID throws(DaemonError) in
            let req = Synchronization_CreateRequest.with {
                $0.prompter = promptID
                $0.specification = specification
            }
            do {
                return try await client!.sync.create(req, options: .timeout(sessionMgmtReqTimeout * 4)).session
            } catch {
                throw .grpcFailure(error)
            }
        }
    }

    func updateSessionMetadata(
        id: String,
        syncsVCSMetadata: Bool,
        promptCallback: (@MainActor (String) -> Void)? = nil
    ) async throws(DaemonError) {
        guard !stagingExclusionMigration, !reclaimingLocalSpace else {
            throw .sessionUpdateFailure("An exclusion migration is already in progress.")
        }
        await refreshSessions()
        guard case .running = state else { throw .daemonNotRunning }
        guard let original = sessionState.first(where: { $0.id == id }) else {
            throw .sessionUpdateFailure("The original sync session could not be found. Refresh and try again.")
        }
        guard original.syncsVCSMetadata != syncsVCSMetadata else { return }

        // A paused replacement can survive an interrupted migration. Reuse it on retry.
        let replacement = sessionState.first { $0.replacesSessionID == id }
        if let replacement, replacement.rawSession.labels[FileSyncSession.exclusionBackupLabel] != nil {
            throw .sessionUpdateFailure("Finish the pending exclusion migration before editing Git metadata.")
        }
        if let replacement, replacement.syncsVCSMetadata != syncsVCSMetadata {
            throw .sessionUpdateFailure("Finish the previous metadata update before changing the setting again.")
        }
        let shouldResume = replacement.map {
            $0.rawSession.labels[FileSyncSession.resumeReplacementLabel] == "true"
        } ?? !original.rawSession.paused

        if !original.rawSession.paused {
            try await flushForMetadataUpdate(original, promptCallback: promptCallback)
        }

        let replacementID: String = if let replacement {
            replacement.id
        } else {
            try await createMetadataReplacement(
                original: original,
                syncsVCSMetadata: syncsVCSMetadata,
                shouldResume: shouldResume,
                promptCallback: promptCallback
            )
        }
        try await finishMetadataUpdate(original: original, replacementID: replacementID, shouldResume: shouldResume)
    }

    private func flushForMetadataUpdate(
        _ original: FileSyncSession,
        promptCallback: (@MainActor (String) -> Void)?
    ) async throws(DaemonError) {
        guard case .ok = original.status, original.errors.isEmpty else {
            throw .sessionUpdateFailure("Wait for the sync session to finish and resolve any conflicts first.")
        }
        // Complete pending changes before replacing the session's synchronization history.
        try await withPrompter(promptCallback: promptCallback) { promptID throws(DaemonError) in
            do {
                _ = try await client!.sync.flush(Synchronization_FlushRequest.with {
                    $0.prompter = promptID
                    $0.selection = .with { $0.specifications = [original.id] }
                }, options: .timeout(sessionMgmtReqTimeout * 4))
            } catch {
                throw .grpcFailure(error)
            }
        }
        await refreshSessions()
        guard case .running = state else { throw .daemonNotRunning }
        guard let current = sessionState.first(where: { $0.id == original.id }),
              case .ok = current.status, current.errors.isEmpty
        else {
            throw .sessionUpdateFailure("Resolve conflicts, then retry when the session is watching.")
        }
    }

    internal func createMetadataReplacement(
        original: FileSyncSession,
        syncsVCSMetadata: Bool,
        shouldResume: Bool,
        exclusionPatterns: [String]? = nil,
        exclusionBackup: String? = nil,
        promptCallback: (@MainActor (String) -> Void)?
    ) async throws(DaemonError) -> String {
        // Mutagen cannot edit VCS mode in place. Keep the original until the replacement exists.
        // The replacement starts paused so the two sessions cannot synchronize the same paths.
        let spec = Synchronization_CreationSpecification.with {
            $0.alpha = original.rawSession.alpha
            $0.beta = original.rawSession.beta
            $0.configuration = original.rawSession.configuration
            if let exclusionPatterns {
                $0.configuration.ignores = exclusionPatterns
                $0.configuration.ignoreSyntax = .mutagen
            } else {
                $0.configuration.ignoreVcsmode = syncsVCSMetadata ? .propagate : .ignore
            }
            $0.configurationAlpha = original.rawSession.configurationAlpha
            $0.configurationBeta = original.rawSession.configurationBeta
            $0.name = original.rawSession.name
            $0.labels = original.rawSession.labels
            $0.labels[FileSyncSession.replacesSessionLabel] = original.id
            $0.labels[FileSyncSession.resumeReplacementLabel] = shouldResume ? "true" : "false"
            if let exclusionBackup {
                $0.labels[FileSyncSession.exclusionBackupLabel] = exclusionBackup
            } else {
                $0.labels.removeValue(forKey: FileSyncSession.exclusionBackupLabel)
            }
            $0.paused = true
        }
        let id = try await createSession(specification: spec, promptCallback: promptCallback)
        await refreshSessions()
        return id
    }

    internal func finishMetadataUpdate(
        original: FileSyncSession,
        replacementID: String,
        shouldResume: Bool
    ) async throws(DaemonError) {
        guard case .running = state else { throw .daemonNotRunning }
        guard sessionState.contains(where: { $0.id == replacementID && $0.rawSession.paused }) else {
            throw .sessionUpdateFailure("The paused replacement could not be verified. Refresh and try again.")
        }
        if !original.rawSession.paused { try await pauseSessions(ids: [original.id]) }
        guard case .running = state else { throw .daemonNotRunning }
        guard sessionState.contains(where: { $0.id == original.id && $0.rawSession.paused }) else {
            throw .sessionUpdateFailure("The original session could not be paused. Refresh and try again.")
        }
        try await deleteSessions(ids: [original.id])
        guard case .running = state else { throw .daemonNotRunning }
        guard !sessionState.contains(where: { $0.id == original.id }) else {
            throw .sessionUpdateFailure("The original session could not be removed. Refresh and try again.")
        }
        if shouldResume {
            do {
                // The original has been retired and the replacement verified.
                // Skip the public migration-in-progress guard for this internal resume.
                try await resumeValidatedSessions(ids: [replacementID])
            } catch {
                throw .sessionUpdateFailure("The replacement was created but could not resume. Resume it in File Sync.")
            }
        }
    }

    func deleteSessions(ids: [String]) async throws(DaemonError) {
        guard !reclaimingLocalSpace else {
            throw .sessionUpdateFailure("Local space reclamation is in progress.")
        }
        // Terminating sessions does not require prompting, according to the
        // Mutagen CLI
        try await withPrompter(allowPrompts: false) { promptID throws(DaemonError) in
            guard case .running = state else { return }
            do {
                _ = try await client!.sync.terminate(Synchronization_TerminateRequest.with { req in
                    req.prompter = promptID
                    req.selection = .with { selection in
                        selection.specifications = ids
                    }
                }, options: .timeout(sessionMgmtReqTimeout))
            } catch {
                throw .grpcFailure(error)
            }
        }
        await refreshSessions()
        if sessionState.isEmpty {
            // Last session was deleted, stop the daemon
            await stop()
        }
    }

    func pauseSessions(ids: [String]) async throws(DaemonError) {
        guard !reclaimingLocalSpace else {
            throw .sessionUpdateFailure("Local space reclamation is in progress.")
        }
        // Pausing sessions does not require prompting, according to the
        // Mutagen CLI
        try await withPrompter(allowPrompts: false) { promptID throws(DaemonError) in
            guard case .running = state else { return }
            do {
                _ = try await client!.sync.pause(Synchronization_PauseRequest.with { req in
                    req.prompter = promptID
                    req.selection = .with { selection in
                        selection.specifications = ids
                    }
                }, options: .timeout(sessionMgmtReqTimeout))
            } catch {
                throw .grpcFailure(error)
            }
        }
        await refreshSessions()
    }

    private func checkNoPendingReplacement(ids: [String]) async throws(DaemonError) {
        guard !stagingExclusionMigration, !reclaimingLocalSpace else {
            throw .sessionUpdateFailure("An exclusion migration is already in progress.")
        }
        await refreshSessions()
        guard case .running = state else { return }
        let sessionIDs = Set(sessionState.map(\.id))
        for session in sessionState {
            if let original = session.replacesSessionID, sessionIDs.contains(original),
               ids.contains(original) || ids.contains(session.id)
            {
                throw .sessionUpdateFailure(
                    "Finish or cancel the pending session migration before resuming or resetting it."
                )
            }
        }
    }

    func resumeSessions(ids: [String]) async throws(DaemonError) {
        try await checkNoPendingReplacement(ids: ids)
        try await resumeValidatedSessions(ids: ids)
    }

    private func resumeValidatedSessions(ids: [String]) async throws(DaemonError) {
        // Resuming sessions does use prompting, as it may start a new SSH connection
        try await withPrompter(allowPrompts: true) { promptID throws(DaemonError) in
            guard case .running = state else { return }
            do {
                _ = try await client!.sync.resume(Synchronization_ResumeRequest.with { req in
                    req.prompter = promptID
                    req.selection = .with { selection in
                        selection.specifications = ids
                    }
                }, options: .timeout(sessionMgmtReqTimeout))
            } catch {
                throw .grpcFailure(error)
            }
        }
        await refreshSessions()
    }

    func resetSessions(ids: [String]) async throws(DaemonError) {
        try await checkNoPendingReplacement(ids: ids)
        // Resetting a session involves pausing & resuming, so it does use prompting
        try await withPrompter(allowPrompts: true) { promptID throws(DaemonError) in
            guard case .running = state else { return }
            do {
                _ = try await client!.sync.reset(Synchronization_ResetRequest.with { req in
                    req.prompter = promptID
                    req.selection = .with { selection in
                        selection.specifications = ids
                    }
                }, options: .timeout(sessionMgmtReqTimeout))
            } catch {
                throw .grpcFailure(error)
            }
        }
        await refreshSessions()
    }
}

public struct CreateSyncSessionRequest {
    public let alpha: Endpoint
    public let beta: Endpoint
    public let syncsVCSMetadata: Bool
    public let exclusionPatterns: [String]

    public init(alpha: Endpoint, beta: Endpoint, syncsVCSMetadata: Bool = false, exclusionPatterns: [String] = []) {
        self.alpha = alpha
        self.beta = beta
        self.syncsVCSMetadata = syncsVCSMetadata
        self.exclusionPatterns = exclusionPatterns
    }
}

public struct Endpoint: Sendable {
    public let path: String
    public let protocolKind: ProtocolKind

    public init(path: String, protocolKind: ProtocolKind) {
        self.path = path
        self.protocolKind = protocolKind
    }

    public enum ProtocolKind: Sendable {
        case local
        case ssh(host: String)
    }

    var mutagenURL: Url_URL {
        switch protocolKind {
        case .local:
            .with { url in
                url.path = path
                url.protocol = .local
            }
        case let .ssh(host):
            .with { url in
                url.path = path
                url.protocol = .ssh
                url.host = host
            }
        }
    }
}
