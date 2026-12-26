import Foundation

public enum SwitchStep: String, Sendable, CaseIterable {
    /// The outgoing login's vault write.
    case syncBack
    case writeClaudeKeychain, writeClaudeConfig
    case writeCodexAuth
    case writeAgyKeychain, writeAgyTokenFile, writeAgySettings
    case verify
}

public struct SwitchFaults: Sendable {
    /// That step fails before it writes (verify: fails after reading).
    public var failAt: SwitchStep?
    /// Runs after every write, before the verify reads.
    public var beforeVerify: (@Sendable () async -> Void)?
    /// Every rollback write fails.
    public var failRestore: Bool
    /// Codex: runs once the target is staged, before auth.json is compared with what the switch read.
    public var beforeCodexCheck: (@Sendable () async -> Void)?

    public init(failAt: SwitchStep? = nil, beforeVerify: (@Sendable () async -> Void)? = nil, failRestore: Bool = false,
                beforeCodexCheck: (@Sendable () async -> Void)? = nil) {
        self.failAt = failAt
        self.beforeVerify = beforeVerify
        self.failRestore = failRestore
        self.beforeCodexCheck = beforeCodexCheck
    }
}

public enum SwitchOutcome: Sendable, Equatable {
    case switched(notice: String, daemonRunning: Bool)
    case noOp
    /// Nothing written.
    case refused(String)
    /// A write or verify failed; live stores restored.
    case failed(String)
}

public struct ProcessListing: Sendable {
    public let lines: @Sendable () -> [String]

    /// `ps -x -o pid= -o args=` lines (this user's processes): "<pid> <args>".
    public init(lines: @escaping @Sendable () -> [String]) {
        self.lines = lines
    }

    public static let system = ProcessListing {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-x", "-o", "pid=", "-o", "args="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

public enum CodexProcesses {
    /// See `daemonPID`.
    public static func daemonRunning(_ lines: [String], codexHome: URL? = nil, orAny: Bool = true) -> Bool {
        daemonPID(lines, codexHome: codexHome, orAny: orAny) != nil
    }

    public static func desktopAppRunning(_ lines: [String]) -> Bool {
        lines.contains { line in
            let args = arguments(line)
            guard !isDaemon(args), let first = args.first, first.contains(".app/Contents/"), first.hasSuffix("/codex"),
                  let server = args.firstIndex(of: "app-server") else { return false }
            return server + 1 == args.count || args[server + 1].hasPrefix("-")
        }
    }

    /// The pid of a running managed app-server daemon. Each Codex home runs its own and records its pid in
    /// `app-server-daemon/daemon.pid`: with `codexHome` given, only the daemon it recorded counts; a home that recorded
    /// none (a Codex too old to) takes the first running one when `orAny`. No `codexHome`: the first running one.
    public static func daemonPID(_ lines: [String], codexHome: URL? = nil, orAny: Bool = true) -> Int32? {
        let running = lines.filter { isDaemon(arguments($0)) }.compactMap { $0.split(separator: " ").first.flatMap { Int32($0) } }
        if let codexHome {
            if let recorded = recordedDaemonPID(codexHome) { return running.contains(recorded) ? recorded : nil }
            guard orAny else { return nil }
        }
        return running.first
    }

    /// `pid` from the home's `app-server-daemon/daemon.pid`; nil when absent or unreadable.
    static func recordedDaemonPID(_ codexHome: URL) -> Int32? {
        guard let data = try? Data(contentsOf: codexHome.appending(path: "app-server-daemon/daemon.pid")),
              let pid = jsonObject(data)?["pid"] as? Int else { return nil }
        return Int32(exactly: pid)
    }

    /// The executable of a running managed app-server daemon, as the kernel reports it for that pid (never its
    /// argument text), accepted only when it is a file named `codex` owned by root or this user and writable by no
    /// one else — it is what Restart runs.
    public static func daemonExecutable(_ lines: [String], codexHome: URL? = nil, orAny: Bool = true) -> URL? {
        daemonPID(lines, codexHome: codexHome, orAny: orAny).flatMap(trustedCodex)
    }

    static func trustedCodex(pid: Int32) -> URL? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let url = URL(fileURLWithPath: String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self))
        guard url.lastPathComponent == "codex", let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let owner = (attrs[.ownerAccountID] as? NSNumber)?.uint32Value, owner == 0 || owner == getuid(),
              let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue, mode & 0o022 == 0 else { return nil }
        return url
    }

