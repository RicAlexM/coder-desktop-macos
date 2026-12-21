import LaunchAtLogin
import SwiftUI
import VPNLib

struct GeneralTab<VPN: VPNService>: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var updater: UpdaterService
    @EnvironmentObject var vpn: VPN
    @AppStorage(CoderConnectMode.preferenceKey) private var connectionMode: CoderConnectMode = .account
    var body: some View {
        Form {
            Section {
                LaunchAtLogin.Toggle("Launch at login")
            }
            if !vpn.usesAccountConnection {
                Section {
                    Toggle(isOn: $state.stopVPNOnQuit) {
                        Text("Stop Coder Connect on quit")
                    }
                }
            }
            Section {
                Toggle(isOn: $state.startVPNOnLaunch) {
                    Text("Start Coder Connect on launch")
                }
            }
            Section {
                Picker("Connection mode", selection: $connectionMode) {
                    ForEach(CoderConnectMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                Text("Per-user connections support File Sync, workspace browsing, SSH and IDE access. " +
                    "The macOS VPN also supports other network applications and shares access with local users. " +
                    "Reopen Coder Desktop to apply changes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !updater.disabled {
                Section {
                    Toggle(isOn: $updater.autoCheckForUpdates) {
                        Text("Automatically check for updates")
                    }
                    Picker("Update channel", selection: $updater.updateChannel) {
                        ForEach(UpdateChannel.allCases) { channel in
                            Text(channel.name).tag(channel)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Check for updates") { updater.checkForUpdates() }.disabled(!updater.canCheckForUpdates)
                    }
                }
            } else {
                Section {
                    Text("The app updater has been disabled by a device management policy.")
                        .foregroundColor(.secondary)
                }
            }
        }.formStyle(.grouped)
    }
}
