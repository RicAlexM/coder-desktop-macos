import CoderSDK
import FluidMenuBarExtra
import NetworkExtension
import os
import SDWebImageSVGCoder
import SDWebImageSwiftUI
import Sparkle
import SwiftUI
import UserNotifications
import VPNLib

@main
enum DesktopLauncher {
    @MainActor
    static func main() {
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--workspace-sync-review")
                || Bundle.main.object(forInfoDictionaryKey: "CoderWorkspaceSyncReview") as? Bool == true
            {
                WorkspaceSyncReview.main()
                return
            }
        #endif
        DesktopApp.main()
    }
}

struct DesktopApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var hidden: Bool = false

    var body: some Scene {
        MenuBarExtra("", isInserted: $hidden) {
            EmptyView()
        }
        Window("Sign In", id: Windows.login.rawValue) {
            LoginForm()
                .environmentObject(appDelegate.state)
                .showDockIconWhenOpen()
        }.handlesExternalEvents(matching: Set()) // Don't handle deep links
            .windowResizability(.contentSize)
            .commands { AboutCommands() }
        SwiftUI.Settings {
            SettingsView<CoderVPNService>()
                .environmentObject(appDelegate.vpn)
                .environmentObject(appDelegate.state)
                .environmentObject(appDelegate.autoUpdater)
                .showDockIconWhenOpen()
        }
        .windowResizability(.contentSize)
        .commands { AboutCommands() }
        Window("Coder File Sync", id: Windows.fileSync.rawValue) {
            FileSyncConfig<CoderVPNService, MutagenDaemon>()
                .environmentObject(appDelegate.state)
                .environmentObject(appDelegate.fileSyncDaemon)
                .environmentObject(appDelegate.vpn)
                .showDockIconWhenOpen()
        }.handlesExternalEvents(matching: Set()) // Don't handle deep links
            .commands { AboutCommands() }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "app-delegate")
    var menuBar: MenuBarController?
    let vpn: CoderVPNService
    let state: AppState
    let fileSyncDaemon: MutagenDaemon
    let urlHandler: URLHandler
    let autoUpdater: UpdaterService

    override init() {
        AppDelegate.registerNotificationCategories()
        vpn = CoderVPNService()
        autoUpdater = UpdaterService()
        AppState.migrateOriginalPreferencesIfNeeded()
        let state = AppState(onChange: vpn.configureTunnelProviderProtocol)
        if state.startVPNOnLaunch {
            vpn.startWhenReady = true
        }
        self.state = state
        #if arch(arm64)
            let mutagenBinary = "mutagen-darwin-arm64"
        #elseif arch(x86_64)
            let mutagenBinary = "mutagen-darwin-amd64"
        #endif
        Self.prepareConnectionMode(vpn)
        let fileSyncDaemon = MutagenDaemon(
            mutagenPath: Bundle.main.url(forResource: mutagenBinary, withExtension: nil),
            sshConfigPath: AccountTransportPaths.activeSSHConfiguration
        )
        Self.configureConnection(vpn: vpn, state: state, daemon: fileSyncDaemon)
        self.fileSyncDaemon = fileSyncDaemon
        urlHandler = URLHandler(state: state, vpn: vpn)
        super.init()
        // `delegate` is weak
        UNUserNotificationCenter.current().delegate = self
        vpn.onFailure = { [logger] tunnelError in
            Task {
                do {
                    try await sendNotification(
                        title: "Coder Connect has failed!",
                        body: tunnelError.description,
                        category: .vpnFailure
                    )
                } catch let notifError {
                    logger.error("Failed to send notification (\(tunnelError.description)): \(notifError)")
                }
            }
        }
    }

    private static func prepareConnectionMode(_ vpn: CoderVPNService) {
        if vpn.usesAccountConnection {
            try? AccountTransportPaths.prepare()
        } else {
            do {
                try AccountTransportPaths.updateIDEConfiguration(hosts: [], installInclude: false)
            } catch {
                vpn.sshConfigurationError = error.localizedDescription
            }
        }
    }

    private static func configureConnection(vpn: CoderVPNService, state: AppState, daemon: MutagenDaemon) {
        let initialDeployment = state.baseAccessURL
        let initialToken = state.sessionToken
        vpn.beforeAccountConnect = { await daemon.stop() }
        vpn.onAccountConnected = { deployment, userID in
            let sameSavedLogin = initialDeployment == deployment && initialToken != nil
                && state.sessionToken == initialToken
            let declined = daemon.declinedLegacyAssignment(deployment: deployment, userID: userID)
            let assignLegacy = !daemon.hasUnassignedLegacySessions
                || (!declined && (sameSavedLogin || Self.reviewLegacySyncs()))
            await daemon.selectCoderAccount(deployment: deployment, userID: userID, assignLegacy: assignLegacy)
        }
        vpn.onAccountDisconnected = { await daemon.stop() }
        vpn.onStart = { [weak vpn] in
            Task { await state.refreshDeploymentConfig() }
            guard let vpn, !vpn.usesAccountConnection else { return }
            Task {
                guard let client = state.client, let deployment = state.baseAccessURL,
                      let token = state.sessionToken, let user = try? await client.user("me"),
                      state.sessionToken == token, state.baseAccessURL == deployment, vpn.state == .connected
                else { return }
                await vpn.onAccountConnected?(deployment, user.id)
            }
        }
    }

    private static func reviewLegacySyncs() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Use your existing sync folders?"
        alert.informativeText = "Existing sync sessions have no saved account identity. " +
            "Only assign them to this Coder sign-in if they belong to this account and deployment."
        alert.addButton(withTitle: "Use Existing Folders")
        alert.addButton(withTitle: "Keep Separate")
        appActivate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    func applicationDidFinishLaunching(_: Notification) {
        // We have important file sync and network info behind tooltips,
        // so the default delay is too long.
        UserDefaults.standard.setValue(Theme.Animation.tooltipDelay, forKey: "NSInitialToolTipDelay")
        // Init SVG loader
        SDImageCodersManager.shared.addCoder(SDImageSVGCoder.shared)
        SDWebImageDownloader.shared.setValue(CoderSDK.userAgent(component: .app), forHTTPHeaderField: "User-Agent")

        menuBar = .init(menuBarExtra: FluidMenuBarExtra(
            title: "Coder Desktop",
            image: "MenuBarIcon",
            onAppear: {
                // If the VPN is enabled, it's likely the token isn't expired
                guard self.vpn.state != .connected, self.state.hasSession else { return }
                Task { @MainActor in
                    await self.state.handleTokenExpiry()
                }
            }, content: {
                VPNMenu<CoderVPNService, MutagenDaemon>().frame(width: 256)
                    .environmentObject(self.vpn)
                    .environmentObject(self.state)
                    .environmentObject(self.fileSyncDaemon)
            }
        ))
        // Subscribe to system VPN updates
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(vpnDidUpdate(_:)),
            name: .NEVPNStatusDidChange,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(sessionDidBecomeActive(_:)),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        vpn.onRestoredVPNConnection = { [weak self] connection in self?.menuBar?.vpnDidUpdate(connection) }
        vpn.onSystemExtensionInstalled = { [weak vpn, weak state] in
            guard let vpn, let state else { return }
            vpn.restoreNetworkExtensionConfiguration(proto: state.tunnelProviderProtocol())
        }
        if vpn.usesAccountConnection {
            vpn.onAccountStateChanged = { [weak self] state in self?.menuBar?.updateAccountState(state) }
            vpn.configureTunnelProviderProtocol(proto: state.tunnelProviderProtocol())
        } else {
            vpn.installSystemExtension()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func sessionDidBecomeActive(_: Notification) {
        if vpn.neState == .awaitingConsoleSession, state.hasSession {
            state.reconfigure()
        }
    }

    /// This function MUST eventually call `NSApp.reply(toApplicationShouldTerminate: true)`
    /// or return `.terminateNow`
    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        let shouldStopVPN = state.stopVPNOnQuit || vpn.usesAccountConnection
        Task {
            async let vpnTask: Void = {
                if shouldStopVPN {
                    await self.vpn.stop()
                }
            }()
            async let fileSyncTask: Void = self.fileSyncDaemon.stop()
            _ = await (vpnTask, fileSyncTask)
            AccountTransportPaths.cleanup()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        if !state.skipHiddenIconAlert,
           let menuBar,
           !menuBar.menuBarExtra.isVisible
        {
            displayIconHiddenAlert()
        }
        return true
    }

    func application(_: NSApplication, open urls: [URL]) {
        guard let url = urls.first else {
            // We only accept one at time, for now
            return
        }
        do { try urlHandler.handle(url) } catch let handleError {
            Task {
                do {
                    try await sendNotification(
                        title: "Failed to handle link",
                        body: handleError.description,
                        category: .uriFailure
                    )
                } catch let notifError {
                    logger.error("Failed to send notification (\(handleError.description)): \(notifError)")
                }
            }
        }
    }

    private func displayIconHiddenAlert() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Coder Desktop is hidden!"
        if #available(macOS 26, *) {
            alert.informativeText = """
            Coder Desktop is already running, but its menu bar item may be disabled, or hidden due to a lack of space.
            You can rearrange icons by holding command.
            """
            alert.addButton(withTitle: "Open Menu Bar Settings")
        } else {
            alert.informativeText = """
            Coder Desktop is already running, but there's no space in the menu bar for its icon.
            """
        }

        let suppressCheckbox = NSButton(checkboxWithTitle: "Don't show again", target: nil, action: nil)
        suppressCheckbox.state = state.skipHiddenIconAlert ? .on : .off
        alert.accessoryView = suppressCheckbox

        alert.addButton(withTitle: "OK")
        let response = alert.runModal()
        state.skipHiddenIconAlert = suppressCheckbox.state == .on
        if #available(macOS 26, *), response == .alertFirstButtonReturn,
           // We'll need to ensure this continues to work in future macOS versions
           !NSWorkspace.shared.open(
               URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension?MenuBar")!
           )
        {
            NSWorkspace.shared.open(
                URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!
            )
        }
    }
}

extension AppDelegate {
    @objc private func vpnDidUpdate(_ notification: Notification) {
        guard !vpn.usesAccountConnection,
              let connection = notification.object as? NETunnelProviderSession,
              let proto = connection.manager.protocolConfiguration as? NETunnelProviderProtocol,
              proto.providerBundleIdentifier == extensionBundle.bundleIdentifier,
              VPNProfileMigration.acceptsNotifications(proto, released: VPNProfileMigration.isReleaseBuild)
        else {
            return
        }
        vpn.vpnDidUpdate(connection)
        menuBar?.vpnDidUpdate(connection)
    }
}

@MainActor
func appActivate() {
    NSApp.activate()
}
