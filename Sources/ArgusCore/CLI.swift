import Foundation

/// argus-cli: list the profiles (a tool's contexts) and their accounts, Save a profile's live login, Switch a profile to
/// a saved account, Remove a saved account, add and remove profiles, with the app's own vault, adapters and switch. Everything it touches is passed in; the executable
/// (`Sources/ArgusCLI`) builds the live environment, as `AppDelegate` does for the app.
@MainActor
public struct ArgusCLI {
    /// The Darwin notification argus-cli posts after a save or switch; the running app re-reads the vault and live logins.
    nonisolated public static let changedNotification = "io.github.simonren.Argus.changed"
    /// The app's settings key for the folder its default Codex profile is (its `CODEX_HOME`, else `~/.codex`), written at
    /// launch so argus-cli's default is the same folder.
    nonisolated public static let codexHomeKey = "defaultCodexHome"

    public static let usage = """
        usage: argus-cli list [<tool>] [-p <profile>] [--json]
               argus-cli save <tool> [-p <profile>]
               argus-cli switch <tool> <account> [-p <profile>]
               argus-cli remove <tool> <account> [-p <profile>] [--yes]
               argus-cli profile add <tool> <path> [--name <name>]
               argus-cli profile remove <tool> <profile>

        <tool>     claude, codex or agy
        <profile>  a profile's name as Argus shows it, or "default". Without -p: the profile whose folder
                   CLAUDE_CONFIG_DIR / CODEX_HOME names when the shell sets it, else the default
        <account>  a saved account's email, the part before its @, the start of its email, or the start of
                   its id (`list --json` shows it) when two logins share an email
        <path>     the folder exactly as CLAUDE_CONFIG_DIR / CODEX_HOME will hold it; the name defaults to its
                   last part. Removing a profile leaves its folder, logins and saved accounts on disk
        --yes      remove without asking; needed when stdin isn't a terminal. Removing deletes the saved
                   login file and can't be undone

        Exit status: 0 done (or nothing to do), 1 refused or failed, 2 usage or no such profile or account,
        75 busy in another Argus process (try again).
        """

    /// Exit status when the tool is busy in another Argus process: `EX_TEMPFAIL`, a retry may succeed.
    public static let busyStatus: Int32 = 75

    let env: ToolEnvironment
    let vault: Vault
    let defaults: UserDefaults
    let processes: ProcessListing
    let readingsFile: URL?
    /// The shell's environment: `CLAUDE_CONFIG_DIR` and `CODEX_HOME` pick the profile when `-p` is absent.
    let shell: [String: String]
    let version: String
    let now: @Sendable () -> Date
    let lockTiming: ClaudeLockTiming
    /// Restarts the Codex app-server daemon of that context's home; nil on success, else why not.
    let restartDaemon: @Sendable (ToolContext) async -> String?
    let out: (String) -> Void
    let err: (String) -> Void
    /// Asks a yes/no question on the terminal; nil when stdin isn't one, so a removal needs `--yes`.
    let confirm: ((String) -> Bool)?

    public init(env: ToolEnvironment, vault: Vault, defaults: UserDefaults, processes: ProcessListing, readingsFile: URL?,
                shell: [String: String], version: String, now: @escaping @Sendable () -> Date = { Date() },
                lockTiming: ClaudeLockTiming = .standard, restartDaemon: @escaping @Sendable (ToolContext) async -> String?,
                out: @escaping (String) -> Void, err: @escaping (String) -> Void, confirm: ((String) -> Bool)? = nil) {
        self.confirm = confirm
        self.env = env
        self.vault = vault
        self.defaults = defaults
        self.processes = processes
        self.readingsFile = readingsFile
        self.shell = shell
        self.version = version
        self.now = now
        self.lockTiming = lockTiming
        self.restartDaemon = restartDaemon
        self.out = out
        self.err = err
    }

    /// What a command ended with: its exit status, and whether it changed what the app shows (worth telling the app).
    public struct Outcome: Sendable, Equatable {
        public let status: Int32
        public let changed: Bool

        public init(status: Int32, changed: Bool) {
            self.status = status
            self.changed = changed
        }
    }

    private struct Failure: Error {
        let status: Int32
        let message: String
        init(_ status: Int32, _ message: String) {
            self.status = status
            self.message = message
        }
    }

    /// The usage or the version when `arguments` ask for one; nil otherwise. The executable answers these before it
    /// opens anything, so they never create Argus's folder.
    public static func informational(_ arguments: [String], version: String) -> String? {
        if arguments.first == "help" || arguments.contains(where: { $0 == "-h" || $0 == "--help" }) { return usage }
        if arguments.contains(where: { $0 == "-V" || $0 == "--version" }) { return version }
        return nil
    }

