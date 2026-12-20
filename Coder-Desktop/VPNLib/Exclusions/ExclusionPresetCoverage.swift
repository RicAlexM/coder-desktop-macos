import Foundation

/// Determines which preset rules are already excluded by a selected, broader home-scoped rule.
/// Custom negations can reopen ignored parents, so explicit preset rules are retained when they are present.
public struct ExclusionPresetCoverage: Sendable {
    private let homeHiddenEnabled: Bool
    private let literalHomeParents: [String]

    public init(
        catalogue: ExclusionCatalogue, selectedGroupIDs: Set<String>,
        disabledPresetPatterns: Set<String>, customPatterns: [String]
    ) {
        let selected = catalogue.groups.filter {
            $0.policy != .manual && $0.scope == .home && selectedGroupIDs.contains($0.id)
        }
        let active = selected.flatMap(\.patterns).filter { !disabledPresetPatterns.contains($0) }
        let hasNegation = customPatterns.contains { $0.hasPrefix("!") } ||
            active.contains { $0.hasPrefix("!") && $0 != ExclusionPattern.homeHiddenPair[1] }
        homeHiddenEnabled = !hasNegation && selected.contains {
            $0.id == ExclusionCatalogue.homeHiddenGroupID && disabledPresetPatterns.isDisjoint(with: $0.patterns)
        }
        literalHomeParents = hasNegation ? [] : active.filter {
            $0.hasPrefix("/") && !$0.contains("*") && !$0.contains("?")
        }
    }

    public func isCoveredByHomeHiddenState(_ pattern: String, in group: ExclusionCatalogue.Group) -> Bool {
        guard homeHiddenEnabled, canBeCovered(pattern, in: group),
              let first = pattern.split(separator: "/").first,
              first.hasPrefix("."), first != ".git", !first.contains("*"), !first.contains("?")
        else { return false }
        return true
    }

    public func covers(_ pattern: String, in group: ExclusionCatalogue.Group) -> Bool {
        guard canBeCovered(pattern, in: group) else { return false }
        return isCoveredByHomeHiddenState(pattern, in: group) ||
            literalHomeParents.contains { pattern.hasPrefix($0 + "/") }
    }

    public func coveredPatterns(in group: ExclusionCatalogue.Group) -> Set<String> {
        Set(group.patterns.filter { covers($0, in: group) })
    }

    private func canBeCovered(_ pattern: String, in group: ExclusionCatalogue.Group) -> Bool {
        group.scope == .home && group.policy != .manual &&
            group.id != ExclusionCatalogue.homeHiddenGroupID && pattern.hasPrefix("/")
    }
}
