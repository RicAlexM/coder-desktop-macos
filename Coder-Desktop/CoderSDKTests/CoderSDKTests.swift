@testable import CoderSDK
import Foundation
import Mocker
import Testing

@Suite(.timeLimit(.minutes(1)))
struct CoderSDKTests {
    @Test
    func user() async throws {
        let user = User(
            id: UUID(),
            username: "johndoe"
        )

        let url = try #require(URL(string: "https://example.com"))
        let token = "fake-token"
        let client = Client(url: url, token: token, headers: [.init(name: "X-Test-Header", value: "foo")])
        var mock = try Mock(
            url: url.appending(path: "api/v2/users/johndoe"),
            contentType: .json,
            statusCode: 200,
            data: [.get: CoderSDK.encoder.encode(user)]
        )
        var correctHeaders = false
        mock.onRequestHandler = OnRequestHandler { req in
            correctHeaders = req.value(forHTTPHeaderField: Headers.sessionToken) == token &&
                req.value(forHTTPHeaderField: "X-Test-Header") == "foo"
        }
        mock.register()

        let retUser = try await client.user(user.username)
        #expect(user == retUser)
        #expect(correctHeaders)
    }

    @Test
    func buildInfo() async throws {
        let buildInfo = BuildInfoResponse(
            version: "v2.18.2-devel+630fd7c0a"
        )

        let url = try #require(URL(string: "https://example.com"))
        let client = Client(url: url)
        try Mock(
            url: url.appending(path: "api/v2/buildinfo"),
            contentType: .json,
            statusCode: 200,
            data: [.get: CoderSDK.encoder.encode(buildInfo)]
        ).register()

        let retBuildInfo = try await client.buildInfo()
        #expect(buildInfo == retBuildInfo)
        #expect(retBuildInfo.semver == "2.18.2")
    }

    @Test
    func startsStoppedWorkspace() async throws {
        let id = UUID()
        let url = try #require(URL(string: "https://example.com"))
        let workspace = Workspace(id: id, name: "stopped", latest_build: .init(
            id: UUID(), resources: [], status: "stopped", transition: "stop"
        ))
        let buildID = UUID()
        let response = Data(#"{"id":"\#(buildID.uuidString)","status":"pending","transition":"start"}"#.utf8)
        let workspaceURL = url.appending(path: "api/v2/workspaces/\(id.uuidString)")
        try Mock(url: workspaceURL, contentType: .json, statusCode: 200,
                 data: [.get: CoderSDK.encoder.encode(workspace)]).register()
        var start = Mock(url: workspaceURL.appending(path: "builds"), contentType: .json, statusCode: 201,
                         data: [.post: response])
        start.onRequestHandler = OnRequestHandler { request in
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: Headers.sessionToken) == "fake-token")
        }
        start.register()

        let created = try await Client(url: url, token: "fake-token").startWorkspace(id)
        #expect(created.id == buildID)
        #expect(created.status == "pending")
        #expect(created.resources.isEmpty)
        let body = try JSONSerialization.jsonObject(with: CoderSDK.encoder.encode(WorkspaceStartRequest()))
        #expect(body as? [String: String] == ["transition": "start"])
    }

    @Test(arguments: ["pending", "starting", "running", "stopping", "deleting", "failed"])
    func doesNotStartWorkspaceDuringOtherLifecycleStates(status: String) async throws {
        let id = UUID()
        let url = try #require(URL(string: "https://example.com"))
        let build = WorkspaceBuild(id: UUID(), resources: [], status: status)
        let workspace = Workspace(id: id, name: "busy", latest_build: build)
        try Mock(url: url.appending(path: "api/v2/workspaces/\(id.uuidString)"), contentType: .json,
                 statusCode: 200, data: [.get: CoderSDK.encoder.encode(workspace)]).register()

        let result = try await Client(url: url).startWorkspace(id)
        #expect(result.id == build.id)
        #expect(result.status == status)
    }
}
