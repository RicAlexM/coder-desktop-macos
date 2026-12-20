import Foundation

/// The supported Mutagen-style pattern subset: literal path components, *, ?, complete ** components, and ! negation.
/// Directory-only and ambiguous glob syntax are rejected rather than silently approximated.
public struct ExclusionPattern: Sendable {
    public let pattern: String
    public let negated: Bool
    private let leafMatch: Bool
    private let expression: NSRegularExpression

    static let homeHiddenPair = ["/.*", "!/.git"]

    public init(_ pattern: String) throws {
        try self.init(pattern, allowingHomeHiddenPair: false)
    }

    private init(_ pattern: String, allowingHomeHiddenPair: Bool) throws {
        let isHomeHiddenRule = allowingHomeHiddenPair && Self.homeHiddenPair.contains(pattern)
        self.pattern = pattern
        negated = pattern.hasPrefix("!")
        var body = negated ? String(pattern.dropFirst()) : pattern
        let absolute = body.hasPrefix("/")
        if absolute { body.removeFirst() }
        let components = body.split(separator: "/", omittingEmptySubsequences: false)
        guard !body.isEmpty, !body.hasSuffix("/"), !body.hasPrefix("!"),
              body.rangeOfCharacter(from: .controlCharacters) == nil,
              body.rangeOfCharacter(from: CharacterSet(charactersIn: "[]{}\\")) == nil,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && ($0 != ".git" || isHomeHiddenRule) }),
              isHomeHiddenRule || body.contains(where: { !"*?./ ".contains($0) }),
              components.last != "**", components.allSatisfy({ !$0.contains("**") || $0 == "**" })
        else { throw ExclusionError.invalidPattern(pattern) }
        leafMatch = !absolute && components.count == 1
        // A double star followed by a slash matches zero or more complete path components.
        var regex = "^"
        for (index, part) in components.enumerated() {
            if part == "**" {
                regex += index == components.count - 1 ? ".*" : "(?:[^/]+/)*"
            } else {
                let partRegex = part.map { character in
                    switch character {
                    case "*": "[^/]*"
                    case "?": "[^/]"
                    default: NSRegularExpression.escapedPattern(for: String(character))
                    }
                }.joined()
                regex += partRegex
                if index < components.count - 1 { regex += "/" }
            }
        }
        expression = try NSRegularExpression(pattern: regex + "$")
    }

    /// Broad home-hidden matching is accepted only as the exact ordered pair with its Git exception.
    static func compile(_ patterns: [String]) throws -> [Self] {
        let reserved = patterns.filter { homeHiddenPair.contains($0) }
        if !reserved.isEmpty {
            guard reserved == homeHiddenPair,
                  let start = patterns.firstIndex(of: homeHiddenPair[0]),
                  patterns.indices.contains(start + 1), patterns[start + 1] == homeHiddenPair[1]
            else { throw ExclusionError.invalidGroup }
        }
        return try patterns.map { try Self($0, allowingHomeHiddenPair: !reserved.isEmpty) }
    }

    /// Evaluate every ancestor of a reported Mutagen path. An excluded
    /// directory also excludes its descendants. Conservatively refuse paths
    /// touched by a negation, which may reopen part of the ignored tree.
    static func excludesProblemPath(_ path: String, using patterns: [Self]) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { return false }
        var excluded = false
        var prefix = ""
        for component in components {
            prefix += prefix.isEmpty ? String(component) : "/" + component
            for pattern in patterns where pattern.matches(prefix) {
                if pattern.negated { return false }
                excluded = true
            }
        }
        return excluded
    }

    public func matches(_ relativePath: String) -> Bool {
        let path = leafMatch ? relativePath.split(separator: "/").last.map(String.init) ?? "" : relativePath
        return expression.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }
}

public struct ExclusionMatcher: Sendable {
    private let patterns: [ExclusionPattern]

    public init(rules: [ExclusionRule]) throws {
        guard rules.allSatisfy({ rule in
            !ExclusionPattern.homeHiddenPair.contains(rule.pattern) ||
                (rule.scope == .home && rule.groupID == ExclusionCatalogue.homeHiddenGroupID)
        }) else { throw ExclusionError.invalidGroup }
        patterns = try ExclusionPattern.compile(rules.map(\.pattern))
    }

    /// The last matching rule wins. Callers must not descend into an excluded parent to unignore a child.
    public func match(relativePath: String) -> (excludedRule: Int?, overlappingRules: Int) {
        var selected: Int?
        var positives = 0
        for (index, pattern) in patterns.enumerated() where pattern.matches(relativePath) {
            if pattern.negated { selected = nil } else { selected = index; positives += 1 }
        }
        return (selected, max(0, positives - 1))
    }
}
