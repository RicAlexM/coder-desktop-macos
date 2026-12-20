import Foundation

/// Determines which preset rules are already excluded by selected, broader rules.
/// Custom negations can reopen ignored parents, so explicit preset rules are retained when they are present.
public struct ExclusionPresetCoverage: Sendable {
    private let homeHiddenEnabled: Bool
    private let literalHomeParents: [String]
    private let literalTreeComponents: Set<String>

    public init(
        catalogue: ExclusionCatalogue, selectedGroupIDs: Set<String>,
        disabledPresetPatterns: Set<String>, customPatterns: [String]
    ) {
        let selected = catalogue.groups.filter {
            $0.policy != .manual && selectedGroupIDs.contains($0.id)
        }
        let active = selected.flatMap(\.patterns).filter { !disabledPresetPatterns.contains($0) }
        let hasNegation = customPatterns.contains { $0.hasPrefix("!") } ||
            active.contains { $0.hasPrefix("!") && $0 != ExclusionPattern.homeHiddenPair[1] }
        homeHiddenEnabled = !hasNegation && selected.contains {
            $0.id == ExclusionCatalogue.homeHiddenGroupID && disabledPresetPatterns.isDisjoint(with: $0.patterns)
        }
        let homePatterns = selected.filter { $0.scope == .home }.flatMap(\.patterns)
        literalHomeParents = hasNegation ? [] : homePatterns.filter {
            !disabledPresetPatterns.contains($0) &&
                $0.hasPrefix("/") && !$0.contains("*") && !$0.contains("?")
        }
        let treePatterns = selected.filter { $0.scope == .tree }.flatMap(\.patterns)
        literalTreeComponents = hasNegation ? [] : Set(treePatterns.filter {
            !disabledPresetPatterns.contains($0) &&
                !$0.hasPrefix("!") && !$0.contains("/") && !$0.contains("*") && !$0.contains("?")
        })
    }

    public func isCoveredByHomeHiddenState(_ pattern: String, in group: ExclusionCatalogue.Group) -> Bool {
        guard homeHiddenEnabled, canBeCoveredByHomeRule(pattern, in: group),
              let first = pattern.split(separator: "/").first,
              first.hasPrefix("."), first != ".git", !first.contains("*"), !first.contains("?")
        else { return false }
        return true
    }

    public func covers(_ pattern: String, in group: ExclusionCatalogue.Group) -> Bool {
        guard group.policy != .manual, group.id != ExclusionCatalogue.homeHiddenGroupID,
              !pattern.hasPrefix("!")
        else { return false }
        // A tree-wide literal excludes every path containing that component,
        // including more specific home or tree rules beneath it. The rule
        // itself must remain in the effective set.
        if pattern.split(separator: "/").contains(where: {
            String($0) != pattern && literalTreeComponents.contains(String($0))
        }) { return true }
        guard canBeCoveredByHomeRule(pattern, in: group) else { return false }
        return isCoveredByHomeHiddenState(pattern, in: group) ||
            literalHomeParents.contains { pattern.hasPrefix($0 + "/") }
    }

    public func coveredPatterns(in group: ExclusionCatalogue.Group) -> Set<String> {
        Set(group.patterns.filter { covers($0, in: group) })
    }

    private func canBeCoveredByHomeRule(_ pattern: String, in group: ExclusionCatalogue.Group) -> Bool {
        group.scope == .home && group.policy != .manual &&
            group.id != ExclusionCatalogue.homeHiddenGroupID && pattern.hasPrefix("/")
    }
}
