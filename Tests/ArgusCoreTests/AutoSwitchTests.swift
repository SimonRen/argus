import Foundation
import Testing
import ArgusCore

fileprivate let t0 = Date(timeIntervalSince1970: 1_790_000_000)

// MARK: - Policy fixtures

fileprivate func window(_ used: Double, resets: Date? = nil) -> AllowanceWindow { AllowanceWindow(remaining: 100 - used, resetsAt: resets) }

fileprivate func reading(_ fiveHour: Double?, _ sevenDay: Double?, fable: Double? = nil, at: Date = t0, resets: Date? = nil) -> AllowanceReading {
    var groups = [AllowanceGroup(name: "All models", fiveHour: fiveHour.map { window($0, resets: resets) }, sevenDay: sevenDay.map { window($0, resets: resets) })]
    if let fable { groups.append(AllowanceGroup(name: "Fable", fiveHour: nil, sevenDay: window(fable, resets: resets))) }
    return AllowanceReading(groups: groups, plan: nil, fetchedAt: at)
}

fileprivate func account(_ tag: String, _ reading: AllowanceReading?, live: Bool = false, saved: Bool = true, flag: AccountFlag = .ok,
                         stale: Bool = false) -> AccountSnapshot {
    AccountSnapshot(key: testKey(testLogin(.claude, tag)), label: "\(tag)@example.com", plan: "max", isLive: live, isSaved: saved, kept: false,
                    flag: flag, reading: reading, stale: stale)
}

/// A Claude profile whose live login is `live`'s.
fileprivate func snapshot(live: String, _ accounts: [AccountSnapshot]) -> ToolSnapshot {
    ToolSnapshot(tool: .claude, live: .signedIn(testLogin(.claude, live)), accounts: accounts, rateLimitedUntil: nil)
}

fileprivate func on(_ edit: (inout AutoSwitchSettings) -> Void = { _ in }) -> AutoSwitchSettings {
    var settings = AutoSwitchSettings()
    settings.tools = [.claude]
    edit(&settings)
    return settings
}

fileprivate func decide(_ snapshot: ToolSnapshot, _ settings: AutoSwitchSettings = on(), excluded: Set<String> = [],
                        lastChange: Date? = nil, now: Date = t0, targetMaxAge: TimeInterval? = nil) -> AutoSwitchDecision {
    AutoSwitchPolicy.decide(snapshot, settings: settings, excluded: excluded, lastLiveChange: lastChange, now: now, targetMaxAge: targetMaxAge)
}

fileprivate func key(_ tag: String) -> AccountKey { testKey(testLogin(.claude, tag)) }

@Suite struct AutoSwitchPolicyTests {
    @Test func `REQ/F11-AC-11.c1 the live account at the threshold on 5h or 7d switches to the saved account with the most room`() {
        let others = [account("b", reading(40, 60)), account("c", reading(20, 30)), account("d", reading(0, 70))]
        #expect(decide(snapshot(live: "a", [account("a", reading(98, 50), live: true)] + others)) == .switchTo(key("c")))
        #expect(decide(snapshot(live: "a", [account("a", reading(10, 98), live: true)] + others)) == .switchTo(key("c")))
        // Within the margin below it: read again soon. Further below: nothing.
        #expect(decide(snapshot(live: "a", [account("a", reading(90, 50), live: true)] + others)) == .watch)
        #expect(decide(snapshot(live: "a", [account("a", reading(87, 50), live: true)] + others)) == .none)
        // Rounded as shown: 97.6 reads 98.
        #expect(decide(snapshot(live: "a", [account("a", reading(97.6, 50), live: true)] + others)) == .switchTo(key("c")))
        // The threshold setting moves the trigger.
        #expect(decide(snapshot(live: "a", [account("a", reading(90, 50), live: true)] + others), on { $0.threshold = 90 }) == .switchTo(key("c")))
        // A tie on the tightest window goes to more weekly room, then to the email.
        let tied = [account("y", reading(30, 30)), account("x", reading(30, 30)), account("w", reading(30, 10))]
        #expect(decide(snapshot(live: "a", [account("a", reading(99, 99), live: true)] + tied)) == .switchTo(key("w")))
        #expect(decide(snapshot(live: "a", [account("a", reading(99, 99), live: true)] + tied.dropLast())) == .switchTo(key("x")))
    }

