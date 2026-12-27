import Foundation
import Subprocess

public enum GitMetadataResolution: String, CaseIterable, Identifiable, Sendable {
    case manual = "Resolve manually"
    case keepLocal = "Keep Mac metadata"
    case keepRemote = "Keep workspace metadata"

    public var id: Self { self }
}

public struct GitMetadataConflict: Identifiable, Equatable, Sendable {
    public let id: String
    public let differingPaths: [String]
    public let supportsBackupResolution: Bool
}

public struct GitMetadataBackup: Identifiable, Sendable {
    public let id = UUID()
    public let repository: String
    public let endpoint: String
    public let path: String
}

/// A read-only snapshot of Git metadata on both endpoints before a sync configuration changes.
public struct GitMetadataPreflight: Identifiable, Sendable {
    public let id = UUID()
    public let conflicts: [GitMetadataConflict]
    private let local: [String: [String: MetadataEntry]]
    private let remote: [String: [String: MetadataEntry]]

    public static let empty = Self(conflicts: [], local: [:], remote: [:])

    public static func inspect(alpha: Endpoint, beta: Endpoint) async throws -> Self {
        async let localRoots = repositories(endpoint: alpha)
        async let remoteRoots = repositories(endpoint: beta)
        let roots = try await (localRoots, remoteRoots)
        let shared = roots.0.intersection(roots.1).sorted()
        guard !shared.isEmpty else { return .empty }
        async let local = snapshot(endpoint: alpha, repositories: shared)
        async let remote = snapshot(endpoint: beta, repositories: shared)
        let snapshots = try await (local, remote)
        let conflicts = shared.compactMap { repository in
            difference(repository: repository, local: snapshots.0[repository]!, remote: snapshots.1[repository]!)
        }
        return Self(conflicts: conflicts, local: snapshots.0, remote: snapshots.1)
    }

    private static func difference(
        repository: String, local: [String: MetadataEntry], remote: [String: MetadataEntry]
    ) -> GitMetadataConflict? {
        // Only differing files on both sides would immediately conflict in Mutagen. Also review one-sided
        // metadata changes within a shared repository so a Git database is not silently combined.
        let paths = Set(local.keys).union(remote.keys).filter { local[$0] != remote[$0] }.sorted()
        let safe = local[""]?.kind == "directory" && remote[""]?.kind == "directory" &&
            (Array(local.values) + Array(remote.values)).allSatisfy {
                ["directory", "file", "executable"].contains($0.kind)
            }
        guard !paths.isEmpty || !safe else { return nil }
        return GitMetadataConflict(id: repository, differingPaths: paths, supportsBackupResolution: safe)
    }

    /// Recheck the snapshots before moving any metadata so the user cannot approve an outdated comparison.
    public func resolve(
        alpha: Endpoint, beta: Endpoint, resolutions: [String: GitMetadataResolution],
        localProtectedPaths: [String] = [], remoteProtectedPaths: [String] = []
    ) async throws -> [GitMetadataBackup] {
        let current = try await Self.inspect(alpha: alpha, beta: beta)
        guard current.local == local, current.remote == remote else {
            throw GitMetadataPreflightError.changedSinceReview
        }
        guard conflicts.allSatisfy({
            $0.supportsBackupResolution && resolutions[$0.id] != nil && resolutions[$0.id] != .manual
        }) else {
            throw GitMetadataPreflightError.manualResolutionRequired
        }
        var backups: [GitMetadataBackup] = []
        for conflict in conflicts {
            let keepLocal = resolutions[conflict.id] == .keepLocal
            let endpoint = keepLocal ? beta : alpha
            do {
                let path = try await Self.backup(
                    repository: conflict.id, endpoint: endpoint,
                    protectedPaths: keepLocal ? remoteProtectedPaths : localProtectedPaths
                )
                backups.append(.init(repository: conflict.id, endpoint: keepLocal ? "Workspace" : "Mac", path: path))
            } catch {
                throw GitMetadataPreflightError.backupFailed(error.localizedDescription, backups)
            }
        }
        return backups
    }

    private struct MetadataEntry: Equatable, Sendable {
        let kind: String
        let digest: String
    }

