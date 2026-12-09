import Foundation
import Testing
import ArgusCore

fileprivate let at = Date(timeIntervalSince1970: 1_790_000_000)

fileprivate func group(_ name: String, _ five: Double?, _ seven: Double?) -> AllowanceGroup {
    AllowanceGroup(name: name, fiveHour: five.map { AllowanceWindow(remaining: $0, resetsAt: nil) },
                   sevenDay: seven.map { AllowanceWindow(remaining: $0, resetsAt: nil) })
}

fileprivate func snapshot(_ tool: Tool, groups: [AllowanceGroup]?, stale: Bool = false, signedIn: Bool = true) -> ToolSnapshot {
    let login = testLogin(tool, "live")
    let account = AccountSnapshot(key: testKey(login), label: login.label, plan: nil, isLive: true, isSaved: true, kept: false, flag: .ok,
                                  reading: groups.map { AllowanceReading(groups: $0, plan: nil, fetchedAt: at) }, stale: stale)
    let other = AccountSnapshot(key: AccountKey(tool: tool, id: "other"), label: "o@example.com", plan: nil, isLive: false, isSaved: true,
                                kept: false, flag: .ok, reading: AllowanceReading(groups: [group("", 1, 1)], plan: nil, fetchedAt: at), stale: false)
    return ToolSnapshot(tool: tool, live: signedIn ? .signedIn(login) : .notSignedIn, accounts: [other, account], rateLimitedUntil: nil)
}

fileprivate func value(_ text: String, _ low: Bool = false) -> MenuBarValue { MenuBarValue(text: text, severity: low ? .low : .normal) }

@Suite struct MenuBarSummaryTests {
    // MARK: F05-AC-5.c1

