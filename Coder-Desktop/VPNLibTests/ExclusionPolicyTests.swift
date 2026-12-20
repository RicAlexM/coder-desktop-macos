import Foundation
import Testing
@testable import VPNLib

struct ExclusionPolicyTests {
    @Test
    func catalogueAndFrozenPolicies() throws {
        let catalogue = try ExclusionCatalogue.load()
        #expect(catalogue.groups.count == 24)
        #expect(catalogue.groups.reduce(0) { $0 + $1.patterns.count } == 261)
        #expect(catalogue.version == 3)
        #expect(!catalogue.autoApply && !catalogue.autoCleanup)
        #expect(ExclusionPreferences().global.effectiveRules.isEmpty)
        for group in catalogue.groups where group.policy != .manual {
            _ = try ExclusionPolicy.resolve(catalogue: catalogue, selectedGroupIDs: [group.id],
                                            disabledPresetPatterns: [], customPatterns: [])
        }
        #expect(throws: ExclusionError.self) {
            try ExclusionPolicy.resolve(catalogue: catalogue, selectedGroupIDs: ["local_secrets_and_state"],
                                        disabledPresetPatterns: [], customPatterns: [])
        }
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: ["cache", "web_generated"],
            disabledPresetPatterns: [".next"], customPatterns: ["node_modules", "!node_modules"]
        )
        #expect(policy.rules(homeRootConfirmed: false).allSatisfy { $0.scope == .tree })
        #expect(policy.rules(homeRootConfirmed: true).contains { $0.pattern == "/.cache" })
        #expect(!policy.effectiveRules.contains { $0.pattern == ".next" })
        #expect(Array(policy.effectiveRules.suffix(2).map(\.pattern)) == ["node_modules", "!node_modules"])
        var preferences = ExclusionPreferences()
        preferences.global = policy
        let workspace = UUID()
        preferences.workspaceOverrides[workspace.uuidString] = .empty
        let restored = try JSONDecoder().decode(ExclusionPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(restored == preferences)
        #expect(restored.policy(workspaceID: workspace).effectiveRules.isEmpty)
        #expect(restored.policy(workspaceID: UUID()) == policy)
    }

    @Test
    func aiToolStateIsHomeScopedAndOptIn() throws {
        let catalogue = try ExclusionCatalogue.load()
        let previous = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: ["cache"], disabledPresetPatterns: [], customPatterns: []
        )
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(previous)) as? [String: Any] ?? [:]
        legacy["catalogueVersion"] = 1
        let restored = try JSONDecoder().decode(
            ExclusionPolicy.self, from: JSONSerialization.data(withJSONObject: legacy)
        )
        #expect(restored.catalogueVersion == 1)
        #expect(restored.effectiveRules.map(\.pattern) == ["/.cache"])
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: ["ai_tool_state"], disabledPresetPatterns: [], customPatterns: []
        )
        #expect(policy.effectiveRules.count == 11)
        #expect(policy.rules(homeRootConfirmed: false).isEmpty)
        let matcher = try ExclusionMatcher(rules: policy.rules(homeRootConfirmed: true))
        #expect(matcher.match(relativePath: ".codex").excludedRule != nil)
        #expect(matcher.match(relativePath: ".opencode").excludedRule != nil)
        #expect(matcher.match(relativePath: "project/.codex").excludedRule == nil)
        #expect(matcher.match(relativePath: "project/.claude").excludedRule == nil)
    }

    @Test
    func homeHiddenPairRequiresHomeScopeAndPreservesGit() throws {
        let catalogue = try ExclusionCatalogue.load()
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: [ExclusionCatalogue.homeHiddenGroupID],
            disabledPresetPatterns: [], customPatterns: []
        )
        #expect(policy.effectiveRules.map(\.pattern) == ["/.*", "!/.git"])
        #expect(policy.rules(homeRootConfirmed: false).isEmpty)
        let matcher = try ExclusionMatcher(rules: policy.rules(homeRootConfirmed: true))
        #expect(matcher.match(relativePath: ".local").excludedRule == 0)
        #expect(matcher.match(relativePath: ".codex").excludedRule == 0)
        #expect(matcher.match(relativePath: ".git").excludedRule == nil)
        #expect(matcher.match(relativePath: "repo/.github").excludedRule == nil)
        #expect(matcher.match(relativePath: "repo/.gitignore").excludedRule == nil)
        #expect(matcher.match(relativePath: "repo/source.swift").excludedRule == nil)
        for rules in [["/.*"], ["!/.git"], ["!/.git", "/.*"], ["/.*", "node_modules", "!/.git"]] {
            #expect(throws: ExclusionError.self) { try ExclusionPattern.compile(rules) }
        }
        #expect(throws: ExclusionError.self) { try ExclusionPattern("/.*") }
        #expect(throws: ExclusionError.self) { try ExclusionPattern("!/.git") }
        #expect(throws: ExclusionError.self) {
            try ExclusionPolicy.resolve(
                catalogue: catalogue, selectedGroupIDs: [ExclusionCatalogue.homeHiddenGroupID],
                disabledPresetPatterns: ["!/.git"], customPatterns: []
            )
        }
        #expect(throws: ExclusionError.self) {
            try ExclusionPolicy.resolve(
                catalogue: catalogue, selectedGroupIDs: [], disabledPresetPatterns: [],
                customPatterns: ["/.*", "!/.git"]
            )
        }
    }

    @Test
    func matchingAndUnsafeInputs() throws {
        let rules = ["/.cache", "node_modules", "**/.idea/workspace.xml", "name with spaces", "!node_modules"]
            .map { ExclusionRule(pattern: $0) }
        let matcher = try ExclusionMatcher(rules: rules)
        #expect(matcher.match(relativePath: ".cache").excludedRule == 0)
        #expect(matcher.match(relativePath: "repo/.cache").excludedRule == nil)
        #expect(matcher.match(relativePath: "repo/node_modules").excludedRule == nil)
        #expect(matcher.match(relativePath: ".idea/workspace.xml").excludedRule == 2)
        #expect(matcher.match(relativePath: "repo/deep/.idea/workspace.xml").excludedRule == 2)
        #expect(matcher.match(relativePath: "repo/name with spaces").excludedRule == 3)
        for path in [".terraform.lock.hcl", "gradle/wrapper", ".env.example", ".github", "Node_Modules"] {
            #expect(matcher.match(relativePath: path).excludedRule == nil)
        }
        for pattern in ["", "/", "*", "**", "*.*", "!", "foo/", "[ab]", "a{b,c}", "../foo", ".git", "foo/**"] {
            #expect(throws: ExclusionError.self) { try ExclusionPattern(pattern) }
        }
        for root in ["", "/", "relative", "/../foo", "/./foo"] {
            #expect(throws: ExclusionError.self) { try ExclusionRoot.validate(root) }
        }
    }

    @Test
    func readOnlyPreview() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let local = root.appending(path: "local root")
        let external = root.appending(path: "external")
        defer { try? FileManager.default.removeItem(at: root) }
        for path in [".cache", "repo/.cache", "repo/node_modules", "repo/.idea", ".idea", "repo/gradle/wrapper"] {
            try FileManager.default.createDirectory(at: local.appending(path: path), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let matched = [
            ".cache/sentinel", "repo/node_modules/sentinel", "repo/.idea/workspace.xml", ".idea/workspace.xml",
        ]
        let kept = [
            "repo/.cache/sentinel", "repo/.terraform.lock.hcl", "repo/.env.example",
            "repo/gradle/wrapper/gradle-wrapper.jar",
        ]
        for name in matched + kept {
            try Data(repeating: 65, count: 8192).write(to: local.appending(path: name))
        }
        try Data(repeating: 66, count: 16384).write(to: external.appending(path: "external-sentinel"))
        try FileManager.default.createSymbolicLink(
            at: local.appending(path: "repo/node_modules/external"), withDestinationURL: external
        )
        let rules = ["/.cache", "node_modules", "**/.idea/workspace.xml", "**/node_modules", "!node_modules/sentinel"]
            .map { ExclusionRule(pattern: $0) }
        let preview = try await ExclusionPreview.scan(localPath: local.path(percentEncoded: false), rules: rules)
        #expect(Set(preview.matches.map(\.path)) == [
            ".cache", "repo/node_modules", "repo/.idea/workspace.xml", ".idea/workspace.xml",
        ])
        #expect(preview.overlappingMatches == 1)
        #expect(preview.allocatedBytes > 0)
        #expect(preview.inaccessiblePaths.isEmpty)
        #expect(preview.matches.first { $0.path == "repo/node_modules" }?.entryCount == 3)
        for name in matched + kept {
            #expect(try Data(contentsOf: local.appending(path: name)) == Data(repeating: 65, count: 8192))
        }
        let externalBytes = try Data(contentsOf: external.appending(path: "external-sentinel"))
        #expect(externalBytes == Data(repeating: 66, count: 16384))
    }
}
