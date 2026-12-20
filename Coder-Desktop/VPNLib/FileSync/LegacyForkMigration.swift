internal import MutagenProto
import Darwin
import Foundation

/// Moves the previous fork's synchronization state into Coder Desktop's normal
/// storage. This runs before the daemon starts and never opens any sync endpoint.
extension MutagenDaemon {
    struct LegacyMigrationResult {
        let imported: Int
        let pausedForReview: Int
        let backup: URL
    }

    func migrateLegacyForkState(from source: URL) throws -> LegacyMigrationResult? {
        let manager = FileManager.default
        let destination = mutagenDataDirectory
        guard manager.fileExists(atPath: source.path) else { return nil }
        guard source.resolvingSymlinksInPath() != destination.resolvingSymlinksInPath() else {
            throw DaemonError.sessionUpdateFailure("The two synchronization stores refer to the same folder.")
        }
        let sourceLock = try acquireMigrationLock(in: source)
        defer { close(sourceLock) }
        let destinationLock = try acquireMigrationLock(in: destination)
        defer { close(destinationLock) }

        let original = try savedSessions(in: source)
        let existing = try savedSessions(in: destination)
        let all = Array(original.values) + Array(existing.values)
        var imported = 0
        var paused = 0
        for identifier in original.keys.sorted() {
            guard let session = original[identifier] else { continue }
            var expected = session
            if !expected.paused, needsMigrationReview(session, among: all) {
                expected.paused = true
                paused += 1
            }
            if let previous = existing[identifier], previous != expected {
                throw DaemonError.sessionUpdateFailure(
                    "A saved session has conflicting configurations. Both stores have been retained for review."
                )
            }
            try copySessionFiles(identifier: identifier, from: source, to: destination)
            if existing[identifier] == nil {
                try saveMigratedSession(expected, original: session, from: source, to: destination)
                imported += 1
            }
        }
        try copyMigrationBackups(from: source, to: destination)
        // The original directory remains available, including archives, caches,
        // staging state and previous policy backups. Removing it from the old
        // active location prevents two stores from using the same endpoints.
        let backup = source.deletingLastPathComponent()
            .appending(path: "Mutagen-migrated-" + UUID().uuidString, directoryHint: .isDirectory)
        try manager.moveItem(at: source, to: backup)
        return .init(imported: imported, pausedForReview: paused, backup: backup)
    }