    /// Whether `arguments` save or switch: the executable holds off Ctrl-C, Ctrl-Z and hangups while one runs.
    public static func changes(_ arguments: [String]) -> Bool {
        var rest = arguments[...]
        while let word = rest.popFirst() {
            if word == "-p" || word == "--profile" { _ = rest.popFirst(); continue }
            if !word.hasPrefix("-") { return word == "save" || word == "switch" }
        }
        return false
    }

    public func run(_ arguments: [String]) async -> Outcome {
        do {
            return try await dispatch(arguments)
        } catch let failure as Failure {
            err(failure.message)
            return Outcome(status: failure.status, changed: false)
        } catch {
            err("\(error)")
            return Outcome(status: 1, changed: false)
        }
    }

    private func dispatch(_ arguments: [String]) async throws -> Outcome {
        if let text = Self.informational(arguments, version: version) {
            out(text)
            return Outcome(status: 0, changed: false)
        }
        var positional: [String] = [], profile: String?, name: String?, json = false, yes = false
        var rest = arguments[...]
        while let word = rest.popFirst() {
            switch word {
            case "--json":
                json = true
            case "-y", "--yes":
                yes = true
            case "-p", "--profile", "--name":
                guard let value = rest.popFirst() else { throw Failure(2, "\(word) needs a name.\n\n\(Self.usage)") }
                if word == "--name" { name = value } else { profile = value }
            default:
                if word.hasPrefix("--profile=") {
                    profile = String(word.dropFirst("--profile=".count))
                } else if word.hasPrefix("--name=") {
                    name = String(word.dropFirst("--name=".count))
                } else if word.hasPrefix("-"), word.count > 1 {
                    throw Failure(2, "Unknown option \(word).\n\n\(Self.usage)")
                } else {
                    positional.append(word)
                }
            }
        }
        func usage(_ why: String) -> Failure { Failure(2, "\(why)\n\n\(Self.usage)") }
        guard let command = positional.first else { throw usage("No command given.") }
        let operands = Array(positional.dropFirst())
        let state = AppState(defaults: defaults, now: now)
        guard name == nil || command == "profile" else { throw usage("--name is for profile add.") }
        guard !yes || command == "remove" else { throw usage("--yes is for remove.") }
        switch command {
        case "list":
            guard operands.count <= 1 else { throw usage("list takes at most one tool.") }
            let tools = try operands.first.map { [try tool($0)] } ?? Tool.allCases
            guard profile == nil || operands.count == 1 else { throw usage("-p needs a tool: argus-cli list <tool> -p <profile>.") }
            let contexts = try tools.flatMap { tool in try profile.map { [try context(tool, named: $0, in: state)] } ?? state.contexts(tool) }
            await list(contexts, state: state, json: json)
            return Outcome(status: 0, changed: false)
        case "save":
            guard operands.count == 1, !json else { throw usage("save takes one tool.") }
            let target = try context(try tool(operands[0]), named: profile, in: state)
            return try await save(target)
        case "switch":
            guard operands.count == 2, !json else { throw usage("switch takes a tool and an account.") }
            let tool = try tool(operands[0])
            let target = try context(tool, named: profile, in: state)
            return try await switchTo(operands[1], in: target, alongside: state.contexts(tool))
        case "remove":
            guard operands.count == 2, !json else { throw usage("remove takes a tool and an account.") }
            let target = try context(try tool(operands[0]), named: profile, in: state)
            return try await remove(operands[1], in: target, confirmed: yes)
        case "profile":
            guard operands.count == 3, profile == nil, !json else { throw usage("profile add takes a tool and a path; profile remove a tool and a profile.") }
            let tool = try tool(operands[1])
            switch operands[0] {
            case "add": return try await addProfile(tool, path: operands[2], name: name ?? "", state: state)
            case "remove":
                guard name == nil else { throw usage("--name is for profile add.") }
                return try await removeProfile(try context(tool, named: operands[2], in: state), state: state)
            default: throw usage("Unknown profile command \(operands[0]): use add or remove.")
            }
        default:
            throw usage("Unknown command \(command).")
        }
    }

    // MARK: - Selectors

    private func tool(_ name: String) throws -> Tool {
        switch name.lowercased() {
        case "claude", "claude-code", "claudecode": .claude
        case "codex": .codex
        case "agy", "antigravity": .agy
        default: throw Failure(2, "Unknown tool \(name): use claude, codex or agy.")
        }
    }

