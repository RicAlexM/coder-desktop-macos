import SwiftUI
import VPNLib

// swiftlint:disable file_length

struct ExclusionPolicyEditor: View {
    @Environment(\.dismiss) private var dismiss
    let policy: ExclusionPolicy
    let destination: Destination
    private let catalogue: ExclusionCatalogue?
    @State private var homeConfirmed: Bool
    @State private var panel: Panel = .rules
    @State private var preview: ExclusionPreview?
    @State private var previewedRules: [ExclusionRule]?
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var previewTask: Task<Void, Never>?

    enum Destination {
        case defaults((ExclusionPolicy) -> Void)
        case folder(Folder)
    }

    struct Folder {
        let localPath: String
        let remotePath: String
        let workspaceName: String
        let currentPatterns: [String]
        let otherPatterns: [String]
        let homeConfirmed: Bool
        let accept: (ExclusionPolicy, Bool, [String]) -> Void
    }

    private enum Panel: String, CaseIterable, Identifiable {
        case rules = "Rules"
        case preview = "Preview"
        var id: Self { self }
    }

    private var folder: Folder? {
        if case let .folder(folder) = destination {
            folder
        } else {
            nil
        }
    }

    private var homeAllowed: Bool { folder == nil || homeConfirmed }
    private var applicableRules: [ExclusionRule]? {
        try? result.get().rules(homeRootConfirmed: homeAllowed)
    }

    private var previewReady: Bool {
        guard let preview, let previewedRules else { return false }
        return previewedRules == applicableRules && preview.inaccessiblePaths.isEmpty && !loading
    }

    @State private var groups: Set<String>
    @State private var disabledPatterns: Set<String>
    @State private var workspaceReclaimGroups: Set<String>
    @State private var custom: String

    init(policy: ExclusionPolicy, destination: Destination) {
        self.policy = policy
        self.destination = destination
        _homeConfirmed = if case let .folder(folder) = destination {
            State(initialValue: folder.homeConfirmed)
        } else {
            State(initialValue: true)
        }
        let catalogue = try? ExclusionCatalogue.load()
        self.catalogue = catalogue
        let savedGroups = Set(policy.selectedGroupIDs)
        _groups = State(initialValue: savedGroups.intersection(catalogue?.selectableGroupIDs ?? savedGroups))
        _disabledPatterns = State(initialValue: policy.disabledPresetPatterns)
        _workspaceReclaimGroups = State(initialValue: Set(policy.workspaceReclaim.groupIDs))
        _custom = State(initialValue: policy.customPatterns.joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            editorHeader
            if let catalogue {
                HSplitView {
                    presetPicker(catalogue).frame(minWidth: 310).disabled(loading)
                    details.frame(minWidth: 340)
                }
            } else {
                Text(ExclusionError.catalogueUnavailable.localizedDescription).foregroundStyle(.red)
            }
            Divider()
            editorActions
        }
        .padding(20)
        .frame(width: folder == nil ? 800 : 900, height: folder == nil ? 570 : 640)
        .onChange(of: applicableRules) { _, _ in
            previewTask?.cancel()
            preview = nil
            previewedRules = nil
            errorMessage = nil
        }
        .onDisappear { previewTask?.cancel() }
    }

    private var editorHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let folder {
                Text("Exclusions · \(folder.workspaceName)").font(.title2.bold())
                Text(folder.localPath).font(.caption.monospaced()).textSelection(.enabled)
                Text(folder.remotePath).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    Toggle("Include home-only presets", isOn: $homeConfirmed).disabled(loading)
                    Text("Select when the remote path is the workspace home.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Changes here apply to this folder. Manage workspace defaults in Exclusion Settings.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Exclusion policy").font(.title2.bold())
                Text("Choose presets and patterns. Home rules require confirmation in the folder editor.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let folder {
                Picker("Exclusion details", selection: $panel) {
                    ForEach(Panel.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }.pickerStyle(.segmented).labelsHidden()
                switch panel {
                case .rules:
                    policyDetails.disabled(loading)
                case .preview:
                    ExclusionPreviewPane(
                        preview: preview, currentPatterns: folder.currentPatterns,
                        proposedRuleCount: applicableRules?.count ?? 0, errorMessage: errorMessage, loading: loading
                    )
                }
            } else {
                policyDetails
            }
        }
    }

