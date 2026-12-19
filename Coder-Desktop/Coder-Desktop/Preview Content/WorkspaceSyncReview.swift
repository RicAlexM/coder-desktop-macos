#if DEBUG
    import SwiftUI
    import VPNLib

    /// The production app's File Sync window, with ephemeral workspace data and no network extension or daemon.
    struct WorkspaceSyncReview: App {
        @StateObject private var state = AppState(persistent: false)
        @StateObject private var vpn: PreviewVPN
        @StateObject private var fileSync: PreviewFileSync

        init() {
            let workspaces = ["coder-dev", "ansible-dev", "terraform-dev"].map {
                Workspace(id: UUID(), name: $0)
            }
            let agents = workspaces.map { workspace in
                let host = "\(workspace.name).preview.invalid"
                return Agent(
                    id: UUID(), name: "dev", status: .okay, hosts: [host],
                    wsName: workspace.name, wsID: workspace.id, primaryHost: host
                )
            }
            let previewVPN = PreviewVPN()
            previewVPN.menuState = .init(
                agents: Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) }),
                workspaces: Dictionary(uniqueKeysWithValues: workspaces.map { ($0.id, $0) })
            )
            _vpn = StateObject(wrappedValue: previewVPN)
            _fileSync = StateObject(wrappedValue: PreviewFileSync(sessions: agents.map { agent in
                .init(
                    reviewID: UUID().uuidString,
                    request: .init(
                        alpha: .init(path: "~/Remote Projects/\(agent.wsName)", protocolKind: .local),
                        beta: .init(path: "/home/coder", protocolKind: .ssh(host: agent.primaryHost)),
                        workspaceID: agent.wsID
                    ),
                    sizeBytes: 28_000_000
                )
            }))
        }

        var body: some Scene {
            Window("Coder File Sync", id: Windows.fileSync.rawValue) {
                FileSyncConfig<PreviewVPN, PreviewFileSync>()
                    .environmentObject(state)
                    .environmentObject(vpn)
                    .environmentObject(fileSync)
                    .showDockIconWhenOpen()
                    .onAppear { appActivate() }
            }
            .defaultLaunchBehavior(.presented)
            .defaultSize(width: 860, height: 320)
        }
    }
#endif
