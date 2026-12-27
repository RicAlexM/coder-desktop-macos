import Foundation
import Testing
@testable import VPNLib

@MainActor
struct WorkspaceHostKeyTests {
    private let host = "fixture.coder"
    private let unknown = WorkspaceSSHFailure(reason: """
    No RSA host key is known for fixture.coder and you have requested strict checking.
    Host key verification failed.
    """)

    @Test
    func acceptsOnlyTheExpectedHostAndFingerprintPrompt() {
        let fingerprint = "SHA256:LcpFSVleZw04VH9JYiEjzNOX8/TeMgzxQLac8t4JcYU"
        let prompt = """
        The authenticity of host 'fixture.coder (<no hostip for proxy command>)' can't be established.
        RSA key fingerprint is: \(fingerprint)
        This key is not known by any other names.
        Are you sure you want to continue connecting (yes/no/[fingerprint])?
        """
        let older = prompt.replacingOccurrences(of: "is: ", with: "is ")
            .replacingOccurrences(of: fingerprint, with: fingerprint + ".")
        #expect(WorkspaceHostKey.fingerprint(prompt: prompt + " ", host: host) == fingerprint)
        #expect(WorkspaceHostKey.fingerprint(prompt: older, host: host) == fingerprint)
        #expect(WorkspaceHostKey.fingerprint(prompt: prompt, host: "other.coder") == nil)
        #expect(WorkspaceHostKey.fingerprint(prompt: "Enter passphrase:", host: host) == nil)
        #expect(WorkspaceHostKey.fingerprint(prompt: prompt + " Password:", host: host) == nil)
        let invalid = prompt.replacingOccurrences(of: fingerprint, with: "SHA256:invalid")
        #expect(WorkspaceHostKey.fingerprint(prompt: invalid, host: host) == nil)
    }

    @Test
    func knownHostNeedsNoPrompt() async throws {
        let result = try await WorkspaceHostKey.inspect(host: host) {
            GitMetadataPreflight.empty
        } enroll: {
            Issue.record("Known host prompted again")
        }
        #expect(result.id == GitMetadataPreflight.empty.id)
    }

    @Test
    func unknownHostRequiresApprovalAndFreshStrictCheck() async throws {
        var calls: [String] = []
        let result = try await WorkspaceHostKey.inspect(host: host) {
            calls.append("check")
            if calls.count == 1 { throw unknown }
            return .empty
        } enroll: {
            calls.append("approve")
        }
        #expect(calls == ["check", "approve", "check"])
        #expect(result.id == GitMetadataPreflight.empty.id)
    }

    @Test
    func changedKeyOrOtherHostNeverPrompts() async {
        let changed = WorkspaceSSHFailure(reason: "REMOTE HOST IDENTIFICATION HAS CHANGED!")
        for (target, failure) in [(host, changed), ("other.coder", unknown)] {
            do {
                _ = try await WorkspaceHostKey.inspect(host: target) {
                    throw failure
                } enroll: {
                    Issue.record("Unexpected host enrollment")
                }
                Issue.record("Expected verification failure")
            } catch {
                #expect(error.localizedDescription == failure.reason)
            }
        }
    }

    @Test
    func declinedKeyStopsBeforeRetryAndMissingPinFailsAfterOneRetry() async {
        for declined in [true, false] {
            var checks = 0, approvals = 0
            do {
                _ = try await WorkspaceHostKey.inspect(host: host) {
                    checks += 1
                    throw unknown
                } enroll: {
                    approvals += 1
                    if declined { throw WorkspaceSSHFailure(reason: "Declined") }
                }
                Issue.record("Unexpected metadata success")
            } catch {
                #expect(error.localizedDescription == (declined ? "Declined" : unknown.reason))
            }
            #expect(checks == (declined ? 1 : 2))
            #expect(approvals == 1)
        }
    }
}
