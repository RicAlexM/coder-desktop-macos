import SwiftUI
import VPNLib

struct FileSyncSessionModal<VPN: VPNService, FS: FileSyncDaemon>: View {
    var existingSession: FileSyncSession?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var vpn: VPN
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var fileSync: FS

    @State private var localPath: String = ""
    @State private var remoteHostname: String?
    @State private var remotePath: String = ""
    @State private var syncsVCSMetadata = false

    @State private var loading: Bool = false
    @State private var createError: DaemonError?
    @State private var pickingRemote: Bool = false

    @State private var lastPromptMessage: String?

    private var selectedAgent: Agent? {
        vpn.menuState.agents.values.first { $0.primaryHost == remoteHostname }
    }

    var body: some View {
        let agents = vpn.menuState.onlineAgents
        VStack(spacing: 0) {
            Form {
                Section {
                    HStack(spacing: 5) {
                        TextField("Local Path", text: $localPath)
                        Spacer()
                        Button {
                            let panel = NSOpenPanel()
                            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
                            panel.canCreateDirectories = true
                            panel.allowsMultipleSelection = false
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK {
                                localPath = panel.url?.path(percentEncoded: false) ?? "<none>"
                            }
                        } label: {
                            Image(systemName: "folder")
                        }
                    }
                }
                Section {
                    Picker("Workspace", selection: $remoteHostname) {
                        ForEach(agents, id: \.id) { agent in
                            Text(agent.primaryHost).tag(agent.primaryHost)
                        }
                        // HACK: Silence error logs for no-selection.
                        Divider().tag(nil as String?)
                    }
                }
                Section {
                    HStack(spacing: 5) {
                        TextField("Remote Path", text: $remotePath)
                        Spacer()
                        Button {
                            pickingRemote = true
                        } label: {
                            Image(systemName: "folder")
                        }.disabled(remoteHostname == nil)
                            .help(remoteHostname == nil ? "Select a workspace first" : "Open File Picker")
                    }
                }
                Section {
                    Toggle("Sync Git metadata", isOn: $syncsVCSMetadata)
                        .toggleStyle(.switch)
                        .disabled(selectedAgent == nil)
                } footer: {
                    Text("""
                    When enabled, Git metadata sync applies to all synced folders in this workspace, \
                    including future repositories.
                    """)
                    Text("While enabled, concurrent Git operations can conflict and synced hooks may execute code.")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .scrollIndicators(.hidden)
            .frame(height: 256)
            .padding(.horizontal)
            Divider()
            HStack {
                Spacer()
                if let msg = lastPromptMessage {
                    Text(msg).foregroundStyle(.secondary)
                }
                if loading {
                    CircularProgressView(value: nil, strokeWidth: 3, diameter: 15)
                }
                Button("Cancel", action: { dismiss() }).keyboardShortcut(.cancelAction)
                Button(existingSession == nil ? "Add" : "Save") { Task { await submit() }}
                    .keyboardShortcut(.defaultAction)
                    .disabled(localPath.isEmpty || remotePath.isEmpty || remoteHostname == nil)
            }.padding(20)
        }.onAppear {
            if let existingSession {
                localPath = existingSession.alphaPath
                remoteHostname = agents.first { agent in
                    agent.hosts.contains { $0.caseInsensitiveCompare(existingSession.agentHost) == .orderedSame }
                }?.primaryHost
                remotePath = existingSession.betaPath
            } else {
                // Set the picker to the first agent by default
                remoteHostname = agents.first?.primaryHost
            }
            loadWorkspaceMetadataPreference()
        }
        .onChange(of: selectedAgent?.wsID) { _, _ in loadWorkspaceMetadataPreference() }
        .disabled(loading)
        .alert("Error", isPresented: Binding(
            get: { createError != nil },
            set: { if !$0 { createError = nil } }
        )) {} message: {
            Text(createError?.description ?? "An unknown error occurred.")
        }.sheet(isPresented: $pickingRemote) {
            FilePicker(host: remoteHostname!, outputAbsPath: $remotePath)
                .frame(width: 300, height: 400)
        }
    }

    private func loadWorkspaceMetadataPreference() {
        syncsVCSMetadata = selectedAgent.map { appState.gitMetadataWorkspaceIDs.contains($0.wsID) } ?? false
    }

    private func sessionsForWorkspace(_ workspaceID: UUID) -> [FileSyncSession] {
        let hosts = Set(vpn.menuState.agents.values.filter { $0.wsID == workspaceID }
            .flatMap(\.hosts).map { $0.lowercased() })
        let sessions = fileSync.sessionState.filter { session in
            if let id = session.workspaceID { return id == workspaceID }
            return hosts.contains(session.agentHost.lowercased())
        }
        let ids = Set(sessions.map(\.id))
        // A replacement whose original still exists is an unfinished migration of that session.
        return sessions.filter { session in
            session.replacesSessionID.map { !ids.contains($0) } ?? true
        }
    }

    private func applyWorkspaceMetadata(workspaceID: UUID, excludingSessionID: String?) async throws(DaemonError) {
        if syncsVCSMetadata {
            appState.gitMetadataWorkspaceIDs.insert(workspaceID)
        } else {
            appState.gitMetadataWorkspaceIDs.remove(workspaceID)
        }
        let sessions = sessionsForWorkspace(workspaceID).filter {
            $0.id != excludingSessionID && $0.syncsVCSMetadata != syncsVCSMetadata
        }
        for session in sessions {
            try await fileSync.updateSessionMetadata(
                id: session.id,
                syncsVCSMetadata: syncsVCSMetadata,
                workspaceID: workspaceID,
                promptCallback: { lastPromptMessage = $0 }
            )
        }
    }

    private func endpointsAreUnchanged(for agent: Agent) -> Bool {
        guard let existingSession else { return false }
        return existingSession.alphaPath == localPath && existingSession.betaPath == remotePath &&
            agent.hosts.contains { $0.caseInsensitiveCompare(existingSession.agentHost) == .orderedSame }
    }

    func submit() async {
        createError = nil
        guard let remoteHostname, let agent = selectedAgent else { return }
        loading = true
        defer {
            loading = false
            lastPromptMessage = nil
        }

        do throws(DaemonError) {
            if endpointsAreUnchanged(for: agent) {
                // Metadata-only changes should preserve the existing endpoints and use session migration.
                try await applyWorkspaceMetadata(workspaceID: agent.wsID, excludingSessionID: nil)
            } else {
                // An edited folder will be recreated with the new settings, so migrate only its other sessions.
                try await applyWorkspaceMetadata(workspaceID: agent.wsID, excludingSessionID: existingSession?.id)
                if let existingSession, fileSync.sessionState.contains(where: { $0.id == existingSession.id }) {
                    try await fileSync.deleteSessions(ids: [existingSession.id])
                }
                try await fileSync.createSession(
                    arg: .init(
                        alpha: .init(path: localPath, protocolKind: .local),
                        beta: .init(path: remotePath, protocolKind: .ssh(host: remoteHostname)),
                        syncsVCSMetadata: syncsVCSMetadata,
                        workspaceID: agent.wsID
                    ),
                    promptCallback: { lastPromptMessage = $0 }
                )
            }
        } catch {
            createError = error
            return
        }
        dismiss()
    }
}
