import Foundation

// Auto-switch (F-11, ADR-0007): when a profile's live account reaches the threshold on its 5h or 7d window, the profile
// is switched to the saved account in its own list with the most room left. It runs in the app only, while it runs.

/// The owner's auto-switch choices, kept in the app's defaults (argus-cli reads the skip list).
public struct AutoSwitchSettings: Sendable, Equatable {
    /// The tools auto-switch watches; none until the owner turns one on.
    public var tools: Set<Tool> = []
    /// Used % at which the live account is switched away from: one of `thresholds`.
    public var threshold = 98
    /// Also count per-model weekly windows (Claude's "Fable 7d", agy's other groups), not only the account-wide 5h/7d.
    public var modelWindows = false
    /// Restart a running Codex app-server after an automatic switch, as a manual one does.
    public var restartCodex = true
    /// Saved accounts auto-switch never switches to, as `skipKey(context, accountID)`.
    public var skipped: Set<String> = []
    /// Accounts with their own cap (one of `thresholds`), as `capKey(key)`; it wins over `threshold` in every profile.
    public var caps: [String: Int] = [:]

    public static let thresholds = [80, 90, 95, 98]

    public init() {}

    static let toolsKey = "autoSwitch.tools", thresholdKey = "autoSwitch.threshold", modelWindowsKey = "autoSwitch.modelWindows"
    static let restartCodexKey = "autoSwitch.restartCodex", skippedKey = "autoSwitch.skipped", capsKey = "autoSwitch.caps"

    public init(defaults: UserDefaults) {
        tools = Set((defaults.stringArray(forKey: Self.toolsKey) ?? []).compactMap(Tool.init(rawValue:)))
        let stored = defaults.integer(forKey: Self.thresholdKey)
        threshold = Self.thresholds.contains(stored) ? stored : 98
        modelWindows = defaults.bool(forKey: Self.modelWindowsKey)
        restartCodex = defaults.object(forKey: Self.restartCodexKey) as? Bool ?? true
        skipped = Set(defaults.stringArray(forKey: Self.skippedKey) ?? [])
        caps = (defaults.dictionary(forKey: Self.capsKey) as? [String: Int] ?? [:]).filter { Self.thresholds.contains($0.value) }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(tools.map(\.rawValue).sorted(), forKey: Self.toolsKey)
        defaults.set(threshold, forKey: Self.thresholdKey)
        defaults.set(modelWindows, forKey: Self.modelWindowsKey)
        defaults.set(restartCodex, forKey: Self.restartCodexKey)
        defaults.set(skipped.sorted(), forKey: Self.skippedKey)
        defaults.set(caps, forKey: Self.capsKey)
    }

    /// A skip is per profile: an account can be a target in one profile and not another.
    public static func skipKey(_ context: ToolContext, _ accountID: String) -> String { "\(context.tool.rawValue)|\(context.id)|\(accountID)" }

    public func isSkipped(_ accountID: String, in context: ToolContext) -> Bool { skipped.contains(Self.skipKey(context, accountID)) }

    /// A cap belongs to the account (its subscription), so it holds in every profile that saves it.
    public static func capKey(_ key: AccountKey) -> String { "\(key.tool.rawValue)|\(key.id)" }

    /// The account's own cap, if it has one.
    public func cap(_ key: AccountKey) -> Int? { caps[Self.capKey(key)] }

    /// Used % at which this account counts as full: its own cap, else the global threshold.
    public func threshold(for key: AccountKey) -> Int { cap(key) ?? threshold }
}

/// What auto-switch last did or found for a profile: its line in the manager.
public enum AutoSwitchStatus: Sendable, Equatable {
    case switched(from: String, to: String, at: Date)
    /// The live account is at the threshold and no saved account has room; `nextReset` is when the live one frees up.
    case exhausted(nextReset: Date?)
    /// A switch failed and was rolled back; auto-switch leaves the profile alone until its live login changes.
    case paused(String)

    public func text(now: Date, timeZone: TimeZone = .current) -> String {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = timeZone
        clock.dateFormat = "HH:mm"
        switch self {
        case .switched(let from, let to, let at): return "Auto-switched from \(Self.name(from)) to \(Self.name(to)) at \(clock.string(from: at))."
        case .exhausted(let reset?): return "Auto-switch: no saved account has room; the live one resets at \(clock.string(from: reset))."
        case .exhausted(nil): return "Auto-switch: no saved account has room."
        case .paused(let why): return "Auto-switch paused here until the live login changes: \(why)"
        }
    }