    /// The arguments after the pid.
    private static func arguments(_ line: String) -> [String] {
        Array(line.split(separator: " ").dropFirst().map(String.init))
    }

    private static func isDaemon(_ args: [String]) -> Bool {
        guard let codex = args.firstIndex(where: { $0.split(separator: "/").last == "codex" }),
              let server = args[(codex + 1)...].firstIndex(of: "app-server") else { return false }
        return args[(server + 1)...].contains { $0 == "--managed-daemon" || $0.hasPrefix("--managed-daemon=") }
    }
}

public enum CodexDaemon {
    /// Restarts the app-server daemon of the context's Codex home; nil on success, else why not. Each home runs its own
    /// daemon; the default home also takes one from a Codex too old to record its pid.
    public static func restart(_ context: ToolContext, env: ToolEnvironment, processes: ProcessListing = .system) async -> String? {
        let home = env.scoped(to: context).liveCodexHome
        guard let codex = CodexProcesses.daemonExecutable(processes.lines(), codexHome: home, orAny: context.isDefault) else {
            return "no running app-server found"
        }
        return await restart(executable: codex, codexHome: home)
    }

    /// Runs `<executable> app-server daemon restart` with CODEX_HOME set, stdin from /dev/null; nil on success, else the last output line.
    public static func restart(executable: URL, codexHome: URL) async -> String? {
        // `env` adds CODEX_HOME to the inherited environment.
        let outcome = await SecurityCLI(executable: URL(fileURLWithPath: "/usr/bin/env"))
            // Codex drains running turns first (grace up to 300 s) and allows itself 300 + 75 s; killing it mid-drain leaves no app-server.
            .run(arguments: ["CODEX_HOME=\(codexHome.path)", executable.path, "app-server", "daemon", "restart"], stdin: nil, timeout: .seconds(375))
        switch outcome {
        case .exited(0, _, _): return nil
        case .exited(let status, let out, let err):
            let lines = (String(decoding: out, as: UTF8.self) + "\n" + String(decoding: err, as: UTF8.self))
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return lines.last ?? "exited with status \(status)"
        case .timedOut: return "timed out"
        case .launchFailed(let why): return why
        }
    }
}

/// Swaps a tool's live login for a saved one, in place, inside that tool's exclusive section.
public struct Switcher: Sendable {
    private(set) var env: ToolEnvironment
    /// The context switched; nil for the default.
    private var context: ToolContext?
    let vault: Vault
    let processes: ProcessListing
    let lockTiming: ClaudeLockTiming
    let faults: SwitchFaults
    let now: @Sendable () -> Date

    public init(env: ToolEnvironment, vault: Vault, processes: ProcessListing,
                lockTiming: ClaudeLockTiming = .standard, faults: SwitchFaults = SwitchFaults(),
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.env = env
        self.vault = vault
        self.processes = processes
        self.lockTiming = lockTiming
        self.faults = faults
        self.now = now
    }

    /// Switches `context` (nil: the default) to the account saved in its list; refused while the saved login is the very
    /// one another context of `alongside` runs on (a copied folder), since the two would spend each other's refresh token.
    /// `expectingLive`: the account an automatic switch decided on leaving; a different live login (a manual or argus-cli
    /// switch in between) refuses it, nothing written.
    /// `stillWanted`: asked once the tool's lock is held, before anything is read or written; false refuses.
    public func switchTo(_ key: AccountKey, in context: ToolContext? = nil, alongside contexts: [ToolContext] = [],
                         expectingLive: String? = nil, stillWanted: (@Sendable () async -> Bool)? = nil) async -> SwitchOutcome {
        let switcher = context.map(scoped) ?? self
        do {
            return try await vault.exclusive(key.tool) {
                if let stillWanted, await !stillWanted() { return .refused("Auto-switch no longer wants this switch. Nothing was written.") }
                return await switcher.transaction(key, alongside: contexts, expectingLive: expectingLive)
            }
        } catch let error as VaultError {
            return .refused(error.reason)   // the tool's lock: nothing ran
        } catch {
            return .failed("Switch failed")
        }
    }

