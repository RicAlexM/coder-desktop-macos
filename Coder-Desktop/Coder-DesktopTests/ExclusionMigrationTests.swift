import Foundation
import Testing
@testable import VPNLib

extension FileSyncDaemonTests {
    @Test(arguments: [false, true])
    // swiftlint:disable:next function_body_length
    func exclusionMigrationPreservesBothEndpoints(syncsVCS: Bool) async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        let alpha = mutagenAlphaDirectory
        let beta = mutagenBetaDirectory
        let cachePath = ".cache/sentinel"
        let newPath = "repo/node_modules/generated"
        let normalPath = "repo/source.txt"
        let originalRules = ["/.cache"]
        let newRules = originalRules + ["node_modules", "**/.idea/workspace.xml"]
        for (root, contents) in [(alpha, "local"), (beta, "remote")] {
            try FileManager.default.createDirectory(
                at: root.appending(path: ".cache"), withIntermediateDirectories: true
            )
            try contents.write(to: root.appending(path: cachePath), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(
            at: alpha.appending(path: "repo/node_modules"), withIntermediateDirectories: true
        )
        try "generated".write(to: alpha.appending(path: newPath), atomically: true, encoding: .utf8)
        try "source".write(to: alpha.appending(path: normalPath), atomically: true, encoding: .utf8)
        try await daemon.createSession(arg: .init(
            alpha: .init(path: alpha.path(), protocolKind: .local),
            beta: .init(path: beta.path(), protocolKind: .local),
            syncsVCSMetadata: syncsVCS, exclusionPatterns: originalRules
        ))
        let original = try #require(daemon.sessionState.first)
        #expect(original.exclusionPatterns == originalRules)
        #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            return FileManager.default.fileExists(atPath: beta.appending(path: newPath).path())
        })
        let sentinels = [alpha.appending(path: cachePath), beta.appending(path: cachePath),
                         alpha.appending(path: newPath), beta.appending(path: newPath)]
        let bytes = try sentinels.map { try Data(contentsOf: $0) }
        let dates = try sentinels.map(modificationDate)
        #expect(bytes[0] != bytes[1])
        await #expect(throws: DaemonError.self) {
            try await daemon.stageExclusionMigration(id: original.id, expectedPatterns: [], patterns: newRules,
                                                     syncsVCSMetadata: syncsVCS)
        }
        #expect(daemon.sessionState.first?.id == original.id)
        try await stageWhenWatching {
            try await daemon.stageExclusionMigration(id: original.id, expectedPatterns: originalRules,
                                                     patterns: newRules, syncsVCSMetadata: syncsVCS)
        }
        let staged = try #require(daemon.sessionState.first)
        #expect(daemon.sessionState.count == 1)
        #expect(staged.id != original.id)
        #expect(!staged.rawSession.paused)
        #expect(staged.exclusionPatterns == newRules)
        #expect(staged.syncsVCSMetadata == syncsVCS)
        #expect(try sentinels.map { try Data(contentsOf: $0) } == bytes)
        #expect(try sentinels.map(modificationDate) == dates)
        let backupDirectory = mutagenDataDirectory.appending(path: "exclusion-migration-backups")
        let backups = try FileManager.default.contentsOfDirectory(atPath: backupDirectory.path())
        #expect(backups.count == 1)

        try "updated".write(to: alpha.appending(path: normalPath), atomically: true, encoding: .utf8)
        #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(200)) { @MainActor in
            (try? String(contentsOf: beta.appending(path: normalPath), encoding: .utf8)) == "updated"
        })
        #expect(try sentinels.map { try Data(contentsOf: $0) } == bytes)
        #expect(try sentinels.map(modificationDate) == dates)
        // Simulate local absence by moving only a disposable sentinel outside its synchronized root.
        try FileManager.default.moveItem(at: sentinels[0], to: tempDir.appending(path: "saved-local-sentinel"))
        await daemon.stop()
        await daemon.tryStart()
        #expect(daemon.sessionState.first?.exclusionPatterns == newRules)
        try "reconnected".write(to: alpha.appending(path: normalPath), atomically: true, encoding: .utf8)
        #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(200)) { @MainActor in
            (try? String(contentsOf: beta.appending(path: normalPath), encoding: .utf8)) == "reconnected"
        })
        #expect(try Data(contentsOf: sentinels[1]) == bytes[1])
        #expect(try modificationDate(sentinels[1]) == dates[1])
        #expect(!FileManager.default.fileExists(atPath: sentinels[0].path()))
        try await daemon.deleteSessions(ids: [staged.id])
    }

    @Test
    func migrationAllowsScanProblemsCoveredByNewRules() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        let paths = [mutagenAlphaDirectory, mutagenBetaDirectory].map { $0.appending(path: ".codex/tmp/absolute-link") }
        let target = tempDir.appending(path: "outside").path()
        for path in paths {
            try FileManager.default.createDirectory(
                at: path.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(atPath: path.path(), withDestinationPath: target)
        }
        try await daemon.createSession(arg: .init(
            alpha: .init(path: mutagenAlphaDirectory.path(), protocolKind: .local),
            beta: .init(path: mutagenBetaDirectory.path(), protocolKind: .local)
        ))
        #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            return session.endpointsConnected && session.errors.contains {
                if case let .problem(_, .scan, path, _) = $0 { return path == ".codex/tmp/absolute-link" }
                return false
            }
        })
        let original = try #require(daemon.sessionState.first)
        await expectMigrationRejection(containing: "Resolve the sync problem or exclude its path") {
            try await daemon.stageExclusionMigration(
                id: original.id, expectedPatterns: [], patterns: ["/.cache"], syncsVCSMetadata: false
            )
        }
        #expect(daemon.sessionState.map(\.id) == [original.id])
        try await stageWhenWatching {
            try await daemon.stageExclusionMigration(
                id: original.id, expectedPatterns: [], patterns: ["/.*", "!/.git"], syncsVCSMetadata: false
            )
        }
        let staged = try #require(daemon.sessionState.first)
        #expect(daemon.sessionState.count == 1)
        #expect(!staged.rawSession.paused)
        #expect(staged.exclusionPatterns == ["/.*", "!/.git"])
        for path in paths {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path.path()) == target)
        }
        #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            return session.endpointsConnected && session.errors.isEmpty
        })
        for path in paths {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: path.path()) == target)
        }
        try await daemon.deleteSessions(ids: [staged.id])
    }

    @Test
    func migrationAllowsCoveredTransitionProblemsAndConfirmsUnlistedProblems() throws {
        let patterns = try ExclusionPattern.compile(["/.*", "!/.git", ".terraform"])
        let covered: [FileSyncError] = [
            .problem(.alpha, .transition, path: ".local/share/opencode/opencode.db-shm", error: "staging failed"),
            .problem(.beta, .scan, path: "project/.terraform/provider", error: "absolute link"),
        ]
        try MutagenDaemon.checkExclusionMigrationProblems(covered, patterns: patterns, allowUnlistedProblems: false)

        let truncated = covered + [.excludedProblems(.alpha, .transition, 2)]
        #expect(throws: DaemonError.self) {
            try MutagenDaemon.checkExclusionMigrationProblems(
                truncated, patterns: patterns, allowUnlistedProblems: false
            )
        }
        try MutagenDaemon.checkExclusionMigrationProblems(truncated, patterns: patterns, allowUnlistedProblems: true)
        let blocking: [FileSyncError] = [
            .problem(.alpha, .transition, path: "project/source.swift", error: "staging failed"),
            .problem(.beta, .scan, path: ".git/objects/link", error: "absolute link"),
            .generic("Connection failure"),
            .excludedProblems(.alpha, .scan, 1),
        ]
        for error in blocking {
            #expect(throws: DaemonError.self) {
                try MutagenDaemon.checkExclusionMigrationProblems(
                    truncated + [error], patterns: patterns, allowUnlistedProblems: true
                )
            }
        }
    }

    @Test
    func migrationReportsAllDistinctUncoveredPathsForSuggestions() throws {
        let patterns = try ExclusionPattern.compile(["/.*", "!/.git"])
        let first = "apisix/.terraform/providers/provider", second = "vault-proxy/.terraform/providers/provider"
        let errors: [FileSyncError] = [
            .problem(.beta, .scan, path: first, error: "absolute link"),
            .problem(.alpha, .transition, path: first, error: "staging failed"),
            .problem(.beta, .scan, path: second, error: "absolute link"),
        ]
        do {
            try MutagenDaemon.checkExclusionMigrationProblems(errors, patterns: patterns, allowUnlistedProblems: true)
            Issue.record("Expected uncovered paths")
        } catch let .uncoveredExclusionProblems(paths) {
            #expect(paths == [first, second])
        } catch { Issue.record("Unexpected migration error: \(error)") }
    }

    @Test
    // swiftlint:disable:next function_body_length
    func migrationPreservesExcludedFilesWithTransitionAndTruncatedScanProblems() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        let alphaHomeState = mutagenAlphaDirectory.appending(path: ".local")
        let betaHomeState = mutagenBetaDirectory.appending(path: ".local")
        let betaToolState = mutagenBetaDirectory.appending(path: ".codex")
        for directory in [alphaHomeState, betaHomeState, betaToolState] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let localFile = alphaHomeState.appending(path: "local.txt")
        let remoteFile = betaHomeState.appending(path: "remote.txt")
        try "local".write(to: localFile, atomically: true, encoding: .utf8)
        try "remote".write(to: remoteFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: alphaHomeState.path())
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: alphaHomeState.path())
        }
        let target = tempDir.appending(path: "outside").path()
        for index in 0 ..< 12 {
            try FileManager.default.createSymbolicLink(atPath: betaToolState.appending(path: "link-\(index)").path(),
                                                       withDestinationPath: target)
        }
        try await daemon.createSession(arg: .init(
            alpha: .init(path: mutagenAlphaDirectory.path(), protocolKind: .local),
            beta: .init(path: mutagenBetaDirectory.path(), protocolKind: .local)
        ))
        #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            let transition = session.errors.contains {
                if case let .problem(.alpha, .transition, path, _) = $0 { return path == ".local/remote.txt" }
                return false
            }
            let unlisted = session.errors.contains {
                if case .excludedProblems(.beta, .scan, _) = $0 { return true }
                return false
            }
            return transition && unlisted && session.endpointsConnected
        })
        let original = try #require(daemon.sessionState.first)
        let rules = ["/.*", "!/.git"]
        await expectMigrationRejection(containing: "additional unlisted sync problems") {
            try await daemon.stageExclusionMigration(
                id: original.id, expectedPatterns: [], patterns: rules,
                syncsVCSMetadata: false, allowUnlistedProblems: false
            )
        }
        #expect(daemon.sessionState.first?.id == original.id)
        try await stageWhenWatching {
            try await daemon.stageExclusionMigration(
                id: original.id, expectedPatterns: [], patterns: rules,
                syncsVCSMetadata: false, allowUnlistedProblems: true
            )
        }
        let replacement = try #require(daemon.sessionState.first)
        #expect(replacement.id != original.id)
        #expect(await eventually(timeout: .seconds(15), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            return session.endpointsConnected && session.errors.isEmpty
        })
        #expect(try String(contentsOf: localFile, encoding: .utf8) == "local")
        #expect(try String(contentsOf: remoteFile, encoding: .utf8) == "remote")
        #expect(!FileManager.default.fileExists(atPath: alphaHomeState.appending(path: "remote.txt").path()))
        for index in 0 ..< 12 {
            #expect(try FileManager.default.destinationOfSymbolicLink(
                atPath: betaToolState.appending(path: "link-\(index)").path()
            ) == target)
        }
        try await daemon.deleteSessions(ids: [replacement.id])
    }

    @Test
    func interruptedExclusionMigrationKeepsOneWriter() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        try await daemon.createSession(arg: .init(
            alpha: .init(path: mutagenAlphaDirectory.path(), protocolKind: .local),
            beta: .init(path: mutagenBetaDirectory.path(), protocolKind: .local)
        ))
        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            return session.endpointsConnected
        })
        let original = try #require(daemon.sessionState.first)
        let replacement = try await daemon.prepareExclusionReplacement(
            original: original, patterns: ["/.cache"], syncsVCSMetadata: false, promptCallback: nil
        )
        try await daemon.pauseSessions(ids: [original.id])
        await daemon.stop()
        await daemon.tryStart()
        #expect(daemon.sessionState.count == 2)
        for id in [original.id, replacement] {
            await #expect(throws: DaemonError.self) { try await daemon.resumeSessions(ids: [id]) }
            await #expect(throws: DaemonError.self) { try await daemon.resetSessions(ids: [id]) }
        }
        try await daemon.stageExclusionMigration(
            id: original.id, expectedPatterns: [], patterns: ["/.cache"], syncsVCSMetadata: false
        )
        #expect(daemon.sessionState.map(\.id) == [replacement])
        #expect(daemon.sessionState.first?.rawSession.paused == false)
        try await daemon.deleteSessions(ids: [replacement])
    }

    @Test
    func migrationRejectsMissingOverlappingRoot() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        try await daemon.createSession(arg: .init(
            alpha: .init(path: mutagenAlphaDirectory.path(), protocolKind: .local),
            beta: .init(path: mutagenBetaDirectory.path(), protocolKind: .local)
        ))
        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            return session.endpointsConnected
        })
        let original = try #require(daemon.sessionState.first)
        let missingLocal = mutagenAlphaDirectory.appending(path: "missing")
        let missingRemote = tempDir.appending(path: "other-missing")
        try await daemon.createSession(arg: .init(
            alpha: .init(path: missingLocal.path(), protocolKind: .local),
            beta: .init(path: missingRemote.path(), protocolKind: .local)
        ))
        let ids = Set(daemon.sessionState.map(\.id))
        #expect(ids.count == 2)
        await #expect(throws: DaemonError.self) {
            try await daemon.stageExclusionMigration(
                id: original.id, expectedPatterns: [], patterns: ["/.cache"], syncsVCSMetadata: false
            )
        }
        #expect(Set(daemon.sessionState.map(\.id)) == ids)
        try await daemon.deleteSessions(ids: Array(ids))
    }

    @Test
    func migrationRejectsConflictPausedAndOffline() async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        let local = mutagenAlphaDirectory.appending(path: "source")
        let remote = mutagenBetaDirectory.appending(path: "source")
        try Data("alpha".utf8).write(to: local)
        try Data("beta".utf8).write(to: remote)
        try await daemon.createSession(arg: .init(
            alpha: .init(path: mutagenAlphaDirectory.path(), protocolKind: .local),
            beta: .init(path: mutagenBetaDirectory.path(), protocolKind: .local)
        ))
        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .conflicts = session.status else { return false }
            return true
        })
        let id = try #require(daemon.sessionState.first?.id)
        func rejectMigration() async {
            await #expect(throws: DaemonError.self) {
                try await daemon.stageExclusionMigration(
                    id: id, expectedPatterns: [], patterns: ["/.cache"], syncsVCSMetadata: false
                )
            }
        }
        await rejectMigration()
        try await daemon.pauseSessions(ids: [id])
        await rejectMigration()
        await daemon.stop()
        await rejectMigration()
        await daemon.tryStart()
        #expect(daemon.sessionState.map(\.id) == [id])
        #expect(try Data(contentsOf: local) == Data("alpha".utf8))
        #expect(try Data(contentsOf: remote) == Data("beta".utf8))
        try await daemon.deleteSessions(ids: [id])
    }

    @Test(arguments: [false, true])
    func homeHiddenPresetKeepsNestedProjectFiles(syncsVCS: Bool) async throws {
        let daemon = MutagenDaemon(mutagenPath: mutagenBinary, mutagenDataDirectory: mutagenDataDirectory)
        let alpha = mutagenAlphaDirectory
        let beta = mutagenBetaDirectory
        for (root, contents) in [(alpha, "local"), (beta, "remote")] {
            try FileManager.default.createDirectory(
                at: root.appending(path: ".local"), withIntermediateDirectories: true
            )
            try Data(contents.utf8).write(to: root.appending(path: ".local/sentinel"))
        }
        for path in [".git", "project/.git", "project/.github"] {
            try FileManager.default.createDirectory(at: alpha.appending(path: path), withIntermediateDirectories: true)
        }
        for path in [".git/HEAD", "project/.git/HEAD", "project/.github/workflow", "project/.gitignore"] {
            try Data("normal".utf8).write(to: alpha.appending(path: path))
        }
        try await daemon.createSession(arg: .init(
            alpha: .init(path: alpha.path(), protocolKind: .local),
            beta: .init(path: beta.path(), protocolKind: .local),
            syncsVCSMetadata: syncsVCS, exclusionPatterns: ["/.*", "!/.git"]
        ))
        #expect(await eventually(timeout: .seconds(10), interval: .milliseconds(200)) { @MainActor in
            await daemon.refreshSessions()
            guard let session = daemon.sessionState.first, case .ok = session.status else { return false }
            return session.endpointsConnected &&
                FileManager.default.fileExists(atPath: beta.appending(path: "project/.github/workflow").path())
        })
        #expect(try Data(contentsOf: beta.appending(path: "project/.gitignore")) == Data("normal".utf8))
        for path in [".git/HEAD", "project/.git/HEAD"] {
            #expect(FileManager.default.fileExists(atPath: beta.appending(path: path).path()) == syncsVCS)
        }
        #expect(try Data(contentsOf: alpha.appending(path: ".local/sentinel")) == Data("local".utf8))
        #expect(try Data(contentsOf: beta.appending(path: ".local/sentinel")) == Data("remote".utf8))
        try await daemon.deleteSessions(ids: daemon.sessionState.map(\.id))
    }

    private func modificationDate(_ url: URL) throws -> Date? {
        try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}
