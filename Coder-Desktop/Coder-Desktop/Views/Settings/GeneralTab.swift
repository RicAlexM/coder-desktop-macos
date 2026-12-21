import LaunchAtLogin
import SwiftUI

struct GeneralTab<VPN: VPNService>: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var updater: UpdaterService
    @EnvironmentObject var vpn: VPN
    @AppStorage(CoderConnectionMode.preferenceKey) private var connectionMode: CoderConnectionMode = .automatic
    var body: some View {
        Form {
            Section {
                LaunchAtLogin.Toggle("Launch at login")
            }
            Section {
                Toggle(isOn: vpn.usesHeadlessConnection ? .constant(true) : $state.stopVPNOnQuit) {
                    Text("Stop Coder Connect on quit")
                }
                .disabled(vpn.usesHeadlessConnection)
            }
            Section {
                Toggle(isOn: $state.startVPNOnLaunch) {
                    Text("Start Coder Connect on launch")
                }
            }
            Section {
                Picker("Connection mode", selection: $connectionMode) {
                    ForEach(CoderConnectionMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Text("Automatic uses headless mode in background login sessions. Headless mode requires a Mac " +
                    "administrator, shares the connection with local users, and disconnects when Coder Desktop " +
                    "closes. Changes take effect when the app reopens.")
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
