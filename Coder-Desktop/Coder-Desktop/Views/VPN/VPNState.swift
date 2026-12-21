import SwiftUI

struct VPNState<VPN: VPNService>: View {
    @EnvironmentObject var vpn: VPN
    @EnvironmentObject var state: AppState

    let inspection = Inspection<Self>()

    var body: some View {
        Group {
            switch (vpn.state, state.hasSession) {
            case (_, false):
                Text("Sign in to use Coder Desktop")
                    .font(.body)
                    .foregroundColor(.secondary)
            case (.configuring, true), (.connecting, true), (.disabled, true):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Connecting to Coder…")
                }
                .foregroundStyle(.secondary)
                .vpnStateMessage()
            case (.disconnecting, true):
                ProgressView().controlSize(.small).padding()
            case let (.failed(error), true):
                VStack(spacing: 8) {
                    Text(error.description)
                        .foregroundStyle(.red)
                        .vpnStateMessage()
                    Button("Retry") { Task { await vpn.start() } }
                }
            case (.connected, true):
                EmptyView()
            }
        }
        .onReceive(inspection.notice) { inspection.visit(self, $0) } // viewInspector
    }
}

struct ApprovalRequiredView: View {
    let message: String
    let action: () -> Void

    var body: some View {
        VStack {
            Text(message)
                .foregroundColor(.secondary)
                .vpnStateMessage()
            Button {
                action()
            } label: {
                Text("Approve in System Settings")
            }
        }
    }
}

struct VPNStateMessageTextModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Theme.Size.trayInset)
            .padding(.vertical, Theme.Size.trayPadding)
            .frame(maxWidth: .infinity)
    }
}

extension View {
    func vpnStateMessage() -> some View {
        modifier(VPNStateMessageTextModifier())
    }
}
