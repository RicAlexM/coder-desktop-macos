import Foundation
import SystemConfiguration

struct VPNService {
    static let upstreamProvider = "com.coder.Coder-Desktop"
    static let forkProvider = "dev.ricalexm.coderdesktop"

    let id: String
    let provider: String?
    let name: String
    let disconnected: Bool
}

struct VPNMigrationPlan {
    let remove: [String]
    let rename: String?

    static func make(services: [VPNService]) throws -> Self {
        let upstream = services.filter { $0.provider == VPNService.upstreamProvider }
        guard upstream.allSatisfy(\.disconnected) else {
            throw VPNMigrationError("The original Coder VPN is still connected.")
        }

        let retained = services.filter { $0.provider != VPNService.upstreamProvider }
        let fork = retained.filter { $0.provider == VPNService.forkProvider }
        var rename: String?
        // Only correct the macOS-generated numeric suffix on our own profile,
        // and preserve a name already held by any unrelated service.
        let nameAvailable = !retained.contains { $0.name == "Coder" }
        let numberedProfile = fork.first { $0.name.range(of: #"^Coder [0-9]+$"#, options: .regularExpression) != nil }
        if fork.count == 1, nameAvailable, let service = numberedProfile {
            guard service.disconnected else {
                throw VPNMigrationError("The replacement Coder VPN is still connected.")
            }
            rename = service.id
        }
        return Self(remove: upstream.map(\.id), rename: rename)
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
            guard let preferences = SCPreferencesCreate(nil, "Coder Desktop VPN migration" as CFString, nil),
                  SCPreferencesLock(preferences, true)
            else {
                throw VPNMigrationError("Could not lock network preferences.")
            }
            defer { SCPreferencesUnlock(preferences) }
            SCPreferencesSynchronize(preferences)

            guard let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] else {
                throw VPNMigrationError("Could not load network services.")
            }
            let plan = try VPNMigrationPlan.make(services: services.compactMap(record))
            guard !plan.remove.isEmpty || plan.rename != nil else { return }
            try apply(plan, to: preferences)
            guard SCPreferencesCommitChanges(preferences), SCPreferencesApplyChanges(preferences) else {
                throw VPNMigrationError("Could not apply Coder VPN service changes.")
            }
            try verify(plan, in: preferences)
            print("Coder VPN migration: removed \(plan.remove.count) upstream service(s).")
            if plan.rename != nil {
                print("Coder VPN migration: renamed replacement to Coder.")
            }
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

        static func apply(_ plan: VPNMigrationPlan, to preferences: SCPreferences) throws {
            for id in plan.remove {
                guard let service = SCNetworkServiceCopy(preferences, id as CFString),
                      vpnProvider(service) == VPNService.upstreamProvider, isDisconnected(id),
                      SCNetworkServiceRemove(service)
                else {
                    throw VPNMigrationError("Could not remove the original Coder VPN.")
                }
            }
            if let id = plan.rename {
                guard let service = SCNetworkServiceCopy(preferences, id as CFString),
                      vpnProvider(service) == VPNService.forkProvider, isDisconnected(id),
                      SCNetworkServiceSetName(service, "Coder" as CFString)
                else {
                    throw VPNMigrationError("Could not rename the replacement Coder VPN.")
                }
            }
        }

        static func verify(_ plan: VPNMigrationPlan, in preferences: SCPreferences) throws {
            SCPreferencesSynchronize(preferences)
            guard let updated = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService],
                  !updated.contains(where: { vpnProvider($0) == VPNService.upstreamProvider })
            else {
                throw VPNMigrationError("macOS did not confirm removal of the original Coder VPN.")
            }
            if let id = plan.rename {
                guard let service = SCNetworkServiceCopy(preferences, id as CFString),
                      vpnProvider(service) == VPNService.forkProvider,
                      SCNetworkServiceGetName(service) as String? == "Coder"
                else {
                    throw VPNMigrationError("macOS did not confirm the replacement Coder VPN name.")
                }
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
