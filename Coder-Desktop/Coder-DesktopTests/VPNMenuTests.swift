@testable import Coder_Desktop
import SwiftUI
import Testing
import ViewInspector

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct VPNMenuTests {
    let vpn: MockVPNService
    let fsd: MockFileSyncDaemon
    let state: AppState
    let sut: VPNMenu<MockVPNService, MockFileSyncDaemon>
    let view: any View

    init() {
        vpn = MockVPNService()
        state = AppState(persistent: false)
        sut = VPNMenu<MockVPNService, MockFileSyncDaemon>()
        fsd = MockFileSyncDaemon()
        view = sut.environmentObject(vpn).environmentObject(state).environmentObject(fsd)
    }

    @Test
    func signedOutShowsSignInWithoutConnectionToggle() async throws {
        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                #expect(throws: (any Error).self) { try view.find(ViewType.Toggle.self) }
                #expect(throws: Never.self) { try view.find(text: "Sign in to use Coder Desktop") }
                #expect(throws: Never.self) { try view.find(button: "Sign in") }
            }
        }
    }

    @Test
    func workspaceAndFileSyncAccessDoNotRequireSystemVPN() async throws {
        defer { state.clearSession() }
        try state.login(baseAccessURL: #require(URL(string: "https://coder.example.com")), sessionToken: "fake-token")
        vpn.state = .connected
        vpn.systemVPNState = .disabled
        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                #expect(throws: (any Error).self) { try view.find(ViewType.Toggle.self) }
                #expect(throws: Never.self) { try view.find(button: "File sync") }
                #expect(throws: Never.self) { try view.find(text: "Workspaces") }
                vpn.systemVPNState = .failed(.networkExtensionError(.unconfigured))
                #expect(throws: Never.self) { try view.find(button: "File sync") }
            }
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SystemVPNSectionTests {
    let vpn = MockVPNService()
    let state = AppState(persistent: false)
    let sut = SystemVPNSection<MockVPNService>()

    @Test
    func switchingVPNDoesNotDisconnectAccount() async throws {
        defer { state.clearSession() }
        try state.login(baseAccessURL: #require(URL(string: "https://coder.example.com")), sessionToken: "fake-token")
        vpn.state = .connected
        vpn.onSystemVPNStart = { vpn.systemVPNState = .connected }
        vpn.onSystemVPNStop = { vpn.systemVPNState = .disabled }
        let view = sut.environmentObject(vpn).environmentObject(state)
        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                let toggle = try view.find(ViewType.Toggle.self)
                #expect(try !toggle.isOn())
                await vpn.startSystemVPN()
                #expect(try toggle.isOn())
                #expect(vpn.state == .connected)
                await vpn.stopSystemVPN()
                #expect(try !toggle.isOn())
                #expect(vpn.state == .connected)
            }
        }
    }

    @Test
    func pendingVPNApprovalShowsTheRequestAndExplainsAutomaticRetry() async throws {
        defer { state.clearSession() }
        try state.login(baseAccessURL: #require(URL(string: "https://coder.example.com")), sessionToken: "fake-token")
        vpn.state = .connected
        vpn.systemVPNState = .failed(.networkExtensionError(.awaitingConsoleSession))
        try await ViewHosting.host(sut.environmentObject(vpn).environmentObject(state)) {
            try await sut.inspection.inspect { view in
                #expect(try view.find(ViewType.Toggle.self).isOn())
                _ = try view.find(
                    text: "Switch to this Mac login session to approve the VPN. Coder Desktop will retry automatically."
                )
                #expect(vpn.state == .connected)
            }
        }
    }
}