    /// `-p` by name (case-insensitive, "default" the default); else the profile the shell's variable names; else the
    /// default. A variable naming no profile is refused rather than read as the default, which is another login.
    private func context(_ tool: Tool, named name: String?, in state: AppState) throws -> ToolContext {
        let contexts = state.contexts(tool)
        let names = contexts.map(\.name).joined(separator: ", ")
        if let name {
            if let match = contexts.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return match }
            throw Failure(2, "\(tool.displayName) has no profile named \(name). Profiles: \(names).")
        }
        guard tool.supportsContexts, let value = shell[tool.contextVariable], !value.isEmpty else { return .default(tool) }
        // Exact text: Claude Code names its Keychain item after it, so `/x` and `/x/` are two logins.
        if let match = contexts.first(where: { $0.path == value }) { return match }
        // Codex reads the folder itself, so `/x/` or a link to it is the same login (as the app's Add context holds).
        if tool == .codex {
            func folder(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
            if let match = contexts.first(where: { folder($0.path ?? env.codexHome.path) == folder(value) }) { return match }
        }
        throw Failure(2, "\(tool.contextVariable) is \(value), which isn't an Argus profile of \(tool.displayName). "
            + "Add it in Argus, or pick a profile with -p (\(names)).")
    }

    /// A saved account of the profile: its email, the part before its @, the start of its email, or the start of its id
    /// (8 or more characters, for two logins sharing an email), whichever first matches exactly one.
    private func account(_ query: String, in context: ToolContext) async throws -> (key: AccountKey, label: String) {
        let saved = await vault.entries(context).compactMap { entry -> VaultEnvelope? in
            if case .valid(let e) = entry, e.identity.isComplete { e } else { nil }
        }
        let q = query.lowercased()
        // An empty name (an unset shell variable) would be the start of every email.
        guard !q.trimmingCharacters(in: .whitespaces).isEmpty else { throw Failure(2, "Name the account.") }
        let tests: [(VaultEnvelope) -> Bool] = [
            { $0.label.lowercased() == q },
            { $0.label.lowercased().prefix { $0 != "@" } == q },
            { !$0.label.isEmpty && $0.label.lowercased().hasPrefix(q) },
            { q.count >= 8 && $0.identity.fileID.hasPrefix(q) },
        ]
        for test in tests {
            let found = saved.filter(test)
            if found.count == 1 { return (AccountKey(tool: context.tool, id: found[0].identity.fileID), found[0].label) }
            if found.count > 1 {
                let which = found.map { "\($0.label) (\($0.identity.fileID.prefix(8)))" }.sorted().joined(separator: ", ")
                throw Failure(2, "\"\(query)\" matches several saved accounts of \(Self.named(context)): \(which). Give more of the email, or the id.")
            }
        }
        let labels = saved.map(\.label).sorted().joined(separator: ", ")
        throw Failure(2, saved.isEmpty ? "\(Self.named(context)) has no saved accounts."
            : "No saved account of \(Self.named(context)) matches \"\(query)\". Saved: \(labels).")
    }

    /// "Claude Code (TES)", "Codex (Default)".
    static func named(_ context: ToolContext) -> String { "\(context.tool.displayName) (\(context.name))" }

    // MARK: - Commands

    private var switcher: Switcher { Switcher(env: env, vault: vault, processes: processes, lockTiming: lockTiming, now: now) }

    private func adapter(_ context: ToolContext) -> any ToolAdapter {
        switch context.tool {
        case .claude: ClaudeTool(env: env).scoped(to: context)
        case .codex: CodexTool(env: env).scoped(to: context)
        case .agy: AgyTool(env: env).scoped(to: context)
        }
    }

    private func save(_ context: ToolContext) async throws -> Outcome {
        // A switch cut short there would have the Keychain and the account record disagree; it is finished first, and
        // the login isn't saved while it can't be.
        if context.tool == .claude, await !switcher.settleInterruptedSwitch(in: context) {
            throw Failure(1, "\(Self.named(context)) wasn't saved: an earlier switch there couldn't be finished yet, so its login "
                + "may not match its account. Try again in a moment.")
        }
        switch await vault.saveLive(adapter(context), in: context) {
        case .refused(let why):
            throw Failure(Self.status(why, context.tool), "\(Self.named(context)) wasn't saved: \(Self.sentence(why))")
        case let result:
            out(result.message)
            return Outcome(status: 0, changed: true)
        }
    }

