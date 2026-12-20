import Foundation
import SwiftUI

@MainActor
public protocol FileSyncDaemon: ObservableObject {
    var state: DaemonState { get }
    var sessionState: [FileSyncSession] { get }
    var logFile: URL { get }
    func tryStart() async
    func stop() async
    func refreshSessions() async
    func createSession(
        arg: CreateSyncSessionRequest,
        promptCallback: (@MainActor (String) -> Void)?
    ) async throws(DaemonError)
    func updateSessionMetadata(
        id: String,
        syncsVCSMetadata: Bool,
        promptCallback: (@MainActor (String) -> Void)?
    ) async throws(DaemonError)
    func stageExclusionMigration(
        id: String, expectedPatterns: [String], patterns: [String], syncsVCSMetadata: Bool,
        promptCallback: (@MainActor (String) -> Void)?
    ) async throws(DaemonError)
    func inspectGitMetadata(alpha: Endpoint, beta: Endpoint) async throws -> GitMetadataPreflight
    func previewLocalReclaim(id: String) async throws -> LocalReclaimPreview
    func moveExcludedToTrash(preview: LocalReclaimPreview, paths: Set<String>) async throws -> LocalReclaimReceipt
    func permanentlyRemoveExcluded(receipt: LocalReclaimReceipt) async throws -> LocalReclaimReceipt
    func deleteSessions(ids: [String]) async throws(DaemonError)
    func pauseSessions(ids: [String]) async throws(DaemonError)
    func resumeSessions(ids: [String]) async throws(DaemonError)
    func resetSessions(ids: [String]) async throws(DaemonError)
}

public extension FileSyncDaemon {
    func previewLocalReclaim(id _: String) async throws -> LocalReclaimPreview {
        throw LocalReclaimError.unavailable
    }

    func moveExcludedToTrash(preview _: LocalReclaimPreview, paths _: Set<String>) async throws -> LocalReclaimReceipt {
        throw LocalReclaimError.unavailable
    }

    func permanentlyRemoveExcluded(receipt _: LocalReclaimReceipt) async throws -> LocalReclaimReceipt {
        throw LocalReclaimError.unavailable
    }

    func stageExclusionMigration(
        id _: String, expectedPatterns _: [String], patterns _: [String], syncsVCSMetadata _: Bool,
        promptCallback _: (@MainActor (String) -> Void)?
    ) async throws(DaemonError) {
        throw .sessionUpdateFailure("Exclusion migration is unavailable for this daemon.")
    }

    func inspectGitMetadata(alpha: Endpoint, beta: Endpoint) async throws -> GitMetadataPreflight {
        try await GitMetadataPreflight.inspect(alpha: alpha, beta: beta)
    }
}
