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
            ExclusionPolicyEditor(policy: policy, destination: .defaults { updated in
                if let workspaceID {
                    state.exclusionPreferences.workspaceOverrides[workspaceID.uuidString] = updated
                } else {
                    state.exclusionPreferences.global = updated
                }
            })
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