    private func scoped(_ context: ToolContext) -> Switcher {
        var switcher = self
        switcher.env = env.scoped(to: context)
        switcher.context = context
        return switcher
    }

    /// The context whose saved logins this switch reads and keeps.
    private func list(_ tool: Tool) -> ToolContext { context.flatMap { $0.tool == tool ? $0 : nil } ?? .default(tool) }

    // MARK: - Transaction

    private enum Snapshot {
        case keychain(service: String, account: String, before: Data?)
        case file(URL, before: Data?)
    }

    private static let mcpKeys = ["mcpOAuth", "mcpOAuthClientConfig", "mcpXaaIdp", "mcpXaaIdpConfig", "pluginSecrets"]

    private var claude: ClaudeTool { ClaudeTool(env: env) }
    private var keychain: Keychain { env.keychainClient }

    private func adapter(_ tool: Tool) -> any ToolAdapter {
        switch tool {
        case .claude: claude
        case .codex: CodexTool(env: env)
        case .agy: AgyTool(env: env)
        }
    }

    private func transaction(_ key: AccountKey, alongside contexts: [ToolContext], expectingLive: String? = nil) async -> SwitchOutcome {
        let target: VaultEnvelope
        switch await vault.entry(list(key.tool), id: key.id) {
        case nil: return .refused("That saved account is gone.")
        case .unreadable: return .refused("Unreadable vault entry")
        case .valid(let e):
            guard e.identity.isComplete, e.tool == key.tool, e.tool != .claude || e.claudeAccount != nil else {
                return .refused("Incomplete identity")
            }
            target = e
        }
        guard let payload = target.payloadBytes else { return .refused("Unreadable vault entry") }
        let refresh = tokenSet(key.tool, bytes: payload)?.refreshToken
        for other in contexts where other.tool == key.tool && other.path != env.contextPaths[key.tool] {
            switch await adapter(key.tool).scoped(to: other).readLive() {
            case .signedIn(let login) where expectingLive != nil && login.identity.fileID == key.id:
                // Automatic only: two profiles draining one account's allowance isn't room, even on separate sign-ins.
                return .refused("\(target.label.isEmpty ? "That account" : target.label) is live in \(other.name) now, so auto-switch leaves it. Nothing was written.")
            case .signedIn(let login) where refresh != nil && login.tokens.refreshToken == refresh:
                let email = target.label.isEmpty ? "That account" : target.label
                return .refused("\(email)'s saved login is the very one \(other.name) runs on, so one of them would be signed out at the next renewal. "
                    + "Sign in with \(key.tool.displayName) itself here to use it in both. Nothing was written.")
            case .unknown:
                // It may hold the target: switching now could put one login in two contexts.
                return .refused("\(other.name)'s login can't be read right now, so switching \(named(key.tool)) is paused. Nothing was written — retry in a moment.")
            default:
                break
            }
        }
        var held: HeldLocks?
        if key.tool == .claude {
            held = await ClaudeLocks(configHome: claude.configHome, configURL: claude.configURL, timing: lockTiming, now: now).acquire()
            if held == nil { return .refused("Claude Code is updating its login — try again in a moment. Nothing was written.") }
        }
        defer { held?.release() }
        if key.tool == .claude, await !settleClaude() {
            return .refused("An earlier Claude Code switch couldn't be finished yet — try again in a moment. Nothing was written.")
        }
        return await swap(to: target, payload: payload, expectingLive: expectingLive)
    }

