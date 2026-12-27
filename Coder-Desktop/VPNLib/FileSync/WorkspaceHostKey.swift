import Foundation
import Subprocess

public struct WorkspaceSSHFailure: LocalizedError {
    let reason: String
    public var errorDescription: String? { reason }
}

/// Only the interactive sync editor may enroll a host. Metadata scripts, backup
/// operations and reclaim always use strict, noninteractive SSH.
public enum WorkspaceHostKey {
    static func isUnknownHost(_ message: String, host: String) -> Bool {
        message.contains("host key is known for \(host) and you have requested strict checking.") &&
            message.contains("Host key verification failed.") &&
            !message.contains("REMOTE HOST IDENTIFICATION HAS CHANGED")
    }

    @MainActor
    static func inspect(
        host: String, check: () async throws -> GitMetadataPreflight, enroll: () async throws -> Void
    ) async throws -> GitMetadataPreflight {
        do {
            return try await check()
        } catch let failure as WorkspaceSSHFailure {
            guard isUnknownHost(failure.reason, host: host) else { throw failure }
        }
        try Task.checkCancellation()
        try await enroll()
        try Task.checkCancellation()
        return try await check()
    }

    static func enroll(host: String) async throws {
        guard let executable = Bundle.main.executableURL else { throw AccountTransportError.unavailable }
        let command = [
            "/usr/bin/env", "SSH_ASKPASS=\(executable.path)", "SSH_ASKPASS_REQUIRE=force",
            "CODER_CONFIRM_SSH_HOST=\(host)", "/usr/bin/ssh", "-F", AccountTransportPaths.activeSSHConfiguration,
            "-o", "StrictHostKeyChecking=ask", "-o", "BatchMode=no", "-o", "ConnectTimeout=10",
            "-o", "PasswordAuthentication=no", "-o", "KbdInteractiveAuthentication=no",
            "-o", "FingerprintHash=sha256", "-o", "UpdateHostKeys=no", "--", host, "true",
        ]
        do {
            _ = try await Subprocess.data(for: command)
        } catch {
            throw WorkspaceSSHFailure(reason: "Could not verify \(host). Sync settings were not changed.\n\n" +
                error.localizedDescription)
        }
    }

    /// Never answer a password, passphrase, or unrelated confirmation prompt.
    public static func fingerprint(prompt: String, host: String) -> String? {
        let lines = prompt.split(separator: "\n")
        guard lines.count >= 3,
              host.wholeMatch(of: /[a-zA-Z0-9.-]+/) != nil,
              lines[0] == "The authenticity of host '\(host) (<no hostip for proxy command>)' can't be established." ||
              lines[0] == "The authenticity of host '\(host)' can't be established.",
              lines.last?.trimmingCharacters(in: .whitespaces) ==
              "Are you sure you want to continue connecting (yes/no/[fingerprint])?",
              let match = lines[1].wholeMatch(of: #/[A-Za-z0-9-]+ key fingerprint is:? (SHA256:[A-Za-z0-9+/]{43})\.?/#)
        else { return nil }
        return String(match.1)
    }
}
