import Foundation
import Testing
import ArgusCore

fileprivate let fixedNow = Date(timeIntervalSince1970: 1_790_000_000)

fileprivate func codexAuth(_ tag: String, email: String? = nil) -> String {
    let idToken = testJWT(["email": email ?? "\(tag)@example.com", "https://api.openai.com/auth": ["chatgpt_account_id": "acct-\(tag)", "chatgpt_plan_type": "plus"]])
    return #"{"OPENAI_API_KEY":null,"auth_mode":"chatgpt","tokens":{"id_token":"\#(idToken)","access_token":"test-access-\#(tag)","refresh_token":"test-refresh-\#(tag)"},"last_refresh":"2026-10-16T10:00:00Z"}"#
}

/// A `readings.json` record as the app's poller writes it.
fileprivate struct Record: Encodable {
    let key: AccountKey
    let reading: AllowanceReading
}

/// A sandbox with a Codex default profile and a "Work" profile, and argus-cli wired to it.
@MainActor
fileprivate final class Rig {
    let box: TestSandbox
    let vault: Vault
    let defaults: UserDefaults
    let work: ToolContext
    var shell: [String: String] = [:]
    var restarts: [String] = []
    var lines: [String] = []
    /// The terminal's answer to a yes/no question; nil: stdin isn't a terminal.
    var answer: Bool?
    private(set) var asked: [String] = []
    private(set) var out: [String] = []
    private(set) var err: [String] = []

    /// `keychainStatus`: what every `security` call exits with (44: no such item; 51: can't be read).
    init(keychainStatus: Int32 = 44) throws {
        box = try TestSandbox(security: ScriptedSecurity([.exited(status: keychainStatus, stdout: Data(), stderr: Data())]))
        vault = try Vault(supportRoot: box.supportRoot, lockWait: .milliseconds(300))
        defaults = UserDefaults(suiteName: "argus-cli-test-\(UUID().uuidString)")!
        work = ToolContext(tool: .codex, path: box.root.appending(path: "codex-work").path, name: "Work")
        try FileManager.default.createDirectory(atPath: work.path!, withIntermediateDirectories: true)
        defaults.set(try JSONEncoder().encode([work]), forKey: "contexts.codex")
    }

    var readingsFile: URL { box.supportRoot.appending(path: "readings.json") }

    func signIn(_ tag: String, in context: ToolContext? = nil, email: String? = nil) throws {
        try Data(codexAuth(tag, email: email).utf8).write(to: URL(fileURLWithPath: context?.path ?? box.codexHome.path).appending(path: "auth.json"))
    }

    func liveTag(in context: ToolContext? = nil) -> String? {
        let url = URL(fileURLWithPath: context?.path ?? box.codexHome.path).appending(path: "auth.json")
        guard let text = try? String(contentsOf: url, encoding: .utf8), let range = text.range(of: "test-refresh-") else { return nil }
        return String(text[range.upperBound...].prefix { $0 != "\"" })
    }

    func saved(_ context: ToolContext) async -> [String] {
        await vault.entries(context).compactMap { if case .valid(let e) = $0 { e.label } else { nil } }.sorted()
    }

    @discardableResult
    func run(_ arguments: String...) async -> ArgusCLI.Outcome {
        out = []
        err = []
        let restartsBox = Box()
        let cli = ArgusCLI(env: box.env, vault: vault, defaults: defaults, processes: ProcessListing { [lines] in lines },
                           readingsFile: readingsFile, shell: shell, version: "9.9.9", now: { fixedNow },
                           restartDaemon: { context in await restartsBox.add(context.name); return nil },
                           out: { self.out.append($0) }, err: { self.err.append($0) },
                           confirm: answer.map { answer in { question in self.asked.append(question); return answer } })
        let outcome = await cli.run(arguments)
        restarts += await restartsBox.items
        return outcome
    }

    var stdout: String { out.joined(separator: "\n") }
    var stderr: String { err.joined(separator: "\n") }
}

fileprivate actor Box {
    private(set) var items: [String] = []
    func add(_ s: String) { items.append(s) }
}

fileprivate actor Gate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async { if !open { await withCheckedContinuation { waiters.append($0) } } }
    func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
}

