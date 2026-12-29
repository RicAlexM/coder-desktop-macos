@testable import Coder_Desktop
import Foundation
import ServiceManagement
import Testing

@MainActor
struct LoginAgentTests {
    private let agent = LoginAgent(
        directory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
        application: URL(filePath: "/Applications/Coder Desktop.app")
    )

    @Test
    func stalledReadAllowsExplicitLoginAndRemovalAcrossReopens() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer {
            gate.signal()
            try? FileManager.default.removeItem(at: agent.directory)
        }
        let model = LoginItemModel(timeout: .milliseconds(30), agent: agent) { request in
            #expect(request == .read)
            #expect(gate.wait(timeout: .now() + 5) == .success)
            return .notRegistered
        }
        model.perform(.read)
        #expect(await eventually(timeout: .seconds(2)) { @MainActor in model.offersAgent })
        #expect(try !agent.isConfigured())
        model.setAgentEnabled(true)
        #expect(model.agentEnabled)
        let data = try Data(contentsOf: agent.file)
        let job = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(job["ProgramArguments"] as? [String] == ["/usr/bin/open", "-g", "-a", agent.application.path])
        #expect(job["LimitLoadToSessionType"] as? String == "Aqua")
        #expect(job["RunAtLoad"] as? Bool == true)
        #expect(job["KeepAlive"] == nil)
        gate.signal()
        #expect(await eventually(timeout: .seconds(2)) { @MainActor in !model.busy })
        #expect(model.agentEnabled)
        let reopened = LoginItemModel(agent: agent) { _ in
            Issue.record("Configured agent should work independently of the stalled service")
            return .notRegistered
        }
        reopened.perform(.read)
        #expect(reopened.agentEnabled)
        reopened.setAgentEnabled(false)
        #expect(!reopened.agentEnabled)
        #expect(!FileManager.default.fileExists(atPath: agent.file.path))
    }

    @Test
    func stalledWriteNeverAddsASecondRegistration() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let model = LoginItemModel(timeout: .milliseconds(30), agent: agent) { _ in
            _ = gate.wait(timeout: .now() + 5)
            return .enabled
        }
        model.perform(.setEnabled(true))
        #expect(await eventually(timeout: .seconds(2)) { @MainActor in model.activity == .delayed })
        #expect(!model.offersAgent)
        model.setAgentEnabled(true)
        #expect(try !agent.isConfigured())
        gate.signal()
        #expect(await eventually(timeout: .seconds(2)) { @MainActor in !model.busy })
        #expect(model.status == .enabled)
    }

    @Test
    func preservesUnrelatedFile() throws {
        try FileManager.default.createDirectory(at: agent.directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: agent.directory) }
        let other = Data("managed by someone else".utf8)
        try other.write(to: agent.file)
        for value in [true, false] {
            #expect(throws: (any Error).self) { try agent.setEnabled(value) }
            #expect(try Data(contentsOf: agent.file) == other)
        }
    }
}