    private func switchTo(_ query: String, in context: ToolContext, alongside contexts: [ToolContext]) async throws -> Outcome {
        let key = try await account(query, in: context).key
        // The app renews a due Codex target before switching; this one only knows what the app last saw refused.
        if key.tool == .codex, case .valid(let entry)? = await vault.entry(context, id: key.id), Poller.isRefused(entry, in: readingsFile) {
            err(Poller.refusedLogin(entry))
            return Outcome(status: 1, changed: false)
        }
        switch await switcher.switchTo(key, in: context, alongside: contexts) {
        case .noOp:
            out("\(Self.named(context)) already signs in as that account.")
            return Outcome(status: 0, changed: false)
        case .refused(let why), .failed(let why):
            // A failed switch may still have kept the outgoing login: the app re-reads either way.
            err(why)
            return Outcome(status: Self.status(why, context.tool), changed: true)
        case .switched(let notice, let daemonRunning):
            out(notice)
            if daemonRunning, context.tool == .codex {
                out("Restarting the Codex app-server so open sessions move over; a running reply gets up to a minute to finish.")
                if let failure = await restartDaemon(context) {
                    err("The Codex app-server didn't restart (\(failure)), so it still uses the previous account.")
                } else {
                    out("Restarted the Codex app-server; open sessions reconnect on their own.")
                }
            }
            return Outcome(status: 0, changed: true)
        }
    }

    /// 75 for the vault's busy refusal, else 1.
    private static func status(_ why: String, _ tool: Tool) -> Int32 {
        why == VaultError.busy(tool).reason ? busyStatus : 1
    }

    private func failure(_ error: Error, _ tool: Tool, _ lead: String) -> Failure {
        if let error = error as? VaultError { return Failure(error.isBusy(tool) ? Self.busyStatus : 1, "\(lead): \(Self.sentence(error.reason))") }
        return Failure(1, "\(lead): \(Self.sentence("\(error)"))")
    }

    /// The text ending in a full stop.
    private static func sentence(_ text: String) -> String { text.hasSuffix(".") ? text : text + "." }

    /// Deletes a saved account from the profile's list, as the app's Remove does, after a yes on the terminal or `--yes`.
    /// There is no Undo here: the app holds Undo's bytes in memory.
    private func remove(_ query: String, in context: ToolContext, confirmed: Bool) async throws -> Outcome {
        let (key, label) = try await account(query, in: context)
        if !confirmed {
            guard let confirm else { throw Failure(2, "remove deletes the saved login of \(label): pass --yes to confirm.") }
            guard confirm("Remove \(label) from \(Self.named(context))? Its saved login file is deleted and can't be restored. [y/N] ") else {
                throw Failure(1, "Nothing was removed.")
            }
        }
        let vault = vault
        do {
            _ = try await vault.exclusive(context.tool) { try await vault.remove(context, id: key.id) }
        } catch {
            throw failure(error, context.tool, "\(label) wasn't removed from \(Self.named(context))")
        }
        out("Removed \(label) from \(Self.named(context)). Its saved login file was deleted.")
        return Outcome(status: 0, changed: true)
    }

    /// Adds a profile with the app's own rules, the stored list edited inside the tool's exclusive section.
    private func addProfile(_ tool: Tool, path: String, name: String, state: AppState) async throws -> Outcome {
        let context: ToolContext
        do {
            context = try await state.addContext(tool, path: path, name: name, home: env.home, codexHome: env.codexHome, vault: vault)
        } catch {
            throw failure(error, tool, "No profile was added")
        }
        out("Added profile \(context.name) for \(tool.displayName): \(context.assignment ?? "").")
        return Outcome(status: 0, changed: true)
    }

    /// Forgets a profile, as the app's Remove Context does: a Claude switch cut short there is finished first, and its
    /// folder, logins and saved accounts stay on disk.
    private func removeProfile(_ context: ToolContext, state: AppState) async throws -> Outcome {
        guard !context.isDefault else { throw Failure(2, "The default profile can't be removed.") }
        if context.tool == .claude { _ = await switcher.settleInterruptedSwitch(in: context) }
        do {
            try await state.removeContext(context, vault: vault)
        } catch {
            throw failure(error, context.tool, "\(Self.named(context)) wasn't removed")
        }
        out("Removed profile \(context.name) from \(context.tool.displayName). Its folder, logins and saved accounts are left on disk; "
            + "adding the same path again brings them back.")
        return Outcome(status: 0, changed: true)
    }

    // MARK: - list

