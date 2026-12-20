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
            id == "ai_tool_state" ? "AI Tool State" : id.replacingOccurrences(of: "_", with: " ").capitalized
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

/// Immutable effective rules are persisted together with the choices that produced them.
/// Loading preferences after a catalogue update never regenerates this snapshot.
public struct ExclusionPolicy: Codable, Equatable, Sendable {
    public let catalogueVersion: Int
    public let selectedGroupIDs: [String]
    public let disabledPresetPatterns: Set<String>
    public let customPatterns: [String]
    public let effectiveRules: [ExclusionRule]

    public static let empty = Self(
        catalogueVersion: 4, selectedGroupIDs: [], disabledPresetPatterns: [], customPatterns: [], effectiveRules: []
    )

    public static func resolve(
        catalogue: ExclusionCatalogue, selectedGroupIDs: Set<String>, disabledPresetPatterns: Set<String>,
        customPatterns: [String]
    ) throws -> Self {
        guard selectedGroupIDs.isSubset(of: catalogue.selectableGroupIDs) else { throw ExclusionError.invalidGroup }
        let selected = catalogue.groups.filter { selectedGroupIDs.contains($0.id) }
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
            disabledPresetPatterns: disabledPresetPatterns, customPatterns: customPatterns, effectiveRules: rules
        )
    }

    public func rules(homeRootConfirmed: Bool) -> [ExclusionRule] {
        effectiveRules.filter { $0.scope == .tree || homeRootConfirmed }
    }
}

public struct ExclusionPreferences: Codable, Equatable, Sendable {
    public var global: ExclusionPolicy = .empty
    public var workspaceOverrides: [String: ExclusionPolicy] = [:]

    public init() {}

    public func policy(workspaceID: UUID?) -> ExclusionPolicy {
        workspaceID.flatMap { workspaceOverrides[$0.uuidString] } ?? global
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