@MainActor
@Suite struct CLITests {
    @Test func `REQ/F10-AC-10.c1 save and switch act on the named profile's own list and live login only`() async throws {
        let rig = try Rig()
        try rig.signIn("a")
        #expect(await rig.run("save", "codex") == .init(status: 0, changed: true))
        #expect(rig.stdout == "Saved a@example.com.")
        try rig.signIn("b")
        #expect(await rig.run("save", "codex", "-p", "default").status == 0)
        try rig.signIn("w", in: rig.work)
        #expect(await rig.run("save", "codex", "--profile", "WORK").status == 0)
        #expect(await rig.saved(.default(.codex)) == ["a@example.com", "b@example.com"])
        #expect(await rig.saved(rig.work) == ["w@example.com"])

        #expect(await rig.run("switch", "codex", "a") == .init(status: 0, changed: true))
        #expect(rig.stdout.contains("Codex now signs in as a@example.com. Any Codex session that still has the previous account asks to sign in again; reopen it."))
        #expect(rig.liveTag() == "a")
        #expect(rig.liveTag(in: rig.work) == "w")
        // The outgoing login was kept in the default's list; the Work list is untouched.
        #expect(await rig.saved(rig.work) == ["w@example.com"])

        #expect(await rig.run("switch", "codex", "a") == .init(status: 0, changed: false))
        #expect(rig.stdout.contains("already signs in"))
        // b is saved in the default's list, not Work's.
        #expect(await rig.run("switch", "codex", "b", "-p", "work").status == 2)
        #expect(rig.liveTag(in: rig.work) == "w")
    }

    @Test func `REQ/F10-AC-10.c2 without -p the shell's variable picks its profile, and one naming no profile is refused`() async throws {
        let rig = try Rig()
        try rig.signIn("w", in: rig.work)
        rig.shell = ["CODEX_HOME": rig.work.path!]
        #expect(await rig.run("save", "codex").status == 0)
        #expect(await rig.saved(rig.work) == ["w@example.com"])
        #expect(await rig.saved(.default(.codex)).isEmpty)

        rig.shell = ["CODEX_HOME": rig.box.codexHome.path]
        try rig.signIn("a")
        #expect(await rig.run("save", "codex").status == 0)
        #expect(await rig.saved(.default(.codex)) == ["a@example.com"])

        // Codex reads the folder itself: a trailing slash or a link names the same profile.
        try FileManager.default.createSymbolicLink(atPath: rig.box.root.appending(path: "work-link").path, withDestinationPath: rig.work.path!)
        for alias in [rig.work.path! + "/", rig.box.root.appending(path: "work-link").path] {
            rig.shell = ["CODEX_HOME": alias]
            #expect(await rig.run("save", "codex").status == 0, "\(alias)")
        }
        #expect(await rig.saved(.default(.codex)) == ["a@example.com"])

        rig.shell = ["CODEX_HOME": "/elsewhere"]
        #expect(await rig.run("save", "codex") == .init(status: 2, changed: false))
        #expect(rig.stderr.contains("CODEX_HOME is /elsewhere, which isn't an Argus profile of Codex"))
        #expect(await rig.run("save", "codex", "-p", "nope").status == 2)
        #expect(rig.stderr.contains("Profiles: Default, Work."))
    }

    @Test func `REQ/F10-AC-10.c3 an account is picked by email, the part before @, or a unique start, and ambiguity names the candidates`() async throws {
        let rig = try Rig()
        for (tag, email) in [("a", "anna@example.com"), ("b", "annabel@example.com"), ("c", "carl@other.org")] {
            try rig.signIn(tag, email: email)
            #expect(await rig.run("save", "codex").status == 0)
        }
        #expect(await rig.run("switch", "codex", "ANNA").status == 0)
        #expect(rig.liveTag() == "a")
        #expect(await rig.run("switch", "codex", "annabel@example.com").status == 0)
        #expect(rig.liveTag() == "b")
        #expect(await rig.run("switch", "codex", "car").status == 0)
        #expect(rig.liveTag() == "c")

        #expect(await rig.run("switch", "codex", "ann") == .init(status: 2, changed: false))
        #expect(rig.stderr.contains("matches several saved accounts of Codex (Default): anna@example.com ("))
        #expect(rig.stderr.contains("annabel@example.com ("))
        #expect(await rig.run("switch", "codex", "").status == 2)
        #expect(rig.stderr == "Name the account.")
        #expect(await rig.run("switch", "codex", "help").status == 2)
        #expect(await rig.run("switch", "codex", "zed").status == 2)
        #expect(rig.stderr.contains("Saved: anna@example.com, annabel@example.com, carl@other.org."))
        #expect(rig.liveTag() == "c")
    }

