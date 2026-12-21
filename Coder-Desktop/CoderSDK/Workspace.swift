public extension Client {
    func workspace(_ id: UUID) async throws(SDKError) -> Workspace {
        let res = try await request("/api/v2/workspaces/\(id.uuidString)", method: .get)
        guard res.resp.statusCode == 200 else {
            throw responseAsError(res)
        }
        return try decode(Workspace.self, from: res.data)
    }

    /// Start a stopped workspace using the deployment's existing template and parameter policy.
    /// Refresh the build first, since an offline agent does not imply a stopped workspace.
    func startWorkspace(_ id: UUID) async throws(SDKError) -> WorkspaceBuild {
        let current = try await workspace(id).latest_build
        guard current.status == "stopped" else { return current }

        let res = try await request("/api/v2/workspaces/\(id.uuidString)/builds", method: .post,
                                    body: WorkspaceStartRequest())
        guard res.resp.statusCode == 201 else { throw responseAsError(res) }
        return try decode(WorkspaceBuild.self, from: res.data)
    }
}

struct WorkspaceStartRequest: Encodable, Sendable {
    let transition = "start"
}

public struct Workspace: Codable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let latest_build: WorkspaceBuild

    public init(id: UUID, name: String, latest_build: WorkspaceBuild) {
        self.id = id
        self.name = name
        self.latest_build = latest_build
    }
}

public struct WorkspaceBuild: Codable, Identifiable, Sendable {
    public let id: UUID
    public let resources: [WorkspaceResource]
    public let status: String?
    public let transition: String?

    public init(id: UUID, resources: [WorkspaceResource], status: String? = nil, transition: String? = nil) {
        self.id = id
        self.resources = resources
        self.status = status
        self.transition = transition
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        resources = try container.decodeIfPresent([WorkspaceResource].self, forKey: .resources) ?? []
        status = try container.decodeIfPresent(String.self, forKey: .status)
        transition = try container.decodeIfPresent(String.self, forKey: .transition)
    }
}

public struct WorkspaceResource: Codable, Identifiable, Sendable {
    public let id: UUID
    public let agents: [WorkspaceAgent]? // `omitempty`

    public init(id: UUID, agents: [WorkspaceAgent]?) {
        self.id = id
        self.agents = agents
    }
}

public struct WorkspaceAgent: Codable, Identifiable, Sendable {
    public let id: UUID
    public let expanded_directory: String? // `omitempty`
    /// Set for sub-agents, such as dev containers.
    public let parent_id: UUID?
    public let apps: [WorkspaceApp]
    public let display_apps: [DisplayApp]

    public init(
        id: UUID,
        expanded_directory: String?,
        parent_id: UUID?,
        apps: [WorkspaceApp],
        display_apps: [DisplayApp]
    ) {
        self.id = id
        self.expanded_directory = expanded_directory
        self.parent_id = parent_id
        self.apps = apps
        self.display_apps = display_apps
    }
}

public struct WorkspaceApp: Codable, Identifiable, Sendable {
    public let id: UUID
    public var url: URL? // `omitempty`
    public let external: Bool
    public let slug: String
    public let display_name: String? // `omitempty`
    public let command: String? // `omitempty`
    public let icon: URL? // `omitempty`
    public let subdomain: Bool
    public let subdomain_name: String? // `omitempty`

    public init(
        id: UUID,
        url: URL?,
        external: Bool,
        slug: String,
        display_name: String,
        command: String?,
        icon: URL?,
        subdomain: Bool,
        subdomain_name: String?
    ) {
        self.id = id
        self.url = url
        self.external = external
        self.slug = slug
        self.display_name = display_name
        self.command = command
        self.icon = icon
        self.subdomain = subdomain
        self.subdomain_name = subdomain_name
    }
}

public enum DisplayApp: String, Codable, Sendable {
    case vscode
    case vscode_insiders
    case web_terminal
    case port_forwarding_helper
    case ssh_helper
}
