import Foundation
import Testing
import ArgusCore

/// A folder holding a stand-in `corp-proxy`, which records how it was called and runs the rest, and maybe a stand-in `curl`.
fileprivate struct Wrapper {
    let box: TestSandbox

    init(curl: String? = nil) throws {
        box = try TestSandbox(security: ScriptedSecurity([.timedOut]))
        try script("corp-proxy", "echo \"$REGION|$*\" >> '\(box.root.path)/calls'\nexec \"$@\"")
        if let curl { try script("curl", "request=$(cat)\necho \"$request\" >> '\(box.root.path)/config'\n\(curl)") }
    }

    private func script(_ name: String, _ body: String) throws {
        try box.write("bin/\(name)", "#!/bin/sh\n\(body)\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: box.root.appending(path: "bin/\(name)").path)
    }

    var route: CommandRoute { CommandRoute(environment: ["PATH": "\(box.root.path)/bin:/usr/bin:/bin"]) }

    func text(_ path: String) -> String? { box.read(path).map { String(decoding: $0, as: UTF8.self) } }
}

@Suite struct CommandRouteTests {
    private func fetch(_ wrapper: Wrapper, _ stub: TestHTTPStub, _ command: String?) async -> FetchResult {
        await AllowanceFetcher(http: HTTPClient(session: stub.session, route: wrapper.route), version: "1", now: { Date(timeIntervalSince1970: 1_790_000_000) })
            .fetch(.claude, accountKey: "k", accessToken: "secret-token", accountID: nil, command: command)
    }

    @Test func `REQ/F04-AC-4.c27 a set command wraps curl, its environment goes first, and the token stays off the command line`() async throws {
        let stub = TestHTTPStub(okReply)
        let wrapper = try Wrapper(curl: #"printf '%s\n200\n' '{"five_hour":{"utilization":10}}'"#)
        guard case .reading(let reading) = await fetch(wrapper, stub, "REGION=eu  corp-proxy") else { Issue.record("no reading"); return }
        #expect(reading.groups.first?.fiveHour?.used == 10)
        #expect(wrapper.text("calls") == "eu|curl -q --config -\n")
        let config = try #require(wrapper.text("config"))
        #expect(config.contains(#"url = "https://api.anthropic.com/api/oauth/usage""#))
        #expect(config.contains(#"header = "Authorization: Bearer secret-token""#))
        #expect(stub.requests.isEmpty)
    }

    @Test func `REQ/F04-AC-4.c27 with no command, requests go directly as before`() async throws {
        let stub = TestHTTPStub(okReply)
        let wrapper = try Wrapper(curl: "exit 1")
        guard case .reading = await fetch(wrapper, stub, nil) else { Issue.record("no reading"); return }
        #expect(stub.requests.count == 1 && wrapper.text("calls") == nil)
    }

    @Test func `REQ/F04-AC-4.c27 a command that fails is reported and never falls back to a direct request`() async throws {
        let stub = TestHTTPStub(okReply)
        #expect(await fetch(try Wrapper(curl: "exit 0"), stub, "no-such-proxy") == .failed("no-such-proxy not found; use its full path"))
        #expect(await fetch(try Wrapper(curl: "exit 7"), stub, "corp-proxy") == .failed("corp-proxy curl exited with status 7"))
        #expect(await fetch(try Wrapper(curl: "exit 28"), stub, "corp-proxy") == .failed("timed out"))
        #expect(await fetch(try Wrapper(curl: "echo blocked"), stub, "corp-proxy") == .failed("unexpected output from corp-proxy"))
        #expect(await fetch(try Wrapper(curl: #"printf '{}\n429\n120'"#), stub, "corp-proxy") == .rateLimited(retryAfter: 120, message: nil))
        #expect(stub.requests.isEmpty)
    }

    /// Default runs a directly; Work runs live b and saved c (due for renewal) and s, which Default saved too.
    @MainActor @Test func `REQ/F04-AC-4.c27 only the profile with a command goes through it, renewals and accounts it shares included`() async throws {
        let wrapper = try Wrapper(curl: #"case "$request" in *oauth/token*) echo '{"access_token":"test-access-c2","expires_in":3600}';; *) echo '{"five_hour":{"utilization":10}}';; esac; echo 200"#)
        let a = testLogin(.claude, "a"), b = testLogin(.claude, "b"), s = testLogin(.claude, "s")
        let c = testLogin(.claude, "c", expiry: Date(timeIntervalSince1970: 1_790_000_000 + 120))
        let rig = try PollerRig(live: [.claude: [.signedIn(a)]], renewing: true, route: wrapper.route)
        let work = ToolContext(tool: .claude, path: rig.box.root.appending(path: "claude-work").path, name: "Work")
        rig.tools[.claude]!.add(work, FakeTool(.claude, [.signedIn(b)]))
        let cmds = AccountCommands(state: rig.state, poller: rig.poller, vault: rig.vault, tools: Tool.allCases.map { rig.tools[$0]! },
                                   switcher: Switcher(env: rig.box.env, vault: rig.vault, processes: ProcessListing { [] }))
        #expect(await cmds.addContext(.claude, path: work.path!, name: "Work") == nil)
        try await rig.save(s)
        // Work's own sign-in to s runs out first, so s is read through Default's copy.
        let other = testCredential(.claude, "s2", expiry: Date(timeIntervalSince1970: 3_000_000_000))
        let s2 = LiveLogin(identity: s.identity, plan: s.plan, label: s.label, bytes: other.bytes, tokens: other.tokens, clientID: nil,
                           claudeAccount: s.claudeAccount, accountID: nil)
        for login in [c, s2] { try await rig.vault.save(.signedIn(login), in: work, origin: .save) }
        rig.state.setRequestCommand(" corp-proxy ", for: work)
        await rig.poller.runBatch()
        #expect(rig.tags == ["a"] && rig.tokenRequests.isEmpty)
        let sent = try #require(wrapper.text("config"))
        for token in ["test-access-b", "test-access-c2", "test-access-s"] { #expect(sent.contains("Bearer \(token)")) }
        #expect(sent.contains("platform.claude.com/v1/oauth/token") && !sent.contains("test-access-a\""))
        #expect(rig.state.status[testKey(c)]?.reading != nil)
        #expect(wrapper.text("calls")?.split(separator: "\n").count == 4)
    }

    @MainActor @Test func `a profile's command survives a restart and blank clears it`() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!, work = ToolContext(tool: .codex, path: "/w", name: "Work")
        AppState(defaults: defaults).setRequestCommand(" corp-proxy\n", for: work)
        let state = AppState(defaults: defaults)
        #expect(state.requestCommand(work) == "corp-proxy" && state.requestCommand(.default(.codex)) == nil)
        state.setRequestCommand("  ", for: work)
        #expect(AppState(defaults: defaults).requestCommand(work) == nil)
    }
}
