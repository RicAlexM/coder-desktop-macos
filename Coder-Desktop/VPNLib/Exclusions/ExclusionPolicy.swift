import Foundation

public struct ExclusionCatalogue: Codable, Sendable {
    public enum Policy: String, Codable, Sendable { case recommended, review, manual }

    public static let homeHiddenGroupID = "home_hidden_state"

    public struct Group: Codable, Identifiable, Sendable {
        public let id: String
        public let scope: ExclusionScope
        public let policy: Policy
        public let note: String
        public let patterns: [String]

        public var title: String {
            switch id {
            case "ai_tool_state": "AI Tool State"
            case "agent_history": "AI History Only"
            default: id.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }

    public let version: Int
    public let syntax: String
    public let autoApply: Bool
    public let autoCleanup: Bool
    public let groups: [Group]

    public var selectableGroupIDs: Set<String> {
        Set(groups.filter { $0.policy != .manual }.map(\.id))
    }

    public static func load() throws -> Self {
        let bundle = Bundle(for: CatalogueResource.self)
        guard let url = bundle.url(forResource: "mutagen-exclusions", withExtension: "json") else {
            throw ExclusionError.catalogueUnavailable
        }
        let catalogue = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard catalogue.syntax == "mutagen", !catalogue.autoApply, !catalogue.autoCleanup else {
            throw ExclusionError.catalogueUnavailable
        }
        return catalogue
    }
}

private final class CatalogueResource {}

public enum ExclusionScope: String, Codable, Sendable { case home, tree }

public struct ExclusionRule: Codable, Equatable, Sendable {
    public let pattern: String
    public let groupID: String
    public let reason: String
    public let scope: ExclusionScope

    public init(
        pattern: String, groupID: String = "custom", reason: String = "Custom rule", scope: ExclusionScope = .tree
    ) {
        self.pattern = pattern
        self.groupID = groupID
        self.reason = reason
        self.scope = scope
    }
}

/// A frozen, explicitly configured preference for reclaiming excluded workspace-home
/// state. It does not authorize deletion until the reclaim dialog is confirmed.
public struct WorkspaceReclaimPolicy: Codable, Equatable, Sendable {
    public let groupIDs: [String]
    public let patterns: [String]
    public static let empty = Self(groupIDs: [], patterns: [])

    public var isEmpty: Bool { patterns.isEmpty }

    func allows(_ path: String) -> Bool {
        guard !LocalReclaimInventory.protected(path) else { return false }
        if path.hasPrefix("."), ExclusionPattern.homeHiddenPair.allSatisfy({ patterns.contains($0) }) {
            return true
        }
        return literals.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    func hasDescendant(in path: String) -> Bool {
        literals.contains { $0.hasPrefix(path + "/") }
    }

    private var literals: [String] {
        patterns.filter { $0.hasPrefix("/") && !$0.contains("*") && !$0.contains("?") }
            .map { String($0.dropFirst()) }
    }
}

public struct ExclusionFolderKey: Codable, Hashable, Sendable {
    let local: String
    let host: String
    let remote: String

    public init(local: String, host: String, remote: String) {
        self.local = URL(fileURLWithPath: (local as NSString).expandingTildeInPath).standardizedFileURL.path
        self.host = host.lowercased()
        self.remote = remote.count > 1 && remote.hasSuffix("/") ? String(remote.dropLast()) : remote
    }
}

/// Immutable effective rules are persisted together with the choices that produced them.
/// Loading preferences after a catalogue update never regenerates this snapshot.
public struct ExclusionPolicy: Codable, Equatable, Sendable {
    public let catalogueVersion: Int
    public let selectedGroupIDs: [String]
    public let disabledPresetPatterns: Set<String>
    public let customPatterns: [String]
    public let effectiveRules: [ExclusionRule]
    public let workspaceReclaimPolicy: WorkspaceReclaimPolicy?

    public var workspaceReclaim: WorkspaceReclaimPolicy { workspaceReclaimPolicy ?? .empty }

    public func withWorkspaceReclaim(_ policy: WorkspaceReclaimPolicy) -> Self {
        Self(catalogueVersion: catalogueVersion, selectedGroupIDs: selectedGroupIDs,
             disabledPresetPatterns: disabledPresetPatterns, customPatterns: customPatterns,
             effectiveRules: effectiveRules, workspaceReclaimPolicy: policy)
    }

