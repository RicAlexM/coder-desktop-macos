#if DEBUG
    import Combine
    import Foundation
    import VPNLib

    @MainActor
    final class PreviewFileSync: FileSyncDaemon {
        var logFile: URL = .init(filePath: "~/log.txt")

        @Published var sessionState: [VPNLib.FileSyncSession]
        @Published var state: DaemonState = .running

        init(sessions: [VPNLib.FileSyncSession] = []) {
            sessionState = sessions
        }

        func refreshSessions() async {}

        func inspectGitMetadata(alpha _: Endpoint, beta _: Endpoint) async throws -> GitMetadataPreflight {
            .empty
        }

        func tryStart() async {
            state = .running
        }

        func stop() async {
            state = .stopped
        }

        func createSession(
            arg: CreateSyncSessionRequest,
            promptCallback _: (@MainActor (String) -> Void)?
        ) async throws(DaemonError) {
            sessionState.append(.init(reviewID: UUID().uuidString, request: arg))
        }

        func deleteSessions(ids: [String]) async throws(DaemonError) {
            sessionState.removeAll { ids.contains($0.id) }
        }

        func updateSessionMetadata(
            id: String,
            syncsVCSMetadata: Bool,
            promptCallback _: (@MainActor (String) -> Void)?
        ) async throws(DaemonError) {
            guard let index = sessionState.firstIndex(where: { $0.id == id }) else { return }
            let session = sessionState[index]
            sessionState[index] = .init(
                reviewID: session.id,
                request: .init(
                    alpha: .init(path: session.alphaPath, protocolKind: .local),
                    beta: .init(path: session.betaPath, protocolKind: .ssh(host: session.agentHost)),
                    syncsVCSMetadata: syncsVCSMetadata, exclusionPatterns: session.exclusionPatterns
                ),
                sizeBytes: session.localSize.sizeBytes,
                paused: session.status.isResumable
            )
        }

        // swiftlint:disable:next function_parameter_count
        func stageExclusionMigration(
            id: String, expectedPatterns: [String], patterns: [String], syncsVCSMetadata: Bool,
            allowUnlistedProblems _: Bool,
            promptCallback _: (@MainActor (String) -> Void)?
        ) async throws(DaemonError) {
            guard let index = sessionState.firstIndex(where: {
                $0.id == id && $0.exclusionPatterns == expectedPatterns
            }) else {
                throw .sessionUpdateFailure("The session configuration changed.")
            }
            let session = sessionState[index]
            sessionState[index] = .init(
                reviewID: UUID().uuidString,
                request: .init(
                    alpha: .init(path: session.alphaPath, protocolKind: .local),
                    beta: .init(path: session.betaPath, protocolKind: .ssh(host: session.agentHost)),
                    syncsVCSMetadata: syncsVCSMetadata, exclusionPatterns: patterns
                ),
                sizeBytes: session.localSize.sizeBytes, paused: true
            )
        }

        func pauseSessions(ids _: [String]) async throws(DaemonError) {}

        func resumeSessions(ids _: [String]) async throws(DaemonError) {}

        func resetSessions(ids _: [String]) async throws(DaemonError) {}
    }
#endif
