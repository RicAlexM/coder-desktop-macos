import Foundation
import Testing
@testable import VPNLib

@MainActor
struct AccountTransportTests {
    @Test(arguments: [nil, "account", "headless", "systemVPN"] as [String?])
    func migratesOnlyExplicitSystemVPNStartupPreference(mode: String?) throws {
        let suite = "CoderVPNPreferencesTest-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(mode, forKey: "CoderConnectionMode")
        defaults.set("previous-account", forKey: "CoderDesktopOriginalSyncAccount")
        defaults.set(true, forKey: "StartVPNOnLaunch")
        SystemVPNPreferences.migrate(defaults: defaults)
        #expect(defaults.bool(forKey: "StartVPNOnLaunch") == (mode == "systemVPN"))
        #expect(defaults.object(forKey: "CoderConnectionMode") == nil)
        defaults.set(true, forKey: "StartVPNOnLaunch")
        SystemVPNPreferences.migrate(defaults: defaults)
        #expect(defaults.bool(forKey: "StartVPNOnLaunch"))
        #expect(AccountTransportPaths.activeSSHConfiguration == AccountTransportPaths.sshConfig.path)
    }

    @Test
    func preservesOriginalMacOSVPNLaunchPreference() throws {
        let suite = "CoderOriginalVPNPreferencesTest-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "StartVPNOnLaunch")
        SystemVPNPreferences.migrate(defaults: defaults)
        #expect(defaults.bool(forKey: "StartVPNOnLaunch"))
    }

    @Test
    func existingSyncDirectoryRemainsBoundToOriginalAccount() throws {
        let suite = "CoderAccountTransportTest-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = URL(fileURLWithPath: "/disposable/Mutagen")
        let deployment = try #require(URL(string: "https://coder.example.com"))
        let otherDeployment = try #require(URL(string: "https://other.example.com"))
        let firstUser = UUID()
        let secondUser = UUID()
        let declined = MutagenDaemon.syncDirectory(original: original, deployment: deployment, userID: firstUser,
                                                   assignLegacy: false, defaults: defaults)
        #expect(declined.directory != original)
        let first = MutagenDaemon.syncDirectory(original: original, deployment: deployment, userID: firstUser,
                                                assignLegacy: true, defaults: defaults)
        let second = MutagenDaemon.syncDirectory(original: original, deployment: deployment, userID: secondUser,
                                                 assignLegacy: true, defaults: defaults)
        let other = MutagenDaemon.syncDirectory(original: original, deployment: otherDeployment, userID: firstUser,
                                                assignLegacy: true, defaults: defaults)
        #expect(first.directory == original)
        #expect(second.directory != original)
        #expect(other.directory != original)
        #expect(second.directory != other.directory)
        let reopened = MutagenDaemon.syncDirectory(original: original, deployment: deployment, userID: firstUser,
                                                   assignLegacy: false, defaults: defaults)
        #expect(reopened.directory == original)
    }

    @Test
    func managesOnlyCoderSSHHostsAndPreservesExistingConfiguration() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let ssh = home.appending(path: ".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let config = ssh.appending(path: "config")
        let existing = "Host other.example.com\n    User developer\n"
        try Data(existing.utf8).write(to: config)
        let transport = home.appending(path: "Coder Desktop.app/Contents/Resources/coder-account-transport")
        let hosts = ["project.coder", "agent.project.me.coder"]
        for _ in 0 ..< 2 {
            try AccountTransportPaths.updateIDEConfiguration(hosts: hosts, suffixes: ["coder"], home: home,
                                                             executable: transport)
        }
        let current = try String(contentsOf: config, encoding: .utf8)
        #expect(current == "Include coder-desktop-connect.conf\n" + existing)
        let generated = try String(contentsOf: ssh.appending(path: "coder-desktop-connect.conf"), encoding: .utf8)
        #expect(generated.contains("Host project.coder\n    ProxyCommand "))
        #expect(generated.contains("Host agent.project.me.coder\n    ProxyCommand "))
        #expect(generated.contains("Host *.coder\n    ProxyCommand "))
        #expect(!generated.contains("Host other.example.com"))
        #expect(generated.hasSuffix("Host *\n"))
        #expect(throws: AccountTransportError.self) {
            try AccountTransportPaths.updateIDEConfiguration(hosts: ["*"], home: home, executable: transport)
        }
        try AccountTransportPaths.updateIDEConfiguration(hosts: [], home: home, executable: transport,
                                                         installInclude: false)
        let vpnMode = try String(contentsOf: ssh.appending(path: "coder-desktop-connect.conf"), encoding: .utf8)
        #expect(!vpnMode.contains("ProxyCommand"))
        let managed = ssh.appending(path: "coder-desktop-connect.conf")
        let manual = Data("# User-owned configuration\n".utf8)
        try manual.write(to: managed)
        #expect(throws: AccountTransportError.self) {
            try AccountTransportPaths.updateIDEConfiguration(hosts: hosts, home: home, executable: transport)
        }
        #expect(try Data(contentsOf: managed) == manual)
    }
}
