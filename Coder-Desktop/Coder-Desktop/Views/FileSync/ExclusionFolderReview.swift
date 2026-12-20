import SwiftUI
import VPNLib

struct ExclusionFolderReview: View {
    @Environment(\.dismiss) private var dismiss
    @State var policy: ExclusionPolicy
    let localPath: String
    let remotePath: String
    let currentPatterns: [String]
    let otherPatterns: [String]
    let workspaceName: String
    let saveWorkspacePolicy: (ExclusionPolicy) -> Void
    let accept: ([String]) -> Void
    @State private var homeConfirmed = false
    @State private var preview: ExclusionPreview?
    @State private var loading = false
    @State private var errorMessage: String?
    @State private var editingPolicy = false
    @State private var previewTask: Task<Void, Never>?

    private var rules: [ExclusionRule] { policy.rules(homeRootConfirmed: homeConfirmed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Review exclusions · \(workspaceName)").font(.title2.bold())
            Text(localPath).font(.caption.monospaced()).textSelection(.enabled)
            Text(remotePath).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Toggle("This remote folder is the workspace home", isOn: $homeConfirmed)
                    .disabled(loading)
                Spacer()
                Button("Edit workspace policy…") { editingPolicy = true }.disabled(loading)
            }
            HSplitView {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Current rules (\(currentPatterns.count))").font(.headline)
                        if currentPatterns.isEmpty { Text("No explicit exclusions.").foregroundStyle(.secondary) }
                        ForEach(Array(currentPatterns.enumerated()), id: \.offset) { _, pattern in
                            Text(pattern).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        if !otherPatterns.isEmpty {
                            Text("Additional existing rules (migration unavailable)").font(.caption.bold())
                            ForEach(Array(otherPatterns.enumerated()), id: \.offset) { _, pattern in
                                Text(pattern).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                        Divider()
                        Text("Proposed ordered rules (\(rules.count))").font(.headline)
                        if rules.isEmpty { Text("No exclusions selected.").foregroundStyle(.secondary) }
                        ForEach(Array(rules.enumerated()), id: \.offset) { _, rule in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.pattern).font(.caption.monospaced()).textSelection(.enabled)
                                Text(rule.reason).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }.frame(minWidth: 275)
                previewPane.frame(minWidth: 350)
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            Divider()
            HStack {
                Text("Estimated local disk footprint. Existing storage is retained.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if loading { Button("Stop preview") { previewTask?.cancel() } }
                Button("Cancel") { previewTask?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use reviewed rules") { accept(rules.map(\.pattern)); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(loading || preview == nil || !(preview?.inaccessiblePaths.isEmpty ?? false))
            }
        }
        .padding(20)
        .frame(width: 840, height: 560)
        .onChange(of: homeConfirmed) { _, _ in preview = nil }
        .onDisappear { previewTask?.cancel() }
        .sheet(isPresented: $editingPolicy) {
            ExclusionPolicyEditor(policy: policy) { updated in
                saveWorkspacePolicy(updated)
                policy = updated
                preview = nil
            }
        }
    }

    private var previewPane: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Local storage preview").font(.headline)
                Spacer()
                Button(loading ? "Scanning…" : "Preview exclusions") { startPreview() }.disabled(loading)
            }
            if let preview {
                Text(ByteCountFormatter.string(
                    fromByteCount: Int64(clamping: preview.allocatedBytes), countStyle: .file
                ))
                .font(.title.bold())
                Text("\(preview.matches.count) matched paths · \(preview.overlappingMatches) overlapping rules")
                    .font(.caption).foregroundStyle(.secondary)
                Text("\(preview.inaccessiblePaths.count) inaccessible · " +
                    "\(preview.skippedMounts.count) mount boundaries skipped")
                    .font(.caption).foregroundStyle(.secondary)
                if preview.rootMissing { Text("The local sync folder does not exist yet.").foregroundStyle(.secondary) }
                List(preview.matches) { match in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(match.path).font(.caption.monospaced()).textSelection(.enabled)
                        Text(match.rule.pattern + " · " + ByteCountFormatter.string(
                            fromByteCount: Int64(clamping: match.allocatedBytes), countStyle: .file
                        )).font(.caption).foregroundStyle(.secondary)
                        Text("\(match.entryCount) entries included in this estimate").font(.caption2)
                        if match.overlaps > 0 { Text("Overlapping rules counted once").font(.caption2) }
                    }
                }.listStyle(.bordered)
                if !preview.inaccessiblePaths.isEmpty || !preview.skippedMounts.isEmpty {
                    DisclosureGroup("Skipped paths") {
                        ScrollView {
                            VStack(alignment: .leading) {
                                ForEach(preview.inaccessiblePaths, id: \.self) { path in
                                    Text("Inaccessible: " + path).font(.caption.monospaced()).textSelection(.enabled)
                                }
                                ForEach(preview.skippedMounts, id: \.self) { path in
                                    Text("Mount: " + path).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 90)
                    }
                }
                if !preview.inaccessiblePaths.isEmpty {
                    Text("Resolve inaccessible paths before applying these rules.")
                        .font(.caption).foregroundStyle(.orange)
                }
            } else {
                Spacer()
                Text("Preview counts existing local paths matched by the proposed rules. Remote files are untouched.")
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }.padding(8)
    }

    private func startPreview() {
        loading = true
        preview = nil
        errorMessage = nil
        previewTask = Task {
            defer { loading = false }
            do {
                try ExclusionRoot.validate(remotePath)
                let result = try await ExclusionPreview.scan(localPath: localPath, rules: rules)
                guard !Task.isCancelled else { return }
                preview = result
            } catch is CancellationError {} catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