    private var editorActions: some View {
        HStack {
            if folder != nil {
                Text("Estimated local footprint. Existing files are retained.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { previewTask?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            switch destination {
            case let .defaults(save):
                Button("Save policy") {
                    if let updated = try? result.get() { save(updated); dismiss() }
                }.keyboardShortcut(.defaultAction).disabled((try? result.get()) == nil)
            case let .folder(folder):
                if loading {
                    Button("Stop preview") { previewTask?.cancel() }
                } else {
                    Button("Preview exclusions") { startPreview(folder) }.disabled(applicableRules == nil)
                }
                Button("Use reviewed rules") {
                    guard previewReady, let updated = try? result.get(), let rules = applicableRules else { return }
                    folder.accept(updated, homeConfirmed, rules.map(\.pattern))
                    dismiss()
                }.keyboardShortcut(.defaultAction).disabled(!previewReady)
            }
        }
    }

    private func startPreview(_ folder: Folder) {
        guard let rules = applicableRules else { return }
        preview = nil
        previewedRules = nil
        errorMessage = nil
        loading = true
        panel = .preview
        previewTask = Task {
            defer { loading = false }
            do {
                try ExclusionRoot.validate(folder.remotePath)
                let result = try await ExclusionPreview.scan(localPath: folder.localPath, rules: rules)
                guard !Task.isCancelled, applicableRules == rules else { return }
                preview = result
                previewedRules = rules
            } catch is CancellationError {} catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

extension ExclusionPolicyEditor {
    // swiftlint:disable:next function_body_length
    private func presetPicker(_ catalogue: ExclusionCatalogue) -> some View {
        let coverage = ExclusionPresetCoverage(
            catalogue: catalogue, selectedGroupIDs: groups,
            disabledPresetPatterns: disabledPatterns, customPatterns: customPatterns
        )
        let eligible = Set(catalogue.groups.filter {
            $0.policy != .manual && ($0.scope == .tree || homeAllowed)
        }.map(\.id))
        let authorityCoverage = ExclusionPresetCoverage(
            catalogue: catalogue, selectedGroupIDs: workspaceReclaimGroups,
            disabledPresetPatterns: disabledPatterns, customPatterns: []
        )
        let homeCategoryIDs = Set(catalogue.groups.filter { $0.scope == .home && $0.policy != .manual }.map(\.id))
        let broad = catalogue.groups.filter { $0.id == ExclusionCatalogue.homeHiddenGroupID }
        let other = catalogue.groups.filter { $0.id != ExclusionCatalogue.homeHiddenGroupID }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Presets").font(.headline)
                Spacer()
                Button("Select all") {
                    groups.formUnion(eligible)
                }.disabled(groups.isSuperset(of: eligible))
                Button("Clear all") {
                    groups.removeAll()
                }.disabled(groups.isEmpty)
            }.padding(.horizontal, 8)
            Text("Home root only targets entries at the workspace home root. " +
                "Folder and subfolders applies at any depth in the synced folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
            Toggle("Allow removal of differing local copies for all home presets", isOn: Binding(
                get: { workspaceReclaimGroups.isSuperset(of: homeCategoryIDs) },
                set: { enabled in
                    if enabled {
                        workspaceReclaimGroups.formUnion(homeCategoryIDs)
                    } else {
                        workspaceReclaimGroups.subtract(homeCategoryIDs)
                    }
                }
            )).disabled(!homeAllowed).padding(.horizontal, 8)
            Text("When enabled, excluded local files can be removed even if they differ from the workspace. " +
                "A workspace copy must exist, and you confirm removal in Reclaim Local Space.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(broad + other) { group in
                        groupRow(group, coverage: coverage, authorityCoverage: authorityCoverage)
                    }
                }.padding(8)
            }
        }
    }

    // swiftlint:disable:next function_body_length
    private func groupRow(
        _ group: ExclusionCatalogue.Group, coverage: ExclusionPresetCoverage, authorityCoverage: ExclusionPresetCoverage
    ) -> some View {
        let available = group.scope == .tree || homeAllowed
        let covered = available ? coverage.coveredPatterns(in: group) : []
        let fullyCovered = !group.patterns.isEmpty && covered.count == group.patterns.count
        let homeHiddenCoversAll = fullyCovered && group.patterns.allSatisfy {
            coverage.isCoveredByHomeHiddenState($0, in: group)
        }
        return VStack(alignment: .leading, spacing: 4) {
            if group.policy == .manual {
                Text(group.title).font(.headline)
                Text("Manual review only").font(.caption).foregroundStyle(.secondary)
            } else {
                Toggle(group.title, isOn: Binding(
                    get: { fullyCovered || groups.contains(group.id) },
                    set: { enabled in
                        if enabled {
                            groups.insert(group.id)
                        } else {
                            groups.remove(group.id)
                        }
                    }
                )).font(.headline).disabled(fullyCovered || !available)
                if !available {
                    Text("Home-only preset").font(.caption).foregroundStyle(.secondary)
                } else if fullyCovered {
                    Label(
                        homeHiddenCoversAll ? "Included by Home Hidden State" :
                            group.id == "agent_history" && groups.contains("ai_tool_state")
                            ? "Included by AI Tool State" : "Included by selected presets",
                        systemImage: "checkmark.circle"
                    ).font(.caption).foregroundStyle(.secondary)
                } else {
                    let scope = group.scope == .tree ? "Folder and subfolders" : "Home root only"
                    Text("\(group.policy.rawValue.capitalized) · \(scope) · " +
                        "\(group.patterns.count) \(group.patterns.count == 1 ? "pattern" : "patterns")")
                        .font(.caption).foregroundStyle(.secondary)
                    if !covered.isEmpty {
                        Text("\(covered.count) covered · \(group.patterns.count - covered.count) additional")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text(group.note).font(.caption).foregroundStyle(.secondary)
            if group.scope == .home, group.policy != .manual,
               groups.contains(group.id) || !covered.isEmpty || workspaceReclaimGroups.contains(group.id)
            {
                let authorityCovered = !group.patterns.isEmpty &&
                    authorityCoverage.coveredPatterns(in: group).count == group.patterns.count
                Toggle("Allow removal of differing local copies", isOn: Binding(
                    get: { authorityCovered || workspaceReclaimGroups.contains(group.id) },
                    set: { enabled in
                        if enabled {
                            workspaceReclaimGroups.insert(group.id)
                        } else {
                            workspaceReclaimGroups.remove(group.id)
                        }
                    }
                )).font(.caption).disabled(!available || authorityCovered)
                if authorityCovered {
                    Text("Already allowed by a broader preset.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            DisclosureGroup("Patterns") {
                ForEach(group.patterns, id: \.self) { pattern in
                    patternRow(pattern, group: group, covered: covered).disabled(!available)
                }
            }
            Divider()
        }
    }

    @ViewBuilder
    private func patternRow(_ pattern: String, group: ExclusionCatalogue.Group, covered: Set<String>) -> some View {
        if covered.contains(pattern) {
            HStack {
                Toggle(pattern, isOn: .constant(true)).disabled(true)
                Spacer()
                Text("Included").foregroundStyle(.secondary)
            }.font(.caption.monospaced())
        } else if group.policy == .manual || group.id == ExclusionCatalogue.homeHiddenGroupID {
            Text(pattern).font(.caption.monospaced()).textSelection(.enabled)
        } else {
            Toggle(pattern, isOn: Binding(
                get: { groups.contains(group.id) && !disabledPatterns.contains(pattern) },
                set: { enabled in
                    if enabled {
                        disabledPatterns.remove(pattern)
                    } else {
                        disabledPatterns.insert(pattern)
                    }
                }
            )).font(.caption.monospaced()).disabled(!groups.contains(group.id))
        }
    }

    private var policyDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Custom rules (one per line)").font(.headline)
            TextEditor(text: $custom).font(.body.monospaced()).frame(height: 100)
                .border(.secondary.opacity(0.3))
            switch result {
            case let .success(updated):
                let rules = updated.rules(homeRootConfirmed: homeAllowed)
                Text("Effective rules (\(rules.count))").font(.headline)
                if catalogue?.version != policy.catalogueVersion, updated.effectiveRules != policy.effectiveRules {
                    Text("Review these updated rules before saving.").font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if rules.isEmpty { Text("No exclusions selected.").foregroundStyle(.secondary) }
                        ForEach(Array(rules.enumerated()), id: \.offset) { _, rule in
                            Text(rule.pattern).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        if let folder {
                            currentRules(folder)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            case let .failure(error):
                Text(error.localizedDescription).foregroundStyle(.red)
            }
        }.padding(8)
    }

    private func currentRules(_ folder: Folder) -> some View {
        DisclosureGroup("Current session rules (\(folder.currentPatterns.count))") {
            VStack(alignment: .leading, spacing: 4) {
                if folder.currentPatterns.isEmpty { Text("No explicit rules.").foregroundStyle(.secondary) }
                ForEach(Array(folder.currentPatterns.enumerated()), id: \.offset) { _, pattern in
                    Text(pattern).font(.caption.monospaced()).textSelection(.enabled)
                }
                if !folder.otherPatterns.isEmpty {
                    Text("Additional existing rules (migration unavailable)").font(.caption.bold())
                    ForEach(Array(folder.otherPatterns.enumerated()), id: \.offset) { _, pattern in
                        Text(pattern).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.top, 6)
    }

    private var customPatterns: [String] {
        var patterns = custom.isEmpty ? [] : custom.components(separatedBy: "\n")
        if patterns.last == "" { patterns.removeLast() }
        return patterns
    }

    private var result: Result<ExclusionPolicy, Error> {
        guard let catalogue else { return .failure(ExclusionError.catalogueUnavailable) }
        return Result {
            try ExclusionPolicy.resolve(
                catalogue: catalogue, selectedGroupIDs: groups, disabledPresetPatterns: disabledPatterns,
                customPatterns: customPatterns, workspaceReclaimGroupIDs: workspaceReclaimGroups
            )
        }
    }
}