    private static func name(_ email: String) -> String {
        let local = email.prefix { $0 != "@" }
        return local.isEmpty ? email : String(local)
    }
}

public enum AutoSwitchDecision: Sendable, Equatable {
    case none
    /// The live account is within the margin of the threshold, or past it during the cooldown: read it again soon.
    case watch
    case switchTo(AccountKey)
    case exhausted(nextReset: Date?)
}

/// The decision, as a pure function of one profile's snapshot.
public enum AutoSwitchPolicy {
    /// A target sits at least this many points under the threshold on every considered window.
    public static let margin = 10
    /// No automatic switch within this long of the live account changing (a manual, CLI or automatic switch).
    public static let cooldown: TimeInterval = 300
    /// The live reading must be this fresh; at the switch, the target's too.
    public static let maxAge: TimeInterval = 420

    /// - Parameters:
    ///   - excluded: account ids that may not be targets here (skipped, barred after a refusal, live in another profile).
    ///   - targetMaxAge: at the switch, the target's reading must be this fresh; nil while only looking.
    ///   - freshSince: readings fetched before this (the last wake) count as unread.
    ///   - waitForUnread: while a batch is still reading, a possible target without a fresh reading holds the switch back.
    public static func decide(_ snapshot: ToolSnapshot, settings: AutoSwitchSettings, excluded: Set<String>, lastLiveChange: Date?,
                              now: Date, targetMaxAge: TimeInterval? = nil, freshSince: Date? = nil,
                              waitForUnread: Bool = false) -> AutoSwitchDecision {
        func fresh(_ a: AccountSnapshot) -> Bool {
            guard !a.stale, let fetched = a.reading?.fetchedAt else { return false }
            return freshSince.map { fetched >= $0 } ?? true
        }
        guard settings.tools.contains(snapshot.tool), case .signedIn(let login)? = snapshot.live, login.identity.isComplete,
              let live = snapshot.accounts.first(where: \.isLive), fresh(live), let fetched = live.reading?.fetchedAt,
              now.timeIntervalSince(fetched) <= maxAge, let liveUsed = used(live, settings) else { return .none }
        // Each account is full at its own cap, else the global threshold: the live one leaves at its cap, and a target
        // must sit the margin under its own.
        let threshold = settings.threshold(for: live.key)
        guard liveUsed >= threshold - margin else { return .none }
        let candidates = snapshot.accounts.filter { a in
            guard !a.isLive, a.isSaved, a.flag == .ok, fresh(a), !excluded.contains(a.key.id), let reading = a.reading,
                  let used = used(a, settings), used <= settings.threshold(for: a.key) - margin else { return false }
            return targetMaxAge.map { now.timeIntervalSince(reading.fetchedAt) <= $0 } ?? true
        }
        // A possible target not read since launch or wake: early in a batch the live account comes first, after a wake
        // the old numbers may have reset.
        let unread = snapshot.accounts.contains { a in
            !a.isLive && a.isSaved && a.flag == .ok && !excluded.contains(a.key.id) && (!fresh(a) || used(a, settings) == nil)
        }
        guard let best = candidates.max(by: { rank($0, settings) < rank($1, settings) }) else {
            guard liveUsed >= threshold else { return .none }
            return unread ? .watch : .exhausted(nextReset: nextReset(live, settings))
        }
        guard liveUsed >= threshold, lastLiveChange.map({ now.timeIntervalSince($0) >= cooldown }) ?? true,
              !(waitForUnread && unread) else { return .watch }
        return .switchTo(best.key)
    }

    /// The windows that count: the first group's 5h and 7d (the account-wide ones; agy's main model group), plus every
    /// other group's with `modelWindows`. A window the account doesn't report adds no constraint.
    static func windows(_ account: AccountSnapshot, _ settings: AutoSwitchSettings) -> [AllowanceWindow] {
        guard let groups = account.reading?.groups, let base = groups.first else { return [] }
        return (settings.modelWindows ? groups : [base]).flatMap { [$0.fiveHour, $0.sevenDay].compactMap { $0 } }
    }

    /// The highest used %, rounded as the app shows it; nil with no window at all (nothing known).
    static func used(_ account: AccountSnapshot, _ settings: AutoSwitchSettings) -> Int? {
        windows(account, settings).map { Int($0.used.rounded()) }.max()
    }

