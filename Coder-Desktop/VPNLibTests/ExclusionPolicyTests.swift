import Foundation
import Testing
@testable import VPNLib

struct ExclusionPolicyTests {
    @Test
    func catalogueAndFrozenPolicies() throws {
        let catalogue = try ExclusionCatalogue.load()
        #expect(catalogue.groups.count == 24)
        #expect(catalogue.groups.reduce(0) { $0 + $1.patterns.count } == 262)
        #expect(catalogue.version == 5)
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
        #expect(policy.effectiveRules.count == 12)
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
    func homeHiddenStateOptimisesCoveredHomePresetsAndKeepsAdditionalRules() throws {
        let catalogue = try ExclusionCatalogue.load()
        let selected: Set<String> = [
            ExclusionCatalogue.homeHiddenGroupID, "cache", "runtime", "compiled", "web_generated",
        ]
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: selected, disabledPresetPatterns: [], customPatterns: []
        )
        let coverage = ExclusionPresetCoverage(
            catalogue: catalogue, selectedGroupIDs: selected, disabledPresetPatterns: [], customPatterns: []
        )
        let runtime = try #require(catalogue.groups.first { $0.id == "runtime" })
        let compiled = try #require(catalogue.groups.first { $0.id == "compiled" })
        let web = try #require(catalogue.groups.first { $0.id == "web_generated" })
        #expect(coverage.coveredPatterns(in: runtime).count == runtime.patterns.count)
        #expect(coverage.coveredPatterns(in: compiled).count == 14)
        #expect(coverage.coveredPatterns(in: web).isEmpty)
        let sensitive = try #require(catalogue.groups.first { $0.id == "sensitive" })
        #expect(coverage.coveredPatterns(in: sensitive).count == sensitive.patterns.count)
        #expect(policy.rules(homeRootConfirmed: true).filter { $0.scope == .home }.map(\.pattern) == [
            "/go/pkg/mod", "/go/pkg/sumdb", "/.*", "!/.git",
        ])
        #expect(policy.rules(homeRootConfirmed: false).map(\.pattern) == web.patterns)
        #expect(Set(policy.selectedGroupIDs) == selected)
        let matcher = try ExclusionMatcher(rules: policy.rules(homeRootConfirmed: true))
        #expect(matcher.match(relativePath: ".mutagen").excludedRule != nil)
        #expect(matcher.match(relativePath: "go/pkg/mod").excludedRule != nil)
        #expect(matcher.match(relativePath: ".git").excludedRule == nil)
        #expect(matcher.match(relativePath: "project/.gitignore").excludedRule == nil)
    }

    @Test
    func selectAllKeepsOnlyAdditionalRulesAndManualGroupsExcluded() throws {
        let catalogue = try ExclusionCatalogue.load()
        #expect(catalogue.selectableGroupIDs.count == 23)
        #expect(!catalogue.selectableGroupIDs.contains("local_secrets_and_state"))
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: catalogue.selectableGroupIDs,
            disabledPresetPatterns: [], customPatterns: []
        )
        #expect(policy.effectiveRules.filter { $0.scope == .home }.map(\.pattern) == [
            "/go/pkg/mod", "/go/pkg/sumdb", "/.*", "!/.git",
        ])
        #expect(policy.effectiveRules.filter { $0.scope == .tree }.count == 73)
    }

    @Test
    func literalParentsAndCustomNegationsPreserveMeaning() throws {
        let catalogue = try ExclusionCatalogue.load()
        let groups: Set = ["agent_history", "ai_tool_state"]
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: groups, disabledPresetPatterns: [], customPatterns: []
        )
        #expect(!policy.effectiveRules.contains { $0.pattern == "/.codex/sessions" })
        #expect(!policy.effectiveRules.contains { $0.pattern == "/.local/share/opencode/log" })
        #expect(policy.effectiveRules.contains { $0.pattern == "/.local/share/opencode" })
        let overridden = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: groups, disabledPresetPatterns: ["/.codex"], customPatterns: []
        )
        #expect(overridden.effectiveRules.contains { $0.pattern == "/.codex/sessions" })
        let withNegation = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: groups.union([ExclusionCatalogue.homeHiddenGroupID]),
            disabledPresetPatterns: [], customPatterns: ["!/.codex"]
        )
        let matcher = try ExclusionMatcher(rules: withNegation.rules(homeRootConfirmed: true))
        #expect(matcher.match(relativePath: ".codex").excludedRule == nil)
        #expect(matcher.match(relativePath: ".codex/sessions").excludedRule != nil)
        #expect(withNegation.effectiveRules.last?.pattern == "!/.codex")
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

