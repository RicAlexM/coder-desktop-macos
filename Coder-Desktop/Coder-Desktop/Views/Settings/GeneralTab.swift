import ServiceManagement
import SwiftUI
import VPNLib

struct GeneralTab<VPN: VPNService>: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject var updater: UpdaterService
    var body: some View {
        Form {
            LoginItemSection(loginItem: .shared)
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
            .onAppear { LoginItemModel.shared.perform(.read) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { LoginItemModel.shared.perform(.read) }
            }
    }
}

struct LoginItemSection: View {
    @ObservedObject var loginItem: LoginItemModel

    var body: some View {
        Section {
            if loginItem.agentEnabled || loginItem.offersAgent {
                Toggle("Launch at login", isOn: Binding(
                    get: { loginItem.agentEnabled },
                    set: { loginItem.setAgentEnabled($0) }
                ))
                if loginItem.agentEnabled {
                    Text("Turning this off removes the launch agent. macOS login items are managed separately.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("macOS hasn’t reported your login item. This switch uses a separate agent for your account.")
                        .foregroundStyle(.secondary)
                }
            } else if let status = loginItem.status {
                Toggle("Launch at login", isOn: Binding(
                    get: { status == .enabled },
                    set: { loginItem.perform(.setEnabled($0)) }
                ))
                .disabled(loginItem.busy || status == .requiresApproval)
            } else {
                LabeledContent("Launch at login", value: loginItem.activity == .waiting ? "Checking…" : "Unavailable")
            }
            if let error = loginItem.agentError {
                Text(error).foregroundStyle(.secondary)
            }
            if let message = loginItem.message, !loginItem.agentEnabled {
                if !loginItem.offersAgent {
                    Text(message).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    if !loginItem.busy {
                        Button("Check again") { loginItem.perform(.read) }
                    }
                }
            }
        }
    }
}