    /// Finishes a Claude switch cut short by the app quitting or a failed rollback, in the default context and each of
    /// `contexts`; run at launch, under Claude Code's locks.
    public func settleInterruptedSwitch(contexts: [ToolContext] = []) async {
        for context in [.default(.claude)] + contexts.filter({ $0.tool == .claude && !$0.isDefault }) {
            _ = await settleInterruptedSwitch(in: context)
        }
    }

    /// Finishes a Claude switch cut short in `context`, under Claude Code's locks. -> false while its journal is still
    /// there (the Keychain unreadable, Claude Code's locks or the vault's busy), so the live login may not match its account.
    public func settleInterruptedSwitch(in context: ToolContext) async -> Bool {
        let switcher = scoped(context)
        return (try? await vault.exclusive(.claude) {
            guard FileManager.default.fileExists(atPath: switcher.journalURL.path) else { return true }
            guard let held = await ClaudeLocks(configHome: switcher.claude.configHome, configURL: switcher.claude.configURL,
                                               timing: lockTiming, now: now).acquire() else { return false }
            defer { held.release() }
            return await switcher.settleClaude()
        }) ?? false
    }

    // MARK: - Claude journal

    /// What a Claude switch is about to change, as digests only, kept until the switch is verified or undone.
    struct ClaudeJournal: Codable {
        /// The target's vault id.
        let target: String
        /// sha256 of the Keychain value and of the config's `oauthAccount` bytes before the switch; nil when absent.
        let keychainBefore: String?
        let accountBefore: String?
        /// Optional for journals from older versions.
        let keychainAfter: String?
        let shadowBefore: String?
    }

    /// `claude-switch.json`; a context's own is suffixed like its Keychain item.
    private var journalURL: URL {
        vault.vaultURL.appending(path: claude.service == ClaudeTool.service ? "claude-switch.json" : "claude-switch\(claude.service.dropFirst(ClaudeTool.service.count)).json")
    }

    private func removeJournal() { try? FileManager.default.removeItem(at: journalURL) }

    private var claudeShadow: URL {
        claude.configHome.appending(path: ".credentials.json").resolvingSymlinksInPath()
    }

    /// Finish a switch while the config is unchanged and the Keychain still holds our write.
    /// Older journals only recorded the before-digest, so retain their config recovery rule.
    private func settleClaude() async -> Bool {
        guard let data = try? Data(contentsOf: journalURL) else { return true }
        guard let journal = try? JSONDecoder().decode(ClaudeJournal.self, from: data) else {
            removeJournal()
            return true
        }
        let keychainNow: Data?
        switch await keychain.read(service: claude.service, account: claude.keychainAccount) {
        case .found(let value): keychainNow = value
        case .notFound: keychainNow = nil
        case .unknown: return false
        }
        let digest = keychainNow.map(sha256Hex)
        if let keychainNow, digest != journal.keychainBefore,
           journal.keychainAfter == nil || digest == journal.keychainAfter,
           claude.readAccount().bytes.map(sha256Hex) == journal.accountBefore {
            let config = claude.configURL.resolvingSymlinksInPath()
            guard case .valid(let target)? = await vault.entry(list(.claude), id: journal.target), let account = target.claudeAccount,
                  let current = fileSnapshot(config), let spliced = Self.splice(account: Data(account.utf8), into: current) else { return false }
            // Only repair an unchanged file from this switch. Older journals can prove a match
            // when the file mirrored the old Keychain and the new OAuth belongs to the target.
            let shadow = claudeShadow
            let expected = journal.keychainAfter == nil ? journal.keychainBefore : journal.shadowBefore
            if let expected, let old = try? Data(contentsOf: shadow), sha256Hex(old) == expected,
               old != keychainNow {
                let matches: Bool
                if journal.keychainAfter != nil {
                    matches = true
                } else if let payload = target.payloadBytes, let tokens = tokenSet(.claude, bytes: payload) {
                    matches = tokens == tokenSet(.claude, bytes: keychainNow)
                } else {
                    matches = false
                }
                if matches { _ = writeFileAtomically(keychainNow, to: shadow) }
            }
            guard writeFileAtomically(spliced, to: config) else { return false }
        }
        removeJournal()
        return true
    }