    @Test func `REQ/F11-AC-11.c2 a target sits 10 points under the threshold on every window, else the profile is exhausted`() {
        let reset = t0 + 3600
        let live = account("a", reading(99, 40, resets: reset), live: true)
        #expect(decide(snapshot(live: "a", [live, account("b", reading(89, 10))])) == .exhausted(nextReset: reset))
        #expect(decide(snapshot(live: "a", [live, account("b", reading(88, 10))])) == .switchTo(key("b")))
        // Below the threshold with no target: nothing to say yet.
        #expect(decide(snapshot(live: "a", [account("a", reading(92, 40), live: true), account("b", reading(95, 10))])) == .none)
        // An unstarted 5h window is 0 used; a window the account doesn't report adds no constraint.
        #expect(decide(snapshot(live: "a", [live, account("b", reading(0, 50))])) == .switchTo(key("b")))
        #expect(decide(snapshot(live: "a", [live, account("b", reading(nil, 50))])) == .switchTo(key("b")))
        // No reading, or a stale one, is unknown: never a target, and no "no room" while it may have some.
        #expect(decide(snapshot(live: "a", [live, account("b", nil)])) == .watch)
        #expect(decide(snapshot(live: "a", [live, account("b", reading(5, 5), stale: true)])) == .watch)
        #expect(decide(snapshot(live: "a", [live, account("b", nil, flag: .needsSignIn)])) == .exhausted(nextReset: reset))
    }

    @Test func `REQ/F11-AC-11.c3 nothing is decided on a stale or old live reading, a tool left off, or an incomplete login`() {
        let target = account("b", reading(10, 10))
        #expect(decide(snapshot(live: "a", [account("a", reading(99, 10), live: true, stale: true), target])) == .none)
        #expect(decide(snapshot(live: "a", [account("a", reading(99, 10, at: t0 - 421), live: true), target])) == .none)
        #expect(decide(snapshot(live: "a", [account("a", reading(99, 10, at: t0 - 420), live: true), target])) == .switchTo(key("b")))
        #expect(decide(snapshot(live: "a", [account("a", reading(99, 10), live: true), target]), on { $0.tools = [.codex] }) == .none)
        let incomplete = ToolSnapshot(tool: .claude, live: .signedIn(testLogin(.claude, "a", complete: false)),
                                      accounts: [account("a", reading(99, 10), live: true), target], rateLimitedUntil: nil)
        #expect(decide(incomplete) == .none)
    }

    @Test func `REQ/F11-AC-11.c4 the cooldown after a live change holds a switch back but keeps watching`() {
        let profile = snapshot(live: "a", [account("a", reading(99, 10), live: true), account("b", reading(10, 10))])
        #expect(decide(profile, lastChange: t0 - 299) == .watch)
        #expect(decide(profile, lastChange: t0 - 300) == .switchTo(key("b")))
    }

    @Test func `REQ/F11-AC-11.c5 flagged, stale, unsaved, excluded and, at the switch, old candidates are no targets`() {
        let live = account("a", reading(99, 10), live: true)
        let best = account("b", reading(5, 5))
        let next = account("c", reading(30, 30))
        #expect(decide(snapshot(live: "a", [live, account("b", reading(5, 5), flag: .needsSignIn), next])) == .switchTo(key("c")))
        #expect(decide(snapshot(live: "a", [live, account("b", reading(5, 5), stale: true), next])) == .switchTo(key("c")))
        #expect(decide(snapshot(live: "a", [live, account("b", reading(5, 5), saved: false), next])) == .switchTo(key("c")))
        #expect(decide(snapshot(live: "a", [live, best, next]), excluded: [key("b").id]) == .switchTo(key("c")))
        let aged = account("b", reading(5, 5, at: t0 - 600))
        #expect(decide(snapshot(live: "a", [live, aged, next])) == .switchTo(key("b")))
        #expect(decide(snapshot(live: "a", [live, aged, next]), targetMaxAge: 420) == .switchTo(key("c")))
    }

