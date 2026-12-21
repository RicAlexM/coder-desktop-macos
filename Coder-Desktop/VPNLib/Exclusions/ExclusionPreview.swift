import Darwin
import Foundation

public struct ExclusionPreview: Sendable {
    public struct Match: Identifiable, Sendable {
        public let path: String
        public let rule: ExclusionRule
        public fileprivate(set) var allocatedBytes: UInt64 = 0
        fileprivate(set) var logicalBytes: UInt64 = 0
        public fileprivate(set) var entryCount = 0
        public fileprivate(set) var overlaps = 0
        public var id: String { path }
    }

    public let root: String
    public let matches: [Match]
    public let inaccessiblePaths: [String]
    public let skippedMounts: [String]
    public let rootMissing: Bool

    public var allocatedBytes: UInt64 { matches.reduce(0) { $0 + $1.allocatedBytes } }
    public var overlappingMatches: Int { matches.reduce(0) { $0 + $1.overlaps } }

    /// Preview the local footprint without opening, modifying, or following files or symlinks.
    public static func scan(
        localPath: String, rules: [ExclusionRule], entryProgress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> Self {
        try ExclusionRoot.validate(localPath)
        let expanded = (localPath as NSString).expandingTildeInPath
        let root = URL(fileURLWithPath: expanded).standardizedFileURL
        guard root.resolvingSymlinksInPath().path(percentEncoded: false) != "/" else { throw ExclusionError.unsafeRoot }
        let matcher = try ExclusionMatcher(rules: rules)
        let work = Task.detached(priority: .utility) {
            try Scanner(root: root, rules: rules, matcher: matcher, entryProgress: entryProgress).run()
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    private struct Inode: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Entry {
        let url: URL
        let relativePath: String
        let inheritedMatch: Int?
    }

    private final class Scanner {
        private let root: URL
        private let rules: [ExclusionRule]
        private let matcher: ExclusionMatcher
        private var matches: [Match] = []
        private var inaccessible: [String] = []
        private var mounts: [String] = []
        private var counted = Set<Inode>()
        private var rootDevice: dev_t = 0
        private var visited = 0
        private let entryProgress: (@Sendable (Int) -> Void)?

        init(
            root: URL, rules: [ExclusionRule], matcher: ExclusionMatcher, entryProgress: (@Sendable (Int) -> Void)?
        ) {
            self.root = root
            self.rules = rules
            self.matcher = matcher
            self.entryProgress = entryProgress
        }

        func run() throws -> ExclusionPreview {
            var info = stat()
            let rootPath = root.path(percentEncoded: false)
            if lstat(rootPath, &info) != 0 {
                guard errno == ENOENT else { throw ExclusionError.unreadableRoot }
                return .init(root: rootPath, matches: [], inaccessiblePaths: [], skippedMounts: [], rootMissing: true)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw ExclusionError.unreadableRoot }
            rootDevice = info.st_dev
            var pending = children(of: .init(url: root, relativePath: "", inheritedMatch: nil))
            while let entry = pending.popLast() {
                try Task.checkCancellation()
                pending.append(contentsOf: visit(entry))
                visited += 1
                if visited.isMultiple(of: 256) { entryProgress?(visited) }
            }
            entryProgress?(visited)
            return .init(
                root: rootPath, matches: matches.sorted { $0.path < $1.path },
                inaccessiblePaths: inaccessible.sorted(), skippedMounts: mounts.sorted(), rootMissing: false
            )
        }

        private func visit(_ entry: Entry) -> [Entry] {
            var info = stat()
            guard lstat(entry.url.path(percentEncoded: false), &info) == 0 else {
                inaccessible.append(entry.relativePath)
                return []
            }
            guard info.st_dev == rootDevice else {
                mounts.append(entry.relativePath)
                return []
            }
            var index = entry.inheritedMatch
            if index == nil {
                let result = matcher.match(relativePath: entry.relativePath)
                if let ruleIndex = result.excludedRule {
                    index = matches.count
                    matches.append(.init(
                        path: entry.relativePath, rule: rules[ruleIndex], overlaps: result.overlappingRules
                    ))
                }
            }
            if let index {
                matches[index].entryCount += 1
                if info.st_mode & S_IFMT == S_IFREG {
                    matches[index].logicalBytes += UInt64(max(0, info.st_size))
                }
                if counted.insert(.init(device: info.st_dev, inode: info.st_ino)).inserted {
                    matches[index].allocatedBytes += UInt64(max(0, info.st_blocks)) * 512
                }
            }
            // lstat identifies links themselves. A link never becomes a traversed directory.
            guard info.st_mode & S_IFMT == S_IFDIR else { return [] }
            return children(of: .init(url: entry.url, relativePath: entry.relativePath, inheritedMatch: index))
        }

        private func children(of entry: Entry) -> [Entry] {
            do {
                return try FileManager.default.contentsOfDirectory(at: entry.url, includingPropertiesForKeys: nil)
                    .map { url in
                        let name = url.lastPathComponent
                        let path = entry.relativePath.isEmpty ? name : entry.relativePath + "/" + name
                        return Entry(url: url, relativePath: path, inheritedMatch: entry.inheritedMatch)
                    }
            } catch {
                inaccessible.append(entry.relativePath.isEmpty ? "." : entry.relativePath)
                return []
            }
        }
    }
}
