import Foundation
import Observation

public enum SaveResult: Sendable, Equatable {
    case saved(email: String), updated(email: String), refused(String)

    /// The banner text for this result.
    public var message: String {
        switch self {
        case .saved(let email): "Saved \(email)."
        case .updated(let email): "Updated the saved login for \(email)."
        case .refused(let reason): reason
        }
    }
}

/// What a context is busy with, from the click until its result shows: its other account buttons wait meanwhile.
public enum PendingAction: Sendable, Equatable {
    case saving, restoring
    case switching(AccountKey), removing(AccountKey)
    /// A switch just ended, `ok` when the account is live now; it shows for `AccountCommands.settleTime`, so a second
    /// click can't follow at once, whichever way it went.
    case switched(AccountKey, ok: Bool)

    /// The pressed button's label meanwhile.
    public var text: String {
        switch self {
        case .saving: "Saving…"
        case .restoring: "Restoring…"
        case .switching: "Switching…"
        case .removing: "Removing…"
        case .switched(_, let ok): ok ? "Switched" : "Not switched"
        }
    }
}

/// What the popover and the manager do to accounts: save, switch, dismiss.
@MainActor @Observable public final class AccountCommands {
    @ObservationIgnored let state: AppState
    @ObservationIgnored let poller: Poller
    @ObservationIgnored let vault: Vault
    @ObservationIgnored let tools: [Tool: any ToolAdapter]
    @ObservationIgnored let switcher: Switcher
    /// Restarts the Codex app-server daemon of that context's home; nil on success, else why not.
    @ObservationIgnored let restartDaemon: (@Sendable (ToolContext) async -> String?)?
    /// The Codex context the last switch was into: what Restart restarts.
    @ObservationIgnored private var restartContext = ToolContext.default(.codex)

    /// The last switch or save result, until dismissed.
    public private(set) var notice: String?
    /// The notice offers Restart for a running Codex app-server.
    public private(set) var offersRestart = false
    /// The notice reports something that went wrong (a refusal, a failure), not a success.
    public private(set) var noticeIsProblem = false
    /// The latest app-server restart; only its result is shown.
    @ObservationIgnored private var restartID = 0
    /// A short-lived hint, e.g. after a refresh that came too soon; it clears itself.
    public private(set) var hint: String?
    @ObservationIgnored private var hintTimer: Task<Void, Never>?
    /// Context → the live identity key "Later" was pressed for.
    public private(set) var dismissedUnsaved: [ToolContext: String] = [:]
    /// The last removed entry's raw bytes, held only while Undo is possible.
    @ObservationIgnored private var removed: RemovedEntry?
    private var removedEmail: String?
    /// Per context: the save, switch, remove or undo under way there, or the switch that just ended.
    public private(set) var pending: [ToolContext: PendingAction] = [:]
    /// How long a finished switch stays `.switched`.
    @ObservationIgnored let settleTime: Duration
    @ObservationIgnored private var settling: [ToolContext: Task<Void, Never>] = [:]

    public init(state: AppState, poller: Poller, vault: Vault, tools: [any ToolAdapter], switcher: Switcher,
                settleTime: Duration = .seconds(2), restartDaemon: (@Sendable (ToolContext) async -> String?)? = nil) {
        self.state = state
        self.poller = poller
        self.vault = vault
        self.tools = Dictionary(tools.map { ($0.tool, $0) }, uniquingKeysWith: { first, _ in first })
        self.switcher = switcher
        self.settleTime = settleTime
        self.restartDaemon = restartDaemon
    }

    private func begin(_ action: PendingAction, in context: ToolContext) {
        settling.removeValue(forKey: context)?.cancel()
        pending[context] = action
    }

