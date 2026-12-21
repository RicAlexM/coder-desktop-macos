import SwiftUI
import VPNLib

struct LocalReclaimView<FS: FileSyncDaemon>: View {
    @EnvironmentObject private var fileSync: FS
    @Environment(\.dismiss) private var dismiss
    let session: FileSyncSession
    let workspacePolicy: WorkspaceReclaimPolicy

    @State private var preview: LocalReclaimPreview?
    @State private var selected = Set<String>()
    @State private var receipt: LocalReclaimReceipt?
    @State private var busy = false
    @State private var completed = false
    @State private var error: String?
    @State private var confirmMove = false
    @State private var confirmDelete = false
    @State private var otherSyncsConfirmed = false
    @State private var preferWorkspace = false
    @State private var progress: LocalReclaimProgress?
    @State private var operationID: UUID?
    @State private var previewTask: Task<Void, Never>?
    @State private var purgeAttempted = false

    private var canPreferWorkspace: Bool {
        !workspacePolicy.isEmpty && session.exclusionPatterns.contains { $0.hasPrefix("/") }
    }

    private var workspaceCategoryNames: String {
        let groups = (try? ExclusionCatalogue.load())?.groups ?? []
        let selected = groups.filter { workspacePolicy.groupIDs.contains($0.id) }
        let allHome = groups.filter { $0.scope == .home && $0.policy != .manual }
        if !allHome.isEmpty, selected.count == allHome.count { return "All home presets" }
        return selected.map(\.title).joined(separator: ", ")
    }

    private var eligible: [LocalReclaimPreview.Item] { preview?.items.filter(\.eligible) ?? [] }
    private var selectedBytes: UInt64 {
        eligible.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.allocatedBytes }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Reclaim Local Space · " + session.agentHost).font(.headline)
            Text(session.alphaPath).font(.caption).foregroundStyle(.secondary)
            if canPreferWorkspace, receipt == nil {
                Toggle("Allow removal of differing local copies", isOn: $preferWorkspace)
                    .onChange(of: preferWorkspace) { _, _ in startScan() }
                    .disabled(busy && previewTask == nil)
                Text("For the categories below, local files can be removed even if they differ from the workspace. " +
                    "A workspace copy must exist. " +
                    "Git and /.mutagen remain protected.")
                    .font(.caption).foregroundStyle(.secondary)
                Text(workspaceCategoryNames).font(.caption).foregroundStyle(.secondary)
            }
            if let receipt {
                trashReview(receipt)
            } else if preview != nil {
                previewReview
            } else {
                Text("Check local files excluded by this folder’s active rules against the workspace copy.")
                    .foregroundStyle(.secondary)
            }
            if let message = error ?? preview?.blocker {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if busy { progressView }
            Divider()
            footer
        }
        .padding(20)
        .frame(width: 720)
        .interactiveDismissDisabled(busy && previewTask == nil)
        .onAppear { startScan() }
        .onDisappear { previewTask?.cancel() }
        .confirmationDialog("Move selected files to Trash?", isPresented: $confirmMove, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { Task { await move() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Move \(selected.count) selected local paths (\(formatted(selectedBytes))) to the Mac’s Trash. " +
                (preferWorkspace
                    ? "In your configured categories, workspace versions will be kept even when local copies differ."
                    : "Matching workspace copies will be verified again before moving."))
        }
        .confirmationDialog("Permanently remove these files?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Permanently Remove", role: .destructive) { Task { await purge() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The selected copies in Trash will be permanently removed after checking the workspace again. " +
                (preferWorkspace ? "Workspace versions may differ from the local copies. " : "") +
                "This cannot be undone.")
        }
    }