extension ExclusionPolicyTests {
    @Test
    func workspaceReclaimPreferencesAreScopedAndFrozen() throws {
        let catalogue = try ExclusionCatalogue.load()
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: ["home_hidden_state"], disabledPresetPatterns: [],
            customPatterns: [], workspaceReclaimGroupIDs: ["ai_tool_state"]
        )
        #expect(policy.workspaceReclaim.allows(".codex/session"))
        #expect(policy.workspaceReclaim.allows(".local/share/opencode/opencode.db"))
        #expect(!policy.workspaceReclaim.allows(".local/share/other"))
        #expect(!policy.workspaceReclaim.allows(".ssh/id_ed25519"))
        #expect(!policy.workspaceReclaim.allows(".mutagen/daemon"))
        let allHome = Set(catalogue.groups.filter { $0.scope == .home && $0.policy != .manual }.map(\.id))
        let global = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: ["home_hidden_state"], disabledPresetPatterns: [],
            customPatterns: [], workspaceReclaimGroupIDs: allHome
        )
        #expect(global.workspaceReclaim.allows(".local/share/other"))
        #expect(global.workspaceReclaim.allows("go/pkg/mod/module"))
        #expect(!global.workspaceReclaim.allows(".git/objects"))
        #expect(!global.workspaceReclaim.allows(".mutagen/daemon"))

        var preferences = ExclusionPreferences()
        preferences.global = global
        let workspace = UUID()
        preferences.workspaceOverrides[workspace.uuidString] = policy
        let folder = ExclusionFolderKey(local: "/tmp/work/", host: "workspace.coder", remote: "/home/coder/")
        #expect(preferences.reclaimPolicy(workspaceID: workspace, folder: folder) == policy.workspaceReclaim)
        preferences.setReclaimPolicy(.empty, folder: folder)
        let restored = try JSONDecoder().decode(ExclusionPreferences.self, from: JSONEncoder().encode(preferences))
        #expect(restored.reclaimPolicy(workspaceID: workspace, folder: folder).isEmpty)
        #expect(restored.reclaimPolicy(workspaceID: nil, folder: folder).isEmpty)
        #expect(restored.global.workspaceReclaim == global.workspaceReclaim)

        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(policy)) as? [String: Any])
        old.removeValue(forKey: "workspaceReclaimPolicy")
        let legacy = try JSONDecoder().decode(ExclusionPolicy.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.workspaceReclaim.isEmpty)
        #expect(legacy.effectiveRules == policy.effectiveRules)
    }

    @Test
    func treePresetsRemainSelectableAndCoverNarrowerHomeRules() throws {
        let catalogue = try ExclusionCatalogue.load()
        let homeHidden = ExclusionCatalogue.homeHiddenGroupID
        let editorNoise = try #require(catalogue.groups.first { $0.id == "editor_noise" })
        let gradle = try #require(catalogue.groups.first { $0.id == "gradle" })
        let groups: Set<String> = [homeHidden, "build_generated"]
        let coverage = ExclusionPresetCoverage(
            catalogue: catalogue, selectedGroupIDs: groups, disabledPresetPatterns: [], customPatterns: []
        )
        #expect(coverage.coveredPatterns(in: editorNoise).isEmpty)
        #expect(coverage.coveredPatterns(in: gradle).count == gradle.patterns.count)

        let selected: Set = ["build_generated", "gradle", "editor_noise"]
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: selected, disabledPresetPatterns: [], customPatterns: []
        )
        #expect(policy.effectiveRules.contains { $0.pattern == ".gradle" })
        #expect(!policy.effectiveRules.contains { $0.groupID == "gradle" })
        #expect(policy.effectiveRules.filter { $0.groupID == editorNoise.id }.map(\.pattern) == editorNoise.patterns)

        let disabled = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: selected, disabledPresetPatterns: [".gradle"], customPatterns: []
        )
        #expect(disabled.effectiveRules.filter { $0.groupID == "gradle" }.count == gradle.patterns.count)
        let negated = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: selected, disabledPresetPatterns: [], customPatterns: ["!/.gradle"]
        )
        #expect(negated.effectiveRules.filter { $0.groupID == "gradle" }.count == gradle.patterns.count)
    }

    @Test
    func problemPathsRequireAnExplicitExclusionWithoutNegation() throws {
        let home = try ExclusionPattern.compile(["/.*", "!/.git"])
        #expect(ExclusionPattern.excludesProblemPath(".codex/tmp/link", using: home))
        #expect(!ExclusionPattern.excludesProblemPath(".git/objects/link", using: home))
        #expect(!ExclusionPattern.excludesProblemPath("repo/.codex/tmp/link", using: home))
        #expect(!ExclusionPattern.excludesProblemPath("", using: home))
        #expect(!ExclusionPattern.excludesProblemPath(".codex/../source", using: home))
        let tree = try ExclusionPattern.compile(["node_modules", "!repo/node_modules/link"])
        #expect(ExclusionPattern.excludesProblemPath("repo/node_modules/other", using: tree))
        #expect(!ExclusionPattern.excludesProblemPath("repo/node_modules/link", using: tree))
    }
}

