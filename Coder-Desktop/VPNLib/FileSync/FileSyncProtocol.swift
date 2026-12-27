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
    // swiftlint:disable:next function_parameter_count
    func stageExclusionMigration(
        id: String, expectedPatterns: [String], patterns: [String], syncsVCSMetadata: Bool,
        allowUnlistedProblems: Bool,
        promptCallback: (@MainActor (String) -> Void)?
    ) async throws(DaemonError)
    func inspectGitMetadata(alpha: Endpoint, beta: Endpoint) async throws -> GitMetadataPreflight
    func previewLocalReclaim(
        id: String, workspaceAuthority: WorkspaceReclaimPolicy, progress: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimPreview
    func moveExcludedToTrash(
        preview: LocalReclaimPreview, paths: Set<String>, progress: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimReceipt
    func permanentlyRemoveExcluded(
        receipt: LocalReclaimReceipt, progress: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimReceipt
    func deleteSessions(ids: [String]) async throws(DaemonError)
    func pauseSessions(ids: [String]) async throws(DaemonError)
    func resumeSessions(ids: [String]) async throws(DaemonError)
    func resetSessions(ids: [String]) async throws(DaemonError)
}

public extension FileSyncDaemon {
    func previewLocalReclaim(id: String) async throws -> LocalReclaimPreview {
        try await previewLocalReclaim(id: id, workspaceAuthority: .empty, progress: { _ in })
    }

    func previewLocalReclaim(
        id _: String, workspaceAuthority _: WorkspaceReclaimPolicy, progress _: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimPreview {
        throw LocalReclaimError.unavailable
    }

    func moveExcludedToTrash(preview: LocalReclaimPreview, paths: Set<String>) async throws -> LocalReclaimReceipt {
        try await moveExcludedToTrash(preview: preview, paths: paths, progress: { _ in })
    }

    func moveExcludedToTrash(
        preview _: LocalReclaimPreview, paths _: Set<String>, progress _: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimReceipt {
        throw LocalReclaimError.unavailable
    }

    func permanentlyRemoveExcluded(receipt: LocalReclaimReceipt) async throws -> LocalReclaimReceipt {
        try await permanentlyRemoveExcluded(receipt: receipt, progress: { _ in })
    }

    func permanentlyRemoveExcluded(
        receipt _: LocalReclaimReceipt, progress _: @escaping LocalReclaimProgressHandler
    ) async throws -> LocalReclaimReceipt {
        throw LocalReclaimError.unavailable
    }

    // swiftlint:disable:next function_parameter_count
    func stageExclusionMigration(
        id _: String, expectedPatterns _: [String], patterns _: [String], syncsVCSMetadata _: Bool,
        allowUnlistedProblems _: Bool,
        promptCallback _: (@MainActor (String) -> Void)?
    ) async throws(DaemonError) {
        throw .sessionUpdateFailure("Exclusion migration is unavailable for this daemon.")
    }

    func inspectGitMetadata(alpha: Endpoint, beta: Endpoint) async throws -> GitMetadataPreflight {
        guard case let .ssh(host) = beta.protocolKind else {
            return try await GitMetadataPreflight.inspect(alpha: alpha, beta: beta)
        }
        return try await WorkspaceHostKey.inspect(host: host) {
            try await GitMetadataPreflight.inspect(alpha: alpha, beta: beta)
        } enroll: {
            try await WorkspaceHostKey.enroll(host: host)
        }
    }
}
