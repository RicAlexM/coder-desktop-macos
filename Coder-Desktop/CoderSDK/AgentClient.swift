public final class AgentClient: Sendable {
    public typealias DirectoryRequest = @Sendable (LSRequest) async throws(SDKError) -> LSResponse
    let agentURL: URL
    let directoryRequest: DirectoryRequest?

    public init(agentHost: String, directoryRequest: DirectoryRequest? = nil) {
        agentURL = URL(string: "http://\(agentHost):4")!
        self.directoryRequest = directoryRequest
    }

    func request(
        _ path: String,
        method: HTTPMethod
    ) async throws(SDKError) -> HTTPResponse {
        try await CoderSDK.request(baseURL: agentURL, path: path, method: method)
    }

    func request(
        _ path: String,
        method: HTTPMethod,
        body: some Encodable & Sendable
    ) async throws(SDKError) -> HTTPResponse {
        try await CoderSDK.request(baseURL: agentURL, path: path, method: method, body: body)
    }
}