    @Test func `REQ/F11-AC-11.c6 per-model weekly windows count only when opted in`() {
        let live = account("a", reading(20, 30, fable: 99), live: true)
        let target = account("b", reading(10, 10, fable: 5))
        let spent = account("c", reading(5, 5, fable: 95))
        #expect(decide(snapshot(live: "a", [live, target, spent])) == .none)
        #expect(decide(snapshot(live: "a", [live, target, spent]), on { $0.modelWindows = true }) == .switchTo(key("b")))
        // Opted out, a target's spent model window doesn't matter: c has the most account-wide room.
        let hot = account("a", reading(99, 30, fable: 10), live: true)
        #expect(decide(snapshot(live: "a", [hot, target, spent])) == .switchTo(key("c")))
        #expect(decide(snapshot(live: "a", [hot, target, spent]), on { $0.modelWindows = true }) == .switchTo(key("b")))
    }

    @Test func `REQ/F11-AC-11.c14 an account's own cap wins over the global one, for leaving it and for switching to it`() {
        let others = [account("b", reading(40, 60)), account("c", reading(20, 30))]
        // a capped at 80 leaves at 80 though the global cap is 98; uncapped, 85 is only a watch.
        #expect(decide(snapshot(live: "a", [account("a", reading(80, 50), live: true)] + others), on { $0.caps[AutoSwitchSettings.capKey(key("a"))] = 80 }) == .switchTo(key("c")))
        #expect(decide(snapshot(live: "a", [account("a", reading(85, 50), live: true)] + others)) == .none)
        // a capped at 98 under a global 90 stays put at 92 (in its watch band), where the global cap alone would switch.
        #expect(decide(snapshot(live: "a", [account("a", reading(92, 50), live: true)] + others), on { $0.threshold = 90 }) == .switchTo(key("c")))
        #expect(decide(snapshot(live: "a", [account("a", reading(92, 50), live: true)] + others),
                       on { $0.threshold = 90; $0.caps[AutoSwitchSettings.capKey(key("a"))] = 98 }) == .watch)
        // A target must sit the margin under its own cap: c at 75 is full enough at its cap of 80, so b is taken.
        let hot = account("a", reading(99, 50), live: true)
        let capped = on { $0.caps[AutoSwitchSettings.capKey(key("c"))] = 80 }
        #expect(decide(snapshot(live: "a", [hot, account("b", reading(60, 60)), account("c", reading(75, 10))]), capped) == .switchTo(key("b")))
        #expect(decide(snapshot(live: "a", [hot, account("b", reading(60, 60)), account("c", reading(75, 10))])) == .switchTo(key("b")))
        #expect(decide(snapshot(live: "a", [hot, account("b", reading(60, 60)), account("c", reading(65, 10))]), capped) == .switchTo(key("b")))
        #expect(decide(snapshot(live: "a", [hot, account("c", reading(75, 10))]), capped) == .exhausted(nextReset: nil))
        #expect(decide(snapshot(live: "a", [hot, account("c", reading(70, 10))]), capped) == .switchTo(key("c")))
    }

    @Test func `REQ/F11-AC-11.c16 readings from before a wake count as unread, a batch still reading holds the switch, room is to each cap`() {
        func decide(_ snapshot: ToolSnapshot, _ settings: AutoSwitchSettings = on(), freshSince: Date? = nil, waitForUnread: Bool = false) -> AutoSwitchDecision {
            AutoSwitchPolicy.decide(snapshot, settings: settings, excluded: [], lastLiveChange: nil, now: t0 + 120, freshSince: freshSince,
                                    waitForUnread: waitForUnread)
        }
        let hot = account("a", reading(99, 40, at: t0 + 60), live: true)
        let target = account("b", reading(10, 10, at: t0))
        // Woken at t0 + 30: the live reading after it counts, the target's before it doesn't, so nothing is "exhausted" yet.
        #expect(decide(snapshot(live: "a", [hot, target])) == .switchTo(key("b")))
        #expect(decide(snapshot(live: "a", [hot, target]), freshSince: t0 + 30) == .watch)
        #expect(decide(snapshot(live: "a", [hot, target]), freshSince: t0 + 90) == .none)
        // While the batch reads c, b isn't taken yet; once it's done, b is.
        let unread = account("c", reading(5, 5), stale: true)
        #expect(decide(snapshot(live: "a", [hot, target, unread]), waitForUnread: true) == .watch)
        #expect(decide(snapshot(live: "a", [hot, target, unread])) == .switchTo(key("b")))
        // Room is counted to each account's own cap: b has 68 to 98, c only 60 to its 80.
        let roomy = [hot, account("b", reading(30, 30, at: t0 + 60)), account("c", reading(20, 20, at: t0 + 60))]
        #expect(decide(snapshot(live: "a", roomy), on { $0.caps[AutoSwitchSettings.capKey(key("c"))] = 80 }) == .switchTo(key("b")))
        #expect(decide(snapshot(live: "a", roomy)) == .switchTo(key("c")))
    }

    @Test func `REQ/F11-AC-11.c7 settings and skips persist in the app's defaults, the threshold only as offered`() throws {
        let defaults = try #require(UserDefaults(suiteName: "argus-auto-\(UUID().uuidString)"))
        #expect(AutoSwitchSettings(defaults: defaults) == AutoSwitchSettings())
        #expect(AutoSwitchSettings().restartCodex && AutoSwitchSettings().threshold == 98 && AutoSwitchSettings().tools.isEmpty)
        defaults.set(["claude", "agy"], forKey: "autoSwitch.tools")
        defaults.set(95, forKey: "autoSwitch.threshold")
        defaults.set(false, forKey: "autoSwitch.restartCodex")
        let work = ToolContext(tool: .claude, path: "/w", name: "Work")
        defaults.set([AutoSwitchSettings.skipKey(work, "id-1")], forKey: "autoSwitch.skipped")
        let loaded = AutoSwitchSettings(defaults: defaults)
        #expect(loaded.tools == [.claude, .agy] && loaded.threshold == 95 && !loaded.restartCodex)
        #expect(loaded.isSkipped("id-1", in: work) && !loaded.isSkipped("id-1", in: .default(.claude)))
        defaults.set(97, forKey: "autoSwitch.threshold")
        #expect(AutoSwitchSettings(defaults: defaults).threshold == 98)
        defaults.set(80, forKey: "autoSwitch.threshold")
        #expect(AutoSwitchSettings(defaults: defaults).threshold == 80)
        // Per-account caps: only offered values load; nil follows the global one.
        let a = AccountKey(tool: .claude, id: "id-a"), b = AccountKey(tool: .codex, id: "id-a")
        defaults.set([AutoSwitchSettings.capKey(a): 90, AutoSwitchSettings.capKey(b): 42], forKey: "autoSwitch.caps")
        let capped = AutoSwitchSettings(defaults: defaults)
        #expect(capped.cap(a) == 90 && capped.threshold(for: a) == 90)
        #expect(capped.cap(b) == nil && capped.threshold(for: b) == 80)
    }
}

