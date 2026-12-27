import SwiftUI
import VPNLib

// swiftlint:disable:next type_body_length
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
    @State private var metadataReview: GitMetadataPreflight?
    @State private var metadataCheckError: String?
    @State private var reviewedExclusions: [String]?
    @State private var reviewedExclusionPolicy: ExclusionPolicy?
    @State private var reviewedHomeConfirmed: Bool?
    @State private var reviewingExclusions = false
    @State private var exclusionSuggestion: ExclusionPresetSuggestion?
    @State private var suggestedExclusionPolicy: ExclusionPolicy?
    @State private var migrationConfirmation = false
    @State private var migrationApproved = false
    @State private var migrationHasUnlistedProblems = false

    private var selectedAgent: Agent? {
        vpn.menuState.agents.values.first { $0.primaryHost == remoteHostname }
    }

    private var exclusionPolicy: ExclusionPolicy {
        let policy = appState.exclusionPreferences.policy(workspaceID: selectedAgent?.wsID)
        guard let agent = selectedAgent else { return policy }
        return policy.withWorkspaceReclaim(appState.exclusionPreferences.reclaimPolicy(
            workspaceID: agent.wsID, folder: folderKey(for: agent)
        ))
    }

    private func folderKey(for agent: Agent) -> ExclusionFolderKey {
        let existingHost = existingSession?.agentHost ?? agent.primaryHost
        let host = endpointsAreUnchanged(for: agent) ? existingHost : agent.primaryHost
        return ExclusionFolderKey(local: localPath, host: host, remote: remotePath)
    }

    private var currentExclusions: [String] { existingSession?.exclusionPatterns ?? [] }
    private var selectedExclusions: [String] { reviewedExclusions ?? currentExclusions }
    private var needsExclusionReview: Bool {
        existingSession == nil && reviewedExclusions == nil && !exclusionPolicy.effectiveRules.isEmpty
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
                    LabeledContent("Exclusions") {
                        HStack {
                            Text(needsExclusionReview ? "Review defaults" : "\(selectedExclusions.count) rules")
                                .foregroundStyle(.secondary)
                            Button("Review…") { reviewingExclusions = true }
                                .disabled(localPath.isEmpty || remotePath.isEmpty || selectedAgent == nil)
                        }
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
            .frame(height: 304)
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
        .onChange(of: localPath) { _, _ in resetExclusionReview() }
        .onChange(of: remotePath) { _, _ in resetExclusionReview() }
        .onChange(of: remoteHostname) { _, _ in resetExclusionReview() }
        .disabled(loading || vpn.state != .connected)
        .alert("Apply exclusion rules?", isPresented: $migrationConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Apply & Resume") { migrationApproved = true; Task { await submit() } }
        } message: {
            Text("Sync will briefly pause while the reviewed rules are applied, then resume automatically. " +
                "Existing excluded files stay on both sides. The new sync can transfer files that are not excluded." +
                (migrationHasUnlistedProblems
                    ? "\n\nMutagen reports additional problems without file paths. Problems outside your new " +
                    "exclusions may still appear after the sync resumes."
                    : ""))
        }
        .alert(exclusionSuggestion == nil ? "Error" : "Suggested exclusions", isPresented: Binding(
            get: { createError != nil },
            set: { if !$0 { createError = nil } }
        )) {
            if let suggestion = exclusionSuggestion {
                Button("Review suggested presets") {
                    suggestedExclusionPolicy = suggestion.policy
                    reviewingExclusions = true
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(submitErrorMessage)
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
        .sheet(isPresented: $reviewingExclusions, onDismiss: { suggestedExclusionPolicy = nil }, content: {
            ExclusionPolicyEditor(
                policy: suggestedExclusionPolicy ?? reviewedExclusionPolicy ?? exclusionPolicy,
                destination: .folder(.init(
                    localPath: localPath, remotePath: remotePath,
                    workspaceName: selectedAgent?.wsName ?? "Workspace",
                    currentPatterns: currentExclusions, otherPatterns: existingSession?.otherExclusionPatterns ?? [],
                    homeConfirmed: reviewedHomeConfirmed ?? hasPreviouslyConfirmedHome,
                    accept: { policy, homeConfirmed, rules in
                        reviewedExclusionPolicy = policy
                        reviewedHomeConfirmed = homeConfirmed
                        reviewedExclusions = rules
                        migrationApproved = false
                    }
                ))
            )
        })
        .sheet(isPresented: $pickingRemote) {
            FilePicker(host: remoteHostname!, outputAbsPath: $remotePath,
                       useAccountConnection: true)
                .frame(width: 300, height: 400)
        }
    }

    private var submitErrorMessage: String {
        let errorMessage = createError?.description ?? "An unknown error occurred."
        guard let suggestion = exclusionSuggestion,
              case let .uncoveredExclusionProblems(paths) = createError
        else { return errorMessage }
        let titles = suggestion.presetTitles.joined(separator: ", ")
        return "Review \(titles) to exclude \(suggestion.coveredPaths.count) of \(paths.count) affected paths. " +
            "Existing files are retained.\n\n" + errorMessage
    }

    private func suggestExclusions(for error: DaemonError) {
        guard case let .uncoveredExclusionProblems(paths) = error,
              let catalogue = try? ExclusionCatalogue.load()
        else { return }
        exclusionSuggestion = (reviewedExclusionPolicy ?? exclusionPolicy).suggestPresets(
            for: paths, catalogue: catalogue, homeRootConfirmed: reviewedHomeConfirmed ?? hasPreviouslyConfirmedHome
        )
    }

    private var hasPreviouslyConfirmedHome: Bool {
        guard let agent = selectedAgent, endpointsAreUnchanged(for: agent) else { return false }
        return currentExclusions.contains("/.*") && currentExclusions.contains("!/.git")
    }

    private func resetExclusionReview() {
        reviewedExclusionPolicy = nil
        reviewedHomeConfirmed = nil
        reviewedExclusions = nil
        migrationApproved = false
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
        } catch let failure as WorkspaceSSHFailure {
            createError = .sessionUpdateFailure(failure.localizedDescription)
            return false
        } catch {
            metadataCheckError = error.localizedDescription
            return false
        }
    }

    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func submit(skipMetadataCheck: Bool = false) async {
        createError = nil
        exclusionSuggestion = nil
        guard vpn.state == .connected, let remoteHostname, let agent = selectedAgent else { return }
        if needsExclusionReview {
            reviewingExclusions = true
            return
        }
        let rulesChanged = selectedExclusions != currentExclusions
        if let existingSession, !endpointsAreUnchanged(for: agent),
           rulesChanged || !currentExclusions.isEmpty || !existingSession.otherExclusionPatterns.isEmpty
        {
            createError = .sessionUpdateFailure(
                "Keep the endpoints unchanged when editing exclusions. Create another sync for different endpoints."
            )
            return
        }
        if rulesChanged, let existingSession, endpointsAreUnchanged(for: agent) {
            guard existingSession.syncsVCSMetadata == syncsVCSMetadata else {
                createError = .sessionUpdateFailure("Save Git metadata and exclusion changes separately.")
                return
            }
            guard existingSession.supportsExclusionMigration else {
                createError = .sessionUpdateFailure(ExclusionError.unsupportedSession.localizedDescription)
                return
            }
            if !migrationApproved {
                await fileSync.refreshSessions()
                migrationHasUnlistedProblems = fileSync.sessionState.first { $0.id == existingSession.id }?
                    .errors.contains { error in
                        if case .excludedProblems = error { return true }
                        return false
                    } ?? false
                migrationConfirmation = true
                return
            }
        }
        loading = true
        defer {
            loading = false
            lastPromptMessage = nil
        }

        if !skipMetadataCheck, await !checkMetadataIfNeeded(for: agent, host: remoteHostname) { return }
        do throws(DaemonError) {
            if let existingSession, endpointsAreUnchanged(for: agent), rulesChanged {
                try await fileSync.stageExclusionMigration(
                    id: existingSession.id, expectedPatterns: currentExclusions, patterns: selectedExclusions,
                    syncsVCSMetadata: syncsVCSMetadata, allowUnlistedProblems: migrationHasUnlistedProblems,
                    promptCallback: { lastPromptMessage = $0 }
                )
            } else if let existingSession, endpointsAreUnchanged(for: agent) {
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
                        syncsVCSMetadata: syncsVCSMetadata,
                        exclusionPatterns: selectedExclusions
                    ),
                    promptCallback: { lastPromptMessage = $0 }
                )
            }
        } catch {
            migrationApproved = false
            suggestExclusions(for: error)
            createError = error
            return
        }
        if let reviewedExclusionPolicy, reviewedExclusionPolicy.workspaceReclaim != exclusionPolicy.workspaceReclaim {
            appState.exclusionPreferences.setReclaimPolicy(
                reviewedExclusionPolicy.workspaceReclaim, folder: folderKey(for: agent)
            )
        }
        dismiss()
    }
}