    private var previewReview: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Only files with a verified workspace copy can be selected. " +
                "Move them to Trash before permanently removing them.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let preview {
                let verifiedBytes = eligible.reduce(UInt64(0)) { $0 + $1.allocatedBytes }
                Text("\(formatted(preview.excludedBytes)) excluded locally · " +
                    "\(formatted(verifiedBytes)) verified for reclaim")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(eligible.count) verified paths · \(formatted(selectedBytes)) selected").fontWeight(.medium)
                Spacer()
                Button(selected.count == eligible.count ? "Deselect all" : "Select all verified") {
                    selected = selected.count == eligible.count ? [] : Set(eligible.map(\.id))
                }
                .disabled(eligible.isEmpty || busy)
            }
            if eligible.isEmpty {
                ContentUnavailableView("No verified local files to reclaim", systemImage: "externaldrive")
                    .frame(height: 140)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(eligible) { item in
                            previewRow(item)
                        }
                    }.padding(8)
                }.frame(height: 250)
            }
            Toggle("I have checked that no other sync or backup tool will propagate these removals.",
                   isOn: $otherSyncsConfirmed).disabled(busy)
            Text("Estimated disk space is based on allocated blocks. Actual savings may vary.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func previewRow(_ item: LocalReclaimPreview.Item) -> some View {
        HStack(alignment: .top) {
            Toggle(isOn: Binding(
                get: { selected.contains(item.id) },
                set: {
                    if $0 {
                        selected.insert(item.id)
                    } else {
                        selected.remove(item.id)
                    }
                }
            )) {
                Text(item.path).font(.system(.body, design: .monospaced))
            }
            .toggleStyle(.checkbox)
            .disabled(busy)
            Spacer()
            if preview?.usesWorkspaceCopy(for: item.path) == true {
                Text("Workspace version kept").font(.caption).foregroundStyle(.secondary)
            }
            Text(formatted(item.allocatedBytes)).foregroundStyle(.secondary)
        }
    }

    private func trashReview(_ receipt: LocalReclaimReceipt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if completed {
                Label("Selected local copies permanently removed.", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            } else {
                let movedBytes = receipt.items.reduce(UInt64(0)) { $0 + $1.allocatedBytes }
                let title = purgeAttempted ? "Remaining in Trash" : "Moved to Trash"
                let remaining = !purgeAttempted && movedBytes != selectedBytes
                    ? " of " + formatted(selectedBytes) + " selected" : ""
                Text(title + " · " + formatted(movedBytes) + remaining)
                    .fontWeight(.medium)
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(receipt.items) { item in
                            Text(item.path).font(.system(.body, design: .monospaced))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 200)
                Text("You can recover these files from Finder’s Trash. Space is released after permanent removal.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var closeLabel: String {
        guard let receipt else { return "Cancel" }
        return receipt.items.isEmpty ? "Close" : "Keep in Trash"
    }

    private var footer: some View {
        HStack {
            Button(closeLabel) {
                previewTask?.cancel()
                dismiss()
            }.disabled(busy && previewTask == nil)
            Spacer()
            if let receipt {
                if !completed {
                    Button("Permanently Remove…") { confirmDelete = true }
                        .disabled(busy || receipt.issue != nil || receipt.items.isEmpty)
                }
            } else {
                Button("Refresh Preview") { startScan() }.disabled(busy)
                Button("Move to Trash…") { confirmMove = true }
                    .disabled(busy || selected.isEmpty || !otherSyncsConfirmed || preview?.blocker != nil)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

extension LocalReclaimView {
    private var progressView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(progress?.title ?? "Preparing verification…").font(.callout)
            if let fraction = progress?.fraction {
                ProgressView(value: fraction).progressViewStyle(.linear)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            HStack {
                if let total = progress?.total {
                    Text("\(progress?.completed ?? 0) of \(total) paths")
                } else if let completed = progress?.completed, completed > 0 {
                    Text("\(completed) entries scanned")
                }
                Spacer()
                if let fraction = progress?.fraction { Text("\(Int(fraction * 100))%") }
                if let seconds = progress?.remainingSeconds {
                    Text("About " + remainingTime(seconds) + " remaining")
                }
            }.font(.caption).foregroundStyle(.secondary)
            if let path = progress?.currentPath {
                Text(path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private func startScan() {
        previewTask?.cancel()
        let id = UUID()
        operationID = id
        busy = true
        progress = nil
        preview = nil
        selected = []
        otherSyncsConfirmed = false
        error = nil
        let mode = preferWorkspace
        previewTask = Task { await scan(id: id, preferWorkspace: mode) }
    }

    private func withProgress<T>(
        id: UUID, operation: (@escaping LocalReclaimProgressHandler) async throws -> T
    ) async throws -> T {
        let (stream, continuation) = AsyncStream<LocalReclaimProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = Task { @MainActor in
            for await update in stream where operationID == id {
                progress = update
            }
        }
        defer {
            continuation.finish()
            observation.cancel()
        }
        return try await operation { continuation.yield($0) }
    }

    private func scan(id: UUID, preferWorkspace: Bool) async {
        defer {
            if operationID == id {
                busy = false
                progress = nil
                previewTask = nil
            }
        }
        do {
            let result = try await withProgress(id: id) { handler in
                try await fileSync.previewLocalReclaim(
                    id: session.id, workspaceAuthority: preferWorkspace ? workspacePolicy : .empty, progress: handler
                )
            }
            if operationID == id, !Task.isCancelled { preview = result }
        } catch is CancellationError {} catch {
            if operationID == id { self.error = error.localizedDescription }
        }
    }

    private func move() async {
        guard let preview else { return }
        let id = UUID()
        operationID = id
        busy = true
        defer { busy = false; progress = nil }
        error = nil
        do {
            let result = try await withProgress(id: id) { handler in
                try await fileSync.moveExcludedToTrash(preview: preview, paths: selected, progress: handler)
            }
            receipt = result
            error = result.issue
        } catch { self.error = error.localizedDescription }
    }

    private func purge() async {
        guard let receipt else { return }
        let id = UUID()
        operationID = id
        busy = true
        purgeAttempted = true
        defer { busy = false; progress = nil }
        error = nil
        do {
            let result = try await withProgress(id: id) { handler in
                try await fileSync.permanentlyRemoveExcluded(receipt: receipt, progress: handler)
            }
            self.receipt = result
            error = result.issue
            completed = result.items.isEmpty && result.issue == nil
        } catch { self.error = error.localizedDescription }
    }

    private func remainingTime(_ seconds: Double) -> String {
        let rounded = Int(max(1, min(seconds.rounded(.up), Double(Int32.max))))
        return rounded < 60 ? "\(rounded)s" : "\(rounded / 60 + 1)m"
    }

    private func formatted(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}