    /// Most room left before the account's own cap on its tightest window, then on the 7-day one, then by email.
    private struct Rank: Comparable {
        let room: Int, weekRoom: Int, label: String, id: String
        static func < (a: Rank, b: Rank) -> Bool {
            (a.room, a.weekRoom, b.label, b.id) < (b.room, b.weekRoom, a.label, a.id)
        }
    }

    private static func rank(_ a: AccountSnapshot, _ settings: AutoSwitchSettings) -> Rank {
        let week = a.reading?.groups.first?.sevenDay.map { Int($0.remaining.rounded()) } ?? 100
        return Rank(room: settings.threshold(for: a.key) - (used(a, settings) ?? 100), weekRoom: week, label: a.label.lowercased(), id: a.key.id)
    }

    /// When the live account's windows at the threshold reset; the latest of them, since all must clear.
    private static func nextReset(_ live: AccountSnapshot, _ settings: AutoSwitchSettings) -> Date? {
        windows(live, settings).filter { Int($0.used.rounded()) >= settings.threshold(for: live.key) }.compactMap(\.resetsAt).max()
    }
}

/// Runs the policy on the live readings the Poller delivers, and switches through `AccountCommands`, so an automatic
/// switch has every guard a manual one has. One evaluation per tool at a time; nothing here sends a request the
/// Poller's gaps and backoffs don't allow.
@MainActor public final class AutoSwitcher {
    let state: AppState
    let poller: Poller
    let commands: AccountCommands
    let sleeper: any Sleeper
    let now: @Sendable () -> Date
    /// Posts a macOS notification (title, body); the app target supplies it.
    let notify: (String, String) -> Void

    private var lastLive: [ToolContext: String] = [:]
    private var lastChange: [ToolContext: Date] = [:]
    /// Per profile: targets refused lately, and until when they are left out.
    private var barred: [ToolContext: [String: Date]] = [:]
    /// Per profile: the live account a failed switch left, which pauses the profile while it stays live.
    private var pausedOn: [ToolContext: String] = [:]
    private var running: Set<Tool> = []
    private var again: Set<Tool> = []
    /// Per profile: the live account being read again near the threshold, and the loop doing it.
    private var watching: [ToolContext: (id: String, task: Task<Void, Never>)] = [:]
    /// Profiles whose exhausted episode was already notified.
    private var notifiedExhausted: Set<ToolContext> = []
    /// The last wake: readings fetched before it count as unread.
    private var wokeAt: Date?

    /// A refused target is left out this long (not for a busy lock, which is retried).
    static let barTime: TimeInterval = 900

    public init(state: AppState, poller: Poller, commands: AccountCommands, sleeper: any Sleeper = TaskSleeper(),
                now: @escaping @Sendable () -> Date = { Date() }, notify: @escaping (String, String) -> Void = { _, _ in }) {
        self.state = state
        self.poller = poller
        self.commands = commands
        self.sleeper = sleeper
        self.now = now
        self.notify = notify
        poller.onReading = { [weak self] key in self?.readingArrived(key) }
        // A switch held back while a batch read its targets is taken once the batch is done.
        poller.onBatchEnd = { [weak self] in self?.reevaluateAll() }
    }

    /// After sleep, nothing is decided on readings from before it.
    public func didWake() {
        wokeAt = now()
    }

    /// The profiles whose live account is being read again near the threshold.
    public var watchedProfiles: [ToolContext] { Array(watching.keys) }

    // MARK: Settings

    public var settings: AutoSwitchSettings { state.autoSwitch }

    public func setEnabled(_ tool: Tool, _ on: Bool) {
        change { if on { $0.tools.insert(tool) } else { $0.tools.remove(tool) } }
        if on { Task { await evaluate(tool) } } else { stopWatching(tool) }
    }

    public func setThreshold(_ percent: Int) {
        guard AutoSwitchSettings.thresholds.contains(percent) else { return }
        change { $0.threshold = percent }
        reevaluateAll()
    }

    public func setModelWindows(_ on: Bool) {
        change { $0.modelWindows = on }
        reevaluateAll()
    }

    public func setRestartCodex(_ on: Bool) { change { $0.restartCodex = on } }

    /// The account's own cap (one of `thresholds`), or nil to follow the global one.
    public func setCap(_ key: AccountKey, _ percent: Int?) {
        guard percent.map(AutoSwitchSettings.thresholds.contains) ?? true else { return }
        change { $0.caps[AutoSwitchSettings.capKey(key)] = percent }
        if settings.tools.contains(key.tool) { Task { await evaluate(key.tool) } }
    }