    private static func repositories(endpoint: Endpoint) async throws -> Set<String> {
        let data = try await run(script: discoveryScript, arguments: [endpoint.path], endpoint: endpoint)
        guard data.isEmpty || data.last == 0 else { throw GitMetadataPreflightError.invalidScan }
        let paths = try data.split(separator: 0).map { field in
            guard let path = String(data: field, encoding: .utf8), path.hasPrefix("./") else {
                throw GitMetadataPreflightError.invalidScan
            }
            return String(path.dropFirst(2))
        }
        return Set(paths)
    }

    private static func snapshot(
        endpoint: Endpoint, repositories: [String]
    ) async throws -> [String: [String: MetadataEntry]] {
        let data = try await run(script: scanScript, arguments: [endpoint.path] + repositories, endpoint: endpoint)
        guard data.isEmpty || data.last == 0 else { throw GitMetadataPreflightError.invalidScan }
        let fields = data.split(separator: 0, omittingEmptySubsequences: false).dropLast()
        guard fields.count.isMultiple(of: 4) else { throw GitMetadataPreflightError.invalidScan }
        var result: [String: [String: MetadataEntry]] = [:]
        var iterator = fields.makeIterator()
        while let root = iterator.next(), let path = iterator.next(),
              let kind = iterator.next(), let hash = iterator.next()
        {
            guard let repository = String(data: root, encoding: .utf8),
                  let relative = String(data: path, encoding: .utf8),
                  let type = String(data: kind, encoding: .utf8), let digest = String(data: hash, encoding: .utf8),
                  result[repository]?[relative] == nil else { throw GitMetadataPreflightError.invalidScan }
            result[repository, default: [:]][relative] = MetadataEntry(kind: type, digest: digest)
        }
        guard Set(result.keys) == Set(repositories) else { throw GitMetadataPreflightError.invalidScan }
        return result
    }

    private static func backup(
        repository: String, endpoint: Endpoint, protectedPaths: [String]
    ) async throws -> String {
        let data = try await run(
            script: backupScript, arguments: [endpoint.path, repository] + protectedPaths, endpoint: endpoint
        )
        guard let path = String(data: data, encoding: .utf8), path.hasPrefix("/"), path.hasSuffix("\u{0}") else {
            throw GitMetadataPreflightError.invalidScan
        }
        return String(path.dropLast())
    }

