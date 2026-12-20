import SwiftUI
import VPNLib

struct FileSyncSessionModal<VPN: VPNService, FS: FileSyncDaemon>: View {
    var existingSession: FileSyncSession?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var vpn: VPN
    @EnvironmentObject private var fileSync: FS

    @State private var localPath: String = ""
    @State private var remoteHostname: String?
    @State private var remotePath: String = ""
    @State private var syncsVCSMetadata = false

    @State private var loading: Bool = false
    @State private var createError: DaemonError?
    @State private var pickingRemote: Bool = false

    @State private var lastPromptMessage: String?
    @State private var metadataReview: GitMetadataPreflight?
    @State private var metadataCheckError: String?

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
                    When enabled, Git metadata is synchronized for all repositories within this folder, \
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
                syncsVCSMetadata = existingSession.syncsVCSMetadata
            } else {
                // Set the picker to the first agent by default
                remoteHostname = agents.first?.primaryHost
            }
        }
        .disabled(loading)
        .alert("Error", isPresented: Binding(
            get: { createError != nil },
            set: { if !$0 { createError = nil } }
        )) {} message: {
            Text(createError?.description ?? "An unknown error occurred.")
        }
        .alert("Git metadata check failed", isPresented: Binding(
            get: { metadataCheckError != nil },
            set: { if !$0 { metadataCheckError = nil } }
        )) {
            Button("Cancel", role: .cancel) {}
            Button("Enable without checking") { Task { await submit(skipMetadataCheck: true) } }
        } message: {
            Text(metadataCheckError ?? "The metadata could not be compared.")
        }
        .sheet(item: $metadataReview) { report in
            GitMetadataConflictReview(
                report: report,
                resolve: { resolutions in try await resolveMetadata(report, resolutions: resolutions) },
                enable: { metadataReview = nil; Task { await submit() } },
                enableWithConflicts: { metadataReview = nil; Task { await submit(skipMetadataCheck: true) } }
            )
        }
        .sheet(isPresented: $pickingRemote) {
            FilePicker(host: remoteHostname!, outputAbsPath: $remotePath)
                .frame(width: 300, height: 400)
        }
    }

    private func endpointsAreUnchanged(for agent: Agent) -> Bool {
        guard let existingSession else { return false }
        return existingSession.alphaPath == localPath && existingSession.betaPath == remotePath &&
            agent.hosts.contains { $0.caseInsensitiveCompare(existingSession.agentHost) == .orderedSame }
    }

    private func resolveMetadata(
        _ report: GitMetadataPreflight, resolutions: [String: GitMetadataResolution]
    ) async throws -> [GitMetadataBackup] {
        guard let remoteHostname, let agent = selectedAgent else { throw DaemonError.daemonNotRunning }
        // The original ignored session can stay active: it ignores .git and the backup is outside its root.
        let originalID = endpointsAreUnchanged(for: agent) && existingSession?.syncsVCSMetadata == false
            ? existingSession?.id : nil
        let otherSessions = fileSync.sessionState.filter { $0.id != originalID }
        return try await report.resolve(
            alpha: .init(path: localPath, protocolKind: .local),
            beta: .init(path: remotePath, protocolKind: .ssh(host: remoteHostname)),
            resolutions: resolutions,
            localProtectedPaths: otherSessions.map(\.alphaPath),
            remoteProtectedPaths: otherSessions.filter { session in
                agent.hosts.contains { host in host.caseInsensitiveCompare(session.agentHost) == .orderedSame }
            }.map(\.betaPath)
        )
    }

    private func checkMetadataIfNeeded(for agent: Agent, host: String) async -> Bool {
        guard syncsVCSMetadata, existingSession?.syncsVCSMetadata != true || !endpointsAreUnchanged(for: agent) else {
            return true
        }
        lastPromptMessage = "Checking Git metadata…"
        do {
            let report = try await fileSync.inspectGitMetadata(
                alpha: .init(path: localPath, protocolKind: .local),
                beta: .init(path: remotePath, protocolKind: .ssh(host: host))
            )
            if !report.conflicts.isEmpty {
                metadataReview = report
                return false
            }
            return true
        } catch {
            metadataCheckError = error.localizedDescription
            return false
        }
    }

    func submit(skipMetadataCheck: Bool = false) async {
        createError = nil
        guard let remoteHostname, let agent = selectedAgent else { return }
        loading = true
        defer {
            loading = false
            lastPromptMessage = nil
        }

        if !skipMetadataCheck, await !checkMetadataIfNeeded(for: agent, host: remoteHostname) { return }
        do throws(DaemonError) {
            if let existingSession, endpointsAreUnchanged(for: agent) {
                try await fileSync.updateSessionMetadata(
                    id: existingSession.id,
                    syncsVCSMetadata: syncsVCSMetadata,
                    promptCallback: { lastPromptMessage = $0 }
                )
            } else {
                if let existingSession, fileSync.sessionState.contains(where: { $0.id == existingSession.id }) {
                    try await fileSync.deleteSessions(ids: [existingSession.id])
                }
                try await fileSync.createSession(
                    arg: .init(
                        alpha: .init(path: localPath, protocolKind: .local),
                        beta: .init(path: remotePath, protocolKind: .ssh(host: remoteHostname)),
                        syncsVCSMetadata: syncsVCSMetadata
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
