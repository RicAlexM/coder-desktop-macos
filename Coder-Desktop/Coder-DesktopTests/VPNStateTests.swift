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
                    try view.find(text: "Connecting to Coder…")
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
                _ = try view.find(text: "Connecting to Coder…")
            }
        }
    }

    @Test
    func connectingState() async throws {
        defer { state.clearSession() }
        vpn.state = .connecting

        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                _ = try view.find(text: "Connecting to Coder…")
            }
        }
    }

    @Test
    func disconnectingState() async throws {
        defer { state.clearSession() }
        vpn.state = .disconnecting

        try await ViewHosting.host(view) {
            try await sut.inspection.inspect { view in
                _ = try view.find(ViewType.ProgressView.self)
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
