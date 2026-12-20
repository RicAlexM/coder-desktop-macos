import Foundation
import KeychainAccess

/// Stores explicit link-opening approvals in protected storage.
struct TrustedAppSchemeStore {
    private let readData: () throws -> Data?
    private let writeData: (Data) throws -> Void

    init(keychain: Keychain, key: String) {
        let storage = keychain.synchronizable(false)
        self.init(
            readData: { try storage.authenticationUI(.fail).getData(key, ignoringAttributeSynchronizable: false) },
            writeData: { try storage.set($0, key: key, ignoringAttributeSynchronizable: false) }
        )
    }

    init(readData: @escaping () throws -> Data?, writeData: @escaping (Data) throws -> Void) {
        self.readData = readData
        self.writeData = writeData
    }

    func load() -> Set<String> {
        guard let data = try? readData(),
              let schemes = try? JSONDecoder().decode(Set<String>.self, from: data)
        else { return [] }
        return schemes.filter { !$0.isEmpty }
    }

    /// Publish the new approval only after its Keychain write succeeds.
    func approving(_ scheme: String, in approved: Set<String>) throws -> Set<String> {
        let scheme = scheme.lowercased()
        guard !scheme.isEmpty else { return approved }
        var updated = approved
        guard updated.insert(scheme).inserted else { return approved }
        try writeData(JSONEncoder().encode(updated.sorted()))
        return updated
    }
}
