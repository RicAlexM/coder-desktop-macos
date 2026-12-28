@testable import Coder_Desktop
import Foundation
import ServiceManagement
import SwiftUI
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LoginItemModelTests {
    @Test
    func blockedServiceLeavesMainActorResponsiveAndCoalescesRequests() async {
        let gate = DispatchSemaphore(value: 0)
        let started = AsyncStream<Void>.makeStream()
        await confirmation("One lookup across repeated Settings opens") { lookup in
            let model = LoginItemModel { request in
                lookup()
                #expect(!Thread.isMainThread)
                #expect(request == .read)
                started.continuation.yield()
                #expect(gate.wait(timeout: .now() + 5) == .success)
                return .enabled
            }
            model.perform(.read)
            var iterator = started.stream.makeAsyncIterator()
            _ = await iterator.next()
            // SwiftUI must be able to lay out the login item while macOS is still blocked.
            let settings = NSHostingView(rootView: Form { LoginItemSection(loginItem: model) })
            #expect(settings.fittingSize.height > 0)
            #expect(model.busy)
            #expect(model.status == nil)
            model.perform(.read)
            model.perform(.setEnabled(false))
            gate.signal()
            #expect(await eventually(timeout: .seconds(3)) { @MainActor in !model.busy })
            #expect(model.status == .enabled)
        }
    }

    @Test(arguments: [LoginItemModel.Request.read, .setEnabled(true)])
    func stalledRequestOffersSystemSettingsAndRecoversOnLateReply(_ request: LoginItemModel.Request) async {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        await confirmation("Only one stalled request") { call in
            let model = LoginItemModel(timeout: .milliseconds(30)) { operation in
                call()
                #expect(operation == request)
                #expect(gate.wait(timeout: .now() + 5) == .success)
                return .enabled
            }
            model.perform(request)
            #expect(model.activity == .waiting)
            #expect(await eventually(timeout: .seconds(2)) { @MainActor in model.activity == .delayed })
            #expect(model.status == nil)
            #expect(model.message?.contains(request == .read ? "check" : "change") == true)
            let settings = NSHostingView(rootView: Form { LoginItemSection(loginItem: model) })
            #expect(settings.fittingSize.height > 0)
            model.perform(.read)
            gate.signal()
            #expect(await eventually(timeout: .seconds(2)) { @MainActor in model.activity == .idle })
            #expect(model.status == .enabled)
            #expect(model.message == nil)
        }
    }

    @Test
    func registrationUsesReportedStatusAndSurfacesApproval() async {
        let model = LoginItemModel { request in
            #expect(!Thread.isMainThread)
            switch request {
            case .read: return .enabled
            case .setEnabled(true): return .requiresApproval
            case .setEnabled(false): return .notRegistered
            }
        }
        model.perform(.setEnabled(true))
        #expect(await eventually(timeout: .seconds(3)) { @MainActor in !model.busy })
        #expect(model.status == .requiresApproval)
        #expect(model.message?.contains("System Settings") == true)
        model.perform(.read)
        #expect(await eventually(timeout: .seconds(3)) { @MainActor in !model.busy })
        #expect(model.status == .enabled)
        #expect(model.message == nil)
        model.perform(.setEnabled(false))
        #expect(await eventually(timeout: .seconds(3)) { @MainActor in !model.busy })
        #expect(model.status == .notRegistered)
    }

    @Test
    func failedRegistrationCanBeCheckedAgain() async {
        let model = LoginItemModel { request in
            if request == .read { return .notRegistered }
            throw CocoaError(.fileReadNoPermission)
        }
        model.perform(.setEnabled(true))
        #expect(await eventually(timeout: .seconds(3)) { @MainActor in !model.busy })
        #expect(model.status == nil)
        #expect(model.message != nil)
        model.perform(.read)
        #expect(await eventually(timeout: .seconds(3)) { @MainActor in !model.busy })
        #expect(model.status == .notRegistered)
        #expect(model.message == nil)
    }
}
