import SwiftUI
import VPNLib

struct ExclusionPreviewPane: View {
    let preview: ExclusionPreview?
    let currentPatterns: [String]
    let proposedRuleCount: Int
    let errorMessage: String?
    let loading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Excluded local storage estimate").font(.headline)
                Spacer()
                Text("\(currentPatterns.count) current · \(proposedRuleCount) proposed")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if loading {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Scanning excluded paths…").foregroundStyle(.secondary)
                }
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            if let preview {
                Text(ByteCountFormatter.string(
                    fromByteCount: Int64(clamping: preview.allocatedBytes), countStyle: .file
                ))
                .font(.title.bold())
                Text("Files covered by these rules. Reclaim verifies which local copies can be removed.")
                    .font(.caption).foregroundStyle(.secondary)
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
}