    @Test func `REQ/F05-AC-5.c1 one segment per shown tool with a live login, in Claude, Codex, agy order`() {
        let snapshots = [snapshot(.agy, groups: [group("G", 45, 90)]), snapshot(.claude, groups: [group("All models", 62, 40)]),
                         snapshot(.codex, groups: [group("", 80, 71)])]
        let summary = MenuBarSummary.build(snapshots) { _ in true }
        #expect(summary.segments == [
            MenuBarSegment(tool: .claude, letter: "C", sevenDay: value("60")),
            MenuBarSegment(tool: .codex, letter: "X", sevenDay: value("29")),
            MenuBarSegment(tool: .agy, letter: "G", sevenDay: value("10")),
        ])
    }

    @Test func `REQ/F05-AC-5.c1 hidden tools and tools without a live login have no segment`() {
        let snapshots = [snapshot(.claude, groups: [group("", 1, 2)]), snapshot(.codex, groups: nil, signedIn: false), snapshot(.agy, groups: [group("", 3, 4)])]
        #expect(MenuBarSummary.build(snapshots) { $0.tool != .agy }.segments.map(\.tool) == [.claude])
    }

    @Test func `REQ/F05-AC-5.c1 a live login without a reading yet shows dashes`() {
        let summary = MenuBarSummary.build([snapshot(.codex, groups: nil)]) { _ in true }
        #expect(summary.segments.first?.sevenDay == value("—"))
    }

    // MARK: F05-AC-5.c2

    @Test func `REQ/F05-AC-5.c2 with Show 5h in menubar off the menubar shows only the 7 d, the highest used across the live account's groups, agy's Claude and GPT group left out`() {
        let agy = MenuBarSummary.build([snapshot(.agy, groups: [group("Gemini", 45, 90), group("Gemini Pro", 60, 95), group("Claude and GPT", 0, 0)])]) { _ in true }
        #expect(agy.segments.first?.sevenDay == value("10"))
        let claude = MenuBarSummary.build([snapshot(.claude, groups: [group("All models", 62, 40), group("Fable", nil, 28)])]) { _ in true }
        #expect(claude.segments.first?.sevenDay == value("72"))
        let fiveHourOnly = MenuBarSummary.build([snapshot(.codex, groups: [group("", 54, nil)])]) { _ in true }
        #expect(fiveHourOnly.segments.first?.sevenDay == value("—"))
    }

    @Test func `REQ/F05-AC-5.c2 with per-model weekly limits off only the account-wide group counts`() {
        let claude = MenuBarSummary.build([snapshot(.claude, groups: [group("All models", 94, 71), group("Fable", nil, 56)])],
                                          fiveHour: { _ in true }, modelWindows: false) { _ in true }
        #expect(claude.segments.first?.fiveHour == value("6") && claude.segments.first?.sevenDay == value("29"))
    }

    @Test func `REQ/F05-AC-5.c2 a context with Show 5h in menubar on shows its 5 h over its 7 d, each the highest used across the groups`() {
        let claude = MenuBarSummary.build([snapshot(.claude, groups: [group("All models", 62, 40), group("Fable", nil, 28)])], fiveHour: { _ in true }) { _ in true }
        #expect(claude.segments.first?.fiveHour == value("38") && claude.segments.first?.sevenDay == value("72"))
        let agy = MenuBarSummary.build([snapshot(.agy, groups: [group("Gemini", 45, 90), group("Gemini Pro", 10, 95), group("Claude and GPT", 0, 0)])], fiveHour: { _ in true }) { _ in true }
        #expect(agy.segments.first?.fiveHour == value("90", true))
        let weeklyOnly = MenuBarSummary.build([snapshot(.codex, groups: [group("", nil, 54)])], fiveHour: { _ in true }) { _ in true }
        #expect(weeklyOnly.segments.first?.fiveHour == value("—"))
        let unread = MenuBarSummary.build([snapshot(.codex, groups: nil)], fiveHour: { _ in true }) { _ in true }
        #expect(unread.segments.first?.fiveHour == value("—"))
        let mixed = MenuBarSummary.build([snapshot(.claude, groups: [group("", 62, 40)]), snapshot(.codex, groups: [group("", 80, 71)])],
                                         fiveHour: { $0.tool == .codex }) { _ in true }
        #expect(mixed.segments.map(\.fiveHour) == [nil, value("20")])
        let off = MenuBarSummary.build([snapshot(.claude, groups: [group("All models", 62, 40)])]) { _ in true }
        #expect(off.segments.first?.fiveHour == nil)
    }

    @Test func `the manager sidebar shows the live account's window with the least left`() {
        let row = ManagerSidebarRow.build(snapshot(.claude, groups: [group("All models", 62, 40), group("Fable", nil, 28)]))
        #expect(row.tightest?.percentText == "72%" && row.tightest?.label == "Fable 7d" && row.tightest?.band == .warn)
        let tie = ManagerSidebarRow.build(snapshot(.claude, groups: [group("All models", 30, 30)]))
        #expect(tie.tightest?.label == "5h")
        // agy's Claude and GPT groups are left out, as in the menubar.
        let agy = ManagerSidebarRow.build(snapshot(.agy, groups: [group("Gemini", 80, 60), group("Claude", 5, 5)]))
        #expect(agy.tightest?.percentText == "40%" && agy.tightest?.label == "7d")
        let signedOut = ManagerSidebarRow.build(snapshot(.codex, groups: nil, signedIn: false))
        #expect(signedOut.tightest == nil)
    }

    @Test func `REQ/F05-AC-5.c2 values round to whole percents`() {
        let summary = MenuBarSummary.build([snapshot(.agy, groups: [group("G", 95.45545, 14.5)])]) { _ in true }
        #expect(summary.segments.first?.sevenDay.text == "86")
    }

    // MARK: F05-AC-5.c3

    @Test func `REQ/F05-AC-5.c3 a shown value over 85 is low and anything else is normal`() {
        let cases: [(Double, Severity)] = [(100, .low), (86, .low), (85.6, .low), (85.4, .normal), (85, .normal), (61, .normal), (0, .normal)]
        for (used, severity) in cases {
            let summary = MenuBarSummary.build([snapshot(.claude, groups: [group("", nil, 100 - used)])]) { _ in true }
            #expect(summary.segments.first?.sevenDay.severity == severity)
        }
    }

    // MARK: F05-AC-5.c4

    @Test func `REQ/F05-AC-5.c4 a stale tool's segment is drawn like a fresh one and its low values stay low`() {
        let stale = MenuBarSummary.build([snapshot(.claude, groups: [group("", 10, 50)], stale: true), snapshot(.codex, groups: [group("", 80, 71)])]) { _ in true }
        let fresh = MenuBarSummary.build([snapshot(.claude, groups: [group("", 10, 50)]), snapshot(.codex, groups: [group("", 80, 71)])]) { _ in true }
        #expect(stale == fresh)
        let low = MenuBarSummary.build([snapshot(.claude, groups: [group("", 50, 10)], stale: true)]) { _ in true }
        #expect(low.segments.first?.sevenDay == value("90", true))
    }

    // MARK: F05-AC-5.c5

    @Test func `REQ/F05-AC-5.c5 the spoken label names each segment's values`() {
        let summary = MenuBarSummary.build([snapshot(.claude, groups: [group("", 62, 40)]), snapshot(.codex, groups: [group("", 80, 71)])]) { _ in true }
        #expect(summary.accessibilityLabel == "Claude Code 7 d 60% used; Codex 7 d 29% used")
        #expect(!summary.showsGlyphOnly)
        let weekly = MenuBarSummary.build([snapshot(.agy, groups: [group("", nil, 54)])]) { _ in true }
        #expect(weekly.accessibilityLabel == "Antigravity CLI 7 d 46% used")
        let noWeek = MenuBarSummary.build([snapshot(.agy, groups: [group("", 54, nil)])]) { _ in true }
        #expect(noWeek.accessibilityLabel == "Antigravity CLI 7 d —")
        let stacked = MenuBarSummary.build([snapshot(.claude, groups: [group("", 62, 40)]), snapshot(.agy, groups: [group("", nil, 54)])], fiveHour: { _ in true }) { _ in true }
        #expect(stacked.accessibilityLabel == "Claude Code 5 h 38% used, 7 d 60% used; Antigravity CLI 5 h —, 7 d 46% used")
    }

    // MARK: F05-AC-5.c7

    @Test func `REQ/F05-AC-5.c7 with no segment the item shows only the glyph and says Argus`() {
        let off = MenuBarSummary.build([snapshot(.claude, groups: [group("", 1, 2)])]) { _ in false }
        #expect(off.showsGlyphOnly && off.accessibilityLabel == "Argus")
        let signedOut = MenuBarSummary.build(Tool.allCases.map { snapshot($0, groups: nil, signedIn: false) }) { _ in true }
        #expect(signedOut.showsGlyphOnly && signedOut.accessibilityLabel == "Argus")
        #expect(MenuBarSummary.build([]) { _ in true }.showsGlyphOnly)
    }

    // MARK: F05-AC-5.c8

    @MainActor @Test func `REQ/F05-AC-5.c8 Show in menubar is on until set and a change survives a restart`() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = MenuBarPreferences(defaults: defaults)
        #expect(Tool.allCases.allSatisfy { prefs.isShown(.default($0)) })
        prefs.setShown(.default(.agy), false)
        #expect(!prefs.isShown(.default(.agy)))
        #expect(defaults.object(forKey: "showInMenubar.agy") as? Bool == false)
        let restarted = MenuBarPreferences(defaults: UserDefaults(suiteName: suite)!)
        #expect(!restarted.isShown(.default(.agy)) && restarted.isShown(.default(.claude)) && restarted.isShown(.default(.codex)))
        restarted.setShown(.default(.agy), true)
        #expect(MenuBarPreferences(defaults: UserDefaults(suiteName: suite)!).isShown(.default(.agy)))
    }

    @MainActor @Test func `Show in popover is on until set, independent of Show in menubar, and survives a restart`() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = MenuBarPreferences(defaults: defaults)
        #expect(Tool.allCases.allSatisfy { prefs.isInPopover(.default($0)) })
        prefs.setInPopover(.default(.codex), false)
        #expect(!prefs.isInPopover(.default(.codex)) && prefs.isShown(.default(.codex)))
        let restarted = MenuBarPreferences(defaults: UserDefaults(suiteName: suite)!)
        #expect(!restarted.isInPopover(.default(.codex)) && restarted.isInPopover(.default(.claude)) && restarted.isShown(.default(.codex)))
    }

    // MARK: F05-AC-5.c9

    @MainActor @Test func `REQ/F05-AC-5.c9 Show 5h in menubar is off until set, per context, and a change survives a restart`() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = MenuBarPreferences(defaults: defaults)
        let added = ToolContext(tool: .claude, path: "/tmp/x", name: "x")
        #expect(Tool.allCases.allSatisfy { !prefs.showsFiveHour(.default($0)) } && !prefs.showsFiveHour(added))
        prefs.setShowsFiveHour(.default(.codex), true)
        #expect(prefs.showsFiveHour(.default(.codex)) && !prefs.showsFiveHour(.default(.claude)))
        #expect(defaults.object(forKey: "showFiveHourInMenubar.codex") as? Bool == true)
        let restarted = MenuBarPreferences(defaults: UserDefaults(suiteName: suite)!)
        #expect(restarted.showsFiveHour(.default(.codex)) && !restarted.showsFiveHour(.default(.agy)) && !restarted.showsFiveHour(added))
    }
}
