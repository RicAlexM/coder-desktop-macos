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
        if fork.count == 1, let service = fork.first,
           service.name.range(of: #"^Coder [0-9]+$"#, options: .regularExpression) != nil,
           !retained.contains(where: { $0.name == "Coder" })
        {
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
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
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
        var records: [VPNService] = []
        var byID: [String: SCNetworkService] = [:]
        for service in services {
            guard let id = SCNetworkServiceGetServiceID(service) as String? else { continue }
            let name = SCNetworkServiceGetName(service) as String? ?? ""
            let provider = vpnProvider(service)
            var disconnected = false
            if provider == VPNService.upstreamProvider || provider == VPNService.forkProvider,
               let connection = SCNetworkConnectionCreateWithServiceID(nil, id as CFString, nil, nil)
            {
                disconnected = SCNetworkConnectionGetStatus(connection) == .disconnected
            }
            records.append(VPNService(id: id, provider: provider, name: name, disconnected: disconnected))
            byID[id] = service
        }

        let plan = try VPNMigrationPlan.make(services: records)
        guard !plan.remove.isEmpty || plan.rename != nil else { return }
        for id in plan.remove {
            guard let service = byID[id], vpnProvider(service) == VPNService.upstreamProvider,
                  SCNetworkServiceRemove(service)
            else {
                throw VPNMigrationError("Could not remove the original Coder VPN.")
            }
        }
        if let id = plan.rename {
            guard let service = byID[id], vpnProvider(service) == VPNService.forkProvider,
                  SCNetworkServiceSetName(service, "Coder" as CFString)
            else {
                throw VPNMigrationError("Could not rename the replacement Coder VPN.")
            }
        }

        guard SCPreferencesCommitChanges(preferences), SCPreferencesApplyChanges(preferences) else {
            throw VPNMigrationError("Could not apply Coder VPN service changes.")
        }
        SCPreferencesSynchronize(preferences)
        guard let updated = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService],
              !updated.contains(where: { vpnProvider($0) == VPNService.upstreamProvider }),
              plan.rename.map({ id in
                  updated.contains { service in
                      SCNetworkServiceGetServiceID(service) as String? == id &&
                          vpnProvider(service) == VPNService.forkProvider &&
                          SCNetworkServiceGetName(service) as String? == "Coder"
                  }
              }) ?? true
        else {
            throw VPNMigrationError("macOS did not confirm the requested VPN service changes.")
        }
        print("Coder VPN migration: removed \(plan.remove.count) upstream service(s); renamed replacement: \(plan.rename != nil).")
    }

    // For a NetworkExtension VPN, SystemConfiguration exposes the provider's
    // app bundle identifier as the child interface type.
    static func vpnProvider(_ service: SCNetworkService) -> String? {
        guard let interface = SCNetworkServiceGetInterface(service),
              SCNetworkInterfaceGetInterfaceType(interface) as String? == "VPN",
              let provider = SCNetworkInterfaceGetInterface(interface)
        else { return nil }
        return SCNetworkInterfaceGetInterfaceType(provider) as String?
    }
}
#endif
