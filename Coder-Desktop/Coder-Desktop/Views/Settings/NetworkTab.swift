import SwiftUI

struct NetworkTab<VPN: VPNService>: View {
    var body: some View {
        Form {
            SystemVPNSection<VPN>()
            LiteralHeadersSection<VPN>()
        }
        .formStyle(.grouped)
    }
}

struct SystemVPNSection<VPN: VPNService>: View {
    @EnvironmentObject var vpn: VPN
    @EnvironmentObject var state: AppState
    let inspection = Inspection<Self>()

    private var inProgress: Bool {
        [.configuring, .connecting, .disconnecting].contains(vpn.systemVPNState)
    }

    private var waitingForSession: Bool {
        vpn.systemVPNState == .failed(.networkExtensionError(.awaitingConsoleSession))
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { waitingForSession || vpn.systemVPNState == .connected ||
                    vpn.systemVPNState == .connecting || vpn.systemVPNState == .configuring
                },
                set: { enabled in
                    Task {
                        if enabled {
                            await vpn.startSystemVPN()
                        } else {
                            await vpn.stopSystemVPN()
                        }
                    }
                }
            )) {
                Text("macOS VPN")
                Text("Direct network access to workspaces. This VPN is shared by users of this Mac.")
            }.disabled(!state.hasSession || inProgress)
            vpnStatus
            Toggle("Start VPN on launch", isOn: $state.startVPNOnLaunch)
            Toggle("Stop VPN on quit", isOn: $state.stopVPNOnQuit)
        }.onReceive(inspection.notice) { inspection.visit(self, $0) }
    }

    @ViewBuilder
    private var vpnStatus: some View {
        switch vpn.systemVPNState {
        case .configuring:
            HStack {
                ProgressView().controlSize(.small)
                Text("Configuring macOS VPN…").foregroundStyle(.secondary)
            }
        case .connecting, .disconnecting:
            VPNProgressView(state: vpn.systemVPNState, progress: vpn.progress)
        case .failed(.systemExtensionError(.needsUserApproval)):
            ApprovalRequiredView(message: "Approve the Coder network extension", action: openSystemExtensionSettings)
        case .failed(.networkExtensionError(.awaitingConsoleSession)):
            Text("Switch to this Mac login session to approve the VPN. Coder Desktop will retry automatically.")
                .foregroundStyle(.secondary)
        case let .failed(error):
            Text(error.description).foregroundStyle(.red)
            Button("Retry VPN") { Task { await vpn.startSystemVPN() } }
        case .disabled, .connected:
            EmptyView()
        }
    }
}

#if DEBUG
    #Preview {
        NetworkTab<PreviewVPN>()
    }
#endif
