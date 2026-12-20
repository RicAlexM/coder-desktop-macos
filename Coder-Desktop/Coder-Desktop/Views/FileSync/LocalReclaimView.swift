import SwiftUI
import VPNLib

struct LocalReclaimView<FS: FileSyncDaemon>: View {
    @EnvironmentObject private var fileSync: FS
    @Environment(\.dismiss) private var dismiss
    let session: FileSyncSession

    @State private var preview: LocalReclaimPreview?
    @State private var selected = Set<String>()
    @State private var receipt: LocalReclaimReceipt?
    @State private var busy = false
    @State private var completed = false
    @State private var error: String?
    @State private var confirmMove = false
    @State private var confirmDelete = false
    @State private var otherSyncsConfirmed = false

    private var eligible: [LocalReclaimPreview.Item] { preview?.items.filter(\.eligible) ?? [] }
    private var selectedBytes: UInt64 {
        eligible.filter { selected.contains($0.id) }.reduce(0) { $0 + $1.allocatedBytes }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Reclaim Local Space · " + session.agentHost).font(.headline)
            Text(session.alphaPath).font(.caption).foregroundStyle(.secondary)
            if let receipt {
                trashReview(receipt)
            } else if let preview {
                previewReview(preview)
            } else {
                Text("Check local files excluded by this folder’s active rules against the workspace copy.")
                    .foregroundStyle(.secondary)
            }
            if let message = error ?? preview?.blocker {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Verifying files and sync sessions…").foregroundStyle(.secondary)
                }
            }
            Divider()
            footer
        }
        .padding(20)
        .frame(width: 720)
        .interactiveDismissDisabled(busy)
        .task { await scan() }
        .confirmationDialog("Move selected files to Trash?", isPresented: $confirmMove, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { Task { await move() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Move \(selected.count) selected local paths (\(formatted(selectedBytes))) to the Mac’s Trash. " +
                "Matching workspace copies will be verified again before moving.")
        }
        .confirmationDialog("Permanently remove these files?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Permanently Remove", role: .destructive) { Task { await purge() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The selected copies in Trash will be permanently removed after checking the workspace again. " +
                "This cannot be undone.")
        }
    }

    private func previewReview(_ preview: LocalReclaimPreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Only files with a verified workspace copy can be selected. " +
                "Move them to Trash before permanently removing them.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("\(eligible.count) verified paths · \(formatted(selectedBytes)) selected").fontWeight(.medium)
                Spacer()
                Button(selected.count == eligible.count ? "Deselect all" : "Select all verified") {
                    selected = selected.count == eligible.count ? [] : Set(eligible.map(\.id))
                }
                .disabled(eligible.isEmpty || busy)
            }
            if preview.items.isEmpty {
                ContentUnavailableView("No excluded local files", systemImage: "externaldrive")
                    .frame(height: 140)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(preview.items) { item in
                            previewRow(item)
                        }
                        ForEach(preview.warnings, id: \.self) { warning in
                            Text(warning).font(.caption).foregroundStyle(.secondary)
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
                VStack(alignment: .leading) {
                    Text(item.path).font(.system(.body, design: .monospaced))
                    if let issue = item.issue {
                        Text(issue).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!item.eligible || busy)
            Spacer()
            Text(formatted(item.allocatedBytes)).foregroundStyle(.secondary)
        }
    }

    private func trashReview(_ receipt: LocalReclaimReceipt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if completed {
                Label("Selected local copies permanently removed.", systemImage: "checkmark.circle")
                    .foregroundStyle(.green)
            } else {
                Text("Moved to Trash · " + formatted(receipt.items.reduce(0) { $0 + $1.allocatedBytes }))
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

    private var footer: some View {
        HStack {
            Button(receipt == nil ? "Cancel" : "Close") { dismiss() }.disabled(busy)
            Spacer()
            if let receipt {
                if !completed {
                    Button("Permanently Remove…") { confirmDelete = true }
                        .disabled(busy || receipt.issue != nil || receipt.items.isEmpty)
                }
            } else {
                Button("Refresh Preview") { Task { await scan() } }.disabled(busy)
                Button("Move to Trash…") { confirmMove = true }
                    .disabled(busy || selected.isEmpty || !otherSyncsConfirmed || preview?.blocker != nil)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func scan() async {
        busy = true
        defer { busy = false }
        preview = nil
        selected = []
        otherSyncsConfirmed = false
        error = nil
        do {
            preview = try await fileSync.previewLocalReclaim(id: session.id)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func move() async {
        guard let preview else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            let result = try await fileSync.moveExcludedToTrash(preview: preview, paths: selected)
            receipt = result
            error = result.issue
        } catch { self.error = error.localizedDescription }
    }

    private func purge() async {
        guard let receipt else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            let result = try await fileSync.permanentlyRemoveExcluded(receipt: receipt)
            self.receipt = result
            error = result.issue
            completed = result.items.isEmpty && result.issue == nil
        } catch { self.error = error.localizedDescription }
    }

    private func formatted(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}
