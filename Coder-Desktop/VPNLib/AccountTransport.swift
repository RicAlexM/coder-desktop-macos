import Foundation
import Subprocess

/// Migrate the previous mode selector once, so an account-only launch
/// preference cannot turn on the optional shared VPN during an upgrade.
public enum SystemVPNPreferences {
    public static func migrate(defaults: UserDefaults = .standard) {
        let marker = "MigratedIndependentSystemVPNPreferences"
        guard !defaults.bool(forKey: marker) else { return }
        let previousMode = defaults.string(forKey: "CoderConnectionMode")
        // A previous release without an account transport used this setting
        // specifically for its VPN. Preserve that choice for upstream users.
        let usedAccountTransport = defaults.string(forKey: "CoderDesktopOriginalSyncAccount") != nil
        if previousMode != "systemVPN", previousMode != nil || usedAccountTransport {
            defaults.set(false, forKey: "StartVPNOnLaunch")
        }
        defaults.removeObject(forKey: "CoderConnectionMode")
        defaults.set(true, forKey: marker)
    }
}

/// Every launch owns a unique socket in the logged-in account's private temporary directory.
public enum AccountTransportPaths {
    private static let directory = FileManager.default.temporaryDirectory.appending(
        path: "coder-connect-\(UUID().uuidString.prefix(8))"
    )

    public static let socket = directory.appending(path: "s")
    public static let sshConfig = directory.appending(path: "ssh.conf")
    public static let activeSSHConfiguration = sshConfig.path
    public static let executable = Bundle.main.url(forResource: "coder-account-transport", withExtension: nil)

    public static func prepare() throws {
        guard let executable else { throw AccountTransportError.unavailable }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let command = proxyCommand(executable: executable)
        let text = "Host *\n    ProxyCommand \(command)\n"
        try Data(text.utf8).write(to: sshConfig, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sshConfig.path)
    }

    public static func proxyCommand(executable: URL) -> String {
        "\(shellQuote(executable.path)) ssh \(shellQuote(socket.path)) %h"
    }

    private static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// OpenSSH and IDEs use the same account socket and the same Coder hostnames.
    public static func updateIDEConfiguration(
        hosts: [String], suffixes: [String] = [], home: URL = FileManager.default.homeDirectoryForCurrentUser,
        executable: URL? = AccountTransportPaths.executable, installInclude: Bool = true
    ) throws {
        guard let executable else { throw AccountTransportError.unavailable }
        let validCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        let hostnames = Set(hosts.map { $0.lowercased() }).sorted()
        let domains = Set(suffixes.map { $0.lowercased() }).sorted()
        let valid = (hostnames + domains).allSatisfy { name in
            !name.isEmpty && name.unicodeScalars.allSatisfy(validCharacters.contains)
        }
        guard valid else {
            throw AccountTransportError.invalidHostname
        }
        let manager = FileManager.default
        let ssh = home.appending(path: ".ssh")
        let managed = ssh.appending(path: "coder-desktop-connect.conf")
        if !installInclude, !manager.fileExists(atPath: managed.path) { return }
        if !manager.fileExists(atPath: ssh.path) {
            try manager.createDirectory(at: ssh, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        }
        try validateSSHDirectory(ssh)
        let configuration = ssh.appending(path: "config")
        try validateSSHFiles([managed, configuration])
        let command = proxyCommand(executable: executable)
        let patterns = hostnames + domains.map { "*.\($0)" }
        let entries = patterns.map { "Host \($0)\n    ProxyCommand \(command)\n" }.joined()
        let contents = Data(("# Managed by Coder Desktop\n" + entries + "Host *\n").utf8)
        let previous = manager.fileExists(atPath: managed.path) ? try Data(contentsOf: managed) : nil
        if let previous, !previous.starts(with: Data("# Managed by Coder Desktop\n".utf8)) {
            throw AccountTransportError.unsafeSSHConfiguration
        }
        if previous != contents {
            try contents.write(to: managed, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: managed.path)
        }
        guard installInclude else { return }
        let include = "Include coder-desktop-connect.conf\n"
        let existing = manager.fileExists(atPath: configuration.path)
            ? try String(contentsOf: configuration, encoding: .utf8) : ""
        if !existing.hasPrefix(include) {
            try Data((include + existing).utf8).write(to: configuration, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configuration.path)
        }
    }

    private static func validateSSHDirectory(_ directory: URL) throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard values.isDirectory == true, values.isSymbolicLink != true,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o022 == 0
        else { throw AccountTransportError.unsafeSSHConfiguration }
    }