    /// The tool's name, with the context's when it isn't the default: "Claude Code (Work)".
    private func named(_ tool: Tool) -> String { tool.displayName + (context.flatMap { $0.isDefault ? nil : " (\($0.name))" } ?? "") }

    private func swap(to target: VaultEnvelope, payload: Data, expectingLive: String? = nil) async -> SwitchOutcome {
        let tool = target.tool
        let name = named(tool)
        let live = await adapter(tool).readLive()
        let shadowBefore = tool == .claude ? try? Data(contentsOf: claudeShadow) : nil
        switch live {
        case .unknown:
            return .refused("\(name)'s login can't be read right now, so switching \(name) is paused. Nothing was written — retry in a moment.")
        case .unsupported:
            return .refused("\(name) uses an unsupported storage mode, so switching is paused. Nothing was written.")
        case .notSignedIn, .wiped:
            // Without a live Keychain login, sync-back cannot preserve a file-only sign-in.
            if tool == .claude, shadowBefore?.isEmpty != true, FileManager.default.fileExists(atPath: claudeShadow.path) {
                return .refused("\(name) may have a file-only login in .credentials.json. Sign in to Claude Code with the Keychain unlocked before switching. Nothing was written.")
            }
        case .signedIn(let login) where login.identity.key == target.identityKey:
            return .noOp
        default:
            break
        }
        if let expectingLive {
            guard case .signedIn(let login) = live, login.identity.fileID == expectingLive else {
                return .refused("\(name)'s live login changed since the automatic switch was decided. Nothing was written.")
            }
        }
        // Codex: what auth.json held when it was read, compared again just before the target replaces it.
        var codexStart: Data?
        if tool == .codex {
            if case .signedIn(let login) = live { codexStart = login.bytes } else {
                guard let snapshot = fileSnapshot(codexAuthURL) else {
                    return .refused("\(name)'s login can't be read right now, so switching \(name) is paused. Nothing was written — retry in a moment.")
                }
                codexStart = snapshot
            }
        }
        var outgoing = "the previous login"
        if case .signedIn(let login) = live {
            if !login.label.isEmpty { outgoing = login.label }
            guard faults.failAt != .syncBack, await keepOutgoing(live, login) else {
                return .failed("Switch failed — \(name) still uses \(outgoing)")
            }
        }
        if tool == .codex { return await swapCodex(target, payload: payload, read: live, start: codexStart, outgoing: outgoing) }
        var snapshots: [Snapshot] = []
        var written = await write(target, payload: payload, shadowBefore: shadowBefore, snapshots: &snapshots)
        if written.ok {
            await faults.beforeVerify?()
            written.ok = await verify(target, payload: payload, written: written.claudeKeychain)
        }
        guard written.ok else {
            if await restore(snapshots) {
                if tool == .claude { removeJournal() }
                return .failed("Switch failed — \(name) still uses \(outgoing)")
            }
            if tool == .claude, await settleClaude() {
                return .failed("Switch failed and couldn't be undone, so \(name) now signs in as \(target.label).")
            }
            return .failed("Switch failed and couldn't be fully undone — \(name)'s login may be mixed. Switch again to settle it.")
        }
        if tool == .claude { removeJournal() }
        return notice(target)
    }

    /// auth.json, through a symlink rather than over it: a dotfiles-managed auth.json stays linked.
    private var codexAuthURL: URL { env.liveCodexHome.appending(path: "auth.json").resolvingSymlinksInPath() }

