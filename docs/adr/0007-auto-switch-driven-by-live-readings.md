# Auto-switch is a pure policy over the Poller's readings, committed through the manual switch

When a profile's live account reaches its threshold (the account's own cap if the owner set one, else the global one; 80, 90, 95 or 98 % used, default 98) on its 5-hour or 7-day window, Argus switches that profile to the saved account in its own list with the most room left. The decision is a pure function, `AutoSwitchPolicy.decide`, over the profile's `ToolSnapshot`. The `AutoSwitcher` runs it after each reading the `Poller` delivers for a tool the owner turned on, and commits through `AccountCommands.switchTo`, the manual switch. It runs in the app only, while the app runs. (tech-design F-11)

## Why

A second scheduler would compete with the Poller's vendor pacing, per-account gaps and 429 backoff, and would duplicate its fetching. Hooking the Poller keeps request volume where it is. Committing through the manual switch gives an automatic switch every guard a manual one has: the per-tool lock (ADR-0006), Claude Code's locks and journal, the copied-login refusal, keeping the outgoing login, verification and rollback. A pure function keeps the rules testable without a vault, a network or a clock.

## Rules

- Only readings that are not stale count. Readings loaded at launch are stale until fetched again, and readings fetched before the Mac last woke count as unread, so neither a launch nor a wake can trigger a switch on old numbers. The live reading must be at most 7 minutes old, and at the switch the target's must be too.
- The windows that count are the first group's 5h and 7d (account-wide; agy's main model group). Per-model weekly windows count only when the owner opts in. A window an account doesn't report adds no constraint, and an unstarted window is 0 % used. An account with no reading is unknown.
- A target must be saved in the same profile, flagged ok, not skipped by the owner, not barred after a refusal, not live in another profile, and at least 10 points under the threshold on every window that counts. Used % only falls when a window resets, so switching back and forth needs a real recovery. The cooldown only limits how often a switch can happen.
- A cap belongs to the account (its subscription), not the profile: the live account leaves at its own cap, and a target must sit the margin under its own, so an account is never switched to only to trigger at once.
- Ranking: most room left before the account's own cap on the tightest window, then most weekly room, then the email. While an interval batch is still reading, a possible target without a fresh reading holds the switch back; the batch's end evaluates again.
- When the live account is at the threshold, every possible target has been read, and none has room, the profile is exhausted: the live one stays, and the owner is notified once. While some target is unread, the switcher watches instead.
- In the 10 points below the threshold, the live account is read again at its minimum gap (Claude 180 s, others 60 s), through the Poller, so its deferrals hold.
- A change from one signed-in account to another (manual, argus-cli or automatic) starts a 5-minute cooldown. A first sight, or a sign-in after none, doesn't.
- Before switching, the target's own copy in this profile is readied (`Poller.freshen`): renewed when due, flagged when refused, read through it. It is ready only once the vendor answered through that very copy, as it is now; a reading through another profile's copy of the same account proves nothing about this one. Live logins are read again (local stores only) and the decision is taken again on fresh readings.
- Inside the tool's lock, `Switcher.switchTo(expectingLive:stillWanted:)` refuses if the owner turned the tool off, skipped the target or removed the profile meanwhile, if the target is now live in another profile (even on a separate sign-in), or if the live login changed (for example by an argus-cli switch).
- A target whose copy is gone or refused by the vendor is barred for 15 minutes, and the next best is tried at once. Anything that only holds the switch for now (a transient renewal failure, a lock, a refusal at the switch) keeps the live account watched, so the switch is tried again at its next reading. A failed (rolled-back) switch pauses the profile until its live login changes.
- A removed profile's watch, bars and status go with it at the next evaluation.
- An automatic Codex switch restarts that profile's app-server when the owner's setting says so (on by default), without waiting for the drain. With the setting off, the notice offers Restart.

## Considered alternatives

- **claude-swap's engine shape** (its own 60 s loop, a state file, quarantine, unhealthy-tick failover, consume-first strategy, tunable cooldown and hysteresis). Rejected as more machinery than one owner's few accounts need. The Poller's needs-sign-in flag already quarantines, and memory-only state is safe because stale readings never trigger a switch.
- **Switching at the limit to the least-bad account.** Rejected: it trades one exhausted account for another and invites flip-flopping.
- **Faster polling near the threshold than each account's minimum gap.** Rejected: Claude's usage endpoint allows about 30 requests per account per hour, shared by every client. The 90 and 95 % options exist for heavy bursts instead.

## Consequences

- Settings: `autoSwitch.tools`, `autoSwitch.threshold`, `autoSwitch.modelWindows`, `autoSwitch.restartCodex` and `autoSwitch.skipped` (per profile and account) and `autoSwitch.caps` (per account) live in the app's defaults. argus-cli's `list` shows skipped accounts.
- Cooldown, bars, pauses and the last switch are in memory and gone at relaunch.
- Notifications use UserNotifications. Permission is asked when a tool is first turned on, and nothing is posted without a bundle.
- Risk: at 98 % with one Claude reading per 180 s and about 30 s for running sessions to follow, a heavy burst can reach the limit before the switch lands.