    private static func run(script: String, arguments: [String], endpoint: Endpoint) async throws -> Data {
        let command: [String]
        switch endpoint.protocolKind {
        case .local:
            command = ["/bin/sh", "-s", "--"] + arguments
        case let .ssh(host):
            // Match the account transport used by the sync daemon.
            let remote = (["/bin/sh", "-s", "--"] + arguments.map(shellQuote)).joined(separator: " ")
            command = ["/usr/bin/ssh", "-F", AccountTransportPaths.activeSSHConfiguration,
                       "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                       "-o", "ConnectTimeout=10", "--", host, remote]
        }
        do {
            return try await Subprocess.data(for: command, standardInput: script)
        } catch let Subprocess.Error.nonZeroExit(255, _, _, message) where command.first == "/usr/bin/ssh" {
            throw WorkspaceSSHFailure(reason: message)
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Discover repositories first, so one-sided Git directories do not need expensive hashing.
    private static let discoveryScript = #"""
    set -eu
    root=$1
    case "$root" in '~') root=$HOME ;; '~/'*) root="$HOME/${root#\~/}" ;; esac
    if [ ! -e "$root" ] && [ ! -L "$root" ]; then exit 0; fi
    cd -P -- "$root"
    find . -name .git -prune -print0
    """#

    /// The identical script runs on both endpoints. NUL framing safely supports whitespace in file names.
    private static let scanScript = #"""
    set -eu
    root=$1; shift
    case "$root" in '~') root=$HOME ;; '~/'*) root="$HOME/${root#\~/}" ;; esac
    cd -P -- "$root"
    if command -v sha256sum >/dev/null 2>&1; then hash_command=sha256sum
    elif command -v shasum >/dev/null 2>&1; then hash_command=shasum
    else echo 'SHA-256 utility not available.' >&2; exit 1; fi
    export hash_command
    for repository do
        case "/$repository/" in */../*|*/./*|*//*) exit 1 ;; esac
        metadata="./$repository"
        find "$metadata" -exec /bin/sh -c '
            set -eu
            repository=$1; metadata=$2; shift 2
            for entry do
                relative=${entry#"$metadata"}; relative=${relative#/}
                digest=
                if [ -L "$entry" ]; then kind=symlink
                elif [ -d "$entry" ]; then kind=directory
                elif [ -f "$entry" ]; then
                    if [ -x "$entry" ]; then kind=executable; else kind=file; fi
                    if [ "$hash_command" = sha256sum ]; then sum=$(sha256sum < "$entry")
                    else sum=$(shasum -a 256 < "$entry"); fi
                    digest=${sum%% *}
                    [ -n "$digest" ]
                else kind=special; fi
                printf "%s\0%s\0%s\0%s\0" "$repository" "$relative" "$kind" "$digest"
            done
        ' sh "$repository" "$metadata" {} +
    done
    """#

    /// Move the losing copy intact into a unique private directory outside the sync root.
    /// The subsequent normal Mutagen session can then propagate the explicitly selected copy.
    private static let backupScript = #"""
    set -eu
    umask 077
    root=$1; metadata=$2; shift 2
    initial_dir=$(pwd -P)
    case "$root" in '~') root=$HOME ;; '~/'*) root="$HOME/${root#\~/}" ;; esac
    case "/$metadata/" in */../*|*/./*|*//*) exit 1 ;; esac
    case "$metadata" in .git|*/.git) ;; *) exit 1 ;; esac
    cd -P -- "$root"; root=$(pwd -P)
    [ "$root" != / ] || { echo 'Cannot back up metadata outside a root filesystem sync.' >&2; exit 1; }
    path="$root/$metadata"
    # Other active syncs must not receive either the temporary removal or the saved metadata.
    for protected do
        case "$protected" in
            '~') protected=$HOME ;; '~/'*) protected="$HOME/${protected#\~/}" ;;
            /*) ;; *) protected="$initial_dir/$protected" ;;
        esac
        [ -d "$protected" ] || continue
        protected=$(cd -P -- "$protected" && pwd -P)
        case "$protected" in /) echo 'Another sync includes this repository.' >&2; exit 1 ;; esac
        case "$path/" in "$protected/"*) echo 'Another sync includes this repository.' >&2; exit 1 ;; esac
    done
    parent=${path%/*}
    [ "$(cd -P -- "$parent" && pwd -P)" = "$parent" ] && [ -d "$path" ] && [ ! -L "$path" ] || exit 1
    parent=${root%/*}; [ -n "$parent" ] || parent=/
    backup=
    for candidate in "$parent" /var/tmp; do
        [ -d "$candidate" ] && [ -w "$candidate" ] || continue
        candidate=$(cd -P -- "$candidate" && pwd -P)
        case "$candidate/" in "$root/"*) continue ;; esac
        if backup=$(mktemp -d "$candidate/.coder-git-metadata-backup.XXXXXX"); then
            allowed=1
            for protected do
                case "$protected" in
                    '~') protected=$HOME ;; '~/'*) protected="$HOME/${protected#\~/}" ;;
                    /*) ;; *) protected="$initial_dir/$protected" ;;
                esac
                [ -d "$protected" ] || continue
                protected=$(cd -P -- "$protected" && pwd -P)
                case "$protected" in /) allowed=0 ;; esac
                case "$backup/" in "$protected/"*) allowed=0 ;; esac
            done
            if [ "$allowed" = 1 ]; then break; fi
            rmdir -- "$backup"; backup=
        fi
    done
    [ -n "$backup" ] || { echo 'No writable backup directory outside the synced folder.' >&2; exit 1; }
    if ! mv -- "$path" "$backup/.git"; then
        printf "Could not move metadata. Check the original and backup at %s.\n" "$backup" >&2
        exit 1
    fi
    [ -d "$backup/.git" ] && [ ! -e "$path" ] || exit 1
    printf "%s\0" "$backup/.git"
    """#
}

public enum GitMetadataPreflightError: LocalizedError {
    case invalidScan
    case changedSinceReview
    case manualResolutionRequired
    case backupFailed(String, [GitMetadataBackup])

    public var errorDescription: String? {
        switch self {
        case .invalidScan:
            "The Git metadata check did not return a complete, valid result."
        case .changedSinceReview:
            "Git metadata changed during the review. Check again before continuing."
        case .manualResolutionRequired:
            "Select a resolution for each repository, or reconcile the metadata manually."
        case let .backupFailed(reason, backups):
            "Could not back up Git metadata: \(reason)\n" +
                backups.map { "\($0.endpoint): \($0.path)" }.joined(separator: "\n")
        }
    }
}