    /// Each profile's live login and saved accounts, with the readings the app last saved; reads local stores only,
    /// takes no lock and sends nothing.
    private func list(_ contexts: [ToolContext], state: AppState, json: Bool) async {
        for context in contexts {
            state.entries[context.tool, default: [:]][context.id] = await vault.entries(context)
            state.live[context.tool, default: [:]][context.id] = await adapter(context).readLive()
        }
        for record in Poller.records(readingsFile) {
            if let reading = record.reading { state.update(record.key) { $0.reading = reading; $0.stale = true } }
            if record.needsSignIn != nil { state.update(record.key) { $0.flag = .needsSignIn } }
        }
        let date = now()
        let profiles = contexts.map { context in
            let snapshot = state.snapshot(context)
            let card = ToolCard.build(snapshot, expanded: true, dismissedUnsavedKey: nil, now: date)
            return (context, snapshot, card)
        }
        let auto = state.autoSwitch
        if json {
            out(Self.json(profiles.map { ProfileJSON($0.0, $0.1, $0.2, auto: auto) }))
        } else {
            out(profiles.map { Self.text($0.0, $0.2, now: date, auto: auto) }.joined(separator: "\n\n"))
        }
    }

    static func text(_ context: ToolContext, _ card: ToolCard, now: Date, auto: AutoSwitchSettings = AutoSwitchSettings()) -> String {
        var lines = ["\(context.tool.displayName) · \(context.name)" + (context.assignment.map { "  (\($0))" } ?? "")]
        if let status = card.liveStatusText { lines.append("  \(status)") }
        guard !card.rows.isEmpty else {
            lines.append("  No saved accounts.")
            return lines.joined(separator: "\n")
        }
        var table = [["", "ACCOUNT", "PLAN"] + card.columns.map { $0.uppercased() } + ["UPDATED"]]
        for row in card.rows {
            let account = row.email + (row.isSaved ? "" : " (not saved)") + (auto.isSkipped(row.id.id, in: context) ? " (auto-switch skips)" : "")
                + (auto.cap(row.id).map { " (auto-switch at \($0)%)" } ?? "")
            let cells: [String]
            if case .blocked(let why)? = row.banner {
                cells = [why] + Array(repeating: "", count: card.columns.count - 1)
            } else {
                cells = row.cells(card.columns).map { $0.percentText == "—" ? "—" : "\($0.percentText) \($0.resetText)" }
            }
            let updated = row.badges.lazy.compactMap { badge -> String? in if case .stale(let age) = badge { age } else { nil } }.first ?? "never"
            table.append([row.isLive ? "*" : "", account, row.plan?.capitalized ?? ""] + cells + [updated])
        }
        let widths = table[0].indices.map { i in table.map { $0[i].count }.max() ?? 0 }
        for row in table {
            let padded = zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
            lines.append(("  " + padded.joined(separator: "  ")).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - JSON (labels and readings only, never a credential)

    struct ProfileJSON: Encodable {
        let tool: String
        let profile: String
        let path: String?
        let live: String?
        let status: String?
        /// Auto-switch watches this profile's tool.
        let autoSwitch: Bool
        let accounts: [AccountJSON]

        init(_ context: ToolContext, _ snapshot: ToolSnapshot, _ card: ToolCard, auto: AutoSwitchSettings) {
            autoSwitch = auto.tools.contains(context.tool)
            tool = context.tool.rawValue
            profile = context.name
            path = context.path
            live = card.liveRow?.email
            status = card.liveStatusText
            accounts = card.rows.map { row in
                AccountJSON(row: row, account: snapshot.accounts.first { $0.key == row.id }, autoSkipped: auto.isSkipped(row.id.id, in: context),
                            autoSwitchAt: auto.threshold(for: row.id))
            }
        }
    }

    struct AccountJSON: Encodable {
        let id: String
        let email: String
        let plan: String?
        let live: Bool
        let saved: Bool
        let problem: String?
        let windows: [WindowJSON]
        let updatedAt: Date?
        let autoSkipped: Bool
        /// The used % at which auto-switch treats this account as full: its own cap, else the global one.
        let autoSwitchAt: Int

        init(row: AccountRow, account: AccountSnapshot?, autoSkipped: Bool, autoSwitchAt: Int) {
            self.autoSkipped = autoSkipped
            self.autoSwitchAt = autoSwitchAt
            id = row.id.id
            email = row.email
            plan = row.plan
            live = row.isLive
            saved = row.isSaved
            problem = if case .blocked(let why)? = row.banner { why } else { nil }
            windows = row.windows.map { WindowJSON(label: $0.label, used: Int(($0.fill * 100).rounded()), resets: $0.resetText) }
            updatedAt = account?.reading?.fetchedAt
        }
    }

    struct WindowJSON: Encodable {
        let label: String
        let used: Int
        let resets: String
    }

    static func json(_ profiles: [ProfileJSON]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(profiles)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }
}