// MARK: - The switcher end to end (Codex: its login is a file, so the switch is real)

/// `refresh`: another sign-in to the same account has its own refresh token.
fileprivate func codexAuth(_ tag: String, refresh: String? = nil) -> String {
    let idToken = testJWT(["email": "\(tag)@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": "acct-\(tag)", "chatgpt_plan_type": "plus"]])
    return #"{"OPENAI_API_KEY":null,"auth_mode":"chatgpt","tokens":{"id_token":"\#(idToken)","access_token":"test-access-\#(tag)","refresh_token":"test-refresh-\#(refresh ?? tag)"},"last_refresh":"2026-10-16T10:00:00Z"}"#
}

/// Used % per account tag, answered by the stubbed Codex usage endpoint.
fileprivate final class Usage: @unchecked Sendable {
    private let lock = NSLock()
    private var used: [String: (Int, Int)] = [:]
    subscript(tag: String) -> (Int, Int) {
        get { lock.withLock { used[tag] ?? (10, 10) } }
        set { lock.withLock { used[tag] = newValue } }
    }
}

@MainActor fileprivate final class AutoRig {
    let box: TestSandbox
    let vault: Vault
    let clock = TestClock()
    let usage = Usage()
    let stub: TestHTTPStub
    let defaults = UserDefaults(suiteName: "argus-auto-\(UUID().uuidString)")!
    let state: AppState
    let poller: Poller
    let commands: AccountCommands
    let auto: AutoSwitcher
    let restartLog = Box()
    let notes = NoteBox()
    let watchSleeper = RecordingSleeper()

    init(daemon: Bool = false) throws {
        box = try TestSandbox(security: ScriptedSecurity([.exited(status: 44, stdout: Data(), stderr: Data())]))
        vault = try Vault(supportRoot: box.supportRoot)
        let usage = usage
        stub = TestHTTPStub { request in
            let (five, week) = usage[requestTag(request) ?? ""]
            return .json(200, #"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":\#(five),"limit_window_seconds":18000,"reset_at":1790003600},"secondary_window":{"used_percent":\#(week),"limit_window_seconds":604800,"reset_at":1790600000}}}"#)
        }
        state = AppState(defaults: defaults, now: clock.closure)
        let tools: [any ToolAdapter] = [ClaudeTool(env: box.env), CodexTool(env: box.env), AgyTool(env: box.env)]
        let http = HTTPClient(session: stub.session)
        poller = Poller(state: state, tools: tools, vault: vault, fetcher: AllowanceFetcher(http: http, version: "0.1.0", now: clock.closure),
                        sleeper: RecordingSleeper(), now: clock.closure, pacer: ClockSleeper(clock))
        let lines = daemon ? ["4242 /usr/local/bin/codex app-server --managed-daemon"] : []
        if daemon {
            try box.write("codex/app-server-daemon/daemon.pid", #"{"pid":4242}"#)
        }
        let switcher = Switcher(env: box.env, vault: vault, processes: ProcessListing { lines })
        let restarted = restartLog, notes = notes
        commands = AccountCommands(state: state, poller: poller, vault: vault, tools: tools, switcher: switcher, settleTime: .milliseconds(1)) { context in
            await restarted.add(context.name)
            return nil
        }
        auto = AutoSwitcher(state: state, poller: poller, commands: commands, sleeper: watchSleeper, now: clock.closure,
                            notify: { notes.add("\($0): \($1)") })
    }

    func signIn(_ tag: String) throws { try box.write("codex/auth.json", codexAuth(tag)) }

    nonisolated var liveTag: String? {
        guard let text = box.read("codex/auth.json").map({ String(decoding: $0, as: UTF8.self) }), let range = text.range(of: "test-refresh-") else { return nil }
        return String(text[range.upperBound...].prefix { $0 != "\"" })
    }

    /// Saves each tag's login into the default list, leaving `live` signed in.
    func seed(_ tags: [String], live: String) async throws {
        for tag in tags {
            try signIn(tag)
            _ = try await vault.save(await CodexTool(env: box.env).readLive())
        }
        try signIn(live)
    }

    func key(_ tag: String) -> AccountKey { AccountKey(tool: .codex, id: Identity.codex(email: "\(tag)@example.com", accountID: "acct-\(tag)", refreshToken: nil).fileID) }
}

/// Polls `condition` on the main actor (≤ 5 s, room for a loaded runner).
@MainActor fileprivate func until(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<500 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

fileprivate actor Box {
    private(set) var items: [String] = []
    func add(_ s: String) { items.append(s) }
}

fileprivate final class NoteBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

@MainActor @Suite struct AutoSwitcherTests {
    @Test func `REQ/F11-AC-11.c8 a live reading at the threshold switches the profile to its roomiest saved account, then the cooldown holds`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b", "c"], live: "a")
        rig.usage["a"] = (99, 40)
        rig.usage["b"] = (50, 50)
        rig.usage["c"] = (20, 30)
        rig.auto.setEnabled(.codex, true)
        await rig.poller.runBatch()
        let ok1 = await until { rig.liveTag == "c" }
        #expect(ok1)
        let recorded = await until {
            if case .switched(let from, let to, _)? = rig.state.autoStatus[.default(.codex)] { return from == "a@example.com" && to == "c@example.com" }
            return false
        }
        #expect(recorded)
        #expect(rig.commands.notice?.hasPrefix("Auto-switched at 98% used.") == true)
        #expect(rig.notes.all == ["Auto-switched Codex: From a@example.com to c@example.com."], "\(rig.notes.all)")
        // c at the threshold right after: the cooldown since the switch holds it, though b has room.
        rig.usage["c"] = (99, 40)
        rig.clock.advance(61)
        await rig.poller.refresh(rig.key("c"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.liveTag == "c")
        rig.clock.advance(240)
        await rig.poller.refresh(rig.key("c"))
        let movedOn = await until { rig.liveTag == "b" }
        #expect(movedOn)
        // The outgoing login was kept in the list.
        #expect(await rig.vault.entries(.default(.codex)).count == 3)
    }

    @Test func `REQ/F11-AC-11.c9 skipped accounts and a tool left off are never switched to; exhausted profiles stay put`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b", "c"], live: "a")
        rig.usage["a"] = (99, 40)
        rig.usage["b"] = (5, 5)
        rig.usage["c"] = (95, 95)
        await rig.poller.runBatch()
        rig.clock.advance(301)
        await rig.poller.refresh(rig.key("a"))
        await rig.auto.evaluate(.codex)
        #expect(rig.liveTag == "a")   // auto-switch is off for Codex

        rig.auto.setEnabled(.codex, true)
        rig.auto.setSkipped(rig.key("b").id, in: .default(.codex), true)
        await rig.auto.evaluate(.codex)
        #expect(rig.liveTag == "a")
        guard case .exhausted? = rig.state.autoStatus[.default(.codex)] else { Issue.record("not exhausted"); return }
        #expect(rig.notes.all.count == 1 && rig.notes.all[0].hasPrefix("Codex is nearly out"))
        await rig.auto.evaluate(.codex)
        #expect(rig.notes.all.count == 1)   // one notification per exhausted spell
        #expect(AutoSwitchSettings(defaults: rig.defaults).isSkipped(rig.key("b").id, in: .default(.codex)))

        rig.auto.setSkipped(rig.key("b").id, in: .default(.codex), false)
        await rig.auto.evaluate(.codex)
        let ok2 = await until { rig.liveTag == "b" }
        #expect(ok2)
    }

    @Test func `REQ/F11-AC-11.c10 an automatic Codex switch restarts the app-server only when the setting says so, without waiting on it`() async throws {
        for restart in [true, false] {
            let rig = try AutoRig(daemon: true)
            try await rig.seed(["a", "b"], live: "a")
            rig.usage["a"] = (99, 40)
            rig.auto.setEnabled(.codex, true)
            rig.auto.setRestartCodex(restart)
            await rig.poller.runBatch()
            rig.clock.advance(301)
            await rig.poller.refresh(rig.key("a"))
            let ok3 = await until { rig.liveTag == "b" }
            #expect(ok3)
            if restart {
                let ok4 = await until { rig.commands.notice?.contains("Restarted the Codex app-server") == true }
                #expect(ok4)
                #expect(await rig.restartLog.items == ["Default"])
            } else {
                let ok5 = await until { rig.commands.offersRestart }
                #expect(ok5)
                #expect(rig.commands.notice?.contains("still uses the previous account") == true)
                #expect(await rig.restartLog.items.isEmpty)
            }
        }
    }

    @Test func `REQ/F11-AC-11.c11 a switch decided on one live login is refused once another is live`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b", "c"], live: "a")
        let switcher = Switcher(env: rig.box.env, vault: rig.vault, processes: ProcessListing { [] })
        // argus-cli switched to c after auto-switch decided to leave a.
        try rig.signIn("c")
        let outcome = await switcher.switchTo(rig.key("b"), in: .default(.codex), expectingLive: rig.key("a").id)
        #expect(outcome == .refused("Codex's live login changed since the automatic switch was decided. Nothing was written."))
        #expect(rig.liveTag == "c")
        #expect(await switcher.switchTo(rig.key("b"), in: .default(.codex), expectingLive: rig.key("c").id) == .switched(notice: "Codex now signs in as b@example.com. Any Codex session that still has the previous account asks to sign in again; reopen it.", daemonRunning: false))
    }

    @Test func `REQ/F11-AC-11.c12 an account live in another profile is no target, two profiles draining one allowance`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b", "c"], live: "a")
        let work = rig.box.root.appending(path: "codex-work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data(codexAuth("b").utf8).write(to: work.appending(path: "auth.json"))
        _ = try await rig.state.addContext(.codex, path: work.path, name: "Work", home: rig.box.home, codexHome: rig.box.codexHome, vault: rig.vault)
        rig.usage["a"] = (99, 40)
        rig.usage["b"] = (5, 5)
        rig.usage["c"] = (30, 30)
        rig.auto.setEnabled(.codex, true)
        await rig.poller.runBatch()
        let moved = await until { rig.liveTag == "c" }
        #expect(moved)
    }

    @Test func `REQ/F11-AC-11.c13 near the threshold the live account is read again at its minimum gap`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b"], live: "a")
        rig.usage["a"] = (92, 40)
        rig.auto.setEnabled(.codex, true)
        await rig.poller.runBatch()
        let watching = await until { rig.watchSleeper.durations.contains(.seconds(60)) }
        #expect(watching)
        #expect(rig.liveTag == "a")
    }

    @Test func `REQ/F11-AC-11.c15 a cap set from the manager is saved and switches that account away earlier`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b"], live: "a")
        rig.usage["a"] = (85, 40)
        rig.auto.setEnabled(.codex, true)
        await rig.poller.runBatch()
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.liveTag == "a")
        rig.auto.setCap(rig.key("a"), 80)
        #expect(AutoSwitchSettings(defaults: rig.defaults).cap(rig.key("a")) == 80)
        let moved = await until { rig.liveTag == "b" }
        #expect(moved)
        let noticed = await until { rig.commands.notice?.hasPrefix("Auto-switched at 80% used.") == true }
        #expect(noticed)
        rig.auto.setCap(rig.key("a"), nil)
        #expect(AutoSwitchSettings(defaults: rig.defaults).cap(rig.key("a")) == nil)
    }

    @Test func `REQ/F11-AC-11.c17 at the switch, an account live in another profile or a switch no longer wanted is refused`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b", "c"], live: "a")
        let work = rig.box.root.appending(path: "codex-work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data(codexAuth("b").utf8).write(to: work.appending(path: "auth.json"))
        _ = try await rig.state.addContext(.codex, path: work.path, name: "Work", home: rig.box.home, codexHome: rig.box.codexHome, vault: rig.vault)
        let switcher = Switcher(env: rig.box.env, vault: rig.vault, processes: ProcessListing { [] })
        let contexts = rig.state.contexts(.codex)
        let auto = await switcher.switchTo(rig.key("b"), in: .default(.codex), alongside: contexts, expectingLive: rig.key("a").id)
        #expect(auto == .refused("b@example.com is live in Work now, so auto-switch leaves it. Nothing was written."))
        let manual = await switcher.switchTo(rig.key("b"), in: .default(.codex), alongside: contexts)
        #expect({ if case .refused(let why) = manual { why.hasPrefix("b@example.com's saved login is the very one") } else { false } }())
        let unwanted = await switcher.switchTo(rig.key("c"), in: .default(.codex), alongside: contexts, expectingLive: rig.key("a").id,
                                               stillWanted: { false })
        #expect(unwanted == .refused("Auto-switch no longer wants this switch. Nothing was written."))
        #expect(rig.liveTag == "a")
    }

    @Test func `REQ/F11-AC-11.c18 a target is ready only once the vendor answered through this profile's own copy`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b"], live: "a")
        let work = rig.box.root.appending(path: "codex-work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data(codexAuth("b", refresh: "b-work").utf8).write(to: work.appending(path: "auth.json"))
        let context = try await rig.state.addContext(.codex, path: work.path, name: "Work", home: rig.box.home, codexHome: rig.box.codexHome, vault: rig.vault)
        _ = try await rig.vault.save(await CodexTool(env: rig.box.env).scoped(to: context).readLive(), in: context)
        try Data(codexAuth("a", refresh: "a-work").utf8).write(to: work.appending(path: "auth.json"))
        await rig.poller.runBatch()
        #expect(await rig.poller.freshen(rig.key("b"), in: .default(.codex)) == .ready)
        // b was just read through the default list's copy; the gap holds a read through Work's, which proves nothing yet.
        #expect(await rig.poller.freshen(rig.key("b"), in: context) == .notNow)
        #expect(await rig.poller.freshen(rig.key("c"), in: context) == .unusable)
    }

    @Test func `REQ/F11-AC-11.c19 a removed profile's watch stops`() async throws {
        let rig = try AutoRig()
        try await rig.seed(["a", "b"], live: "a")
        let work = rig.box.root.appending(path: "codex-work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data(codexAuth("b", refresh: "b-work").utf8).write(to: work.appending(path: "auth.json"))
        let context = try await rig.state.addContext(.codex, path: work.path, name: "Work", home: rig.box.home, codexHome: rig.box.codexHome, vault: rig.vault)
        _ = try await rig.vault.save(await CodexTool(env: rig.box.env).scoped(to: context).readLive(), in: context)
        try Data(codexAuth("c", refresh: "c-work").utf8).write(to: work.appending(path: "auth.json"))
        rig.usage["c"] = (92, 40)
        rig.auto.setEnabled(.codex, true)
        await rig.poller.runBatch()
        let watched = await until { rig.auto.watchedProfiles.contains(context) }
        #expect(watched)
        try await rig.state.removeContext(context, vault: rig.vault)
        await rig.auto.evaluate(.codex)
        #expect(!rig.auto.watchedProfiles.contains(context))
    }
}
