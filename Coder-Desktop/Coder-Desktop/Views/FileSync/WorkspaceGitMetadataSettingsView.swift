import SwiftUI

struct WorkspaceGitMetadataOption: Identifiable, Equatable {
    let id: UUID
    let name: String
    var enabled: Bool
    var sessionCount: Int
    var includedSessionCount: Int
    var hasKnownAgent: Bool
}

struct WorkspaceGitMetadataSettingsView: View {
    let workspaces: [WorkspaceGitMetadataOption]
    let onApply: @MainActor (UUID, Bool) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var enabled = false
    @State private var applying = false
    @State private var error: String?

    private var selected: WorkspaceGitMetadataOption? {
        workspaces.first { $0.id == selectedID }
    }

    private var affectedCount: Int {
        guard let selected else { return 0 }
        return enabled ? selected.sessionCount - selected.includedSessionCount : selected.includedSessionCount
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker("Workspace", selection: $selectedID) {
                        ForEach(workspaces) { workspace in
                            Text(workspace.name).tag(Optional(workspace.id))
                        }
                        if selectedID == nil { Text("Select a workspace").tag(nil as UUID?) }
                    }
                }
                Section {
                    Toggle("Sync Git metadata", isOn: $enabled)
                        .disabled(selected?.hasKnownAgent != true)
                } footer: {
                        Text("""
                        Includes .git and other version-control metadata in every synchronized folder, \
                        including repositories created later.
                        """)
                }
                if let selected {
                    Section {
                        LabeledContent("Existing sync sessions", value: selected.sessionCount.formatted())
                        if affectedCount > 0 {
                            LabeledContent("Sessions to update", value: affectedCount.formatted())
                            Text("""
                            Updating sessions recreates their synchronization history. Resolve any pending conflicts first.
                            """)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Existing sessions match this setting.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        if !selected.hasKnownAgent {
                            Text("Connect to this workspace to change its synchronization setting.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if enabled {
                    Section {
                        Label {
                            Text("""
                            Use Git on one machine at a time. Concurrent changes to Git metadata can cause conflicts, \
                            and synced hooks may execute code.
                            """)
                                .font(.callout)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .padding(.horizontal)
            .disabled(applying)

            Divider()
            HStack {
                Spacer()
                if applying { ProgressView().controlSize(.small) }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(applying)
                Button("Apply") {
                    guard let id = selectedID else { return }
                    Task { await apply(id: id) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(applying || selected?.hasKnownAgent != true
                    || (selected?.enabled == enabled && affectedCount == 0))
            }
            .padding(20)
        }
        .onAppear {
            selectedID = workspaces.first?.id
            enabled = workspaces.first?.enabled ?? false
        }
        .onChange(of: selectedID) { _, _ in enabled = selected?.enabled ?? false }
        .alert("Could not update workspace sync", isPresented: Binding(
            get: { error != nil },
            set: { if !$0 { error = nil } }
        )) {} message: {
            Text(error ?? "An unknown error occurred.")
        }
    }

    private func apply(id: UUID) async {
        applying = true
        defer { applying = false }
        do {
            try await onApply(id, enabled)
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }
}