    public func setSkipped(_ accountID: String, in context: ToolContext, _ skipped: Bool) {
        let key = AutoSwitchSettings.skipKey(context, accountID)
        change { if skipped { $0.skipped.insert(key) } else { $0.skipped.remove(key) } }
        if settings.tools.contains(context.tool) { Task { await evaluate(context.tool) } }
    }

    private func change(_ edit: (inout AutoSwitchSettings) -> Void) {
        var settings = state.autoSwitch
        edit(&settings)
        state.autoSwitch = settings
        settings.save(to: state.defaults)
    }

    private func reevaluateAll() {
        for tool in settings.tools { Task { await evaluate(tool) } }
    }

    // MARK: Evaluation

    /// A reading arrived: the tool is evaluated after the fetch that delivered it, never inside it. A saved account's
    /// counts too: in a batch the live accounts are read first, so their targets' readings come after.
    func readingArrived(_ key: AccountKey) {
        guard settings.tools.contains(key.tool) else { return }
        Task { await evaluate(key.tool) }
    }

    /// Every profile of the tool, one after another; a call while one runs makes it run once more after.
    public func evaluate(_ tool: Tool) async {
        guard !running.contains(tool) else {
            again.insert(tool)
            return
        }
        running.insert(tool)
        defer { running.remove(tool) }
        repeat {
            again.remove(tool)
            forgetRemovedProfiles(tool)
            for context in state.contexts(tool) { await evaluate(context) }
        } while again.contains(tool)
    }

    private func evaluate(_ context: ToolContext) async {
        let snapshot = state.snapshot(context)
        let liveID: String? = if case .signedIn(let login)? = snapshot.live { login.identity.fileID } else { nil }
        noteLive(liveID, in: context)
        guard settings.tools.contains(context.tool), pausedOn[context] == nil, let liveID else {
            stopWatching(context)
            clearExhausted(context)
            return
        }
        guard commands.pending[context] == nil else { return }
        switch AutoSwitchPolicy.decide(snapshot, settings: settings, excluded: excluded(context, liveID: liveID),
                                       lastLiveChange: lastChange[context], now: now(), freshSince: wokeAt,
                                       waitForUnread: poller.isBatchRunning) {
        case .none:
            stopWatching(context)
            // Only a fresh reading under the threshold ends an exhausted spell; a failed fetch doesn't.
            if snapshot.accounts.first(where: \.isLive).map({ !$0.stale }) ?? true { clearExhausted(context) }
        case .watch:
            watch(context, liveID: liveID)
        case .exhausted(let reset):
            watch(context, liveID: liveID)
            state.autoStatus[context] = .exhausted(nextReset: reset)
            if notifiedExhausted.insert(context).inserted {
                notify("\(Self.named(context)) is nearly out", AutoSwitchStatus.exhausted(nextReset: reset).text(now: now()))
            }
        case .switchTo(let target):
            stopWatching(context)
            await commit(target, in: context, from: liveID)
        }
    }

    /// Readies the target's own copy here (renewed when due, read through it), checks the decision again on fresh
    /// readings and live logins, then switches, refused if the live login changed meanwhile (a manual or argus-cli
    /// switch) or auto-switch no longer wants it once the tool's lock is held. Whatever stops it short, the live account
    /// stays watched, so it is tried again at its next reading; a copy that can't be used is left out for a while.
    private func commit(_ target: AccountKey, in context: ToolContext, from liveID: String) async {
        switch await poller.freshen(target, in: context) {
        case .ready: break
        case .notNow: return watch(context, liveID: liveID)
        case .unusable:
            bar(target.id, in: context)
            again.insert(context.tool)   // the next best target, now
            return
        }
        // Another profile may have signed in meanwhile: its live login is read again (local stores only).
        await poller.rereadLive([context.tool])
        let snapshot = state.snapshot(context)
        guard commands.pending[context] == nil, settings.tools.contains(context.tool),
              AutoSwitchPolicy.decide(snapshot, settings: settings, excluded: excluded(context, liveID: liveID), lastLiveChange: lastChange[context],
                                      now: now(), targetMaxAge: AutoSwitchPolicy.maxAge, freshSince: wokeAt) == .switchTo(target) else {
            return watch(context, liveID: liveID)
        }
        let from = snapshot.accounts.first(where: \.isLive)?.label ?? ""
        let to = snapshot.accounts.first { $0.key == target }?.label ?? ""
        let stillWanted: @Sendable () async -> Bool = { [weak self] in
            await MainActor.run { self?.stillWants(target, in: context) ?? false }
        }
        switch await commands.switchTo(target, in: context, automatic: true, expectingLive: liveID, stillWanted: stillWanted) {
        case .switched:
            state.autoStatus[context] = .switched(from: from, to: to, at: now())
            notifiedExhausted.remove(context)
            notify("Auto-switched \(Self.named(context))", "From \(from) to \(to).")
        case .noOp:
            break
        case .refused:
            // Locks, an unreadable login, a live change: all pass. The watch tries again at the next reading.
            watch(context, liveID: liveID)
        case .failed(let why):
            pausedOn[context] = liveID
            state.autoStatus[context] = .paused(why)
            notify("Auto-switch paused for \(Self.named(context))", why)
        }
    }

