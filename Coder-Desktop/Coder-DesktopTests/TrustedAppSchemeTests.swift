@testable import Coder_Desktop
import Foundation
import Testing

struct TrustedAppSchemeTests {
    private enum StorageError: Error {
        case inaccessible
    }

    @Test
    func persistedApprovalsRoundTrip() throws {
        var stored: Data?
        let store = TrustedAppSchemeStore(readData: { stored }, writeData: { stored = $0 })

        #expect(store.load().isEmpty)
        let first = try store.approving("VSCode", in: store.load())
        #expect(first == ["vscode"])
        let second = try store.approving("editor", in: first)
        #expect(second == ["vscode", "editor"])

        let reopened = TrustedAppSchemeStore(readData: { stored }, writeData: { stored = $0 })
        #expect(reopened.load() == second)
    }

    @Test
    func unreadableOrMalformedStorageDoesNotGrantTrust() {
        let inaccessible = TrustedAppSchemeStore(
            readData: { throw StorageError.inaccessible },
            writeData: { _ in throw StorageError.inaccessible }
        )
        let malformed = TrustedAppSchemeStore(
            readData: { Data("not a scheme list".utf8) },
            writeData: { _ in }
        )

        #expect(inaccessible.load().isEmpty)
        #expect(malformed.load().isEmpty)
    }

    @Test
    func approvalRequiresSuccessfulWrite() {
        let unavailable = TrustedAppSchemeStore(
            readData: { nil },
            writeData: { _ in throw StorageError.inaccessible }
        )
        let existing: Set = ["editor"]
        #expect(throws: StorageError.self) {
            try unavailable.approving("vscode", in: existing)
        }
        #expect(existing == ["editor"])
    }

    @Test
    func emptyAndAlreadyApprovedSchemesDoNotWrite() throws {
        let store = TrustedAppSchemeStore(
            readData: { nil },
            writeData: { _ in throw StorageError.inaccessible }
        )
        let existing: Set = ["editor"]
        #expect(try store.approving("", in: existing) == existing)
        #expect(try store.approving("EDITOR", in: existing) == existing)
    }

    @MainActor
    @Test
    func nonpersistentAppStateHasIndependentApprovals() {
        let first = AppState(persistent: false)
        first.trustAppScheme("VSCode")
        #expect(first.trustedAppSchemes == ["vscode"])
        #expect(AppState(persistent: false).trustedAppSchemes.isEmpty)
    }
}