    /// Codex renews its login by rewriting auth.json, under a lock Argus doesn't share, so the target is staged, auth.json
    /// is compared with what the switch read (`start`, nil: absent), and only then renamed in. A change since the read is
    /// never overwritten: the same account renewed is saved back and the switch tried once more; anything else refuses.
    /// A change after the rename is kept too, never undone: putting old bytes back could reinstate a spent refresh token.
    private func swapCodex(_ target: VaultEnvelope, payload: Data, read live: LiveState, start: Data?, outgoing: String,
                           retried: Bool = false) async -> SwitchOutcome {
        let name = named(.codex)
        try? FileManager.default.createDirectory(at: env.liveCodexHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let auth = codexAuthURL
        guard faults.failAt != .writeCodexAuth, let staged = writeStagedFile(payload, besides: auth) else {
            return .failed("Switch failed — \(name) still uses \(outgoing)")
        }
        await faults.beforeCodexCheck?()
        guard fileSnapshot(auth) == .some(start) else {
            unlink(staged.path)
            let fresh = await CodexTool(env: env).readLive()
            if !retried, case .signedIn(let was) = live, case .signedIn(let login) = fresh, login.identity.key == was.identity.key,
               await keepOutgoing(fresh, login) {
                return await swapCodex(target, payload: payload, read: fresh, start: login.bytes, outgoing: outgoing, retried: true)
            }
            return .refused("\(name)'s login changed during the switch. Nothing was written — retry in a moment.")
        }
        guard rename(staged.path, auth.path) == 0 else {
            unlink(staged.path)
            return .failed("Switch failed — \(name) still uses \(outgoing)")
        }
        await faults.beforeVerify?()
        if faults.failAt != .verify, fileSnapshot(auth) == .some(.some(payload)) { return notice(target) }
        if case .signedIn(let login) = await CodexTool(env: env).readLive(), login.identity.key != target.identityKey {
            _ = await keepOutgoing(.signedIn(login), login)
            return .failed("Switch failed — \(name)'s login changed during the switch, so it now uses \(login.label.isEmpty ? "another login" : login.label). Nothing was undone.")
        }
        return .failed("Switch failed — \(name)'s login changed during the switch and was left as it is.")
    }

    /// Step 3: the outgoing login is synced back to its entry in the context's list, or kept there as a new one.
    private func keepOutgoing(_ live: LiveState, _ login: LiveLogin) async -> Bool {
        let list = list(login.identity.tool)
        do {
            if !login.identity.isComplete {
                try await vault.save(live, in: list, origin: .kept, allowIncomplete: true)
            } else if case .valid = await vault.entry(list, id: login.identity.fileID) {
                try await vault.save(live, in: list, origin: .syncBack)
            } else {
                try await vault.save(live, in: list, origin: .kept)
            }
            return true
        } catch let error as VaultError where error.sharedWith != nil {
            // Those exact tokens are already saved, under another account or in another context's list: nothing to keep.
            return true
        } catch {
            return false
        }
    }

    // MARK: - Writes

    private func write(_ target: VaultEnvelope, payload: Data, shadowBefore: Data?, snapshots: inout [Snapshot]) async -> (ok: Bool, claudeKeychain: Data?) {
        switch target.tool {
        case .claude:
            let service = claude.service, account = claude.keychainAccount
            guard faults.failAt != .writeClaudeKeychain, let before = await keychainSnapshot(service, account),
                  let value = Self.claudeItem(target: payload, live: before) else { return (false, nil) }
            let shadow = claudeShadow
            let journal = ClaudeJournal(target: target.identity.fileID, keychainBefore: before.map(sha256Hex),
                                        accountBefore: claude.readAccount().bytes.map(sha256Hex),
                                        keychainAfter: sha256Hex(value), shadowBefore: shadowBefore.map(sha256Hex))
            guard let record = try? JSONEncoder().encode(journal), writeFileAtomically(record, to: journalURL) else { return (false, nil) }
            snapshots.append(.keychain(service: service, account: account, before: before))
            guard await keychain.write(service: service, account: account, value: value) == .written else { return (false, nil) }
            // An existing `.credentials.json` gets the same value so running sessions see its mtime change; never created, best effort.
            if let old = shadowBefore, (try? Data(contentsOf: shadow)) == old {
                snapshots.append(.file(shadow, before: old))
                _ = writeFileAtomically(value, to: shadow)
            }
            let config = claude.configURL.resolvingSymlinksInPath()
            guard faults.failAt != .writeClaudeConfig, let current = fileSnapshot(config),
                  let spliced = Self.splice(account: Data(target.claudeAccount!.utf8), into: current) else { return (false, value) }
            snapshots.append(.file(config, before: current))
            return (writeFileAtomically(spliced, to: config), value)
        case .codex:
            preconditionFailure("Codex switches through swapCodex")
        case .agy:
            guard faults.failAt != .writeAgyKeychain, let before = await keychainSnapshot(AgyTool.service, AgyTool.account) else { return (false, nil) }
            snapshots.append(.keychain(service: AgyTool.service, account: AgyTool.account, before: before))
            guard await keychain.write(service: AgyTool.service, account: AgyTool.account, value: payload) == .written else { return (false, nil) }
            let folder = agyFolder
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let tokenFile = folder.appending(path: "antigravity-oauth-token").resolvingSymlinksInPath()
            guard faults.failAt != .writeAgyTokenFile, let token = agyTokenJSON(payload), let tokenBefore = fileSnapshot(tokenFile) else { return (false, nil) }
            snapshots.append(.file(tokenFile, before: tokenBefore))
            guard writeFileAtomically(token, to: tokenFile) else { return (false, nil) }
            let settings = folder.appending(path: "settings.json").resolvingSymlinksInPath()
            guard faults.failAt != .writeAgySettings, let settingsBefore = fileSnapshot(settings) else { return (false, nil) }
            guard let old = settingsBefore else { return (true, nil) }
            guard var json = jsonObject(old) else { return (false, nil) }
            guard json.removeValue(forKey: "modelProvider") != nil else { return (true, nil) }
            snapshots.append(.file(settings, before: old))
            guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
                return (false, nil)
            }
            return (writeFileAtomically(data, to: settings), nil)
        }
    }