    private static func validateSSHFiles(_ files: [URL]) throws {
        let manager = FileManager.default
        for file in files {
            if (try? manager.destinationOfSymbolicLink(atPath: file.path)) != nil {
                throw AccountTransportError.unsafeSSHConfiguration
            }
            guard manager.fileExists(atPath: file.path) else { continue }
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            let attributes = try manager.attributesOfItem(atPath: file.path)
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
            else { throw AccountTransportError.unsafeSSHConfiguration }
        }
    }
}

public enum AccountTransportError: LocalizedError {
    case unavailable
    case connectionFailed
    case invalidHostname
    case unsafeSSHConfiguration

    public var errorDescription: String? {
        switch self {
        case .unavailable: "The account connection service is unavailable."
        case .connectionFailed: "Could not establish the connection for this Coder account."
        case .invalidHostname: "The deployment returned an invalid workspace hostname."
        case .unsafeSSHConfiguration: "Coder Desktop could not safely update this account's SSH configuration."
        }
    }
}

public struct AccountWorkspaceCatalog: Decodable, Sendable {
    public let userID: UUID
    public let suffix: String
    public let workspaces: [Workspace]
    public var hostnames: [String] { workspaces.flatMap(\.agents).flatMap(\.hosts) }
    public var sshDomains: [String] { [suffix, "coder"] }

    public struct Workspace: Decodable, Sendable {
        public let id: UUID
        public let name: String
        public let status: String
        public let agents: [Agent]
    }

    public struct Agent: Decodable, Sendable {
        public let id: UUID
        public let name: String
        public let status: String
        public let hosts: [String]
    }
}

public struct AccountTransportHeader: Encodable, Sendable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// User credentials travel only over the child process's anonymous input pipe.
@MainActor
public final class AccountTransport {
    private var process: Process?
    private var input: FileHandle?

    public init() {}

    public func start(
        url: URL, token: String, headers: [AccountTransportHeader]
    ) async throws -> AccountWorkspaceCatalog {
        guard let executable = AccountTransportPaths.executable else { throw AccountTransportError.unavailable }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["serve", AccountTransportPaths.socket.path]
        let credentials = Pipe()
        let readiness = Pipe()
        process.standardInput = credentials
        process.standardOutput = readiness
        process.standardError = FileHandle.nullDevice
        let payload = try JSONEncoder().encode(Configuration(url: url.absoluteString, token: token, headers: headers))
        try process.run()
        self.process = process
        input = credentials.fileHandleForWriting
        do {
            try input?.write(contentsOf: payload + Data([0x0A]))
            let reader = readiness.fileHandleForReading
            let ready = try await withTaskCancellationHandler {
                try await Task.detached {
                    try reader.read(upToCount: 6) == Data("READY\n".utf8)
                }.value
            } onCancel: {
                try? credentials.fileHandleForWriting.close()
            }
            guard ready, self.process === process, process.isRunning else {
                throw AccountTransportError.connectionFailed
            }
            return try await Self.catalog()
        } catch {
            await stop()
            throw error
        }
    }

    public func stop() async {
        try? input?.close()
        input = nil
        let previous = process
        process = nil
        if let previous, previous.isRunning {
            await Task.detached { previous.waitUntilExit() }.value
        }
    }

    public static func catalog() async throws -> AccountWorkspaceCatalog {
        guard let executable = AccountTransportPaths.executable else { throw AccountTransportError.unavailable }
        let output = try await Subprocess.data(for: [executable.path, "list", AccountTransportPaths.socket.path])
        return try JSONDecoder().decode(AccountWorkspaceCatalog.self, from: output)
    }

    public static func listDirectory(host: String, body: Data) async throws -> Data {
        guard let executable = AccountTransportPaths.executable else { throw AccountTransportError.unavailable }
        let command = Subprocess([executable.path, "directory", AccountTransportPaths.socket.path, host])
        let stream = AsyncStream(UInt8.self) { continuation in
            body.forEach { continuation.yield($0) }
            continuation.finish()
        }
        let (stdout, stderr, wait) = try command.run(standardInput: stream)
        return try await withTaskCancellationHandler {
            async let output = stdout.data()
            for await _ in stderr.lines {}
            await wait()
            guard command.exitCode == 0 else { throw AccountTransportError.connectionFailed }
            return await output
        } onCancel: { command.kill() }
    }

    private struct Configuration: Encodable {
        let url: String
        let token: String
        let headers: [AccountTransportHeader]
    }
}
