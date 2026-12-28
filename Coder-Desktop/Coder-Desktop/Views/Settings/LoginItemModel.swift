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
    static let shared = LoginItemModel { request in
        let service = SMAppService.mainApp
        switch request {
        case .read: break
        case .setEnabled(true): try service.register()
        case .setEnabled(false): try service.unregister()
        }
        return service.status
    }

    @Published private(set) var status: SMAppService.Status?
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    private let service: @Sendable (Request) throws -> SMAppService.Status

    init(service: @escaping @Sendable (Request) throws -> SMAppService.Status) {
        self.service = service
    }

    func perform(_ request: Request) {
        guard !busy else { return }
        busy = true
        message = nil

        // Even reading status makes a synchronous XPC call that can block indefinitely.
        // Keep it off both the UI thread and Swift's cooperative executor.
        DispatchQueue.global(qos: .utility).async { [service] in
            let result = Result { try service(request) }
            Task { @MainActor in self.finish(result) }
        }
    }

    private func finish(_ result: Result<SMAppService.Status, Error>) {
        busy = false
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