    /// The switch's end shows on its row, its context's buttons still held, then clears itself.
    private func settle(_ key: AccountKey, in context: ToolContext, ok: Bool) {
        pending[context] = .switched(key, ok: ok)
        let wait = settleTime
        settling[context] = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            settling[context] = nil
            pending[context] = nil
        }
    }

    /// Reads the context's live login and saves it into the context's list, inside the tool's exclusive section.
    public func save(_ context: ToolContext) async -> SaveResult {
        guard let adapter = tools[context.tool]?.scoped(to: context) else { return .refused("not signed in") }
        begin(.saving, in: context)
        defer { pending[context] = nil }
        let result = await vault.saveLive(adapter, in: context)
        await poller.reloadVault()
        if case .refused = result { show(result.message, problem: true) } else { show(result.message) }
        return result
    }

    /// Switches `context` to the account. The notice shows as soon as the switch settles; the live refresh, which a
    /// running batch can hold up, comes after. `automatic`: auto-switch's, refused unless `expectingLive` is still live;
    /// its notice says so, and a Codex app-server restart follows the setting and doesn't hold it up.
    public func switchTo(_ key: AccountKey, in context: ToolContext, automatic: Bool = false, expectingLive: String? = nil,
                         stillWanted: (@Sendable () async -> Bool)? = nil) async -> SwitchOutcome {
        begin(.switching(key), in: context)
        // Auto-switch readied its target already (`Poller.freshen`).
        if !automatic, key.tool == .codex, let why = await poller.readyToSwitch(key, in: context) {
            settle(key, in: context, ok: false)
            show(why, problem: true)
            return .refused(why)
        }
        let outcome = await switcher.switchTo(key, in: context, alongside: state.contexts(key.tool), expectingLive: expectingLive,
                                              stillWanted: stillWanted)
        await poller.reloadVault()
        // Only this tool's stores changed; rereading another could wait behind that tool's own queued work.
        await poller.rereadLive([key.tool])
        let ok = switch outcome {
        case .switched, .noOp: true
        case .refused, .failed: false
        }
        settle(key, in: context, ok: ok)
        guard case .switched(let switched, let daemonRunning) = outcome else {
            if case .refused(let text) = outcome { show((automatic ? "Auto-switch: " : "") + text, problem: true) }
            if case .failed(let text) = outcome { show((automatic ? "Auto-switch: " : "") + text, problem: true) }
            return outcome
        }
        let cap = expectingLive.map { state.autoSwitch.threshold(for: AccountKey(tool: key.tool, id: $0)) } ?? state.autoSwitch.threshold
        let text = automatic ? "Auto-switched at \(cap)% used. " + switched : switched
        let refresh = Task { await poller.refreshLive() }
        if key.tool == .codex { restartContext = context }
        if daemonRunning, restartDaemon != nil {
            if !automatic {
                await restartCodexDaemon(after: text)
            } else if state.autoSwitch.restartCodex {
                // Codex drains running turns first (up to minutes): auto-switch doesn't wait for it.
                Task { await restartCodexDaemon(after: text, in: context) }
            } else {
                show(text + " The Codex app-server still uses the previous account until it restarts.", offersRestart: true)
            }
        } else {
            show(text)
        }
        await refresh.value
        return outcome
    }

    /// "Refresh live accounts"; a refresh that sends nothing says why for a few seconds.
    public func refreshLive() async {
        if let deferral = await poller.refreshLive() { flash(deferral) }
    }

    /// An account row's refresh.
    public func refresh(_ key: AccountKey) async {
        if let deferral = await poller.refresh(key) { flash(deferral) }
    }

    private func flash(_ deferral: RefreshDeferral) {
        hint = PopoverText.refreshHint(deferral, now: state.now(), timeZone: .current)
        hintTimer?.cancel()
        hintTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.hint = nil
        }
    }

    /// Hides the context's unsaved banner until its live identity changes.
    public func later(_ context: ToolContext) {
        if case .signedIn(let login) = state.liveState(context) { dismissedUnsaved[context] = login.identity.key }
    }

    public func dismissNotice() {
        notice = nil
        offersRestart = false
        noticeIsProblem = false
    }

    /// Restarts the running Codex app-server so it picks up the new login; `lead` is the switch notice it follows.
    /// A failure offers Restart again; a notice shown meanwhile is left in place.
    /// `context`: the Codex home to restart; by default the last switched one (what the notice's Restart means).
    public func restartCodexDaemon(after lead: String? = nil, in context: ToolContext? = nil) async {
        guard let restartDaemon else { return }
        let home = context ?? restartContext
        restartID += 1
        let id = restartID
        let prefix = lead.map { $0 + " " } ?? ""
        let pending = prefix + "Restarting the Codex app-server so open sessions move over; a running reply gets up to a minute to finish."
        show(pending)
        let failure = await restartDaemon(home)
        guard id == restartID, notice == pending else { return }
        if let failure {
            show(prefix + "The Codex app-server didn't restart (\(failure)), so it still uses the previous account.", offersRestart: true, problem: true)
        } else {
            show(prefix + "Restarted the Codex app-server; open sessions reconnect on their own.")
        }
    }

    private func show(_ text: String, offersRestart: Bool = false, problem: Bool = false) {
        notice = text
        self.offersRestart = offersRestart
        noticeIsProblem = problem
    }
}

