import SwiftUI
import VPNLib

struct ExclusionSettingsView<VPN: VPNService>: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var vpn: VPN
    @State private var workspaceID: UUID?
    @State private var editing = false

    private var policy: ExclusionPolicy { state.exclusionPreferences.policy(workspaceID: workspaceID) }
    private var hasOverride: Bool {
        workspaceID.map { state.exclusionPreferences.workspaceOverrides[$0.uuidString] != nil } ?? false
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Exclusion Settings")
                .font(.headline)
                .padding(.top, 20)
            policyForm
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 600)
        .sheet(isPresented: $editing) {
            ExclusionPolicyEditor(policy: policy) { updated in
                if let workspaceID {
                    state.exclusionPreferences.workspaceOverrides[workspaceID.uuidString] = updated
                } else {
                    state.exclusionPreferences.global = updated
                }
            }
        }
    }

    private var policyForm: some View {
        Form {
            Section {
                Picker("Exclusion policy", selection: $workspaceID) {
                    Text("Global defaults").tag(nil as UUID?)
                    ForEach(vpn.menuState.workspaces.values.sorted()) { workspace in
                        Text(workspace.name).tag(Optional(workspace.id))
                    }
                    ForEach(offlineOverrides, id: \.self) { id in
                        Text("Saved workspace \(id.uuidString)").tag(Optional(id))
                    }
                }
                if let workspaceID {
                    Toggle("Use global defaults", isOn: Binding(
                        get: { !hasOverride },
                        set: { inherit in
                            state.exclusionPreferences.workspaceOverrides[workspaceID.uuidString] = if inherit {
                                nil
                            } else {
                                state.exclusionPreferences.global
                            }
                        }
                    ))
                }
                LabeledContent("Selected presets", value: "\(policy.selectedGroupIDs.count)")
                LabeledContent("Rules", value: "\(policy.effectiveRules.count)")
                Button("Edit exclusion policy…") { editing = true }
                    .disabled(workspaceID != nil && !hasOverride)
            } footer: {
                Text("Defaults apply to future syncs after review. Existing sessions retain rules until migrated.")
                Text("Exclusions prevent future synchronization of selected paths. Files remain on both sides.")
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .scrollIndicators(.hidden)
        .frame(height: workspaceID == nil ? 225 : 265)
    }

    private var offlineOverrides: [UUID] {
        state.exclusionPreferences.workspaceOverrides.keys.compactMap(UUID.init(uuidString:))
            .filter { vpn.menuState.workspaces[$0] == nil }.sorted { $0.uuidString < $1.uuidString }
    }
}

struct ExclusionPolicyEditor: View {
    @Environment(\.dismiss) private var dismiss
    let policy: ExclusionPolicy
    let save: (ExclusionPolicy) -> Void
    @State private var catalogue = try? ExclusionCatalogue.load()
    @State private var groups: Set<String>
    @State private var disabledPatterns: Set<String>
    @State private var custom: String
    @State private var changed = false

    init(policy: ExclusionPolicy, save: @escaping (ExclusionPolicy) -> Void) {
        self.policy = policy
        self.save = save
        _groups = State(initialValue: Set(policy.selectedGroupIDs))
        _disabledPatterns = State(initialValue: policy.disabledPresetPatterns)
        _custom = State(initialValue: policy.customPatterns.joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Exclusion policy").font(.title2.bold())
            Text("Choose presets and patterns. Home rules require confirmation in the folder editor.")
                .foregroundStyle(.secondary)
            if let catalogue {
                if catalogue.version != policy.catalogueVersion {
                    Button("Review catalogue version \(catalogue.version)") {
                        groups.formIntersection(Set(catalogue.groups.filter { $0.policy != .manual }.map(\.id)))
                        changed = true
                    }
                }
                HSplitView {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(catalogue.groups) { group in groupRow(group) }
                        }.padding(8)
                    }.frame(minWidth: 310)
                    policyDetails.frame(minWidth: 340)
                }
            } else {
                Text(ExclusionError.catalogueUnavailable.localizedDescription).foregroundStyle(.red)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save policy") {
                    if let updated = try? result.get() { save(updated); dismiss() }
                }.keyboardShortcut(.defaultAction).disabled((try? result.get()) == nil || catalogue == nil)
            }
        }
        .padding(20)
        .frame(width: 800, height: 570)
    }

    private func groupRow(_ group: ExclusionCatalogue.Group) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if group.policy == .manual {
                Text(group.title).font(.headline)
                Text("Manual review only").font(.caption).foregroundStyle(.secondary)
            } else {
                Toggle(group.title, isOn: Binding(
                    get: { groups.contains(group.id) },
                    set: { enabled in
                        changed = true
                        if enabled { groups.insert(group.id) } else { groups.remove(group.id) }
                    }
                )).font(.headline)
                Text("\(group.policy.rawValue.capitalized) · \(group.scope.rawValue) · " +
                    "\(group.patterns.count) \(group.patterns.count == 1 ? "pattern" : "patterns")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(group.note).font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("Patterns") {
                ForEach(group.patterns, id: \.self) { pattern in
                    if group.policy == .manual || group.id == ExclusionCatalogue.homeHiddenGroupID {
                        Text(pattern).font(.caption.monospaced()).textSelection(.enabled)
                    } else {
                        Toggle(pattern, isOn: Binding(
                            get: { !disabledPatterns.contains(pattern) },
                            set: { enabled in
                                changed = true
                                if enabled {
                                    disabledPatterns.remove(pattern)
                                } else {
                                    disabledPatterns.insert(pattern)
                                }
                            }
                        )).font(.caption.monospaced()).disabled(!groups.contains(group.id))
                    }
                }
            }
            Divider()
        }
    }

    private var policyDetails: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Custom rules (one per line)").font(.headline)
            TextEditor(text: $custom).font(.body.monospaced()).frame(height: 100)
                .border(.secondary.opacity(0.3)).onChange(of: custom) { _, _ in changed = true }
            Text("Ordered effective rules").font(.headline)
            switch result {
            case let .success(updated):
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if updated.effectiveRules.isEmpty {
                            Text("No exclusions selected.").foregroundStyle(.secondary)
                        }
                        ForEach(Array(updated.effectiveRules.enumerated()), id: \.offset) { _, rule in
                            Text(rule.pattern).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            case let .failure(error):
                Text(error.localizedDescription).foregroundStyle(.red)
            }
        }.padding(8)
    }

    private var result: Result<ExclusionPolicy, Error> {
        guard changed else { return .success(policy) }
        guard let catalogue else { return .failure(ExclusionError.catalogueUnavailable) }
        var patterns = custom.isEmpty ? [] : custom.components(separatedBy: "\n")
        if patterns.last == "" { patterns.removeLast() }
        return Result {
            try ExclusionPolicy.resolve(
                catalogue: catalogue, selectedGroupIDs: groups, disabledPresetPatterns: disabledPatterns,
                customPatterns: patterns
            )
        }
    }
}
