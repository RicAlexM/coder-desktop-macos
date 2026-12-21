import CryptoKit
import Foundation

public extension MutagenDaemon {
    private static let originalAccountKey = "CoderDesktopOriginalSyncAccount"
    private static let declinedPrefix = "CoderDesktopDeclinedLegacySync-"

    var hasUnassignedLegacySessions: Bool {
        guard UserDefaults.standard.string(forKey: Self.originalAccountKey) == nil else { return false }
        let olderFork = originalMutagenDataDirectory.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Coder Desktop Fork/Mutagen")
        return [originalMutagenDataDirectory, olderFork].contains { directory in
            let path = directory.appending(path: "sessions")
            return (try? FileManager.default.contentsOfDirectory(atPath: path.path).isEmpty) == false
        }
    }

    func declinedLegacyAssignment(deployment: URL, userID: UUID) -> Bool {
        let digest = Self.accountDigest(deployment: deployment, userID: userID)
        return UserDefaults.standard.bool(forKey: Self.declinedPrefix + digest)
    }

    /// Stop accessing any synchronization database until an authenticated
    /// account has been selected again.
    func deactivateCoderAccount() async {
        coderAccountSelected = false
        await stop()
        sessionState = []
    }

    /// The first authenticated account retains the existing sync baseline. Other Coder accounts
    /// have independent databases so a repeated workspace hostname cannot redirect an existing sync.
    func selectCoderAccount(deployment: URL, userID: UUID, assignLegacy: Bool) async {
        await deactivateCoderAccount()
        let selection = Self.syncDirectory(original: originalMutagenDataDirectory, deployment: deployment,
                                           userID: userID, assignLegacy: assignLegacy, defaults: .standard)
        let digest = selection.digest
        mutagenDataDirectory = selection.directory
        if mutagenDataDirectory != originalMutagenDataDirectory {
            do {
                try FileManager.default.createDirectory(at: mutagenDataDirectory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let identity = mutagenDataDirectory.appending(path: "account-id")
                if FileManager.default.fileExists(atPath: identity.path) {
                    guard try String(contentsOf: identity, encoding: .utf8) == digest else {
                        state = .failed(.sessionUpdateFailure("The synchronization account directory is unavailable."))
                        return
                    }
                } else {
                    try Data(digest.utf8).write(to: identity, options: .atomic)
                }
            } catch {
                state = .failed(.sessionUpdateFailure(error.localizedDescription))
                return
            }
        }
        mutagenDaemonSocket = mutagenDataDirectory.appending(path: "daemon/daemon.sock")
        logFile = mutagenDataDirectory.appending(path: "daemon.log")
        coderAccountSelected = true
        await tryStart()
    }

    internal static func syncDirectory(
        original: URL, deployment: URL, userID: UUID, assignLegacy: Bool, defaults: UserDefaults
    ) -> (directory: URL, digest: String) {
        let digest = accountDigest(deployment: deployment, userID: userID)
        let owner = defaults.string(forKey: Self.originalAccountKey)
            ?? (assignLegacy ? digest : nil)
        if let owner { defaults.set(owner, forKey: Self.originalAccountKey) }
        if owner == nil { defaults.set(true, forKey: Self.declinedPrefix + digest) }
        let directory = owner == digest ? original : original
            .deletingLastPathComponent().appending(path: "M-\(digest.prefix(20))")
        return (directory, digest)
    }

    private static func accountDigest(deployment: URL, userID: UUID) -> String {
        let normalizedDeployment = deployment.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = "\(normalizedDeployment)\n\(userID.uuidString)"
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
