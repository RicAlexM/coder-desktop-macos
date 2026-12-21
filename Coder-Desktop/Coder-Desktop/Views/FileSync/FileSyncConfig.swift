import SwiftUI
import VPNLib

struct FileSyncConfig<VPN: VPNService, FS: FileSyncDaemon>: View {
    @EnvironmentObject var vpn: VPN
    @EnvironmentObject var fileSync: FS
    @EnvironmentObject private var appState: AppState

    @State private var selection: FileSyncSession.ID?
    @State private var addingNewSession: Bool = false
    @State private var editingSession: FileSyncSession?
    @State private var showingExclusionSettings = false
    @State private var reclaimingSession: FileSyncSession?

    @State private var loading: Bool = false
    @State private var actionError: DaemonError?
    @State private var isVisible: Bool = false
    @State private var dontRetry: Bool = false

    var body: some View {
        Table(fileSync.sessionState, selection: $selection) {
            TableColumn("Local Path") {
                Text($0.alphaPath).help($0.alphaPath)
            }.width(min: 200, ideal: 240)
            TableColumn("Workspace", value: \.agentHost)
                .width(min: 100, ideal: 120)
            TableColumn("Remote Path") { Text($0.betaPath).help($0.betaPath) }
                .width(min: 100, ideal: 120)
            TableColumn("Git metadata") { Text($0.syncsVCSMetadata ? "Included" : "Ignored") }
                .width(min: 90, ideal: 100)
            TableColumn("Status") { $0.status.column.help($0.statusAndErrors) }
                .width(min: 80, ideal: 100)
            TableColumn("Synced Size") { Text($0.localSize.humanSizeBytes).help($0.sizeDescription) }
                .width(min: 60, ideal: 80)
        }
        .contextMenu(forSelectionType: FileSyncSession.ID.self, menu: { selections in
            // TODO: We only support single selections for now
            if let selected = selections.first,
               let session = fileSync.sessionState.first(where: { $0.id == selected })
            {
                Button("Edit") { editingSession = session }
                Button("Reclaim Local Space…") { reclaimingSession = session }
                    .disabled(session.exclusionPatterns.isEmpty)
                Button(session.status.isResumable ? "Resume" : "Pause")
                    { Task { await pauseResume(session: session) } }
                Button("Reset") { Task { await reset(session: session) } }
                Button("Terminate") { Task { await delete(session: session) } }
            }
        },
        primaryAction: { selectedSessions in
            if let session = selectedSessions.first {
                editingSession = fileSync.sessionState.first(where: { $0.id == session })
            }
        })
        .frame(minWidth: 400, minHeight: 200)
        .disabled(fileSync.state.isFailed)
        .padding(.bottom, Theme.Size.tableFooterIconSize)
        .overlay(alignment: .bottom) {
            tableFooter
        }
        .sheet(isPresented: $addingNewSession) {
            FileSyncSessionModal<VPN, FS>()
                .frame(width: 700)
        }.sheet(isPresented: $showingExclusionSettings) {
            ExclusionSettingsView<VPN>()
        }.sheet(item: $reclaimingSession) { session in
            let workspaceID = vpn.menuState.agents.values.first {
                $0.hosts.contains { $0.caseInsensitiveCompare(session.agentHost) == .orderedSame }
            }?.wsID
            let folder = ExclusionFolderKey(local: session.alphaPath, host: session.agentHost, remote: session.betaPath)
            LocalReclaimView<FS>(
                session: session,
                workspacePolicy: appState.exclusionPreferences.reclaimPolicy(workspaceID: workspaceID, folder: folder)
            )
        }.sheet(item: $editingSession) { session in
            FileSyncSessionModal<VPN, FS>(existingSession: session)
                .frame(width: 700)
        }.alert("Error", isPresented: Binding(
            get: { actionError != nil },
            set: { isPresented in
                if !isPresented {
                    actionError = nil
                }
            }
        )) {} message: {
            Text(actionError?.description ?? "An unknown error occurred.")
        }.alert("Error", isPresented: Binding(
            // We only show the alert if the file config window is open
            // Users will see the alert symbol on the menu bar to prompt them to
            // open it. The requirement on `!loading` prevents the alert from
            // re-opening immediately.
            get: { !loading && isVisible && fileSync.state.isFailed },
            set: { isPresented in
                if !isPresented {
                    if dontRetry {
                        dontRetry = false
                        return
                    }
                    loading = true
                    Task {
                        await fileSync.tryStart()
                        loading = false
                    }
                }
            }
        )) {
            Button("Retry") {}
            // This gives the user an out if the daemon is crashing on launch,
            // they can cancel the alert, and it will reappear if they re-open the
            // file sync window.
            Button("Cancel", role: .cancel) {
                dontRetry = true
            }
        } message: {
            Text("""
            \(fileSync.state.description)\n\nDaemon log: \(fileSync.logFile.path)
            """).onAppear {
                // Opens the log file in Console
                if FileManager.default.fileExists(atPath: fileSync.logFile.path) {
                    NSWorkspace.shared.open(fileSync.logFile)
                }
            }
        }.onAppear {
            isVisible = true
        }.onDisappear {
            isVisible = false
            // If the failure alert is dismissed without restarting the daemon,
            // (by clicking cancel) this makes it clear that the daemon
            // is still in a failed state.
        }.onChange(of: appState.sessionToken) { clearSelection() }
        .onChange(of: appState.baseAccessURL) { clearSelection() }
        .navigationTitle("Coder File Sync \(fileSync.state.isFailed ? "- Failed" : "")")
        .disabled(loading || vpn.state != .connected)
    }

