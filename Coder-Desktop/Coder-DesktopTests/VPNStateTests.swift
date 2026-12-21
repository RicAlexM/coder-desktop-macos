@testable import Coder_Desktop
import SwiftUI
import Testing
import ViewInspector

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct VPNStateTests {
    let vpn: MockVPNService
    let state: AppState
    let sut: VPNState<MockVPNService>
    let view: any View

    init() {
        vpn = MockVPNService()
        sut = VPNState<MockVPNService>()
        state = AppState(persistent: false)
        state.login(baseAccessURL: URL(string: "https://coder.example.com")!, sessionToken: "fake-token")
        view = sut.environmentObject(vpn).environmentObject(state)
    }

    @Test
    func disabledState() async throws {
        defer { state.clearSession() }
        vpn.state = .disabled

        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                #expect(throws: Never.self) {
                    try view.find(text: "Enable Coder Connect to see workspaces")
                }
            }
        }
    }

    @Test
    func configuringState() async throws {
        defer { state.clearSession() }
        vpn.state = .configuring

        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                _ = try view.find(text: "Configuring Coder VPN…")
                _ = try view.find(text: "Approve the macOS VPN permission if prompted. " +
                    "Check the Mac’s other displays if the prompt is missing.")
            }
        }
    }

    @Test
    func awaitingConsoleSessionState() async throws {
        defer { state.clearSession() }
        vpn.state = .failed(.networkExtensionError(.awaitingConsoleSession))

        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                _ = try view.find(text: "VPN approval is waiting for your active macOS login session.")
                _ = try view.find(button: "Retry VPN configuration")
            }
        }
    }

    @Test
    func connectingState() async throws {
        defer { state.clearSession() }
        vpn.state = .connecting

        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                _ = try view.find(text: "Starting Coder Connect...")
            }
        }
    }

    @Test
    func disconnectingState() async throws {
        defer { state.clearSession() }
        vpn.state = .disconnecting

        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                _ = try view.find(text: "Stopping Coder Connect...")
            }
        }
    }

    @Test
    func failedState() async throws {
        defer { state.clearSession() }
        let errMsg = "Internal error occured!"
        vpn.state = .failed(.internalError(errMsg))

        try await ViewHosting.host(view.environmentObject(vpn)) {
            try await sut.inspection.inspect { view in
                let text = try view.find(ViewType.Text.self)
                #expect(try text.string() == "Internal Error: \(errMsg)")
            }
        }
    }

    @Test
    func defaultState() async throws {
        defer { state.clearSession() }
        vpn.state = .connected

        try await ViewHosting.host(view.environmentObject(vpn)) {
            try await sut.inspection.inspect { view in
                #expect(throws: (any Error).self) {
                    _ = try view.find(ViewType.Text.self)
                }
            }
        }
    }
}