struct ExclusionPresetSuggestionTests {
    @Test
    func suggestsInfraPresetForNestedProviderProblems() throws {
        let catalogue = try ExclusionCatalogue.load()
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: [ExclusionCatalogue.homeHiddenGroupID],
            disabledPresetPatterns: [".terragrunt-stack"], customPatterns: [".custom-cache"]
        )
        let paths = [
            "apisix/.terraform/providers/registry.opentofu.org/hashicorp/vault/5.10.1/linux_amd64",
            "vault-proxy/.terraform/providers/provider",
            "project/.git/objects/link",
        ]
        let suggestion = try #require(policy.suggestPresets(for: paths, catalogue: catalogue, homeRootConfirmed: true))
        #expect(suggestion.presetTitles == ["Infra Generated"])
        #expect(suggestion.coveredPaths == Array(paths.prefix(2)))
        #expect(suggestion.policy.selectedGroupIDs.contains("infra_generated"))
        #expect(suggestion.policy.disabledPresetPatterns == policy.disabledPresetPatterns)
        #expect(suggestion.policy.customPatterns == policy.customPatterns)
        #expect(suggestion.policy.workspaceReclaim == policy.workspaceReclaim)
        #expect(!policy.selectedGroupIDs.contains("infra_generated"))
    }

    @Test
    func suggestsApplicablePresetsAndRespectsCustomExceptions() throws {
        let catalogue = try ExclusionCatalogue.load()
        let homePath = ".local/share/opencode/opencode.db-shm"
        let treePath = "project/.terraform/provider"
        let policy = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: ["infra_generated"],
            disabledPresetPatterns: [".terraform", ".terragrunt-stack"], customPatterns: []
        )
        let paths = [homePath, treePath]
        let tree = try #require(policy.suggestPresets(for: paths, catalogue: catalogue, homeRootConfirmed: false))
        #expect(tree.presetTitles == ["Infra Generated"])
        #expect(tree.coveredPaths == [treePath])
        #expect(tree.policy.disabledPresetPatterns == [".terragrunt-stack"])
        let home = try #require(policy.suggestPresets(for: paths, catalogue: catalogue, homeRootConfirmed: true))
        #expect(home.presetTitles == ["AI Tool State", "Infra Generated"])
        #expect(home.coveredPaths == paths)
        let exceptions = try ExclusionPolicy.resolve(
            catalogue: catalogue, selectedGroupIDs: [], disabledPresetPatterns: [],
            customPatterns: ["!**/.terraform/provider"]
        )
        #expect(exceptions.suggestPresets(
            for: [treePath, "project/.env", "project/.git/objects/link"],
            catalogue: catalogue, homeRootConfirmed: true
        ) == nil)
    }
}