    /// Checked inside the tool's lock, just before writing: the owner may have turned the tool off or skipped the target
    /// while the switch waited.
    private func stillWants(_ target: AccountKey, in context: ToolContext) -> Bool {
        settings.tools.contains(context.tool) && !settings.isSkipped(target.id, in: context) && pausedOn[context] == nil
            && state.contexts(context.tool).contains(context)
    }

    private func clearExhausted(_ context: ToolContext) {
        notifiedExhausted.remove(context)
        if case .exhausted? = state.autoStatus[context] { state.autoStatus[context] = nil }
    }

    /// A removed profile's watch, bars and states go with it.
    private func forgetRemovedProfiles(_ tool: Tool) {
        let current = Set(state.contexts(tool))
        for context in Set(watching.keys).union(lastLive.keys).union(state.autoStatus.keys) where context.tool == tool && !current.contains(context) {
            stopWatching(context)
            lastLive[context] = nil
            lastChange[context] = nil
            barred[context] = nil
            pausedOn[context] = nil
            notifiedExhausted.remove(context)
            state.autoStatus[context] = nil
        }
    }

    private func excluded(_ context: ToolContext, liveID: String) -> Set<String> {
        let tool = context.tool, date = now()
        var ids = Set(state.saved(context).map(\.id).filter { settings.isSkipped($0, in: context) })
        ids.formUnion((barred[context] ?? [:]).filter { $0.value > date }.keys)
        // Two profiles draining one account's allowance isn't room: an account live elsewhere is no target.
        for other in state.contexts(tool) where other != context {
            if case .signedIn(let login)? = state.liveState(other) { ids.insert(login.identity.fileID) }
        }
        return ids
    }

    private func bar(_ id: String, in context: ToolContext) {
        barred[context, default: [:]][id] = now().addingTimeInterval(Self.barTime)
    }

    /// Tracks the profile's live account: a change from one signed-in account to another starts the cooldown, and any
    /// change lifts a pause. The first sight, or a sign-in after none, is no such change: readings from before a launch
    /// are stale, so nothing is decided on them anyway.
    private func noteLive(_ liveID: String?, in context: ToolContext) {
        let id = liveID ?? ""
        guard lastLive[context] != id else { return }
        if let previous = lastLive[context], !previous.isEmpty, !id.isEmpty { lastChange[context] = now() }
        lastLive[context] = id
        if pausedOn[context] != nil, pausedOn[context] != id {
            pausedOn[context] = nil
            if case .paused? = state.autoStatus[context] { state.autoStatus[context] = nil }
        }
    }

    // MARK: Watching

    /// Near the threshold, the live account is read again at its minimum gap (a deferral pushes it later).
    private func watch(_ context: ToolContext, liveID: String) {
        guard watching[context]?.id != liveID else { return }
        stopWatching(context)
        let key = AccountKey(tool: context.tool, id: liveID)
        let gap: TimeInterval = context.tool == .claude ? 180 : 60
        let sleeper = sleeper, now = now
        let task = Task { [weak self] in
            var wait = gap
            while !Task.isCancelled {
                do { try await sleeper.sleep(for: .seconds(wait)) } catch { return }
                guard !Task.isCancelled, let self, state.contexts(context.tool).contains(context) else { return }
                let deferral = await poller.refresh(key)
                wait = deferral.map { max(1, $0.until.timeIntervalSince(now())) } ?? gap
            }
        }
        watching[context] = (liveID, task)
    }

    private func stopWatching(_ context: ToolContext) {
        watching.removeValue(forKey: context)?.task.cancel()
    }

    private func stopWatching(_ tool: Tool) {
        for context in watching.keys where context.tool == tool { stopWatching(context) }
    }

    static func named(_ context: ToolContext) -> String {
        context.tool.displayName + (context.isDefault ? "" : " (\(context.name))")
    }
}