    public static let empty = Self(
        catalogueVersion: 5, selectedGroupIDs: [], disabledPresetPatterns: [], customPatterns: [], effectiveRules: [],
        workspaceReclaimPolicy: nil
    )

    public static func resolve(
        catalogue: ExclusionCatalogue, selectedGroupIDs: Set<String>, disabledPresetPatterns: Set<String>,
        customPatterns: [String], workspaceReclaimGroupIDs: Set<String> = []
    ) throws -> Self {
        guard selectedGroupIDs.isSubset(of: catalogue.selectableGroupIDs) else { throw ExclusionError.invalidGroup }
        let selected = catalogue.groups.filter { selectedGroupIDs.contains($0.id) }
        let homeGroups = catalogue.groups.filter { $0.scope == .home && $0.policy != .manual }
        guard workspaceReclaimGroupIDs.isSubset(of: Set(homeGroups.map(\.id))) else {
            throw ExclusionError.invalidGroup
        }
        let authorityGroups = homeGroups.filter { workspaceReclaimGroupIDs.contains($0.id) }
        let authorityCoverage = ExclusionPresetCoverage(
            catalogue: catalogue, selectedGroupIDs: workspaceReclaimGroupIDs,
            disabledPresetPatterns: disabledPresetPatterns, customPatterns: []
        )
        let authorityPatterns = authorityGroups.flatMap { group in
            group.patterns.filter { !disabledPresetPatterns.contains($0) && !authorityCoverage.covers($0, in: group) }
        }
        let coverage = ExclusionPresetCoverage(
            catalogue: catalogue, selectedGroupIDs: selectedGroupIDs,
            disabledPresetPatterns: disabledPresetPatterns, customPatterns: customPatterns
        )
        var rules: [ExclusionRule] = []
        var seen = Set<String>()
        for group in selected {
            if group.id == ExclusionCatalogue.homeHiddenGroupID {
                guard group.scope == .home, group.patterns == ExclusionPattern.homeHiddenPair,
                      disabledPresetPatterns.isDisjoint(with: group.patterns)
                else { throw ExclusionError.invalidGroup }
            }
            for pattern in group.patterns where !disabledPresetPatterns.contains(pattern) {
                if ExclusionPattern.homeHiddenPair.contains(pattern) {
                    guard group.id == ExclusionCatalogue.homeHiddenGroupID else { throw ExclusionError.invalidGroup }
                } else {
                    _ = try ExclusionPattern(pattern)
                }
                if !coverage.covers(pattern, in: group), seen.insert(pattern).inserted {
                    rules.append(.init(pattern: pattern, groupID: group.id, reason: group.note, scope: group.scope))
                }
            }
        }
        for pattern in customPatterns {
            _ = try ExclusionPattern(pattern)
            rules.append(.init(pattern: pattern))
        }
        _ = try ExclusionMatcher(rules: rules)
        return Self(
            catalogueVersion: catalogue.version, selectedGroupIDs: selected.map(\.id),
            disabledPresetPatterns: disabledPresetPatterns, customPatterns: customPatterns, effectiveRules: rules,
            workspaceReclaimPolicy: .init(groupIDs: authorityGroups.map(\.id), patterns: authorityPatterns)
        )
    }

    public func rules(homeRootConfirmed: Bool) -> [ExclusionRule] {
        effectiveRules.filter { $0.scope == .tree || homeRootConfirmed }
    }
}

/// A draft for review in the folder editor. No preferences or sessions are changed.
public struct ExclusionPresetSuggestion: Sendable {
    public let policy: ExclusionPolicy
    public let presetTitles: [String]
    public let coveredPaths: [String]
}

public extension ExclusionPolicy {
    func suggestPresets(
        for paths: [String], catalogue: ExclusionCatalogue, homeRootConfirmed: Bool
    ) -> ExclusionPresetSuggestion? {
        let groups = catalogue.groups.filter {
            $0.policy != .manual && ($0.scope == .tree || homeRootConfirmed)
        }
        // Offer more focused presets first, using the broad home rule only if necessary.
        let candidates = groups.filter { $0.id != ExclusionCatalogue.homeHiddenGroupID } +
            groups.filter { $0.id == ExclusionCatalogue.homeHiddenGroupID }
        var draft = self
        var titles: [String] = []
        for path in paths where !draft.excludesProblem(path, homeRootConfirmed: homeRootConfirmed) {
            for group in candidates {
                guard let updated = draft.addingSuggestedPreset(
                    group, for: path, catalogue: catalogue, homeRootConfirmed: homeRootConfirmed
                ) else { continue }
                draft = updated
                if !titles.contains(group.title) { titles.append(group.title) }
                break
            }
        }
        guard !titles.isEmpty else { return nil }
        let covered = paths.filter { draft.excludesProblem($0, homeRootConfirmed: homeRootConfirmed) }
        return .init(policy: draft, presetTitles: titles, coveredPaths: covered)
    }

