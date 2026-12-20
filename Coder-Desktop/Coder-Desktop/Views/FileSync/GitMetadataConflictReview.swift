import SwiftUI
import VPNLib

struct GitMetadataConflictReview: View {
    let report: GitMetadataPreflight
    let resolve: ([String: GitMetadataResolution]) async throws -> [GitMetadataBackup]
    let enable: () -> Void
    let enableWithConflicts: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var expandedRepositories = Set<String>()
    @State private var resolutions: [String: GitMetadataResolution] = [:]
    @State private var backups: [GitMetadataBackup]?
    @State private var errorMessage: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let backups {
                Text("Git metadata backed up").font(.headline)
                Text("Backups are listed below. Enabling sync will propagate the remaining metadata.")
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(backups) { backup in
                            Text("\(backup.endpoint) · \(backup.repository)").font(.headline)
                            Text(backup.path).textSelection(.enabled).font(.caption)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Git metadata differs").font(.headline)
                Text("""
                Choose which metadata to synchronize for each repository. The other copy will be moved to a \
                private backup outside the synced folder. Stop Git operations while resolving.
                """)
                .foregroundStyle(.secondary)
                List(report.conflicts) { conflict in
                    conflictRow(conflict)
                }.listStyle(.bordered)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            Divider()
            HStack {
                if backups == nil {
                    Button("Enable with conflicts", action: enableWithConflicts)
                        .help("Let Mutagen preserve and report unresolved conflicts.")
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if backups != nil {
                    Button("Enable sync", action: enable).keyboardShortcut(.defaultAction)
                } else {
                    Button("Back up selected metadata") { Task { await performResolution() } }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!allResolved)
                }
            }
        }
        .padding(20)
        .frame(width: 660, height: 420)
        .disabled(loading)
        .overlay(alignment: .bottomLeading) {
            if loading { CircularProgressView(value: nil, strokeWidth: 3, diameter: 16).padding(20) }
        }
    }

    private func conflictRow(_ conflict: GitMetadataConflict) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(conflict.id).font(.headline).textSelection(.enabled)
            Text("\(conflict.differingPaths.count) differing metadata entries")
                .font(.caption).foregroundStyle(.secondary)
            let expanded = expandedRepositories.contains(conflict.id)
            let visiblePaths = expanded ? conflict.differingPaths : Array(conflict.differingPaths.prefix(5))
            ForEach(visiblePaths, id: \.self) { path in
                Text(path.isEmpty ? ".git" : path).font(.caption).textSelection(.enabled)
            }
            if conflict.differingPaths.count > 5 {
                Button(expanded ? "Show fewer paths" : "Show all \(conflict.differingPaths.count) paths") {
                    if expanded {
                        expandedRepositories.remove(conflict.id)
                    } else {
                        expandedRepositories.insert(conflict.id)
                    }
                }.buttonStyle(.link)
            }
            if !conflict.supportsBackupResolution {
                Text("Metadata links or special files require manual resolution.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Resolution", selection: Binding(
                get: { resolutions[conflict.id] ?? .manual },
                set: { resolutions[conflict.id] = $0 }
            )) {
                Text(GitMetadataResolution.manual.rawValue).tag(GitMetadataResolution.manual)
                if conflict.supportsBackupResolution {
                    Text(GitMetadataResolution.keepLocal.rawValue).tag(GitMetadataResolution.keepLocal)
                    Text(GitMetadataResolution.keepRemote.rawValue).tag(GitMetadataResolution.keepRemote)
                }
            }
        }.padding(.vertical, 5)
    }

    private var allResolved: Bool {
        report.conflicts.allSatisfy { conflict in
            conflict.supportsBackupResolution && resolutions[conflict.id] != nil && resolutions[conflict.id] != .manual
        }
    }

    private func performResolution() async {
        loading = true
        errorMessage = nil
        defer { loading = false }
        do {
            backups = try await resolve(resolutions)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