    @Test func `REQ/F10-AC-10.c4 a switch while another process holds the tool is refused and writes nothing`() async throws {
        let rig = try Rig()
        try rig.signIn("a")
        #expect(await rig.run("save", "codex").status == 0)
        try rig.signIn("b")
        #expect(await rig.run("save", "codex").status == 0)
        let app = try Vault(supportRoot: rig.box.supportRoot)
        let gate = Gate(), started = Gate()
        let held = Task { try await app.exclusive(.codex) { await started.release(); await gate.wait() } }
        await started.wait()
        #expect(await rig.run("switch", "codex", "a").status == ArgusCLI.busyStatus)
        #expect(rig.stderr.contains("Codex is busy in another Argus process"))
        #expect(rig.liveTag() == "b")
        #expect(await rig.run("save", "codex").status == ArgusCLI.busyStatus)
        #expect(await rig.run("remove", "codex", "a", "--yes").status == ArgusCLI.busyStatus)
        #expect(await rig.saved(.default(.codex)) == ["a@example.com", "b@example.com"])
        #expect(await rig.run("profile", "add", "codex", rig.box.root.appending(path: "lab").path).status == ArgusCLI.busyStatus)
        await gate.release()
        try await held.value
        #expect(await rig.run("switch", "codex", "a").status == 0)
        #expect(rig.liveTag() == "a")
    }

    @Test func `REQ/F10-AC-10.c1 a Claude save is refused while an earlier switch there can't be finished`() async throws {
        let rig = try Rig(keychainStatus: 51)
        try FileManager.default.createDirectory(at: rig.box.home.appending(path: ".claude"), withIntermediateDirectories: true)
        try Data(#"{"target":"x","keychainBefore":null,"accountBefore":null}"#.utf8).write(to: rig.box.supportRoot.appending(path: "vault/claude-switch.json"))
        #expect(await rig.run("save", "claude") == .init(status: 1, changed: false))
        #expect(rig.stderr.contains("an earlier switch there couldn't be finished yet"))
        #expect(await rig.saved(.default(.claude)).isEmpty)
    }

    @Test func `REQ/F10-AC-10.c5 a Codex switch restarts that profile's running app-server`() async throws {
        let rig = try Rig()
        try rig.signIn("a", in: rig.work)
        #expect(await rig.run("save", "codex", "-p", "work").status == 0)
        try rig.signIn("b", in: rig.work)
        try Data(#"{"pid":4242}"#.utf8).write(to: { () -> URL in
            let dir = URL(fileURLWithPath: rig.work.path!).appending(path: "app-server-daemon")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.appending(path: "daemon.pid")
        }())
        rig.lines = ["4242 /usr/local/bin/codex app-server --managed-daemon"]
        #expect(await rig.run("switch", "codex", "a", "-p", "work").status == 0)
        #expect(rig.restarts == ["Work"])
        #expect(rig.stdout.contains("Restarted the Codex app-server"))
    }