extension AccountCommands {
    /// "Removed <email>. Its saved login file was deleted." while Undo is possible.
    public var undoBanner: String? { removedEmail.map { "Removed \($0). Its saved login file was deleted." } }

    /// Deletes the saved login from the context's list inside the tool's exclusive section, keeping its raw bytes for Undo.
    public func remove(_ key: AccountKey, in context: ToolContext) async {
        closeUndo()
        begin(.removing(key), in: context)
        defer { pending[context] = nil }
        let email: String = if case .valid(let e)? = state.saved(context).first(where: { $0.id == key.id }), !e.label.isEmpty {
            e.label
        } else {
            "Unknown account"
        }
        let vault = vault
        do {
            removed = try await vault.exclusive(key.tool) { try await vault.remove(context, id: key.id) }
            removedEmail = email
        } catch let error as VaultError {
            show(error.reason, problem: true)
        } catch {}
        await poller.reloadVault()
    }

    /// Writes the removed bytes back unless an entry with that id exists by now; the banner closes then. When the tool
    /// is busy in another process (argus-cli) or the write fails, the bytes and the banner stay for another try.
    public func undo() async {
        guard let entry = removed, let email = removedEmail else { return }
        closeUndo()
        begin(.restoring, in: entry.context)
        defer { pending[entry.context] = nil }
        let vault = vault
        do {
            _ = try await vault.exclusive(entry.tool) { try await vault.restore(entry) }
        } catch {
            removed = entry
            removedEmail = email
            show((error as? VaultError)?.reason ?? "Couldn't restore \(email).", problem: true)
        }
        await poller.reloadVault()
    }

    /// Drops the held bytes; Undo is no longer possible.
    public func closeUndo() {
        removed = nil
        removedEmail = nil
    }

    /// 7, 10 or 15 minutes: persisted, and the poll loop's next sleep uses it.
    public func setInterval(_ minutes: Int) {
        guard AppState.intervals.contains(minutes) else { return }
        state.defaults.set(minutes, forKey: AppState.intervalKey)
        state.intervalMinutes = minutes
        poller.intervalDidChange()
    }
}

extension AccountCommands {
    /// Adds a context for `tool` at `path`, as the shell exports it (a leading `~/` is expanded, as the shell does);
    /// an empty name takes the folder's. -> why not, else nil. Its saved list and live login are read at once (no network).
    public func addContext(_ tool: Tool, path rawPath: String, name rawName: String) async -> String? {
        do {
            _ = try await state.addContext(tool, path: rawPath, name: rawName, home: switcher.env.home, codexHome: switcher.env.codexHome, vault: vault)
        } catch let error as ContextError {
            return error.message
        } catch {
            return "\(error)"
        }
        // A path added before brings back the list it had.
        await poller.reloadVault()
        await poller.rereadLive([tool])
        return nil
    }

    /// Moves `context` before `target` in its tool's order, or to the end when it is nil. -> why not, else nil.
    public func moveContext(_ context: ToolContext, before target: ToolContext?) async -> String? {
        do {
            try await state.moveContext(context, before: target, vault: vault)
        } catch {
            return "\(error)"
        }
        return nil
    }

    /// Forgets an added context. Its folder, its logins and its saved-login files are left alone; Argus stops reading
    /// and renewing them until the same path is added again. -> why not, else nil.
    public func removeContext(_ context: ToolContext) async -> String? {
        guard !context.isDefault else { return nil }
        let tool = context.tool
        // A switch there cut short is finished while the context is still known.
        if tool == .claude { await switcher.settleInterruptedSwitch(contexts: [context]) }
        do {
            try await state.removeContext(context, vault: vault)
        } catch {
            return "\(error)"
        }
        return nil
    }
}
