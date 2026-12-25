import Foundation
import Testing
import ArgusCore

/// A folder holding a stand-in `corp-proxy`, which records how it was called and runs the rest, and maybe a stand-in `curl`.
fileprivate struct Wrapper {
    let box: TestSandbox

    init(curl: String? = nil) throws {
        box = try TestSandbox(security: ScriptedSecurity([.timedOut]))
        try script("corp-proxy", "echo \"$REGION|$*\" >> '\(box.root.path)/calls'\nexec \"$@\"")
        if let curl { try script("curl", "cat > '\(box.root.path)/config'\n\(curl)") }
    }

    private func script(_ name: String, _ body: String) throws {
        try box.write("bin/\(name)", "#!/bin/sh\n\(body)\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: box.root.appending(path: "bin/\(name)").path)
    }

    func http(_ stub: TestHTTPStub, _ command: String?) -> HTTPClient {
        HTTPClient(session: stub.session, route: CommandRoute(environment: ["PATH": "\(box.root.path)/bin:/usr/bin:/bin"]) { [box] in
            _ = box   // the folder lives as long as the client
            return command
        })
    }

    func text(_ path: String) -> String? { box.read(path).map { String(decoding: $0, as: UTF8.self) } }
}

@Suite struct CommandRouteTests {
    private func fetch(_ http: HTTPClient) async -> FetchResult {
        await AllowanceFetcher(http: http, version: "1", now: { Date(timeIntervalSince1970: 1_790_000_000) })
            .fetch(.claude, accountKey: "k", accessToken: "secret-token", accountID: nil)
    }

    @Test func `REQ/F04-AC-4.c27 a set command wraps curl, its environment goes first, and the token stays off the command line`() async throws {
        let stub = TestHTTPStub(okReply)
        let wrapper = try Wrapper(curl: #"printf '%s\n200\n' '{"five_hour":{"utilization":10}}'"#)
        guard case .reading(let reading) = await fetch(wrapper.http(stub, " REGION=eu  corp-proxy ")) else { Issue.record("no reading"); return }
        #expect(reading.groups.first?.fiveHour?.used == 10)
        #expect(wrapper.text("calls") == "eu|curl --config -\n")
        let config = try #require(wrapper.text("config"))
        #expect(config.contains(#"url = "https://api.anthropic.com/api/oauth/usage""#))
        #expect(config.contains(#"header = "Authorization: Bearer secret-token""#))
        #expect(stub.requests.isEmpty)
    }

    @Test func `REQ/F04-AC-4.c27 with no command, requests go directly as before`() async throws {
        for command in [nil, "", "  "] {
            let stub = TestHTTPStub(okReply)
            let wrapper = try Wrapper(curl: "exit 1")
            guard case .reading = await fetch(wrapper.http(stub, command)) else { Issue.record("no reading"); return }
            #expect(stub.requests.count == 1 && wrapper.text("calls") == nil)
        }
    }

    @Test func `REQ/F04-AC-4.c27 a command that fails is reported and never falls back to a direct request`() async throws {
        let stub = TestHTTPStub(okReply)
        #expect(await fetch(try Wrapper(curl: "exit 0").http(stub, "no-such-proxy")) == .failed("no-such-proxy not found; use its full path in Settings"))
        #expect(await fetch(try Wrapper(curl: "exit 7").http(stub, "corp-proxy")) == .failed("corp-proxy curl exited with status 7"))
        #expect(await fetch(try Wrapper(curl: "exit 28").http(stub, "corp-proxy")) == .failed("timed out"))
        #expect(await fetch(try Wrapper(curl: "echo blocked").http(stub, "corp-proxy")) == .failed("unexpected output from corp-proxy"))
        #expect(await fetch(try Wrapper(curl: #"printf '{}\n429\n120'"#).http(stub, "corp-proxy")) == .rateLimited(retryAfter: 120, message: nil))
        #expect(stub.requests.isEmpty)
    }
}