    @Test func `REQ/F10-AC-10.c5 a Codex switch to a login the app saw OpenAI refuse is refused until it is saved again`() async throws {
        let rig = try Rig()
        try rig.signIn("a", in: rig.work)
        #expect(await rig.run("save", "codex", "-p", "work").status == 0)
        try rig.signIn("b", in: rig.work)
        guard case .valid(let a)? = await rig.vault.entries(rig.work).first(where: { if case .valid(let e) = $0 { e.label == "a@example.com" } else { false } })
        else { Issue.record("no saved a"); return }
        let digest = sha256Hex(Data(a.payload.utf8))
        try Data(#"[{"key":{"tool":"codex","id":"\#(a.identity.fileID)"},"needsSignIn":"\#(digest)"}]"#.utf8).write(to: rig.readingsFile)
        #expect(await rig.run("switch", "codex", "a", "-p", "work").status == 1)
        #expect(rig.stderr.contains("a@example.com's saved login was refused by OpenAI."))
        #expect(try Data(contentsOf: URL(fileURLWithPath: rig.work.path!).appending(path: "auth.json")) == Data(codexAuth("b").utf8))
        // A new sign-in saved over it is another login: the old refusal no longer holds.
        let workAuth = URL(fileURLWithPath: rig.work.path!).appending(path: "auth.json")
        try Data(codexAuth("a").replacingOccurrences(of: "test-refresh-a", with: "test-refresh-a2").utf8).write(to: workAuth)
        #expect(await rig.run("save", "codex", "-p", "work").status == 0)
        try rig.signIn("b", in: rig.work)
        #expect(await rig.run("switch", "codex", "a", "-p", "work").status == 0)
    }

    @Test func `REQ/F10-AC-10.c6 list shows each profile's accounts, live mark and the app's last readings, and never a token`() async throws {
        let rig = try Rig()
        try rig.signIn("a")
        #expect(await rig.run("save", "codex").status == 0)
        try rig.signIn("w", in: rig.work)
        let key = AccountKey(tool: .codex, id: Identity.codex(email: "a@example.com", accountID: "acct-a", refreshToken: nil).fileID)
        let reading = AllowanceReading(groups: [AllowanceGroup(name: "All models", fiveHour: AllowanceWindow(remaining: 38, resetsAt: fixedNow + 3 * 3600),
                                                              sevenDay: AllowanceWindow(remaining: 80, resetsAt: fixedNow + 2 * 86400))],
                                       plan: "plus", fetchedAt: fixedNow - 240)
        try JSONEncoder().encode([Record(key: key, reading: reading)]).write(to: rig.readingsFile)

        #expect(await rig.run("list", "codex") == .init(status: 0, changed: false))
        let text = rig.stdout
        #expect(text.contains("Codex · Default\n"))
        #expect(text.contains("Codex · Work  (CODEX_HOME=\(rig.work.path!))"))
        #expect(text.contains("*  a@example.com"))
        #expect(text.contains("62% 3h 00m"))
        #expect(text.contains("20% 2d 0h"))
        #expect(text.contains("4 min ago"))
        #expect(text.contains("w@example.com (not saved)"))
        #expect(!text.contains("test-access") && !text.contains("test-refresh"))

        #expect(await rig.run("list", "codex", "-p", "work", "--json").status == 0)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(rig.stdout.utf8)) as? [[String: Any]])
        #expect(json.count == 1)
        #expect(json[0]["profile"] as? String == "Work")
        #expect(json[0]["live"] as? String == "w@example.com")
        #expect(!rig.stdout.contains("test-access") && !rig.stdout.contains("test-refresh"))
    }

    @Test func `REQ/F10-AC-10.c7 usage mistakes exit 2 and change nothing`() async throws {
        let rig = try Rig()
        for args in [[], ["frob"], ["save"], ["save", "vim"], ["switch", "codex"], ["list", "-p", "work"], ["save", "codex", "-p"], ["list", "--bogus"],
                     ["remove", "codex"], ["save", "codex", "--yes"], ["list", "--name", "x"], ["profile", "add", "codex"],
                     ["profile", "rename", "codex", "x"], ["profile", "add", "codex", "/x", "-p", "work"]] {
            let cli = ArgusCLI(env: rig.box.env, vault: rig.vault, defaults: rig.defaults, processes: ProcessListing { [] }, readingsFile: nil,
                               shell: [:], version: "9.9.9", restartDaemon: { _ in nil }, out: { _ in }, err: { _ in })
            #expect(await cli.run(args) == .init(status: 2, changed: false), "\(args)")
        }
        #expect(await rig.run("--version").status == 0)
        #expect(rig.stdout == "9.9.9")
        #expect(ArgusCLI.informational(["switch", "codex", "--help"], version: "1") == ArgusCLI.usage)
        #expect(ArgusCLI.informational(["help"], version: "1") == ArgusCLI.usage)
        #expect(ArgusCLI.informational(["switch", "codex", "help"], version: "1") == nil)
        #expect(ArgusCLI.informational(["list"], version: "1") == nil)
        #expect(ArgusCLI.changes(["switch", "codex", "a"]) && ArgusCLI.changes(["-p", "x", "save", "codex"]))
        #expect(!ArgusCLI.changes(["list"]) && !ArgusCLI.changes([]))
    }

    @Test func `REQ/F10-AC-10.c9 remove deletes a profile's saved account after a yes, and never without one`() async throws {
        let rig = try Rig()
        for tag in ["a", "b"] {
            try rig.signIn(tag)
            #expect(await rig.run("save", "codex").status == 0)
        }
        try rig.signIn("w", in: rig.work)
        #expect(await rig.run("save", "codex", "-p", "work").status == 0)

        // stdin isn't a terminal: --yes is required.
        #expect(await rig.run("remove", "codex", "a") == .init(status: 2, changed: false))
        #expect(rig.stderr.contains("pass --yes"))
        rig.answer = false
        #expect(await rig.run("remove", "codex", "a") == .init(status: 1, changed: false))
        #expect(rig.asked.last?.hasPrefix("Remove a@example.com from Codex (Default)?") == true)
        #expect(await rig.saved(.default(.codex)) == ["a@example.com", "b@example.com"])
        rig.answer = true
        #expect(await rig.run("remove", "codex", "a") == .init(status: 0, changed: true))
        #expect(await rig.saved(.default(.codex)) == ["b@example.com"])
        rig.answer = nil
        #expect(await rig.run("remove", "codex", "w", "--yes").status == 2)   // not in the default's list
        #expect(await rig.run("remove", "codex", "w", "-p", "work", "--yes").status == 0)
        #expect(await rig.saved(rig.work).isEmpty)
        #expect(rig.liveTag(in: rig.work) == "w")   // the live login is left alone
    }

    @Test func `REQ/F10-AC-10.c10 profile add and remove edit the app's stored profiles with its own rules`() async throws {
        let rig = try Rig()
        let lab = rig.box.root.appending(path: ".codex-lab").path
        #expect(await rig.run("profile", "add", "codex", lab) == .init(status: 0, changed: true))
        #expect(rig.stdout == "Added profile codex-lab for Codex: CODEX_HOME=\(lab).")
        #expect(await rig.run("profile", "add", "codex", lab + "/", "--name", "Other").status == 1)
        #expect(rig.stderr.contains("That folder is already a Codex context."))
        #expect(await rig.run("profile", "add", "codex", "relative/path").status == 1)
        #expect(await rig.run("profile", "add", "agy", lab).status == 1)
        #expect(await rig.run("profile", "add", "codex", rig.box.root.appending(path: "third").path, "--name", "WORK").status == 1)
        #expect(rig.stderr.contains("Another Codex context is named WORK."))

        let app = AppState(defaults: rig.defaults)
        #expect(app.contexts(.codex).map(\.name) == ["Default", "Work", "codex-lab"])
        try FileManager.default.createDirectory(atPath: lab, withIntermediateDirectories: true)
        try rig.signIn("l", in: ToolContext(tool: .codex, path: lab, name: "codex-lab"))
        #expect(await rig.run("save", "codex", "-p", "codex-lab").status == 0)

        #expect(await rig.run("profile", "remove", "codex", "CODEX-LAB") == .init(status: 0, changed: true))
        #expect(AppState(defaults: rig.defaults).contexts(.codex).map(\.name) == ["Default", "Work"])
        // Its folder and saved list stay; adding the path again brings the list back.
        #expect(FileManager.default.fileExists(atPath: lab + "/auth.json"))
        #expect(await rig.run("profile", "add", "codex", lab).status == 0)
        #expect(await rig.saved(ToolContext(tool: .codex, path: lab, name: "codex-lab")) == ["l@example.com"])
        #expect(await rig.run("profile", "remove", "codex", "default").status == 2)
    }

    @Test func `REQ/F10-AC-10.c10 the app and argus-cli never write over each other's profile edits`() async throws {
        let rig = try Rig()
        // `app` stands for the running app, whose list is in memory; argus-cli adds a profile meanwhile.
        let app = AppState(defaults: rig.defaults)
        #expect(await rig.run("profile", "add", "codex", rig.box.root.appending(path: "cli-added").path).status == 0)
        let mine = try await app.addContext(.codex, path: rig.box.root.appending(path: "app-added").path, name: "", home: rig.box.home,
                                            codexHome: rig.box.codexHome, vault: rig.vault)
        #expect(mine.name == "app-added")
        #expect(AppState(defaults: rig.defaults).contexts(.codex).map(\.name) == ["Default", "Work", "cli-added", "app-added"])

        #expect(await rig.run("profile", "remove", "codex", "work").status == 0)
        app.reloadContexts()
        #expect(app.contexts(.codex).map(\.name) == ["Default", "cli-added", "app-added"])
    }
}
