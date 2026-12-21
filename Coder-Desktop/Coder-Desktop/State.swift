import CoderSDK
import Foundation
import KeychainAccess
import NetworkExtension
import os
import SwiftUI
import VPNLib

@MainActor
class AppState: ObservableObject {
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier!, category: "AppState")
    let appId = Bundle.main.bundleIdentifier!

    let dangerousDisableCoderSignatureValidation: Bool

    /// Stored in UserDefaults
    @Published private(set) var hasSession: Bool {
        didSet {
            guard persistent else { return }
            UserDefaults.standard.set(hasSession, forKey: Keys.hasSession)
        }
    }

    @Published private(set) var baseAccessURL: URL? {
        didSet {
            guard persistent else { return }
            UserDefaults.standard.set(baseAccessURL, forKey: Keys.baseAccessURL)
        }
    }

    @Published private(set) var hostnameSuffix: String = defaultHostnameSuffix

    static let defaultHostnameSuffix: String = "coder"

    /// Stored in Keychain
    @Published private(set) var sessionToken: String? {
        didSet {
            guard persistent else { return }
            keychainSet(sessionToken, for: Keys.sessionToken)
        }
    }

    var client: Client?

    @Published private(set) var workspaceStartRequests: Set<UUID> = []

    func startWorkspace(_ id: UUID) async throws(SDKError) -> WorkspaceBuild? {
        guard let client, workspaceStartRequests.insert(id).inserted else { return nil }
        defer { workspaceStartRequests.remove(id) }
        return try await client.startWorkspace(id)
    }

    @Published var useLiteralHeaders: Bool = UserDefaults.standard.bool(forKey: Keys.useLiteralHeaders) {
        didSet {
            refreshClientHeaders()
            reconfigure()
            guard persistent else { return }
            UserDefaults.standard.set(useLiteralHeaders, forKey: Keys.useLiteralHeaders)
        }
    }

    @Published var literalHeaders: [LiteralHeader] {
        didSet {
            refreshClientHeaders()
            reconfigure()
            guard persistent else { return }
            try? UserDefaults.standard.set(JSONEncoder().encode(literalHeaders), forKey: Keys.literalHeaders)
        }
    }

    /// Defaults to `true`
    @Published var stopVPNOnQuit: Bool = UserDefaults.standard.optionalBool(forKey: Keys.stopVPNOnQuit) ?? true {
        didSet {
            guard persistent else { return }
            UserDefaults.standard.set(stopVPNOnQuit, forKey: Keys.stopVPNOnQuit)
        }
    }

    @Published var startVPNOnLaunch: Bool = UserDefaults.standard.bool(forKey: Keys.startVPNOnLaunch) {
        didSet {
            guard persistent else { return }
            UserDefaults.standard.set(startVPNOnLaunch, forKey: Keys.startVPNOnLaunch)
        }
    }

    @Published var skipHiddenIconAlert: Bool = UserDefaults.standard.bool(forKey: Keys.skipHiddenIconAlert) {
        didSet {
            guard persistent else { return }
            UserDefaults.standard.set(skipHiddenIconAlert, forKey: Keys.skipHiddenIconAlert)
        }
    }

    /// Lowercase schemes explicitly approved by the user and stored in the Keychain.
    @Published private(set) var trustedAppSchemes: Set<String>

    func trustAppScheme(_ scheme: String) {
        do {
            trustedAppSchemes = try trustedAppSchemeStore.approving(scheme, in: trustedAppSchemes)
        } catch {
            logger.error("Failed to save app link approval to the Keychain.")
        }
    }

    @Published var exclusionPreferences: ExclusionPreferences {
        didSet {
            guard persistent, let encoded = try? JSONEncoder().encode(exclusionPreferences) else { return }
            UserDefaults.standard.set(encoded, forKey: Keys.exclusionPreferences)
        }
    }

    func tunnelProviderProtocol() -> NETunnelProviderProtocol? {
        if !hasSession { return nil }
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = "\(appId).VPN"
        // HACK: We can't write to the system keychain, and the user keychain
        // isn't accessible, so we'll use providerConfiguration, which is over XPC.
        proto.providerConfiguration = ["token": sessionToken!]
        VPNProfileMigration.markReleaseProfile(proto, released: VPNProfileMigration.isReleaseBuild)
        if useLiteralHeaders, let headers = try? JSONEncoder().encode(literalHeaders) {
            proto.providerConfiguration?["literalHeaders"] = headers
        }
        // swiftlint:disable:next line_length
        proto.providerConfiguration?["dangerousDisableCoderSignatureValidation"] = dangerousDisableCoderSignatureValidation
        proto.serverAddress = baseAccessURL!.absoluteString
        return proto
    }

    private let keychain: Keychain
    private let trustedAppSchemeStore: TrustedAppSchemeStore
    private let persistent: Bool

    private let onChange: ((NETunnelProviderProtocol?) -> Void)?

    private func refreshClientHeaders() {
        guard let baseAccessURL, let sessionToken, hasSession else { return }
        client = Client(url: baseAccessURL, token: sessionToken,
                        headers: useLiteralHeaders ? literalHeaders.map { $0.toSDKHeader() } : [])
        Task { await refreshDeploymentConfig() }
    }

    /// reconfigure must be called when any property used to configure the VPN changes
    func reconfigure() {
        if let onChange { onChange(tunnelProviderProtocol()) }
    }

    init(onChange: ((NETunnelProviderProtocol?) -> Void)? = nil,
         persistent: Bool = true)
    {
        self.persistent = persistent
        self.onChange = onChange
        dangerousDisableCoderSignatureValidation = persistent
            ? UserDefaults.standard.bool(forKey: Keys.dangerousDisableCoderSignatureValidation)
            : false
        let keychain = Keychain(service: Bundle.main.bundleIdentifier!)
        self.keychain = keychain
        let trustStore = persistent
            ? TrustedAppSchemeStore(keychain: keychain, key: Keys.trustedAppSchemes)
            : TrustedAppSchemeStore(readData: { nil }, writeData: { _ in })
        trustedAppSchemeStore = trustStore
        _trustedAppSchemes = Published(initialValue: trustStore.load())
        if persistent {
            // Re-confirm preferences from older versions instead of trusting an editable allowlist.
            UserDefaults.standard.removeObject(forKey: Keys.trustedAppSchemes)
        }
        _exclusionPreferences = Published(initialValue: persistent ? UserDefaults.standard.data(
            forKey: Keys.exclusionPreferences
        ).flatMap { try? JSONDecoder().decode(ExclusionPreferences.self, from: $0) } ?? .init() : .init())
        _hasSession = Published(initialValue: persistent ? UserDefaults.standard.bool(forKey: Keys.hasSession) : false)
        _baseAccessURL = Published(
            initialValue: persistent ? UserDefaults.standard.url(forKey: Keys.baseAccessURL) : nil
        )
        _literalHeaders = Published(
            initialValue: persistent ? UserDefaults.standard.data(
                forKey: Keys.literalHeaders
            ).flatMap { try? JSONDecoder().decode([LiteralHeader].self, from: $0) } ?? [] : []
        )
        if hasSession {
            _sessionToken = Published(initialValue: keychainGet(for: Keys.sessionToken))
            if sessionToken == nil || sessionToken!.isEmpty == true {
                clearSession()
                return
            }
            client = Client(
                url: baseAccessURL!,
                token: sessionToken!,
                headers: useLiteralHeaders ? literalHeaders.map { $0.toSDKHeader() } : []
            )
            Task {
                await handleTokenExpiry()
                await refreshDeploymentConfig()
            }
        }
    }

    /// Preserve existing fork choices and use the original app's preferences
    /// when a replacement has never been configured. Login credentials and
    /// trusted application links remain in their respective protected Keychains.
    static func migrateOriginalPreferencesIfNeeded() {
        guard Bundle.main.object(forInfoDictionaryKey: "MigrateLegacyForkSyncState") as? Bool == true else { return }
        let defaults = UserDefaults.standard
        let marker = "MigratedOriginalCoderDesktopPreferences"
        guard !defaults.bool(forKey: marker) else { return }
        let original = defaults.persistentDomain(forName: "com.coder.Coder-Desktop") ?? [:]
        for key in [Keys.baseAccessURL, Keys.useLiteralHeaders, Keys.literalHeaders,
                    Keys.stopVPNOnQuit, Keys.startVPNOnLaunch, Keys.skipHiddenIconAlert]
        {
            if defaults.object(forKey: key) == nil, let value = original[key] {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: marker)
    }

    func login(baseAccessURL: URL, sessionToken: String) {
        hasSession = true
        self.baseAccessURL = baseAccessURL
        self.sessionToken = sessionToken
        client = Client(
            url: baseAccessURL,
            token: sessionToken,
            headers: useLiteralHeaders ? literalHeaders.map { $0.toSDKHeader() } : []
        )
        Task { await refreshDeploymentConfig() }
        reconfigure()
    }

    func handleTokenExpiry() async {
        guard hasSession, let client, let token = sessionToken, let deployment = baseAccessURL else { return }
        do {
            _ = try await client.user("me")
        } catch let SDKError.api(error) {
            if error.statusCode == 401, sessionToken == token, baseAccessURL == deployment {
                clearSession()
            }
        } catch {
            logger.error("failed to check token validity: \(error)")
        }
    }

    /// The deployment's access URL from build info. Not saved, since an admin
    /// can change it.
    @Published var dashboardURL: URL?

    private var refreshTask: Task<String?, Never>?
    func refreshDeploymentConfig() async {
        // Client is non-nil if there's a sesssion
        if hasSession, let client {
            refreshTask?.cancel()

            refreshTask = Task {
                try? await retry(floor: .milliseconds(100), ceil: .seconds(10)) {
                    do {
                        let config = try await client.agentConnectionInfoGeneric()
                        return config.hostname_suffix
                    } catch {
                        logger.error("failed to get agent connection info (retrying): \(error)")
                        throw error
                    }
                }
            }

            hostnameSuffix = await refreshTask?.value ?? Self.defaultHostnameSuffix
            do {
                dashboardURL = try await client.buildInfo().dashboard_url
            } catch {
                logger.error("failed to get build info: \(error)")
            }
        }
    }

    func clearSession() {
        hasSession = false
        sessionToken = nil
        dashboardURL = nil
        refreshTask?.cancel()
        client = nil
        reconfigure()
    }

    private func keychainGet(for key: String) -> String? {
        guard persistent else { return nil }
        return try? keychain.getString(key)
    }

    private func keychainSet(_ value: String?, for key: String) {
        guard persistent else { return }
        if let value {
            try? keychain.set(value, key: key)
        } else {
            try? keychain.remove(key)
        }
    }

    enum Keys {
        static let hasSession = "hasSession"
        static let baseAccessURL = "baseAccessURL"
        static let sessionToken = "sessionToken"

        static let useLiteralHeaders = "UseLiteralHeaders"
        static let literalHeaders = "LiteralHeaders"
        static let stopVPNOnQuit = "StopVPNOnQuit"
        static let startVPNOnLaunch = "StartVPNOnLaunch"

        static let dangerousDisableCoderSignatureValidation = "DangerousDisableCoderSignatureValidation"
        static let skipHiddenIconAlert = "SkipHiddenIconAlert"
        static let trustedAppSchemes = "TrustedAppSchemes"
        static let exclusionPreferences = "MutagenExclusionPreferences"
    }
}

struct LiteralHeader: Hashable, Identifiable, Equatable, Codable {
    var name: String
    var value: String
    var id: String {
        "\(name):\(value)"
    }
}

extension LiteralHeader {
    func toSDKHeader() -> HTTPHeader {
        .init(name: name, value: value)
    }
}

extension UserDefaults {
    /// Unlike the exisitng `bool(forKey:)` method which returns `false` for both
    /// missing values this method can return `nil`.
    func optionalBool(forKey key: String) -> Bool? {
        guard object(forKey: key) != nil else {
            return nil
        }
        return bool(forKey: key)
    }
}