    private func clearSelection() {
        selection = nil
        addingNewSession = false
        editingSession = nil
        reclaimingSession = nil
    }

    var tableFooter: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button {
                        addingNewSession = true
                    } label: {
                        FooterIcon(systemName: "plus")
                            .help("Create")
                    }.disabled(vpn.menuState.agents.isEmpty)
                    sessionControls
                }.disabled(fileSync.state.isFailed)
                Spacer()
                Button {
                    reclaimingSession = fileSync.sessionState.first { $0.id == selection }
                } label: {
                    Label("Reclaim Local Space", systemImage: "externaldrive.badge.minus")
                        .padding(.horizontal, 10)
                        .frame(height: Theme.Size.tableFooterIconSize)
                }
                .disabled(fileSync.sessionState.first { $0.id == selection }?.exclusionPatterns.isEmpty != false)
                Button {
                    showingExclusionSettings = true
                } label: {
                    Label("Exclusion Settings", systemImage: "gearshape")
                        .padding(.horizontal, 10)
                        .frame(height: Theme.Size.tableFooterIconSize)
                }
            }
            .buttonStyle(.borderless)
        }
        .background(.primary.opacity(0.04))
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    var sessionControls: some View {
        if let selection {
            if let selectedSession = fileSync.sessionState.first(where: { $0.id == selection }) {
                Divider()
                Button { Task { await delete(session: selectedSession) } }
                    label: {
                        FooterIcon(systemName: "minus")
                            .help("Terminate")
                    }
                Divider()
                Button { Task { await pauseResume(session: selectedSession) } }
                    label: {
                        if selectedSession.status.isResumable {
                            FooterIcon(systemName: "play")
                                .help("Resume")
                        } else {
                            FooterIcon(systemName: "pause")
                                .help("Pause")
                        }
                    }
                Divider()
                Button { Task { await reset(session: selectedSession) } }
                    label: {
                        FooterIcon(systemName: "arrow.clockwise")
                            .help("Reset")
                    }
            }
        }
    }

    // TODO: Support selecting & deleting multiple sessions at once
    func delete(session: FileSyncSession) async {
        loading = true
        defer { loading = false }
        do throws(DaemonError) {
            try await fileSync.deleteSessions(ids: [session.id])
        } catch {
            actionError = error
        }
        selection = nil
    }

    // TODO: Support pausing & resuming multiple sessions at once
    func pauseResume(session: FileSyncSession) async {
        loading = true
        defer { loading = false }
        do throws(DaemonError) {
            if session.status.isResumable {
                try await fileSync.resumeSessions(ids: [session.id])
            } else {
                try await fileSync.pauseSessions(ids: [session.id])
            }
        } catch {
            actionError = error
        }
    }

    // TODO: Support restarting multiple sessions at once
    func reset(session: FileSyncSession) async {
        loading = true
        defer { loading = false }
        do throws(DaemonError) {
            try await fileSync.resetSessions(ids: [session.id])
        } catch {
            actionError = error
        }
    }
}

struct FooterIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .frame(
                width: Theme.Size.tableFooterIconSize,
                height: Theme.Size.tableFooterIconSize
            )
    }
}

#if DEBUG
    #Preview {
        FileSyncConfig<PreviewVPN, PreviewFileSync>()
            .environmentObject(AppState(persistent: false))
            .environmentObject(PreviewVPN())
            .environmentObject(PreviewFileSync())
    }
#endif