    private var agyFolder: URL { env.home.appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory) }

    /// The Keychain value before the write (nil inside: no item); nil when it can't be read.
    private func keychainSnapshot(_ service: String, _ account: String) async -> Data?? {
        switch await keychain.read(service: service, account: account) {
        case .found(let data): .some(data)
        case .notFound: .some(nil)
        case .unknown: nil
        }
    }

    /// The file's bytes before the write (nil inside: absent); nil when it exists but can't be read.
    private func fileSnapshot(_ url: URL) -> Data?? {
        guard FileManager.default.fileExists(atPath: url.path) else { return .some(nil) }
        return (try? Data(contentsOf: url)).map { .some($0) }
    }

    /// The target's Keychain JSON with Claude Code's MCP and plugin keys taken from the live item (removed when absent live).
    static func claudeItem(target: Data, live: Data?) -> Data? {
        guard var item = jsonObject(target) else { return nil }
        let liveItem = live.flatMap(jsonObject) ?? [:]
        for key in mcpKeys { item[key] = liveItem[key] }
        if NSDictionary(dictionary: item).isEqual(to: jsonObject(target)!) { return target }
        return try? JSONSerialization.data(withJSONObject: item, options: [.withoutEscapingSlashes])
    }

    /// The config text with only the `oauthAccount` value replaced (inserted as the first member when absent).
    static func splice(account: Data, into config: Data?) -> Data? {
        guard let config else { return Data("{\"oauthAccount\":".utf8) + account + Data("}\n".utf8) }
        guard jsonObject(config) != nil else { return nil }
        var bytes = [UInt8](config)
        if let range = topLevelValueRange(of: "oauthAccount", in: config) {
            bytes.replaceSubrange(range, with: account)
            return Data(bytes)
        }
        guard let open = bytes.firstIndex(of: UInt8(ascii: "{")) else { return nil }
        let empty = (jsonObject(config)?.isEmpty ?? true)
        bytes.insert(contentsOf: Data("\"oauthAccount\":".utf8) + account + Data((empty ? "" : ",").utf8), at: open + 1)
        return Data(bytes)
    }

    /// agy's token file content: the decoded JSON inside the Keychain envelope, byte for byte.
    private func agyTokenJSON(_ payload: Data) -> Data? {
        let text = String(decoding: payload, as: UTF8.self)
        if text.hasPrefix("go-keyring-base64:") { return Data(base64Encoded: String(text.dropFirst("go-keyring-base64:".count))) }
        if text.hasPrefix("go-keyring-encoded:") { return hexData(String(text.dropFirst("go-keyring-encoded:".count))) }
        return jsonObject(payload) != nil ? payload : nil
    }

    // MARK: - Verify and restore

    private func verify(_ target: VaultEnvelope, payload: Data, written: Data?) async -> Bool {
        let ok: Bool
        switch target.tool {
        case .claude:
            let readBack = await keychain.read(service: claude.service, account: claude.keychainAccount)
            let account = claude.readAccount().value as NSDictionary?
            let expected = (try? JSONSerialization.jsonObject(with: Data(target.claudeAccount!.utf8))) as? NSDictionary
            ok = written != nil && readBack == .found(written!) && account != nil && account == expected
        case .codex:
            preconditionFailure("Codex switches through swapCodex")
        case .agy:
            guard case .signedIn(let login) = await AgyTool(env: env).readLive(),
                  let file = try? Data(contentsOf: agyFolder.appending(path: "antigravity-oauth-token")),
                  let expected = agyTokenJSON(payload).flatMap(jsonObject) else { return false }
            ok = login.identity.key == target.identityKey && jsonObject(file).map { NSDictionary(dictionary: $0) } == NSDictionary(dictionary: expected)
        }
        return ok && faults.failAt != .verify
    }

    /// Puts every snapshot back, newest first, trying each even after one fails. -> whether all went back.
    private func restore(_ snapshots: [Snapshot]) async -> Bool {
        var ok = !faults.failRestore
        guard ok else { return false }
        for snapshot in snapshots.reversed() {
            switch snapshot {
            case .keychain(let service, let account, let before?):
                ok = await keychain.write(service: service, account: account, value: before) == .written && ok
            case .keychain(let service, let account, nil):
                ok = await keychain.delete(service: service, account: account) == .written && ok
            case .file(let url, let before?):
                ok = writeFileAtomically(before, to: url) && ok
            case .file(let url, nil):
                ok = ((try? FileManager.default.removeItem(at: url)) != nil || !FileManager.default.fileExists(atPath: url.path)) && ok
            }
        }
        return ok
    }

    // MARK: - Notice

    private func notice(_ target: VaultEnvelope) -> SwitchOutcome {
        let email = target.label, name = named(target.tool)
        switch target.tool {
        case .claude:
            return .switched(notice: "\(name) now signs in as \(email). New sessions use it; running ones follow within about 30 s.", daemonRunning: false)
        case .agy:
            return .switched(notice: "\(name) now signs in as \(email) from its next session.", daemonRunning: false)
        case .codex:
            let lines = processes.lines(), isDefault = env.contextPaths[.codex] == nil
            // This home's daemon only; the default home also takes one from a Codex too old to record its pid.
            let daemon = CodexProcesses.daemonRunning(lines, codexHome: env.liveCodexHome, orAny: isDefault)
            // The desktop app runs from the default home, so only a default switch leaves it behind.
            let desktop = isDefault && CodexProcesses.desktopAppRunning(lines)
            // The app-server is restarted by the caller (AccountCommands); only the desktop app is left to name.
            // Codex won't renew a login auth.json no longer holds: a process still on the old one asks to sign in again.
            let suffix = " Any Codex session that still has the previous account asks to sign in again; reopen it."
                + (desktop ? " The running Codex desktop app still has the previous account: quit and reopen it." : "")
            return .switched(notice: "\(name) now signs in as \(email).\(suffix)", daemonRunning: daemon)
        }
    }
}