    private func acquireMigrationLock(in directory: URL) throws -> Int32 {
        try ensureMigrationDirectory(directory)
        let daemonDirectory = directory.appending(path: "daemon", directoryHint: .isDirectory)
        try ensureMigrationDirectory(daemonDirectory)
        let lock = daemonDirectory.appending(path: "daemon.lock")
        let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw DaemonError.sessionUpdateFailure("Cannot open the synchronization store lock.") }
        var specification = flock()
        specification.l_type = Int16(F_WRLCK)
        specification.l_whence = Int16(SEEK_SET)
        // Mutagen uses POSIX record locks, rather than BSD flock locks.
        guard fcntl(fd, F_SETLK, &specification) == 0 else {
            close(fd)
            throw DaemonError.sessionUpdateFailure(
                "Quit both Coder Desktop installations and stop their file sync daemons before retrying migration."
            )
        }
        return fd
    }

    private func ensureMigrationDirectory(_ url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let attributes = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
            throw DaemonError.sessionUpdateFailure("A synchronization store path is not a regular directory.")
        }
    }

    private func savedSessions(in directory: URL) throws -> [String: Synchronization_Session] {
        let sessions = directory.appending(path: "sessions", directoryHint: .isDirectory)
        try ensureMigrationDirectory(sessions)
        var result: [String: Synchronization_Session] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix("sync_")
        {
            try validateMigrationFile(file)
            let session = try Synchronization_Session(serializedBytes: Data(contentsOf: file))
            guard session.identifier == file.lastPathComponent, session.hasAlpha, session.hasBeta,
                  session.hasConfiguration
            else {
                throw DaemonError.sessionUpdateFailure("A saved synchronization session is invalid.")
            }
            result[session.identifier] = session
        }
        return result
    }

    private func needsMigrationReview(
        _ session: Synchronization_Session, among sessions: [Synchronization_Session]
    ) -> Bool {
        let endpoints = [session.alpha, session.beta]
        for endpoint in endpoints where endpoint.protocol == .local {
            let path = (endpoint.path as NSString).expandingTildeInPath
            if !path.hasPrefix("/") || !FileManager.default.fileExists(atPath: path) { return true }
        }
        for other in sessions where other.identifier != session.identifier {
            for endpoint in endpoints {
                for candidate in [other.alpha, other.beta] where endpoint.protocol == candidate.protocol &&
                    endpoint.host.caseInsensitiveCompare(candidate.host) == .orderedSame
                {
                    if exclusionPathsOverlap(endpoint.path, candidate.path, local: endpoint.protocol == .local) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private func copySessionFiles(identifier: String, from source: URL, to destination: URL) throws {
        let archives = destination.appending(path: "archives", directoryHint: .isDirectory)
        try ensureMigrationDirectory(archives)
        try copyMigrationFile(source.appending(path: "archives").appending(path: identifier),
                              to: archives.appending(path: identifier))
        let caches = destination.appending(path: "caches", directoryHint: .isDirectory)
        try ensureMigrationDirectory(caches)
        for endpoint in ["alpha", "beta"] {
            let filename = identifier + "_" + endpoint
            let cache = source.appending(path: "caches").appending(path: filename)
            if FileManager.default.fileExists(atPath: cache.path) {
                try copyMigrationFile(cache, to: caches.appending(path: filename))
            }
        }
    }

    private func saveMigratedSession(_ expected: Synchronization_Session, original: Synchronization_Session,
                                     from source: URL, to destination: URL) throws
    {
        let filename = expected.identifier
        let target = destination.appending(path: "sessions").appending(path: filename)
        if original == expected {
            try copyMigrationFile(source.appending(path: "sessions").appending(path: filename), to: target)
        } else {
            let temporary = target.deletingLastPathComponent().appending(path: ".migration-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try expected.serializedData().write(to: temporary, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            try FileManager.default.moveItem(at: temporary, to: target)
        }
    }

    private func copyMigrationBackups(from source: URL, to destination: URL) throws {
        let name = "exclusion-migration-backups"
        let original = source.appending(path: name)
        guard FileManager.default.fileExists(atPath: original.path) else { return }
        try ensureMigrationDirectory(original)
        let target = destination.appending(path: name, directoryHint: .isDirectory)
        try ensureMigrationDirectory(target)
        for file in try FileManager.default.contentsOfDirectory(at: original, includingPropertiesForKeys: nil) {
            try copyMigrationFile(file, to: target.appending(path: file.lastPathComponent))
        }
    }

    private func validateMigrationFile(_ file: URL) throws {
        let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
            throw DaemonError.sessionUpdateFailure("A synchronization state file is not a regular file.")
        }
    }

    private func copyMigrationFile(_ source: URL, to destination: URL) throws {
        let manager = FileManager.default
        try validateMigrationFile(source)
        if manager.fileExists(atPath: destination.path) {
            try validateMigrationFile(destination)
            guard manager.contentsEqual(atPath: source.path, andPath: destination.path) else {
                throw DaemonError.sessionUpdateFailure(
                    "A synchronization state file already exists with different contents."
                )
            }
            return
        }
        let temporary = destination.deletingLastPathComponent().appending(path: ".migration-" + UUID().uuidString)
        defer { try? manager.removeItem(at: temporary) }
        try manager.copyItem(at: source, to: temporary)
        try manager.moveItem(at: temporary, to: destination)
    }
}
