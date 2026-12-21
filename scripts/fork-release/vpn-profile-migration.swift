import Foundation
import SystemConfiguration

struct VPNService {
    static let upstreamProvider = "com.coder.Coder-Desktop"
    static let forkProvider = "dev.ricalexm.coderdesktop"

    let id: String
    let provider: String?
    let name: String
    let disconnected: Bool

    var isCoder: Bool {
        provider == Self.upstreamProvider || provider == Self.forkProvider
    }
}

struct VPNMigrationPlan {
    let remove: [String]

    static func make(services: [VPNService]) throws -> Self {
        let coder = services.filter(\.isCoder)
        guard coder.allSatisfy(\.disconnected) else {
            throw VPNMigrationError("A previous Coder VPN is still connected.")
        }
        return Self(remove: coder.map(\.id))
    }
}

struct VPNMigrationError: LocalizedError {
    let message: String
    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}

#if !VPN_MIGRATION_TESTS
    @main
    enum VPNProfileMigrationCommand {
        static func main() {
            do {
                try migrate()
            } catch {
                // The app and its existing profile remain usable if this optional
                // cleanup is unavailable. Never edit protected VPN preference files.
                FileHandle.standardError.write(Data("Coder VPN migration: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }

        static func migrate() throws {
            guard let preferences = SCPreferencesCreate(nil, "Coder Desktop VPN migration" as CFString, nil) else {
                throw VPNMigrationError("Could not load network preferences.")
            }
            // The installer retires the two exact Coder VPN providers. A fresh macOS VPN
            // profile can be created by choosing that mode in the updated application.
            if let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] {
                for service in services.compactMap(record) where service.isCoder && !service.disconnected {
                    try disconnect(service.id)
                }
            }
            guard SCPreferencesLock(preferences, true) else {
                throw VPNMigrationError("Could not lock network preferences.")
            }
            defer { SCPreferencesUnlock(preferences) }
            SCPreferencesSynchronize(preferences)

            guard let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] else {
                throw VPNMigrationError("Could not load network services.")
            }
            let plan = try VPNMigrationPlan.make(services: services.compactMap(record))
            guard !plan.remove.isEmpty else { return }
            try apply(plan, to: preferences)
            guard SCPreferencesCommitChanges(preferences), SCPreferencesApplyChanges(preferences) else {
                throw VPNMigrationError("Could not apply Coder VPN service changes.")
            }
            try verify(plan, in: preferences)
            print("Coder VPN migration: removed \(plan.remove.count) previous Coder service(s).")
        }

        static func record(_ service: SCNetworkService) -> VPNService? {
            guard let id = SCNetworkServiceGetServiceID(service) as String? else { return nil }
            let provider = vpnProvider(service)
            let name = SCNetworkServiceGetName(service) as String? ?? ""
            let isCoder = provider == VPNService.upstreamProvider || provider == VPNService.forkProvider
            let disconnected = isCoder && isDisconnected(id)
            return VPNService(id: id, provider: provider, name: name, disconnected: disconnected)
        }

        static func isDisconnected(_ id: String) -> Bool {
            guard let connection = SCNetworkConnectionCreateWithServiceID(nil, id as CFString, nil, nil)
            else { return false }
            return SCNetworkConnectionGetStatus(connection) == .disconnected
        }

        static func disconnect(_ id: String) throws {
            guard let connection = SCNetworkConnectionCreateWithServiceID(nil, id as CFString, nil, nil),
                  SCNetworkConnectionStop(connection, true)
            else {
                throw VPNMigrationError("Could not stop the previous Coder VPN.")
            }
            for _ in 0 ..< 40 {
                if isDisconnected(id) {
                    return
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
            throw VPNMigrationError("The previous Coder VPN did not disconnect.")
        }

        static func apply(_ plan: VPNMigrationPlan, to preferences: SCPreferences) throws {
            for id in plan.remove {
                guard let service = SCNetworkServiceCopy(preferences, id as CFString),
                      let record = record(service), record.isCoder, isDisconnected(id),
                      SCNetworkServiceRemove(service)
                else {
                    throw VPNMigrationError("Could not remove the previous Coder VPN.")
                }
            }
        }

        static func verify(_: VPNMigrationPlan, in preferences: SCPreferences) throws {
            SCPreferencesSynchronize(preferences)
            guard let updated = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService],
                  !updated.compactMap(record).contains(where: \.isCoder)
            else {
                throw VPNMigrationError("macOS did not confirm removal of the previous Coder VPNs.")
            }
        }

        /// For a NetworkExtension VPN, SystemConfiguration exposes the provider's
        /// app bundle identifier as the child interface type.
        static func vpnProvider(_ service: SCNetworkService) -> String? {
            guard let interface = SCNetworkServiceGetInterface(service),
                  SCNetworkInterfaceGetInterfaceType(interface) as String? == "VPN",
                  let provider = SCNetworkInterfaceGetInterface(interface)
            else { return nil }
            return SCNetworkInterfaceGetInterfaceType(provider) as String?
        }
    }
#endif