    private func excludesProblem(_ path: String, homeRootConfirmed: Bool) -> Bool {
        guard let patterns = try? ExclusionPattern.compile(rules(homeRootConfirmed: homeRootConfirmed).map(\.pattern))
        else { return false }
        return ExclusionPattern.excludesProblemPath(path, using: patterns)
    }

    private func addingSuggestedPreset(
        _ group: ExclusionCatalogue.Group, for path: String,
        catalogue: ExclusionCatalogue, homeRootConfirmed: Bool
    ) -> Self? {
        guard let patterns = try? ExclusionPattern.compile(group.patterns),
              ExclusionPattern.excludesProblemPath(path, using: patterns)
        else { return nil }
        // Keep unrelated disabled patterns, even within the proposed preset.
        let matchingPatterns = patterns.filter {
            ExclusionPattern.excludesProblemPath(path, using: [$0])
        }.map(\.pattern)
        guard let updated = try? Self.resolve(
            catalogue: catalogue,
            selectedGroupIDs: Set(selectedGroupIDs).union([group.id]),
            disabledPresetPatterns: disabledPresetPatterns.subtracting(matchingPatterns),
            customPatterns: customPatterns,
            workspaceReclaimGroupIDs: Set(workspaceReclaim.groupIDs)
        ), updated.excludesProblem(path, homeRootConfirmed: homeRootConfirmed)
        else { return nil }
        return updated
    }
}

public struct ExclusionPreferences: Codable, Equatable, Sendable {
    public var global: ExclusionPolicy = .empty
    public var workspaceOverrides: [String: ExclusionPolicy] = [:]
    public var folderReclaimOverrides: [ExclusionFolderKey: WorkspaceReclaimPolicy]?

    public init() {}

    public func policy(workspaceID: UUID?) -> ExclusionPolicy {
        workspaceID.flatMap { workspaceOverrides[$0.uuidString] } ?? global
    }

    public func reclaimPolicy(workspaceID: UUID?, folder: ExclusionFolderKey) -> WorkspaceReclaimPolicy {
        folderReclaimOverrides?[folder] ?? policy(workspaceID: workspaceID).workspaceReclaim
    }

    public mutating func setReclaimPolicy(_ policy: WorkspaceReclaimPolicy, folder: ExclusionFolderKey) {
        var overrides = folderReclaimOverrides ?? [:]
        overrides[folder] = policy
        folderReclaimOverrides = overrides
    }
}

public enum ExclusionError: LocalizedError {
    case catalogueUnavailable
    case invalidGroup
    case invalidPattern(String)
    case unsafeRoot
    case unreadableRoot
    case unsupportedSession

    public var errorDescription: String? {
        switch self {
        case .catalogueUnavailable: "The exclusion catalogue is unavailable or invalid."
        case .invalidGroup: "Select only groups in the current catalogue. Manual review groups cannot generate rules."
        case let .invalidPattern(pattern):
            "Unsupported or unsafe exclusion pattern: \(pattern.isEmpty ? "(empty)" : pattern)"
        case .unsafeRoot:
            "Exclusions require a specific absolute folder or home path. The filesystem root is unsupported."
        case .unreadableRoot: "The selected local directory cannot be read."
        case .unsupportedSession:
            "The existing session has configuration or endpoints that cannot be safely migrated."
        }
    }
}

public enum ExclusionRoot {
    public static func validate(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard path == "~" || path.hasPrefix("/") || path.hasPrefix("~/"),
              !components.isEmpty, !components.contains(".."), !components.contains(".")
        else { throw ExclusionError.unsafeRoot }
    }
}
