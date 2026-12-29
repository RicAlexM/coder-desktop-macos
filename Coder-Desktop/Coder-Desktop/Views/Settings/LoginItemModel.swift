import Combine
import Foundation
import ServiceManagement

@MainActor
final class LoginItemModel: ObservableObject {
    enum Request: Sendable, Equatable {
        case read
        case setEnabled(Bool)
    }

    /// Keep one request in flight even if Settings is closed and reopened.
    static let shared = LoginItemModel(agent: .current) { request in
        let service = SMAppService.mainApp
        switch request {
        case .read: break
        case .setEnabled(true): try service.register()
        case .setEnabled(false): try service.unregister()
        }
        return service.status
    }

    @Published private(set) var status: SMAppService.Status?
    enum Activity: Equatable {
        case idle, waiting, delayed
    }

    @Published private(set) var activity: Activity = .idle
    var busy: Bool { activity != .idle }
    @Published private(set) var message: String?
    @Published private(set) var agentEnabled = false
    @Published private(set) var agentError: String?
    @Published private(set) var offersAgent = false
    private let service: @Sendable (Request) throws -> SMAppService.Status
    private let agent: LoginAgent?
    private let timeout: Duration
    private var deadline: Task<Void, Never>?

    init(
        timeout: Duration = .seconds(5), agent: LoginAgent? = nil,
        service: @escaping @Sendable (Request) throws -> SMAppService.Status
    ) {
        self.agent = agent
        self.timeout = timeout
        self.service = service
    }

    func setAgentEnabled(_ enabled: Bool) {
        guard let agent, offersAgent || agentEnabled else { return }
        do {
            try agent.setEnabled(enabled)
            agentEnabled = try agent.isConfigured()
            agentError = nil
        } catch {
            agentError = error.localizedDescription
        }
    }

    func perform(_ request: Request) {
        if request == .read, let agent {
            do {
                agentEnabled = try agent.isConfigured()
                agentError = nil
            } catch {
                agentError = error.localizedDescription
            }
        }
        guard !agentEnabled, !busy else { return }
        offersAgent = false
        activity = .waiting
        message = nil
        // The synchronous request cannot be cancelled. Keep accepting its reply
        // and prevent duplicate registrations or blocked workers on reopen.
        deadline = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self, !Task.isCancelled else { return }
            activity = .delayed
            offersAgent = request == .read && (status == nil || status == .notRegistered)
                && agent != nil && agentError == nil
            status = nil
            message = switch request {
            case .read:
                "macOS is taking longer than expected to check this setting."
            case .setEnabled:
                "macOS is still processing the change. Check Login Items before trying again."
            }
        }

        // Even reading status makes a synchronous XPC call that can block indefinitely.
        // Keep it off both the UI thread and Swift's cooperative executor.
        DispatchQueue.global(qos: .utility).async { [service] in
            let result = Result { try service(request) }
            Task { @MainActor in self.finish(result) }
        }
    }

    private func finish(_ result: Result<SMAppService.Status, Error>) {
        deadline?.cancel()
        deadline = nil
        activity = .idle
        offersAgent = false
        message = nil
        switch result {
        case let .success(value):
            status = value
            if value == .requiresApproval {
                message = "Allow Coder Desktop in System Settings → General → Login Items & Extensions."
            } else if value == .notFound {
                status = nil
                message = "macOS could not find the login item."
            }
        case let .failure(error):
            status = nil
            message = error.localizedDescription
        }
    }
}
